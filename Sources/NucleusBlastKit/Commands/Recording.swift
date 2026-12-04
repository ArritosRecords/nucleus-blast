import AppKit
import ApplicationServices
import Foundation
import MCP

/// La barre de contrôle et l'enregistrement.
///
/// - `control_bar {}` liste les boutons et bascules de la barre de contrôle avec leur état ; `control_bar {name, on}` règle
///   une bascule (métronome, décompte, Replace, Autopunch, Solo…) sans passer Logic devant, relue.
/// - `record {action: start | stop}` lance ou arrête un enregistrement, et dit quelles régions sont apparues.
/// Armer une piste et l'écoute d'entrée passent par le bouton de la tranche (`arm`, `input_monitoring`, dans Menus.swift) :
/// les cases de l'en-tête de piste ne répondent pas à l'Accessibilité (mesuré le 11/11/2026, Logic derrière et devant).
extension Nucleus {
    /// Le groupe « Control Bar » de la fenêtre du projet.
    static func controlBarGroup(_ main: AXUIElement) -> AXUIElement? {
        children(main).first { str($0, kAXRoleAttribute) == "AXGroup" && str($0, kAXDescriptionAttribute) == "Control Bar" }
    }

    /// Boutons et bascules de la barre de contrôle, de gauche à droite.
    static func controlBarItems(_ main: AXUIElement) -> [AXUIElement] {
        guard let bar = controlBarGroup(main) else { return [] }
        return children(bar)
            .filter { ["AXCheckBox", "AXButton"].contains(str($0, kAXRoleAttribute)) && !str($0, kAXDescriptionAttribute).isEmpty }
            .sorted { pointOf($0).x < pointOf($1).x }
    }

    /// Ce que ces contrôles ne règlent pas ici : ils ont leur commande, qui relit mieux.
    static let controlBarElsewhere: [String: String] = ["Play": "transport", "Record": "record", "Cycle": "cycle"]

    static func controlBarCommand(main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "name", "control")
        func row(_ e: AXUIElement) -> [String: Any] {
            var o: [String: Any] = ["name": str(e, kAXDescriptionAttribute), "kind": str(e, kAXRoleAttribute) == "AXCheckBox" ? "switch" : "button"]
            if str(e, kAXRoleAttribute) == "AXCheckBox", let v = attr(e, kAXValueAttribute) as? Int { o["on"] = v == 1 }
            return o
        }
        let items = controlBarItems(main)
        guard !items.isEmpty else { return fail("control_not_found", "the control bar was not found in the project window") }
        guard !name.isEmpty else {
            return ok(["tool": toolName, "command": "control_bar", "controls": items.map(row),
                       "note": "read only: give name and on: true | false (or toggle: true) to set a switch. Controls shown depend on how the control bar is customised in Logic"])
        }
        let hits = items.filter { str($0, kAXDescriptionAttribute).caseInsensitiveCompare(name) == .orderedSame }
        // Autopunch sans son bouton dans la barre : Logic n'a pas d'article de menu pour lui, seulement la commande de touche
        // « Toggle Autopunch Mode » ; l'état se relit dans la règle (zone d'Autopunch).
        if hits.isEmpty, name.caseInsensitiveCompare("Autopunch") == .orderedSame {
            return await autopunchCommand(main: main, params: params)
        }
        guard let item = hits.first else {
            return fail("control_not_found", "no control named '\(name)' in the control bar. Controls: " + items.map { str($0, kAXDescriptionAttribute) }.joined(separator: " | ")
                + ". A control that is not shown can be added in Logic (right-click the control bar > Customize Control Bar and Display…)")
        }
        let label = str(item, kAXDescriptionAttribute)
        func state() -> Bool? { (attr(item, kAXValueAttribute) as? Int).map { $0 == 1 } }
        let wantRaw = boolParamOrNil(params, "on")
        let toggle = boolParamOrNil(params, "toggle") == true
        guard wantRaw != nil || toggle else {
            return ok(["tool": toolName, "command": "control_bar"].merging(row(item)) { $1 })
        }
        if let other = controlBarElsewhere[label] { return fail("use_other_command", "'\(label)' is set with the command `\(other)`") }
        guard str(item, kAXRoleAttribute) == "AXCheckBox", let before = state() else {
            return fail("not_a_switch", "'\(label)' is a button, not an on/off switch: press it through its menu command (see find)")
        }
        let wanted = wantRaw ?? !before
        if before != wanted {
            press(item)
            for _ in 0..<12 { try? await Task.sleep(for: .milliseconds(100)); if state() == wanted { break } }
        }
        let after = state()
        let o: [String: Any] = ["tool": toolName, "command": "control_bar", "name": label, "before": before, "after": after ?? NSNull()]
        return after == wanted ? ok(o) : unverified(o.merging(["hint": "the switch did not read back the requested state"]) { $1 })
    }

    // MARK: - Autopunch hors barre

    /// La zone d'Autopunch dans la règle : vrai si Logic la montre, faux si la règle est lue sans elle, nil sans règle.
    static func autopunchState(_ main: AXUIElement) -> Bool? {
        guard let ruler = descendantOutsideSoundBrowser(main, maxDepth: 10, where: { str($0, kAXDescriptionAttribute) == "Tracks time ruler" }) else { return nil }
        return children(ruler).contains { (str($0, kAXDescriptionAttribute) + " " + str($0, kAXHelpAttribute)).lowercased().contains("punch") }
    }

    static func autopunchCommand(main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        guard let app = Logic.app() else { return fail("logic_not_running", "Logic Pro is not running") }
        var o: [String: Any] = ["tool": toolName, "command": "control_bar", "name": "Autopunch", "via": "ruler (no Autopunch button in the control bar)"]
        guard let before = autopunchState(main) else {
            return fail("state_unreadable", "Autopunch has no button in the control bar and the Tracks ruler is not shown: its state cannot be read")
        }
        let wantRaw = boolParamOrNil(params, "on")
        let toggle = boolParamOrNil(params, "toggle") == true
        guard wantRaw != nil || toggle else { return ok(o.merging(["on": before, "kind": "switch"]) { $1 }) }
        let wanted = wantRaw ?? !before
        o["before"] = before
        if before == wanted { return ok(o.merging(["after": before]) { $1 }) }
        if let blocked = openDialogRefusal(app, command: "control_bar") { return blocked }
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: the Autopunch key was not sent") }
        let focus = await focusTracksArea(app: app, main: main)
        await focusTrackHeaders(main)
        guard focus.ok else {
            await reshowPanel(focus.hidden, main: main)
            return fail("focus_failed", "the Tracks area could not get the keyboard focus: Autopunch was not toggled")
        }
        let sent = await keyCommandCommand(app: app, main: main, params: ["name": .string("Toggle Autopunch Mode"), "confirmed": .bool(true)], trusted: true)
        var after = autopunchState(main)
        if sent.isError != true {
            for _ in 0..<15 { try? await Task.sleep(for: .milliseconds(100)); after = autopunchState(main); if after == wanted { break } }
        }
        await reshowPanel(focus.hidden, main: main)
        guard sent.isError != true else { return sent }
        o["after"] = after ?? NSNull()
        return after == wanted ? ok(o) : unverified(o.merging(["hint": "the Autopunch area of the ruler did not read back the requested state"]) { $1 })
    }

    // MARK: - record

    /// Les régions vues juste avant le dernier `record start` de ce serveur, pour dire à l'arrêt ce qui a été enregistré.
    nonisolated(unsafe) static var regionsBeforeRecording: RegionSnapshot? = nil

    static func isRecording(_ main: AXUIElement) -> Bool? {
        guard let record = controlBar(main, "Record", roles: ["AXCheckBox"]) else { return nil }
        return (attr(record, kAXValueAttribute) as? Int).map { $0 == 1 }
    }

    static func recordCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let action = stringParam(params, "action").lowercased()
        guard ["start", "stop", ""].contains(action) else { return fail("invalid_params", "record takes action: 'start' | 'stop' (nothing = read the state)") }
        guard let recording = isRecording(main) else { return fail("control_not_found", "the Record control was not found in the control bar") }
        var o: [String: Any] = ["tool": toolName, "command": "record", "action": action.isEmpty ? "read" : action]
        if action.isEmpty {
            let armed = Logic.trackHeaders(main).filter { header in
                children(header).contains { str($0, kAXDescriptionAttribute) == "Record Enable" && (attr($0, kAXValueAttribute) as? Int) == 1 }
            }.map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }
            let selected = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
                .map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }
            return ok(o.merging(["recording": recording, "playing": isPlaying(main) ?? NSNull(), "position": positionText(main),
                                 "armed_tracks": armed, "selected_tracks": selected,
                                 "note": "Logic records on the armed tracks, or on the selected track when none is armed"]) { $1 })
        }
        if action == "start" {
            guard case .value(true) = strictBoolParam(params, "confirmed") else {
                return fail("confirmation_required", "record start writes new regions in the project and plays the song out loud: call again with confirmed: true")
            }
            if recording { return ok(o.merging(["recording": true, "note": "already recording"]) { $1 }) }
            if let alert = alertWindow(app) {
                return unverified(describeDialog(alert).merging(o) { a, _ in a }.merging(["error": "logic_dialog_open", "hint": "a Logic alert is open: answer it first with dialog"]) { $1 })
            }
            guard let button = controlBar(main, "Record", roles: ["AXCheckBox"]) else { return fail("control_not_found", "Record control not found") }
            // Cycle actif : Logic part du DÉBUT DU CYCLE, pas de la tête de lecture (mesuré le 11/11/2026). On le dit avant.
            let cycleOn = controlBar(main, "Cycle", roles: ["AXCheckBox"]).map { (attr($0, kAXValueAttribute) as? Int) == 1 } ?? false
            o["cycle_on"] = cycleOn
            o["position_before"] = positionText(main)
            if cycleOn { o["warning"] = "Cycle is on: Logic records from the start of the cycle, not from the playhead (turn it off with cycle {on: false, confirmed: true} to record from the playhead)" }
            regionsBeforeRecording = regionSnapshot()
            press(button)
            for _ in 0..<25 {
                try? await Task.sleep(for: .milliseconds(100))
                if isRecording(main) == true {
                    return ok(o.merging(["recording": true, "position": positionText(main),
                                         "note": "recording: stop with record {action: 'stop'}. A count-in may run first (see control_bar {name: 'Count In'})"]) { $1 })
                }
                if let alert = alertWindow(app) {
                    return unverified(describeDialog(alert).merging(o) { a, _ in a }.merging(["error": "logic_dialog_open", "recording": isRecording(main) ?? NSNull(),
                        "hint": "Logic asks something before recording: read it and answer with dialog (never answered automatically)"]) { $1 })
                }
            }
            return unverified(o.merging(["recording": isRecording(main) ?? NSNull(), "hint": "the Record control did not read back as on within 2.5 s"]) { $1 })
        }
        // stop
        if !recording, isPlaying(main) != true {
            return ok(o.merging(["recording": false, "note": "nothing was recording or playing"]) { $1 })
        }
        guard let stop = controlBar(main, "Stop") else { return fail("control_not_found", "Stop control not found") }
        press(stop)
        for _ in 0..<25 {
            try? await Task.sleep(for: .milliseconds(100))
            if isRecording(main) == false, isPlaying(main) != true { break }
        }
        try? await Task.sleep(for: .milliseconds(500))   // Logic pose la région à l'arrêt
        o["recording"] = isRecording(main) ?? NSNull()
        o["position"] = positionText(main)
        if let before = regionsBeforeRecording {
            let added = newRegions(before: before, after: regionSnapshot())
            o["new_regions"] = added.map { ["name": $0.name, "kind": $0.kind, "track_index": $0.trackIndex, "start_bar": $0.startBar, "end_bar": $0.endBar] as [String: Any] }
            regionsBeforeRecording = nil
        }
        return isRecording(main) == false ? ok(o) : unverified(o.merging(["hint": "the Record control still reads on"]) { $1 })
    }
}
