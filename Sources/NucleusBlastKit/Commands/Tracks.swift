import AppKit
import ApplicationServices
import Foundation
import MCP

/// Renommer et dupliquer une piste.
///
/// Les deux passent par la sélection relue de `track_select`, puis par le menu Track de Logic.
/// - `track_rename` : Track > Rename Track ouvre un champ de texte dans l'en-tête ; on y écrit sans frappe, puis on confirme.
/// - `track_duplicate` : Track > Other > New Track With Duplicate Settings (and Content).
extension Nucleus {
    static let trackCommands: Set<String> = ["track_rename", "track_duplicate"]

    static func trackCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        guard let app = Logic.app(), let main = Logic.mainWindow() else {
            return fail("logic_not_running", "Logic Pro is not running or its project window is not reachable (see health {})")
        }
        AXUIElementSetMessagingTimeout(app, 2.5)
        if let blocked = openDialogRefusal(app, command: command) { return blocked }
        guard case .value(true) = strictBoolParam(params, "confirmed") else {
            return fail("confirmation_required", "\(command) changes the project: call again with confirmed: true")
        }
        // La piste visée, sélectionnée seule et relue.
        let selection = await trackSelectCommand(app: app, main: main, params: params)
        guard selection.isError != true else { return selection }
        let selected = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
        let withItsStack = command == "track_rename" && selected.first.map(isStackMain) == true
        guard selected.count == 1 || withItsStack else { return fail("selection_not_single", "\(selected.count) tracks are selected: nothing done") }
        let label = str(selected[0], kAXDescriptionAttribute)
        let name = Logic.trackName(fromLabel: label)
        let index = Logic.trackIndex(fromLabel: label) ?? -1
        // Un volet du bas masqué pour rendre le clavier à la zone Tracks est réaffiché sur tous les chemins.
        let box = PanelBox()
        let result: CallTool.Result
        switch command {
        case "track_rename": result = await trackRename(app: app, main: main, index: index, oldName: name, params: params, box: box)
        default: result = await trackDuplicate(app: app, main: main, index: index, name: name, params: params, box: box)
        }
        await reshowPanel(box.hidden, main: main)
        return result
    }

    static func trackNames(_ main: AXUIElement) -> [String] {
        Logic.trackHeaders(main).map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }
    }

    /// Les noms des pistes visibles, par index de piste.
    static func indexedTrackNames(_ main: AXUIElement) -> [Int: String] {
        var out: [Int: String] = [:]
        for header in Logic.trackHeaders(main) {
            let label = str(header, kAXDescriptionAttribute)
            if let i = Logic.trackIndex(fromLabel: label) { out[i] = Logic.trackName(fromLabel: label) }
        }
        return out
    }

    /// Le nom de la piste d'index `index` (lu dans l'en-tête qui porte cet index, pas à cette position de la liste).
    static func trackName(_ main: AXUIElement, index: Int) -> String? {
        Logic.trackHeaders(main).first { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) == index }
            .map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }
    }

    static func trackRename(app: AXUIElement, main: AXUIElement, index: Int, oldName: String, params: [String: Value], box: PanelBox) async -> CallTool.Result {
        let newName = stringParam(params, "to", "new_name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName.count <= 120, !newName.contains("\n") else {
            return fail("invalid_params", "track_rename needs to: 'new name' (one line, 120 characters at most)")
        }
        var o: [String: Any] = ["tool": toolName, "command": "track_rename", "index": index, "before": oldName, "requested": newName]
        if oldName == newName { return ok(o.merging(["after": oldName, "note": "the track already has this name"]) { $1 }) }
        // Le champ de texte n'existe que Logic devant, et se referme dès qu'il perd le premier plan : tout se fait d'un trait.
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: Logic is not brought to the front now, nothing renamed") }
        let targetLabel = Logic.trackHeaders(main).first { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) == index }.map { str($0, kAXDescriptionAttribute) } ?? ""
        guard selectedAloneOrWithItsStack(main, label: targetLabel) else {
            return fail("selection_changed", "the track selection changed while waiting for a quiet keyboard: nothing renamed")
        }
        var logicPid: pid_t = 0
        AXUIElementGetPid(app, &logicPid)
        let previousFront = activePid(logicApp: app, logicPid: logicPid)
        defer { giveFrontBack(to: previousFront, logicPid: logicPid) }
        // Deux essais : juste après un autre geste (enchaînement rapide), Logic peut ne pas avoir fini de reprendre le premier
        // plan, et le champ ne s'ouvre pas (vu le 11/11/2026 dans un `batch`).
        var written = false
        var lastSeen = ""
        var trail: [String] = []
        var targetFrame: CGRect? = nil
        var menuProblem: String? = nil
        for attempt in 0..<2 where !written {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(600)) }
            guard await focusLogic(app) else { menuProblem = "Logic could not be brought to the front"; continue }
            try? await Task.sleep(for: .milliseconds(300))
            // Le clavier dans la zone Tracks : un volet du bas (Mixer, éditeurs) qui le tient est masqué un instant (Rename Track
            // agit sur la piste qui a le clavier ; mesuré le 11/11/2026, le clavier était sur un champ de nom du Mixer).
            func focusNow() -> String {
                guard let seen = element(app, kAXFocusedUIElementAttribute) else { return "none" }
                return str(seen, kAXRoleAttribute) + " '" + str(seen, kAXDescriptionAttribute) + "' in '" + str(parent(seen) ?? inert, kAXDescriptionAttribute) + "'"
            }
            trail.append("attempt \(attempt) start: " + focusNow())
            let focus = await focusTracksArea(app: app, main: main)
            box.hidden = focus.hidden ?? box.hidden
            trail.append("after Tracks area (hid \(focus.hidden ?? "nothing")): " + focusNow())
            let headerOK = await focusTrackHeader(main, index: index)
            trail.append("after header focus (\(headerOK)): " + focusNow())
            guard headerOK else { menuProblem = "the keyboard focus could not be given to the header of track \(index): nothing renamed"; continue }
            targetFrame = Logic.trackHeaders(main).first { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) == index }
                .map { CGRect(origin: pointOf($0), size: sizeOf($0)) }
            let pressedWhy = await pressMenuPathWithoutRefocus(app, ["Track", "Rename Track"])
            trail.append("after menu (\(pressedWhy ?? "pressed")): " + focusNow())
            if let why = pressedWhy {
                menuProblem = why == reallyDisabled ? "'Track > Rename Track' is disabled (the Tracks area may not have the keyboard focus)" : why
                continue
            }
            menuProblem = nil
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(100))
                if let seen = element(app, kAXFocusedUIElementAttribute) {
                    lastSeen = str(seen, kAXRoleAttribute) + " '" + str(seen, kAXDescriptionAttribute) + "' in '" + str(parent(seen) ?? inert, kAXDescriptionAttribute) + "'"
                }
                guard let field = element(app, kAXFocusedUIElementAttribute), str(field, kAXRoleAttribute) == "AXTextField" else { continue }
                var settable: DarwinBoolean = false
                AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &settable)
                let fieldNote = "field '\(str(field, kAXDescriptionAttribute))' y=\(Int(pointOf(field).y)) h=\(Int(sizeOf(field).height)) settable=\(settable.boolValue) in '\(str(parent(field) ?? inert, kAXDescriptionAttribute))'"
                if trail.last != fieldNote { trail.append(fieldNote) }
                guard settable.boolValue else { continue }
                // Le champ ouvert doit être celui de LA piste visée : dans son en-tête, ou posé à sa hauteur dans le groupe des
                // en-têtes (Logic l'y range, mesuré le 11/11/2026), jamais sur un autre en-tête. Sa position est lue tout de
                // suite (un parcours des en-têtes avant la lecture la rendait nulle) et comparée à celle de l'en-tête, lue avant
                // l'ouverture du menu.
                let mid = pointOf(field).y + sizeOf(field).height / 2
                var owner: AXUIElement? = parent(field)
                var inHeader = false
                for _ in 0..<4 {
                    guard let node = owner else { break }
                    if Logic.trackIndex(fromLabel: str(node, kAXDescriptionAttribute)) == index { inHeader = true; break }
                    if str(node, kAXDescriptionAttribute) == "Tracks header" {
                        if let frame = targetFrame, mid >= frame.minY, mid <= frame.maxY { inHeader = true }
                        break
                    }
                    owner = parent(node)
                }
                guard inHeader else { continue }
                AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, newName as CFTypeRef)
                for _ in 0..<5 { try? await Task.sleep(for: .milliseconds(80)); if str(field, kAXValueAttribute) == newName { break } }
                _ = AXUIElementPerformAction(field, "AXConfirm" as CFString)
                written = true
                break
            }
        }
        if !written, let menuProblem {
            return toolTextResult(json(["tool": toolName, "command": "track_rename", "success": false, "verified": false, "error": "menu_failed",
                                        "hint": menuProblem, "focus_trail": trail]), isError: true)
        }
        guard written else {
            // Champ introuvable : on referme un éventuel champ ouvert sans rien y écrire (AXCancel), et on le dit.
            if let field = element(app, kAXFocusedUIElementAttribute), str(field, kAXRoleAttribute) == "AXTextField" {
                _ = AXUIElementPerformAction(field, kAXCancelAction as CFString)
            }
            return unverified(o.merging(["after": trackName(main, index: index) ?? "?",
                                         "keyboard_focus_seen": lastSeen, "focus_trail": trail,
                                         "hint": "the name field of the track header did not open: nothing renamed"]) { $1 })
        }
        var after = oldName
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(100))
            if let read = trackName(main, index: index) { after = read }
            if after == newName { break }
        }
        o["after"] = after
        return after == newName ? ok(o) : unverified(o.merging(["hint": "track \(index) reads '\(after)' after the rename"]) { $1 })
    }

    static func trackDuplicate(app: AXUIElement, main: AXUIElement, index: Int, name: String, params: [String: Value], box: PanelBox) async -> CallTool.Result {
        let withContent = boolParamOrNil(params, "with_content", "content") == true
        let item = withContent ? "New Track With Duplicate Settings and Content" : "New Track With Duplicate Settings"
        let before = trackNames(main)
        let indexedNames: [Int: String]? = indexedTrackNames(main)
        var o: [String: Any] = ["tool": toolName, "command": "track_duplicate", "source": name, "source_index": index,
                                "with_content": withContent, "tracks_before": before.count]
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: the menu was not opened, nothing duplicated") }
        let targetLabel = Logic.trackHeaders(main).first { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) == index }.map { str($0, kAXDescriptionAttribute) } ?? ""
        guard stillOnlySelected(main, label: targetLabel) else {
            return fail("selection_changed", "the track selection changed while waiting for a quiet keyboard: nothing duplicated")
        }
        let focus = await focusTracksArea(app: app, main: main)
        box.hidden = focus.hidden
        guard await focusTrackHeader(main, index: index) else { return fail("focus_failed", "the keyboard focus could not be given to the header of track \(index): nothing duplicated") }
        if let why = await pressBarItemFresh(app, ["Track", "Other", item]) {
            return fail("menu_failed", why == reallyDisabled ? "'Track > Other > \(item)' is disabled" : why)
        }
        var after = before
        for _ in 0..<25 {
            try? await Task.sleep(for: .milliseconds(100))
            after = trackNames(main)
            if after.count == before.count + 1 { break }
            if let alert = alertWindow(app) {
                return unverified(describeDialog(alert).merging(o) { a, _ in a }.merging(["error": "logic_dialog_open", "hint": "Logic asks something: read it and answer with dialog"]) { $1 })
            }
        }
        o["tracks_after"] = after.count
        guard after.count == before.count + 1 else {
            return unverified(o.merging(["hint": "the track list did not grow by one"]) { $1 })
        }
        // La copie est posée juste sous la piste d'origine.
        let newIndex = index + 1
        o["new_index"] = newIndex
        o["new_track"] = trackName(main, index: newIndex) ?? "?"
        // Relecture par index de piste (la liste visible peut ne pas commencer à la piste 0) : les pistes au-dessus gardent leur
        // index, celles d'en dessous descendent d'un cran, et la nouvelle porte le nom de la source.
        guard let beforeMap = indexedNames, let copyName = trackName(main, index: newIndex) else {
            return unverified(o.merging(["hint": "the new track could not be read at index \(newIndex): check tracks {}"]) { $1 })
        }
        let afterMap = indexedTrackNames(main)
        let shiftedOK = beforeMap.allSatisfy { i, n in afterMap[i < newIndex ? i : i + 1].map { $0 == n } ?? true }
        let copyOK = copyName == name || copyName.hasPrefix(name)
        return shiftedOK && copyOK ? ok(o) : unverified(o.merging(["hint": "a track was added, but not right below the source: check tracks {}"]) { $1 })
    }
}
