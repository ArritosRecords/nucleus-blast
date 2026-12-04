import AppKit
import ApplicationServices
import Foundation
import MCP

/// Plug-ins : piloter N'IMPORTE QUEL plug-in d'une tranche (Apple ou tiers) par la vue « Controls » que Logic fournit
/// pour tous les Audio Units (une table de lignes : libellé + curseur / menu / case / boutons radio).
/// Mesures faites en direct le 08/11/2026 sur Logic Pro Creator Studio 12.3.1 (ChromaVerb) :
///   - écrire `AXValue` sur le curseur d'une ligne change vraiment le paramètre (relu, et identique après un aller-retour
///     Editor → Controls, donc ce n'est pas un simple widget) ;
///   - les menus de la vue Controls (ex. Room Type) exposent leurs choix nommés ;
///   - les boutons précédent / suivant de l'en-tête parcourent les presets, et le menu de l'en-tête affiche le nom du
///     preset courant (relecture).
/// Chaque écriture est RELUE ; la réponse dit ce qui a été observé, jamais ce qui a été espéré.
extension Nucleus {
    // MARK: - Commandes de plug-in (elles visent une tranche + un emplacement, ou une fenêtre de plug-in ouverte)

    static func pluginCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        let windowParam = stringParam(params, "window")
        let pluginParam = stringParam(params, "plugin", "plugin_name")
        let trackParam = intParamOrNil(params, "track", "strip", "index")
        let slotParam = intParamOrNil(params, "slot", "insert")
        guard !windowParam.isEmpty || (trackParam.map { $0 >= 0 } == true && slotParam.map { $0 >= 0 } == true) else {
            return fail("invalid_params", "\(command) requires `track` + `slot` (mixer strip index and insert slot, Int >= 0, slot 0 = top), "
                + "or `window` (the open plug-in window title = track name) with optional `plugin`")
        }
        guard let app = Logic.app() else {
            return fail("logic_not_running", "Logic Pro is not running or not reachable through Accessibility")
        }
        AXUIElementSetMessagingTimeout(app, 1.5)
        // Un dialogue d'alerte de Logic (ex. « utiliser le micro de l'iPhone ? ») bloque menus et clics :
        // on ne répond JAMAIS à sa place, on s'arrête et on rapporte son texte (vu le 08/11/2026).
        if let alert = windows(app).first(where: { str($0, kAXSubroleAttribute) == "AXDialog" && str($0, kAXDescriptionAttribute) == "alert" }) {
            let texts = children(alert).filter { str($0, kAXRoleAttribute) == "AXStaticText" }.map { str($0, kAXValueAttribute) }
            let buttons = children(alert).filter { str($0, kAXRoleAttribute) == "AXButton" }.map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
            return toolTextResult(json([
                "tool": toolName, "success": false, "verified": false, "error": "logic_dialog_open",
                "hint": "A Logic alert dialog is open and blocks plug-in menus: ask the user what to answer.",
                "dialog_text": texts, "dialog_buttons": buttons,
            ]), isError: true)
        }
        let target: Target
        if !windowParam.isEmpty {
            target = Target(track: trackParam ?? -1, slot: slotParam ?? -1, stripName: windowParam,
                            pluginName: pluginParam, slotElement: nil, windowTitle: windowParam)
            guard findWindow(app: app, target: target) != nil else {
                let open = windows(app).filter { isPluginWindow($0) }
                    .map { w -> String in
                        let name = children(w).filter { str($0, kAXRoleAttribute) == "AXStaticText" }.map { str($0, kAXValueAttribute) }
                            .first { $0 != str(w, kAXTitleAttribute) } ?? "?"
                        return "\(str(w, kAXTitleAttribute)) (\(name))"
                    }
                return fail("window_not_found", "no single open plug-in window titled '\(windowParam)'"
                    + (pluginParam.isEmpty ? "" : " showing '\(pluginParam)'") + ". Open plug-in windows: " + open.joined(separator: ", "))
            }
        } else {
            switch locate(track: trackParam!, slot: slotParam!, pluginHint: pluginParam) {
            case let .failure(code, hint): return fail(code, hint)
            case let .success(found): target = found
            }
        }
        switch command {
        case "open":
            switch await openWindow(app: app, target: target) {
            case let .failure(code, hint): return fail(code, hint)
            case let .success(window): return ok(base(target, window: window))
            }
        case "close":
            guard let window = findWindow(app: app, target: target) else {
                return ok(base(target, window: nil).merging(["closed": true, "note": "no window was open"]) { $1 })
            }
            if let close = firstChild(window, role: "AXButton", desc: "close") {
                press(close)
                try? await Task.sleep(for: .milliseconds(400))
            }
            let stillOpen = findWindow(app: app, target: target) != nil
            return stillOpen ? fail("close_failed", "the plug-in window is still open") : ok(base(target, window: nil).merging(["closed": true]) { $1 })
        default:
            break
        }
        // Les commandes suivantes ont besoin de la fenêtre ouverte.
        let window: AXUIElement
        switch await openWindow(app: app, target: target) {
        case let .failure(code, hint): return fail(code, hint)
        case let .success(w): window = w
        }
        // 08/11 soir : plus de mise au premier plan pour params / set (curseurs écrits par l'Accessibilité, Logic peut
        // rester derrière) ; seulement si la vue doit changer par un menu et que ça échoue en arrière-plan.
        // Relecture du 11/11/2026 : jamais Logic devant sans un clavier calme d'abord.
        if ["view", "preset", "preset_menu", "options"].contains(command) {
            if await userBusy() { return fail("user_busy", "the user is typing or clicking: Logic was not brought to the front, nothing done") }
            await focusLogic(app)
        }
        switch command {
        case "sidechain":
            return await sidechain(window: window, app: app, target: target, params: params)
        case "view":
            let mode = stringParam(params, "mode", "view").lowercased()
            guard mode == "controls" || mode == "editor" else { return fail("invalid_params", "view requires mode: controls|editor") }
            let reached = await switchView(window, to: mode == "controls" ? "Controls" : "Editor")
            return reached ? ok(base(target, window: window).merging(["view": mode]) { $1 })
                : fail("view_switch_failed", "the View menu did not reach \(mode)")
        case "preset":
            let name = stringParam(params, "name", "preset", "path")
            if name.contains(">") { return await presetByMenu(window: window, app: app, target: target, path: name) }
            return await preset(window: window, target: target, params: params)
        case "preset_menu", "presets":   // `presets` : ancien nom, même lecture en direct du menu de l'en-tête
            return await presetMenu(window: window, app: app, target: target, path: stringParam(params, "path"))
        case "preset_save":
            return await presetSave(window: window, app: app, target: target, params: params)
        case "params", "set", "options":
            var inControls = await switchView(window, to: "Controls")
            if !inControls {
                if await userBusy() { return fail("user_busy", "the user is typing or clicking: Logic was not brought to the front to switch the plug-in view") }
                await focusLogic(app)
                inControls = await switchView(window, to: "Controls")
            }
            guard inControls else {
                return fail("view_switch_failed", "could not switch the plug-in window to Controls view")
            }
            try? await Task.sleep(for: .milliseconds(300))
            let rows = readRows(window)
            if command == "params" {
                let filter = stringParam(params, "filter").lowercased()
                let listed = rows.filter { filter.isEmpty || $0.name.lowercased().contains(filter) }
                return ok(base(target, window: window).merging([
                    "view": "controls",
                    "preset": currentPreset(window) ?? NSNull(),
                    "param_count": listed.count,
                    "params": listed.map(\.json),
                ]) { $1 })
            }
            let wanted = stringParam(params, "param", "name")
            guard !wanted.isEmpty else { return fail("invalid_params", "\(command) requires `param` (the row label, e.g. 'Wet')") }
            // Écrire demande le nom EXACT du paramètre (relecture du 11/11/2026 : « Gain » trouvait « Output Gain »).
            guard let row = matchRow(rows, wanted, allowPartial: false) else {
                return fail("param_not_found", "no Controls-view row named exactly '\(wanted)' (a write needs the exact name). Available: "
                    + rows.filter { $0.kind != "section" }.map(\.name).prefix(80).joined(separator: ", "))
            }
            if command == "options" {
                return await options(row: row, target: target, window: window)
            }
            return await set(row: row, params: params, target: target, window: window)
        default:
            return fail("unknown_command", "'\(command)' is not a plug-in command. Plug-in commands: open, params, set, options, preset, preset_menu, preset_save, presets, view, close, strip_menu, strip_setting, instrument, sends, send, send_level, output, input, sidechain, import_audio, transport, goto, panel, sequence, region_menu, stem_split, insert, menu, menu_list, local_menu, context_menu, select, dialog, mute, solo, region_get, region_set, region_move, region_resize, mouse, fader, pan, automation_mode, cycle, tempo")
        }
    }

    // MARK: - Cible (tranche + emplacement)

    struct Target {
        let track: Int
        let slot: Int
        let stripName: String?
        /// Nom lu dans l'emplacement, ou donné par l'appelant. Vide quand Logic masque le nom
        /// (« audio plug-in » : emplacement hors de la zone visible d'un mixer qui a défilé, vu le 08/11/2026).
        let pluginName: String
        let slotElement: AXUIElement?
        /// Adressage direct par la fenêtre déjà ouverte (titre = nom de la piste), sans passer par le mixer.
        var windowTitle: String? = nil
    }

    static let genericSlotNames: Set<String> = ["audio plug-in", "audio plugin"]

    enum Located { case success(Target); case failure(String, String) }

    static func locate(track: Int, slot: Int, pluginHint: String = "") -> Located {
        // Logic reconstruit ses tranches après une pose ou un retrait : pendant un instant la liste est vide. On réessaie 1 s.
        var strips = fastMixerStrips()
        for _ in 0..<5 where strips.isEmpty {
            usleep(200_000)
            strips = fastMixerStrips()
        }
        guard !strips.isEmpty else {
            return .failure("mixer_not_visible", "the Mixer is not visible: call panel {name: 'Mixer', on: true} first")
        }
        guard track >= 0, track < strips.count else {
            return .failure("track_out_of_range", "track \(track) is out of range: \(strips.count) visible strips")
        }
        let strip = strips[track]
        let slots = Logic.insertSlots(of: strip)
        guard !slots.isEmpty else {
            return .failure("slots_unreadable", "the insert slots of strip \(track) could not be read")
        }
        guard slot >= 0, slot < slots.count else {
            return .failure("slot_out_of_range", "slot \(slot) is out of range: \(slots.count) visible slots on strip \(track)")
        }
        let target = slots[slot]
        guard target.occupied else {
            let names = slots.map { "\($0.index):\($0.name ?? (($0.occupied) ? "?" : "-"))" }.joined(separator: " ")
            return .failure("slot_empty", "slot \(slot) of strip \(track) is empty. Slots seen: \(names). If the mixer "
                + "insert area has scrolled, Logic hides names ('audio plug-in'); address an open window with `window` instead.")
        }
        var name = target.name ?? ""
        if genericSlotNames.contains(name.lowercased()) { name = pluginHint }  // nom masqué par Logic
        return .success(Target(
            track: track, slot: slot,
            stripName: Logic.stripName(strip),
            pluginName: name, slotElement: target.element
        ))
    }

    // MARK: - Fenêtre du plug-in

    enum Opened { case success(AXUIElement); case failure(String, String) }

    /// Une fenêtre de plug-in = un AXDialog qui porte le menu View (Editor/Controls) et un texte égal
    /// au nom du plug-in ; son titre est le nom de la piste.
    static func findWindow(app: AXUIElement, target: Target) -> AXUIElement? {
        // Sans nom de plug-in, sans titre de fenêtre et sans nom de piste, aucune fenêtre ouverte ne peut
        // être attribuée à cet emplacement (bug vu au test du 08/11 : la seule fenêtre ouverte, celle d'un
        // AUTRE plug-in, était prise). On laisse alors openWindow reconnaître la fenêtre qui apparaît.
        if target.pluginName.isEmpty && target.windowTitle == nil && target.stripName == nil { return nil }
        let candidates = windows(app).filter { w in
            isPluginWindow(w)
                && (target.windowTitle == nil || str(w, kAXTitleAttribute) == target.windowTitle)
                && (target.pluginName.isEmpty
                    || children(w).contains { str($0, kAXRoleAttribute) == "AXStaticText" && nameMatches(str($0, kAXValueAttribute), target.pluginName) })
        }
        if let name = target.stripName {
            // La fenêtre d'un plug-in a pour titre le nom de sa piste. Quand on connaît la tranche visée, on ne rend JAMAIS
            // une fenêtre d'un autre titre, même si c'est la seule ouverte : elle appartient à une autre piste, et un réglage
            // y serait écrit puis « vérifié » au mauvais endroit (relecture du 11/11/2026). Aucune ou plusieurs → nil, et
            // `openWindow` ouvre la bonne.
            // Un titre tronqué ne compte que s'il ne peut appartenir à AUCUNE autre tranche (deux pistes au long nom commun).
            let others = fastMixerStrips().map { str($0, kAXDescriptionAttribute) }.filter { $0 != name }
            let titled = candidates.filter { w in
                windowTitle(w, belongsTo: name) && (str(w, kAXTitleAttribute) == name || !others.contains { windowTitle(w, belongsTo: $0) })
            }
            return titled.count == 1 ? titled[0] : nil
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// Le titre d'une fenêtre de plug-in est le nom de la piste ; Logic peut tronquer l'un ou l'autre quand il est long.
    static func windowTitle(_ window: AXUIElement, belongsTo stripName: String) -> Bool {
        let title = str(window, kAXTitleAttribute)
        if title == stripName { return true }
        return min(title.count, stripName.count) >= 20 && (title.hasPrefix(stripName) || stripName.hasPrefix(title))
    }

    static func openWindow(app: AXUIElement, target: Target) async -> Opened {
        if let w = findWindow(app: app, target: target) {
            _ = AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            return .success(w)
        }
        guard let slotElement = target.slotElement else {
            return .failure("window_not_found", "no open plug-in window matches, and no slot was given to open one")
        }
        func pluginWindows() -> [AXUIElement] {
            windows(app).filter { str($0, kAXSubroleAttribute) == "AXDialog" && viewButton($0) != nil }
        }
        let before = pluginWindows()
        let attempts = Logic.openControls(of: slotElement)
        for (rank, element) in attempts.enumerated() {
            press(element)
            // Le bouton « open » d'abord, avec de la patience : la première ouverture d'un plug-in après le lancement de
            // Logic prend plusieurs secondes (mesuré le 11/11/2026 : échec à 1,5 s, fenêtre arrivée juste après).
            for _ in 0..<(rank == 0 ? 50 : 15) {
                try? await Task.sleep(for: .milliseconds(100))
                if let w = findWindow(app: app, target: target) { return .success(w) }
                // La fenêtre de plug-in qui vient d'apparaître après CETTE pression est celle de cet emplacement, quel que
                // soit le nom que la tranche affiche (Logic abrège : « St-Delay » pour « Stereo Delay »).
                let fresh = pluginWindows().filter { w in !before.contains { CFEqual($0, w) } }
                if fresh.count == 1 { return .success(fresh[0]) }
            }
        }
        return .failure("window_not_opened", "the plug-in window of '\(target.pluginName)' did not open (or several windows match: close the others)")
    }

    /// Le nom affiché dans l'emplacement d'une tranche n'est pas toujours celui de la fenêtre : Logic le tronque
    /// (« ValhallaRo » pour « ValhallaRoom ») ou l'abrège (« St-Delay » pour « Stereo Delay »). On accepte donc l'égalité,
    /// le début du nom, ou une abréviation : les lettres et chiffres de l'emplacement, dans l'ordre, à partir de la première.
    static func nameMatches(_ windowText: String, _ slotName: String) -> Bool {
        let t = windowText.trimmingCharacters(in: .whitespaces).lowercased()
        let n = slotName.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty, !n.isEmpty else { return false }
        if t == n || (n.count >= 4 && t.hasPrefix(n)) { return true }
        let full = t.filter { $0.isLetter || $0.isNumber }
        let short = n.filter { $0.isLetter || $0.isNumber }
        guard short.count >= 4, let first = short.first, full.first == first else { return false }
        var rest = Substring(full)
        for letter in short {
            guard let at = rest.firstIndex(of: letter) else { return false }
            rest = rest[rest.index(after: at)...]
        }
        return true
    }

    static func viewButton(_ window: AXUIElement) -> AXUIElement? {
        children(window).first { str($0, kAXRoleAttribute) == "AXMenuButton" && str($0, kAXDescriptionAttribute) == "view" }
    }

    /// Ouvre le menu View, presse l'élément voulu, et vérifie le titre du bouton.
    /// En vue Controls le bouton affiche « Controls » ; en vue Editor il affiche le zoom (« 100 % »),
    /// jamais « Editor » (mesuré le 08/11/2026). D'où le test « est / n'est pas Controls ».
    static func isInView(_ window: AXUIElement, _ title: String) -> Bool {
        guard let b = viewButton(window) else { return false }
        let isControls = str(b, kAXTitleAttribute) == "Controls"
        return title == "Controls" ? isControls : !isControls
    }

    static func viewName(_ window: AXUIElement) -> String? {
        guard let b = viewButton(window) else { return nil }
        return str(b, kAXTitleAttribute) == "Controls" ? "controls" : "editor"
    }

    static func switchView(_ window: AXUIElement, to title: String) async -> Bool {
        guard let button = viewButton(window) else { return false }
        if isInView(window, title) { return true }
        // Plug-in Apple : « Controls » / « Editor ». Plug-in tiers : « Controls » / <nom du plug-in>
        // (ex. « ValhallaRoom », mesuré le 08/11/2026). Pour l'éditeur graphique on prend donc
        // « Editor » s'il existe, sinon la première entrée qui n'est ni « Controls » ni un zoom.
        let item: AXUIElement?
        if title == "Controls" {
            item = await openMenuAndFind(button, itemTitle: "Controls")
        } else {
            item = await openMenuAndPick(button) { items in
                items.first { str($0, kAXTitleAttribute) == "Editor" }
                    ?? items.first {
                        let t = str($0, kAXTitleAttribute)
                        return !t.isEmpty && t != "Controls" && !t.hasSuffix("%")
                    }
            }
        }
        guard let item else { return false }
        press(item)
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(100))
            if isInView(window, title) { return true }
        }
        return false
    }

    static func openMenuAndPick(_ button: AXUIElement, choose: ([AXUIElement]) -> AXUIElement?) async -> AXUIElement? {
        // Un clavier qui ne se calme pas : on renonce plutôt que d'ouvrir un menu qui capterait les frappes.
        if await waitKeyboardQuiet() >= 89.5 { return nil }
        press(button)
        var menu: AXUIElement?
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(100))
            menu = children(button).first { str($0, kAXRoleAttribute) == "AXMenu" }
            if menu != nil { break }
        }
        guard let menu else { return nil }
        let items = children(menu).filter { str($0, kAXRoleAttribute) == "AXMenuItem" }
        if let chosen = choose(items) { return chosen }
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
        return nil
    }

    /// Ouvre le menu d'un bouton (AXPress), attend qu'un AXMenu enfant apparaisse et renvoie l'élément
    /// nommé ; si absent, ferme le menu et renvoie nil.
    static func openMenuAndFind(_ button: AXUIElement, itemTitle: String) async -> AXUIElement? {
        // Un clavier qui ne se calme pas : on renonce plutôt que d'ouvrir un menu qui capterait les frappes.
        if await waitKeyboardQuiet() >= 89.5 { return nil }
        press(button)
        var menu: AXUIElement?
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(100))
            menu = children(button).first { str($0, kAXRoleAttribute) == "AXMenu" }
            if menu != nil { break }
        }
        guard let menu else { return nil }
        let items = children(menu).filter { str($0, kAXRoleAttribute) == "AXMenuItem" }
        if let exact = items.first(where: { str($0, kAXTitleAttribute) == itemTitle })
            ?? items.first(where: { str($0, kAXTitleAttribute).caseInsensitiveCompare(itemTitle) == .orderedSame }) {
            return exact
        }
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
        return nil
    }

    static func menuTitles(_ button: AXUIElement) async -> [String]? {
        press(button)
        var menu: AXUIElement?
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(100))
            menu = children(button).first { str($0, kAXRoleAttribute) == "AXMenu" }
            if menu != nil { break }
        }
        guard let menu else { return nil }
        let titles = children(menu).filter { str($0, kAXRoleAttribute) == "AXMenuItem" }
            .map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
        return titles
    }

    // MARK: - Lignes de la vue Controls

    struct Row {
        let index: Int
        let name: String
        let kind: String  // slider | popup | checkbox | radio | section | unknown
        let slider: AXUIElement?
        let display: AXUIElement?
        let popup: AXUIElement?
        let checkbox: AXUIElement?
        let radios: [AXUIElement]

        var json: [String: Any] {
            var o: [String: Any] = ["name": name, "kind": kind]
            switch kind {
            case "slider":
                if let s = slider {
                    o["value"] = num(s, kAXValueAttribute) ?? NSNull()
                    o["min"] = num(s, kAXMinValueAttribute) ?? NSNull()
                    o["max"] = num(s, kAXMaxValueAttribute) ?? NSNull()
                }
                if let d = display { o["display"] = str(d, kAXValueAttribute) }
            case "popup":
                if let p = popup { o["value"] = str(p, kAXValueAttribute) }
            case "checkbox":
                if let c = checkbox { o["on"] = str(c, kAXValueAttribute) == "1" }
            case "radio":
                o["options"] = radios.map { str($0, kAXTitleAttribute) }
                o["value"] = radios.first { str($0, kAXValueAttribute) == "1" }.map { str($0, kAXTitleAttribute) } ?? NSNull()
            default:
                break
            }
            return o
        }
    }

    static func readRows(_ window: AXUIElement) -> [Row] {
        guard let scroll = children(window).first(where: { str($0, kAXRoleAttribute) == "AXScrollArea" }),
              let table = children(scroll).first(where: { str($0, kAXRoleAttribute) == "AXTable" }) else {
            return []
        }
        var rows: [Row] = []
        for (i, row) in children(table).enumerated() where str(row, kAXRoleAttribute) == "AXRow" {
            guard let cell = children(row).first(where: { str($0, kAXRoleAttribute) == "AXCell" }) else { continue }
            let items = children(cell)
            guard let labelEl = items.first(where: { str($0, kAXRoleAttribute) == "AXStaticText" }) else { continue }
            let rawLabel = str(labelEl, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let isLabel = rawLabel.hasSuffix(":")
            let name = isLabel ? String(rawLabel.dropLast()).trimmingCharacters(in: .whitespaces) : rawLabel
            let rest = items.filter { !CFEqual($0, labelEl) }
            let slider = rest.first { str($0, kAXRoleAttribute) == "AXSlider" }
            let display = rest.first { str($0, kAXRoleAttribute) == "AXGroup" }
            let popup = rest.first { str($0, kAXRoleAttribute) == "AXPopUpButton" }
            let checkbox = rest.first { str($0, kAXRoleAttribute) == "AXCheckBox" }
            let radios = rest.filter { str($0, kAXRoleAttribute) == "AXRadioButton" }
            let kind: String
            if slider != nil { kind = "slider" }
            else if popup != nil { kind = "popup" }
            else if checkbox != nil { kind = "checkbox" }
            else if !radios.isEmpty { kind = "radio" }
            else if !isLabel { kind = "section" }
            else { kind = "unknown" }
            rows.append(Row(index: i, name: name, kind: kind, slider: slider, display: display,
                            popup: popup, checkbox: checkbox, radios: radios))
        }
        return rows
    }

    static func matchRow(_ rows: [Row], _ wanted: String, allowPartial: Bool = true) -> Row? {
        let w = wanted.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: ":", with: "")
        let usable = rows.filter { $0.kind != "section" }
        let exact = usable.filter { $0.name.lowercased() == w }
        if exact.count == 1 { return exact[0] }
        if exact.count > 1 || !allowPartial { return nil }
        let partial = usable.filter { $0.name.lowercased().contains(w) }
        return partial.count == 1 ? partial[0] : nil
    }

    // MARK: - Écriture relue

    static func set(row: Row, params: [String: Value], target: Target, window: AXUIElement) async -> CallTool.Result {
        var out = base(target, window: window)
        out["param"] = row.name
        out["kind"] = row.kind
        out["before"] = row.json
        switch row.kind {
        case "slider":
            guard let slider = row.slider else { return fail("unreadable", "slider not readable") }
            if let target = doubleParamOrNil(params, "display", "display_value") {
                guard let display = row.display else {
                    return fail("no_display", "'\(row.name)' has no readable display text; use `value` (raw)")
                }
                let result = await bisectDisplay(slider: slider, display: display, target: target)
                out.merge(result) { $1 }
                out["after"] = await rereadRow(window, named: row.name)?.json ?? NSNull()
                return (result["verified"] as? Bool) == true ? ok(out) : unverified(out)
            }
            guard let value = doubleParamOrNil(params, "value", "raw") else {
                return fail("invalid_params", "slider '\(row.name)' needs `value` (raw units, see min/max) or `display` (displayed unit)")
            }
            let err = AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, NSNumber(value: value))
            let tolerance = max(0.51, abs(value) * 0.005)
            let after = await rereadRow(window, named: row.name) { r in
                r.slider.flatMap { num($0, kAXValueAttribute) }.map { abs($0 - value) <= tolerance } ?? false
            }
            let observed = after?.slider.flatMap { num($0, kAXValueAttribute) }
            out["ax_error"] = Int(err.rawValue)
            out["requested"] = value
            out["observed"] = observed ?? NSNull()
            out["after"] = after?.json ?? NSNull()
            let verified = observed.map { abs($0 - value) <= tolerance } ?? false
            out["verified"] = verified
            return verified ? ok(out) : unverified(out)
        case "popup":
            guard let popup = row.popup else { return fail("unreadable", "popup not readable") }
            let option = stringParam(params, "option", "value")
            guard !option.isEmpty else { return fail("invalid_params", "popup '\(row.name)' needs `option` (use `options` to list them)") }
            guard let item = await openMenuAndFind(popup, itemTitle: option) else {
                return fail("option_not_found", "'\(option)' is not a choice of '\(row.name)' (use `options`)")
            }
            press(item)
            let after = await rereadRow(window, named: row.name) { r in
                (r.popup.map { str($0, kAXValueAttribute) } ?? "").caseInsensitiveCompare(option) == .orderedSame
            }
            let observed = after?.popup.map { str($0, kAXValueAttribute) } ?? ""
            out["requested"] = option
            out["observed"] = observed
            out["after"] = after?.json ?? NSNull()
            let verified = observed.caseInsensitiveCompare(option) == .orderedSame
            out["verified"] = verified
            return verified ? ok(out) : unverified(out)
        case "radio":
            let option = stringParam(params, "option", "value")
            guard let radio = row.radios.first(where: { str($0, kAXTitleAttribute).caseInsensitiveCompare(option) == .orderedSame }) else {
                return fail("option_not_found", "'\(option)' is not a choice of '\(row.name)': "
                    + row.radios.map { str($0, kAXTitleAttribute) }.joined(separator: ", "))
            }
            press(radio)
            let after = await rereadRow(window, named: row.name) { r in
                (r.radios.first { str($0, kAXValueAttribute) == "1" }.map { str($0, kAXTitleAttribute) } ?? "")
                    .caseInsensitiveCompare(option) == .orderedSame
            }
            let observed = after?.radios.first { str($0, kAXValueAttribute) == "1" }.map { str($0, kAXTitleAttribute) } ?? ""
            out["requested"] = option
            out["observed"] = observed
            out["after"] = after?.json ?? NSNull()
            let verified = observed.caseInsensitiveCompare(option) == .orderedSame
            out["verified"] = verified
            return verified ? ok(out) : unverified(out)
        case "checkbox":
            guard let box = row.checkbox else { return fail("unreadable", "checkbox not readable") }
            guard let wantOn = boolParamOrNil(params, "on", "value", "enabled") else {
                return fail("invalid_params", "checkbox '\(row.name)' needs `on` (true/false)")
            }
            let isOn = str(box, kAXValueAttribute) == "1"
            if isOn != wantOn { press(box) }
            let after = await rereadRow(window, named: row.name) { r in
                r.checkbox.map { str($0, kAXValueAttribute) == "1" } == wantOn
            }
            let observed = after?.checkbox.map { str($0, kAXValueAttribute) == "1" }
            out["requested"] = wantOn
            out["observed"] = observed ?? NSNull()
            out["after"] = after?.json ?? NSNull()
            let verified = observed == wantOn
            out["verified"] = verified
            return verified ? ok(out) : unverified(out)
        default:
            return fail("not_writable", "'\(row.name)' is a \(row.kind) row: nothing to set")
        }
    }

    /// Relit la ligne par son NOM (la table est reconstruite quand certains paramètres changent, ex.
    /// Room Type : les index bougent et les éléments sont recréés), en attendant jusqu'à ~2 s que
    /// `done` soit vrai. Renvoie la dernière lecture.
    static func rereadRow(_ window: AXUIElement, named name: String, until done: (Row) -> Bool = { _ in true }) async -> Row? {
        var last: Row?
        for _ in 0..<10 {
            if let r = readRows(window).first(where: { $0.name == name }) {
                last = r
                if done(r) { return r }
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return last
    }

    /// Cherche la valeur brute du curseur dont l'affichage vaut `target` (unité affichée), par dichotomie en relisant le texte
    /// affiché ; suppose l'affichage monotone. Relecture du 11/11/2026 : l'ancienne version écrivait d'abord le MINIMUM puis le
    /// MAXIMUM (audible, et laissé au maximum si l'affichage du minimum, « -∞ dB », ne se lisait pas). Désormais : le sens se
    /// trouve par un petit pas autour de la valeur actuelle, « -∞ » se lit, et la valeur de départ est remise sur tout échec.
    static func bisectDisplay(slider: AXUIElement, display: AXUIElement, target: Double) async -> [String: Any] {
        func parseDisplay(_ text: String) -> Double? {
            if text.contains("∞") { return (text.contains("-") || text.contains("−")) ? -.infinity : .infinity }
            return parseNumber(text)
        }
        func readDisplay() -> Double? { parseDisplay(str(display, kAXValueAttribute)) }
        func setRaw(_ v: Double) async {
            _ = AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, NSNumber(value: v))
            try? await Task.sleep(for: .milliseconds(120))
        }
        guard let low = num(slider, kAXMinValueAttribute), let high = num(slider, kAXMaxValueAttribute), high > low,
              let original = num(slider, kAXValueAttribute), original.isFinite else {
            return ["verified": false, "error": "slider has no readable min, max or value"]
        }
        guard let startDisplay = readDisplay() else { return ["verified": false, "error": "display text is not numeric: nothing written"] }
        func failRestoring(_ why: String) async -> [String: Any] {
            await setRaw(original)
            return ["verified": false, "error": why + ": the parameter was put back to where it was", "observed_display_text": str(display, kAXValueAttribute)]
        }
        // Le sens : un petit pas depuis la valeur actuelle (1 %, puis 5 %, puis 20 % de la course).
        var increasing: Bool? = nil
        for fraction in [0.01, 0.05, 0.2] {
            let step = (high - low) * fraction
            let probe = original + step <= high ? original + step : original - step
            await setRaw(probe)
            guard let d = readDisplay() else { return await failRestoring("the display could not be read") }
            if d != startDisplay { increasing = (d > startDisplay) == (probe > original); break }
        }
        guard let increasing else { return await failRestoring("the display does not move") }
        let integral = high.rounded() == high && low.rounded() == low
        var lo = low, hi = high
        var best = (raw: original, disp: startDisplay, err: abs(startDisplay - target))
        for _ in 0..<32 {
            var mid = (lo + hi) / 2
            if integral { mid = mid.rounded() }
            if mid == lo || mid == hi { break }
            await setRaw(mid)
            guard let d = readDisplay() else { return await failRestoring("the display could not be read during the search") }
            let e = abs(d - target)
            if e < best.err { best = (mid, d, e) }
            if e <= abs(target) * 0.002 { break }
            if (d < target) == increasing { lo = mid } else { hi = mid }
        }
        // La dichotomie n'essaie jamais les deux bouts de la course : elle s'arrête quand le milieu touche un bord. Trouvé le
        // 04/12/2026 : « 0 dB », tout en bas du Gain de l'Adaptive Limiter, finissait à 0.1 dB et l'appel échouait ; « 12 dB »,
        // tout en haut, finissait à 11.9. Dès que la valeur trouvée n'est pas exacte ET qu'elle est voisine d'un bout de la course
        // (un pas pour un curseur à valeurs entières, 1 % de la course sinon), ce bout est essayé : la recherche y est déjà collée,
        // ce n'est pas un saut. Une valeur trouvée loin des bouts ne fait jamais écrire un bout (relecture du 04/12 : sinon un
        // réglage aux trois quarts pouvait écrire le maximum un instant, le saut audible que la relecture du 11/11 avait retiré).
        let tolerance = max(abs(target) * 0.02, 0.05)
        let neighbour = integral ? 1.0 : (high - low) * 0.01
        if best.err > 0 {
            for end in [low, high] where end != best.raw && abs(end - best.raw) <= neighbour {
                await setRaw(end)
                guard let d = readDisplay() else { return await failRestoring("the display could not be read during the search") }
                let e = abs(d - target)
                if e < best.err { best = (end, d, e) }
            }
        }
        await setRaw(best.raw)
        let final = readDisplay()
        let reached = final.map { abs($0 - target) <= tolerance } ?? false
        var out: [String: Any] = [
            "requested_display": target,
            "observed_display": final.map { $0.isFinite ? $0 as Any : str(display, kAXValueAttribute) as Any } ?? NSNull(),
            "observed_display_text": str(display, kAXValueAttribute),
            "raw": best.raw,
            "verified": reached,
        ]
        if !reached { out["hint"] = "the closest value the parameter reaches is shown: the requested one may be outside its range" }
        return out
    }


    static func parseNumber(_ text: String) -> Double? {
        // « 45 % », « 5000 Hz », « 2.50 s », « -12.0 dB », « 1,5 kHz »
        let cleaned = text.replacingOccurrences(of: ",", with: ".")
        var numberPart = ""
        var started = false
        for ch in cleaned {
            if ch.isNumber || ch == "." || (ch == "-" && !started) || ch == "+" {
                numberPart.append(ch); started = true
            } else if started { break }
        }
        guard var v = Double(numberPart) else { return nil }
        let lower = cleaned.lowercased()
        if lower.contains("khz") { v *= 1000 }
        return v
    }

    static func options(row: Row, target: Target, window: AXUIElement) async -> CallTool.Result {
        var out = base(target, window: window)
        out["param"] = row.name
        out["kind"] = row.kind
        switch row.kind {
        case "radio":
            out["options"] = row.radios.map { str($0, kAXTitleAttribute) }
            return ok(out)
        case "popup":
            guard let popup = row.popup, let titles = await menuTitles(popup) else {
                return fail("menu_not_opened", "the menu of '\(row.name)' did not open")
            }
            out["options"] = titles
            out["value"] = str(popup, kAXValueAttribute)
            return ok(out)
        default:
            return fail("no_options", "'\(row.name)' is a \(row.kind) row, it has no list of choices")
        }
    }

    // MARK: - Presets

    static func currentPreset(_ window: AXUIElement) -> String? {
        presetPopup(window).map { str($0, kAXValueAttribute) }
    }

    static func presetStepButton(_ window: AXUIElement, _ direction: String) -> AXUIElement? {
        for group in children(window) where str(group, kAXRoleAttribute) == "AXGroup" {
            if let b = children(group).first(where: { str($0, kAXDescriptionAttribute) == direction }) { return b }
        }
        return nil
    }

    static func preset(window: AXUIElement, target: Target, params: [String: Value]) async -> CallTool.Result {
        var out = base(target, window: window)
        let start = currentPreset(window) ?? ""
        out["preset_before"] = start
        let step = stringParam(params, "step", "direction").lowercased()
        let name = stringParam(params, "name", "preset")
        if !step.isEmpty {
            guard step == "next" || step == "previous",
                  let button = presetStepButton(window, step) else {
                return fail("invalid_params", "step must be next|previous")
            }
            press(button)
            try? await Task.sleep(for: .milliseconds(350))
            out["preset"] = currentPreset(window) ?? NSNull()
            out["verified"] = (currentPreset(window) ?? start) != start
            return ok(out)
        }
        guard !name.isEmpty else { return fail("invalid_params", "preset needs `name` or `step`") }
        if start.caseInsensitiveCompare(name) == .orderedSame {
            out["preset"] = start; out["steps"] = 0; out["verified"] = true
            return ok(out)
        }
        // On avance toujours vers « next » : la liste des presets boucle, et un chemin 'Catégorie > Preset' passe par le menu.
        let direction = "next"
        guard let button = presetStepButton(window, direction) else {
            return fail("preset_buttons_missing", "the header previous/next buttons were not found (header hidden?)")
        }
        let maxSteps = min(max(intParamOrNil(params, "max_steps") ?? 400, 1), 400)
        var seen: [String] = [start]
        let started = Date()
        var stepsTaken = 0
        var stoppedByUser = false
        for i in 1...maxSteps {
            // Logic est devant pendant les pas : une frappe de l'utilisateur arrête tout (relecture du 11/11/2026).
            if CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < Date().timeIntervalSince(started) { stoppedByUser = true; break }
            stepsTaken = i
            press(button)
            try? await Task.sleep(for: .milliseconds(220))
            let now = currentPreset(window) ?? ""
            if now.caseInsensitiveCompare(name) == .orderedSame {
                out["preset"] = now; out["steps"] = i; out["direction"] = direction; out["verified"] = true
                return ok(out)
            }
            if now == start && i > 1 { break }  // tour complet
            if seen.last != now { seen.append(now) }
        }
        // Pas trouvé : on revient au preset de départ par autant de pas en arrière (le plug-in n'est pas laissé sur un preset
        // pris au hasard).
        if (currentPreset(window) ?? "") != start, let back = presetStepButton(window, "previous") {
            for _ in 0..<stepsTaken {
                press(back)
                try? await Task.sleep(for: .milliseconds(220))
                if (currentPreset(window) ?? "") == start { break }
            }
        }
        out["preset"] = currentPreset(window) ?? NSNull()
        out["back_to_start"] = (currentPreset(window) ?? "") == start
        out["verified"] = false
        out["presets_seen"] = Array(seen.prefix(200))
        return unverified(out.merging(["error": stoppedByUser ? "the user started typing: stepping stopped before '\(name)' was reached" : "preset '\(name)' was not reached; see presets_seen"]) { $1 })
    }

    /// Le menu des presets (bouton de l'en-tête) est rattaché à la FENÊTRE du plug-in, pas au bouton
    /// (mesuré le 08/11/2026 : fenêtre.11) ; catégories (Ambiences, Halls…) = sous-menus.
    /// Le menu des presets de l'en-tête. ⚠️ Sur un plug-in à side chain (Compressor…), le menu « Side Chain »
    /// est AUSSI un AXPopUpButton de l'en-tête, et il vient en premier (mesuré le 08/11/2026) : on l'écarte.
    static func presetPopup(_ window: AXUIElement) -> AXUIElement? {
        children(window).first {
            str($0, kAXRoleAttribute) == "AXPopUpButton" && !str($0, kAXHelpAttribute).hasPrefix("Side Chain")
        }
    }

    static func openPresetMenu(window: AXUIElement, app: AXUIElement, segments: [String]) async -> (root: AXUIElement, menu: AXUIElement)? {
        guard let popup = presetPopup(window) else { return nil }
        press(popup)
        var opened = await visibleMenu(near: popup, app: app)
        if opened == nil {
            if await userBusy() { return nil }   // l'utilisateur tape : Logic ne passe pas devant
            await focusLogic(app); press(popup); opened = await visibleMenu(near: popup, app: app)
        }
        guard let root = opened else { return nil }
        var menu = root
        for segment in segments {
            guard let item = menuItem(in: menu, titled: segment), let sub = await openSubmenu(item) else {
                await cancelMenu(root, app: app)
                return nil
            }
            menu = sub
        }
        return (root, menu)
    }

    static func presetMenu(window: AXUIElement, app: AXUIElement, target: Target, path: String) async -> CallTool.Result {
        let segments = path.split(separator: ">").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let (root, menu) = await openPresetMenu(window: window, app: app, segments: segments) else {
            return fail("menu_walk_failed", "the preset menu did not open, or '\(path)' is not a category of it")
        }
        var out = base(target, window: window)
        out["path"] = segments.joined(separator: " > ")
        out["entries"] = itemTitles(menu).filter { segments.isEmpty ? !presetMenuCommands.contains($0) : true }
        _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
        return ok(out)
    }

    /// Commandes de la racine du menu des presets : jamais pressées par `preset` (« Delete » efface le
    /// preset, « Save As Default » écrase le réglage par défaut…). Revue de sécurité du 08/11/2026.
    static let presetMenuCommands: Set<String> = [
        "Setting", "Undo", "Redo", "Include Plug-in Undo Steps in Project Undo History", "Next", "Previous",
        "Copy", "Paste", "Load…", "Load...", "Save", "Save As…", "Save As...", "Save A Copy As…", "Save A Copy As...",
        "Save As Default", "Recall Default", "Delete",
    ]

    static func normalizedMenuTitle(_ t: String) -> String {
        t.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    static func presetByMenu(window: AXUIElement, app: AXUIElement, target: Target, path: String) async -> CallTool.Result {
        let segments = path.split(separator: ">").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        // Il faut au moins « Catégorie > Preset » : rien n'est jamais pressé à la racine du menu, où sont
        // les commandes (Delete, Save…), et aucun segment ne peut nommer une commande.
        guard segments.count >= 2, let leaf = segments.last else {
            return fail("invalid_params", "preset path must be 'Category > Preset' (see preset_menu)")
        }
        let deny = Set(presetMenuCommands.map { normalizedMenuTitle($0) })
        if let bad = segments.first(where: { deny.contains(normalizedMenuTitle($0)) }) {
            return fail("forbidden_menu_command", "'\(bad)' is a preset-menu command, not a preset: refused")
        }
        var out = base(target, window: window)
        out["preset_before"] = currentPreset(window) ?? NSNull()
        guard let (root, menu) = await openPresetMenu(window: window, app: app, segments: Array(segments.dropLast())) else {
            return fail("menu_walk_failed", "the preset menu did not open, or a category of '\(path)' is missing (see preset_menu)")
        }
        guard let item = menuItem(in: menu, titled: leaf) else {
            let offered = itemTitles(menu)
            _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
            return fail("preset_not_found", "'\(leaf)' is not in this menu level. Offered: " + offered.prefix(60).joined(separator: ", "))
        }
        press(item)
        var now = currentPreset(window) ?? ""
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(150))
            now = currentPreset(window) ?? ""
            if now.caseInsensitiveCompare(leaf) == .orderedSame { break }
        }
        out["requested"] = segments.joined(separator: " > ")
        out["preset"] = now
        let verified = now.caseInsensitiveCompare(leaf) == .orderedSame
        out["verified"] = verified
        return verified ? ok(out) : unverified(out)
    }

    // MARK: - Focus

    /// Un menu se ferme dès qu'une autre app passe devant (vu le 08/11 : une fenêtre Terminal a fermé le
    /// menu Setting). Avant chaque action par menu, on remet Logic au premier plan et on vérifie.
    @discardableResult
    static func focusLogic(_ app: AXUIElement) async -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(app, &pid) == .success,
              let running = NSRunningApplication(processIdentifier: pid) else { return false }
        // Revue du 10/11/2026 : `NSWorkspace.frontmostApplication` vient d'un cache qui vieillit dans un serveur sans boucle
        // d'événements (voir ProcessUtils.logicOwnsTheKeyboard). On demande au serveur de fenêtres ; NSWorkspace ne sert que de
        // secours quand la liste des fenêtres est illisible.
        func isFront() -> Bool {
            if let active = attr(app, kAXFrontmostAttribute) as? Bool { return active }   // Logic le dit lui-même, en direct
            if let front = frontPid() { return front == pid }
            return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }
        if isFront() { return true }
        lastServerActivation = Date()
        running.activate(options: [])
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(100))
            if isFront() { return true }
        }
        return false
    }

    // MARK: - Instrument par son nom (Bibliothèque, champ de recherche)

    /// Charge un patch de la Bibliothèque sur la piste SÉLECTIONNÉE, par le champ de recherche (valeur AX,
    /// aucune frappe), puis sélection AX de la ligne trouvée ; relu dans l'en-tête de la Bibliothèque.
    /// Mesuré le 08/11/2026 : `logic_tracks set_instrument` s'était perdu dans l'arbre (Sound Effects au lieu
    /// de Pad) ; cette voie a chargé « Warm Synth Pad » du premier coup. Les chemins AX de Logic bougent :
    /// tout est repéré par rôle + texte, jamais par position.
    static func instrumentCommand(params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "name", "patch", "preset").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return fail("invalid_params", "instrument needs `name` (e.g. 'Warm Synth Pad')") }
        guard let app = Logic.app() else {
            return fail("logic_not_running", "Logic Pro is not running or not reachable through Accessibility")
        }
        AXUIElementSetMessagingTimeout(app, 1.5)
        // Relecture du 11/11/2026 : Logic n'est plus passé devant d'emblée (les frappes de l'utilisateur y seraient parties), et
        // la fenêtre est celle du projet courant, pas la première fenêtre venue. Logic ne passe devant qu'au second essai, après
        // un clavier calme, et l'app de l'utilisateur est rendue aussitôt après.
        guard let main = Logic.mainWindow() else {
            return fail("main_window_missing", "Logic's main window was not found")
        }
        // 11/11/2026 : une fenêtre de Logic ouverte (« Download Missing Pack ») bloquait le chargement sans qu'il soit dit.
        if let open = alertWindow(app) {
            return unverified(describeDialog(open).merging(["tool": toolName, "command": "instrument", "error": "logic_dialog_open",
                                                            "hint": "a Logic dialog is open: answer it first (dialog), then load again"]) { $1 })
        }
        // `index` / `number` / `track_name` : la piste est sélectionnée PUIS chargée dans le même appel. Si la sélection échoue,
        // rien n'est chargé (le 11/11, une sélection ratée a fait tomber trois chargements sur la piste 0).
        if params["index"] != nil || params["number"] != nil || params["track_name"] != nil {
            var sel: [String: Value] = [:]
            if let v = params["index"] { sel["index"] = v }
            if let v = params["number"] { sel["number"] = v }
            if let v = params["track_name"] { sel["name"] = v }
            let selection = await trackSelectCommand(app: app, main: main, params: sel)
            guard selection.isError != true else { return selection }
        }
        func selectedTrackNames() -> [String] {
            Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
                .map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }
        }
        let trackBefore = selectedTrackNames()
        guard trackBefore.count == 1 else {
            return fail(trackBefore.isEmpty ? "no_track_selected" : "several_tracks_selected",
                        "instrument loads onto ONE selected track: give index (0-based, see tracks {}) or select exactly one track first")
        }
        // Logic 13 : le Browser remplace la Bibliothèque (voir Browser13.swift).
        if Logic.isVersion13OrLater {
            return await instrumentBrowser13(app: app, main: main, name: name, trackBefore: trackBefore[0], selectedTrackNames: selectedTrackNames)
        }
        var logicPid: pid_t = 0
        AXUIElementGetPid(app, &logicPid)
        let previousFront = activePid(logicApp: app, logicPid: logicPid)
        var broughtForward = false
        defer { if broughtForward { giveFrontBack(to: previousFront, logicPid: logicPid) } }
        func searchField() -> AXUIElement? {
            descendant(main, maxDepth: 9, where: {
                str($0, kAXSubroleAttribute) == "AXSearchField" && str($0, kAXHelpAttribute).contains("patches and presets")
            })
        }
        var field = searchField()
        var libraryOpenedByUs = false
        if field == nil, let button = descendant(main, maxDepth: 4, where: {
            str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == "Library"
        }) {
            libraryOpenedByUs = true
            press(button)  // ouvre la Bibliothèque
            for _ in 0..<15 where field == nil {
                try? await Task.sleep(for: .milliseconds(100))
                field = searchField()
            }
        }
        guard let field else { return fail("library_unavailable", "the Library search field was not found (Library closed?)") }
        // Le panneau = le premier ancêtre du champ qui contient des lignes de résultats (ou en contiendra).
        var pane: AXUIElement = field
        for _ in 0..<4 {
            guard let parent = parent(pane) else { break }
            pane = parent
            if descendant(pane, maxDepth: 6, where: { str($0, kAXRoleAttribute) == "AXTable" || str($0, kAXRoleAttribute) == "AXOutline" }) != nil { break }
        }
        func headerTexts() -> [String] {
            var out: [String] = []
            func walk(_ e: AXUIElement, depth: Int, insideRow: Bool) {
                let role = str(e, kAXRoleAttribute)
                let row = insideRow || role == "AXRow"
                if role == "AXStaticText", !row { let v = str(e, kAXValueAttribute); if !v.isEmpty { out.append(v) } }
                guard depth < 7 else { return }
                for c in children(e) { walk(c, depth: depth + 1, insideRow: row) }
            }
            walk(pane, depth: 0, insideRow: false)
            return out
        }
        func resultRows() -> [(row: AXUIElement, title: String)] {
            var rows: [(AXUIElement, String)] = []
            func walk(_ e: AXUIElement, depth: Int) {
                if str(e, kAXRoleAttribute) == "AXRow" {
                    let title = descendant(e, maxDepth: 3, where: { str($0, kAXRoleAttribute) == "AXStaticText" })
                        .map { str($0, kAXValueAttribute) } ?? ""
                    rows.append((e, title)); return
                }
                guard depth < 8 else { return }
                for c in children(e) { walk(c, depth: depth + 1) }
            }
            walk(pane, depth: 0)
            return rows
        }
        let before = headerTexts()
        // La liste ne se rafraîchit pas toujours si on remplace directement le texte (vu le 08/11 : elle est
        // restée sur la recherche précédente). On vide d'abord le champ, puis on écrit le nom ; 2 essais.
        var matches: [(row: AXUIElement, title: String)] = []
        var seen: [String] = []
        for attempt in 0..<2 {
            if attempt == 1 {
                if await userBusy() { return fail("user_busy", "the user is typing or clicking: Logic was not brought to the front for the second try, nothing loaded") }
                broughtForward = true
                await focusLogic(app)
                _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
            _ = AXUIElementPerformAction(field, "AXConfirm" as CFString)
            try? await Task.sleep(for: .milliseconds(250))
            _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, name as CFString)
            _ = AXUIElementPerformAction(field, "AXConfirm" as CFString)
            // Pas courts (12/11/2026, templates) : la liste répond d'ordinaire en moins de 200 ms.
            for _ in 0..<83 {
                try? await Task.sleep(for: .milliseconds(60))
                let rows = resultRows()
                seen = rows.map(\.title)
                matches = rows.filter { $0.title.caseInsensitiveCompare(name) == .orderedSame }
                if !matches.isEmpty { break }
            }
            if !matches.isEmpty { break }
        }
        guard let chosen = matches.first else {
            return fail("patch_not_found", "no Library result named '\(name)'. Results: " + seen.prefix(30).joined(separator: ", "))
        }
        _ = AXUIElementSetAttributeValue(chosen.row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        var after: [String] = []
        for _ in 0..<83 {
            try? await Task.sleep(for: .milliseconds(60))
            after = headerTexts()
            if after.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { break }
        }
        let headerShowsIt = after.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
        let headerHadIt = before.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
        // La piste elle-même : Logic lui donne le nom du patch, sauf si elle avait déjà un nom choisi.
        var trackAfter = selectedTrackNames()
        for _ in 0..<25 where trackAfter.first == trackBefore.first && trackBefore.first?.caseInsensitiveCompare(name) != .orderedSame {
            try? await Task.sleep(for: .milliseconds(60))
            trackAfter = selectedTrackNames()
        }
        let trackRenamed = trackAfter.first.map { $0.caseInsensitiveCompare(name) == .orderedSame } ?? false
        // Relecture du 11/11/2026 : l'en-tête de la Bibliothèque portait DÉJÀ le nom demandé (patch de la piste d'avant), le
        // chargement était dit fait alors que rien n'avait changé sur la piste. Un en-tête inchangé ne prouve donc rien seul.
        let loaded = trackRenamed || (headerShowsIt && !headerHadIt)
        var out: [String: Any] = [
            "tool": toolName, "requested": name, "exact_matches": matches.count,
            "library_header_before": Array(before.prefix(4)), "library_header_after": Array(after.prefix(4)),
            "track_before": trackBefore.first ?? "", "track_after": trackAfter.first ?? "",
            "verify_source": trackRenamed ? "track_name" : "library_header_patch_name",
            "note": "loads onto the track that was SELECTED",
        ]
        out["verified"] = loaded
        if !loaded {
            out["hint"] = headerHadIt ? "the Library already showed '\(name)' before the load and the track's name did not change: the patch may not have been loaded on this track (read it with tracks {} or mixer {})"
                                      : "'\(name)' was not read back on the track nor in the Library header"
        }
        if let open = alertWindow(app) {
            out["dialog"] = describeDialog(open)
            out["hint"] = "Logic asks a question after loading (missing sounds?): read it and answer with dialog; it is never answered automatically"
            out["verified"] = false
            return unverified(out)
        }
        // La Bibliothèque est rendue comme elle était : recherche vidée (sinon ses résultats remplacent le navigateur, mesuré le
        // 11/11/2026), et volet remasqué si c'est nous qui l'avons ouvert. Vider la recherche ne change pas le patch chargé.
        if let field = searchField(), !str(field, kAXValueAttribute).isEmpty {
            _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
            _ = AXUIElementPerformAction(field, "AXConfirm" as CFString)
            try? await Task.sleep(for: .milliseconds(150))
        }
        if libraryOpenedByUs, let button = descendant(main, maxDepth: 4, where: { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == "Library" }),
           (attr(button, kAXValueAttribute) as? Int) == 1 {
            press(button)
        }
        return loaded ? ok(out) : unverified(out)
    }

    // MARK: - Réglages de tranche (bouton « Setting »)

    /// Le menu du bouton Setting n'est PAS enfant du bouton : c'est un AXMenu à la racine de l'app
    /// (mesuré le 08/11/2026). Les sous-menus s'ouvrent en pressant l'élément, comme le menu d'insert.
    static func stripSettingCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        guard let track = intParamOrNil(params, "track", "strip", "index"), track >= 0 else {
            return fail("invalid_params", "\(command) requires `track` (mixer strip index, Int >= 0)")
        }
        // Validation AVANT toute action d'interface (revue du 08/11/2026).
        let path = stringParam(params, "path", "name").split(separator: ">")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if command == "strip_setting" {
            // Au moins « Catégorie > Réglage » : la racine du menu Setting porte des commandes destructrices
            // (Reset Channel Strip, Remove All Effect Plug-ins, Delete Channel Strip Setting…), jamais pressées ici.
            guard path.count >= 2 else { return fail("invalid_params", "strip_setting needs `path` 'Category > Setting' (see strip_menu)") }
            let rootCommands: Set<String> = [
                "Next Channel Strip Setting", "Previous Channel Strip Setting", "Copy Channel Strip Setting",
                "Paste Channel Strip Setting", "Paste Plug-ins Only", "Paste Sends Only", "Bypass All Effect Plug-ins",
                "Remove Bypassed Plug-ins", "Remove Empty Insert Slots", "Remove All Effect Plug-ins", "Remove All Sends",
                "Reset Channel Strip", "Save Channel Strip Setting as…", "Save as Performance…", "Delete Channel Strip Setting",
            ]
            let deny = Set(rootCommands.map { normalizedMenuTitle($0) })
            if let bad = path.first(where: { deny.contains(normalizedMenuTitle($0)) }) {
                return fail("forbidden_menu_command", "'\(bad)' is a Setting-menu command, not a channel strip setting: refused")
            }
            guard case .value(true) = strictBoolParam(params, "confirmed") else {
                return fail("confirmation_required", "strip_setting replaces the plug-ins of strip \(track): call again with confirmed: true")
            }
        }
        guard let app = Logic.app() else {
            return fail("logic_not_running", "Logic Pro is not running or not reachable through Accessibility")
        }
        AXUIElementSetMessagingTimeout(app, 1.5)
        let strips = fastMixerStrips()
        guard !strips.isEmpty else {
            return fail("mixer_not_visible", "the Mixer is not visible: call panel {name: 'Mixer', on: true} first")
        }
        guard track >= 0, track < strips.count else { return fail("track_out_of_range", "\(strips.count) visible strips") }
        let strip = strips[track]
        guard let button = descendant(strip, maxDepth: 6, where: {
            str($0, kAXRoleAttribute) == "AXButton"
                && (str($0, kAXDescriptionAttribute) == "setting" || str($0, kAXHelpAttribute).hasPrefix("Setting button"))
        }) else {
            return fail("setting_button_missing", "no Setting button found on strip \(track)")
        }
        var out: [String: Any] = ["tool": toolName, "track": track,
                                  "strip_name": Logic.stripName(strip) ?? NSNull(),
                                  "setting_before": settingTitle(button)]
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: Logic was not brought to the front, the Setting menu was not opened") }
        await focusLogic(app)
        press(button)
        var opened = await visibleMenu(near: button, app: app)
        if opened == nil {  // une autre app a pu passer devant : on reprend le focus, un seul nouvel essai
            if await userBusy() { return fail("user_busy", "the user is typing or clicking: the Setting menu was not opened again") }
            await focusLogic(app)
            press(button)
            opened = await visibleMenu(near: button, app: app)
        }
        guard var menu = opened else {
            return fail("menu_not_opened", "the Setting menu did not open (Logic was refocused once)")
        }
        let root = menu
        let walk = command == "strip_menu" ? path : Array(path.dropLast())
        for segment in walk {
            guard let item = menuItem(in: menu, titled: segment) else {
                let offered = itemTitles(menu)
                _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
                return fail("segment_not_found", "'\(segment)' is not in this menu level. Offered: " + offered.joined(separator: ", "))
            }
            guard let sub = await openSubmenu(item) else {
                _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
                return fail("submenu_not_opened", "the submenu '\(segment)' did not open")
            }
            menu = sub
        }
        if command == "strip_menu" {
            out["path"] = path.joined(separator: " > ")
            out["entries"] = children(menu).filter { str($0, kAXRoleAttribute) == "AXMenuItem" }.compactMap { item -> [String: Any]? in
                let t = str(item, kAXTitleAttribute)
                guard !t.isEmpty else { return nil }
                let hasSub = children(item).contains { str($0, kAXRoleAttribute) == "AXMenu" } || !str(item, "AXMenuItemMarkChar").isEmpty
                return ["title": t, "enabled": str(item, kAXEnabledAttribute) != "0", "submenu_hint": hasSub]
            }
            _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
            return ok(out)
        }
        let leaf = path[path.count - 1]
        guard let item = menuItem(in: menu, titled: leaf) else {
            let offered = itemTitles(menu)
            _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
            return fail("setting_not_found", "'\(leaf)' is not in this menu level. Offered: " + offered.joined(separator: ", "))
        }
        let insertsBefore = Logic.insertSlots(of: strip)
            .filter(\.occupied).map { $0.name ?? "?" }
        press(item)
        // Logic RECONSTRUIT la tranche en chargeant un réglage (l'élément d'avant devient périmé) et renomme
        // la piste du nom du réglage (vu le 08/11/2026 : « Bright Vocal », 6 inserts). On relit donc la
        // tranche à neuf, par son index, jusqu'à voir le nouveau nom ou une chaîne d'inserts changée.
        var nameAfter: String?
        var insertsAfter: [String] = insertsBefore
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(250))
            let stripsNow = fastMixerStrips()
            guard track < stripsNow.count else { continue }
            let fresh = stripsNow[track]
            nameAfter = Logic.stripName(fresh)
            insertsAfter = Logic.insertSlots(of: fresh)
                .filter(\.occupied).map { $0.name ?? "?" }
            if nameAfter?.caseInsensitiveCompare(leaf) == .orderedSame || insertsAfter != insertsBefore { break }
        }
        out["requested"] = path.joined(separator: " > ")
        out["inserts_before"] = insertsBefore
        out["inserts_after"] = insertsAfter
        out["strip_name_after"] = nameAfter ?? NSNull()
        let renamed = nameAfter?.caseInsensitiveCompare(leaf) == .orderedSame
        let verified = renamed || insertsAfter != insertsBefore
        out["verified"] = verified
        out["verify_source"] = renamed ? "strip_renamed_to_setting" : (verified ? "insert_chain_changed" : "no_change_observed")
        return verified ? ok(out) : unverified(out)
    }

    static func settingTitle(_ button: AXUIElement) -> String {
        let t = str(button, kAXTitleAttribute)
        return t.isEmpty ? str(button, kAXValueAttribute) : t
    }

    /// Le menu du bouton Setting est rattaché DANS la fenêtre principale, à côté du mixer
    /// (chemin mesuré le 08/11/2026 : fenêtre.8.1.8), pas à la racine de l'app. On remonte donc les
    /// parents du bouton et on cherche un AXMenu visible parmi leurs enfants, puis à la racine.
    static func visibleMenu(near button: AXUIElement, app: AXUIElement) async -> AXUIElement? {
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(100))
            var node: AXUIElement? = button
            for _ in 0..<7 {
                guard let current = node else { break }
                if let m = children(current).first(where: { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }) { return m }
                node = parent(current)
            }
            if let m = children(app).first(where: { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }) { return m }
        }
        return nil
    }

    static func isOnScreen(_ e: AXUIElement) -> Bool {
        var size = CGSize.zero
        size = sizeOf(e)
        return size.width > 1 && size.height > 1
    }

    static func menuItem(in menu: AXUIElement, titled title: String) -> AXUIElement? {
        let items = children(menu).filter { str($0, kAXRoleAttribute) == "AXMenuItem" }
        return items.first { str($0, kAXTitleAttribute) == title }
            ?? items.first { str($0, kAXTitleAttribute).caseInsensitiveCompare(title) == .orderedSame }
    }

    static func itemTitles(_ menu: AXUIElement) -> [String] {
        children(menu).filter { str($0, kAXRoleAttribute) == "AXMenuItem" }.map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
    }

    static func openSubmenu(_ item: AXUIElement) async -> AXUIElement? {
        func sub() -> AXUIElement? { children(item).first { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) } }
        if let m = sub() { return m }
        // Revue de sécurité (08/11/2026) : seul un élément qui PORTE un sous-menu (un AXMenu enfant, même
        // fermé, de taille 0) peut être pressé pour descendre. Une commande (Delete, Reset Channel Strip…)
        // n'en a pas : elle n'est jamais pressée pendant la descente.
        guard children(item).contains(where: { str($0, kAXRoleAttribute) == "AXMenu" }) else { return nil }
        press(item)
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(100))
            if let m = sub() { return m }
        }
        return nil
    }

    static func descendant(_ e: AXUIElement, maxDepth: Int, where match: (AXUIElement) -> Bool) -> AXUIElement? {
        if match(e) { return e }
        guard maxDepth > 0 else { return nil }
        for c in children(e) {
            if let found = descendant(c, maxDepth: maxDepth - 1, where: match) { return found }
        }
        return nil
    }

    // MARK: - Résultats

    static func base(_ target: Target, window: AXUIElement?) -> [String: Any] {
        var o: [String: Any] = [
            "tool": toolName, "track": target.track, "slot": target.slot,
            "plugin": target.pluginName, "strip_name": target.stripName ?? NSNull(),
        ]
        if let window {
            let title = str(window, kAXTitleAttribute)
            if let shown = children(window).filter({ str($0, kAXRoleAttribute) == "AXStaticText" }).map({ str($0, kAXValueAttribute) })
                .first(where: { !$0.isEmpty && $0 != title && !$0.hasSuffix(":") }) {
                o["plugin"] = shown
            }
            o["window"] = title
            o["view"] = viewName(window) ?? NSNull()
            o["preset"] = currentPreset(window) ?? NSNull()
        }
        return o
    }
}
