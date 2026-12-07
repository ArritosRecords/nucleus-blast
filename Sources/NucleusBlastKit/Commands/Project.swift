import AppKit
import ApplicationServices
import Foundation
import MCP

/// Ce que le serveur voit du Mac et du projet.
///
/// - `health {}`        : permissions, Logic Pro (édition, version, langue), fenêtre du projet. Lecture seule.
/// - `project {}`       : nom et fichier du projet, tempo, position, cycle, lecture en cours, nombre de pistes. Lecture seule.
/// - `tracks {}`        : la liste des pistes (numéro, nom, sélection, mute, solo, enregistrement, régions). Lecture seule.
/// - `track_select {index | number | name}` : sélectionne une piste (et elle seule) sans passer Logic devant, puis relit.
/// - `track_delete {index | number | name, with_regions?, confirmed}` : supprime une piste, liste relue.
extension Nucleus {

    static func projectCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        if command == "health" { return ok(healthReport().merging(["tool": toolName, "command": "health"]) { $1 }) }
        if command == "app" { return await appCommand(params: params) }
        // Ouvrir ou créer un projet doit marcher même quand aucun projet n'est ouvert.
        if command == "project", ["new", "open"].contains(stringParam(params, "action").lowercased()), let app = Logic.app(), Logic.mainWindow() == nil {
            AXUIElementSetMessagingTimeout(app, 2.5)
            return await projectActionCommand(app: app, main: nil, action: stringParam(params, "action").lowercased(), params: params)
        }
        guard let app = Logic.app(), let main = Logic.mainWindow() else {
            return fail("logic_not_running", "Logic Pro is not running or its project window is not reachable (see health {})")
        }
        AXUIElementSetMessagingTimeout(app, 2.5)
        switch command {
        case "project":
            let action = stringParam(params, "action").lowercased()
            if !action.isEmpty { return await projectActionCommand(app: app, main: main, action: action, params: params) }
            return ok(projectReport(app: app, main: main).merging(["tool": toolName, "command": "project"]) { $1 })
        case "tracks": return ok(["tool": toolName, "command": "tracks"].merging(tracksReport(main: main)) { $1 })
        case "track_select": return await trackSelectCommand(app: app, main: main, params: params)
        case "track_stack": return await trackStackCommand(main: main, params: params)
        case "track_delete": return await trackDeleteCommand(app: app, main: main, params: params)
        default: return fail("unknown_command", command)
        }
    }

    // MARK: - health

    /// Ce que le serveur voit, sans rien toucher. Sert aussi à `nucleus-blast --check`.
    static func healthReport() -> [String: Any] {
        var o: [String: Any] = [
            "server": NucleusBlast.name, "version": NucleusBlast.version,
            "macos": ProcessInfo.processInfo.operatingSystemVersionString,
        ]
        var problems: [String] = []
        let trusted = AXIsProcessTrusted()
        o["accessibility_permission"] = trusted
        if !trusted {
            problems.append("Accessibility permission is missing: System Settings > Privacy & Security > Accessibility, allow the app that launches this server (your terminal or your MCP client), then restart it")
        }
        // Les gestes de souris et `key_command` passent par des événements synthétiques : macOS demande un second accord.
        let canPost = CGPreflightPostEventAccess()
        o["post_event_permission"] = canPost
        if !canPost { problems.append("mouse gestures and key_command need the permission to post events (same Accessibility entry); everything else works") }

        guard let process = Logic.running() else {
            o["logic_running"] = false
            problems.append("Logic Pro is not running: open it with a project")
            o["problems"] = problems
            o["ready"] = false
            return o
        }
        o["logic_running"] = true
        o["logic_bundle_id"] = process.bundleIdentifier ?? ""
        o["logic_edition"] = process.bundleIdentifier == "com.apple.mobilelogic" ? "Creator Studio" : "Logic Pro"
        if let url = process.bundleURL, let bundle = Bundle(url: url) {
            o["logic_version"] = (bundle.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
            o["logic_app"] = url.lastPathComponent
        }
        guard trusted, let app = Logic.app() else {
            o["problems"] = problems
            o["ready"] = false
            return o
        }
        // Langue de l'interface : nos commandes cherchent les menus par leur titre anglais.
        let menus = (attr(app, kAXMenuBarAttribute).map { children(ax($0)) } ?? []).map { str($0, kAXTitleAttribute) }
        let english = menus.contains("File") && menus.contains("Edit") && menus.contains("Track")
        o["logic_menus"] = menus.filter { !$0.isEmpty && $0 != "Apple" }
        o["logic_interface_english"] = english
        if !english { problems.append("Logic's interface is not in English: menu commands look for English titles (set Logic to English in System Settings > General > Language & Region > Applications)") }

        if let main = Logic.mainWindow() {
            let title = str(main, kAXTitleAttribute)
            o["project_window"] = title
            if !title.hasSuffix(" - Tracks") { problems.append("the front Logic window is '\(title)', not a project's Tracks window") }
            o["tracks_visible"] = Logic.trackHeaders(main).count
            o["mixer_strips"] = fastMixerStrips().count
        } else {
            o["project_window"] = NSNull()
            problems.append(noProjectState() ?? "no project window: open or create a project in Logic")
        }
        if let alert = alertWindow(app) {
            o["logic_dialog_open"] = children(alert).filter { str($0, kAXRoleAttribute) == "AXStaticText" }.map { str($0, kAXValueAttribute) }
            problems.append("a Logic alert is open and blocks menus: read it with dialog {} and let the user answer")
        }
        // L'inventaire des commandes de Logic, que lisent `find` et `key_command`. Son absence ne bloque rien d'autre.
        let index = Places.menusIndex
        let indexFound = FileManager.default.fileExists(atPath: index)
        o["menus_index"] = indexFound ? index : NSNull()
        if !indexFound { o["notes"] = ["find and key_command need Logic's command inventory, which is not on this Mac (\(index)): every other command works"] }
        o["problems"] = problems
        o["ready"] = problems.isEmpty
        return o
    }

    // MARK: - project

    static func projectReport(app: AXUIElement, main: AXUIElement) -> [String: Any] {
        var o: [String: Any] = [:]
        let title = str(main, kAXTitleAttribute)
        o["window"] = title
        o["name"] = title.hasSuffix(" - Tracks") ? String(title.dropLast(" - Tracks".count)) : title
        if let document = attr(main, kAXDocumentAttribute) as? String, let url = URL(string: document) {
            o["path"] = url.path
            o["saved_once"] = true
        } else {
            o["path"] = NSNull()
            o["saved_once"] = false
        }
        // La barre de menus dit si le projet a des changements non enregistrés : « Save » est grisé quand tout est écrit.
        // (État lu menu fermé : il peut dater de la dernière ouverture du menu File.)
        if let save = barItem(app, ["File", "Save"]) { o["save_enabled_last_seen"] = (attr(save, kAXEnabledAttribute) as? Bool) ?? NSNull() }
        if let tempo = controlBar(main, "Tempo") {
            o["tempo"] = Double(str(tempo, kAXValueAttribute)) ?? (attr(tempo, kAXValueAttribute) as? Double) ?? NSNull()
        }
        o["playing"] = isPlaying(main) ?? NSNull()
        if let cycle = controlBar(main, "Cycle", roles: ["AXCheckBox"]) { o["cycle_on"] = (attr(cycle, kAXValueAttribute) as? Int) == 1 }
        let open = Logic.projectWindows().map { Logic.projectName(of: $0) }
        if open.count > 1 {
            o["open_projects"] = open
            o["note"] = "several projects are open: commands act on '\(o["name"] ?? "")'. Use project {action: 'switch', name} to work on another one"
        }
        let seen = Logic.regions(main)
        o["tracks_visible"] = seen.trackCount   // les pistes montrées dans la liste : faire défiler Logic en montre d'autres
        o["regions_visible"] = seen.regions.count
        o["mixer_strips"] = fastMixerStrips().count
        return o
    }

    // MARK: - tracks

    /// État d'une case d'un en-tête de piste (« Mute », « Solo », « Record Enable »), ou nil si l'en-tête ne la montre pas.
    private static func headerSwitch(_ header: AXUIElement, _ name: String) -> Bool? {
        guard let box = children(header).first(where: { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == name }) else { return nil }
        if let i = attr(box, kAXValueAttribute) as? Int { return i == 1 }
        return nil
    }

    static func trackRow(_ header: AXUIElement, regions: [RegionInfo]) -> [String: Any] {
        let label = str(header, kAXDescriptionAttribute)
        let index = Logic.trackIndex(fromLabel: label) ?? -1
        var row: [String: Any] = [
            "index": index, "number": index + 1, "name": Logic.trackName(fromLabel: label),
            "selected": (attr(header, kAXSelectedAttribute) as? Bool) ?? false,
        ]
        if let v = headerSwitch(header, "Mute") { row["mute"] = v }
        if let v = headerSwitch(header, "Solo") { row["solo"] = v }
        if let v = headerSwitch(header, "Record Enable") { row["record_enabled"] = v }
        let own = regions.filter { $0.trackIndex == index }
        row["regions"] = own.map { ["name": $0.name, "kind": $0.kind, "start_bar": $0.startBar, "end_bar": $0.endBar] as [String: Any] }
        return row
    }

    static func tracksReport(main: AXUIElement) -> [String: Any] {
        let headers = Logic.trackHeaders(main)
        let regions = Logic.regions(main).regions
        let rows = headers.map { trackRow($0, regions: regions) }
        return [
            "count": rows.count, "tracks": rows,
            "note": "index is 0-based and matches track_index of regions; only the tracks shown in the track list are listed (scroll or resize Logic to see more)",
        ]
    }

    // MARK: - track_select

    static func trackSelectCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        if let many = params["indexes"] ?? params["names"] { return await trackSelectMany(main: main, list: many, byName: params["indexes"] == nil) }
        let name = stringParam(params, "name")
        // `index` et `number` désignent la LISTE DES PISTES (voir tracks {}). `track`, ailleurs, est l'index d'une tranche
        // du Mixer : il n'est pas accepté ici, pour qu'un même mot ne vise jamais deux choses.
        let wanted = intParamOrNil(params, "index") ?? intParamOrNil(params, "number").flatMap { (1...100_000).contains($0) ? $0 - 1 : nil }
        if params["track"] != nil, wanted == nil, name.isEmpty {
            return fail("invalid_params", "use index (0-based position in the track list, see tracks {}) or name: `track` is the mixer strip index of the mixer and plug-in commands")
        }
        guard wanted != nil || !name.isEmpty else {
            return fail("invalid_params", "track_select needs index (0-based), number (1-based) or name (exact track name; see tracks {})")
        }
        // Index ET nom donnés : ils doivent désigner la même piste (relecture du 11/11/2026 : l'index seul gagnait, et une piste
        // déplacée entre-temps était visée sans le voir). Le nom est comparé exactement, comme le dit l'aide.
        func find() -> [AXUIElement] {
            Logic.trackHeaders(main).filter { header in
                let label = str(header, kAXDescriptionAttribute)
                if let wanted {
                    guard Logic.trackIndex(fromLabel: label) == wanted else { return false }
                    return name.isEmpty || Logic.trackName(fromLabel: label) == name
                }
                return Logic.trackName(fromLabel: label) == name
            }
        }
        let hits = find()
        guard !hits.isEmpty else {
            let known = Logic.trackHeaders(main).map { "\((Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) ?? -1)):\(Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)))" }
            return fail("track_not_found", "no such track in the track list. Tracks: " + known.joined(separator: ", "))
        }
        guard hits.count == 1 else {
            let indexes = hits.compactMap { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) }
            return fail("track_ambiguous", "\(hits.count) tracks are named '\(name)' (indexes \(indexes.map(String.init).joined(separator: ", "))): use index")
        }
        let header = hits[0]
        func isSelected(_ h: AXUIElement) -> Bool { (attr(h, kAXSelectedAttribute) as? Bool) ?? false }
        var o: [String: Any] = ["tool": toolName, "command": "track_select", "was_selected": isSelected(header)]
        let alreadyAlone = isSelected(header) && Logic.trackHeaders(main).filter(isSelected).count == 1
        if !alreadyAlone {
            // La liste des en-têtes (« Tracks header ») accepte qu'on lui dise quels enfants sont sélectionnés : la piste est
            // sélectionnée sans souris et sans passer Logic devant (mesuré le 11/11/2026 ; ni AXSelected, ni AXFocused, ni le
            // bouton « Has Focus » de l'en-tête ne le font).
            guard let listRef = attr(header, kAXParentAttribute) else {
                return fail("control_not_found", "the track list that holds this header was not found")
            }
            let list = ax(listRef)
            let status = AXUIElementSetAttributeValue(list, kAXSelectedChildrenAttribute as CFString, [header] as CFArray)
            guard status == .success else {
                return fail("select_refused", "Logic refused the selection (Accessibility error \(status.rawValue))")
            }
            // « Prise » = la piste est sélectionnée SEULE (ou avec les sous-pistes de son Track Stack). Une piste déjà sélectionnée
            // parmi d'autres passait pour prise, et le clic de secours n'était jamais tenté (mesuré le 06/12/2026 sur Logic 13 :
            // après new_tracks {count: 2}, les deux pistes neuves restaient sélectionnées ensemble).
            var took = false
            for _ in 0..<(Logic.isVersion13OrLater ? 4 : 15) {
                try? await Task.sleep(for: .milliseconds(100))
                if let fresh = find().first, isSelected(fresh),
                   isStackMain(fresh) || Logic.trackHeaders(main).filter(isSelected).count == 1 { took = true; break }
            }
            // Logic 13 (mesuré le 15/11/2026) accepte l'écriture de la sélection sans erreur mais ne l'applique pas : ni la liste,
            // ni l'inspecteur ne changent. On clique alors l'en-tête lui-même, sur une zone vide (jamais un bouton : `exact`),
            // avec le clic vérifié de l'outil (Logic devant un instant, refusé si l'utilisateur tape ou bouge la souris).
            if !took, var fresh = find().first {
                // Hors de vue (liste longue, mixeur ouvert) : le clic serait refusé. On fait défiler la liste des pistes page par
                // page jusqu'à l'en-tête (AXScrollDownByPage / UpByPage de sa zone : rend -25205 mais défile, mesuré le 15/11/2026).
                if await scrollHeaderIntoView(fresh) {
                    o["scrolled"] = true
                    if let again = find().first { fresh = again }
                }
                if let point = emptyPoint(in: fresh) {
                    if let refusal = await verifiedMouse(app: app, target: fresh, frame: frameOf(fresh), start: point, gesture: .click, exact: true) {
                        let info = refusalInfo(refusal)
                        return fail(info.code, "the track could not be selected: Logic ignored the selection by Accessibility, and the click on its header was refused: " + info.hint)
                    }
                    o["via"] = "click on the track header"
                    for _ in 0..<15 {
                        try? await Task.sleep(for: .milliseconds(100))
                        if let again = find().first, isSelected(again) { break }
                    }
                } else {
                    return fail("no_free_spot", "the track could not be selected: Logic ignored the selection by Accessibility, and its header has no empty spot to click (make the track taller)")
                }
            }
        }
        guard let fresh = find().first else { return unverified(o.merging(["hint": "the track header disappeared after the press"]) { $1 }) }
        o.merge(trackRow(fresh, regions: Logic.regions(main).regions)) { $1 }
        let selectedNow = Logic.trackHeaders(main).filter(isSelected).compactMap { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) }
        o["selected_tracks"] = selectedNow
        let wantedIndex = Logic.trackIndex(fromLabel: str(fresh, kAXDescriptionAttribute)) ?? -1
        if isSelected(fresh), selectedNow == [wantedIndex] { return ok(o) }
        // La piste principale d'un Track Stack : Logic sélectionne ses sous-pistes avec elle (mesuré le 12/11/2026 : après
        // la création d'un stack, la piste 0 se relisait « pas seule » et le nommage du stack s'arrêtait). C'est la sélection
        // attendue : on la dit, et on réussit.
        if isSelected(fresh), isStackMain(fresh), selectedNow.first == wantedIndex {
            o["stack_members_selected"] = Array(selectedNow.dropFirst())
            o["note"] = "this is the main track of a Track Stack: Logic selects its subtracks with it"
            return ok(o)
        }
        return unverified(o.merging(["hint": isSelected(fresh) ? "the track is selected, but not alone: selected tracks are \(selectedNow)" : "the track did not read back as selected"]) { $1 })
    }

    /// Un point de l'en-tête de piste qui ne tombe sur aucun de ses contrôles (bouton, curseur, champ du nom), au milieu en
    /// hauteur, le plus à gauche possible. nil si l'en-tête est entièrement couvert de contrôles.
    /// Fait défiler la zone qui porte un en-tête de piste jusqu'à ce qu'il soit entièrement visible. Vrai si un défilement a eu lieu.
    static func scrollHeaderIntoView(_ header: AXUIElement) async -> Bool {
        var area: AXUIElement? = parent(header)
        for _ in 0..<5 {
            guard let current = area else { return false }
            if str(current, kAXRoleAttribute) == "AXScrollArea" { break }
            area = parent(current)
        }
        guard let scroll = area, str(scroll, kAXRoleAttribute) == "AXScrollArea" else { return false }
        let visible = frameOf(scroll)
        var moved = false
        for _ in 0..<40 {
            let f = frameOf(header)
            if f.minY >= visible.minY, f.maxY <= visible.maxY { return moved }
            let action = f.minY > visible.maxY - f.height ? "AXScrollDownByPage" : "AXScrollUpByPage"
            _ = AXUIElementPerformAction(scroll, action as CFString)
            moved = true
            try? await Task.sleep(for: .milliseconds(120))
            if frameOf(header) == f { break }   // plus rien ne bouge (bord de la liste)
        }
        return moved
    }

    static func emptyPoint(in header: AXUIElement) -> CGPoint? {
        // Le MILIEU de la plus large bande vide (mesuré le 15/11/2026 sur Logic 13 : un clic tout à gauche d'une sous-piste
        // de Track Stack sélectionne le stack entier ; au milieu de la zone de l'icône, la bonne piste).
        let f = frameOf(header)
        guard f.width > 10, f.height > 6 else { return nil }
        let blocked = children(header).map { frameOf($0).insetBy(dx: -3, dy: -3) }
        for fraction in [0.5, 0.3, 0.7] {
            let y = f.minY + f.height * fraction
            var best: (start: CGFloat, length: CGFloat) = (0, 0)
            var runStart: CGFloat? = nil
            var x = f.minX + 2
            while x <= f.maxX - 2 {
                let free = !blocked.contains { $0.contains(CGPoint(x: x, y: y)) }
                if free, runStart == nil { runStart = x }
                if (!free || x + 2 > f.maxX - 2), let start = runStart {
                    let length = (free ? x : x - 2) - start
                    if length > best.length { best = (start, length) }
                    runStart = nil
                }
                x += 2
            }
            if best.length >= 8 { return CGPoint(x: best.start + best.length / 2, y: y) }
        }
        return nil
    }

    /// track_stack {index | name, open?} : lit, ouvre ou referme UN Track Stack par sa flèche (12/11/2026). Sans souris, sans
    /// passer Logic devant. Un stack refermé garde ses sous-pistes hors de la liste : `tracks {}` reste court.
    static func trackStackCommand(main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "name")
        let wanted = intParamOrNil(params, "index") ?? intParamOrNil(params, "number").map { $0 - 1 }
        guard wanted != nil || !name.isEmpty else { return fail("invalid_params", "track_stack needs index (0-based, see tracks {}) or name of the stack's main track") }
        func find() -> [AXUIElement] {
            Logic.trackHeaders(main).filter { h in
                let label = str(h, kAXDescriptionAttribute)
                if let wanted { return Logic.trackIndex(fromLabel: label) == wanted && (name.isEmpty || Logic.trackName(fromLabel: label) == name) }
                return Logic.trackName(fromLabel: label) == name
            }
        }
        let hits = find()
        guard hits.count == 1, let header = hits.first else {
            return fail(hits.isEmpty ? "track_not_found" : "track_ambiguous", "\(hits.count) tracks match: use index (see tracks {})")
        }
        func arrow(_ h: AXUIElement) -> AXUIElement? {
            descendants(h, maxDepth: 3) { str($0, kAXRoleAttribute) == "AXDisclosureTriangle" && str($0, kAXHelpAttribute).hasPrefix("Track stack disclosure") }.first
        }
        guard let triangle = arrow(header) else { return fail("not_a_stack", "this track is not the main track of a Track Stack") }
        func isOpen(_ t: AXUIElement) -> Bool { (num(t, kAXValueAttribute) ?? 0) >= 1 }
        let before = isOpen(triangle)
        var o: [String: Any] = ["tool": toolName, "command": "track_stack", "name": Logic.trackName(fromLabel: str(header, kAXDescriptionAttribute)),
                                "index": Logic.trackIndex(fromLabel: str(header, kAXDescriptionAttribute)) ?? -1, "was_open": before]
        guard let want = boolParamOrNil(params, "open") else { return ok(o.merging(["open": before]) { $1 }) }
        if before != want {
            press(triangle)
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(100))
                if let fresh = find().first, let t = arrow(fresh), isOpen(t) == want { break }
            }
        }
        let now = find().first.flatMap(arrow).map(isOpen)
        o["open"] = now ?? before
        o["tracks_visible"] = Logic.trackHeaders(main).count
        return now == want ? ok(o) : unverified(o.merging(["hint": "the stack arrow did not read back in the wanted state"]) { $1 })
    }

    /// Vrai si l'en-tête porte la flèche d'un Track Stack (« Track stack disclosure arrow »).
    static func isStackMain(_ header: AXUIElement) -> Bool {
        !descendants(header, maxDepth: 3) { str($0, kAXRoleAttribute) == "AXDisclosureTriangle" && str($0, kAXHelpAttribute).hasPrefix("Track stack disclosure") }.isEmpty
    }

    /// track_select {indexes: [0, 2, 3]} ou {names: ['Kick', 'Bass']} : plusieurs pistes d'un coup (11/11/2026, pour créer un
    /// Track Stack : Logic l'applique aux pistes sélectionnées). Même geste que pour une seule piste : la liste des en-têtes
    /// reçoit les enfants à sélectionner. Relu : exactement ces pistes, et elles seules.
    static func trackSelectMany(main: AXUIElement, list: Value, byName: Bool) async -> CallTool.Result {
        guard let items = list.arrayValue, !items.isEmpty, items.count <= 500 else {
            return fail("invalid_params", "indexes must be a list of 0-based track positions (names: a list of exact track names), 1 to 500 of them")
        }
        let headers = Logic.trackHeaders(main)
        func index(_ h: AXUIElement) -> Int? { Logic.trackIndex(fromLabel: str(h, kAXDescriptionAttribute)) }
        var picked: [AXUIElement] = []
        for item in items {
            let matches: [AXUIElement]
            if byName {
                guard let wanted = item.stringValue, !wanted.isEmpty else { return fail("invalid_params", "names must be exact track names") }
                matches = headers.filter { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) == wanted }
                guard matches.count <= 1 else {
                    return fail("track_ambiguous", "\(matches.count) tracks are named '\(wanted)' (indexes \(matches.compactMap(index).map(String.init).joined(separator: ", "))): use indexes")
                }
            } else {
                guard let wanted = intParamOrNil(["i": item], "i") else { return fail("invalid_params", "indexes must be whole numbers (0-based track positions)") }
                matches = headers.filter { index($0) == wanted }
            }
            guard let hit = matches.first else {
                let known = headers.map { "\(index($0) ?? -1):\(Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)))" }
                return fail("track_not_found", "no track \(item) in the track list. Tracks: " + known.joined(separator: ", "))
            }
            if !picked.contains(where: { CFEqual($0, hit) }) { picked.append(hit) }
        }
        guard let listRef = attr(picked[0], kAXParentAttribute) else {
            return fail("control_not_found", "the track list that holds these headers was not found")
        }
        let wanted = picked.compactMap(index).sorted()
        let status = AXUIElementSetAttributeValue(ax(listRef), kAXSelectedChildrenAttribute as CFString, picked as CFArray)
        guard status == .success else { return fail("select_refused", "Logic refused the selection (Accessibility error \(status.rawValue))") }
        func selectedNow() -> [Int] {
            Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }.compactMap(index).sorted()
        }
        var now = selectedNow()
        for _ in 0..<15 where now != wanted {
            try? await Task.sleep(for: .milliseconds(100))
            now = selectedNow()
        }
        let o: [String: Any] = ["tool": toolName, "command": "track_select", "requested": wanted, "selected_tracks": now]
        if now == wanted { return ok(o) }
        // Des pistes principales de stack parmi les pistes demandées : leurs sous-pistes viennent avec (voir plus haut).
        let extras = now.filter { !wanted.contains($0) }
        if Set(wanted).isSubset(of: Set(now)), picked.contains(where: isStackMain) {
            return ok(o.merging(["stack_members_selected": extras, "note": "a Track Stack main track is in the selection: Logic selects its subtracks with it"]) { $1 })
        }
        return unverified(o.merging(["hint": "the selection read back differs from the tracks asked for"]) { $1 })
    }

    // MARK: - track_delete

    /// track_delete {index | number | name, with_regions?: false, confirmed: true}
    /// Sélectionne la piste (et elle seule, relu), presse Track > Delete Track, et relit la liste. Si Logic demande
    /// « Delete Track and Regions? », l'accord doit avoir été donné d'avance par `with_regions: true` ; sinon on annule.
    /// Vrai si la piste de cet en-tête est encore la seule sélectionnée.
    static func stillOnlySelected(_ main: AXUIElement, label: String) -> Bool {
        let selected = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
        return selected.count == 1 && str(selected[0], kAXDescriptionAttribute) == label
    }

    /// Comme `stillOnlySelected`, mais admet la piste principale d'un Track Stack sélectionnée avec ses sous-pistes (Logic les
    /// sélectionne ensemble). Réservé aux gestes qui n'agissent que sur la piste qui a le clavier (renommer).
    static func selectedAloneOrWithItsStack(_ main: AXUIElement, label: String) -> Bool {
        let selected = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
        guard let first = selected.first, str(first, kAXDescriptionAttribute) == label else { return false }
        return selected.count == 1 || isStackMain(first)
    }

    /// Un volet du bas masqué pour rendre le clavier à la zone Tracks est réaffiché sur tous les chemins.
    static func trackDeleteCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let box = PanelBox()
        let result = await trackDeleteCore(app: app, main: main, params: params, box: box)
        await reshowPanel(box.hidden, main: main)
        return result
    }

    static func trackDeleteCore(app: AXUIElement, main: AXUIElement, params: [String: Value], box: PanelBox) async -> CallTool.Result {
        guard case .value(true) = strictBoolParam(params, "confirmed") else {
            return fail("confirmation_required", "track_delete removes a track from the project: call again with confirmed: true (and with_regions: true if the track holds regions)")
        }
        let withRegions: Bool = { if case .value(true) = strictBoolParam(params, "with_regions") { return true }; return false }()
        if let open = alertWindow(app) {
            return unverified(describeDialog(open).merging(["tool": toolName, "command": "track_delete", "error": "logic_dialog_open",
                                                            "hint": "a Logic alert is already open: answer it first with dialog"]) { $1 })
        }
        let before = Logic.trackHeaders(main).map { str($0, kAXDescriptionAttribute) }
        // 1. Sélection, par la commande qui la relit.
        let selection = await trackSelectCommand(app: app, main: main, params: params)
        guard selection.isError != true else { return selection }
        let selected = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
        guard selected.count == 1 else {
            return fail("selection_not_single", "\(selected.count) tracks are selected after track_select: nothing deleted")
        }
        let label = str(selected[0], kAXDescriptionAttribute)
        let name = Logic.trackName(fromLabel: label)
        let index = Logic.trackIndex(fromLabel: label) ?? -1
        let regions = Logic.regions(main).regions.filter { $0.trackIndex == index }
        var o: [String: Any] = ["tool": toolName, "command": "track_delete", "track": name, "index": index,
                                "regions_on_track": regions.map(\.name), "tracks_before": before.count]
        if !regions.isEmpty, !withRegions {
            return fail("track_has_regions", "track \(index) '\(name)' holds \(regions.count) region(s) (\(regions.map(\.name).joined(separator: ", "))): call again with with_regions: true to delete them with the track")
        }
        // 2. Le menu. Son état « grisé » se relit menu ouvert.
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: the menu was not opened, nothing deleted") }
        // L'attente du clavier calme peut durer : la sélection est relue juste avant le menu, qui agit sur elle.
        guard stillOnlySelected(main, label: label) else {
            return fail("selection_changed", "the track selection changed while waiting for a quiet keyboard: nothing deleted")
        }
        let focus = await focusTracksArea(app: app, main: main)
        box.hidden = focus.hidden
        guard await focusTrackHeader(main, index: index) else { return fail("focus_failed", "the keyboard focus could not be given to the header of track \(index): nothing deleted") }
        guard stillOnlySelected(main, label: label) else { return fail("selection_changed", "the track selection changed: nothing deleted") }
        if let why = await pressBarItemFresh(app, ["Track", "Delete Track"]) {
            return fail("menu_failed", why == reallyDisabled ? "'Track > Delete Track' is disabled" : why)
        }
        // 3. L'alerte de Logic, si la piste a des régions (même cachées de la vue).
        var answered = false
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(100))
            if Logic.trackHeaders(main).count < before.count { break }
            guard let alert = alertWindow(app) else { continue }
            let texts = children(alert).filter { str($0, kAXRoleAttribute) == "AXStaticText" }.map { str($0, kAXValueAttribute) }
            guard texts.contains(where: { $0.hasPrefix("Delete Track and Regions") }) else {
                return unverified(o.merging(describeDialog(alert)) { a, _ in a }.merging(["error": "logic_dialog_open", "hint": "Logic asks something else: read it and answer with dialog"]) { $1 })
            }
            guard withRegions else {
                _ = pressNamedButton(in: alert, ["Cancel"])
                return fail("track_has_regions", "Logic says the track holds regions (some may be outside the visible area): cancelled. Call again with with_regions: true to delete them with the track")
            }
            answered = pressNamedButton(in: alert, ["Delete"])
            break
        }
        // 4. Relecture : une piste de moins, et les autres inchangées dans l'ordre.
        var after = before
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            after = Logic.trackHeaders(main).map { str($0, kAXDescriptionAttribute) }
            if after.count == before.count - 1 { break }
        }
        o["tracks_after"] = after.count
        o["alert_answered"] = answered
        // Relecture SANS position (la liste peut avoir défilé, les pistes se renumérotent) : les noms d'avant, moins une
        // fois le nom supprimé, doivent être exactement les noms d'après.
        var expected = before.map { Logic.trackName(fromLabel: $0) }
        if let at = expected.firstIndex(of: name) { expected.remove(at: at) }
        let gone = after.count == before.count - 1 && after.map({ Logic.trackName(fromLabel: $0) }).sorted() == expected.sorted()
        return gone ? ok(o) : unverified(o.merging(["hint": "the visible track names are not the old ones minus '\(name)': read tracks {} before doing anything else (do not simply call again: indexes may have shifted)"]) { $1 })
    }

    // MARK: - project : nouveau, ouvrir, enregistrer, fermer, changer de projet

    /// Date de dernière écriture d'un projet : la plus récente parmi les fichiers de son paquet `.logicx`.
    static func lastWrite(ofProjectAt path: String) -> Date? {
        let fm = FileManager.default
        var newest = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        guard let walker = fm.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return newest }
        var seen = 0
        for case let url as URL in walker {
            seen += 1
            if seen > 4000 { break }
            if let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, date > (newest ?? .distantPast) { newest = date }
        }
        return newest
    }

    /// Une question de Logic ouverte (alerte, feuille ou dialogue), décrite pour la réponse.
    static func openQuestion(_ app: AXUIElement) -> [String: Any]? {
        guard let dialog = alertWindow(app) ?? currentDialog(app, titled: "") else { return nil }
        return describeDialog(dialog)
    }

    /// `project new {name, in?}` : enregistre le projet ouvert comme un DOSSIER « <in>/<name>/<name>.logicx » (option « Folder »
    /// du panneau d'enregistrement de Logic), directement à sa place quand <in> est une place de la barre latérale du panneau
    /// (Bureau, Documents, Téléchargements, dossier personnel, Musique…), sans déplacement ni réouverture. Sinon le dossier est
    /// créé ici et `save_as` y enregistre le projet. Jamais rien d'écrasé. Objectif : « une chanson
    /// sur le Bureau » doit se faire en un appel, en quelques secondes, sans que l'agent ait à voir l'écran.
    static func saveNewProjectInFolder(app: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120, !name.contains("/"), !name.contains(":"), !name.hasPrefix(".") else {
            return fail("invalid_params", "name must be a plain project name (no '/', ':' or leading dot), 120 characters at most")
        }
        let parentGiven = stringParam(params, "in", "folder")
        let parent = URL(fileURLWithPath: ((parentGiven.isEmpty ? "~/Desktop" : parentGiven) as NSString).expandingTildeInPath).standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parent, isDirectory: &isDir), isDir.boolValue else {
            return fail("invalid_params", "in must be an existing folder: \(parent)")
        }
        let folder = parent + "/" + name
        let target = folder + "/" + name + ".logicx"
        guard !FileManager.default.fileExists(atPath: folder) else {
            return fail("file_exists", "\(folder) already exists: nothing is ever overwritten. Choose another name, or open the project there with project {action: 'open'}")
        }
        var o: [String: Any] = ["tool": toolName, "command": "project", "action": "new", "saved_as": target]
        let t0 = Date()
        var steps: [String: Double] = [:]
        func mark(_ label: String) { steps[label] = (Date().timeIntervalSince(t0) * 10).rounded() / 10; o["save_seconds_at"] = steps }
        /// Recherche bornée qui ne descend jamais dans les listes de fichiers du panneau (elles la rendaient lente : 3,8 s
        /// mesurées le 11/11/2026 pour retrouver le champ du nom et la case « Folder »).
        func quickFind(_ root: AXUIElement, depth: Int = 9, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
            let heavy: Set<String> = ["AXBrowser", "AXOutline", "AXList", "AXTable", "AXScrollArea"]
            func walk(_ e: AXUIElement, _ d: Int) -> AXUIElement? {
                if match(e) { return e }
                guard d < depth, !heavy.contains(str(e, kAXRoleAttribute)) else { return nil }
                for c in children(e) { if let hit = walk(c, d + 1) { return hit } }
                return nil
            }
            return walk(root, 0)
        }
        func nameFieldOf(_ w: AXUIElement) -> AXUIElement? { quickFind(w, depth: 6) { str($0, "AXIdentifier") == "saveAsNameTextField" } }
        func savePanel() -> AXUIElement? { (sheets(app) + windows(app)).first { nameFieldOf($0) != nil } }
        // Le panneau d'enregistrement : « Save As… » ne s'active que Logic devant (mesuré le 11/11/2026).
        // « Save As… » ne s'ouvre que menu ouvert, Logic devant (mesuré le 11/11/2026 : pressé menu fermé, rien ne vient).
        if savePanel() == nil, let why = await pressBarItemFresh(app, ["File", "Save As…"], openForReal: true) {
            return fail("menu_failed", why == reallyDisabled ? "'File > Save As…' is disabled" : why)
        }
        mark("menu_pressed")
        var panelFound: AXUIElement? = nil
        for _ in 0..<40 { try? await Task.sleep(for: .milliseconds(100)); if let p = savePanel() { panelFound = p; break } }
        mark("panel_shown")
        guard let panel = panelFound else { return fail("panel_not_found", "Logic's save panel did not open") }
        func cancelPanel() async { _ = pressNamedButton(in: panel, ["Cancel"]); try? await Task.sleep(for: .milliseconds(300)) }
        // Place de la barre latérale exactement égale au dossier parent : sinon, la voie éprouvée (dossier créé ici, save_as).
        guard let root = sidebarRoot(panel, for: parent), root.path == parent else {
            await cancelPanel()
            do { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false) }
            catch { return fail("folder_not_created", "\(folder) could not be created: \(error.localizedDescription)") }
            let saved = await projectActionCommand(app: app, main: Logic.mainWindow(), action: "save_as",
                                                   params: ["path": .string(target), "confirmed": .bool(true)])
            var r = outcome(of: saved).object
            r["via_save"] = "folder created, then save_as (\(parent) is not a place of the save panel's sidebar)"
            return saved.isError == true ? unverified(r) : ok(r)
        }
        AXUIElementSetAttributeValue(root.row, "AXSelected" as CFString, kCFBooleanTrue)
        let placeName = URL(fileURLWithPath: parent).lastPathComponent
        var whereOK = false
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if let w = quickFind(panel, depth: 6, { str($0, "AXIdentifier") == "where popup" }),
               norm(str(w, kAXValueAttribute)) == norm(placeName) || (parent == Places.desktop && str(w, kAXValueAttribute) == "Desktop") { whereOK = true; break }
        }
        mark("folder_chosen")
        guard whereOK else { await cancelPanel(); return fail("folder_not_selected", "the save panel did not read back '\(placeName)' as its folder: nothing saved") }
        guard let field = nameFieldOf(panel) else {
            await cancelPanel(); return fail("control_not_found", "the Save As field was not found: nothing saved")
        }
        AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, name as CFTypeRef)
        try? await Task.sleep(for: .milliseconds(200))
        guard str(field, kAXValueAttribute) == name else { await cancelPanel(); return fail("field_not_written", "the name did not read back in the save panel: nothing saved") }
        // « Organize my project as a: Folder ».
        guard let folderRadio = quickFind(panel, { str($0, kAXRoleAttribute) == "AXRadioButton" && str($0, kAXTitleAttribute) == "Folder" }) else {
            await cancelPanel(); return fail("control_not_found", "the 'Folder' choice (Organize my project as a) was not found: nothing saved")
        }
        if str(folderRadio, kAXValueAttribute) != "1" { press(folderRadio); try? await Task.sleep(for: .milliseconds(250)) }
        guard str(folderRadio, kAXValueAttribute) == "1" else { await cancelPanel(); return fail("control_not_written", "'Folder' did not read back as chosen: nothing saved") }
        guard pressNamedButton(in: panel, ["Save"]) else { await cancelPanel(); return fail("control_not_found", "the Save button was not found: nothing saved") }
        mark("save_pressed")
        // Relu : la fenêtre du projet porte le nom, et son fichier est à l'endroit voulu.
        for _ in 0..<100 {
            try? await Task.sleep(for: .milliseconds(150))
            if let alert = alertWindow(app) {
                return unverified(o.merging(["error": "logic_dialog_open", "dialog": describeDialog(alert), "hint": "Logic asks something while saving: read it and answer with dialog"]) { $1 })
            }
            if let w = Logic.projectWindows().first(where: { Logic.projectPath(of: $0).map { Logic.realPath($0) } == Logic.realPath(target) }) {
                o["path"] = target
                o["name"] = Logic.projectName(of: w)
                o["via_save"] = "save panel, saved as a project folder directly in \(parent)"
                mark("read_back")
                return ok(o)
            }
        }
        return unverified(o.merging(["hint": "the project was not read back at \(target) within 15 s: read project {}"]) { $1 })
    }

    static func projectActionCommand(app: AXUIElement, main: AXUIElement?, action: String, params: [String: Value]) async -> CallTool.Result {
        let actions = ["new", "open", "save", "save_as", "close", "switch"]
        guard actions.contains(action) else {
            return fail("invalid_params", "project takes action: " + actions.joined(separator: " | ") + " (nothing = read the project)")
        }
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        if action != "switch", !confirmed {
            return fail("confirmation_required", "project \(action) changes what is open or what is on disk: call again with confirmed: true")
        }
        // Exception : la feuille New Track d'un projet neuf, que project new remplit lui-même (11/11/2026).
        let newTrackSheetOpen = sheets(app).contains(where: { str($0, kAXDescriptionAttribute) == "New Track" })
        if !(action == "new" && newTrackSheetOpen && alertWindow(app) == nil), let question = openQuestion(app) {
            return unverified(question.merging(["tool": toolName, "command": "project", "action": action, "error": "logic_dialog_open",
                                                "hint": "a Logic dialog is already open: read it and answer with dialog, then call again"]) { $1 })
        }
        var o: [String: Any] = ["tool": toolName, "command": "project", "action": action]
        let before = Logic.projectWindows().map { Logic.projectName(of: $0) }
        o["open_before"] = before

        switch action {
        case "switch":
            let name = stringParam(params, "name")
            guard !name.isEmpty else { return fail("invalid_params", "project switch needs name: one of " + before.joined(separator: " | ")) }
            let hits = Logic.projectWindows().filter { Logic.projectName(of: $0) == name }
            guard hits.count == 1 else { return fail("project_not_open", "\(hits.count) open projects are named '\(name)'. Open projects: " + before.joined(separator: " | ")) }
            _ = AXUIElementPerformAction(hits[0], kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(hits[0], kAXMainAttribute as CFString, kCFBooleanTrue)
            for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(100)); if Logic.mainWindow().map({ Logic.projectName(of: $0) }) == name { break } }
            let now = Logic.mainWindow().map { Logic.projectName(of: $0) } ?? ""
            o["current"] = now
            return now == name ? ok(o) : unverified(o.merging(["hint": "the current project still reads '\(now)'"]) { $1 })

        case "new":
            let started = Date()
            var steps: [String: Double] = [:]
            func mark(_ label: String) { steps[label] = (Date().timeIntervalSince(started) * 10).rounded() / 10 }
            if await userBusy() { return fail("user_busy", "the user is typing or clicking: the menu was not opened, nothing created") }
            mark("keyboard_checked")
            // La fenêtre « Choose a Project » de Logic (au lancement, ou après un Cancel sur la feuille d'un projet neuf) : on y
            // choisit le projet vide par son bouton Choose. Sinon File > New.
            func chooser() -> AXUIElement? { windows(app).first { str($0, "AXIdentifier") == "newProjectDialog" } }
            func newTrackSheet() -> Bool { sheets(app).contains(where: { str($0, kAXDescriptionAttribute) == "New Track" }) }
            // 11/11/2026 : la feuille New Track d'un projet neuf est déjà là (après la réponse à « enregistrer le projet en
            // cours ? ») : on la remplit, sans rouvrir File > New.
            if newTrackSheet() {
                o["via"] = "the New Track sheet of a new project was already open"
            } else if let window = chooser() {
                guard pressNamedButton(in: window, ["Choose"]) else { return fail("control_not_found", "the 'Choose a Project' window has no Choose button") }
                o["via"] = "Choose a Project window (empty project)"
            } else if let why = await pressBarItemFresh(app, ["File", "New"]) { return fail("menu_failed", why == reallyDisabled ? "'File > New' is disabled" : why) }
            for _ in 0..<40 where o["via"] == nil || !newTrackSheet() {
                try? await Task.sleep(for: .milliseconds(150))
                if newTrackSheet() || chooser() != nil || alertWindow(app) != nil { break }
            }
            // Logic demande d'abord s'il faut enregistrer le projet en cours (il le ferme) : la question est rendue, jamais
            // répondue d'office (11/11/2026 : la commande disait seulement « la feuille n'est pas apparue »).
            if !newTrackSheet(), let alert = alertWindow(app) {
                return unverified(describeDialog(alert).merging(["tool": toolName, "command": "project", "action": "new", "error": "logic_dialog_open", "open_before": before,
                    "hint": "Logic asks about the current project before creating the new one: answer with dialog (Save / Don't Save), then call project new again with the same parameters: it takes the new project's New Track sheet"]) { $1 })
            }
            // Logic a pu montrer « Choose a Project » APRÈS File > New : même réponse.
            if o["via"] == nil, let window = chooser(), pressNamedButton(in: window, ["Choose"]) { o["via"] = "Choose a Project window (empty project)" }
            // Les premières pistes : données ici, la feuille New Track est remplie directement par new_tracks.
            if params["type"] != nil || params["count"] != nil {
                var sheetSeen = false
                for _ in 0..<40 {
                    if sheets(app).contains(where: { str($0, kAXDescriptionAttribute) == "New Track" }) { sheetSeen = true; break }
                    try? await Task.sleep(for: .milliseconds(150))
                }
                mark("sheet_shown")
                guard sheetSeen, let newMain = Logic.mainWindow() else {
                    return unverified(o.merging(["hint": "the new project's New Track sheet did not appear: read it with dialog {}"]) { $1 })
                }
                var trackParams: [String: Value] = ["confirmed": .bool(true)]
                for key in ["type", "kind", "count", "open_library", "load_default_patch"] { if let v = params[key] { trackParams[key] = v } }
                if trackParams["type"] == nil { trackParams["type"] = .string("audio") }
                let created = await newTracksCommand(app: app, main: newMain, params: trackParams)
                mark("tracks_created")
                var r = outcome(of: created).object
                r["command"] = "project"; r["action"] = "new"; r["open_before"] = before
                r["seconds_at"] = steps
                if created.isError == true {
                    r["open_after"] = Logic.projectWindows().map { Logic.projectName(of: $0) }
                    return unverified(r)
                }
                if params["name"] != nil {
                    let saved = await saveNewProjectInFolder(app: app, params: params)
                    mark("saved")
                    r["seconds_at"] = steps
                    r.merge(outcome(of: saved).object.filter { ["path", "saved_as", "error", "hint", "via_save", "save_seconds_at"].contains($0.key) }) { $1 }
                    r["open_after"] = Logic.projectWindows().map { Logic.projectName(of: $0) }
                    return saved.isError == true ? unverified(r) : ok(r)
                }
                r["open_after"] = Logic.projectWindows().map { Logic.projectName(of: $0) }
                r["note"] = "the project is untitled: give name (and in) to project new, or save it with save_as"
                return ok(r)
            }
            if params["name"] != nil {
                for _ in 0..<40 { if Logic.mainWindow() != nil && sheets(app).isEmpty { break }; try? await Task.sleep(for: .milliseconds(150)) }
                guard sheets(app).isEmpty else {
                    return unverified(o.merging(["hint": "Logic shows its New Track sheet: give type and count to project new, or fill it with new_tracks, then save"]) { $1 })
                }
                return await saveNewProjectInFolder(app: app, params: params)
            }
            // Logic ouvre le projet neuf avec sa feuille « New Tracks » (ou demande d'abord s'il faut fermer le projet en cours).
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(150))
                if let question = openQuestion(app) {
                    o["open_after"] = Logic.projectWindows().map { Logic.projectName(of: $0) }
                    o["verified"] = (o["open_after"] as? [String] ?? []).count > before.count
                    return ok(o.merging(["dialog": question, "note": "Logic shows its New Track sheet: fill it with new_tracks {type, kind?, count?, confirmed: true} (it takes this open sheet). Do NOT press Cancel on it: Logic would close the new project. Next time give type and count to project new directly"]) { $1 })
                }
                if Logic.projectWindows().count > before.count { break }
            }
            let after = Logic.projectWindows().map { Logic.projectName(of: $0) }
            o["open_after"] = after
            return after.count > before.count ? ok(o) : unverified(o.merging(["hint": "no new project window was read"]) { $1 })

        case "open":
            let path = (stringParam(params, "path") as NSString).expandingTildeInPath
            guard path.hasPrefix("/"), path.hasSuffix(".logicx") else { return fail("invalid_params", "project open needs path: absolute path of a .logicx project") }
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { return fail("file_not_found", "no project at \(path)") }
            if let already = Logic.projectWindows().first(where: { Logic.projectPath(of: $0).map { Logic.realPath($0) } == Logic.realPath(path) }) {
                // Comme `switch` : la fenêtre devient la fenêtre principale, et on le relit (les commandes suivantes agissent sur elle).
                _ = AXUIElementPerformAction(already, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(already, kAXMainAttribute as CFString, kCFBooleanTrue)
                var isMain = false
                for _ in 0..<10 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if let main = Logic.mainWindow(), Logic.projectPath(of: main).map({ Logic.realPath($0) }) == Logic.realPath(path) { isMain = true; break }
                }
                let r = o.merging(["path": path, "name": Logic.projectName(of: already), "note": "this project is already open: it is now the project commands act on"]) { $1 }
                return isMain ? ok(r) : unverified(r.merging(["hint": "the project is open but did not read back as Logic's main window"]) { $1 })
            }
            guard let logic = Logic.running(), let appURL = logic.bundleURL else { return fail("logic_not_running", "Logic Pro is not running") }
            // Le projet est remis à Logic par le système, comme un double-clic dans le Finder : aucun panneau à parcourir.
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            do { _ = try await NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: appURL, configuration: configuration) }
            catch { return fail("open_failed", "macOS could not hand the project to Logic: \(error.localizedDescription)") }
            let wanted = Logic.realPath(path)
            for _ in 0..<80 {
                try? await Task.sleep(for: .milliseconds(250))
                if let question = openQuestion(app) {
                    return unverified(o.merging(["dialog": question, "path": path, "error": "logic_dialog_open",
                                                 "hint": "Logic asks something before opening (for instance whether to close the current project): read it and answer with dialog"]) { $1 })
                }
                if Logic.projectWindows().contains(where: { Logic.projectPath(of: $0).map { Logic.realPath($0) } == wanted }) { break }
            }
            let after = Logic.projectWindows()
            o["open_after"] = after.map { Logic.projectName(of: $0) }
            o["path"] = path
            guard let window = after.first(where: { Logic.projectPath(of: $0).map { Logic.realPath($0) } == wanted }) else {
                return unverified(o.merging(["hint": "no project window reads this file after 20 s (a large project may still be loading: call project {} in a moment)"]) { $1 })
            }
            o["name"] = Logic.projectName(of: window)
            return ok(o)

        case "save":
            guard let main else { return fail("no_project", "no project is open") }
            let name = Logic.projectName(of: main)
            guard let path = Logic.projectPath(of: main) else {
                return fail("never_saved", "'\(name)' has never been saved: use project {action: 'save_as', path: '/…/\(name).logicx', confirmed: true}")
            }
            let writtenBefore = lastWrite(ofProjectAt: path)
            if let why = await pressBarItemFresh(app, ["File", "Save"]) {
                if why == reallyDisabled {
                    return ok(o.merging(["name": name, "path": path, "saved": false, "note": "File > Save is disabled: Logic has nothing to save in this project"]) { $1 })
                }
                return fail("menu_failed", why)
            }
            var writtenAfter = writtenBefore
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(250))
                if let question = openQuestion(app) {
                    return unverified(o.merging(["dialog": question, "error": "logic_dialog_open", "hint": "Logic asks something while saving: read it and answer with dialog"]) { $1 })
                }
                writtenAfter = lastWrite(ofProjectAt: path)
                if let a = writtenAfter, let b = writtenBefore, a > b { break }
            }
            o["name"] = name
            o["path"] = path
            o["written_before"] = writtenBefore.map { Journal.stamp($0) } ?? NSNull()
            o["written_after"] = writtenAfter.map { Journal.stamp($0) } ?? NSNull()
            let written = (writtenAfter ?? .distantPast) > (writtenBefore ?? .distantPast)
            o["saved"] = written
            return written ? ok(o) : unverified(o.merging(["hint": "no file of the project was written in the 10 s after File > Save"]) { $1 })

        case "close":
            guard let main else { return fail("no_project", "no project is open") }
            let current = Logic.projectName(of: main)
            let name = stringParam(params, "name")
            // Fermer exige de NOMMER le projet : on ne ferme jamais « celui qui est devant » par défaut.
            // Logic montre le nom avec ou sans « .logicx » selon le projet (vu le 13/11/2026 sur un projet ouvert par template) :
            // les deux écritures désignent le même projet.
            guard sameFilename(name, current) || sameFilename(current, name) else {
                return fail("name_required", "project close needs name: '\(current)' (the current project), exactly. To close another open project, switch to it first")
            }
            let unsaved = stringParam(params, "unsaved").lowercased()
            guard ["", "save", "discard"].contains(unsaved) else { return fail("invalid_params", "unsaved must be 'save' or 'discard' (leave it out to get Logic's question back)") }
            if await userBusy() { return fail("user_busy", "the user is typing or clicking: the menu was not opened, nothing closed") }
            if let why = await pressBarItemFresh(app, ["File", "Close Project"]) { return fail("menu_failed", why == reallyDisabled ? "'File > Close Project' is disabled" : why) }
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(150))
                if !Logic.projectWindows().contains(where: { Logic.projectName(of: $0) == current }) { break }
                guard let dialog = alertWindow(app) ?? currentDialog(app, titled: "") else { continue }
                // La seule question répondue d'avance : « enregistrer avant de fermer ? », et seulement si `unsaved` le dit.
                let titles = descendants(dialog, maxDepth: 6) { str($0, kAXRoleAttribute) == "AXButton" }.map { str($0, kAXTitleAttribute) }
                let isSaveQuestion = titles.contains("Save") && titles.contains(where: { $0.hasPrefix("Don") })
                // La question doit nommer CE projet : avec plusieurs projets ouverts, une autre fenêtre peut demander la sienne.
                let questionText = ((describeDialog(dialog)["texts"] as? [String]) ?? []).joined(separator: " ")
                guard isSaveQuestion, !unsaved.isEmpty, questionText.contains(current) else {
                    return unverified(o.merging(["dialog": describeDialog(dialog), "error": "logic_dialog_open",
                        "hint": isSaveQuestion ? "the project has unsaved changes: answer with dialog, or call again with unsaved: 'save' | 'discard'" : "Logic asks something: read it and answer with dialog"]) { $1 })
                }
                let button = unsaved == "save" ? "Save" : (titles.first { $0.hasPrefix("Don") } ?? "Don’t Save")
                _ = pressNamedButton(in: dialog, [button])
                o["unsaved_changes"] = unsaved == "save" ? "saved" : "discarded"
                try? await Task.sleep(for: .milliseconds(600))
            }
            for _ in 0..<20 where Logic.projectWindows().contains(where: { Logic.projectName(of: $0) == current }) {
                try? await Task.sleep(for: .milliseconds(200))
            }
            let after = Logic.projectWindows().map { Logic.projectName(of: $0) }
            o["open_after"] = after
            o["closed"] = current
            return !after.contains(current) ? ok(o) : unverified(o.merging(["hint": "'\(current)' still has a window"]) { $1 })

        case "save_as":
            guard let main else { return fail("no_project", "no project is open") }
            var path = (stringParam(params, "path") as NSString).expandingTildeInPath
            guard path.hasPrefix("/") else { return fail("invalid_params", "project save_as needs path: absolute path of the new project, like /Users/me/Music/Logic/My Song.logicx") }
            if !path.hasSuffix(".logicx") { path += ".logicx" }
            let wanted = URL(fileURLWithPath: Logic.realPath(URL(fileURLWithPath: path).deletingLastPathComponent().path)).appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
            let name = wanted.deletingPathExtension().lastPathComponent
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: wanted.deletingLastPathComponent().path, isDirectory: &isFolder), isFolder.boolValue else {
                return fail("folder_not_found", "the folder \(wanted.deletingLastPathComponent().path) does not exist")
            }
            guard !FileManager.default.fileExists(atPath: wanted.path) else { return fail("file_exists", "\(wanted.path) already exists: nothing is ever overwritten, choose another name") }
            guard !name.isEmpty, !name.contains("/"), !name.contains(":") else { return fail("invalid_params", "the project name cannot contain / or :") }
            if await userBusy() { return fail("user_busy", "the user is typing or clicking: the menu was not opened, nothing saved") }
            // 1. Le panneau d'enregistrement de Logic.
            func savePanel() -> AXUIElement? {
                (sheets(app) + windows(app)).first { w in
                    dialogControls(w).contains { $0.kind == "field" && canon($0.label).hasPrefix("save as") }
                }
            }
            if savePanel() == nil, let why = await pressBarItemFresh(app, ["File", "Save As…"]) {
                return fail("menu_failed", why == reallyDisabled ? "'File > Save As…' is disabled" : why)
            }
            var panel: AXUIElement? = nil
            for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(150)); if let p = savePanel() { panel = p; break } }
            guard let panel else { return fail("panel_not_found", "Logic's save panel did not open") }
            func cancelPanel() { _ = pressNamedButton(in: panel, ["Cancel"]) }
            // 2. Le nom, écrit dans le champ « Save As » et relu.
            guard let field = dialogControls(panel).first(where: { $0.kind == "field" && canon($0.label).hasPrefix("save as") })?.element else {
                cancelPanel(); return fail("control_not_found", "the name field of the save panel was not found: cancelled")
            }
            AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, name as CFTypeRef)
            try? await Task.sleep(for: .milliseconds(300))
            guard str(field, kAXValueAttribute) == name else { cancelPanel(); return fail("name_not_written", "the name field reads '\(str(field, kAXValueAttribute))' instead of '\(name)': cancelled, nothing saved") }
            o["panel_folder"] = dialogControls(panel).first { $0.kind == "popup" && canon($0.label).hasPrefix("where") }?.value ?? ""
            // Les fichiers déjà ouverts avant l'enregistrement : le projet enregistré sera un fichier qui n'en fait pas partie
            // (relecture du 11/11/2026 : un autre projet ouvert du même nom ne doit jamais être pris pour lui, ni déplacé).
            let pathsBefore = Set(Logic.projectWindows().compactMap { Logic.projectPath(of: $0).map { Logic.realPath($0) } })
            guard pressNamedButton(in: panel, ["Save"]) else { cancelPanel(); return fail("button_not_found", "the Save button of the panel was not found: cancelled") }
            // 3. Logic écrit le projet dans le dossier que montre son panneau. Une question (« existe déjà, remplacer ? ») est
            //    annulée : on n'écrase jamais.
            var savedPath: String? = nil
            for _ in 0..<240 {
                try? await Task.sleep(for: .milliseconds(250))
                if let alert = alertWindow(app) {
                    let question = describeDialog(alert)
                    _ = pressNamedButton(in: alert, ["Cancel"])
                    try? await Task.sleep(for: .milliseconds(300))
                    if let still = savePanel() { _ = pressNamedButton(in: still, ["Cancel"]) }
                    return unverified(o.merging(["dialog": question, "error": "logic_asked",
                        "hint": "Logic asked a question while saving (a project of that name may already exist in the panel's folder): it was cancelled and nothing was saved"]) { $1 })
                }
                if savePanel() == nil, let p = Logic.projectWindows().lazy.filter({ Logic.projectName(of: $0) == name })
                    .compactMap({ Logic.projectPath(of: $0) }).first(where: { !pathsBefore.contains(Logic.realPath($0)) }) {
                    savedPath = p
                    break
                }
            }
            guard let savedPath else { return unverified(o.merging(["hint": "no project named '\(name)' with a file was read within 60 s"]) { $1 }) }
            o["name"] = name
            let saved = URL(fileURLWithPath: Logic.realPath(savedPath))
            if saved.path == wanted.path {
                o["path"] = saved.path
                return ok(o)
            }
            // 4. Le panneau a écrit ailleurs que demandé (son dossier ne se choisit pas sans frappe). On ferme le projet, on
            //    déplace son paquet à l'endroit voulu, et on le rouvre de là : le résultat est celui demandé, et il est relu.
            o["saved_first_at"] = saved.path
            if let why = await pressBarItemFresh(app, ["File", "Close Project"]) {
                return unverified(o.merging(["path": saved.path, "hint": "the project was saved at \(saved.path), but could not be closed to move it to \(wanted.path): \(why)"]) { $1 })
            }
            func savedStillOpen() -> Bool {
                Logic.projectWindows().contains { Logic.projectPath(of: $0).map { Logic.realPath($0) } == saved.path }
            }
            var closed = false
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(200))
                if !savedStillOpen() { closed = true; break }
                if let question = openQuestion(app) {
                    return unverified(o.merging(["dialog": question, "path": saved.path, "error": "logic_dialog_open",
                        "hint": "the project was saved at \(saved.path); Logic asks something before closing it, so it was not moved to \(wanted.path)"]) { $1 })
                }
            }
            // Un paquet n'est jamais déplacé tant que Logic le tient ouvert.
            guard closed else {
                return unverified(o.merging(["path": saved.path, "hint": "the project was saved at \(saved.path), but its window did not close within 8 s, so it was not moved to \(wanted.path)"]) { $1 })
            }
            do { try FileManager.default.moveItem(at: saved, to: wanted) }
            catch {
                return unverified(o.merging(["path": saved.path, "hint": "the project is saved at \(saved.path) but could not be moved to \(wanted.path): \(error.localizedDescription). It is closed: open it with project {action: 'open'}"]) { $1 })
            }
            guard let logic = Logic.running(), let appURL = logic.bundleURL else { return fail("logic_not_running", "Logic Pro is not running") }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            _ = try? await NSWorkspace.shared.open([wanted], withApplicationAt: appURL, configuration: configuration)
            for _ in 0..<80 {
                try? await Task.sleep(for: .milliseconds(250))
                if Logic.projectWindows().contains(where: { Logic.projectPath(of: $0).map { Logic.realPath($0) } == wanted.path }) { break }
            }
            let reopened = Logic.projectWindows().contains { Logic.projectPath(of: $0).map { Logic.realPath($0) } == wanted.path }
            o["path"] = wanted.path
            o["moved"] = true
            return reopened ? ok(o) : unverified(o.merging(["hint": "the project is at \(wanted.path) but its window was not read after reopening: call project {} in a moment"]) { $1 })

        default:
            return fail("not_implemented", "project \(action) is not available yet")
        }
    }

    // MARK: - app : lancer ou quitter Logic Pro

    static func appCommand(params: [String: Value]) async -> CallTool.Result {
        let action = stringParam(params, "action").lowercased()
        var o: [String: Any] = ["tool": toolName, "command": "app", "action": action.isEmpty ? "read" : action]
        func describe(_ process: NSRunningApplication?) -> [String: Any] {
            guard let process else { return ["running": false] }
            var d: [String: Any] = ["running": true, "bundle_id": process.bundleIdentifier ?? "", "active": process.isActive, "hidden": process.isHidden]
            if let url = process.bundleURL, let bundle = Bundle(url: url) {
                d["version"] = (bundle.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
                d["app"] = url.lastPathComponent
            }
            return d
        }
        switch action {
        case "":
            return ok(o.merging(describe(Logic.running())) { $1 }.merging(["open_projects": Logic.projectWindows().map { Logic.projectName(of: $0) }]) { $1 })
        case "launch":
            if let process = Logic.running() {
                return ok(o.merging(describe(process)) { $1 }.merging(["note": "Logic Pro is already running"]) { $1 })
            }
            guard let url = Logic.bundleIdentifiers.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first else {
                return fail("logic_not_installed", "no Logic Pro was found on this Mac (looked for: " + Logic.bundleIdentifiers.joined(separator: ", ") + ")")
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false   // Logic se lance sans prendre le clavier de l'utilisateur
            do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration) }
            catch { return fail("launch_failed", "macOS could not launch Logic Pro: \(error.localizedDescription)") }
            // Lancé, puis joignable par l'Accessibilité (Logic met plusieurs secondes à charger).
            for _ in 0..<160 {
                try? await Task.sleep(for: .milliseconds(500))
                if Logic.app() != nil, let app = Logic.app(), menuBar(app) != nil { break }
            }
            guard let process = Logic.running(), Logic.app() != nil else {
                return unverified(o.merging(["hint": "Logic Pro was asked to launch but is not reachable after 80 s"]) { $1 })
            }
            o.merge(describe(process)) { $1 }
            if let app = Logic.app(), let question = openQuestion(app) { o["dialog"] = question }
            o["open_projects"] = Logic.projectWindows().map { Logic.projectName(of: $0) }
            return ok(o)
        case "quit":
            guard case .value(true) = strictBoolParam(params, "confirmed") else {
                return fail("confirmation_required", "app quit closes Logic Pro and every open project: call again with confirmed: true")
            }
            guard let process = Logic.running() else { return ok(o.merging(["running": false, "note": "Logic Pro is not running"]) { $1 }) }
            let projects = Logic.projectWindows().map { Logic.projectName(of: $0) }
            o["open_projects_before"] = projects
            // Demande polie : si un projet a des changements non enregistrés, Logic pose sa question, qui est rendue telle quelle.
            guard process.terminate() else { return fail("quit_refused", "Logic Pro did not accept the request to quit") }
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(250))
                if process.isTerminated || Logic.running() == nil { break }
                if let app = Logic.app(), let question = openQuestion(app) {
                    return unverified(o.merging(["dialog": question, "running": true, "error": "logic_dialog_open",
                                                 "hint": "Logic asks something before quitting (unsaved changes): read it and answer with dialog. Nothing was answered"]) { $1 })
                }
            }
            let gone = Logic.running() == nil
            o["running"] = !gone
            return gone ? ok(o) : unverified(o.merging(["hint": "Logic Pro is still running 15 s after the request to quit"]) { $1 })
        default:
            return fail("invalid_params", "app takes action: launch | quit (nothing = read whether Logic Pro is running)")
        }
    }
}
