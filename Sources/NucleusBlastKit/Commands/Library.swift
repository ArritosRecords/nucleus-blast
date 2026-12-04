import AppKit
import ApplicationServices
import Foundation
import MCP

/// Parcourir la Bibliothèque de Logic.
///
/// La Bibliothèque est un navigateur en colonnes : catégories, sous-catégories, puis patches. Choisir une catégorie ne fait
/// que révéler la colonne suivante ; choisir un PATCH le charge sur la piste sélectionnée et remplace ses plug-ins. Cette
/// commande entre donc librement dans les dossiers et ne touche jamais un patch sans `load: true` et `confirmed: true`.
///
/// - `library {}` : ce que le volet montre (filtre, colonnes, chemin ouvert).
/// - `library {path: 'Synthesizer/Pad'}` : entre dans le dossier et liste son contenu ; sur un patch, dit qu'il existe.
/// - `library {path: '…/Warm Pad', load: true, confirmed: true}` : charge ce patch sur la piste sélectionnée.
/// - `library {scan: 'panel' | 'disk' | 'both'}` : tout l'arbre, lu dans le volet et/ou dans les dossiers de patches.
extension Nucleus {
    struct LibraryColumn {
        let list: AXUIElement
        let rows: [AXUIElement]
        var names: [String] { rows.map { Nucleus.str($0, kAXValueAttribute) } }
    }

    static func libraryBrowser(_ main: AXUIElement) -> AXUIElement? {
        descendant(main, maxDepth: 10, where: { str($0, kAXRoleAttribute) == "AXBrowser" && str($0, kAXDescriptionAttribute) == "Library" })
    }

    /// Les colonnes du navigateur, de gauche à droite, avec leurs lignes.
    static func libraryColumns(_ browser: AXUIElement) -> [LibraryColumn] {
        var columns: [LibraryColumn] = []
        for outer in children(browser) where str(outer, kAXRoleAttribute) == "AXScrollArea" {
            for inner in children(outer) where str(inner, kAXRoleAttribute) == "AXScrollArea" {
                guard let list = children(inner).first(where: { str($0, kAXRoleAttribute) == "AXList" }) else { continue }
                columns.append(LibraryColumn(list: list, rows: children(list).filter { str($0, kAXRoleAttribute) == "AXStaticText" }))
            }
        }
        return columns
    }

    /// Une ligne est un dossier quand son aide parle de catégorie ; sinon c'est un élément à charger (patch, réglage).
    static func libraryRowIsFolder(_ row: AXUIElement) -> Bool {
        let help = str(row, kAXHelpAttribute).lowercased()
        return help.contains("category") || help.contains("folder")
    }

    static func librarySelectedName(_ column: LibraryColumn) -> String? {
        guard let selected = attr(column.list, kAXSelectedChildrenAttribute) as? [AXUIElement], let first = selected.first else { return nil }
        let name = str(first, kAXValueAttribute)
        return name.isEmpty ? nil : name
    }

    static func libraryDescribe(_ browser: AXUIElement, itemLimit: Int = 400) -> [[String: Any]] {
        libraryColumns(browser).enumerated().map { index, column in
            var o: [String: Any] = ["column": index, "count": column.rows.count,
                                    "items": column.rows.prefix(itemLimit).map { row -> [String: Any] in
                                        ["name": str(row, kAXValueAttribute), "kind": libraryRowIsFolder(row) ? "folder" : "patch"]
                                    }]
            if let selected = librarySelectedName(column) { o["selected"] = selected }
            if column.rows.count > itemLimit { o["truncated"] = true }
            return o
        }
    }

    /// Choisit un DOSSIER dans une colonne, puis attend que la colonne suivante montre son contenu.
    static func libraryEnter(_ browser: AXUIElement, column index: Int, name: String) async -> Bool {
        let columns = libraryColumns(browser)
        guard columns.indices.contains(index), let row = columns[index].rows.first(where: { str($0, kAXValueAttribute) == name }),
              libraryRowIsFolder(row) else { return false }
        if librarySelectedName(columns[index]) == name, libraryColumns(browser).count > index + 1 { return true }
        let before = columns.count > index + 1 ? columns[index + 1].names : []
        AXUIElementSetAttributeValue(columns[index].list, kAXSelectedChildrenAttribute as CFString, [row] as CFArray)
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            let now = libraryColumns(browser)
            guard now.indices.contains(index), librarySelectedName(now[index]) == name else { continue }
            // La colonne suivante existe et a changé (ou était déjà celle de ce dossier).
            if now.count > index + 1, !now[index + 1].rows.isEmpty, now[index + 1].names != before || before.isEmpty { return true }
        }
        let now = libraryColumns(browser)
        return now.indices.contains(index) && librarySelectedName(now[index]) == name
    }

    static func libraryCommand(params: [String: Value]) async -> CallTool.Result {
        // Le parcours par le disque ne demande pas Logic.
        let scan = stringParam(params, "scan", "mode").lowercased()
        if params["scan"] != nil || params["mode"] != nil {
            guard ["panel", "ax", "disk", "both", "true"].contains(scan) || params["scan"]?.boolValue == true else {
                return fail("invalid_params", "library scan: 'panel' (what the Library shows) | 'disk' (patch files on this Mac) | 'both'")
            }
        }
        let scanMode: String? = (params["scan"] == nil && params["mode"] == nil) ? nil : (scan == "ax" || scan == "true" || scan.isEmpty ? "panel" : scan)
        if scanMode == "disk" { return ok(libraryDiskScan(params: params).merging(["tool": toolName, "command": "library", "scan": "disk"]) { $1 }) }

        guard let app = Logic.app(), let main = Logic.mainWindow() else {
            return fail("logic_not_running", "Logic Pro is not running or its project window is not reachable (see health {}); library {scan: 'disk'} works without Logic")
        }
        AXUIElementSetMessagingTimeout(app, 2.5)
        if let blocked = openDialogRefusal(app, command: "library") { return blocked }
        let rawPath = stringParam(params, "path", "resolve").trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = rawPath.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let wantsLoad = boolParamOrNil(params, "load") == true
        if wantsLoad {
            guard !segments.isEmpty else { return fail("invalid_params", "library load: true needs path: 'Category/…/Patch name'") }
            guard isConfirmed(params) else {
                return fail("confirmation_required", "loading a patch REPLACES the instrument and plug-ins of the selected track: call again with confirmed: true")
            }
        }
        // Logic 13 (15/11/2026) : plus de Bibliothèque en colonnes, un Browser à étiquettes (Browser13.swift).
        if Logic.isVersion13OrLater {
            return await library13Command(app: app, main: main, params: params, segments: segments, wantsLoad: wantsLoad, scanMode: scanMode)
        }

        // Le volet doit être affiché pour être lu ; s'il était masqué on le remet comme il était (sauf après un chargement).
        var o_searchCleared = false
        var openedByUs = false
        var browser = libraryBrowser(main)
        if browser == nil {
            let shown = await panelCommand(main: main, params: ["name": .string("Library"), "on": .bool(true)])
            guard shown.isError != true else { return shown }
            for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(100)); browser = libraryBrowser(main); if browser != nil { break } }
            openedByUs = browser != nil
        }
        // Une recherche en cours remplace le navigateur par ses résultats : on la vide (vue seulement, rien n'est chargé).
        if browser == nil, let search = descendant(main, maxDepth: 10, where: { str($0, kAXSubroleAttribute) == "AXSearchField" && str($0, kAXHelpAttribute).contains("patches and presets") }),
           !str(search, kAXValueAttribute).isEmpty {
            _ = AXUIElementSetAttributeValue(search, kAXValueAttribute as CFString, "" as CFString)
            _ = AXUIElementPerformAction(search, "AXConfirm" as CFString)
            for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(100)); browser = libraryBrowser(main); if browser != nil { break } }
            if browser != nil { o_searchCleared = true }
        }
        guard let browser else {
            // La Bibliothèque est vide quand aucune piste n'est sélectionnée (mesuré le 11/11/2026) : on le dit tel quel.
            let selected = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }.count
            if openedByUs { _ = await panelCommand(main: main, params: ["name": .string("Library"), "on": .bool(false)]) }
            if selected == 0 {
                return fail("no_track_selected", "the Library is empty while no track is selected: select one with track_select (the Library lists what fits the selected track)")
            }
            return fail("library_unavailable", "the Library browser was not found in the main window, even after showing the Library")
        }
        func finish(_ result: CallTool.Result, keepOpen: Bool = false) async -> CallTool.Result {
            if openedByUs, !keepOpen { _ = await panelCommand(main: main, params: ["name": .string("Library"), "on": .bool(false)]) }
            return result
        }
        var o: [String: Any] = ["tool": toolName, "command": "library"]
        if openedByUs { o["panel_note"] = "the Library was hidden: it was shown for this call and hidden again" }
        if o_searchCleared { o["search_note"] = "a search was active in the Library: it was cleared to show the folders" }
        if let filter = descendant(main, maxDepth: 10, where: { str($0, kAXRoleAttribute) == "AXPopUpButton" && str($0, kAXHelpAttribute).hasPrefix("Filter pop-up menu") }) {
            o["filter"] = str(filter, kAXValueAttribute)
        }
        func openPath() -> [String] { libraryColumns(browser).compactMap(librarySelectedName) }

        // Tout l'arbre, lu dans le volet.
        if let scanMode {
            var result = await libraryPanelScan(browser: browser, params: params)
            if scanMode == "both" { result["disk"] = libraryDiskScan(params: params) }
            return await finish(ok(o.merging(result) { $1 }.merging(["scan": scanMode]) { $1 }))
        }

        // Lecture simple.
        if segments.isEmpty {
            let columns = libraryDescribe(browser)
            guard !columns.isEmpty else {
                return await finish(unverified(o.merging(["hint": "the Library shows no column: select a track first (the Library lists what fits the selected track)"]) { $1 }))
            }
            return await finish(ok(o.merging(["path": openPath().joined(separator: "/"), "columns": columns,
                                              "note": "read only. library {path: 'Category/Subcategory'} opens a folder; a patch is only loaded with load: true and confirmed: true"]) { $1 }))
        }

        // Parcours du chemin : chaque segment sauf le dernier doit être un dossier.
        o["requested"] = segments.joined(separator: "/")
        for (depth, name) in segments.enumerated() {
            let columns = libraryColumns(browser)
            guard columns.indices.contains(depth) else {
                return await finish(fail("path_not_found", "'\(segments[..<depth].joined(separator: "/"))' has nothing below it: '\(name)' cannot be reached"))
            }
            guard let row = columns[depth].rows.first(where: { str($0, kAXValueAttribute) == name }) else {
                let close = columns[depth].names.filter { $0.localizedCaseInsensitiveContains(name) || name.localizedCaseInsensitiveContains($0) }
                return await finish(fail("path_not_found", "no '\(name)' in " + (depth == 0 ? "the first column" : "'\(segments[..<depth].joined(separator: "/"))'") + ". "
                                         + (close.isEmpty ? "It holds: " + columns[depth].names.prefix(40).joined(separator: ", ") : "Close names: " + close.prefix(10).joined(separator: ", "))))
            }
            let isLast = depth == segments.count - 1
            if libraryRowIsFolder(row) {
                guard await libraryEnter(browser, column: depth, name: name) else {
                    return await finish(unverified(o.merging(["hint": "the folder '\(name)' did not open in the Library", "path": openPath().joined(separator: "/")]) { $1 }))
                }
                if isLast {
                    if wantsLoad { return await finish(fail("not_a_patch", "'\(rawPath)' is a folder, not a patch: nothing loaded")) }
                    let now = libraryColumns(browser)
                    var listing: [[String: Any]] = []
                    if now.count > depth + 1 {
                        listing = now[depth + 1].rows.map { ["name": str($0, kAXValueAttribute), "kind": libraryRowIsFolder($0) ? "folder" : "patch"] }
                    }
                    // Le dossier reste ouvert dans le volet quand celui-ci était déjà affiché : c'est ce qu'on a demandé.
                    return await finish(ok(o.merging(["kind": "folder", "exists": true, "path": openPath().joined(separator: "/"),
                                                      "contents": listing, "count": listing.count]) { $1 }))
                }
            } else {
                guard isLast else {
                    return await finish(fail("path_not_found", "'\(name)' is a patch, not a folder: nothing is below it"))
                }
                guard wantsLoad else {
                    return await finish(ok(o.merging(["kind": "patch", "exists": true, "loadable": true, "loaded": false,
                                                      "note": "the patch exists; it was not selected (selecting it would load it). Add load: true and confirmed: true to load it on the selected track"]) { $1 }))
                }
                // Chargement : la piste sélectionnée reçoit le patch. On dit laquelle, puis on relit la sélection de la colonne.
                let selectedTracks = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
                    .map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }
                guard selectedTracks.count == 1 else {
                    return await finish(fail("selection_not_single", "\(selectedTracks.count) tracks are selected: select exactly one (track_select) before loading a patch"))
                }
                AXUIElementSetAttributeValue(columns[depth].list, kAXSelectedChildrenAttribute as CFString, [row] as CFArray)
                var chosen = false
                for _ in 0..<30 {
                    try? await Task.sleep(for: .milliseconds(150))
                    if let alert = alertWindow(app) {
                        return unverified(describeDialog(alert).merging(o) { a, _ in a }.merging(["error": "logic_dialog_open", "hint": "Logic asks something about this patch: read it and answer with dialog"]) { $1 })
                    }
                    let now = libraryColumns(browser)
                    if now.indices.contains(depth), librarySelectedName(now[depth]) == name { chosen = true; break }
                }
                // La preuve du chargement : le nom du patch dans l'en-tête de la Bibliothèque (comme `instrument`), pas la ligne
                // que l'on vient soi-même de sélectionner.
                func headerShowsPatch() -> Bool {
                    guard let library = descendant(main, maxDepth: 8, where: { str($0, kAXRoleAttribute) == "AXGroup" && str($0, kAXDescriptionAttribute) == "Library" }),
                          let split = descendant(library, maxDepth: 5, where: { str($0, kAXRoleAttribute) == "AXSplitGroup" }) else { return false }
                    return children(split).prefix(1).contains { group in
                        descendants(group, maxDepth: 2) { str($0, kAXRoleAttribute) == "AXStaticText" }.contains { str($0, kAXValueAttribute) == name }
                    }
                }
                var loaded = false
                for _ in 0..<25 { try? await Task.sleep(for: .milliseconds(200)); if headerShowsPatch() { loaded = true; break } }
                chosen = chosen && loaded
                let trackNow = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
                    .map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }.first ?? ""
                o.merge(["kind": "patch", "loaded": chosen, "track_before": selectedTracks[0], "track_after": trackNow,
                         "path": openPath().joined(separator: "/"),
                         "note": "the patch replaced the instrument and plug-ins of the selected track; Logic renames the track after the patch when it still had its default name"]) { $1 }
                return chosen ? await finish(ok(o)) : await finish(unverified(o.merging(["hint": "the Library header does not show '\(name)' after selecting it: check the track (undo {activate: true} names what was done)"]) { $1 }))
            }
        }
        return await finish(fail("path_not_found", "'\(rawPath)' could not be followed"))
    }

    // MARK: - Tout l'arbre, par le volet

    /// Parcourt tous les dossiers du volet (jamais un patch) et rend l'arbre. Le dossier ouvert au départ est rouvert à la fin.
    static func libraryPanelScan(browser: AXUIElement, params: [String: Value]) async -> [String: Any] {
        let maxFolders = min(max(intParamOrNil(params, "max_folders") ?? 400, 1), 2000)
        let listLimit = min(max(intParamOrNil(params, "limit") ?? 1500, 0), 20000)
        let original = libraryColumns(browser).compactMap { column -> String? in
            guard let name = librarySelectedName(column), let row = column.rows.first(where: { str($0, kAXValueAttribute) == name }), libraryRowIsFolder(row) else { return nil }
            return name
        }
        var folders = 0, patches = 0, truncated = false
        var failed: [String] = []
        var flat: [String] = []   // chemins complets des patches
        func walk(_ prefix: [String], depth: Int) async -> [String: Any] {
            var node: [String: Any] = [:]
            let columns = libraryColumns(browser)
            guard columns.indices.contains(depth) else { return node }
            let rows = columns[depth].rows.map { (name: str($0, kAXValueAttribute), folder: libraryRowIsFolder($0)) }
            let leaves = rows.filter { !$0.folder }.map(\.name)
            if !leaves.isEmpty {
                node["patches"] = leaves.count
                patches += leaves.count
                for leaf in leaves where flat.count < listLimit { flat.append((prefix + [leaf]).joined(separator: "/")) }
                if flat.count >= listLimit, leaves.count > 0, patches > flat.count { truncated = true }
            }
            var sub: [String: Any] = [:]
            for row in rows where row.folder {
                if Task.isCancelled { truncated = true; break }
                guard folders < maxFolders, depth < 6 else { truncated = true; break }
                folders += 1
                if await libraryEnter(browser, column: depth, name: row.name) {
                    sub[row.name] = await walk(prefix + [row.name], depth: depth + 1)
                } else {
                    failed.append((prefix + [row.name]).joined(separator: "/"))
                }
            }
            if !sub.isEmpty { node["folders"] = sub }
            return node
        }
        let tree = await walk([], depth: 0)
        // On rouvre le dossier du départ (dossiers seulement : un patch n'est jamais resélectionné, il serait rechargé).
        for (depth, name) in original.enumerated() { guard await libraryEnter(browser, column: depth, name: name) else { break } }
        var o: [String: Any] = ["source": "panel", "folders_visited": folders, "patches_found": patches, "tree": tree, "patch_paths": flat,
                                "complete": !truncated && failed.isEmpty,
                                "note": "read by opening every folder of the Library, never a patch: nothing was loaded. The Library lists what fits the selected track and the filter"]
        if truncated { o["truncated"] = "stopped at max_folders \(maxFolders) or limit \(listLimit) patch paths: raise them to read more" }
        if !failed.isEmpty { o["folders_not_opened"] = failed }
        if boolParamOrNil(params, "save") == true { o["saved_to"] = saveLibraryInventory(o, name: "library-panel.json") ?? NSNull() }
        return o
    }

    // MARK: - Par le disque

    /// Les dossiers où Logic range ses patches : ceux de l'application, celui du Mac, celui de l'utilisateur.
    static func libraryDiskRoots() -> [(label: String, path: String)] {
        var roots: [(String, String)] = []
        if let bundle = Logic.running()?.bundleURL ?? Logic.bundleIdentifiers.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
            let resources = bundle.appendingPathComponent("Contents/Resources")
            for folder in ["Patches", "UniversalPatches", "Library.bundle/Patches"] {
                roots.append(("Logic Pro app: \(folder)", resources.appendingPathComponent(folder).path))
            }
        }
        roots.append(("this Mac", "/Library/Application Support/Logic/Patches"))
        roots.append(("user", NSHomeDirectory() + "/Music/Audio Music Apps/Patches"))
        return roots.filter { FileManager.default.fileExists(atPath: $0.1) }
    }

    /// Les fichiers de patches présents sur le disque. Sans paramètre : les comptes par dossier. `find` : ceux dont le nom
    /// contient ce texte. `folder` : le contenu d'un dossier ('Instrument/Synthesizer').
    static func libraryDiskScan(params: [String: Value]) -> [String: Any] {
        let fm = FileManager.default
        let wanted = stringParam(params, "find", "search").trimmingCharacters(in: .whitespaces)
        let folder = stringParam(params, "folder").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let limit = min(max(intParamOrNil(params, "limit") ?? 200, 1), 20000)
        var rootsOut: [[String: Any]] = []
        var matches: [[String: Any]] = []
        var total = 0, matched = 0
        var inventory: [[String: Any]] = []
        let keepAll = boolParamOrNil(params, "save") == true
        for root in libraryDiskRoots() {
            var count = 0
            var byTop: [String: Int] = [:]
            guard let walker = fm.enumerator(atPath: root.path) else { continue }
            for case let relative as String in walker where relative.hasSuffix(".patch") {
                count += 1
                let parts = relative.split(separator: "/").map(String.init)
                let top = parts.prefix(min(2, max(parts.count - 1, 0))).joined(separator: "/")
                byTop[top.isEmpty ? "(root)" : top, default: 0] += 1
                let name = String(parts.last?.dropLast(".patch".count) ?? "")
                let inFolder = parts.dropLast().joined(separator: "/")
                if keepAll { inventory.append(["name": name, "folder": inFolder, "root": root.label]) }
                let nameHit = wanted.isEmpty || name.localizedCaseInsensitiveContains(wanted)
                let folderHit = folder.isEmpty || inFolder.caseInsensitiveCompare(folder) == .orderedSame
                    || inFolder.lowercased().hasPrefix(folder.lowercased() + "/")
                if (!wanted.isEmpty || !folder.isEmpty), nameHit, folderHit {
                    matched += 1
                    if matches.count < limit { matches.append(["name": name, "folder": inFolder, "root": root.label, "file": root.path + "/" + relative]) }
                }
            }
            total += count
            rootsOut.append(["root": root.label, "path": root.path, "patches": count,
                             "by_folder": byTop.sorted { $0.key < $1.key }.map { ["folder": $0.key, "patches": $0.value] as [String: Any] }])
        }
        var o: [String: Any] = ["source": "disk", "roots": rootsOut, "patches_on_disk": total,
                                "note": "patch files found on this Mac. The Library panel is the reference for what can be loaded: it files patches under its own categories, hides those whose sounds are not installed, and a file name here may sit under another category there. Use library {path} or instrument {name} to load"]
        if !wanted.isEmpty || !folder.isEmpty {
            // Une recherche ne rend plus l'inventaire par dossier (12/11/2026 : 60 lignes de résumé pour 10 résultats) ; il reste
            // dans la réponse sans `find` ni `folder`.
            o["roots"] = rootsOut.map { ["root": $0["root"] ?? "", "patches": $0["patches"] ?? 0] as [String: Any] }
            o["matches"] = matches
            o["matched"] = matched
            if matched > matches.count { o["truncated"] = "\(matched) matches, \(matches.count) listed: raise limit or narrow find / folder" }
        } else {
            o["hint"] = "add find: 'text' (in the patch name) and/or folder: 'Instrument/Synthesizer' to list patches; save: true writes the whole inventory to a file"
        }
        if keepAll { o["saved_to"] = saveLibraryInventory(["source": "disk", "patches": inventory, "count": inventory.count], name: "library-disk.json") ?? NSNull() }
        return o
    }

    /// Écrit un inventaire dans le dossier de données du serveur. Rend le chemin, ou nil si l'écriture a échoué.
    static func saveLibraryInventory(_ content: [String: Any], name: String) -> String? {
        let url = Places.home.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: Places.home, withIntermediateDirectories: true)
            try Data(json(content).utf8).write(to: url, options: .atomic)
            return url.path
        } catch { return nil }
    }
}
