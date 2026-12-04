import AppKit
import ApplicationServices
import Foundation
import MCP

/// L'édition des régions par le menu Edit de Logic, le zoom et le tri des pistes.
///
/// `edit {action}` sélectionne au besoin les régions nommées, donne le clavier à la zone Tracks (le menu Edit agit sur la
/// zone qui a le focus), presse l'article, puis RELIT : régions apparues, disparues, sélection, presse-papiers.
extension Nucleus {
    static let editingCommands: Set<String> = ["edit", "zoom", "track_sort"]

    /// Ce que fait chaque action : l'article de menu, et comment on sait qu'elle a eu lieu.
    struct EditAction {
        let path: [String]
        /// Ce qu'on relit : "more" (plus de régions), "fewer", "clipboard", "selection_all", "moved", "dialog", "window", "none".
        let proof: String
        let needsSelection: Bool
        let changes: Bool
    }

    static let editActions: [String: EditAction] = [
        "cut": EditAction(path: ["Edit", "Cut"], proof: "fewer", needsSelection: true, changes: true),
        "copy": EditAction(path: ["Edit", "Copy"], proof: "clipboard", needsSelection: true, changes: false),
        "paste": EditAction(path: ["Edit", "Paste"], proof: "more", needsSelection: false, changes: true),
        "paste_at_original_position": EditAction(path: ["Edit", "Paste at Original Position"], proof: "more", needsSelection: false, changes: true),
        "delete": EditAction(path: ["Edit", "Delete"], proof: "fewer", needsSelection: true, changes: true),
        "select_all": EditAction(path: ["Edit", "Select", "All"], proof: "selection_all", needsSelection: false, changes: false),
        "split": EditAction(path: ["Edit", "Split", "Regions at Playhead"], proof: "more", needsSelection: true, changes: true),
        "split_at_locators": EditAction(path: ["Edit", "Split", "Regions at Locators"], proof: "more", needsSelection: true, changes: true),
        "join": EditAction(path: ["Edit", "Bounce or Join", "Join"], proof: "fewer", needsSelection: true, changes: true),
        "join_per_track": EditAction(path: ["Edit", "Bounce or Join", "Join per Tracks"], proof: "fewer", needsSelection: true, changes: true),
        "duplicate": EditAction(path: ["Edit", "Repeat", "Once"], proof: "more", needsSelection: true, changes: true),
        "move_to_playhead": EditAction(path: ["Edit", "Move", "To Playhead"], proof: "moved", needsSelection: true, changes: true),
        "bounce_in_place": EditAction(path: ["Edit", "Bounce or Join", "Bounce Regions in Place…"], proof: "dialog", needsSelection: true, changes: true),
        // « Normalize Region Gain… » n'est pas dans la barre de menus : il est dans le menu local Functions de la zone Tracks.
        "normalize": EditAction(path: ["Functions", "Normalize Region Gain…"], proof: "dialog", needsSelection: true, changes: true),
        "step_input": EditAction(path: ["Window", "Show Step Input Keyboard"], proof: "window", needsSelection: false, changes: false),
    ]

    static func editingCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        guard let app = Logic.app(), let main = Logic.mainWindow() else {
            return fail("logic_not_running", "Logic Pro is not running or its project window is not reachable (see health {})")
        }
        AXUIElementSetMessagingTimeout(app, 2.5)
        if let blocked = openDialogRefusal(app, command: command) { return blocked }
        switch command {
        case "edit": return await editCommand(app: app, main: main, params: params)
        case "zoom": return await zoomCommand(app: app, main: main, params: params)
        case "track_sort": return await trackSortCommand(app: app, main: main, params: params)
        default: return fail("unknown_command", command)
        }
    }

    static func selectedRegionNames(_ main: AXUIElement) -> [String] {
        allRegions(main).filter(isSelected).map(regionBaseName)
    }

    /// L'identité d'une région : son nom, sa piste et ses positions (texte d'aide de Logic). Deux copies de même nom diffèrent.
    static func regionKey(_ region: AXUIElement) -> String {
        regionBaseName(region) + " | " + str(parent(region) ?? inert, kAXDescriptionAttribute) + " | " + str(region, kAXHelpAttribute)
    }

    static func selectedRegionKeys(_ main: AXUIElement) -> [String] {
        allRegions(main).filter(isSelected).map(regionKey).sorted()
    }

    static func editCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "action").lowercased().replacingOccurrences(of: " ", with: "_")
        let known = editActions.keys.sorted().joined(separator: " | ")
        guard !name.isEmpty else {
            return ok(["tool": toolName, "command": "edit", "actions": editActions.keys.sorted(), "selected_regions": selectedRegionNames(main),
                       "note": "read only: give action. Actions work on the selected regions (give regions: [names] to select them first) and at the playhead (goto)"])
        }
        guard let action = editActions[name] else { return fail("invalid_params", "edit takes action: \(known)") }
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        if action.changes, !confirmed {
            return fail("confirmation_required", "edit \(name) changes the project: call again with confirmed: true")
        }
        var o: [String: Any] = ["tool": toolName, "command": "edit", "action": name]
        // 1. Les régions visées : celles nommées (sélectionnées ici, relues), sinon la sélection en place.
        if params["regions"] != nil || params["region"] != nil {
            var selectParams = params.filter { ["regions", "region", "index", "all_matches"].contains($0.key) }
            selectParams["exclusive"] = .bool(true)
            let selected = await selectCommand(app: app, main: main, params: selectParams)
            // Une sélection qui n'est pas exactement celle demandée arrête tout (relecture du 11/11/2026 : continuer pouvait
            // supprimer des régions hors écran restées sélectionnées).
            if selected.isError == true { return selected }
            if let warning = outcome(of: selected).object["warning"] as? String {
                return fail("selection_unsure", warning + " Nothing was done.")
            }
        }
        let selectionBefore = selectedRegionNames(main)
        let keysBefore = selectedRegionKeys(main)
        o["selected_before"] = selectionBefore
        if action.needsSelection, selectionBefore.isEmpty {
            return fail("no_region_selected", "edit \(name) works on the selected regions and none is selected: give regions: ['exact name', …] (see select {})")
        }
        let before = regionSnapshot()
        let clipboardBefore = NSPasteboard.general.changeCount
        let windowsBefore = windows(app).map { str($0, kAXTitleAttribute) }
        let playheadBar = currentBar(main)
        // 2. Le menu Edit agit sur la zone qui a le clavier : on le donne à la zone Tracks (volet du bas masqué au besoin, puis réaffiché).
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: Logic is not brought to the front now, nothing done") }
        let focus = await focusTracksArea(app: app, main: main)
        // La sélection peut tomber quand la zone change : on remet EXACTEMENT les mêmes régions (par leur identité, jamais par
        // leur nom seul), sinon on s'arrête.
        if action.needsSelection, selectedRegionKeys(main) != keysBefore {
            for region in allRegions(main) {
                AXUIElementSetAttributeValue(region, "AXSelected" as CFString, (keysBefore.contains(regionKey(region)) ? kCFBooleanTrue : kCFBooleanFalse))
            }
            try? await Task.sleep(for: .milliseconds(300))
            if selectedRegionKeys(main) != keysBefore {
                await reshowPanel(focus.hidden, main: main)
                return fail("selection_changed", "the region selection changed while Logic took the keyboard and could not be put back exactly: nothing done")
            }
        }
        var why: String? = nil
        if action.path.first == "Functions" || action.path.first == "Edit" {
            // Menu LOCAL de la zone Tracks (Edit ou Functions) : il vise la zone Tracks quel que soit l'endroit où Logic a mis le
            // clavier. Mesuré le 11/11/2026 : le menu Edit de la barre grisait Copy (clavier sur le bouton « Clear/Recall
            // Solo » de la légende des pistes) alors que le menu Edit local de la zone Tracks l'offrait.
            let pressed = await localMenuCommand(app: app, main: main, params: ["menu": .string(action.path[0]), "area": .string("tracks"),
                                                                                 "path": .string(action.path.dropFirst().joined(separator: " > ")), "confirmed": .bool(true)])
            if pressed.isError == true { let read = outcome(of: pressed); why = (read.object["hint"] as? String) ?? read.error }
        } else {
            why = await pressBarItemFresh(app, action.path)
        }
        try? await Task.sleep(for: .milliseconds(500))
        await reshowPanel(focus.hidden, main: main)
        if let why {
            return fail("menu_failed", why == reallyDisabled ? "'\(action.path.joined(separator: " > "))' is disabled for this selection (\(selectionBefore.joined(separator: ", ")))" : why)
        }
        // 3. Une question de Logic ? Une seule est connue et peut être répondue d'avance : en scindant une région MIDI, « garder,
        //    raccourcir ou scinder les notes qui chevauchent le point de coupe » (paramètre `crossing_notes`). Toute autre
        //    question est rendue telle quelle, jamais répondue.
        if !["dialog", "window"].contains(action.proof), let dialog = alertWindow(app) ?? currentDialog(app, titled: "") {
            let radios = descendants(dialog, maxDepth: 6) { str($0, kAXRoleAttribute) == "AXRadioButton" }
            func label(_ e: AXUIElement) -> String { let t = str(e, kAXTitleAttribute); return t.isEmpty ? str(e, kAXDescriptionAttribute) : t }
            let choice = stringParam(params, "crossing_notes").lowercased()
            let isCrossingQuestion = Set(radios.map { label($0).lowercased() }).isSuperset(of: ["keep", "shorten", "split"])
            if isCrossingQuestion, ["keep", "shorten", "split"].contains(choice), let radio = radios.first(where: { label($0).lowercased() == choice }) {
                if (attr(radio, kAXValueAttribute) as? Int) != 1 { press(radio); try? await Task.sleep(for: .milliseconds(200)) }
                _ = pressNamedButton(in: dialog, ["OK"])
                try? await Task.sleep(for: .milliseconds(500))
                o["crossing_notes"] = choice
            } else {
                var hint = "Logic asks something: read it and answer with dialog (never answered automatically)"
                if isCrossingQuestion { hint = "Logic asks what to do with the notes that cross the split point: answer with dialog, or call again with crossing_notes: 'keep' | 'shorten' | 'split'" }
                return unverified(o.merging(describeDialog(dialog)) { a, _ in a }.merging(["error": "logic_dialog_open", "hint": hint]) { $1 })
            }
        }
        var after = regionSnapshot()
        for _ in 0..<6 where after.regions.count == before.regions.count && ["more", "fewer"].contains(action.proof) {
            try? await Task.sleep(for: .milliseconds(200))
            after = regionSnapshot()
        }
        let added = newRegions(before: before, after: after)
        let removed = newRegions(before: after, after: before)
        func rows(_ list: [RegionInfo]) -> [[String: Any]] {
            list.map { ["name": $0.name, "kind": $0.kind, "track_index": $0.trackIndex, "start_bar": $0.startBar, "end_bar": $0.endBar] }
        }
        o["regions_before"] = before.regions.count
        o["regions_after"] = after.regions.count
        if !added.isEmpty { o["appeared"] = rows(added) }
        if !removed.isEmpty { o["disappeared"] = rows(removed) }
        o["selected_after"] = selectedRegionNames(main)
        var done = false
        switch action.proof {
        case "more": done = after.regions.count > before.regions.count
        case "fewer": done = after.regions.count < before.regions.count
        case "clipboard": done = NSPasteboard.general.changeCount != clipboardBefore
        case "selection_all":
            let all = allRegions(main)
            done = !all.isEmpty && all.allSatisfy(isSelected)
        case "moved":
            // La région sélectionnée commence maintenant à la mesure de la tête de lecture.
            if let bar = playheadBar { done = !added.isEmpty && added.allSatisfy { $0.startBar == bar } }
            o["playhead_bar"] = playheadBar ?? NSNull()
        case "dialog":
            if let dialog = currentDialog(app, titled: "") {
                o["dialog"] = describeDialog(dialog)
                o["verified"] = false
                o["note"] = "Logic opened its dialog for \(name): read it, set its options with dialog {action: 'set'}, then press its button with dialog {action: 'press'}"
                return ok(o)
            }
        case "window":
            let now = windows(app).map { str($0, kAXTitleAttribute) }
            o["windows"] = now
            done = now != windowsBefore
        default: break
        }
        if done { return ok(o) }
        let hints = ["more": "no new region was read after the command", "fewer": "no region disappeared after the command",
                     "clipboard": "the clipboard did not change", "selection_all": "not every visible region reads as selected",
                     "moved": "no selected region reads at the playhead bar (a region that already started there does not move)",
                     "dialog": "the dialog did not open", "window": "no window appeared or disappeared"]
        return unverified(o.merging(["hint": hints[action.proof] ?? "the effect could not be read"]) { $1 })
    }

    // MARK: - zoom

    /// Les curseurs de zoom de la zone Tracks (pas ceux des éditeurs).
    static func tracksZoomSliders(_ main: AXUIElement) -> (horizontal: AXUIElement?, vertical: AXUIElement?) {
        let tracks = children(main).first { str($0, kAXRoleAttribute) == "AXGroup" && str($0, kAXDescriptionAttribute) == "Tracks" } ?? main
        let sliders = descendants(tracks, maxDepth: 6) { str($0, kAXRoleAttribute) == "AXSlider" }
        return (sliders.first { str($0, kAXDescriptionAttribute) == "Horizontal Zoom" }, sliders.first { str($0, kAXDescriptionAttribute) == "Vertical Zoom" })
    }

    static func zoomCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let found = tracksZoomSliders(main)
        func row(_ slider: AXUIElement?) -> Any {
            guard let slider, let value = num(slider, kAXValueAttribute) else { return NSNull() }
            return ["value": value, "min": num(slider, kAXMinValueAttribute) ?? NSNull(), "max": num(slider, kAXMaxValueAttribute) ?? NSNull()] as [String: Any]
        }
        func state() -> [String: Any] { ["horizontal": row(found.horizontal), "vertical": row(found.vertical)] }
        var o: [String: Any] = ["tool": toolName, "command": "zoom", "before": state()]
        let wantH = doubleParamOrNil(params, "horizontal"), wantV = doubleParamOrNil(params, "vertical")
        let fit = boolParamOrNil(params, "fit") == true
        guard wantH != nil || wantV != nil || fit else {
            return ok(["tool": toolName, "command": "zoom"].merging(state()) { $1 }
                .merging(["note": "read only: give horizontal and / or vertical (a slider value between min and max), or fit: true"]) { $1 })
        }
        guard found.horizontal != nil || found.vertical != nil else { return fail("control_not_found", "the zoom sliders of the Tracks area were not found") }
        var problems: [String] = []
        if fit {
            // « Zoom to fit » n'existe que comme raccourci de Logic : la touche Z, envoyée au seul processus Logic.
            let sent = await keyCommandCommand(app: app, main: main, params: ["name": .string("Toggle Zoom to fit Selection or All Contents"), "confirmed": .bool(true)])
            if sent.isError == true { return sent }
            try? await Task.sleep(for: .milliseconds(400))
        }
        for (slider, wanted, label) in [(found.horizontal, wantH, "horizontal"), (found.vertical, wantV, "vertical")] {
            guard let wanted else { continue }
            guard let slider, let low = num(slider, kAXMinValueAttribute), let high = num(slider, kAXMaxValueAttribute) else { problems.append("\(label) zoom slider not found"); continue }
            guard wanted.isFinite, wanted >= low, wanted <= high else { problems.append("\(label) must be between \(low) and \(high)"); continue }
            // Une écriture avance d'un cran vers la valeur écrite : on répète jusqu'à l'atteindre.
            // Tolérance : 2 % de la course du curseur (il va de 0 à 1 dans Logic 12.3).
            let tolerance = max((high - low) * 0.02, 0.0001)
            var last = Double.nan
            for _ in 0..<400 {
                guard let now = num(slider, kAXValueAttribute) else { break }
                if abs(now - wanted) <= tolerance || now == last { break }
                last = now
                AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, NSNumber(value: wanted))
                try? await Task.sleep(for: .milliseconds(40))
            }
            if let now = num(slider, kAXValueAttribute), abs(now - wanted) > tolerance { problems.append("\(label) zoom reads \(now) instead of \(wanted)") }
        }
        o["after"] = state()
        if fit {
            o["note"] = "fit toggles between the fitted view and the view before it"
            // La preuve : un curseur de zoom a bougé. Sinon la vue était peut-être déjà ajustée : non vérifié.
            let moved = ["horizontal", "vertical"].contains { key in
                let b = ((o["before"] as? [String: Any])?[key] as? [String: Any])?["value"] as? Double
                let a = ((o["after"] as? [String: Any])?[key] as? [String: Any])?["value"] as? Double
                return b != nil && a != nil && abs(a! - b!) > 0.0001
            }
            if !moved, wantH == nil, wantV == nil {
                return unverified(o.merging(["hint": "neither zoom slider moved: the view may already be fitted, or the key did not reach the Tracks area"]) { $1 })
            }
        }
        return problems.isEmpty ? ok(o) : unverified(o.merging(["hint": problems.joined(separator: " ; ")]) { $1 })
    }

    // MARK: - track_sort

    static func trackSortCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let choices = ["Track Name", "MIDI Channel", "Used, Unused", "Audio Channel", "Creation Date", "Output Channel", "Instrument Name"]
        let wanted = stringParam(params, "by")
        guard let by = choices.first(where: { canon($0) == canon(wanted) }) else {
            return fail("invalid_params", "track_sort takes by: " + choices.map { "'\($0)'" }.joined(separator: " | "))
        }
        guard case .value(true) = strictBoolParam(params, "confirmed") else {
            return fail("confirmation_required", "track_sort reorders the tracks of the project: call again with confirmed: true (undo puts the order back)")
        }
        let before = trackNames(main)
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: the menu was not opened, nothing sorted") }
        // Pressé Logic derrière, cet article ne fait rien (mesuré le 11/11/2026 : aucun tri, aucune étape d'annulation) :
        // le menu est donc ouvert pour de vrai, Logic devant un instant.
        // La zone Tracks reçoit le clavier d'abord (comme pour Delete Track). Mesuré le 11/11/2026 : « Creation Date » et « Output
        // Channel » trient (étape « Undo Sort Tracks ») ; « Track Name » ne fait rien et ne laisse aucune étape, dans ce Logic.
        let focus = await focusTracksArea(app: app, main: main)
        await focusTrackHeaders(main)
        if let why = await pressBarItemFresh(app, ["Track", "Sort Tracks by", by], openForReal: true) {
            await reshowPanel(focus.hidden, main: main)
            return fail("menu_failed", why == reallyDisabled ? "'Track > Sort Tracks by > \(by)' is disabled" : why)
        }
        await reshowPanel(focus.hidden, main: main)
        try? await Task.sleep(for: .milliseconds(600))
        let after = trackNames(main)
        var o: [String: Any] = ["tool": toolName, "command": "track_sort", "by": by, "order_before": before, "order_after": after, "changed": before != after]
        // Ce qui se relit : les mêmes pistes, dans un autre ordre. Un ordre qui change après la pression est la preuve du tri.
        guard before.sorted() == after.sorted() else { return unverified(o.merging(["hint": "the track list does not hold the same tracks after the sort: check tracks {}"]) { $1 }) }
        if before == after {
            return unverified(o.merging(["hint": by == "Track Name"
                ? "Logic did not reorder anything: on Logic 12.3.1 'Sort Tracks by > Track Name' has no effect when pressed this way (Creation Date and Output Channel do work). Reorder by dragging track headers in Logic"
                : "the order did not change: the tracks may already be in that order"]) { $1 })
        }
        o["note"] = "the order changed: undo {activate: true} reads 'Undo Sort Tracks' to put it back"
        return ok(o)
    }
}
