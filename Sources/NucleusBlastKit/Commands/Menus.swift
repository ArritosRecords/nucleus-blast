import AppKit
import ApplicationServices
import Foundation
import MCP

/// Commandes GÉNÉRIQUES.
///
/// Après le relevé de tous les menus de Logic (10 636 commandes, que `find` interroge), cinq mécanismes
/// couvrent presque tout Logic. Ce fichier les rend génériques, toujours par l'Accessibilité et avec relecture :
///   - `menu` / `menu_list`  : un article de la barre de menus par son chemin (« File > Bounce > Regions in Place… ») ;
///   - `local_menu`          : menus Edit / Functions / View / Options… de la barre d'une zone ou d'un éditeur ;
///   - `context_menu`        : menu du clic droit d'une région, d'un en-tête de piste, d'une tranche, d'un bouton ;
///   - `select`              : sélection de régions par l'attribut AXSelected (jamais AXPress : il ouvre l'éditeur) ;
///   - `dialog`              : lire un dialogue ou une feuille, écrire un champ, cocher, presser un bouton nommé ;
///   - `mute` / `solo`       : bouton de la tranche ; s'il est hors de l'écran, Mixer ouvert en fenêtre séparée ;
///   - `preset_save`         : menu des réglages du plug-in > Save As… (dans Nucleus, il lui faut la fenêtre du plug-in).
///
/// Garde-fous (voir `PROPOSITIONS-MCP.md`, « Liste rouge ») :
///   - lire un menu ne presse jamais rien et le referme (AXCancel) ;
///   - un article interdit n'est jamais pressé (réglages remis à zéro, raccourcis écrasés, envois, téléchargements, quitter) ;
///   - tout autre article qui n'est pas de simple affichage ou sélection demande `confirmed: true` ;
///   - un bouton de dialogue n'est jamais pressé sans `confirmed: true`, et jamais « par défaut ».
extension Nucleus {

    static func genericCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        guard let app = Logic.app() else { return fail("logic_not_running", "Logic Pro is not running (see app {} and health {})") }
        // Les dialogues et la barre de menus existent même sans projet ouvert (Logic qui charge un projet et pose une
        // question, fenêtre « Choose a Project »…) : ces trois commandes n'exigent pas la fenêtre d'un projet.
        let main: AXUIElement
        if let window = Logic.mainWindow() {
            main = window
        } else if ["dialog", "menu", "menu_list"].contains(command) {
            main = windows(app).first ?? app
        } else {
            return fail("no_project_window", "no project window is open in Logic Pro: open or create a project (project {action: 'open' | 'new'})")
        }
        AXUIElementSetMessagingTimeout(app, 2.5)
        // Un dialogue d'alerte bloque tout, sauf la commande `dialog` qui sert justement à le lire et à y répondre.
        if command != "dialog", let alert = alertWindow(app) {
            var o = describeDialog(alert)
            o.merge(["tool": toolName, "command": command, "error": "logic_dialog_open",
                     "hint": "A Logic alert is open: read it and answer with `dialog` (never answered automatically)."]) { $1 }
            return unverified(o)
        }
        switch command {
        case "menu", "menu_list": return await menuBarCommand(app: app, main: main, command: command, params: params)
        case "local_menu": return await localMenuCommand(app: app, main: main, params: params)
        case "context_menu": return await contextMenuCommand(app: app, main: main, params: params)
        case "select": return await selectCommand(app: app, main: main, params: params)
        case "dialog": return await dialogCommand(app: app, params: params)
        case "mute", "solo", "arm", "input_monitoring": return await muteSoloCommand(app: app, main: main, which: command, params: params)
        default: return fail("unknown_command", command)
        }
    }

    // MARK: - Titres, raccourcis, risques

    /// `index` : absent → nil ; présent mais illisible ou négatif → erreur (jamais « 0 » en silence).
    static func indexParam(_ params: [String: Value]) -> (value: Int?, error: CallTool.Result?) {
        guard params["index"] != nil else { return (nil, nil) }
        guard let i = intParamOrNil(params, "index"), i >= 0 else { return (nil, fail("invalid_params", "index must be an integer >= 0")) }
        return (i, nil)
    }

    static func segments(_ path: String) -> [String] {
        path.components(separatedBy: ">").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Comparaison tolérante d'un titre de menu : « ... » = « … », apostrophes droites ou courbes, casse.
    static func canon(_ t: String) -> String {
        t.replacingOccurrences(of: "...", with: "…").replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func findTitled(_ items: [AXUIElement], _ title: String) -> AXUIElement? {
        items.first { str($0, kAXTitleAttribute) == title } ?? items.first { canon(str($0, kAXTitleAttribute)) == canon(title) }
    }

    /// Titres réels d'un article et de ses menus parents, de la barre vers l'article (« File », « Bounce », « Regions in Place… »).
    static func menuPathTitles(of item: AXUIElement) -> [String] {
        var titles: [String] = []
        var cur: AXUIElement? = item
        for _ in 0..<12 {
            guard let c = cur else { break }
            let r = str(c, kAXRoleAttribute)
            if r == "AXMenuItem" || r == "AXMenuBarItem" { titles.insert(str(c, kAXTitleAttribute), at: 0) }
            if r == "AXMenuBar" || r == "AXApplication" { break }
            cur = parent(c)
        }
        return titles
    }

    static func submenuOf(_ item: AXUIElement) -> AXUIElement? {
        children(item).first { str($0, kAXRoleAttribute) == "AXMenu" }
    }

    static func menuItems(_ menu: AXUIElement) -> [AXUIElement] {
        children(menu).filter { ["AXMenuItem", "AXMenuBarItem"].contains(str($0, kAXRoleAttribute)) }
    }

    static func shortcutText(_ e: AXUIElement) -> String {
        let special: [UInt32: String] = [13: "Return", 3: "Enter", 8: "Delete", 127: "Delete", 9: "Tab", 27: "Esc", 32: "Space",
            0xF700: "Up", 0xF701: "Down", 0xF702: "Left", 0xF703: "Right", 0xF728: "Fwd-Delete", 0xF729: "Home", 0xF72B: "End",
            0xF72C: "PageUp", 0xF72D: "PageDown", 0xF704: "F1", 0xF705: "F2", 0xF706: "F3", 0xF707: "F4", 0xF708: "F5", 0xF709: "F6",
            0xF70A: "F7", 0xF70B: "F8", 0xF70C: "F9", 0xF70D: "F10", 0xF70E: "F11", 0xF70F: "F12"]
        let ch = (attr(e, "AXMenuItemCmdChar") as? String) ?? ""
        var key = ch
        if let u = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 {
            if let n = special[u.value] { key = n } else if u.value < 32 || (u.value >= 0xF700 && u.value <= 0xF8FF) { key = "" }
        }
        if key.isEmpty { return "" }
        let m = (attr(e, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue ?? 0
        var parts: [String] = []
        if m & 4 != 0 { parts.append("Control") }
        if m & 2 != 0 { parts.append("Option") }
        if m & 1 != 0 { parts.append("Shift") }
        if m & 8 == 0 { parts.append("Command") }
        parts.append(key.count == 1 ? key.uppercased() : key)
        return parts.joined(separator: "-")
    }

    static func itemInfo(_ e: AXUIElement) -> [String: Any]? {
        let t = str(e, kAXTitleAttribute)
        guard !t.isEmpty else { return nil }
        var o: [String: Any] = ["title": t]
        let sc = shortcutText(e); if !sc.isEmpty { o["shortcut"] = sc }
        if (attr(e, kAXEnabledAttribute) as? Bool) == false { o["enabled"] = false }
        let mark = (attr(e, "AXMenuItemMarkChar") as? String) ?? ""; if !mark.isEmpty { o["checked"] = true }
        if submenuOf(e) != nil { o["submenu"] = true }
        return o
    }

    enum MenuRisk { case free, confirm, forbidden(String) }

    /// Articles jamais pressés par une commande générique (liste rouge de PROPOSITIONS-MCP.md).
    static let forbiddenFragments: [(String, String)] = [
        ("reset all settings", "resets Logic's settings, control bar and inspectors"),
        ("initialize all key commands", "overwrites the key command set"), ("initialize selection", "overwrites key commands"),
        ("initialize unused", "overwrites key commands"), ("import key commands", "overwrites key commands"),
        ("merge key commands", "changes the key command set"), ("quit logic pro", "quits Logic"), ("force quit", "quits an app"),
        ("manage subscriptions", "account action"), ("sound library", "downloads content: the user's decision"),
        ("download", "downloads content: the user's decision"), ("provide logic pro feedback", "sends data outside"),
        ("privacy & analytics", "privacy setting: the user's decision"), ("mail…", "sends data outside"),
        ("airdrop…", "sends data outside"), ("song to ", "sends data outside"), ("project to garageband", "sends data outside"),
        ("clean up…", "deletes project files: to be done by the user"), ("delete undo history", "removes every undo step"),
        ("delete files", "deletes audio files"), ("optimize file", "rewrites audio files, irreversible"),
        ("revert to backup", "not undoable"), ("move file out of project", "moves audio files"),
        ("rebuild defaults", "resets control surface support"), ("reset all warnings", "resets notifications"),
        ("create support profile", "collects system data for Apple"), ("learn about", "opens a web page"),
        ("key commands > presets", "replaces the whole key command set"), ("delete mixer undo history", "removes every mixer undo step"),
    ]
    /// Phrases propres aux dialogues (en plus de la liste rouge) : un dialogue qui en parle est laissé à l'utilisateur.
    static let forbiddenDialogPhrases = ["trash", "purchase", "subscription", "password", "sign in", "apple account", "icloud", "permanently"]
    /// Simple affichage, navigation ou sélection : pas besoin de `confirmed`.
    static let freePrefixes = ["show ", "hide ", "select ", "deselect", "invert selection", "go to", "scroll", "zoom", "catch "]

    static let destructiveWords = ["delete", "remove", "replace", "revert", "reset", "close", "consolidate", "in place", "flatten",
                                   "unpack", "clear", "erase", "strip silence", "initialize", "discard"]

    /// D'où vient l'article : barre de menus, menu local d'une fenêtre (son nom et le titre de la fenêtre), ou clic droit.
    enum MenuOrigin { case bar, local(menu: String, window: String), context }
    /// Mots qui, dans un menu View local, signalent une action et non un simple affichage (revue du 10/11/2026 :
    /// le View du Project Audio contient « Delete Selected Audio File Groups », « Create Group… »).
    static let actionPrefixes = ["create", "delete", "group", "new", "add", "remove", "import", "export", "save", "rename", "sort", "ungroup"]
    /// Seuls articles pressables dans la fenêtre Key Commands (le reste écrase ou réinitialise les raccourcis).
    static let keyCommandsAllowed: Set<String> = ["copy key commands to clipboard", "expand all", "collapse all", "scroll to selection"]

    static func menuRisk(path: [String], origin: MenuOrigin = .bar) -> MenuRisk {
        let segs = path.map(canon)
        guard let last = segs.last, !last.isEmpty else { return .forbidden("empty path") }
        var context: [String] = []
        switch origin {
        case .bar:
            guard let top = segs.first, !top.isEmpty, top != "apple" else { return .forbidden("the Apple menu is outside Logic") }
        case let .local(menu, window):
            context = [canon(window), canon(menu)]
            if canon(window).contains("key command") {
                return keyCommandsAllowed.contains(last) ? .free : .forbidden("in the Key Commands window only Copy to Clipboard, Expand All, Collapse All and Scroll to Selection are allowed")
            }
        case .context:
            context = ["context"]
        }
        // Le sous-menu Services lance des actions d'AUTRES applications.
        if segs.contains("services") { return .forbidden("the Services menu runs actions of other apps") }
        let joined = (context + segs).joined(separator: " > ")
        for (frag, why) in forbiddenFragments where joined.contains(frag) { return .forbidden(why) }
        if destructiveWords.contains(where: { last.contains($0) }) { return .confirm }
        let freeByPrefix = freePrefixes.contains { last.hasPrefix($0) }
        switch origin {
        case .bar:
            let top = segs[0]
            if top == "view" || top == "window" { return .free }
            return ["file", "edit", "track", "navigate", "record", "mix"].contains(top) && freeByPrefix ? .free : .confirm
        case let .local(menu, _):
            if canon(menu) == "view" { return actionPrefixes.contains { last.hasPrefix($0) } ? .confirm : .free }
            return freeByPrefix ? .free : .confirm
        case .context:
            return freeByPrefix ? .free : .confirm
        }
    }

    static func isDestructive(_ path: [String]) -> Bool {
        let last = canon(path.last ?? "")
        return destructiveWords.contains { last.contains($0) }
    }

    /// Clavier ET souris au repos (pour une commande qui met Logic devant) : ne compte ni les déplacements du pointeur.
    @discardableResult
    static func waitUserQuiet(quiet: Double = 3.0, timeout: Double = 120) async -> Double {
        func idle() -> Double {
            [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]
                .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
        }
        var waited = 0.0
        while idle() < quiet && waited < timeout { try? await Task.sleep(for: .milliseconds(250)); waited += 0.25 }
        return waited
    }

    /// Vrai si l'utilisateur tape encore après l'attente : la commande refuse alors d'ouvrir un menu (revue du 10/11/2026 :
    /// un menu ouvert pendant la frappe en recevrait les lettres, et Retour presserait un article).
    static func keyboardBusy(timeout: Double = 45) async -> Bool {
        await waitKeyboardQuiet(quiet: 3.0, timeout: timeout)
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < 3.0
    }

    static func userBusy(timeout: Double = 45) async -> Bool {
        await waitUserQuiet(quiet: 3.0, timeout: timeout)
        return ([CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0) < 3.0
    }

    static let busyHint = "the user is typing: no Logic menu is opened while the keyboard is in use. Try again in a moment."

    static func cancelMenu(_ root: AXUIElement?, app: AXUIElement) async {
        if let root { _ = AXUIElementPerformAction(root, kAXCancelAction as CFString) }
        try? await Task.sleep(for: .milliseconds(200))
        // Secours : Échap au SEUL processus Logic, et seulement si CE menu (ou un menu à la racine de l'app) est encore affiché.
        // Les menus locaux et ceux des plug-ins sont rattachés dans leur fenêtre : on regarde donc aussi `root` lui-même.
        if (root.map(isOnScreen) ?? false) || children(app).contains(where: { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }) {
            var pid: pid_t = 0
            if AXUIElementGetPid(app, &pid) == .success { postKey(pid, 53) }
        }
    }

    // MARK: - État de l'interface (ce qui a changé après une action)

    static func windowTitles(_ app: AXUIElement) -> [String] {
        windows(app).map { str($0, kAXTitleAttribute) + "|" + str($0, kAXSubroleAttribute) }
    }

    static func sheets(_ app: AXUIElement) -> [AXUIElement] {
        windows(app).flatMap { w in children(w).filter { str($0, kAXRoleAttribute) == "AXSheet" } }
    }

    /// Ce qui est apparu depuis `before` : fenêtres, feuille, alerte. La feuille ou l'alerte est décrite (jamais répondue).
    static func uiChanges(app: AXUIElement, before: [String], sheetsBefore: Int) -> [String: Any] {
        var o: [String: Any] = [:]
        let now = windowTitles(app)
        let opened = now.filter { !before.contains($0) }.map { $0.components(separatedBy: "|").first ?? $0 }
        let closed = before.filter { !now.contains($0) }.map { $0.components(separatedBy: "|").first ?? $0 }
        if !opened.isEmpty { o["windows_opened"] = opened }
        if !closed.isEmpty { o["windows_closed"] = closed }
        if let alert = alertWindow(app) {
            o["dialog"] = describeDialog(alert)
        } else if sheets(app).count > sheetsBefore, let sheet = sheets(app).last {
            o["dialog"] = describeDialog(sheet)
        } else if let w = windows(app).first(where: { !before.contains(str($0, kAXTitleAttribute) + "|" + str($0, kAXSubroleAttribute)) && isDialogLike($0) }) {
            o["dialog"] = describeDialog(w)
        }
        return o
    }

    // MARK: - menu / menu_list (barre de menus)

    static func menuBarCommand(app: AXUIElement, main: AXUIElement, command: String, params: [String: Value]) async -> CallTool.Result {
        let path = segments(stringParam(params, "path"))
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        let activate = boolParamOrNil(params, "activate") ?? false
        guard let barRef = attr(app, kAXMenuBarAttribute) else { return fail("menu_bar_not_found", "Logic's menu bar is not reachable") }
        let bar = ax(barRef)
        let tops = menuItems(bar)
        if command == "menu_list", path.isEmpty {
            return ok(["tool": toolName, "command": command, "path": "", "entries": tops.compactMap(itemInfo).filter { ($0["title"] as? String) != "Apple" }])
        }
        guard !path.isEmpty else { return fail("invalid_params", "menu requires path: 'File > Bounce > Regions in Place…' (exact titles, see menu_list)") }
        guard let top = findTitled(tops, path[0]) else {
            return fail("menu_not_found", "no menu titled '\(path[0])'. Menus: " + tops.map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty && $0 != "Apple" }.joined(separator: ", "))
        }
        if command == "menu" {
            switch menuRisk(path: path, origin: .bar) {
            case let .forbidden(why): return fail("forbidden_item", "'\(path.joined(separator: " > "))' is never pressed by this tool (\(why)).")
            case .confirm where !confirmed:
                return fail("confirmation_required", "'\(path.joined(separator: " > "))' changes the project or opens a dialog: call again with confirmed: true"
                    + (isDestructive(path) ? " (DESTRUCTIVE: back up the project first unless it is a test project)" : ""))
            default: break
            }
        }
        // Mettre Logic devant seulement APRÈS le contrôle du risque, et jamais pendant que l'utilisateur tape ou clique.
        if activate {
            if await userBusy() { return fail("user_busy", "the user is typing or clicking: Logic is not brought to the front now. Try again in a moment.") }
            _ = await focusLogic(app)
            try? await Task.sleep(for: .milliseconds(400))
        }
        // 1) Marche « menu fermé » : les articles se lisent et se pressent sans ouvrir le menu (aucune capture du clavier).
        var node = top
        var failedAt: Int? = nil
        var available: [String] = []
        for i in 1..<max(path.count, 1) {
            let items = submenuOf(node).map(menuItems) ?? []
            available = items.map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
            guard let next = findTitled(items, path[i]) else { failedAt = i; break }
            node = next
        }
        var openedRoot: AXUIElement? = nil
        if failedAt != nil || (command == "menu_list" && (submenuOf(node).map(menuItems) ?? []).isEmpty) {
            // 2) Sous-menu rempli seulement à l'ouverture (Key Commands, Revert to, Project Alternatives…) : on ouvre le menu.
            if await keyboardBusy() { return fail("user_busy", busyHint) }
            press(top)
            try? await Task.sleep(for: .milliseconds(450))
            guard let root = submenuOf(top), isOnScreen(root) else {
                await cancelMenu(submenuOf(top), app: app)
                return fail("menu_open_failed", "the '\(path[0])' menu did not open")
            }
            openedRoot = root
            var menu = root
            node = top
            failedAt = nil
            for i in 1..<max(path.count, 1) {
                let items = menuItems(menu)
                available = items.map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
                guard let next = findTitled(items, path[i]) else { failedAt = i; break }
                node = next
                if i < path.count - 1 || command == "menu_list" {
                    if let sub = await openSubmenuRetry(next) { menu = sub } else if i < path.count - 1 { failedAt = i + 1; available = []; break }
                }
            }
        }
        if let failedAt {
            await cancelMenu(openedRoot, app: app)
            let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
            return fail("menu_item_not_found", "'\(path[min(failedAt, path.count - 1)])' not found under '\(path.prefix(failedAt).joined(separator: " > "))'. "
                + "Available: " + available.prefix(60).joined(separator: " | ")
                + (front.contains("Logic") ? "" : ". Logic is not frontmost (\(front)): some menus (Edit…) are only complete with activate: true"))
        }
        if command == "menu_list" {
            guard let listed = submenuOf(node) else {
                await cancelMenu(openedRoot, app: app)
                return fail("not_a_submenu", "'\(path.joined(separator: " > "))' is a command, not a menu: nothing to list")
            }
            let items = menuItems(listed)
            let entries = items.compactMap(itemInfo)
            await cancelMenu(openedRoot, app: app)
            return ok(["tool": toolName, "command": command, "path": path.joined(separator: " > "), "entries": entries, "count": entries.count])
        }
        guard submenuOf(node) == nil else {
            await cancelMenu(openedRoot, app: app)
            return fail("is_submenu", "'\(path.joined(separator: " > "))' is a submenu, not a command: list it with menu_list")
        }
        guard (attr(node, kAXEnabledAttribute) as? Bool) != false else {
            await cancelMenu(openedRoot, app: app)
            return fail("item_disabled", "'\(path.joined(separator: " > "))' is greyed out (nothing selected, wrong focus, or Logic not frontmost: try activate: true)")
        }
        // Revue de sécurité du 10/11/2026 : la décision se prend sur les titres RÉELS de l'article et de ses menus parents.
        let actual = menuPathTitles(of: node)
        switch menuRisk(path: actual.isEmpty ? path : actual, origin: .bar) {
        case let .forbidden(why):
            await cancelMenu(openedRoot, app: app)
            return fail("forbidden_item", "'\(actual.joined(separator: " > "))' is never pressed by this tool (\(why)).")
        case .confirm where !confirmed:
            await cancelMenu(openedRoot, app: app)
            return fail("confirmation_required", "'\(actual.joined(separator: " > "))' changes the project or opens a dialog: call again with confirmed: true")
        default: break
        }
        let before = windowTitles(app), sheetsBefore = sheets(app).count
        let markBefore = !((attr(node, "AXMenuItemMarkChar") as? String) ?? "").isEmpty
        let code = AXUIElementPerformAction(node, kAXPressAction as CFString)
        try? await Task.sleep(for: .milliseconds(700))
        if openedRoot != nil { await cancelMenu(nil, app: app) }
        var o: [String: Any] = ["tool": toolName, "command": "menu", "pressed": path.joined(separator: " > "), "ax_code": Int(code.rawValue)]
        o.merge(uiChanges(app: app, before: before, sheetsBefore: sheetsBefore)) { $1 }
        // Relecture de la coche (articles à bascule) sur l'élément relu par le chemin fermé.
        var re: AXUIElement? = findTitled(menuItems(bar), path[0])
        for i in 1..<path.count { re = re.flatMap { submenuOf($0) }.flatMap { findTitled(menuItems($0), path[i]) } }
        if let re {
            let markAfter = !((attr(re, "AXMenuItemMarkChar") as? String) ?? "").isEmpty
            if markBefore != markAfter || markAfter { o["checked_before"] = markBefore; o["checked_after"] = markAfter }
        }
        if isDestructive(path) { o["risk"] = "destructive" }
        // AXPress renvoie parfois une erreur alors que l'article a bien agi : le code est rapporté, pas interprété.
        // « verified » = Logic a montré l'effet attendu. Pour un article quelconque on ne connaît pas cet effet : seule une
        // coche qui a basculé le prouve. Sinon l'appui est dit, ce qui est apparu est décrit, et rien n'est annoncé vérifié.
        let flipped = (o["checked_before"] as? Bool).flatMap { before in (o["checked_after"] as? Bool).map { $0 != before } } ?? false
        o["verified"] = flipped
        if !flipped { o["note"] = "the item was pressed; what appeared is described here, but its effect on the project is not verified: read it with the matching command" }
        return ok(o)
    }

    /// `openSubmenu` avec un second essai : si l'utilisateur bouge la souris, un sous-menu tout juste ouvert peut se refermer.
    static func openSubmenuRetry(_ item: AXUIElement) async -> AXUIElement? {
        if let m = await openSubmenu(item) { return m }
        try? await Task.sleep(for: .milliseconds(350))
        return await openSubmenu(item)
    }

    // MARK: - Descente dans un menu OUVERT (menus locaux, clics droits)

    enum OpenMenuOutcome { case listed([[String: Any]]), pressed([String]), failure(String, String) }

    /// `root` est un menu ouvert. Sans `path` : liste la racine. Si le chemin finit sur un SOUS-MENU : le liste.
    /// S'il finit sur une COMMANDE : elle n'est pressée que si `listOnly` est faux ET que le risque, évalué sur les titres
    /// RÉELS des articles traversés (pas sur le texte demandé), l'autorise. Revue de sécurité du 10/11/2026 : aucune pression
    /// sans cette vérification, et le menu est refermé sur tout chemin qui ne presse rien.
    static func walkOpenMenu(root: AXUIElement, app: AXUIElement, path: [String], origin: MenuOrigin, confirmed: Bool, listOnly: Bool) async -> OpenMenuOutcome {
        var menu = root
        var actual: [String] = []
        for (i, seg) in path.enumerated() {
            let items = menuItems(menu)
            guard let item = findTitled(items, seg) else {
                // Les titres se lisent AVANT de refermer le menu : fermé, il ne rend plus rien (vu le 11/11/2026 : liste vide).
                let available = items.map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }.prefix(70).joined(separator: " | ")
                await cancelMenu(root, app: app)
                return .failure("menu_item_not_found", "'\(seg)' not found" + (i > 0 ? " under '\(actual.joined(separator: " > "))'" : "") + ". Available: " + available)
            }
            actual.append(str(item, kAXTitleAttribute))
            let last = i == path.count - 1
            let hasSubmenu = submenuOf(item) != nil
            if last && !hasSubmenu {
                if listOnly { await cancelMenu(root, app: app); return .failure("not_a_submenu", "'\(seg)' is a command, not a submenu") }
                switch menuRisk(path: actual, origin: origin) {
                case let .forbidden(why):
                    await cancelMenu(root, app: app)
                    return .failure("forbidden_item", "'\(actual.joined(separator: " > "))' is never pressed by this tool (\(why)).")
                case .confirm where !confirmed:
                    await cancelMenu(root, app: app)
                    return .failure("confirmation_required", "'\(actual.joined(separator: " > "))' acts on the project: call again with confirmed: true"
                        + (isDestructive(actual) ? " (DESTRUCTIVE: back up the project first unless it is a test project)" : ""))
                default: break
                }
                guard (attr(item, kAXEnabledAttribute) as? Bool) != false else { await cancelMenu(root, app: app); return .failure("item_disabled", "'\(seg)' is greyed out") }
                let code = AXUIElementPerformAction(item, kAXPressAction as CFString)
                try? await Task.sleep(for: .milliseconds(250))
                if code != .success, isOnScreen(root) {   // la pression n'a pas pris : ne pas laisser le menu ouvert
                    await cancelMenu(root, app: app)
                    return .failure("press_failed", "'\(seg)' did not respond to the press (AX code \(code.rawValue)): menu closed, nothing done")
                }
                return .pressed(actual)
            }
            guard hasSubmenu, let sub = await openSubmenuRetry(item) else {
                await cancelMenu(root, app: app)
                return .failure("menu_walk_failed", "the submenu '\(seg)' did not open")
            }
            menu = sub
        }
        let entries = menuItems(menu).compactMap(itemInfo)
        await cancelMenu(root, app: app)
        return .listed(entries)
    }

    /// Menu ouvert par un clic droit (AXShowMenu) : pas toujours rattaché à l'élément. On le cherche chez ses parents, à la
    /// racine de l'app, puis en balayant l'écran autour de l'élément (un article trouvé donne son menu racine).
    static func openedMenu(near element: AXUIElement, app: AXUIElement) async -> AXUIElement? {
        func topMenu(from e: AXUIElement) -> AXUIElement? {
            var cur: AXUIElement? = e, top: AXUIElement? = nil
            for _ in 0..<12 {
                guard let c = cur else { break }
                let r = str(c, kAXRoleAttribute)
                if r == "AXMenu" { top = c }
                if r != "AXMenu" && r != "AXMenuItem" { break }
                cur = parent(c)
            }
            return top
        }
        let sys = AXUIElementCreateSystemWide()
        // Relecture du 11/11/2026 : jusqu'à des milliers de tests de position ; à 1 s chacun, une app figée sous la zone pouvait
        // bloquer l'appel des heures. 0,1 s chacun, et une limite de durée totale plus bas.
        AXUIElementSetMessagingTimeout(sys, 0.1)
        let scanStarted = Date()
        let origin = position(element)
        var size = CGSize.zero
        size = sizeOf(element)
        let cx = origin.x + min(size.width / 2, 60), cy = origin.y + size.height / 2
        for attempt in 0..<4 {
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 350 : 200))
            var node: AXUIElement? = element
            for _ in 0..<7 {
                guard let current = node else { break }
                if let m = children(current).first(where: { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }) { return m }
                node = parent(current)
            }
            if let m = children(app).first(where: { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }) { return m }
            for dx in stride(from: -40, through: 480, by: 40) {
                for dy in stride(from: -700, through: 700, by: 9) {
                    if Date().timeIntervalSince(scanStarted) > 6 { return nil }   // borne de durée totale
                    var el: AXUIElement?
                    if AXUIElementCopyElementAtPosition(sys, Float(cx) + Float(dx), Float(cy) + Float(dy), &el) == .success, let el,
                       ["AXMenuItem", "AXMenu"].contains(str(el, kAXRoleAttribute)) {
                        var owner: pid_t = 0, logicPid: pid_t = 0
                        AXUIElementGetPid(el, &owner); AXUIElementGetPid(app, &logicPid)
                        if owner == logicPid, let top = topMenu(from: el) { return top }   // jamais le menu d'une autre app
                    }
                }
            }
        }
        return nil
    }

    /// Marche bornée dans une fenêtre : ne descend pas dans les longues listes (Loop Browser, Library, régions).
    static func collectLimited(_ root: AXUIElement, maxDepth: Int = 16, _ match: (AXUIElement) -> Bool) -> [AXUIElement] {
        var out: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ d: Int) {
            if match(e) { out.append(e) }
            guard d < maxDepth else { return }
            var kids = children(e)
            if ["AXOutline", "AXTable", "AXList", "AXBrowser"].contains(str(e, kAXRoleAttribute)) || kids.count > 150 { kids = Array(kids.prefix(12)) }
            for k in kids { walk(k, d + 1) }
        }
        walk(root, 0)
        return out
    }

    static func finishOpenMenu(_ outcome: OpenMenuOutcome, base: [String: Any], app: AXUIElement, before: [String], sheetsBefore: Int,
                               path: [String]) async -> CallTool.Result {
        var o = base
        switch outcome {
        case let .failure(code, hint): return fail(code, hint)
        case let .listed(entries):
            o["entries"] = entries; o["count"] = entries.count; o["path"] = path.joined(separator: " > ")
            return ok(o)
        case let .pressed(actual):
            try? await Task.sleep(for: .milliseconds(700))
            o["pressed"] = actual.joined(separator: " > ")
            o.merge(uiChanges(app: app, before: before, sheetsBefore: sheetsBefore)) { $1 }
            if isDestructive(actual) { o["risk"] = "destructive" }
            o["verified"] = false
            o["note"] = "the item was pressed; what appeared is described here, but its effect on the project is not verified: read it with the matching command"
            return ok(o)
        }
    }

    /// Contrôle fait AVANT d'ouvrir le moindre menu : un chemin de la liste rouge est refusé d'emblée.
    static func forbiddenUpFront(_ path: [String], origin: MenuOrigin) -> CallTool.Result? {
        guard !path.isEmpty, case let .forbidden(why) = menuRisk(path: path, origin: origin) else { return nil }
        return fail("forbidden_item", "'\(path.joined(separator: " > "))' is never pressed by this tool (\(why)).")
    }

    // MARK: - local_menu

    static func localMenuCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let menuName = stringParam(params, "menu")
        let path = segments(stringParam(params, "path"))
        let windowName = stringParam(params, "window")
        let area = stringParam(params, "area").lowercased()
        let confirmedParam: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        let listOnly = boolParamOrNil(params, "list") ?? false
        guard !menuName.isEmpty else { return fail("invalid_params", "local_menu requires menu (Edit | Functions | View | Options | Lanes | Layout | Audio File…), optional window (title part), area (tracks | mixer), index, path") }
        let host: AXUIElement
        if windowName.isEmpty { host = main } else {
            // Relecture du 11/11/2026 : la première fenêtre « contenant » le texte pouvait être celle d'un autre projet. Un titre
            // exact gagne ; sinon une seule fenêtre doit contenir le texte, et de préférence une fenêtre de CE projet.
            let all = windows(app)
            let project = Logic.projectName(of: main)
            let exact = all.filter { str($0, kAXTitleAttribute) == windowName }
            let containing = all.filter { str($0, kAXTitleAttribute).localizedCaseInsensitiveContains(windowName) }
            let ownProject = containing.filter { str($0, kAXTitleAttribute).hasPrefix(project + " - ") || CFEqual($0, main) }
            let pick = exact.count == 1 ? exact : (containing.count == 1 ? containing : ownProject)
            guard pick.count == 1, let w = pick.first else {
                return fail(containing.isEmpty ? "window_not_found" : "window_ambiguous", (containing.isEmpty ? "no Logic window whose title contains '\(windowName)'" : "\(containing.count) windows contain '\(windowName)': give more of the title") + ". Windows: " + all.map { str($0, kAXTitleAttribute) }.joined(separator: " | "))
            }
            host = w
        }
        // Mesuré le 10/11/2026 : le nom d'un bouton de menu local est dans sa DESCRIPTION (titre vide).
        func nameOf(_ e: AXUIElement) -> String { let t = str(e, kAXTitleAttribute); return t.isEmpty ? str(e, kAXDescriptionAttribute) : t }
        var buttons = collectLimited(host) { str($0, kAXRoleAttribute) == "AXMenuButton" && canon(nameOf($0)) == canon(menuName) }
            .sorted { position($0).y < position($1).y }
        func siblings(_ b: AXUIElement) -> [String] {
            guard let p = attr(b, kAXParentAttribute) else { return [] }
            return children(ax(p)).filter { str($0, kAXRoleAttribute) == "AXMenuButton" }.map(nameOf).filter { !$0.isEmpty && !$0.contains("Tool") }
        }
        if area == "mixer" { buttons = buttons.filter { siblings($0).contains("Options") } }
        if area == "tracks" { buttons = buttons.filter { siblings($0).contains("Functions") }; if buttons.count > 1 { buttons = [buttons[0]] } }
        guard !buttons.isEmpty else {
            let all = collectLimited(host) { str($0, kAXRoleAttribute) == "AXMenuButton" && !nameOf($0).isEmpty }.map(nameOf)
            return fail("menu_button_not_found", "no '\(menuName)' menu button in that window" + (area.isEmpty ? "" : " for area '\(area)'") + ". Menu buttons there: " + Array(Set(all)).sorted().joined(separator: ", "))
        }
        let (indexGiven, indexError) = indexParam(params)
        if let indexError { return indexError }
        let index = indexGiven ?? 0
        guard buttons.count == 1 || indexGiven != nil || !area.isEmpty else {
            let desc = buttons.enumerated().map { "\($0.offset): y=\(Int(position($0.element).y)) [\(siblings($0.element).joined(separator: ", "))]" }
            return fail("menu_ambiguous", "\(buttons.count) '\(menuName)' menus in that window: give index (0 = highest on screen), area (tracks | mixer) or window. Candidates: " + desc.joined(separator: " ; "))
        }
        guard index >= 0, index < buttons.count else { return fail("invalid_params", "index out of range (0..\(buttons.count - 1))") }
        let button = buttons[index]
        let origin = MenuOrigin.local(menu: menuName, window: str(host, kAXTitleAttribute))
        if !listOnly, let refuse = forbiddenUpFront(path, origin: origin) { return refuse }
        let before = windowTitles(app), sheetsBefore = sheets(app).count
        if await keyboardBusy() { return fail("user_busy", busyHint) }
        press(button)
        guard let root = await visibleMenu(near: button, app: app) else { return fail("menu_open_failed", "the '\(menuName)' menu did not open (look at the screen: nothing was pressed)") }
        let outcome = await walkOpenMenu(root: root, app: app, path: path, origin: origin, confirmed: confirmedParam, listOnly: listOnly)
        return await finishOpenMenu(outcome, base: ["tool": toolName, "command": "local_menu", "menu": menuName,
                                                    "window": str(host, kAXTitleAttribute)], app: app, before: before, sheetsBefore: sheetsBefore, path: path)
    }

    // MARK: - context_menu

    static func allRegions(_ main: AXUIElement) -> [AXUIElement] {
        var hits: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            if str(e, kAXRoleAttribute) == "AXLayoutItem", str(e, kAXHelpAttribute).localizedCaseInsensitiveContains("region") { hits.append(e); return }
            guard depth > 0 else { return }
            for c in children(e) { walk(c, depth - 1) }
        }
        walk(main, 14)
        return hits.sorted { position($0).y != position($1).y ? position($0).y < position($1).y : position($0).x < position($1).x }
    }

    /// Nom d'une région sans son suffixe d'état (« , muted », « , selected »…).
    static func regionBaseName(_ e: AXUIElement) -> String {
        var d = str(e, kAXDescriptionAttribute)
        for suffix in [", muted", ", selected", ", looped"] { d = d.replacingOccurrences(of: suffix, with: "") }
        return d
    }

    static func contextTargets(app: AXUIElement, main: AXUIElement, kind: String, name: String) -> [AXUIElement] {
        func quoted(_ d: String) -> String {   // Track 3 “Nom” → Nom
            guard let a = d.range(of: "“"), let b = d.range(of: "”", options: .backwards), a.upperBound <= b.lowerBound else { return d }
            return String(d[a.upperBound..<b.lowerBound])
        }
        switch kind {
        case "region":
            return allRegions(main).filter { name.isEmpty || regionBaseName($0) == name || str($0, kAXDescriptionAttribute) == name }
        case "track", "track_header":
            return collectLimited(main) { str($0, kAXRoleAttribute) == "AXLayoutItem" && str($0, kAXHelpAttribute).hasPrefix("Track header") }
                .filter { let d = str($0, kAXDescriptionAttribute); return name.isEmpty || quoted(d) == name || d == name || d.hasPrefix("Track \(name) ") }
                .sorted { position($0).y < position($1).y }
        case "lane", "track_lane":
            return collectLimited(main) { str($0, kAXRoleAttribute) == "AXLayoutArea" && str($0, kAXHelpAttribute).hasPrefix("Workspace") && !str($0, kAXDescriptionAttribute).isEmpty }
                .filter { let d = str($0, kAXDescriptionAttribute); return name.isEmpty || quoted(d) == name || d.hasPrefix("Track \(name) ") }
                .sorted { position($0).y < position($1).y }
        case "strip":
            return fastMixerStrips().filter { name.isEmpty || str($0, kAXDescriptionAttribute) == name }
        case "control", "button":
            return collectLimited(main, maxDepth: 8) { ["AXCheckBox", "AXButton", "AXGroup"].contains(str($0, kAXRoleAttribute)) && str($0, kAXDescriptionAttribute) == name }
                .sorted { position($0).y < position($1).y }
        default:
            return []
        }
    }

    static func contextMenuCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let kind = stringParam(params, "target", "kind").lowercased()
        // Un seul nom : deux alias qui se contredisent sont refusés (sinon le filtre tombait et l'index visait toute la liste).
        let given = Set(["name", "region", "track", "strip"].map { stringParam(params, $0) }.filter { !$0.isEmpty })
        guard given.count <= 1 else { return fail("invalid_params", "give ONE of name | region | track | strip (got \(given.count) different values)") }
        let name = given.first ?? ""
        let path = segments(stringParam(params, "path").isEmpty ? stringParam(params, "item") : stringParam(params, "path"))
        let confirmedParam: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        let kinds = ["region", "track", "lane", "strip", "control"]
        guard kinds.contains(kind) || ["track_header", "track_lane", "button"].contains(kind) else {
            return fail("invalid_params", "context_menu requires target: " + kinds.joined(separator: " | ") + ", name (region name, track name or number, strip name, control-bar button like 'Play', 'Record', 'Cycle', 'Metronome Click', 'Control Bar'), optional index, optional path")
        }
        guard !(kind == "control" || kind == "button") || !name.isEmpty else { return fail("invalid_params", "target control requires name (e.g. 'Play')") }
        let matches = contextTargets(app: app, main: main, kind: kind, name: name)
        guard !matches.isEmpty else { return fail("target_not_found", "no \(kind) matching '\(name)' is visible in the main window") }
        let (indexGiven, indexError) = indexParam(params)
        if let indexError { return indexError }
        let index = indexGiven ?? 0
        guard matches.count == 1 || indexGiven != nil || kind == "control" || kind == "button" else {
            return fail("target_ambiguous", "\(matches.count) \(kind) elements match '\(name)': add index (0 = highest on screen). Candidates: "
                + matches.prefix(20).enumerated().map { "\($0.offset): \(str($0.element, kAXDescriptionAttribute))" }.joined(separator: " ; "))
        }
        guard index >= 0, index < matches.count else { return fail("invalid_params", "index out of range (0..\(matches.count - 1))") }
        let element = matches[index]
        let listOnly = boolParamOrNil(params, "list") ?? false
        if !listOnly, let refuse = forbiddenUpFront(path, origin: .context) { return refuse }
        let before = windowTitles(app), sheetsBefore = sheets(app).count
        if await keyboardBusy() { return fail("user_busy", busyHint) }
        _ = AXUIElementPerformAction(element, "AXShowMenu" as CFString)
        guard let root = await openedMenu(near: element, app: app) else {
            return fail("menu_open_failed", "the context menu of that \(kind) did not open (element off screen, or no menu on it)")
        }
        let outcome = await walkOpenMenu(root: root, app: app, path: path, origin: .context, confirmed: confirmedParam, listOnly: listOnly)
        return await finishOpenMenu(outcome, base: ["tool": toolName, "command": "context_menu", "target": kind,
                                                    "element": str(element, kAXDescriptionAttribute)], app: app, before: before, sheetsBefore: sheetsBefore, path: path)
    }

    // MARK: - select (régions)

    static func isSelected(_ e: AXUIElement) -> Bool {
        if let b = attr(e, "AXSelected") as? Bool { return b }
        return (attr(e, "AXSelected") as? NSNumber)?.boolValue ?? false
    }

    /// Presse « Edit > Select > Deselect All » du menu local de la zone Tracks. Faux si le menu n'a pas pu être utilisé.
    static func deselectAllRegions(app: AXUIElement, main: AXUIElement) async -> Bool {
        func nameOf(_ e: AXUIElement) -> String { let t = str(e, kAXTitleAttribute); return t.isEmpty ? str(e, kAXDescriptionAttribute) : t }
        let edits = collectLimited(main) { str($0, kAXRoleAttribute) == "AXMenuButton" && nameOf($0) == "Edit" }.filter { b in
            guard let p = attr(b, kAXParentAttribute) else { return false }
            return children(ax(p)).contains { str($0, kAXRoleAttribute) == "AXMenuButton" && nameOf($0) == "Functions" }
        }.sorted { position($0).y < position($1).y }
        guard let button = edits.first, !(await keyboardBusy(timeout: 20)) else { return false }
        press(button)
        guard let root = await visibleMenu(near: button, app: app) else { return false }
        let origin = MenuOrigin.local(menu: "Edit", window: str(main, kAXTitleAttribute))
        if case .pressed = await walkOpenMenu(root: root, app: app, path: ["Select", "Deselect All"], origin: origin, confirmed: false, listOnly: false) {
            try? await Task.sleep(for: .milliseconds(250))
            return true
        }
        return false
    }

    static func selectCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        var names: [String] = []
        if let arr = params["regions"]?.arrayValue { names = arr.compactMap { $0.stringValue } }
        let single = stringParam(params, "region", "name")
        if !single.isEmpty { names.append(single) }
        let none = boolParamOrNil(params, "none") ?? false
        let exclusive = boolParamOrNil(params, "exclusive") ?? true
        let all = allRegions(main)
        guard none || !names.isEmpty else {
            return ok(["tool": toolName, "command": "select", "selected": all.filter(isSelected).map { str($0, kAXDescriptionAttribute) },
                       "regions": all.map { str($0, kAXDescriptionAttribute) }, "note": "read only: give regions: [names] (or region), optional index, exclusive (default true), or none: true"])
        }
        let (indexGiven, indexError) = indexParam(params)
        if let indexError { return indexError }
        guard indexGiven == nil || names.count == 1 else { return fail("invalid_params", "index only makes sense with ONE region name") }
        var targets: [AXUIElement] = []
        if !none {
            for n in names {
                let hits = all.filter { regionBaseName($0) == n || str($0, kAXDescriptionAttribute) == n }
                guard !hits.isEmpty else { return fail("region_not_found", "no region named '\(n)' in the visible arrangement. Regions: " + Array(Set(all.map(regionBaseName))).sorted().prefix(40).joined(separator: " | ")) }
                if hits.count > 1, let i = indexGiven {
                    guard i >= 0, i < hits.count else { return fail("invalid_params", "index out of range (0..\(hits.count - 1))") }
                    targets.append(hits[i])
                } else if hits.count > 1, !(boolParamOrNil(params, "all_matches") ?? false) {
                    return fail("region_ambiguous", "\(hits.count) regions are named '\(n)': add index (0 = highest on screen) or all_matches: true")
                } else { targets += hits }
            }
        }
        // Revue du 10/11/2026 : AXSelected ne voit que les régions VISIBLES. Une sélection exclusive passe donc d'abord par le vrai
        // « Edit > Select > Deselect All » de la zone Tracks, pour qu'aucune région hors écran ne reste sélectionnée.
        var deselectedAll: Bool? = nil
        if none || exclusive {
            deselectedAll = await deselectAllRegions(app: app, main: main)
            for r in all where isSelected(r) && !targets.contains(where: { CFEqual($0, r) }) {
                AXUIElementSetAttributeValue(r, "AXSelected" as CFString, kCFBooleanFalse)
            }
        }
        for t in targets { AXUIElementSetAttributeValue(t, "AXSelected" as CFString, kCFBooleanTrue) }
        try? await Task.sleep(for: .milliseconds(350))
        let now = allRegions(main)
        let selected = now.filter(isSelected).map { str($0, kAXDescriptionAttribute) }
        let wanted = targets.count
        var o: [String: Any] = ["tool": toolName, "command": "select", "selected": selected, "selected_count": selected.count, "requested": names,
                                "scope": "regions visible in the Tracks area"]
        if deselectedAll == false {
            o["warning"] = "Deselect All could not be pressed (menu not reachable or user typing): regions OUTSIDE the visible area may still be selected. Check before any Edit command."
        }
        // Ce qui est relu : EXACTEMENT les régions visées (par élément, pas par nombre), et, en mode exclusif, aucune autre — ce
        // que seul « Deselect All » garantit hors de la vue (relecture du 11/11/2026 : un compte égal passait pour bon).
        let selectedNow = now.filter(isSelected)
        let targetsSelected = targets.allSatisfy { t in now.contains { CFEqual($0, t) } ? isSelected(t) : selectedNow.contains { regionKey($0) == regionKey(t) } }
        let good: Bool
        if none { good = selected.isEmpty && deselectedAll != false }
        else if exclusive { good = targetsSelected && selectedNow.count == wanted && deselectedAll != false }
        else { good = targetsSelected }
        if !good, deselectedAll == false {
            return unverified(o.merging(["hint": "Deselect All could not be pressed, so regions outside the visible area may still be selected: the selection is not guaranteed. Nothing else was done"]) { $1 })
        }
        return good ? ok(o) : unverified(o.merging(["hint": "the selection read back does not match the request"]) { $1 })
    }

    // MARK: - dialog

    /// Fenêtre de type dialogue qui n'est PAS une fenêtre de plug-in (elles sont aussi AXDialog et portent un bouton de vue).
    /// Palettes de Logic qui restent ouvertes pendant qu'on travaille : jamais des dialogues.
    static let toolPalettes: Set<String> = ["Step Input Keyboard", "Musical Typing", "Transport", "Colors", "Key Commands", "Movie"]

    static func isDialogLike(_ w: AXUIElement) -> Bool {
        // Mesuré le 10/11/2026 : « Go To Position » est une AXFloatingWindow avec Cancel / OK (pas un AXDialog).
        let sub = str(w, kAXSubroleAttribute)
        guard ["AXDialog", "AXSystemDialog", "AXFloatingWindow"].contains(sub) || str(w, kAXRoleAttribute) == "AXSheet" else { return false }
        guard viewButton(w) == nil, str(w, kAXTitleAttribute) != "Quick Help" else { return false }
        // Une fenêtre de plug-in sans bouton de vue (External Instrument, que Logic ouvre de lui-même à la création d'une piste
        // MIDI externe, mesuré le 11/11/2026) se reconnaît à son en-tête : case « link » et case « Compare ».
        if isPluginHeaderWindow(w) { return false }
        // Les palettes d'outils de Logic ne posent aucune question et ne bloquent rien (mesuré le 11/11/2026 : le clavier de
        // saisie pas à pas est un AXDialog titré « <projet> - Step Input Keyboard »).
        let title = str(w, kAXTitleAttribute)
        if toolPalettes.contains(where: { title == $0 || title.hasSuffix(" - " + $0) }) { return false }
        if sub == "AXFloatingWindow" {   // une fenêtre flottante ne compte que si elle porte des boutons nommés
            return children(w).contains { str($0, kAXRoleAttribute) == "AXButton" && !str($0, kAXTitleAttribute).isEmpty }
        }
        return true
    }

    /// L'en-tête commun aux fenêtres de plug-in : un bouton de fermeture « Close the plug-in window » et une case « compare ».
    static func isPluginHeaderWindow(_ w: AXUIElement) -> Bool {
        let top = children(w)
        let close = top.contains { str($0, kAXRoleAttribute) == "AXButton" && str($0, kAXDescriptionAttribute) == "close"
            && str($0, kAXHelpAttribute).localizedCaseInsensitiveContains("plug-in window") }
        let compare = top.contains { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute).lowercased() == "compare" }
        return close || compare
    }

    /// Une fenêtre de plug-in : un AXDialog avec un bouton de vue, ou avec l'en-tête des plug-ins (External Instrument n'a pas
    /// de bouton de vue).
    static func isPluginWindow(_ w: AXUIElement) -> Bool {
        str(w, kAXSubroleAttribute) == "AXDialog" && (viewButton(w) != nil || isPluginHeaderWindow(w))
    }

    static func currentDialog(_ app: AXUIElement, titled: String) -> AXUIElement? {
        if !titled.isEmpty {
            // Revue de sécurité du 10/11/2026 : `window` ne désigne qu'un dialogue, une feuille ou une alerte, jamais la fenêtre du
            // projet ni celle d'un plug-in (leurs contrôles agissent tout de suite).
            let candidates = sheets(app) + windows(app).filter { isDialogLike($0) || (str($0, kAXSubroleAttribute) == "AXDialog" && str($0, kAXDescriptionAttribute) == "alert") }
            return candidates.first { str($0, kAXTitleAttribute).localizedCaseInsensitiveContains(titled) }
        }
        if let alert = alertWindow(app) { return alert }
        if let sheet = sheets(app).last { return sheet }
        return windows(app).first { isDialogLike($0) }
    }

    struct DialogControl { let element: AXUIElement; let kind: String; let label: String; let value: String }

    static func dialogControls(_ dialog: AXUIElement) -> [DialogControl] {
        let roles: [String: String] = ["AXTextField": "field", "AXTextArea": "field", "AXComboBox": "field", "AXCheckBox": "checkbox",
                                       "AXRadioButton": "radio", "AXPopUpButton": "popup", "AXSlider": "slider", "AXButton": "button"]
        let all = collectLimited(dialog, maxDepth: 12) { _ in true }
        let statics = all.filter { str($0, kAXRoleAttribute) == "AXStaticText" && !str($0, kAXValueAttribute).isEmpty }
        var out: [DialogControl] = []
        for e in all {
            guard let kind = roles[str(e, kAXRoleAttribute)] else { continue }
            let sub = str(e, kAXSubroleAttribute)
            if kind == "button", ["AXCloseButton", "AXZoomButton", "AXMinimizeButton", "AXFullScreenButton", "AXIncrementArrow", "AXDecrementArrow",
                                  "AXIncrementPage", "AXDecrementPage", "AXSortButton"].contains(sub) { continue }
            var label = str(e, kAXTitleAttribute)
            if label.isEmpty { label = str(e, kAXDescriptionAttribute) }
            if label.isEmpty, kind != "button" {
                // Libellé = texte fixe le plus proche à gauche sur la même ligne (« Save As: » devant son champ).
                let p = position(e)
                let near = statics.filter { abs(position($0).y - p.y) < 14 && position($0).x < p.x }.max { position($0).x < position($1).x }
                label = near.map { str($0, kAXValueAttribute) } ?? ""
            }
            let value = kind == "button" ? "" : str(e, kAXValueAttribute)
            if kind == "button" && label.isEmpty { continue }
            out.append(DialogControl(element: e, kind: kind, label: label.trimmingCharacters(in: CharacterSet(charactersIn: ": ").union(.whitespaces)), value: value))
            if out.count >= 160 { break }
        }
        return out
    }

    static func describeDialog(_ dialog: AXUIElement) -> [String: Any] {
        let texts = collectLimited(dialog, maxDepth: 10) { str($0, kAXRoleAttribute) == "AXStaticText" }
            .map { str($0, kAXValueAttribute) }.filter { !$0.isEmpty }
        let controls = dialogControls(dialog)
        var o: [String: Any] = ["open": true, "title": str(dialog, kAXTitleAttribute),
                                "kind": str(dialog, kAXRoleAttribute) == "AXSheet" ? "sheet" : (str(dialog, kAXDescriptionAttribute) == "alert" ? "alert" : "dialog")]
        o["texts"] = Array(texts.prefix(40))
        o["buttons"] = controls.filter { $0.kind == "button" }.map { c -> [String: Any] in
            var b: [String: Any] = ["title": c.label]
            if (attr(c.element, kAXEnabledAttribute) as? Bool) == false { b["enabled"] = false }
            return b
        }
        o["controls"] = controls.filter { $0.kind != "button" }.prefix(80).map { ["kind": $0.kind, "label": $0.label, "value": $0.value] }
        return o
    }

    static func dialogCommand(app: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let action = stringParam(params, "action", default: "read").lowercased()
        let windowName = stringParam(params, "window")
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        guard let dialog = currentDialog(app, titled: windowName) else {
            return ok(["tool": toolName, "command": "dialog", "open": false, "note": "no Logic dialog, sheet or alert is open",
                       "windows": windows(app).map { str($0, kAXTitleAttribute) }])
        }
        var base: [String: Any] = ["tool": toolName, "command": "dialog", "action": action]
        switch action {
        case "read":
            return ok(base.merging(describeDialog(dialog)) { $1 })
        case "close":
            // Une fenêtre de réglages (Project Settings, Preferences…) n'a ni OK ni Cancel : ses réglages s'appliquent tout de
            // suite, et on la referme par son bouton de fermeture. Une alerte ou une feuille, qui pose une question, ne se ferme
            // jamais ainsi : on y répond par un bouton nommé.
            guard confirmed else { return fail("confirmation_required", "dialog close closes the window '\(str(dialog, kAXTitleAttribute))': call again with confirmed: true") }
            let isQuestion = str(dialog, kAXRoleAttribute) == "AXSheet" || str(dialog, kAXDescriptionAttribute) == "alert"
            guard !isQuestion, let close = element(dialog, kAXCloseButtonAttribute), (attr(close, kAXEnabledAttribute) as? Bool) != false else {
                return fail("not_closable", "this dialog asks a question (or has no close button): answer it with dialog {action: 'press', button}")
            }
            let title = str(dialog, kAXTitleAttribute)
            press(close)
            var gone = false
            for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(100)); if !windows(app).contains(where: { CFEqual($0, dialog) }) { gone = true; break } }
            base["closed"] = title
            return gone ? ok(base) : unverified(base.merging(["hint": "the window '\(title)' is still open"]) { $1 })
        case "set":
            let field = stringParam(params, "field", "label", "control")
            guard !field.isEmpty else { return fail("invalid_params", "dialog set requires field (label, or current value of an unlabeled text field) and value | on | option") }
            // Lister les choix d'un menu (pop-up sans option) reste une lecture ; toute écriture demande confirmed: true.
            let onlyListing = params["value"] == nil && params["on"] == nil && stringParam(params, "option").isEmpty
            if !onlyListing {
                guard confirmed else { return fail("confirmation_required", "writing a control of a Logic dialog can act at once: call again with confirmed: true") }
                if let refuse = dialogRefusal(dialog, also: [stringParam(params, "option"), field]) { return refuse }
            }
            let controls = dialogControls(dialog).filter { $0.kind != "button" }
            let hits = controls.filter { canon($0.label) == canon(field) }.isEmpty
                ? controls.filter { $0.label.isEmpty && canon($0.value) == canon(field) } : controls.filter { canon($0.label) == canon(field) }
            guard hits.count == 1, let c = hits.first else {
                return fail(hits.isEmpty ? "field_not_found" : "field_ambiguous", "\(hits.count) controls match '\(field)'. Controls: "
                    + controls.prefix(60).map { "\($0.kind) '\($0.label)' = '\($0.value)'" }.joined(separator: " | "))
            }
            base["field"] = c.label; base["kind"] = c.kind; base["before"] = c.value
            switch c.kind {
            case "field":
                guard let value = params["value"]?.stringValue ?? (doubleParamOrNil(params, "value").map { String($0) }) else { return fail("invalid_params", "a text field needs value") }
                // Pas d'AXConfirm : sur un champ, il vaut la touche Retour, donc le bouton par défaut du dialogue.
                let code = AXUIElementSetAttributeValue(c.element, kAXValueAttribute as CFString, value as CFTypeRef)
                try? await Task.sleep(for: .milliseconds(300))
                let after = str(c.element, kAXValueAttribute)
                base["after"] = after; base["ax_code"] = Int(code.rawValue)
                return after == value ? ok(base) : unverified(base.merging(["hint": "the field did not read back the written value"]) { $1 })
            case "checkbox", "radio":
                guard let on = boolParamOrNil(params, "on", "value") else { return fail("invalid_params", "a checkbox or radio needs on: true | false") }
                func state() -> Bool { str(c.element, kAXValueAttribute) == "1" }
                if state() != on { press(c.element); try? await Task.sleep(for: .milliseconds(300)) }
                base["after"] = state() ? "1" : "0"
                return state() == on ? ok(base) : unverified(base.merging(["hint": "the control did not read back the requested state"]) { $1 })
            case "popup":
                let option = stringParam(params, "option", "value")
                if !option.isEmpty, case let .forbidden(why) = menuRisk(path: [option], origin: .local(menu: c.label, window: str(dialog, kAXTitleAttribute))) {
                    return fail("forbidden_item", "'\(option)' is never chosen by this tool (\(why)).")
                }
                if await keyboardBusy() { return fail("user_busy", busyHint) }
                press(c.element)
                guard let menu = await visibleMenu(near: c.element, app: app) else { return fail("menu_open_failed", "the pop-up menu did not open") }
                if option.isEmpty {
                    let entries = menuItems(menu).compactMap(itemInfo)
                    await cancelMenu(menu, app: app)
                    return ok(base.merging(["options": entries]) { $1 })
                }
                guard let item = findTitled(menuItems(menu), option), submenuOf(item) == nil, (attr(item, kAXEnabledAttribute) as? Bool) != false else {
                    let titles = itemTitles(menu)
                    await cancelMenu(menu, app: app)
                    return fail("option_not_found", "'\(option)' is not a selectable option of that pop-up. Options: " + titles.prefix(60).joined(separator: " | "))
                }
                if case let .forbidden(why) = menuRisk(path: [str(item, kAXTitleAttribute)], origin: .local(menu: c.label, window: str(dialog, kAXTitleAttribute))) {
                    await cancelMenu(menu, app: app)
                    return fail("forbidden_item", "that option is never chosen by this tool (\(why)).")
                }
                press(item)
                try? await Task.sleep(for: .milliseconds(400))
                var after = str(c.element, kAXValueAttribute)
                // Un pop-up qui se lit vide n'a rien prouvé (relecture du 11/11/2026) : on le relit dans le dialogue rafraîchi.
                if after.isEmpty, let fresh = dialogControls(dialog).first(where: { $0.kind == "popup" && canon($0.label) == canon(c.label) }) { after = fresh.value }
                base["after"] = after
                if after.isEmpty { return unverified(base.merging(["hint": "the pop-up reads nothing after the choice: check it with dialog {}"]) { $1 }) }
                return canon(after) == canon(option) ? ok(base) : unverified(base.merging(["hint": "the pop-up did not read back the chosen option"]) { $1 })
            case "slider":
                guard let v = doubleParamOrNil(params, "value") else { return fail("invalid_params", "a slider needs value (number)") }
                for _ in 0..<300 {
                    guard let cur = num(c.element, kAXValueAttribute), abs(cur - v) > 0.0001 else { break }
                    AXUIElementSetAttributeValue(c.element, kAXValueAttribute as CFString, NSNumber(value: v))
                    try? await Task.sleep(for: .milliseconds(25))
                    if num(c.element, kAXValueAttribute) == cur { break }   // ne bouge plus
                }
                let after = num(c.element, kAXValueAttribute)
                base["after"] = after ?? NSNull()
                return after.map { abs($0 - v) < 0.0001 } == true ? ok(base) : unverified(base.merging(["hint": "the slider stopped short of the value"]) { $1 })
            default:
                return fail("unsupported_control", c.kind)
            }
        case "press":
            let title = stringParam(params, "button", "title")
            guard !title.isEmpty else { return fail("invalid_params", "dialog press requires button (exact title, see dialog read)") }
            guard confirmed else { return fail("confirmation_required", "pressing a dialog button answers Logic on the user's behalf: call again with confirmed: true") }
            if let refuse = dialogRefusal(dialog, also: [title]) { return refuse }
            let buttons = dialogControls(dialog).filter { $0.kind == "button" && canon($0.label) == canon(title) }
            guard buttons.count == 1, let b = buttons.first else {
                return fail(buttons.isEmpty ? "button_not_found" : "button_ambiguous", "\(buttons.count) buttons titled '\(title)'. Buttons: "
                    + dialogControls(dialog).filter { $0.kind == "button" }.map(\.label).joined(separator: " | "))
            }
            guard (attr(b.element, kAXEnabledAttribute) as? Bool) != false else { return fail("button_disabled", "'\(title)' is greyed out") }
            let before = windowTitles(app), sheetsBefore = sheets(app).count
            let titleBefore = str(dialog, kAXTitleAttribute)
            press(b.element)
            try? await Task.sleep(for: .milliseconds(800))
            base["pressed"] = b.label
            base["dialog_was"] = titleBefore
            let still = currentDialog(app, titled: windowName)
            base["dialog_closed"] = still == nil || !CFEqual(still!, dialog)
            base.merge(uiChanges(app: app, before: before, sheetsBefore: sheetsBefore)) { $1 }
            if let still, !CFEqual(still, dialog), base["dialog"] == nil { base["dialog"] = describeDialog(still) }
            // Ce qui se relit : le dialogue s'est fermé (ou un autre a pris sa place). S'il est toujours là, l'appui n'a rien fait.
            let closed = (base["dialog_closed"] as? Bool) == true
            return closed ? ok(base) : unverified(base.merging(["hint": "the dialog is still open after pressing '\(b.label)'"]) { $1 })
        default:
            return fail("invalid_params", "dialog action must be read | set | press")
        }
    }

    /// Textes du MESSAGE d'un dialogue : titre et textes fixes, sans les listes de fichiers ni la barre latérale d'un sélecteur
    /// (un dossier « Downloads » dans la barre latérale ne doit pas faire croire à un téléchargement).
    static func dialogMessageText(_ dialog: AXUIElement) -> String {
        var out: [String] = [str(dialog, kAXTitleAttribute)]
        let skip: Set<String> = ["AXOutline", "AXBrowser", "AXTable", "AXList", "AXScrollArea", "AXSplitGroup"]
        func walk(_ e: AXUIElement, _ d: Int) {
            let r = str(e, kAXRoleAttribute)
            if r == "AXStaticText" { out.append(str(e, kAXValueAttribute)) }
            guard d < 8, !skip.contains(r) else { return }
            for k in children(e).prefix(80) { walk(k, d + 1) }
        }
        walk(dialog, 0)
        return out.joined(separator: " ")
    }

    /// Un dialogue (ou un bouton, une option) qui touche à la liste rouge est laissé à l'utilisateur. nil = rien d'interdit.
    static func dialogRefusal(_ dialog: AXUIElement, also extra: [String] = []) -> CallTool.Result? {
        let text = canon(([dialogMessageText(dialog)] + extra).joined(separator: " "))
        for (frag, why) in forbiddenFragments where text.contains(frag) {
            return fail("forbidden_dialog", "this dialog is about '\(frag)' (\(why)): to be answered by the user")
        }
        for phrase in forbiddenDialogPhrases where text.contains(phrase) {
            return fail("forbidden_dialog", "this dialog mentions '\(phrase)': to be answered by the user")
        }
        return nil
    }

    // MARK: - mute / solo (bouton de la tranche, visible à l'écran)

    /// La fenêtre Mixer séparée de CE projet (« <projet> - Mixer… »), jamais celle d'un autre projet ouvert (relecture du
    /// 11/11/2026 : « contient Mixer » visait aussi un autre projet, ou un projet dont le nom contient « Mixer »).
    static func isOwnMixerWindow(_ w: AXUIElement, main: AXUIElement) -> Bool {
        guard str(w, kAXSubroleAttribute) == "AXStandardWindow", !CFEqual(w, main) else { return false }
        return str(w, kAXTitleAttribute).hasPrefix(Logic.projectName(of: main) + " - Mixer")
    }

    static func stripsIn(window w: AXUIElement) -> [AXUIElement] {
        func height(_ e: AXUIElement) -> Double {
            var z = CGSize.zero
            z = sizeOf(e)
            return z.height
        }
        var best: [AXUIElement] = []
        let skip: Set<String> = ["AXLayoutItem", "AXList", "AXOutline", "AXTable", "AXBrowser", "AXMenuBar", "AXTextArea"]
        func walk(_ e: AXUIElement, _ depth: Int) {
            let role = str(e, kAXRoleAttribute)
            let kids = children(e)
            if role == "AXLayoutArea" {
                let strips = kids.filter { str($0, kAXRoleAttribute) == "AXLayoutItem" && height($0) > 300 && !str($0, kAXHelpAttribute).lowercased().contains("inspector channel strip") }
                if strips.count > best.count { best = strips }
                if !strips.isEmpty { return }
            }
            guard depth < 12, !skip.contains(role) else { return }
            for c in kids { walk(c, depth + 1) }
        }
        walk(w, 0)
        return best
    }

    /// Un élément n'obéit à AXPress que s'il est réellement visible : dans le cadre de sa fenêtre et dans un écran.
    static func isVisibleInWindow(_ e: AXUIElement) -> Bool {
        guard let wRef = attr(e, kAXWindowAttribute) else { return false }
        let w = ax(wRef)
        var ws = CGSize.zero, es = CGSize.zero
        ws = sizeOf(w)
        es = sizeOf(e)
        let wp = position(w), ep = position(e)
        let inWindow = ep.x >= wp.x && ep.y >= wp.y && ep.x + es.width <= wp.x + ws.width && ep.y + es.height <= wp.y + ws.height
        let center = CGPoint(x: ep.x + es.width / 2, y: ep.y + es.height / 2)
        let onScreen = NSScreen.screens.isEmpty || NSScreen.screens.contains { s in
            // Les coordonnées AX ont l'origine en haut à gauche de l'écran principal.
            let primaryH = NSScreen.screens.first?.frame.height ?? s.frame.height
            let f = CGRect(x: s.frame.minX, y: primaryH - s.frame.maxY, width: s.frame.width, height: s.frame.height)
            return f.contains(center)
        }
        return inWindow && onScreen
    }

    /// `arm {strip | track, only: true}` : arme cette piste, puis désarme toutes les autres, et relit les en-têtes.
    static func armOnlyCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let strips = stripsIn(window: main)
        guard !strips.isEmpty else { return fail("mixer_not_visible", "arm with only: true needs the Mixer shown in the main window: call panel {name: 'Mixer', on: true}") }
        let names = strips.map { str($0, kAXDescriptionAttribute) }
        let wantedName = stringParam(params, "strip", "name")
        var target: Int? = intParamOrNil(params, "track", "index")
        if let t = target {
            guard t >= 0, t < strips.count else { return fail("invalid_params", "track index out of range (0..\(strips.count - 1))") }
            if !wantedName.isEmpty, names[t] != wantedName { return fail("invalid_params", "strip \(t) is '\(names[t])', not '\(wantedName)'") }
        } else {
            let hits = names.indices.filter { names[$0] == wantedName }
            guard hits.count == 1 else { return fail("strip_not_found", "\(hits.count) mixer strips named '\(wantedName)': use track (mixer index)") }
            target = hits[0]
        }
        guard let target else { return fail("invalid_params", "arm needs strip (exact mixer strip name) or track (mixer index)") }
        func armedTracks() -> [(index: Int, name: String)] {
            Logic.trackHeaders(main).map { trackRow($0, regions: []) }.filter { ($0["record_enabled"] as? Bool) == true }
                .map { (index: $0["index"] as? Int ?? -1, name: $0["name"] as? String ?? "") }
        }
        let headers = Logic.trackHeaders(main)
        let stripOf = stripIndexByTrack(headers: headers, strips: strips)
        guard let targetTrack = stripOf.first(where: { $0.value == target })?.key else {
            return fail("track_not_matched", "strip \(target) '\(names[target])' could not be matched to one track of the track list: arm it with arm {track, on: true}")
        }
        let before = armedTracks()
        var o: [String: Any] = ["tool": toolName, "command": "arm", "only": true, "strip": names[target], "track": target, "track_index": targetTrack,
                                "armed_before": before.map(\.index)]
        // La piste visée d'abord : si Logic refuse de l'armer (piste audio sans entrée…), les autres restent comme elles étaient.
        if !before.contains(where: { $0.index == targetTrack }) {
            let result = await muteSoloCommand(app: app, main: main, which: "arm", params: ["track": .int(target), "on": .bool(true), "confirmed": .bool(true)])
            if result.isError == true { return result }
        }
        var disarmed: [Int] = []
        for other in before where other.index != targetTrack {
            var p: [String: Value] = ["on": .bool(false), "confirmed": .bool(true)]
            if let strip = stripOf[other.index] { p["track"] = .int(strip) } else { p["strip"] = .string(other.name) }
            let result = await muteSoloCommand(app: app, main: main, which: "arm", params: p)
            if result.isError == true {
                return unverified(o.merging(["disarmed": disarmed, "armed_after": armedTracks().map(\.index),
                                             "hint": "'\(names[target])' is armed, but track \(other.index) '\(other.name)' could not be disarmed: stopped there"]) { $1 })
            }
            disarmed.append(other.index)
        }
        // Les en-têtes ne montrent que les pistes affichées (relecture du 11/11/2026) : on lit aussi les boutons d'enregistrement
        // VISIBLES du Mixer. Une tranche armée hors de la liste des pistes est désarmée ; une tranche dont l'état ne se lit nulle
        // part est nommée, et le résultat n'est alors pas dit vérifié.
        let stripsNow = stripsIn(window: main)
        let matched = Set(stripIndexByTrack(headers: Logic.trackHeaders(main), strips: stripsNow).values)
        var unreadable: [String] = []
        for (i, strip) in stripsNow.enumerated() where i != target && !matched.contains(i) {
            guard let button = children(strip).first(where: { str($0, kAXDescriptionAttribute) == "record" }) else { continue }
            guard isVisibleInWindow(button) else { unreadable.append(str(strip, kAXDescriptionAttribute)); continue }
            if str(button, kAXValueAttribute).lowercased() == "on" {
                let result = await muteSoloCommand(app: app, main: main, which: "arm", params: ["track": .int(i), "on": .bool(false), "confirmed": .bool(true)])
                if result.isError == true { unreadable.append(str(strip, kAXDescriptionAttribute)) } else { disarmed.append(-1 - i) }
            }
        }
        try? await Task.sleep(for: .milliseconds(200))
        let after = armedTracks().map(\.index)
        o["disarmed"] = disarmed.filter { $0 >= 0 }
        let stripOnly = disarmed.filter { $0 < 0 }.map { -1 - $0 }
        if !stripOnly.isEmpty { o["disarmed_strips_without_visible_track"] = stripOnly }
        o["armed_after"] = after
        guard after == [targetTrack] else {
            return unverified(o.merging(["hint": "the track headers read \(after) as record-enabled, not only track \(targetTrack)"]) { $1 })
        }
        if !unreadable.isEmpty {
            return unverified(o.merging(["unchecked_strips": unreadable,
                                         "hint": "these strips have no visible track header and their record button is out of view: their record state could not be checked (make the track list or the Mixer taller)"]) { $1 })
        }
        return ok(o)
    }

    /// `mute | solo | arm | input_monitoring {track_index}` : la piste par sa place dans la LISTE DES PISTES. On la sélectionne,
    /// on presse le bouton de la tranche de gauche de l'inspecteur (c'est la sienne), et on relit la case de son en-tête.
    /// Ajouté le 11/11/2026 : plusieurs pistes de même nom et un Mixer dont l'ordre ne suit plus celui des pistes rendaient la
    /// piste inatteignable par `strip` ou `track` ; le Mixer n'a même pas besoin d'être affiché.
    static func trackSwitchByIndex(app: AXUIElement, main: AXUIElement, which: String, index: Int, params: [String: Value]) async -> CallTool.Result {
        let headerBoxName = ["mute": "Mute", "solo": "Solo", "arm": "Record Enable", "input_monitoring": "Input Monitoring"][which] ?? which
        let stripButton = ["arm": "record", "input_monitoring": "monitoring"][which] ?? which
        func header() -> AXUIElement? { Logic.trackHeaders(main).first { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) == index } }
        func boxState() -> Bool? {
            header().flatMap { h in children(h).first { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == headerBoxName } }
                .flatMap { (attr($0, kAXValueAttribute) as? Int).map { $0 == 1 } }
        }
        guard let h = header() else { return fail("track_not_found", "no track at index \(index) in the track list (see tracks {})") }
        let name = Logic.trackName(fromLabel: str(h, kAXDescriptionAttribute))
        guard let before = boxState() else {
            return fail("state_unreadable", "the \(headerBoxName) box of track \(index) '\(name)' is not shown in its header")
        }
        var o: [String: Any] = ["tool": toolName, "command": which, "track_index": index, "name": name, "via": "track header + inspector strip"]
        let want = boolParamOrNil(params, "on", "enabled")
        let toggle = boolParamOrNil(params, "toggle") == true
        guard want != nil || toggle else {
            return ok(o.merging(["on": before, "note": "read only: give on: true | false (or toggle: true) and confirmed: true to set it"]) { $1 })
        }
        let wanted = want ?? !before
        o["before"] = before
        if before == wanted { return ok(o.merging(["after": before]) { $1 }) }
        let selection = await trackSelectCommand(app: app, main: main, params: ["index": .int(index)])
        guard selection.isError != true else { return selection }
        func inspectorStrip() -> AXUIElement? { inspectorLeftStrip(main) }
        // Inspecteur masqué (04/12/2026). Nom de piste unique : le chemin par le nom fait le même geste sans lui. Plusieurs
        // pistes de ce nom : l'inspecteur est affiché le temps de l'appel, puis masqué, et ce que Logic a caché pour lui faire
        // de la place (le Browser, à gauche lui aussi) est réaffiché.
        var shownForCall = false
        var hiddenByLogic: [String] = []
        func restorePanels() async {
            guard shownForCall else { return }
            _ = await panelCommand(main: main, params: ["name": .string("Inspector"), "on": .bool(false)])
            for other in hiddenByLogic { _ = await panelCommand(main: main, params: ["name": .string(other), "on": .bool(true)]) }
        }
        var found = inspectorStrip()
        if found == nil {
            let sameName = Logic.trackHeaders(main).filter { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) == name }.count
            if sameName == 1 {
                var byName = params
                for key in ["track_index", "track", "index", "name"] { byName[key] = nil }
                byName["strip"] = .string(name)
                return await muteSoloCommand(app: app, main: main, which: which, params: byName)
            }
            let shown = await panelCommand(main: main, params: ["name": .string("Inspector"), "on": .bool(true)])
            guard shown.isError != true else {
                return fail("inspector_not_shown", "the inspector is hidden, \(sameName) tracks are named '\(name)', and the inspector could not be shown: show it with panel {name: 'Inspector', on: true}")
            }
            shownForCall = true
            hiddenByLogic = (resultObject(shown)["also_hidden"] as? [String]) ?? []
            for _ in 0..<15 { found = inspectorStrip(); if found != nil { break }; try? await Task.sleep(for: .milliseconds(100)) }
            // L'inspecteur suit la piste sélectionnée : on lui laisse le temps de montrer la bonne tranche.
            for _ in 0..<10 where found.map({ str($0, kAXDescriptionAttribute) }) != name { try? await Task.sleep(for: .milliseconds(100)); found = inspectorStrip() }
            o["inspector"] = "shown for this call, then hidden again"
        }
        guard var inspector = found else {
            await restorePanels()
            return fail("inspector_not_shown", "the inspector is hidden: show it with panel {name: 'Inspector', on: true}")
        }
        if str(inspector, kAXDescriptionAttribute) != name {
            // La tranche de l'inspecteur garde l'ancien nom d'une piste qui vient d'être renommée tant que la sélection ne
            // change pas (07/12/2026 : mute refusé juste après track_rename). La sélection passe par une voisine, revient,
            // et la tranche est relue ; si le nom ne suit toujours pas, rien n'est pressé.
            let shownIndexes = Logic.trackHeaders(main).compactMap { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) }
            if let neighbour = [index + 1, index - 1].first(where: { shownIndexes.contains($0) }) {
                let away = await trackSelectCommand(app: app, main: main, params: ["index": .int(neighbour)])
                let back = away.isError == true ? away : await trackSelectCommand(app: app, main: main, params: ["index": .int(index)])
                // Sélection refusée (l'utilisateur tape, 07/12/2026) : c'est cette raison-là qui est rendue, pas « mismatch ».
                if back.isError == true {
                    await restorePanels()
                    return back
                }
                for _ in 0..<15 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if let again = inspectorStrip(), str(again, kAXDescriptionAttribute) == name {
                        inspector = again
                        o["inspector"] = "refreshed by selecting the track again (it showed the name the track had before)"
                        break
                    }
                }
            }
        }
        guard str(inspector, kAXDescriptionAttribute) == name else {
            let shownName = str(inspector, kAXDescriptionAttribute)
            await restorePanels()
            return fail("inspector_mismatch", "the inspector shows '\(shownName)', not track \(index) '\(name)': nothing pressed")
        }
        guard let button = children(inspector).first(where: { str($0, kAXDescriptionAttribute) == stripButton }) else {
            // Une piste d'instrument n'a pas de bouton d'enregistrement sur sa tranche (04/12/2026). Reste la voie de Logic, comme
            // pour l'armement par nom : la commande « Toggle Track Record Enable » sur la piste, déjà sélectionnée seule plus haut,
            // relue dans la case de son en-tête.
            guard which == "arm" else {
                await restorePanels()
                return fail("button_not_found", "the inspector strip of '\(name)' has no \(stripButton) button")
            }
            let focus = await focusTracksArea(app: app, main: main)
            await focusTrackHeaders(main)
            guard focus.ok else {
                await reshowPanel(focus.hidden, main: main)
                await restorePanels()
                return fail("focus_failed", "the Tracks area could not get the keyboard focus: track \(index) was selected, but not armed")
            }
            let sent = await keyCommandCommand(app: app, main: main, params: ["name": .string("Toggle Track Record Enable"), "confirmed": .bool(true)], trusted: true)
            var armed = boxState()
            if sent.isError != true { for _ in 0..<12 where armed != wanted { try? await Task.sleep(for: .milliseconds(100)); armed = boxState() } }
            await reshowPanel(focus.hidden, main: main)
            await restorePanels()
            guard sent.isError != true else { return sent }
            o["via"] = "track selection + key command"
            o["after"] = armed ?? NSNull()
            return armed == wanted ? ok(o) : unverified(o.merging(["hint": "the Record Enable box did not read back the requested state"]) { $1 })
        }
        press(button)
        var after = boxState()
        for _ in 0..<10 where after != wanted { try? await Task.sleep(for: .milliseconds(100)); after = boxState() }
        if after != wanted, let alert = alertWindow(app) {
            // Une question de Logic est ouverte : les volets ne se pressent pas par-dessus, l'inspecteur reste affiché et on le dit.
            if shownForCall { o["inspector"] = "shown for this call and left shown (a Logic question is open)" }
            return unverified(o.merging(["error": "logic_dialog_open", "dialog": describeDialog(alert), "hint": "Logic refused and says why: read it and answer with dialog"]) { $1 })
        }
        await restorePanels()
        o["after"] = after ?? NSNull()
        return after == wanted ? ok(o) : unverified(o.merging(["hint": "the \(headerBoxName) box of the track header did not read back the requested state"]) { $1 })
    }

    /// Le navigateur de sons de la fenêtre principale : un groupe « Browser » (Logic 13) ou « Library » (Logic 12), enfant
    /// direct de la fenêtre. Il compte des milliers d'éléments ; une recherche dans les pistes, l'inspecteur ou les éditeurs
    /// n'a rien à y trouver. Mesuré le 04/12/2026 dans Logic 13 : navigateur affiché, un parcours complet de la fenêtre
    /// prenait de 45 à 110 s (« piano setup » : l'étape arm durait deux minutes).
    static func isSoundBrowserPanel(role: String, description: String) -> Bool {
        role == "AXGroup" && ["Browser", "Library", "Loop Browser"].contains(description)
    }

    /// Comme `descendant`, sans entrer dans le navigateur de sons de la fenêtre principale.
    static func descendantOutsideSoundBrowser(_ main: AXUIElement, maxDepth: Int, where match: (AXUIElement) -> Bool) -> AXUIElement? {
        if match(main) { return main }
        guard maxDepth > 0 else { return nil }
        for child in children(main) where !isSoundBrowserPanel(role: str(child, kAXRoleAttribute), description: str(child, kAXDescriptionAttribute)) {
            if let found = descendant(child, maxDepth: maxDepth - 1, where: match) { return found }
        }
        return nil
    }

    /// Faut-il chercher la tranche de l'inspecteur ? Non quand la case Inspector de la barre de contrôle se lit « masqué ».
    /// Case illisible (barre de contrôle personnalisée) : on cherche quand même.
    static func inspectorWorthSearching(boxValue: Int?) -> Bool { boxValue != 0 }

    /// La tranche de gauche de l'inspecteur (celle de la piste sélectionnée), ou nil quand l'inspecteur est masqué.
    static func inspectorLeftStrip(_ main: AXUIElement) -> AXUIElement? {
        let box = controlBar(main, "Inspector", roles: ["AXCheckBox"])
        guard inspectorWorthSearching(boxValue: box.flatMap { attr($0, kAXValueAttribute) as? Int }) else { return nil }
        return descendantOutsideSoundBrowser(main, maxDepth: 14, where: {
            str($0, kAXRoleAttribute) == "AXLayoutItem" && str($0, kAXHelpAttribute).hasPrefix("Left inspector channel strip")
        })
    }

    /// Une tranche sans bouton d'enregistrement se retrouve dans la liste des pistes par son nom seul quand exactement un
    /// en-tête et exactement une tranche le portent : aucun rang à compter, donc aucun besoin du volet Mixer.
    static func armHeaderIsUnique(headers: Int, strips: Int) -> Bool { headers == 1 && strips == 1 }

    static func muteSoloCommand(app: AXUIElement, main: AXUIElement, which: String, params: [String: Value]) async -> CallTool.Result {
        if let index = intParamOrNil(params, "track_index") { return await trackSwitchByIndex(app: app, main: main, which: which, index: index, params: params) }
        if which == "arm", boolParamOrNil(params, "only") == true { return await armOnlyCommand(app: app, main: main, params: params) }
        let name = stringParam(params, "strip", "name")
        let track = intParamOrNil(params, "track", "index")
        let want = boolParamOrNil(params, "on", "enabled")
        guard !name.isEmpty || track != nil else { return fail("invalid_params", "\(which) requires strip (exact mixer strip name) or track (mixer index), optional on: true | false (reads when omitted; toggle: true flips)") }
        func pick(_ strips: [AXUIElement]) -> (AXUIElement?, String) {
            if let track {
                guard track >= 0, track < strips.count else { return (nil, "track index out of range (0..\(strips.count - 1))") }
                if !name.isEmpty, str(strips[track], kAXDescriptionAttribute) != name { return (nil, "strip \(track) is '\(str(strips[track], kAXDescriptionAttribute))', not '\(name)'") }
                return (strips[track], "")
            }
            let hits = strips.filter { str($0, kAXDescriptionAttribute) == name }
            return hits.count == 1 ? (hits[0], "") : (nil, "\(hits.count) mixer strips named '\(name)': use track (mixer index). Strips: " + strips.map { str($0, kAXDescriptionAttribute) }.joined(separator: " | "))
        }
        // Nom du bouton sur la tranche, et nom de la case correspondante dans l'en-tête de piste.
        let stripButton = ["arm": "record", "input_monitoring": "monitoring"][which] ?? which
        let headerBoxName = ["mute": "Mute", "solo": "Solo", "arm": "Record Enable", "input_monitoring": "Input Monitoring"][which] ?? which
        func button(_ strip: AXUIElement) -> AXUIElement? { children(strip).first { str($0, kAXDescriptionAttribute) == stripButton } }
        func state(_ b: AXUIElement) -> Bool? {
            let v = str(b, kAXValueAttribute).lowercased()
            return v == "on" || v == "1" ? true : (v == "off" || v == "0" ? false : nil)
        }
        // Pour LIRE, la case « Mute » / « Solo » de l'EN-TÊTE DE PISTE est la bonne source : toujours à jour (le bouton d'une
        // tranche hors écran rend un état périmé, mesuré le 11/11/2026), sans ouvrir de fenêtre. On retrouve l'en-tête
        // de la tranche par son nom ; quand plusieurs pistes portent ce nom, par son rang parmi elles.
        let toggle = boolParamOrNil(params, "toggle") == true
        let mainStripsNow = stripsIn(window: main)
        let (found, why) = pick(mainStripsNow)
        func headerBox(for strip: AXUIElement) -> AXUIElement? {
            let stripName = str(strip, kAXDescriptionAttribute)
            let sameStrips = mainStripsNow.filter { str($0, kAXDescriptionAttribute) == stripName }
            let sameHeaders = Logic.trackHeaders(main).filter { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) == stripName }
            guard !sameHeaders.isEmpty, sameHeaders.count == sameStrips.count,
                  rankMatchAllowed(sameCount: sameStrips.count, strips: mainStripsNow, headers: Logic.trackHeaders(main)),
                  let rank = sameStrips.firstIndex(where: { CFEqual($0, strip) }) else { return nil }
            return children(sameHeaders[rank]).first { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == headerBoxName }
        }
        func boxState(_ box: AXUIElement) -> Bool? { (attr(box, kAXValueAttribute) as? Int).map { $0 == 1 } }
        if want == nil, !toggle, let found, let box = headerBox(for: found), let now = boxState(box) {
            // Sans `on` ni `toggle`, c'est une LECTURE : rien n'est pressé.
            return ok(["tool": toolName, "command": which, "strip": str(found, kAXDescriptionAttribute), "on": now, "via": "track header",
                       "note": "read only: give on: true | false to set it, or toggle: true to flip it"])
        }
        // Pour ÉCRIRE, la case de l'en-tête ne sert pas : la presser par l'Accessibilité ne change rien quand Logic est
        // derrière (mesuré le 11/11/2026). On presse donc le bouton de la tranche, plus bas, quand il est visible.
        if want == nil, !toggle, found == nil, !name.isEmpty {
            // Mixer masqué, mais la piste est nommée : son en-tête suffit pour lire.
            let named = Logic.trackHeaders(main).filter { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) == name }
            if named.count == 1,
               let box = children(named[0]).first(where: { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == headerBoxName }),
               let now = boxState(box) {
                return ok(["tool": toolName, "command": which, "strip": name, "on": now, "via": "track header",
                           "note": "read only: give on: true | false to set it, or toggle: true to flip it"])
            }
        }
        if want == nil, !toggle {
            // Pas d'en-tête de piste (Stereo Out, Master, Aux) : le bouton de la tranche, seulement s'il est visible.
            guard let found else { return fail("strip_not_found", why.isEmpty ? "the Mixer is not shown in the main window: call panel {name: 'Mixer', on: true}" : why) }
            let stripName = str(found, kAXDescriptionAttribute)
            let o: [String: Any] = ["tool": toolName, "command": which, "strip": stripName,
                                    "note": "read only: give on: true | false to set it, or toggle: true to flip it"]
            if let b = button(found), isVisibleInWindow(b), let now = state(b) {
                return ok(o.merging(["on": now, "via": "mixer strip"]) { $1 })
            }
            return unverified(o.merging(["on": NSNull(), "hint": "the \(which) state of '\(stripName)' cannot be read reliably: its mixer button is off screen and no track header could be read for it. Make the mixer taller, or set it with on: true | false"]) { $1 })
        }
        var mixerWindow: AXUIElement? = windows(app).first { isOwnMixerWindow($0, main: main) }
        var openedByUs = false
        var strips = stripsIn(window: main)
        var (strip, problem) = pick(strips)
        var target = strip.flatMap(button)
        if target == nil || !isVisibleInWindow(target!) {
            // Volet Mixer absent ou trop court (bouton hors de l'écran, mesuré le 10/11/2026) : Mixer en fenêtre séparée.
            let mainStrips = strips.map { str($0, kAXDescriptionAttribute) }
            if mixerWindow == nil {
                guard let barRef = attr(app, kAXMenuBarAttribute),
                      let windowMenu = findTitled(menuItems(ax(barRef)), "Window").flatMap(submenuOf),
                      let item = findTitled(menuItems(windowMenu), "Open Mixer") else {
                    return fail("mixer_window_unavailable", "the \(which) button is not visible and 'Window > Open Mixer' was not found")
                }
                press(item)
                for _ in 0..<30 {
                    try? await Task.sleep(for: .milliseconds(100))
                    mixerWindow = windows(app).first { isOwnMixerWindow($0, main: main) }
                    if let mw = mixerWindow, !stripsIn(window: mw).isEmpty { break }
                }
                openedByUs = mixerWindow != nil
            }
            guard let mw = mixerWindow else { return fail("mixer_window_unavailable", "the separate Mixer window did not open") }
            try? await Task.sleep(for: .milliseconds(300))
            strips = stripsIn(window: mw)
            // La fenêtre séparée ne montre pas toujours les mêmes tranches que le volet (autre vue, autre ordre). Un index
            // du volet y est donc retrouvé par le NOM de la tranche et son rang parmi les tranches de ce nom, jamais tel quel.
            if let track, track >= 0, track < mainStrips.count {
                let wantedName = mainStrips[track]
                let rank = mainStrips[..<track].filter { $0 == wantedName }.count
                let same = strips.filter { str($0, kAXDescriptionAttribute) == wantedName }
                if same.count == mainStrips.filter({ $0 == wantedName }).count, rank < same.count {
                    strip = same[rank]
                    problem = ""
                } else {
                    if openedByUs, let close = element(mw, kAXCloseButtonAttribute) { press(close) }
                    return fail("strip_order_mismatch", "the separate Mixer window does not show strip \(track) '\(wantedName)' the way the main window does (\(same.count) strips of that name there): show it in the Mixer, or make the mixer pane taller")
                }
            } else {
                (strip, problem) = pick(strips)
            }
            target = strip.flatMap(button)
        }
        func closeIfOpened() async {
            if openedByUs, let mw = mixerWindow { await closeWindow(mw) }
        }
        if which == "arm", let strip, target == nil {
            // Certaines tranches (instrument à sorties multiples) n'ont pas de bouton d'enregistrement. Reste la voie de Logic :
            // sélectionner la piste, puis sa commande « Toggle Track Record Enable », et relire la case de l'en-tête.
            let stripName = str(strip, kAXDescriptionAttribute)
            // Compté dans le Mixer où la tranche a été trouvée (volet ou fenêtre séparée), avant de refermer celle-ci.
            let sameInThisMixer = strips.filter { str($0, kAXDescriptionAttribute) == stripName }.count
            await closeIfOpened()
            let sameStrips = mainStripsNow.filter { str($0, kAXDescriptionAttribute) == stripName }
            let sameHeaders = Logic.trackHeaders(main).filter { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) == stripName }
            // Un seul en-tête et une seule tranche portent ce nom : c'est cette piste, sans rang à compter. Cela vaut aussi quand
            // le volet Mixer est masqué et que la tranche vient de la fenêtre séparée (04/12/2026 : dans un projet neuf, Mixer et
            // inspecteur masqués, une piste d'instrument ne s'armait pas : « its track header could not be matched »).
            let uniqueIndex: Int? = armHeaderIsUnique(headers: sameHeaders.count, strips: sameInThisMixer)
                ? Logic.trackIndex(fromLabel: str(sameHeaders[0], kAXDescriptionAttribute)) : nil
            // Sinon le rang se compte dans le volet principal (`found`) : `strip` peut venir de la fenêtre séparée du Mixer.
            var rankedIndex: Int? = nil
            if uniqueIndex == nil, sameHeaders.count == sameStrips.count,
               rankMatchAllowed(sameCount: sameStrips.count, strips: mainStripsNow, headers: Logic.trackHeaders(main)),
               let rank = found.flatMap({ f in sameStrips.firstIndex(where: { CFEqual($0, f) }) }) {
                rankedIndex = Logic.trackIndex(fromLabel: str(sameHeaders[rank], kAXDescriptionAttribute))
            }
            guard let index = uniqueIndex ?? rankedIndex else {
                return fail("button_not_found", "strip '\(stripName)' has no record-enable button and its track header could not be matched: arm it in Logic")
            }
            func box() -> AXUIElement? {
                Logic.trackHeaders(main).first { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) == index }
                    .flatMap { h in children(h).first { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == headerBoxName } }
            }
            guard let before = box().flatMap(boxState) else {
                return fail("state_unreadable", "the Record Enable box of track \(index) '\(stripName)' is not shown in its header (right-click a track header > Track Header Components)")
            }
            let wanted = want ?? !before
            var o: [String: Any] = ["tool": toolName, "command": which, "strip": stripName, "track_index": index, "before": before, "via": "track selection + key command"]
            if before != wanted {
                let selection = await trackSelectCommand(app: app, main: main, params: ["index": .int(index)])
                guard selection.isError != true else { return selection }
                // La touche de cette commande (Control-R) a un autre sens hors de la zone Tracks : on lui donne d'abord le
                // clavier, quitte à masquer un instant le volet du bas, qu'on réaffiche ensuite.
                let focus = await focusTracksArea(app: app, main: main)
                await focusTrackHeaders(main)
                guard focus.ok else {
                    await reshowPanel(focus.hidden, main: main)
                    return fail("focus_failed", "the Tracks area could not get the keyboard focus: track \(index) was selected, but not armed")
                }
                let sent = await keyCommandCommand(app: app, main: main, params: ["name": .string("Toggle Track Record Enable"), "confirmed": .bool(true)], trusted: true)
                if sent.isError != true {
                    for _ in 0..<12 { try? await Task.sleep(for: .milliseconds(100)); if box().flatMap(boxState) == wanted { break } }
                }
                await reshowPanel(focus.hidden, main: main)
                guard sent.isError != true else { return sent }
            }
            let after = box().flatMap(boxState)
            o["after"] = after ?? NSNull()
            return after == wanted ? ok(o) : unverified(o.merging(["hint": "the Record Enable box did not read back the requested state"]) { $1 })
        }
        guard let strip, let target else {
            await closeIfOpened()
            return fail(strip == nil ? "strip_not_found" : "button_not_found", strip == nil ? problem : "that strip has no \(which) button")
        }
        guard isVisibleInWindow(target) else {
            await closeIfOpened()
            return fail("button_off_screen", "the \(which) button of '\(str(strip, kAXDescriptionAttribute))' is not visible even in the Mixer window (scroll or resize it)")
        }
        let inMain = attr(target, kAXWindowAttribute).map { CFEqual(ax($0), main) } ?? true
        guard let before = state(target) else {
            await closeIfOpened()
            return fail("state_unreadable", "the \(which) button of '\(str(strip, kAXDescriptionAttribute))' does not report on/off: nothing pressed")
        }
        let wanted = want ?? !before
        if before != wanted {
            press(target)
            for _ in 0..<12 { try? await Task.sleep(for: .milliseconds(100)); if state(target) == wanted { break } }
        }
        let after = state(target)
        // Logic peut refuser et le dire dans une alerte, qui met un instant à venir (« No input source selected! » pour une
        // piste audio sans entrée, mesuré le 11/11/2026) : on l'attend avant de conclure, et on la rend.
        var refusal: [String: Any]? = nil
        if after != wanted {
            for _ in 0..<15 {
                if let alert = alertWindow(app) { refusal = describeDialog(alert); break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        await closeIfOpened()
        let o: [String: Any] = ["tool": toolName, "command": which, "strip": str(strip, kAXDescriptionAttribute), "before": before,
                                "after": after ?? NSNull(), "via": openedByUs ? "separate Mixer window (opened and closed)" : (inMain ? "main window" : "separate Mixer window")]
        if let refusal {
            var o = o
            if openedByUs, let mw = mixerWindow, isStillOpen(mw) {
                o["via"] = "separate Mixer window (opened, still open)"
                o["note"] = "the separate Mixer window opened for this command cannot be closed while the alert is open: it is closed at the next call"
            }
            return unverified(o.merging(["error": "logic_dialog_open", "dialog": refusal,
                                         "hint": "Logic refused and says why in an alert: read it and answer with dialog {action: 'press', button, confirmed: true}"]) { $1 })
        }
        return after == wanted ? ok(o) : unverified(o.merging(["hint": "the \(which) button did not read back the requested state"]) { $1 })
    }

    // MARK: - preset_save (appelé par Nucleus.handle : il lui faut la fenêtre du plug-in)

    static func presetSave(window: AXUIElement, app: AXUIElement, target: Target, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "name", "preset").trimmingCharacters(in: .whitespacesAndNewlines)
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        guard !name.isEmpty, name.count <= 80, !name.contains("/"), !name.contains(":"), !name.hasPrefix(".") else {
            return fail("invalid_params", "preset_save requires name (1 to 80 characters, no '/' or ':')")
        }
        guard confirmed else { return fail("confirmation_required", "preset_save writes a setting file for this plug-in: call again with confirmed: true") }
        guard let popup = presetPopup(window) else { return fail("preset_menu_not_found", "the plug-in header has no settings pop-up") }
        if await keyboardBusy() { return fail("user_busy", busyHint) }
        // Ce qui est déjà ouvert AVANT : un « Save As » du projet resté ouvert ne doit jamais être pris pour le panneau du réglage.
        let windowsBefore = windows(app), sheetsBefore = sheets(app)
        guard !windowsBefore.contains(where: { str($0, kAXTitleAttribute).hasPrefix("Save Setting") }), sheetsBefore.isEmpty else {
            return fail("panel_already_open", "a save panel or a sheet is already open in Logic: close it first")
        }
        press(popup)
        var opened = await visibleMenu(near: popup, app: app)
        if opened == nil { _ = await focusLogic(app); press(popup); opened = await visibleMenu(near: popup, app: app) }
        guard let menu = opened else { return fail("menu_open_failed", "the settings menu of the plug-in did not open") }
        guard let item = findTitled(menuItems(menu), "Save As…"), (attr(item, kAXEnabledAttribute) as? Bool) != false else {
            await cancelMenu(menu, app: app)
            return fail("menu_item_not_found", "'Save As…' is not available in the settings menu")
        }
        press(item)
        var panel: AXUIElement?
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(100))
            panel = windows(app).first { w in str(w, kAXTitleAttribute).hasPrefix("Save Setting") && !windowsBefore.contains { CFEqual($0, w) } }
            if panel != nil { break }
        }
        guard let panel else { return fail("save_panel_not_found", "the 'Save Setting as' panel did not appear") }
        func cancel() { if let c = dialogControls(panel).first(where: { $0.kind == "button" && $0.label == "Cancel" }) { press(c.element) } }
        let fields = dialogControls(panel).filter { $0.kind == "field" && str($0.element, kAXSubroleAttribute) != "AXSearchField" && canon($0.label).hasPrefix("save as") }
        guard fields.count == 1, let field = fields.first else {
            cancel()
            return fail("name_field_not_found", "the 'Save As:' field was not identified (\(fields.count) candidates): panel cancelled")
        }
        let folder = dialogControls(panel).first { $0.kind == "popup" && canon($0.label).hasPrefix("where") }?.value ?? ""
        AXUIElementSetAttributeValue(field.element, kAXValueAttribute as CFString, name as CFTypeRef)
        try? await Task.sleep(for: .milliseconds(300))
        guard str(field.element, kAXValueAttribute) == name,
              let save = dialogControls(panel).first(where: { $0.kind == "button" && $0.label == "Save" }),
              (attr(save.element, kAXEnabledAttribute) as? Bool) != false else {
            cancel()
            return fail("name_not_written", "the name was not read back in the field, or Save is disabled: panel cancelled")
        }
        press(save.element)
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(100))
            if !windows(app).contains(where: { str($0, kAXTitleAttribute).hasPrefix("Save Setting") }) { break }
        }
        var o = base(target, window: window)
        o["command"] = "preset_save"; o["name"] = name; o["folder"] = folder
        if let alert = alertWindow(app) ?? sheets(app).last ?? windows(app).first(where: { w in isDialogLike(w) && !windowsBefore.contains { CFEqual($0, w) } }) {
            // « Un réglage de ce nom existe déjà » : jamais remplacé d'office.
            o["dialog"] = describeDialog(alert)
            return unverified(o.merging(["hint": "Logic asks a question (a setting with that name may exist): answer it with `dialog`"]) { $1 })
        }
        try? await Task.sleep(for: .milliseconds(400))
        let shown = currentPreset(window) ?? ""
        o["preset"] = shown
        return shown == name ? ok(o) : unverified(o.merging(["hint": "the plug-in header does not show the saved name"]) { $1 })
    }
}
