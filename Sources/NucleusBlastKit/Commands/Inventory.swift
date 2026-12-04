import AppKit
import ApplicationServices
import Foundation
import MCP

/// Ce que ce Mac a à offrir, lu en direct, et le réglage d'une bande d'égaliseur.
///
/// - `plugin_list` lit le menu des plug-ins d'un emplacement d'effet : les catégories d'Apple, puis les Audio Units
///   installés sur CE Mac, par fabricant. Rien n'est embarqué dans le serveur : la liste est toujours celle de la machine.
/// - `eq_band` règle une bande du Channel EQ en hertz, en décibels et en Q, sans connaître le nom de chaque paramètre.
extension Nucleus {
    static let inventoryCommands: Set<String> = ["plugin_list", "eq_band"]

    static func inventoryCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        guard let app = Logic.app(), let main = Logic.mainWindow() else {
            return fail("logic_not_running", "Logic Pro is not running or its project window is not reachable (see health {})")
        }
        AXUIElementSetMessagingTimeout(app, 2.5)
        if let blocked = openDialogRefusal(app, command: command) { return blocked }
        switch command {
        case "plugin_list": return await pluginListCommand(app: app, main: main, params: params)
        case "eq_band": return await eqBandCommand(params: params)
        default: return fail("unknown_command", command)
        }
    }

    /// Presse un emplacement d'effet et rend la racine du menu des plug-ins qui s'ouvre (celle qui propose « Dynamics »
    /// ou « No Plug-in » : un sous-menu peut s'ouvrir tout seul sous la souris).
    static func openInsertMenu(app: AXUIElement, opener: AXUIElement) async -> AXUIElement? {
        press(opener)
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            var candidates: [AXUIElement] = []
            var node: AXUIElement? = opener
            for _ in 0..<8 {
                guard let current = node else { break }
                candidates += descendants(current, maxDepth: 2) { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }
                node = parent(current)
            }
            candidates += descendants(app, maxDepth: 3) { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }
            if let root = candidates.first(where: { let titles = itemTitles($0); return titles.contains("Dynamics") || titles.contains("No Plug-in") }) { return root }
        }
        return nil
    }

    static func pluginListCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let path = stringParam(params, "path").components(separatedBy: ">").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let deep = boolParamOrNil(params, "deep") == true
        let strips = fastMixerStrips()
        guard !strips.isEmpty else { return fail("mixer_not_visible", "the Mixer is not visible: call panel {name: 'Mixer', on: true} first") }
        // N'importe quel emplacement d'effet VIDE fait l'affaire : le menu est le même partout. Rien n'y est choisi.
        var opener: AXUIElement? = nil
        if let track = intParamOrNil(params, "track"), track >= 0, track < strips.count {
            opener = Logic.insertSlots(of: strips[track]).first { !$0.occupied }?.element
        } else {
            for strip in strips { if let slot = Logic.insertSlots(of: strip).first(where: { !$0.occupied }) { opener = slot.element; break } }
        }
        guard let opener else { return fail("slot_not_found", "no empty audio effect slot was found to read the plug-in menu from") }
        guard let root = await openInsertMenu(app: app, opener: opener) else {
            // Un menu ouvert en retard capterait les frappes : on le cherche encore un instant et on le referme.
            try? await Task.sleep(for: .milliseconds(600))
            for late in descendants(app, maxDepth: 3, { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }) { await cancelMenu(late, app: app) }
            return fail("menu_not_opened", "the plug-in menu did not open")
        }
        let result = await readPluginMenu(app: app, root: root, path: path, deep: deep)
        await cancelMenu(root, app: app)
        return result
    }

    /// Lit le menu des plug-ins ouvert (sans rien y choisir). Le menu est refermé par l'appelant sur tous les chemins.
    static func readPluginMenu(app: AXUIElement, root: AXUIElement, path: [String], deep: Bool) async -> CallTool.Result {
        let started = Date()
        /// Une touche frappée depuis le début de l'appel irait dans le menu ouvert : on s'arrête.
        func keyPressedSinceStart() -> Bool {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < Date().timeIntervalSince(started)
        }
        var current = root
        for segment in path {
            guard let item = menuItem(in: current, titled: segment) else {
                return fail("path_not_found", "'\(segment)' is not in this menu level. Offered: " + itemTitles(current).prefix(60).joined(separator: ", "))
            }
            guard let sub = await openSubmenu(item) else { return fail("not_a_category", "'\(segment)' has no submenu: it is a plug-in (or a channel format), not a category") }
            current = sub
        }
        func rows(_ menu: AXUIElement) -> [(title: String, item: AXUIElement, hasSubmenu: Bool)] {
            children(menu).filter { str($0, kAXRoleAttribute) == "AXMenuItem" && !str($0, kAXTitleAttribute).isEmpty }
                .map { (str($0, kAXTitleAttribute), $0, children($0).contains { str($0, kAXRoleAttribute) == "AXMenu" }) }
        }
        let formats: Set<String> = ["Stereo", "Mono", "Dual Mono", "Mono->Stereo", "Mono→Stereo", "Multi Mono"]
        var entries: [[String: Any]] = []
        var read = 0
        for row in rows(current) where row.title != "No Plug-in" {
            var entry: [String: Any] = ["title": row.title]
            if keyPressedSinceStart() {
                return fail("user_busy", "a key was pressed while the plug-in menu was open: the menu was closed and the reading stopped")
            }
            if row.hasSubmenu, deep, read < 40, let sub = await openSubmenu(row.item) {
                // Un cran plus bas : les plug-ins d'une catégorie, ou les formats de canal d'un plug-in.
                read += 1
                let below = rows(sub).map(\.title)
                if Set(below).isSubset(of: formats) { entry["kind"] = "plug-in"; entry["formats"] = below }
                else { entry["kind"] = "category"; entry["contains"] = below }
            } else {
                entry["kind"] = row.hasSubmenu ? "category or plug-in" : "plug-in"
            }
            entries.append(entry)
        }
        var o: [String: Any] = ["tool": toolName, "command": "plugin_list", "path": path.joined(separator: " > "), "count": entries.count, "entries": entries]
        o["note"] = path.isEmpty
            ? "the root of the plug-in menu, read live on this Mac: Apple's categories, then 'Audio Units' (third-party, by maker). Give path: 'Dynamics' or 'Audio Units > <maker>' to go down; deep: true also reads one level below each entry. Use a full path with insert"
            : "read live. An entry whose only children are channel formats (Stereo, Mono…) is a plug-in: its path works with insert"
        return ok(o)
    }

    // MARK: - eq_band

    /// Les huit bandes du Channel EQ, du grave à l'aigu, avec le début du nom de leurs paramètres.
    static let eqBands: [(key: String, label: String)] = [
        ("low_cut", "Low Cut"), ("low_shelf", "Low Shelf"), ("peak1", "Peak 1"), ("peak2", "Peak 2"),
        ("peak3", "Peak 3"), ("peak4", "Peak 4"), ("high_shelf", "High Shelf"), ("high_cut", "High Cut"),
    ]

    static func eqBandCommand(params: [String: Value]) async -> CallTool.Result {
        // La bande : son nom (« peak2 », « low shelf »…) ou son rang de 1 à 8, du grave à l'aigu.
        let wanted = stringParam(params, "band").lowercased().replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "peak_", with: "peak")
        var band = eqBands.first { $0.key == wanted }
        if band == nil, let n = Int(wanted), (1...8).contains(n) { band = eqBands[n - 1] }
        guard let band else {
            return fail("invalid_params", "eq_band needs band: " + eqBands.map(\.key).joined(separator: " | ") + " (or 1…8, low to high), with track + slot (or window) of a Channel EQ")
        }
        let address = params.filter { ["track", "slot", "window", "plugin", "strip", "insert"].contains($0.key) }
        // Ce qu'on demande d'écrire, dans l'ordre : marche / arrêt, fréquence (Hz), gain (dB), Q, pente.
        var writes: [(param: String, key: String, value: Value)] = []
        if let on = boolParamOrNil(params, "on") { writes.append(("\(band.label) On/Off", "on", .bool(on))) }
        if let hz = doubleParamOrNil(params, "frequency", "hz") { writes.append(("\(band.label) Frequency", "display", .double(hz))) }
        if let db = doubleParamOrNil(params, "gain", "db") {
            guard !band.key.hasSuffix("_cut") else { return fail("invalid_params", "\(band.label) is a filter: it has a slope, not a gain") }
            writes.append(("\(band.label) Gain", "display", .double(db)))
        }
        if let q = doubleParamOrNil(params, "q") { writes.append(("\(band.label) Q-Factor", "display", .double(q))) }
        let slope = stringParam(params, "slope")
        if !slope.isEmpty {
            guard band.key.hasSuffix("_cut") else { return fail("invalid_params", "only low_cut and high_cut have a slope") }
            writes.append(("\(band.label) Slope", "option", .string(slope)))
        }
        var o: [String: Any] = ["tool": toolName, "command": "eq_band", "band": band.key]
        if writes.isEmpty {
            // Lecture : les paramètres de cette bande, tels que Logic les affiche.
            var readParams = address
            readParams["filter"] = .string(band.label)
            let listed = await pluginCommand(command: "params", params: readParams)
            guard listed.isError != true else { return listed }
            let object = outcome(of: listed).object
            o["plugin"] = object["plugin"] ?? NSNull()
            o["params"] = object["params"] ?? []
            o["note"] = "read only: give on, frequency (Hz), gain (dB), q or slope, with confirmed: true"
            return ok(o)
        }
        guard case .value(true) = strictBoolParam(params, "confirmed") else {
            return fail("confirmation_required", "eq_band changes the equaliser: call again with confirmed: true")
        }
        var results: [[String: Any]] = []
        var problems: [String] = []
        for write in writes {
            var setParams = address
            setParams["param"] = .string(write.param)
            setParams[write.key] = write.value
            setParams["confirmed"] = .bool(true)
            let result = await pluginCommand(command: "set", params: setParams)
            let read = outcome(of: result)
            var row: [String: Any] = ["param": write.param, "success": read.success, "verified": read.verified]
            if let after = read.object["after"] as? [String: Any] { row["after"] = after["display"] ?? after["value"] ?? NSNull() }
            if let before = read.object["before"] as? [String: Any] { row["before"] = before["display"] ?? before["value"] ?? NSNull() }
            if !read.success || !read.verified { problems.append("\(write.param): \((read.object["hint"] as? String) ?? read.error)") }
            if o["plugin"] == nil { o["plugin"] = read.object["plugin"] ?? NSNull() }
            results.append(row)
            // Si le premier réglage ne trouve pas son paramètre, ce n'est pas un Channel EQ : inutile d'insister.
            if !read.success, read.error == "param_not_found" || read.error == "slot_empty" || read.error == "window_not_opened" { break }
        }
        o["changes"] = results
        return problems.isEmpty ? ok(o) : unverified(o.merging(["hint": problems.joined(separator: " ; ")]) { $1 })
    }
}
