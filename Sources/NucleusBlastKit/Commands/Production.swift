import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import MCP

/// Production : « lot 3 » (10/11/2026).
///
/// Des commandes DÉDIÉES pour les gestes de production qui passaient jusqu'ici par deux ou trois appels génériques
/// (`menu` puis `dialog`) : créer des pistes, exporter le morceau, poser et nommer des marqueurs, écrire des changements de
/// tempo, poser des points d'automation, chercher une commande, lancer un raccourci. Tout a été SONDÉ sur Logic Pro
/// Creator Studio 12.3.1 avant d'être codé (mesures du 10 et du 11/11/2026).
///
/// Règles communes :
/// - tout ce qui modifie le projet ou écrit un fichier demande `confirmed: true` ; sans lui, lecture seule ;
/// - aucune frappe au clavier global : seulement l'Accessibilité, sauf `key_command` (touche envoyée au SEUL processus Logic,
///   Logic au premier plan, jamais pendant que l'utilisateur tape) ;
/// - une alerte de Logic n'est jamais répondue : elle est décrite et rendue ;
/// - chaque résultat est relu (pistes créées, fichier présent sur le disque, ligne de la liste) ; sinon `verified: false`.
extension Nucleus {

    static func productionCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        if command == "find" { return findCommand(params: params) }
        guard let app = Logic.app(),
              let main = Logic.mainWindow() else {
            return fail("logic_not_running", "Logic Pro is not running or its main window is not reachable")
        }
        AXUIElementSetMessagingTimeout(app, 2.5)
        if let blocked = openDialogRefusal(app, command: command) { return blocked }
        switch command {
        case "new_tracks": return await newTracksCommand(app: app, main: main, params: params)
        case "bounce": return await bounceCommand(app: app, main: main, params: params)
        case "marker": return await markerCommand(app: app, main: main, params: params)
        case "tempo_event": return await tempoEventCommand(app: app, main: main, params: params)
        case "automation_points": return await automationPointsCommand(app: app, main: main, params: params)
        case "key_command": return await keyCommandCommand(app: app, main: main, params: params)
        case "export_tracks": return await exportTracksCommand(app: app, main: main, params: params)
        case "session_player": return await sessionPlayerCommand(app: app, main: main, params: params)
        default: return fail("unknown_command", command)
        }
    }

    // MARK: - Aides communes

    /// Un dialogue, une feuille ou une alerte de Logic est déjà ouvert : on le décrit, on ne fait rien d'autre.
    static func openDialogRefusal(_ app: AXUIElement, command: String) -> CallTool.Result? {
        guard let dialog = alertWindow(app) ?? sheets(app).last ?? windows(app).first(where: { isDialogLike($0) }) else { return nil }
        var o = describeDialog(dialog)
        o.merge(["tool": toolName, "command": command, "error": "logic_dialog_open",
                 "hint": "A Logic dialog is already open: read it and answer with `dialog` (it is never answered automatically), then call again."]) { $1 }
        return unverified(o)
    }

    /// Article de la barre de menus par son chemin exact, menu fermé (aucune capture du clavier).
    static func barItem(_ app: AXUIElement, _ path: [String]) -> AXUIElement? {
        guard let barRef = attr(app, kAXMenuBarAttribute), let first = path.first,
              var node = findTitled(menuItems(ax(barRef)), first) else { return nil }
        for title in path.dropFirst() {
            guard let menu = submenuOf(node), let next = findTitled(menuItems(menu), title) else { return nil }
            node = next
        }
        return node
    }

    /// Presse un article de la barre. nil = pressé ; sinon la raison de l'échec.
    /// `trustEnabled: false` : l'état « grisé » d'un article n'est remis à jour par Logic qu'à l'ouverture du menu (mesuré le
    /// 10/11/2026 sur « Rename Marker ») ; on presse alors sans s'y fier et on juge au résultat.
    static func pressBarItem(_ app: AXUIElement, _ path: [String], trustEnabled: Bool = true) -> String? {
        let shown = path.joined(separator: " > ")
        guard let item = barItem(app, path) else { return "'\(shown)' was not found in Logic's menu bar" }
        guard !trustEnabled || (attr(item, kAXEnabledAttribute) as? Bool) != false else { return "'\(shown)' is disabled now" }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success ? nil : "'\(shown)' could not be pressed"
    }

    /// Zone de la fenêtre principale qui a le focus clavier : « Tracks », « Session Player », « Mixer », « Piano Roll »…
    /// Mesuré le 11/11/2026 : plusieurs articles de menu (« Rename Marker », « All Tracks as Audio Files… ») ne sont actifs que
    /// si c'est la zone Tracks, et l'attribut AXFocused ne déplace pas ce focus.
    static func keyFocusArea(_ app: AXUIElement) -> String {
        guard let ref = attr(app, kAXFocusedUIElementAttribute) else { return "" }
        var cur: AXUIElement? = (ax(ref))
        var area = ""
        for _ in 0..<14 {
            guard let c = cur, str(c, kAXRoleAttribute) != "AXWindow" else { break }
            let d = str(c, kAXDescriptionAttribute)
            if str(c, kAXRoleAttribute) == "AXGroup", !d.isEmpty { area = d }
            cur = parent(c)
        }
        return area
    }

    /// Donne le focus clavier à la zone Tracks SANS souris : masquer le volet du bas qui le détient (Editors ou Mixer) le rend
    /// à la zone Tracks (mesuré le 11/11/2026). Rend le nom du volet masqué, pour le dire et le réafficher.
    /// Donne le clavier à la liste des pistes (en-têtes ou zone des régions). Les articles du menu Track (Rename, Delete,
    /// Duplicate, Sort) et les touches de piste agissent alors sur la piste sélectionnée. Mesuré le 11/11/2026 : le clavier
    /// restait parfois sur un repère de la règle ou sur le bouton « Clear/Recall Solo » de la légende, et Rename Track n'ouvrait
    /// aucun champ ; donner le clavier au groupe des en-têtes est accepté mais sans effet, à « Tracks contents » il prend.
    /// Ne change pas la sélection.
    @discardableResult
    static func focusTrackHeaders(_ main: AXUIElement) async -> Bool {
        guard let app = Logic.app() else { return false }
        let targets = ["Tracks header", "Tracks contents"]
        func inTrackList() -> Bool {
            var node = element(app, kAXFocusedUIElementAttribute)
            for _ in 0..<6 {
                guard let current = node else { return false }
                if targets.contains(str(current, kAXDescriptionAttribute)) { return true }
                node = parent(current)
            }
            return false
        }
        if inTrackList() { return true }
        // Un champ de nom de tranche du Mixer peut tenir le clavier (mesuré le 11/11/2026) : c'est alors le Mixer qui l'a.
        guard let contents = descendantOutsideSoundBrowser(main, maxDepth: 10, where: { str($0, kAXDescriptionAttribute) == "Tracks contents" }) else { return false }
        for _ in 0..<3 {
            _ = AXUIElementSetAttributeValue(contents, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            try? await Task.sleep(for: .milliseconds(250))
            if inTrackList() { return true }
        }
        return inTrackList()
    }

    /// Ouvre un menu de la barre et presse l'article au bout du chemin, Logic DÉJÀ devant, sans le réactiver (une réactivation
    /// rend le clavier à l'élément que Logic avait choisi). Le menu est refermé sur tout échec. nil = pressé.
    static func pressMenuPathWithoutRefocus(_ app: AXUIElement, _ path: [String]) async -> String? {
        let shown = path.joined(separator: " > ")
        guard let barRef = attr(app, kAXMenuBarAttribute), let first = path.first, path.count >= 2,
              let menuTitle = findTitled(menuItems(ax(barRef)), first) else { return "'\(shown)' was not found in Logic's menu bar" }
        press(menuTitle)
        try? await Task.sleep(for: .milliseconds(400))
        guard let root = submenuOf(menuTitle), isOnScreen(root) else { await cancelMenu(submenuOf(menuTitle), app: app); return "the '\(first)' menu did not open" }
        var menu = root
        for (i, title) in path.dropFirst().enumerated() {
            guard let next = findTitled(menuItems(menu), title) else { await cancelMenu(root, app: app); return "'\(title)' was not found in the open menu" }
            if i == path.count - 2 {
                guard (attr(next, kAXEnabledAttribute) as? Bool) != false else { await cancelMenu(root, app: app); return reallyDisabled }
                guard AXUIElementPerformAction(next, kAXPressAction as CFString) == .success else { await cancelMenu(root, app: app); return "'\(shown)' could not be pressed" }
                return nil
            }
            guard let sub = await openSubmenuRetry(next) else { await cancelMenu(root, app: app); return "the '\(title)' submenu did not open" }
            menu = sub
        }
        await cancelMenu(root, app: app)
        return "'\(shown)' is not a command"
    }

    /// Donne le clavier à l'en-tête de LA piste visée. Mesuré le 11/11/2026 : les articles du menu Track (Rename, Delete,
    /// Duplicate) agissent sur la piste qui a le clavier, pas sur celle sélectionnée par l'Accessibilité ; le clavier se posait
    /// sur le champ de nom d'une autre piste. Le clavier va sur un contrôle de l'en-tête (le curseur de pan), sans en changer la
    /// valeur, puis on relit qu'il est bien dans cet en-tête.
    @discardableResult
    static func focusTrackHeader(_ main: AXUIElement, index: Int) async -> Bool {
        guard let app = Logic.app(),
              let header = Logic.trackHeaders(main).first(where: { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) == index }) else { return false }
        func inHeader() -> Bool {
            var node = element(app, kAXFocusedUIElementAttribute)
            for _ in 0..<4 {
                guard let current = node else { return false }
                if CFEqual(current, header) { return true }
                node = parent(current)
            }
            return false
        }
        if inHeader() { return true }
        // Contrôles qui acceptent le clavier sans changer de valeur : curseurs, radio « Has Focus », champ de nom (on ne fait que
        // lui donner le clavier, on n'y écrit rien). Trois passes : Logic reprend parfois la main juste après.
        let roles: Set<String> = ["AXSlider", "AXRadioButton", "AXTextField"]
        let candidates = children(header).filter { roles.contains(str($0, kAXRoleAttribute)) }
        for _ in 0..<3 {
            for control in candidates {
                var settable: DarwinBoolean = false
                AXUIElementIsAttributeSettable(control, kAXFocusedAttribute as CFString, &settable)
                guard settable.boolValue else { continue }
                _ = AXUIElementSetAttributeValue(control, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                try? await Task.sleep(for: .milliseconds(200))
                if inHeader() { return true }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return inHeader()
    }

    static func focusTracksArea(app: AXUIElement, main: AXUIElement) async -> (ok: Bool, hidden: String?) {
        // Une autre fenêtre de Logic (Mixer séparé, liste…) peut détenir le clavier : la fenêtre du projet d'abord.
        if let focused = element(app, kAXFocusedWindowAttribute), !CFEqual(focused, main) {
            _ = AXUIElementPerformAction(main, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(main, kAXMainAttribute as CFString, kCFBooleanTrue)
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(100))
                if let now = element(app, kAXFocusedWindowAttribute), CFEqual(now, main) { break }
            }
        }
        let area = keyFocusArea(app)
        if area == "Tracks" { return (true, nil) }
        // Le focus est dans un volet du bas, ou au niveau de la fenêtre (zone illisible) : on masque le volet affiché, on relit ;
        // si cela ne suffit pas on le réaffiche et on essaie l'autre.
        for panelName in area == "Mixer" ? ["Mixer", "Editors"] : ["Editors", "Mixer"] {
            guard let box = controlBar(main, panelName, roles: ["AXCheckBox"]), (attr(box, kAXValueAttribute) as? Int) == 1 else { continue }
            press(box)
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(100))
                if keyFocusArea(app) == "Tracks" { return (true, panelName) }
            }
            press(box)   // sans effet sur le focus : on remet le volet
            try? await Task.sleep(for: .milliseconds(300))
        }
        return (keyFocusArea(app) == "Tracks", nil)
    }

    /// Volet du bas masqué par une commande pour rendre le focus à la zone Tracks : il est réaffiché sur TOUS les chemins de
    /// sortie par la fonction qui enveloppe la commande (revue du 11/11/2026).
    final class PanelBox: @unchecked Sendable { var hidden: String? }

    static func reshowPanel(_ name: String?, main: AXUIElement) async {
        guard let name else { return }
        for _ in 0..<2 {   // relu : une seconde pression si la première n'a pas pris
            guard let box = controlBar(main, name, roles: ["AXCheckBox"]), (attr(box, kAXValueAttribute) as? Int) != 1 else { return }
            press(box)
            try? await Task.sleep(for: .milliseconds(350))
        }
    }

    /// Presse un article de la barre qui doit ouvrir un dialogue. S'il n'apparaît pas, donne le focus à la zone Tracks et
    /// réessaie une fois. `hidden` = volet masqué pour cela (à signaler, à réafficher).
    static func openDialogByMenu(app: AXUIElement, main: AXUIElement, path: [String], appears: () -> AXUIElement?) async -> (dialog: AXUIElement?, hidden: String?, why: String?) {
        func wait(_ tenths: Int) async -> AXUIElement? {
            for _ in 0..<tenths { try? await Task.sleep(for: .milliseconds(100)); if let d = appears() { return d } }
            return nil
        }
        let shown = path.joined(separator: " > ")
        let first = await pressBarItemFresh(app, path)
        if first == nil, let d = await wait(40) { return (d, nil, nil) }
        if alertWindow(app) != nil { return (nil, nil, nil) }
        var hidden: String? = nil
        var why = first
        if first == nil || first == reallyDisabled {
            // Vraiment grisé, ou pressé sans effet : la zone Tracks n'a peut-être pas le focus clavier.
            let focus = await focusTracksArea(app: app, main: main)
            hidden = focus.hidden
            if hidden != nil {
                why = await pressBarItemFresh(app, path)
                if why == nil, let d = await wait(40) { return (d, hidden, nil) }
            }
        }
        // Dernier regard : un dialogue arrivé en retard (Logic chargé, pression livrée après son délai) n'est jamais laissé
        // ouvert derrière une réponse d'échec ; il est rendu à l'appelant, qui le remplit ou le referme.
        if let late = await wait(20) { return (late, hidden, nil) }
        if why == reallyDisabled { why = "'\(shown)' is disabled, checked with its menu open (the command does not apply now, or the Tracks area could not get the keyboard focus)" }
        return (nil, hidden, why)
    }

    /// Réponse de `pressBarItemFresh` quand l'article est grisé, menu OUVERT (vrai état, pas une lecture périmée).
    static let reallyDisabled = "disabled"

    /// Presse un article de la barre en se fiant à son VRAI état. Mesuré le 11/11/2026 : lu menu fermé, tout le sous-menu
    /// Export se dit grisé alors qu'il est actif une fois ouvert, et une pression sur un article « grisé périmé » ne fait rien.
    /// Si l'article se lit grisé, le menu est donc ouvert pour de vrai (Logic devant, clavier calme), l'état est relu, puis
    /// l'article est pressé dans le menu ouvert, ou le menu refermé. nil = pressé.
    /// `openForReal: true` saute la pression directe et ouvre toujours le menu, Logic devant (pour un article dont l'état
    /// lu menu fermé n'est pas fiable).
    static func pressBarItemFresh(_ app: AXUIElement, _ path: [String], openForReal: Bool = false) async -> String? {
        let shown = path.joined(separator: " > ")
        guard let barRef = attr(app, kAXMenuBarAttribute), let first = path.first, path.count >= 2,
              let menuTitle = findTitled(menuItems(ax(barRef)), first) else { return "'\(shown)' was not found in Logic's menu bar" }
        if !openForReal, let item = barItem(app, path), (attr(item, kAXEnabledAttribute) as? Bool) != false {
            return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success ? nil : "'\(shown)' could not be pressed"
        }
        var logicPid: pid_t = 0
        AXUIElementGetPid(app, &logicPid)
        // Si Logic est DÉJÀ devant, on n'attend pas le calme (les frappes de l'utilisateur iraient dans Logic pendant
        // l'attente) : contrôle immédiat, et refus s'il tape (revue du 11/11/2026).
        if await userBusy(timeout: logicIsActive(app, pid: logicPid) ? 0 : 20) { return "the user is typing or clicking: the menu was not opened" }
        let previousFront = activePid(logicApp: app, logicPid: logicPid)
        defer { giveFrontBack(to: previousFront, logicPid: logicPid) }
        // Déjà devant : on ne le repasse pas au premier plan, Logic y remettrait son propre élément actif et défairait le clavier
        // donné juste avant à un en-tête de piste (mesuré le 11/11/2026).
        if !logicIsActive(app, pid: logicPid) {
            guard await focusLogic(app) else { return "Logic could not be brought to the front" }
            try? await Task.sleep(for: .milliseconds(250))
        }
        press(menuTitle)
        try? await Task.sleep(for: .milliseconds(450))
        guard let root = submenuOf(menuTitle), isOnScreen(root) else {
            await cancelMenu(submenuOf(menuTitle), app: app)
            return "the '\(first)' menu did not open"
        }
        var menu = root
        let rest = Array(path.dropFirst())
        for (i, title) in rest.enumerated() {
            guard let next = findTitled(menuItems(menu), title) else { await cancelMenu(root, app: app); return "'\(title)' was not found in the open menu" }
            if i == rest.count - 1 {
                guard (attr(next, kAXEnabledAttribute) as? Bool) != false else { await cancelMenu(root, app: app); return reallyDisabled }
                guard AXUIElementPerformAction(next, kAXPressAction as CFString) == .success else { await cancelMenu(root, app: app); return "'\(shown)' could not be pressed" }
                try? await Task.sleep(for: .milliseconds(200))
                return nil
            }
            guard let sub = await openSubmenuRetry(next) else { await cancelMenu(root, app: app); return "the '\(title)' submenu did not open" }
            menu = sub
        }
        await cancelMenu(root, app: app)
        return "'\(shown)' is not a command"
    }

    static func trackNames(app: AXUIElement, main: AXUIElement) -> [String] {
        contextTargets(app: app, main: main, kind: "track", name: "").map { str($0, kAXDescriptionAttribute) }
    }

    /// Choisit une option d'un pop-up (menu ouvert, option pressée par son titre exact, sinon menu refermé). nil = fait.
    static func choosePopup(_ popup: AXUIElement, option: String, app: AXUIElement) async -> String? {
        if canon(str(popup, kAXValueAttribute)) == canon(option) { return nil }
        if await keyboardBusy(timeout: 20) { return "the user is typing: the pop-up was not opened" }
        press(popup)
        var found = await visibleMenu(near: popup, app: app)
        if found == nil { found = await openedMenu(near: popup, app: app) }
        guard let menu = found else { return "the pop-up menu did not open" }
        guard let item = findTitled(menuItems(menu), option), submenuOf(item) == nil, (attr(item, kAXEnabledAttribute) as? Bool) != false else {
            let titles = menuItems(menu).map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
            await cancelMenu(menu, app: app)
            return "'\(option)' is not an option of that pop-up. Options: " + titles.prefix(40).joined(separator: " | ")
        }
        press(item)
        try? await Task.sleep(for: .milliseconds(400))
        return canon(str(popup, kAXValueAttribute)) == canon(option) ? nil : "the pop-up did not read back '\(option)'"
    }

    static func setCheckbox(_ box: AXUIElement, _ on: Bool) async -> Bool {
        guard (attr(box, kAXEnabledAttribute) as? Bool) != false else { return (str(box, kAXValueAttribute) == "1") == on }
        if (str(box, kAXValueAttribute) == "1") != on { press(box); try? await Task.sleep(for: .milliseconds(250)) }
        return (str(box, kAXValueAttribute) == "1") == on
    }

    static func pressNamedButton(in root: AXUIElement, _ titles: [String]) -> Bool {
        guard let b = descendants(root, maxDepth: 6, { str($0, kAXRoleAttribute) == "AXButton" && titles.contains(str($0, kAXTitleAttribute)) }).first else { return false }
        press(b)
        return true
    }

    // MARK: - new_tracks

    static func newTracksCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let box = PanelBox()
        let result = await newTracksCore(app: app, main: main, params: params, box: box)
        await reshowPanel(box.hidden, main: main)
        return result
    }

    static func newTracksCore(app: AXUIElement, main: AXUIElement, params: [String: Value], box: PanelBox) async -> CallTool.Result {
        let types: [String: (prefix: String, kinds: [String])] = [
            "audio": ("Audio", ["Mic or Line", "Guitar or Bass"]),
            "midi": ("MIDI", ["Software Instrument", "External MIDI"]),
            "pattern": ("Pattern", ["Software Instrument", "External MIDI"]),
            "session_player": ("Session Player", ["Drummer", "Bass Player", "Keyboard Player"]),
        ]
        let aliases = ["instrument": "midi", "software_instrument": "midi", "drummer": "session_player", "session": "session_player"]
        var typeKey = stringParam(params, "type").lowercased().replacingOccurrences(of: " ", with: "_")
        typeKey = aliases[typeKey] ?? typeKey
        guard let type = types[typeKey] else {
            return fail("invalid_params", "new_tracks requires type: audio | midi (software instrument) | pattern | session_player; optional kind ('Software Instrument' | 'External MIDI' | 'Drummer' | 'Bass Player' | 'Keyboard Player' | 'Mic or Line' | 'Guitar or Bass'), count (1..16), open_library (default false), load_default_patch; confirmed: true")
        }
        var kind: String? = nil
        let kindWanted = stringParam(params, "kind")
        if !kindWanted.isEmpty {
            guard let k = type.kinds.first(where: { canon($0) == canon(kindWanted) }) else {
                return fail("invalid_params", "kind for type '\(typeKey)' must be one of: " + type.kinds.joined(separator: " | "))
            }
            kind = k
        } else if typeKey == "midi" || typeKey == "pattern" {
            // 11/11/2026 : sans kind, la feuille gardait le DERNIER choix de Logic (une piste sans Bibliothèque) ; la commande
            // a échoué, et son Cancel a fermé le projet ouvert. Un instrument logiciel est ce qu'on attend d'une piste MIDI.
            kind = "Software Instrument"
        }
        var count = 1
        if params["count"] != nil {
            guard let n = intParamOrNil(params, "count"), (1...16).contains(n) else { return fail("invalid_params", "count must be an integer from 1 to 16") }
            count = n
        }
        let openLibrary = boolParamOrNil(params, "open_library") ?? false   // la Bibliothèque ouverte ralentit tout : fermée par défaut
        let defaultPatch = boolParamOrNil(params, "load_default_patch")
        guard isConfirmed(params) else { return fail("confirmation_required", "new_tracks creates tracks in the project: call again with confirmed: true") }

        let before = trackNames(app: app, main: main)
        // Une feuille New Track déjà ouverte (celle d'un projet neuf) est reprise telle quelle : la refermer par Cancel
        // refermerait tout le projet neuf (mesuré le 11/11/2026).
        let opened: (dialog: AXUIElement?, why: String?, hidden: String?)
        var sheetOfNewProject = false
        if let existing = sheets(app).first(where: { str($0, kAXDescriptionAttribute) == "New Track" }) {
            opened = (existing, nil, nil)
            sheetOfNewProject = true
        } else {
            let o = await openDialogByMenu(app: app, main: main, path: ["Track", "New Tracks…"]) {
                sheets(app).first(where: { str($0, kAXDescriptionAttribute) == "New Track" })
            }
            opened = (o.dialog, o.why, o.hidden)
        }
        box.hidden = opened.hidden
        if let why = opened.why { return fail("menu_failed", why) }
        guard let sheet = opened.dialog else {
            if let alert = alertWindow(app) { return unverified(describeDialog(alert).merging(["tool": toolName, "command": "new_tracks", "error": "logic_dialog_open"]) { $1 }) }
            return fail("dialog_not_found", "the New Track sheet did not appear within 3 s (look at the screen)")
        }
        func cancel(_ code: String, _ hint: String) async -> CallTool.Result {
            // La feuille d'un projet neuf n'est JAMAIS annulée : Cancel fermerait le projet (constaté le 11/11/2026).
            if sheetOfNewProject {
                return fail(code, hint + ". The New Track sheet of the new project is left open (Cancel would close the project): call new_tracks again with another type or kind, or answer it with dialog.")
            }
            _ = pressNamedButton(in: sheet, ["Cancel"])
            try? await Task.sleep(for: .milliseconds(400))
            return fail(code, hint + ". The sheet was cancelled: nothing created.")
        }
        func typeGroup() -> AXUIElement? {
            descendants(sheet, maxDepth: 5, { str($0, kAXRoleAttribute) == "AXGroup" && str($0, kAXDescriptionAttribute).hasPrefix(type.prefix + ",") }).first
        }
        guard var group = typeGroup() else { return await cancel("control_not_found", "the '\(type.prefix)' track type was not found in the sheet") }
        if !str(group, kAXDescriptionAttribute).hasSuffix(", selected") {
            press(group)
            // Relu toutes les 50 ms au lieu d'une attente fixe (2 secondes perdues avant Create).
            for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(50)); if typeGroup().map({ str($0, kAXDescriptionAttribute).hasSuffix(", selected") }) == true { break } }
            guard let g = typeGroup(), str(g, kAXDescriptionAttribute).hasSuffix(", selected") else {
                return await cancel("not_selected", "the '\(type.prefix)' track type did not read back as selected")
            }
            group = g
        }
        if let kind {
            func radio() -> AXUIElement? {
                typeGroup().flatMap { g in descendants(g, maxDepth: 3, { str($0, kAXRoleAttribute) == "AXRadioButton" && str($0, kAXDescriptionAttribute) == kind }).first }
            }
            guard let r = radio() else { return await cancel("control_not_found", "'\(kind)' was not found under '\(type.prefix)'") }
            if str(r, kAXValueAttribute) != "1" {
                press(r)
                for _ in 0..<8 { try? await Task.sleep(for: .milliseconds(50)); if radio().map({ str($0, kAXValueAttribute) == "1" }) == true { break } }
            }
            guard radio().map({ str($0, kAXValueAttribute) == "1" }) == true else { return await cancel("not_selected", "'\(kind)' did not read back as selected") }
        }
        guard let field = descendants(sheet, maxDepth: 4, { str($0, kAXRoleAttribute) == "AXTextField" && str($0, kAXDescriptionAttribute) == "Number of tracks to create" }).first else {
            return await cancel("control_not_found", "the 'Number of tracks to create' field was not found")
        }
        if str(field, kAXValueAttribute) != String(count) {
            AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, String(count) as CFTypeRef)
            for _ in 0..<6 { try? await Task.sleep(for: .milliseconds(50)); if str(field, kAXValueAttribute) == String(count) { break } }
        }
        guard str(field, kAXValueAttribute) == String(count) else { return await cancel("field_not_written", "the number of tracks did not read back as \(count)") }
        // Détails : la case « Open Library » est cochée par défaut pour un instrument ; elle n'existe que triangle ouvert.
        var options: [String: Any] = [:]
        let triangle = descendants(sheet, maxDepth: 4, { str($0, kAXRoleAttribute) == "AXDisclosureTriangle" }).first
        let wasOpen = triangle.map { str($0, kAXValueAttribute) == "1" } ?? false
        // Logic 13 (15/11/2026) : « Open Library » s'appelle « Open Browser », et « Load Default Patch » est devenu un menu
        // « Default Patch » (sans case à cocher). Les deux noms sont cherchés.
        let libraryTitles = ["Open Library", "Open Browser"]
        func checkbox(_ titles: [String]) -> AXUIElement? {
            descendants(sheet, maxDepth: 6, { str($0, kAXRoleAttribute) == "AXCheckBox" && titles.contains(str($0, kAXTitleAttribute)) }).first
        }
        func optionBox() -> AXUIElement? { checkbox(libraryTitles) }
        if let t = triangle, !wasOpen {
            press(t)
            for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(50)); if optionBox() != nil { break } }
        }
        for (title, wanted) in [("Open Library", Optional(openLibrary)), ("Load Default Patch", defaultPatch)] {
            guard let wanted else { continue }
            guard let box = checkbox(title == "Open Library" ? libraryTitles : [title]) else {
                // Logic 13 n'a plus de case « Load Default Patch » : le patch par défaut se choisit dans un menu, laissé tel quel.
                if title == "Load Default Patch", Logic.isVersion13OrLater { options[title] = "not a checkbox in Logic 13 (Default Patch menu left as is)"; continue }
                // Revue du 10/11 : une case de sécurité introuvable ne laisse pas passer le réglage mémorisé par Logic.
                // Une piste MIDI externe n'a pas de Bibliothèque : sa feuille n'a pas cette case (mesuré le 11/11/2026).
                if title == "Open Library", kind == "External MIDI", !wanted { options[title] = "not offered for External MIDI"; continue }
                if title == "Open Library" || wanted { return await cancel("option_not_found", "the '\(title)' checkbox was not found in the Details of the sheet") }
                continue
            }
            let done = await setCheckbox(box, wanted)
            options[title] = str(box, kAXValueAttribute) == "1"
            if !done { return await cancel("option_not_written", "the '\(title)' checkbox did not read back as requested") }
        }
        // Le triangle Details reste ouvert (Logic s'en souvient, sans effet sur le projet) : le refermer coûtait 0,4 s.
        guard pressNamedButton(in: sheet, ["Create"]) else { return await cancel("control_not_found", "the Create button was not found") }
        var o: [String: Any] = ["tool": toolName, "command": "new_tracks", "type": type.prefix, "kind": kind ?? "(as shown in the sheet)",
                                "count": count, "options": options, "tracks_before": before.count]
        var sheetGone = false
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(150))
            if !sheets(app).contains(where: { str($0, kAXDescriptionAttribute) == "New Track" }) { sheetGone = true; break }
        }
        if !sheetGone {   // Create n'a pas été pris : on ne laisse pas la feuille ouverte et remplie (sauf celle d'un projet neuf)
            if !sheetOfNewProject { _ = pressNamedButton(in: sheet, ["Cancel"]) }
            try? await Task.sleep(for: .milliseconds(400))
            o["tracks_after"] = trackNames(app: app, main: main).count
            return unverified(o.merging(["hint": "the sheet did not close after Create: it was cancelled. Compare tracks_before / tracks_after."]) { $1 })
        }
        var after = before
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(200))
            if let alert = alertWindow(app) {
                o["dialog"] = describeDialog(alert)
                return unverified(o.merging(["error": "logic_dialog_open", "hint": "Logic asks a question after Create (missing sounds?): read it and answer with `dialog`; it is never answered automatically."]) { $1 })
            }
            after = trackNames(app: app, main: main)
            if after.count >= before.count + count { break }
        }
        func bare(_ d: String) -> String {   // Track 10 “Audio 9” → Audio 9
            guard let a = d.range(of: "“"), let b = d.range(of: "”", options: .backwards), a.upperBound <= b.lowerBound else { return d }
            return String(d[a.upperBound..<b.lowerBound])
        }
        var remaining = before.map(bare)
        var created: [String] = []
        for name in after.map(bare) { if let i = remaining.firstIndex(of: name) { remaining.remove(at: i) } else { created.append(name) } }
        o["tracks_after"] = after.count
        o["created"] = created
        // La place de la première piste créée dans la liste des pistes (04/12/2026) : Logic sélectionne ce qu'il vient de créer.
        // Elle n'est donnée que si une piste sélectionnée porte le nom d'une piste créée ; deux pistes peuvent partager un nom,
        // le nom seul ne désigne donc pas la bonne. Sert à `arm {track_index}` et à `$track` dans un template.
        let createdNames = Set(created)
        if let header = Logic.trackHeaders(main).first(where: {
            (attr($0, kAXSelectedAttribute) as? Bool) == true && createdNames.contains(Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)))
        }), let index = Logic.trackIndex(fromLabel: str(header, kAXDescriptionAttribute)) {
            o["created_track_index"] = index
        }
        return after.count == before.count + count ? ok(o)
            : unverified(o.merging(["hint": "the track list did not grow by \(count): look at the screen (a sheet may still be open)"]) { $1 })
    }

    // MARK: - bounce

    static func bounceCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let box = PanelBox()
        let result = await bounceCore(app: app, main: main, params: params, box: box)
        await reshowPanel(box.hidden, main: main)
        return result
    }

    static func bounceCore(app: AXUIElement, main: AXUIElement, params: [String: Value], box: PanelBox) async -> CallTool.Result {
        let usage = "bounce requires path (absolute file to create, e.g. ~/Music/Bounces/song.wav; never overwrites), optional format: wave | aiff | mp3 | m4a (default from the extension, else wave), bit_depth ('16-bit' | '24-bit' | '32-bit Float'), sample_rate ('44.1 kHz' | '48 kHz'…), start_bar / end_bar (whole bars; default: what the dialog shows, i.e. the cycle), mode ('Offline' | 'Realtime'; Realtime PLAYS the song out loud), normalize ('Off' | 'On' | 'Overload Protection Only'), tail (true | false), add_to_project (default false), timeout_s (default 600); confirmed: true"
        let given = stringParam(params, "path")
        let raw = (given as NSString).expandingTildeInPath
        guard raw.hasPrefix("/") else { return fail("invalid_params", usage) }
        var rawIsDir: ObjCBool = false
        guard !given.hasSuffix("/"), !(FileManager.default.fileExists(atPath: raw, isDirectory: &rawIsDir) && rawIsDir.boolValue) else {
            return fail("invalid_params", "path must be the FILE to create (folder + name + extension), not a folder: \(given)")
        }
        let dest = URL(fileURLWithPath: raw).standardizedFileURL
        guard !dest.pathExtension.isEmpty else { return fail("invalid_params", "path must end with an extension: .wav, .aif, .mp3 or .m4a") }
        var ext = dest.pathExtension.lowercased()
        var format = stringParam(params, "format").lowercased()
        let byExt = ["wav": "wave", "wave": "wave", "aif": "aiff", "aiff": "aiff", "mp3": "mp3", "m4a": "m4a"]
        if format.isEmpty { format = byExt[ext] ?? "wave" }
        if format == "wav" { format = "wave" }
        if format == "aif" { format = "aiff" }
        let extOf = ["wave": "wav", "aiff": "aif", "mp3": "mp3", "m4a": "m4a"]
        guard let wantedExt = extOf[format] else { return fail("invalid_params", "format must be wave | aiff | mp3 | m4a") }
        if ext.isEmpty { ext = wantedExt }
        guard byExt[ext] == format else { return fail("invalid_params", "the extension '.\(ext)' does not match format '\(format)' (expected .\(wantedExt))") }
        let finalURL = dest.pathExtension.isEmpty ? dest.appendingPathExtension(wantedExt) : dest
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let destDir = finalURL.deletingLastPathComponent().path
        guard fm.fileExists(atPath: destDir, isDirectory: &isDir), isDir.boolValue, fm.isWritableFile(atPath: destDir) else {
            return fail("invalid_params", "the destination folder does not exist or is not writable: \(destDir)")
        }
        guard !fm.fileExists(atPath: finalURL.path) else { return fail("file_exists", "\(finalURL.path) already exists: this command never overwrites a file. Choose another name.") }
        var bars: [String: Int] = [:]
        for key in ["start_bar", "end_bar"] where params[key] != nil {
            guard let v = intParamOrNil(params, key), (1...9999).contains(v) else { return fail("invalid_params", "\(key) must be a whole bar from 1 to 9999") }
            bars[key] = v
        }
        if let s = bars["start_bar"], let e = bars["end_bar"], e <= s { return fail("invalid_params", "end_bar must be greater than start_bar") }
        var timeout = 600.0
        if params["timeout_s"] != nil {
            guard let t = doubleParamOrNil(params, "timeout_s"), (10...3600).contains(t) else { return fail("invalid_params", "timeout_s must be between 10 and 3600") }
            timeout = t
        }
        // Le fichier est d'abord écrit sur le Bureau (emplacement que le panneau d'enregistrement atteint sans frappe),
        // sous un nom unique, puis déplacé à sa place. Si la destination EST le Bureau, il y est écrit directement.
        // Par défaut, le bounce est AJOUTÉ au projet ; add_to_project: false
        // pour ne pas l'ajouter.
        let addToProject = boolParamOrNil(params, "add_to_project") ?? true
        // « Add to Project » : le projet référence le fichier là où Logic l'écrit. Il est donc écrit DIRECTEMENT dans le dossier
        // demandé (le panneau y est conduit : barre latérale, puis une colonne par sous-dossier), jamais déplacé ensuite
        // (bounces ajoutés au projet par défaut). Sans ajout, le chemin éprouvé reste : rendu sur
        // le Bureau sous un nom unique, puis déplacé.
        let stageDir = addToProject ? URL(fileURLWithPath: destDir).standardizedFileURL.path : Places.desktop
        let direct = URL(fileURLWithPath: destDir).standardizedFileURL.path == URL(fileURLWithPath: stageDir).standardizedFileURL.path
        guard isConfirmed(params) else { return fail("confirmation_required", "bounce renders the project to an audio file: call again with confirmed: true") }
        let stageName = direct ? finalURL.deletingPathExtension().lastPathComponent : Places.stagingName("bounce")
        let stageURL = URL(fileURLWithPath: stageDir).appendingPathComponent(stageName + "." + wantedExt)
        guard !fm.fileExists(atPath: stageURL.path) else { return fail("file_exists", "\(stageURL.path) already exists: this command never overwrites a file") }
        /// Tout ce que Logic a pu écrire sous le nom de dépôt (un bounce « Split » écrit nom.L.wav et nom.R.wav).
        func stagedFiles() -> [String] {
            ((try? fm.contentsOfDirectory(atPath: stageDir)) ?? []).filter { $0 == stageName + "." + wantedExt || $0.hasPrefix(stageName + ".") }.map { stageDir + "/" + $0 }.sorted()
        }

        func bounceDialog() -> AXUIElement? {
            windows(app).first { w in
                str(w, kAXSubroleAttribute) == "AXDialog" && str(w, kAXTitleAttribute).hasPrefix("Bounce")
                    && descendants(w, maxDepth: 6, { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == "Uncompressed" }).first != nil
            }
        }
        let opened = await openDialogByMenu(app: app, main: main, path: ["File", "Bounce", "Project or Section…"], appears: bounceDialog)
        box.hidden = opened.hidden
        if let why = opened.why { return fail("menu_failed", why) }
        guard let dialog = opened.dialog else { return fail("dialog_not_found", "the Bounce dialog did not appear (look at the screen)") }
        func cancel(_ code: String, _ hint: String) async -> CallTool.Result {
            for _ in 0..<3 {
                guard let w = windows(app).first(where: { str($0, kAXSubroleAttribute) == "AXDialog" && str($0, kAXTitleAttribute).hasPrefix("Bounce") }) else { break }
                _ = pressNamedButton(in: w, ["Cancel"])
                try? await Task.sleep(for: .milliseconds(450))
            }
            return fail(code, hint + ". The Bounce dialog was cancelled: nothing rendered.")
        }
        var settings: [String: Any] = [:]
        if let hidden = opened.hidden { settings["note"] = "the \(hidden) panel was hidden during the command to give the Tracks area the keyboard focus, and is shown again at the end" }
        // 1. Destination : une seule case cochée.
        let destinations = ["wave": "Uncompressed", "aiff": "Uncompressed", "mp3": "MP3", "m4a": "M4A"]
        for name in ["Uncompressed", "MP3", "M4A", "Burn to CD / DVD"] {
            guard let box = descendants(dialog, maxDepth: 6, { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == name }).first else {
                return await cancel("control_not_found", "the '\(name)' destination was not found")
            }
            guard await setCheckbox(box, name == destinations[format]) else { return await cancel("option_not_written", "the '\(name)' destination did not read back as requested") }
            if name == destinations[format] {
                // La partie droite du dialogue montre les réglages de la destination SÉLECTIONNÉE dans la table.
                var row: AXUIElement? = parent(box)
                for _ in 0..<3 { if let r = row, str(r, kAXRoleAttribute) != "AXRow" { row = parent(r) } }
                if let r = row, str(r, kAXRoleAttribute) == "AXRow" { AXUIElementSetAttributeValue(r, kAXSelectedAttribute as CFString, kCFBooleanTrue) }
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
        settings["destination"] = destinations[format] ?? ""
        // 2. Pop-ups, par leur libellé (texte fixe voisin).
        func control(_ label: String, kind: String) -> AXUIElement? {
            dialogControls(dialog).first { $0.kind == kind && canon($0.label) == canon(label) }?.element
        }
        // Revue du 10/11 : Logic garde les réglages du dernier bounce. Ce qui change le NOM ou le NOMBRE des fichiers écrits
        // (Interleaved / Split) et ce qui fait du bruit (Realtime) est donc forcé à chaque fois, sauf demande contraire.
        var popups: [(String, String)] = []
        if format == "wave" { popups += [("File Type", "WAVE"), ("Format", "Interleaved")] }
        if format == "aiff" { popups += [("File Type", "AIFF"), ("Format", "Interleaved")] }
        for (key, label) in [("bit_depth", "Bit Depth"), ("sample_rate", "Sample Rate"), ("normalize", "Normalize")] {
            let v = stringParam(params, key)
            if !v.isEmpty { popups.append((label, v)) }
        }
        // Normalize sur On par défaut ; normalize: 'Off' ou
        // 'Overload Protection Only' pour faire autrement. Logic garde sinon le dernier réglage de son panneau.
        let normalizeDefaulted = stringParam(params, "normalize").isEmpty
        if normalizeDefaulted { popups.append(("Normalize", "On")) }
        let modeWanted = stringParam(params, "mode")
        popups.append(("Mode", modeWanted.isEmpty ? "Offline" : modeWanted))
        for (label, option) in popups {
            if label == "Normalize", normalizeDefaulted, control(label, kind: "popup") == nil { continue }   // destination sans Normalize
            guard let p = control(label, kind: "popup") else { return await cancel("control_not_found", "the '\(label)' pop-up was not found for this destination") }
            if let why = await choosePopup(p, option: option, app: app) { return await cancel("option_not_written", "\(label): \(why)") }
        }
        for label in ["File Type", "Format", "Bit Depth", "Sample Rate", "Mode", "Normalize"] {
            if let p = control(label, kind: "popup") { settings[label] = str(p, kAXValueAttribute) }
        }
        // 3. Cases.
        var boxes: [(String, Bool)] = [("Add to Project", addToProject), ("Music Library", false)]
        if let tail = boolParamOrNil(params, "tail") { boxes.append(("Include Audio Tail", tail)) }
        for (title, wanted) in boxes {
            guard let box = descendants(dialog, maxDepth: 6, { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXTitleAttribute).contains(title) }).first else {
                // Revue du 10/11 : une case de sécurité introuvable ne laisse pas passer le réglage mémorisé par Logic.
                if title == "Music Library" || wanted { return await cancel("option_not_found", "the '\(title)' checkbox was not found in the Bounce dialog for this destination") }
                settings[title] = "absent"
                continue
            }
            guard await setCheckbox(box, wanted) else { return await cancel("option_not_written", "the '\(title)' checkbox did not read back as requested") }
            settings[title] = str(box, kAXValueAttribute) == "1"
        }
        // 4. Début et fin : groupes de 4 curseurs dont la description est « \t1\t1\t1\t1 » (mesure, temps, division, tick).
        func rangeGroups() -> [AXUIElement] {
            descendants(dialog, maxDepth: 4, { g in
                str(g, kAXRoleAttribute) == "AXGroup" && children(g).filter { str($0, kAXRoleAttribute) == "AXSlider" }.count == 4
            }).sorted { position($0).y < position($1).y }
        }
        func positionOf(_ g: AXUIElement) -> [Int] {
            str(g, kAXDescriptionAttribute).split(whereSeparator: { $0 == "\t" || $0 == " " }).compactMap { Int($0) }
        }
        /// Mesuré le 10/11/2026 : Increment / Decrement du premier curseur = ±10 mesures ; une ÉCRITURE de valeur avance d'UN cran
        /// vers la valeur écrite (curseur 0 = une mesure, curseur 1 = un temps). On écrit donc le minimum ou le maximum du curseur
        /// pour donner le sens, et on relit la description du groupe après chaque pas.
        func stepRange(_ index: Int, to target: Int) async -> Bool {
            var stuck = 0
            for _ in 0..<2_500 {
                guard let group = rangeGroups()[safe: index] else { return false }
                let now = positionOf(group)
                let sliders = children(group).filter { str($0, kAXRoleAttribute) == "AXSlider" }
                guard now.count == 4, sliders.count == 4 else { return false }
                if now[0] == target, now[1] == 1 { return true }
                if now[0] == target, now[1] > 1 {   // ramener le temps à 1 sans changer de mesure
                    if let low = attr(sliders[1], kAXMinValueAttribute) { AXUIElementSetAttributeValue(sliders[1], kAXValueAttribute as CFString, low) }
                } else if abs(target - now[0]) >= 10 {
                    _ = AXUIElementPerformAction(sliders[0], (target > now[0] ? kAXIncrementAction : kAXDecrementAction) as CFString)
                } else if let bound = attr(sliders[0], (target > now[0] ? kAXMaxValueAttribute : kAXMinValueAttribute) as String) {
                    AXUIElementSetAttributeValue(sliders[0], kAXValueAttribute as CFString, bound)
                }
                try? await Task.sleep(for: .milliseconds(25))
                if let after = rangeGroups()[safe: index].map(positionOf), after == now {
                    stuck += 1
                    try? await Task.sleep(for: .milliseconds(120))
                    if stuck >= 4 { return false }   // butée : la valeur ne bouge plus
                } else { stuck = 0 }
            }
            return false
        }
        for (index, key) in ["start_bar", "end_bar"].enumerated() {
            guard let target = bars[key] else { continue }
            guard await stepRange(index, to: target) else { return await cancel("field_not_written", "\(key) did not read back as bar \(target)") }
        }
        let groups = rangeGroups()
        if groups.count == 2 {
            settings["start"] = positionOf(groups[0]).map(String.init).joined(separator: " ")
            settings["end"] = positionOf(groups[1]).map(String.init).joined(separator: " ")
            // Rien à exporter si la fin n'est pas après le début (Logic l'écrit : « Nothing to bounce »).
            let a = positionOf(groups[0]), b = positionOf(groups[1])
            if a.count == 4, b.count == 4, !a.lexicographicallyPrecedes(b) { return await cancel("empty_range", "the bounce range is empty (start \(settings["start"] ?? "") , end \(settings["end"] ?? "")): give start_bar and end_bar") }
        }
        if let info = descendants(dialog, maxDepth: 3, { str($0, kAXRoleAttribute) == "AXStaticText" && str($0, kAXValueAttribute).hasPrefix("Requires") }).first {
            settings["estimate"] = str(info, kAXValueAttribute)
        }
        // 5. OK → panneau d'enregistrement.
        guard let okButton = descendants(dialog, maxDepth: 3, { str($0, kAXRoleAttribute) == "AXButton" && str($0, kAXTitleAttribute) == "OK" }).first else {
            return await cancel("control_not_found", "the OK button was not found")
        }
        press(okButton)
        func savePanel() -> AXUIElement? {
            windows(app).first { w in descendants(w, maxDepth: 4, { str($0, "AXIdentifier") == "saveAsNameTextField" }).first != nil }
        }
        var panelFound: AXUIElement? = nil
        for _ in 0..<50 { try? await Task.sleep(for: .milliseconds(100)); if let p = savePanel() { panelFound = p; break } }
        guard let panel = panelFound else {
            if let alert = alertWindow(app) { return unverified(describeDialog(alert).merging(["tool": toolName, "command": "bounce", "error": "logic_dialog_open", "hint": "Logic shows an alert instead of the save panel: read it, answer with `dialog`."]) { $1 }) }
            return await cancel("panel_not_found", "the save panel did not appear after OK")
        }
        guard let root = sidebarRoot(panel, for: stageDir) else {
            return await cancel("no_sidebar_root", "the save panel's sidebar has no place that holds \(stageDir)")
        }
        AXUIElementSetAttributeValue(root.row, "AXSelected" as CFString, kCFBooleanTrue)
        // Sous-dossiers sous la place de la barre latérale : un par colonne, chacun choisi et relu.
        let below = stageDir == root.path ? [] : String(stageDir.dropFirst(root.path.count + 1)).split(separator: "/").map(String.init)
        // Vue Colonnes le temps de descendre dans les sous-dossiers ; la vue de l'utilisateur est remise ensuite.
        let previousView = below.isEmpty ? nil : await setPanelView(panel, app: app, to: "Columns")
        for (column, folder) in below.enumerated() {
            guard let hit = await waitColumnItem(panel, column: column, filename: folder) else {
                let seen = columnList(panel, column: column).map { list in children(list).compactMap { g in children(g).map { str($0, "AXFilename") }.first { !$0.isEmpty } } } ?? []
                return await cancel("folder_not_found", "'\(folder)' did not appear in column \(column + 1) of the save panel (sidebar place: \(root.path); column holds: \(seen.isEmpty ? "nothing readable, the panel may not be in column view" : seen.prefix(20).joined(separator: ", ")))")
            }
            AXUIElementSetAttributeValue(hit.list, "AXSelectedChildren" as CFString, [hit.group] as CFArray)
            var picked = false
            for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(150)); if selectedFilename(panel, column: column) == norm(folder) { picked = true; break } }
            guard picked else { return await cancel("folder_not_selected", "'\(folder)' did not read back as selected in the save panel") }
        }
        if let previousView { await setPanelView(panel, app: app, to: previousView) }
        let expectedWhere = below.last ?? URL(fileURLWithPath: root.path).lastPathComponent
        var whereOK = false
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(150))
            if let w = descendants(panel, maxDepth: 4, { str($0, "AXIdentifier") == "where popup" }).first,
               norm(str(w, kAXValueAttribute)) == norm(expectedWhere) || (below.isEmpty && str(w, kAXValueAttribute) == "Desktop" && stageDir == Places.desktop) { whereOK = true; break }
        }
        guard whereOK else { return await cancel("folder_not_selected", "the save panel did not read back '\(expectedWhere)' as its folder") }
        guard let nameField = descendants(panel, maxDepth: 4, { str($0, "AXIdentifier") == "saveAsNameTextField" }).first else {
            return await cancel("control_not_found", "the Save As field was not found")
        }
        AXUIElementSetAttributeValue(nameField, kAXValueAttribute as CFString, stageName as CFTypeRef)
        try? await Task.sleep(for: .milliseconds(300))
        guard str(nameField, kAXValueAttribute) == stageName else { return await cancel("field_not_written", "the file name did not read back in the save panel") }
        guard let go = descendants(panel, maxDepth: 4, { str($0, "AXIdentifier") == "OKButton" }).first, (attr(go, kAXEnabledAttribute) as? Bool) != false else {
            return await cancel("control_not_found", "the Bounce button of the save panel is not available")
        }
        press(go)
        var o: [String: Any] = ["tool": toolName, "command": "bounce", "format": format, "settings": settings]
        // Le panneau doit se fermer : sinon (appui non pris, question posée sur le panneau) on ne le laisse pas ouvert.
        var panelClosed = false
        for _ in 0..<40 { try? await Task.sleep(for: .milliseconds(150)); if savePanel() == nil { panelClosed = true; break } }
        if !panelClosed {
            if let still = savePanel() { o["dialog"] = describeDialog(still); _ = pressNamedButton(in: still, ["Cancel"]) }
            try? await Task.sleep(for: .milliseconds(500))
            return unverified(o.merging(["error": "panel_still_open", "staged_files": stagedFiles(),
                                         "hint": "the save panel did not close after Bounce (question on the panel?): it was cancelled. staged_files lists what Logic may have written on the Desktop."]) { $1 })
        }
        // 6. Attente du fichier : présent, de taille stable, et plus aucun dialogue ni fenêtre de rendu de Logic.
        let startTime = Date()
        var lastSize: Int64 = -1
        var stableSince: Date? = nil
        var done = false
        while Date().timeIntervalSince(startTime) < timeout {
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { break }
            if let alert = alertWindow(app) {
                o["dialog"] = describeDialog(alert)
                return unverified(o.merging(["error": "logic_dialog_open", "staged_files": stagedFiles(),
                                             "hint": "Logic asks a question during the bounce: read it and answer with `dialog` (never answered automatically). staged_files lists what is on the Desktop."]) { $1 })
            }
            let size = ((try? fm.attributesOfItem(atPath: stageURL.path))?[.size] as? NSNumber)?.int64Value ?? -1
            // « Occupé » = une fenêtre de rendu ou une question de Logic. Une fenêtre de plug-in restée ouverte (AXDialog aussi)
            // ne compte pas, ni une palette d'outils : elles bloquaient l'attente jusqu'au délai (relecture du 11/11/2026).
            let busy = windows(app).contains { str($0, kAXSubroleAttribute) == "AXSystemDialog" || (str($0, kAXSubroleAttribute) == "AXDialog" && !isPluginWindow($0) && isDialogLike($0)) } || !sheets(app).isEmpty
            if size > 0, size == lastSize, !busy {
                if stableSince == nil { stableSince = Date() }
                if let s = stableSince, Date().timeIntervalSince(s) >= 2.5 { done = true; break }
            } else { stableSince = nil }
            lastSize = size
        }
        o["seconds"] = (Date().timeIntervalSince(startTime) * 10).rounded() / 10
        guard done else {
            return unverified(o.merging(["staged_files": stagedFiles(), "hint": (Task.isCancelled ? "the call was cancelled" : "the bounced file did not appear (or kept growing) within \(Int(timeout)) s") + ": look at the screen; nothing was moved. staged_files lists what Logic wrote on the Desktop."]) { $1 })
        }
        if !direct {
            do { try fm.moveItem(at: stageURL, to: finalURL) } catch {
                return unverified(o.merging(["staged_files": stagedFiles(), "hint": "the file was bounced but could not be moved to \(finalURL.path): \(error.localizedDescription)"]) { $1 })
            }
        }
        let leftovers = stagedFiles().filter { $0 != finalURL.path }
        if !leftovers.isEmpty { o["extra_files"] = leftovers }
        o["path"] = finalURL.path
        o["bytes"] = ((try? fm.attributesOfItem(atPath: finalURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
        return ok(o)
    }

    // MARK: - Fenêtres de liste (Marker List, Tempo List)

    struct ListRow { let element: AXUIElement; let cells: [String] }

    static func listWindow(_ app: AXUIElement, suffix: String) -> AXUIElement? {
        windows(app).first { str($0, kAXTitleAttribute).hasSuffix(suffix) && str($0, kAXSubroleAttribute) == "AXStandardWindow" }
    }

    /// Lignes de la table : pour chaque cellule, la description de son premier descendant qui en a une (« 4 1 1 1 », « Marker 1 »).
    static func listRows(_ window: AXUIElement) -> [ListRow] {
        guard let table = descendants(window, maxDepth: 6, { str($0, kAXRoleAttribute) == "AXTable" }).first else { return [] }
        return children(table).filter { str($0, kAXRoleAttribute) == "AXRow" }.map { row in
            ListRow(element: row, cells: children(row).filter { str($0, kAXRoleAttribute) == "AXCell" }.map { cell in
                descendants(cell, maxDepth: 2, { !str($0, kAXDescriptionAttribute).isEmpty && !CFEqual($0, cell) }).first.map { str($0, kAXDescriptionAttribute).trimmingCharacters(in: .whitespaces) } ?? ""
            })
        }
    }

    static func positionParts(_ text: String) -> [Int] { text.split(separator: " ").compactMap { Int($0) } }

    /// Action personnalisée « Delete » d'une ligne (son nom contient « Name:Delete »).
    static func deleteRow(_ row: AXUIElement) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(row, &names) == .success, let action = ((names as? [String]) ?? []).first(where: { $0.contains("Name:Delete") }) else { return false }
        return AXUIElementPerformAction(row, action as CFString) == .success
    }

    /// Amène le premier curseur (mesure, ou partie entière du tempo) d'une cellule à `target`. Une écriture = un cran, et la
    /// ligne est reconstruite après chaque écriture : on la retrouve donc à chaque pas par `locate`.
    static func stepListValue(target: Int, limit: Int, seconds: Double = 90, locate: () -> (slider: AXUIElement, value: Int)?) async -> Int? {
        var last: Int? = nil
        let deadline = Date().addingTimeInterval(seconds)
        for _ in 0..<limit {
            if Task.isCancelled || Date() > deadline { return locate()?.value ?? last }
            guard let now = locate() else { return last }
            last = now.value
            if now.value == target { return target }
            AXUIElementSetAttributeValue(now.slider, kAXValueAttribute as CFString, NSNumber(value: target))
            try? await Task.sleep(for: .milliseconds(25))
            if locate()?.value == now.value {
                var moved = false
                for _ in 0..<5 {   // la table est parfois reconstruite avec retard : cinq relectures avant de conclure à une butée
                    try? await Task.sleep(for: .milliseconds(120))
                    if let v = locate()?.value, v != now.value { moved = true; break }
                }
                if !moved {
                    AXUIElementSetAttributeValue((locate() ?? now).slider, kAXValueAttribute as CFString, NSNumber(value: target))
                    try? await Task.sleep(for: .milliseconds(200))
                    if locate()?.value == now.value { return now.value }   // butée
                }
            }
        }
        return locate()?.value ?? last
    }

    /// Fenêtres que le serveur a ouvertes pour une commande et n'a pas pu refermer (une alerte de Logic bloquait) : elles
    /// sont refermées au début de l'appel suivant, dès que plus rien ne bloque (mesuré le 11/11/2026 : après un refus
    /// d'armement, la fenêtre Mixer séparée restait ouverte et gardait le clavier).
    final class WindowBox: @unchecked Sendable { var windows: [AXUIElement] = [] }
    static let leftoverWindows = WindowBox()

    static func isStillOpen(_ w: AXUIElement) -> Bool {
        guard let app = Logic.app() else { return false }
        return windows(app).contains { CFEqual($0, w) }
    }

    /// Ferme une fenêtre que le serveur a ouverte, et vérifie qu'elle est partie ; sinon s'en souvient pour plus tard.
    static func closeWindow(_ w: AXUIElement) async {
        if let close = attr(w, kAXCloseButtonAttribute) { press(ax(close)) }
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(100))
            if !isStillOpen(w) { return }
        }
        if !leftoverWindows.windows.contains(where: { CFEqual($0, w) }) { leftoverWindows.windows.append(w) }
    }

    /// Referme ce qui était resté ouvert, si plus aucun dialogue ne bloque. Rend le titre des fenêtres refermées.
    @discardableResult
    static func closeLeftoverWindows() async -> [String] {
        guard !leftoverWindows.windows.isEmpty, let app = Logic.app() else { return [] }
        guard alertWindow(app) == nil, sheets(app).isEmpty else { return [] }
        let pending = leftoverWindows.windows
        leftoverWindows.windows = []
        var closed: [String] = []
        for w in pending where isStillOpen(w) {
            let title = str(w, kAXTitleAttribute)
            await closeWindow(w)
            if !isStillOpen(w) { closed.append(title) }
        }
        return closed
    }

    // MARK: - marker

    struct MarkerInfo { let row: AXUIElement; let number: Int; let position: [Int]; let name: String; let length: String }

    static func markers(_ window: AXUIElement) -> [MarkerInfo] {
        listRows(window).enumerated().compactMap { i, r in
            let described = r.cells.filter { !$0.isEmpty }
            guard described.count >= 2 else { return nil }
            return MarkerInfo(row: r.element, number: i + 1, position: positionParts(described[0]), name: described[1], length: described.count > 2 ? described[2] : "")
        }
    }

    /// Plus grand déplacement d'une ligne de liste en un appel : un cran par écriture, chaque cran relit la liste.
    static let listMoveLimit = 128

    static func markerCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let action = stringParam(params, "action", default: "list").lowercased()
        guard ["list", "create", "rename", "move", "delete", "goto"].contains(action) else {
            return fail("invalid_params", "marker action: list (default) | create {bar?, name?} | rename {marker, to} | move {marker, to_bar} | delete {marker} | goto {marker}; marker = its exact name, or number: n (row in the Marker List), or bar: n; create / rename / move / delete need confirmed: true")
        }
        let writes = ["create", "rename", "move", "delete"].contains(action)
        if writes, !isConfirmed(params) { return fail("confirmation_required", "marker \(action) changes the project: call again with confirmed: true") }
        // La Marker List est la seule lecture fiable des marqueurs : ouverte si besoin, refermée si c'est nous qui l'avons ouverte.
        var openedByUs = false
        var window = listWindow(app, suffix: " - Marker List")
        if window == nil {
            if let why = pressBarItem(app, ["Navigate", "Open Marker List"]) { return fail("menu_failed", why) }
            for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(100)); if let w = listWindow(app, suffix: " - Marker List") { window = w; break } }
            openedByUs = window != nil
        }
        guard let list = window else { return fail("window_not_found", "the Marker List window did not open") }
        let renameBox = PanelBox()   // volet masqué par un renommage pour rendre le focus à la zone Tracks
        func finish(_ r: CallTool.Result) async -> CallTool.Result {
            await reshowPanel(renameBox.hidden, main: main)
            if openedByUs { await closeWindow(list) }
            return r
        }
        func text(_ p: [Int]) -> String { p.map(String.init).joined(separator: " ") }
        func listing() -> [[String: Any]] {
            markers(list).map { ["number": $0.number, "bar": $0.position.first ?? 0, "position": text($0.position), "name": $0.name, "length": $0.length] }
        }
        var o: [String: Any] = ["tool": toolName, "command": "marker", "action": action]
        if action == "list" { return await finish(ok(o.merging(["markers": listing(), "count": markers(list).count]) { $1 })) }

        /// Le marqueur visé : `marker` (nom exact), `number` (ligne), ou `bar`.
        func target() -> (MarkerInfo?, String) {
            let all = markers(list)
            if let n = intParamOrNil(params, "number") { return (all.first { $0.number == n }, "no marker number \(n)") }
            if let b = intParamOrNil(params, "bar"), action != "create" {
                let hits = all.filter { $0.position.first == b }
                return (hits.count == 1 ? hits[0] : nil, "\(hits.count) markers start in bar \(b)")
            }
            let name = stringParam(params, "marker", "name")
            guard !name.isEmpty else { return (nil, "give marker (exact name), number or bar") }
            let hits = all.filter { $0.name == name }
            return (hits.count == 1 ? hits[0] : nil, "\(hits.count) markers are named '\(name)'" + (hits.count > 1 ? ": use number or bar" : ""))
        }
        let savedPosition = positionText(main).split(separator: ".").compactMap { Int($0) }
        func restorePlayhead() async { if savedPosition.count == 2 { _ = await gotoBar(main, bar: savedPosition[0], beat: savedPosition[1]) } }

        /// Où poser la tête de lecture pour être DANS le marqueur : son début s'il tombe sur un temps ; sinon le premier temps
        /// entier après son début, à condition qu'il soit avant le marqueur suivant (revue du 10/11 : sans cela on renommait
        /// le marqueur d'avant).
        func insidePoints(_ m: MarkerInfo) -> [(bar: Int, beat: Int)] {
            guard m.position.count == 4 else { return [] }
            if m.position[2] == 1, m.position[3] == 1 { return [(m.position[0], m.position[1])] }
            let all = markers(list)
            let next = all.first { $0.number == m.number + 1 }?.position
            return [[m.position[0], m.position[1] + 1, 1, 1], [m.position[0] + 1, 1, 1, 1]]
                .filter { c in next.map { c.lexicographicallyPrecedes($0) } ?? true }
                .map { ($0[0], $0[1]) }
        }

        /// Renomme le marqueur sous la tête de lecture, SANS FRAPPE : `Navigate > Rename Marker` ouvre dans la règle un champ
        /// de texte inscriptible (mesuré le 10/11/2026) ; il se referme dès que Logic perd le premier plan, donc tout se fait
        /// d'un trait, Logic devant, puis l'app précédente est remise devant. L'article n'est ACTIF que si la zone Tracks a le
        /// focus clavier (mesuré aussi) : si le champ n'apparaît pas, un vrai clic vérifié dans le bas de la règle, à l'intérieur
        /// du marqueur, donne ce focus et y place la tête de lecture, puis on recommence une fois.
        /// `keepFront` (série de marqueurs, 12/11/2026) : Logic reste devant d'un marqueur au suivant, et c'est l'appelant qui
        /// rend le premier plan à la fin de la série (un aller-retour par marqueur coûtait la moitié du temps).
        func renameAtPlayhead(to newName: String, at point: (bar: Int, beat: Int), keepFront: Bool = false) async -> String? {
            if await userBusy() { return "the user is typing or clicking: Logic is not brought to the front now" }
            var logicPid: pid_t = 0
            AXUIElementGetPid(app, &logicPid)
            let previousFront = activePid(logicApp: app, logicPid: logicPid)
            defer { if !keepFront { giveFrontBack(to: previousFront, logicPid: logicPid) } }
            let noField = "no_field"
            func attempt() async -> String? {
                let alreadyFront = (attr(app, kAXFrontmostAttribute) as? Bool) == true
                guard await focusLogic(app) else { return "Logic could not be brought to the front" }
                if !alreadyFront { try? await Task.sleep(for: .milliseconds(300)) }
                if let why = await pressBarItemFresh(app, ["Navigate", "Rename Marker"]) { return why == reallyDisabled ? noField : why }
                for _ in 0..<12 {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard let focusedRef = attr(app, kAXFocusedUIElementAttribute) else { continue }
                    let field = ax(focusedRef)
                    var settable: DarwinBoolean = false
                    AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &settable)
                    let parent = parent(field)
                    guard str(field, kAXRoleAttribute) == "AXTextField", settable.boolValue,
                          parent.map({ str($0, kAXDescriptionAttribute) == "Tracks time ruler" }) == true else { continue }
                    AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, newName as CFTypeRef)
                    // La relecture immédiate du champ n'est pas fiable (mesuré : texte pris mais relu vide) : on confirme, et
                    // c'est la Marker List, relue par l'appelant, qui dit si le nom a été pris.
                    for _ in 0..<5 { try? await Task.sleep(for: .milliseconds(80)); if str(field, kAXValueAttribute) == newName { break } }
                    let named = markers(list).filter { $0.name == newName }.count
                    _ = AXUIElementPerformAction(field, "AXConfirm" as CFString)
                    // On attend que la Marker List montre le nom (au plus 500 ms) au lieu d'une pause fixe.
                    for _ in 0..<10 {
                        try? await Task.sleep(for: .milliseconds(50))
                        if markers(list).filter({ $0.name == newName }).count > named { break }
                    }
                    return nil
                }
                return noField
            }
            var why = await attempt()
            if why == noField {
                // Le focus clavier était peut-être dans le volet du bas : on le masque (il est réaffiché en fin de commande),
                // la zone Tracks reprend le focus, et on réessaie.
                // Autre cas (mesuré le 06/12/2026) : c'est la Marker List, ouverte par cette commande pour relire, qui tenait le
                // clavier. La fenêtre du projet le reprend sans rien masquer, et l'essai est refait de la même façon.
                let focus = await focusTracksArea(app: app, main: main)
                if let hidden = focus.hidden { renameBox.hidden = hidden }
                if focus.ok || focus.hidden != nil { why = await attempt() }
            }
            if why == noField {
                guard let ruler = mouseTargets(app: app, main: main, kind: "ruler", name: "").first, let scale = timelineScale(main) else {
                    return "the Tracks area does not have the keyboard focus (Rename Marker is inactive) and the ruler could not be measured to click in it"
                }
                let f = frameOf(ruler)
                // Juste après le point choisi (mesure 4/4 supposée pour la fraction de temps ; la relecture de la liste rattrape une erreur).
                let offset = CGFloat(point.bar - 1) + CGFloat(point.beat - 1) / 4 + 0.04
                let click = CGPoint(x: scale.barOneX + offset * scale.perBar, y: f.minY + f.height * 0.8)
                if let refuse = await verifiedMouse(app: app, target: ruler, frame: f, start: click, gesture: .click) {
                    return "the Tracks area does not have the keyboard focus (Rename Marker is inactive) and the ruler click that gives it was refused: " + refusalInfo(refuse).hint
                }
                why = await attempt()
            }
            return why == noField ? "the marker name field did not appear in the ruler, even after giving the Tracks area the keyboard focus" : why
        }

        /// Renomme `m` et compare TOUTE la liste avant / après : seul `m` doit avoir changé de nom.
        /// `inSeries` : la tête de lecture n'est pas remise entre deux marqueurs d'une même série (l'appelant le fait à la fin)
        /// et Logic reste devant.
        func rename(_ m: MarkerInfo, to newName: String, inSeries: Bool = false) async -> (good: Bool, hint: String, changes: [String]) {
            let before = markers(list)
            var reached: (bar: Int, beat: Int)? = nil
            let here = positionText(main).split(separator: ".").compactMap { Int($0) }
            for c in insidePoints(m) {
                if inSeries, here == [c.bar, c.beat] { reached = c; break }   // déjà dessus (le marqueur vient d'être créé ici)
                if await gotoBar(main, bar: c.bar, beat: c.beat).ok { reached = c; break }
            }
            guard let point = reached else {
                if !inSeries { await restorePlayhead() }
                return (false, "the playhead could not be placed inside that marker (it starts between two beats and the next marker follows too closely): move it onto a bar first", [])
            }
            let why = await renameAtPlayhead(to: newName, at: point, keepFront: inSeries)
            if !inSeries { await restorePlayhead() }
            let after = markers(list)
            var changes: [String] = []
            var targetRenamed = m.name == newName, otherChanged = after.count != before.count
            for (b, a) in zip(before, after) where b.name != a.name || b.position != a.position {
                changes.append("\(text(b.position)) '\(b.name)' → \(text(a.position)) '\(a.name)'")
                if b.number == m.number, b.position == a.position { targetRenamed = a.name == newName } else { otherChanged = true }
            }
            if otherChanged { return (false, "ANOTHER marker changed (see changes): the playhead was not inside the intended marker. Use undo {activate: true} to go back.", changes) }
            if let why { return (false, why, changes) }
            return (targetRenamed, targetRenamed ? "" : "the Marker List did not read back the new name", changes)
        }

        switch action {
        case "goto":
            let (found, problem) = target()
            guard let m = found, let bar = m.position.first else { return await finish(fail("marker_not_found", problem)) }
            let reached = await gotoBar(main, bar: bar, beat: m.position.count > 1 ? m.position[1] : 1)
            o["marker"] = m.name; o["position"] = reached.position
            return await finish(reached.ok ? ok(o) : unverified(o.merging(["hint": "the playhead did not read back at the marker"]) { $1 }))
        case "create":
            // Plusieurs marqueurs en UN appel (12/11/2026, template « markers » : 5 appels = 11,8 s, la fenêtre Marker List étant
            // ouverte et refermée à chaque fois). Tout est contrôlé avant le premier geste.
            if let many = params["markers"]?.arrayValue {
                guard !many.isEmpty, many.count <= 64 else { return await finish(fail("invalid_params", "markers must list 1 to 64 items like {bar: 9, name: 'Verse'}")) }
                var wanted: [(bar: Int, name: String)] = []
                for item in many {
                    guard let fields = item.objectValue, let b = intParamOrNil(fields, "bar"), (1...9999).contains(b) else {
                        return await finish(fail("invalid_params", "each marker needs bar: 1..9999 (and name)"))
                    }
                    let n = stringParam(fields, "name")
                    guard n.count <= 120 else { return await finish(fail("invalid_params", "name must be at most 120 characters")) }
                    wanted.append((b, n))
                }
                var report: [[String: Any]] = []
                var allGood = true
                // L'app qui était devant avant la série : elle retrouve le premier plan une seule fois, à la fin.
                var logicPid: pid_t = 0
                AXUIElementGetPid(app, &logicPid)
                let frontBefore = activePid(logicApp: app, logicPid: logicPid)
                let seriesStart = Date()
                for item in wanted {
                    let before = markers(list)
                    if before.contains(where: { $0.position == [item.bar, 1, 1, 1] }) {
                        report.append(["bar": item.bar, "name": item.name, "skipped": "a marker already starts at this bar"]); continue
                    }
                    guard await gotoBar(main, bar: item.bar).ok else { report.append(["bar": item.bar, "failed": "the playhead did not reach the bar"]); allGood = false; break }
                    if let why = pressBarItem(app, ["Navigate", "Create Marker"]) { report.append(["bar": item.bar, "failed": why]); allGood = false; break }
                    var made: MarkerInfo? = nil
                    for _ in 0..<50 {
                        try? await Task.sleep(for: .milliseconds(60))
                        let now = markers(list)
                        if now.count == before.count + 1, let m = now.first(where: { n in !before.contains { $0.position == n.position } }) { made = m; break }
                    }
                    guard let m = made else { report.append(["bar": item.bar, "failed": "no new marker appeared in the Marker List"]); allGood = false; break }
                    var entry: [String: Any] = ["bar": m.position.first ?? 0, "name": m.name]
                    if !item.name.isEmpty {
                        let r = await rename(m, to: item.name, inSeries: true)
                        entry["name"] = markers(list).first { $0.position == m.position }?.name ?? ""
                        if !r.good { entry["failed"] = "created but not renamed: \(r.hint)"; allGood = false; report.append(entry); break }
                    }
                    entry["at"] = (Date().timeIntervalSince(seriesStart) * 10).rounded() / 10
                    report.append(entry)
                }
                giveFrontBack(to: frontBefore, logicPid: logicPid)
                await restorePlayhead()
                o["created"] = report
                o["markers"] = listing()
                return await finish(allGood ? ok(o) : unverified(o.merging(["hint": "the run stopped at the first marker that failed: the ones before it are in place"]) { $1 }))
            }
            let before = markers(list)
            if params["bar"] != nil {
                guard let b = intParamOrNil(params, "bar"), (1...9999).contains(b) else { return await finish(fail("invalid_params", "bar must be 1..9999")) }
                guard !before.contains(where: { $0.position == [b, 1, 1, 1] }) else { return await finish(fail("marker_exists", "a marker already starts at bar \(b): use rename or move")) }
                guard await gotoBar(main, bar: b).ok else { await restorePlayhead(); return await finish(fail("goto_failed", "the playhead did not reach bar \(b)")) }
            } else if savedPosition.count != 2 {
                return await finish(fail("position_unreadable", "the playhead position is not readable: give bar"))
            }
            let newName = stringParam(params, "name")
            guard newName.count <= 120 else { return await finish(fail("invalid_params", "name must be at most 120 characters")) }
            if let why = pressBarItem(app, ["Navigate", "Create Marker"]) { await restorePlayhead(); return await finish(fail("menu_failed", why)) }
            // Le marqueur créé = la ligne dont la position n'existait pas avant (Logic l'arrondit à la mesure la plus proche).
            var created: MarkerInfo? = nil
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(150))
                let now = markers(list)
                if now.count == before.count + 1, let m = now.first(where: { n in !before.contains { $0.position == n.position } }) { created = m; break }
            }
            guard let m = created else {
                await restorePlayhead()
                return await finish(unverified(o.merging(["markers": listing(), "hint": "no new marker appeared in the Marker List (one may already start at the nearest bar)"]) { $1 }))
            }
            o["bar"] = m.position.first ?? 0; o["position"] = text(m.position); o["name"] = m.name
            if let b = intParamOrNil(params, "bar"), m.position.first != b { o["note"] = "Logic rounded the marker to bar \(m.position.first ?? 0)" }
            if !newName.isEmpty {
                let r = await rename(m, to: newName)
                o["name"] = markers(list).first { $0.position == m.position }?.name ?? ""
                if !r.changes.isEmpty { o["changes"] = r.changes }
                if !r.good { return await finish(unverified(o.merging(["markers": listing(), "hint": "the marker was created but not renamed: \(r.hint)"]) { $1 })) }
            } else { await restorePlayhead() }
            o["markers"] = listing()
            return await finish(ok(o))
        case "rename":
            let newName = stringParam(params, "to", "new_name")
            guard !newName.isEmpty, newName.count <= 120 else { return await finish(fail("invalid_params", "rename requires to: '<new name>' (1 to 120 characters)")) }
            let (found, problem) = target()
            guard let m = found else { return await finish(fail("marker_not_found", problem)) }
            o["before"] = m.name
            let r = await rename(m, to: newName)
            o["after"] = markers(list).first { $0.position == m.position }?.name ?? ""
            if !r.changes.isEmpty { o["changes"] = r.changes }
            return await finish(r.good ? ok(o) : unverified(o.merging(["hint": r.hint]) { $1 }))
        case "move":
            guard let toBar = intParamOrNil(params, "to_bar"), (1...9999).contains(toBar) else { return await finish(fail("invalid_params", "move requires to_bar: 1..9999")) }
            let (found, problem) = target()
            guard let m = found, let fromBar = m.position.first else { return await finish(fail("marker_not_found", problem)) }
            guard abs(toBar - fromBar) <= listMoveLimit else { return await finish(fail("invalid_params", "a marker moves at most \(listMoveLimit) bars per call (one step per write): move it in several calls")) }
            // Aucun autre marqueur sur le trajet : l'ordre des lignes ne change donc pas, et la ligne se suit par son rang
            // (les noms par défaut « Marker N » se renumérotent quand l'ordre change).
            let before = markers(list)
            let low = min(fromBar, toBar), high = max(fromBar, toBar)
            if let blocker = before.first(where: { $0.number != m.number && ($0.position.first ?? 0) >= low && ($0.position.first ?? 0) <= high }) {
                return await finish(fail("marker_in_the_way", "marker '\(blocker.name)' at \(text(blocker.position)) is on the way between bar \(fromBar) and bar \(toBar): move or delete it first"))
            }
            let index = m.number - 1
            o["marker"] = m.name; o["before"] = text(m.position)
            let reached = await stepListValue(target: toBar, limit: listMoveLimit + 8) {
                guard let row = markers(list)[safe: index], let v = row.position.first,
                      let cell = children(row.row).filter({ str($0, kAXRoleAttribute) == "AXCell" }).first(where: { c in descendants(c, maxDepth: 2, { str($0, kAXRoleAttribute) == "AXSlider" }).first != nil }),
                      let slider = descendants(cell, maxDepth: 2, { str($0, kAXRoleAttribute) == "AXSlider" }).first else { return nil }
                return (slider, v)
            }
            let after = markers(list)
            o["after"] = after[safe: index].map { text($0.position) } ?? ""
            let othersSame = after.count == before.count && zip(before, after).allSatisfy { $0.number == m.number || ($0.position == $1.position && $0.name == $1.name) }
            return await finish(reached == toBar && othersSame ? ok(o) : unverified(o.merging(["markers": listing(), "hint": reached == toBar ? "another marker changed: compare with the list" : "the marker stopped at bar \(reached.map(String.init) ?? "?")"]) { $1 }))
        default:   // delete
            let (found, problem) = target()
            guard let m = found else { return await finish(fail("marker_not_found", problem)) }
            let before = markers(list).count
            o["marker"] = m.name; o["position"] = text(m.position)
            guard deleteRow(m.row) else { return await finish(fail("delete_failed", "the Marker List row has no Delete action")) }
            try? await Task.sleep(for: .milliseconds(500))
            o["markers"] = listing()
            return await finish(markers(list).count == before - 1 ? ok(o) : unverified(o.merging(["hint": "the Marker List did not lose one row"]) { $1 }))
        }
    }

    // MARK: - tempo_event

    /// Un tempo découpé comme la Tempo List l'affiche : partie entière, puis quatre décimales, un chiffre chacune.
    static func tempoDigits(_ bpm: Double) -> (whole: Int, decimals: [Int]) {
        let scaled = Int((bpm * 10000).rounded())
        let fraction = scaled % 10000
        return (scaled / 10000, [fraction / 1000, (fraction / 100) % 10, (fraction / 10) % 10, fraction % 10])
    }

    /// Un tempo écrit court : 123 et non 123.0, 123.63 et non 123.6300.
    static func tempoText(_ bpm: Double) -> String {
        bpm == bpm.rounded() ? String(Int(bpm)) : String(format: "%.4f", bpm).replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
    }

    struct TempoInfo { let row: AXUIElement; let position: [Int]; let bpmText: String }

    static func tempoEvents(_ window: AXUIElement) -> [TempoInfo] {
        listRows(window).compactMap { r in
            let described = r.cells.filter { !$0.isEmpty }
            guard described.count >= 2 else { return nil }
            return TempoInfo(row: r.element, position: positionParts(described[0]), bpmText: described[1].replacingOccurrences(of: ",", with: "."))
        }
    }

    static func tempoEventCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let action = stringParam(params, "action", default: "list").lowercased()
        guard ["list", "create", "set", "move", "delete"].contains(action) else {
            return fail("invalid_params", "tempo_event action: list (default) | create {bar, bpm} | set {bar, bpm} | move {bar, to_bar} | delete {bar}; bpm = 5..990, up to 4 decimals; bar = the bar where the tempo event starts; all but list need confirmed: true")
        }
        if action != "list", !isConfirmed(params) { return fail("confirmation_required", "tempo_event \(action) changes the project tempo map: call again with confirmed: true") }
        var bar = 0, bpm = 0.0, toBar = 0
        if action != "list" {
            guard let b = intParamOrNil(params, "bar"), (1...9999).contains(b) else { return fail("invalid_params", "bar must be 1..9999") }
            bar = b
        }
        if action == "create" || action == "set" {
            guard let v = doubleParamOrNil(params, "bpm"), (5...990).contains(v) else { return fail("invalid_params", "bpm must be a number from 5 to 990 (up to 4 decimals)") }
            bpm = (v * 10000).rounded() / 10000
        }
        if action == "move" {
            guard let t = intParamOrNil(params, "to_bar"), (1...9999).contains(t), t != bar else { return fail("invalid_params", "to_bar must be 1..9999 and differ from bar") }
            guard abs(t - bar) <= listMoveLimit else { return fail("invalid_params", "a tempo event moves at most \(listMoveLimit) bars per call (one step per write): move it in several calls") }
            toBar = t
        }
        var openedByUs = false
        var window = listWindow(app, suffix: " - Tempo")
        if window == nil {
            // Le menu Edit de la barre n'est complet que Logic devant : on passe par le menu Edit LOCAL de la zone Tracks.
            let opened = await genericCommand(command: "local_menu", params: ["menu": .string("Edit"), "area": .string("tracks"), "path": .string("Tempo > Show Tempo List"), "confirmed": .bool(true)])
            if opened.isError == true { return opened }
            for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(100)); if let w = listWindow(app, suffix: " - Tempo") { window = w; break } }
            openedByUs = window != nil
        }
        guard let list = window else { return fail("window_not_found", "the Tempo List window did not open") }
        func finish(_ r: CallTool.Result) async -> CallTool.Result { if openedByUs { await closeWindow(list) }; return r }
        func text(_ p: [Int]) -> String { p.map(String.init).joined(separator: " ") }
        func listing() -> [[String: Any]] {
            tempoEvents(list).map { ["bar": $0.position.first ?? 0, "position": text($0.position), "bpm": Double($0.bpmText) ?? 0] }
        }
        func indexAtBar(_ b: Int) -> [Int] { tempoEvents(list).enumerated().filter { $0.element.position.first == b }.map(\.offset) }
        var o: [String: Any] = ["tool": toolName, "command": "tempo_event", "action": action]
        if action == "list" { return await finish(ok(o.merging(["events": listing(), "count": tempoEvents(list).count]) { $1 })) }
        o["before"] = listing()

        /// Curseurs d'une cellule de la ligne de rang `row` : cellule 0 = position, cellule 1 = tempo (les premiers = partie
        /// entière, les quatre derniers = les quatre décimales).
        func sliders(row: Int, cell: Int) -> [AXUIElement] {
            guard let event = tempoEvents(list)[safe: row] else { return [] }
            let cells = children(event.row).filter { str($0, kAXRoleAttribute) == "AXCell" }.filter { c in descendants(c, maxDepth: 2, { str($0, kAXRoleAttribute) == "AXSlider" }).first != nil }
            return cells[safe: cell].map { descendants($0, maxDepth: 2, { str($0, kAXRoleAttribute) == "AXSlider" }) } ?? []
        }
        /// Partie entière, puis chacune des quatre décimales, chiffre par chiffre (revue du 10/11 : 120,5 ne doit pas passer pour
        /// 120 ; 06/12/2026 : tempo décimal accepté, un fichier venu d'ailleurs est rarement à un tempo entier). Relu en entier.
        func setBpm(row: Int) async -> Bool {
            let digits = tempoDigits(bpm)
            func reached() -> Bool {
                guard let now = tempoEvents(list)[safe: row], let value = Double(now.bpmText) else { return false }
                return abs(value - bpm) < 0.00005
            }
            // Jusqu'à trois passes : la table est reconstruite après chaque écriture, et quand Logic tarde, un cran passe pour une
            // butée (mesuré le 06/12/2026 : 124 → 90 arrêté à 103, une décimale restée à 1). Une passe déjà juste ne coûte rien.
            for pass in 0..<3 {
                if pass > 0 { try? await Task.sleep(for: .milliseconds(400)) }
                _ = await stepListValue(target: digits.whole, limit: 1200) {
                    guard let event = tempoEvents(list)[safe: row], let s = sliders(row: row, cell: 1).first, let v = Int(event.bpmText.split(separator: ".").first ?? "") else { return nil }
                    return (s, v)
                }
                // Les quatre décimales sont les QUATRE DERNIERS curseurs de la cellule : la partie entière en compte deux ou trois
                // selon que le tempo a deux ou trois chiffres (mesuré le 06/12/2026 sur Logic 13 : à 98 BPM, « 3 à 6 » écrivait une
                // décimale trop loin).
                for place in 0..<4 {
                    _ = await stepListValue(target: digits.decimals[place], limit: 12, seconds: 10) {
                        let all = sliders(row: row, cell: 1)
                        guard all.count >= 5, let s = all[safe: all.count - 4 + place], let v = Int(str(s, kAXValueAttribute)) else { return nil }
                        return (s, v)
                    }
                }
                if reached() { return true }
            }
            return reached()
        }

        switch action {
        case "create":
            guard indexAtBar(bar).isEmpty else { return await finish(fail("event_exists", "a tempo event already starts in bar \(bar): use set")) }
            guard let create = descendants(list, maxDepth: 4, { str($0, kAXRoleAttribute) == "AXButton" && str($0, kAXDescriptionAttribute) == "Create new Tempo Event" }).first else {
                return await finish(fail("control_not_found", "the 'Create new Tempo Event' button was not found"))
            }
            let saved = positionText(main).split(separator: ".").compactMap { Int($0) }
            func restore() async { if saved.count == 2 { _ = await gotoBar(main, bar: saved[0], beat: saved[1]) } }
            guard await gotoBar(main, bar: bar).ok else { await restore(); return await finish(fail("goto_failed", "the playhead did not reach bar \(bar)")) }
            let count = tempoEvents(list).count
            press(create)
            for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(150)); if tempoEvents(list).count == count + 1 { break } }
            await restore()
            guard indexAtBar(bar).count == 1, let row = indexAtBar(bar).first else { return await finish(unverified(o.merging(["after": listing(), "hint": "no new tempo event at bar \(bar) in the Tempo List"]) { $1 })) }
            let good = await setBpm(row: row)
            o["after"] = listing()
            return await finish(good ? ok(o) : unverified(o.merging(["hint": "the event was created but its tempo did not read back as exactly \(tempoText(bpm))"]) { $1 }))
        case "set":
            guard indexAtBar(bar).count == 1, let row = indexAtBar(bar).first else { return await finish(fail("event_not_found", "\(indexAtBar(bar).count) tempo events start in bar \(bar) (see list)")) }
            let good = await setBpm(row: row)
            o["after"] = listing()
            return await finish(good ? ok(o) : unverified(o.merging(["hint": "the tempo did not read back as exactly \(tempoText(bpm))"]) { $1 }))
        case "move":
            guard indexAtBar(bar).count == 1, let row = indexAtBar(bar).first else { return await finish(fail("event_not_found", "\(indexAtBar(bar).count) tempo events start in bar \(bar) (see list)")) }
            guard row != 0 else { return await finish(fail("refused", "the first tempo event is the project tempo: it is not moved")) }
            // Aucun autre événement sur le trajet (revue du 10/11 : sinon la ligne suivie par sa mesure devenait celle du voisin,
            // poussé à son tour). L'ordre des lignes ne change donc pas : la ligne se suit par son rang.
            let before = tempoEvents(list)
            let low = min(bar, toBar), high = max(bar, toBar)
            if let blocker = before.enumerated().first(where: { $0.offset != row && ($0.element.position.first ?? 0) >= low && ($0.element.position.first ?? 0) <= high }) {
                return await finish(fail("event_in_the_way", "the tempo event at \(text(blocker.element.position)) is on the way between bar \(bar) and bar \(toBar): move or delete it first"))
            }
            let reached = await stepListValue(target: toBar, limit: listMoveLimit + 8) {
                guard let event = tempoEvents(list)[safe: row], let v = event.position.first, let s = sliders(row: row, cell: 0).first else { return nil }
                return (s, v)
            }
            let after = tempoEvents(list)
            o["after"] = listing()
            let othersSame = after.count == before.count && zip(before, after).enumerated().allSatisfy { $0.offset == row ? $0.element.0.bpmText == $0.element.1.bpmText : ($0.element.0.position == $0.element.1.position && $0.element.0.bpmText == $0.element.1.bpmText) }
            return await finish(reached == toBar && othersSame ? ok(o) : unverified(o.merging(["hint": reached == toBar ? "another tempo event changed: compare before / after" : "the tempo event stopped at bar \(reached.map(String.init) ?? "?")"]) { $1 }))
        default:   // delete
            guard indexAtBar(bar).count == 1, let row = indexAtBar(bar).first, let event = tempoEvents(list)[safe: row] else { return await finish(fail("event_not_found", "\(indexAtBar(bar).count) tempo events start in bar \(bar) (see list)")) }
            guard row != 0, tempoEvents(list).count > 1 else { return await finish(fail("refused", "the first tempo event is the project tempo: it is never deleted (use tempo {bpm})")) }
            let count = tempoEvents(list).count
            guard deleteRow(event.row) else { return await finish(fail("delete_failed", "the Tempo List row has no Delete action")) }
            try? await Task.sleep(for: .milliseconds(500))
            o["after"] = listing()
            return await finish(tempoEvents(list).count == count - 1 ? ok(o) : unverified(o.merging(["hint": "the Tempo List did not lose one row"]) { $1 }))
        }
    }

    // MARK: - automation_points

    static func automationPointsCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        var names: [String] = params["regions"]?.arrayValue?.compactMap { $0.stringValue } ?? []
        let single = stringParam(params, "region")
        if !single.isEmpty { names.append(single) }
        var points = 2
        if params["points"] != nil {
            guard let p = intParamOrNil(params, "points"), p == 1 || p == 2 else { return fail("invalid_params", "points must be 1 or 2") }
            points = p
        }
        guard !names.isEmpty else {
            return fail("invalid_params", "automation_points requires regions: [exact names] (or region), optional index, points: 1 | 2 (default 2: two points at each region border, to ride the volume or a parameter inside the region); confirmed: true")
        }
        guard isConfirmed(params) else { return fail("confirmation_required", "automation_points writes track automation: call again with confirmed: true") }
        var p: [String: Value] = ["regions": .array(names.map { .string($0) })]
        if let i = params["index"] { p["index"] = i }
        let selected = await selectCommand(app: app, main: main, params: p)
        if selected.isError == true { return selected }
        guard let menu = barItem(app, ["Mix", "Create Track Automation"]).flatMap(submenuOf) else { return fail("menu_failed", "'Mix > Create Track Automation' was not found") }
        guard let item = menuItems(menu).first(where: { let t = str($0, kAXTitleAttribute); return t.hasPrefix("Create \(points) ") && t.contains("Region Border") }) else {
            return fail("menu_failed", "no 'Create \(points) … at Region Borders' item under Mix > Create Track Automation: " + menuItems(menu).map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }.joined(separator: " | "))
        }
        guard (attr(item, kAXEnabledAttribute) as? Bool) != false else { return fail("menu_failed", "'\(str(item, kAXTitleAttribute))' is disabled (no region selected?)") }
        guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { return fail("menu_failed", "the item could not be pressed") }
        try? await Task.sleep(for: .milliseconds(400))
        var o: [String: Any] = ["tool": toolName, "command": "automation_points", "regions": names, "pressed": "Mix > Create Track Automation > " + str(item, kAXTitleAttribute)]
        if let alert = alertWindow(app) { o["dialog"] = describeDialog(alert) }
        // Les points d'automation ne sont pas lisibles par l'Accessibilité : la commande est envoyée, pas relue.
        o["verified"] = false
        o["note"] = "command SENT on the selected regions; automation points are not readable through Accessibility: show the automation (Mix > Show Automation) and look, or undo {activate: true} to read 'Undo Create Automation…'"
        return ok(o)
    }

    // MARK: - export_tracks : toutes les pistes en fichiers audio

    /// `File > Export > All Tracks as Audio Files…` ouvre un panneau de choix de DOSSIER (id « open-panel », vue en colonnes) avec
    /// les options d'export (mesuré le 11/11/2026). Le dossier se choisit sans frappe comme pour `import_audio` : emplacement de la
    /// barre latérale, puis élément de la colonne. Les fichiers sont écrits dans un dossier de dépôt neuf sur le Bureau, puis
    /// déplacés un à un vers le dossier demandé (jamais d'écrasement).
    static func exportTracksCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let box = PanelBox()
        let result = await exportTracksCore(app: app, main: main, params: params, box: box)
        await reshowPanel(box.hidden, main: main)
        return result
    }

    /// `export_tracks {dry_run: true}` : le plan de l'export. Logic nomme chaque fichier d'après sa piste ; on dit donc quels
    /// noms sortiraient, lesquels existent déjà dans le dossier (ils ne seraient pas écrasés : l'export les signalerait), et
    /// ce qui rendrait des fichiers muets ou trompeurs (solo, mute, pistes vides, lecture en cours, dialogue ouvert).
    static func exportTracksPlan(app: AXUIElement, main: AXUIElement, params: [String: Value], destination: URL, timeout: Double) -> CallTool.Result {
        let fm = FileManager.default
        var warnings: [String] = []
        var blockers: [String] = []
        if let dialog = alertWindow(app) ?? sheets(app).last ?? windows(app).first(where: { isDialogLike($0) }) {
            let said = (describeDialog(dialog)["texts"] as? [String])?.first ?? ""
            blockers.append("a Logic dialog is open" + (said.isEmpty ? "" : " ('\(said.prefix(120))')") + ": answer it first (dialog {})")
        }
        if isRecording(main) == true { blockers.append("Logic is recording") } else if isPlaying(main) == true { warnings.append("Logic is playing: stop first (transport {action: 'stop'})") }
        let headers = Logic.trackHeaders(main)
        let seen = Logic.regions(main)
        let rows = headers.map { trackRow($0, regions: seen.regions) }
        if rows.isEmpty { blockers.append("no track is shown in the track list") }
        let fileType = stringParam(params, "file_type").uppercased()
        let ext: String? = fileType.isEmpty ? nil : (fileType.hasPrefix("AIF") ? "aif" : (fileType.hasPrefix("WAV") ? "wav" : (fileType.hasPrefix("CAF") ? "caf" : nil)))
        let existing = ((try? fm.contentsOfDirectory(atPath: destination.path)) ?? []).filter { !$0.hasPrefix(".") }
        let audioExtensions: Set<String> = ["wav", "aif", "aiff", "caf", "mp3", "m4a"]
        var nameCount: [String: Int] = [:]
        for row in rows { nameCount[row["name"] as? String ?? "", default: 0] += 1 }
        var planned: [[String: Any]] = []
        for row in rows {
            let name = row["name"] as? String ?? ""
            var item: [String: Any] = ["index": row["index"] ?? -1, "track": name, "file": ext.map { "\(name).\($0)" } ?? "\(name).<extension of the panel's File Type>"]
            let regions = (row["regions"] as? [[String: Any]])?.count ?? 0
            item["regions_visible"] = regions
            if (row["mute"] as? Bool) == true { item["muted"] = true }
            if (row["solo"] as? Bool) == true { item["solo"] = true }
            if (nameCount[name] ?? 0) > 1 { item["name_shared_with_other_tracks"] = true }
            // Un fichier du même nom déjà présent dans le dossier (même extension si elle est connue, sinon toute extension audio).
            let clashes = existing.filter { file in
                let url = URL(fileURLWithPath: file)
                guard url.deletingPathExtension().lastPathComponent == name else { return false }
                return ext.map { url.pathExtension.lowercased() == $0 } ?? audioExtensions.contains(url.pathExtension.lowercased())
            }
            if !clashes.isEmpty { item["already_in_folder"] = clashes }
            planned.append(item)
        }
        let soloed = rows.filter { ($0["solo"] as? Bool) == true }.count
        let muted = rows.filter { ($0["mute"] as? Bool) == true }.count
        let empty = planned.filter { ($0["regions_visible"] as? Int) == 0 }.count
        let clashing = planned.filter { $0["already_in_folder"] != nil }.count
        let shared = nameCount.filter { $0.value > 1 }.keys.sorted()
        if soloed > 0 { warnings.append("\(plural(soloed, "track")) soloed: check what the others render (project_cleanup clear_solo)") }
        if muted > 0 { warnings.append("\(plural(muted, "track")) muted: Logic may leave them out or render silence") }
        if empty > 0 { warnings.append("\(plural(empty, "track")) without a visible region: silent files, or none") }
        if !shared.isEmpty { warnings.append("several tracks share a name (\(shared.joined(separator: ", "))): they give ONE file between them. Rename them first (project_cleanup rename_duplicates_…)") }
        if clashing > 0 { warnings.append("\(plural(clashing, "file")) of the same name already in the folder: they are never overwritten; the new ones would be reported as left in the staging folder") }
        if seen.laneCount < seen.trackCount { warnings.append("only \(seen.laneCount) of \(seen.trackCount) lanes are visible: regions of the hidden lanes were not counted") }
        var isDir: ObjCBool = false
        let folderExists = fm.fileExists(atPath: destination.path, isDirectory: &isDir)
        var settings: [String: Any] = [:]
        for key in ["file_type", "bit_depth", "range", "normalize"] where !stringParam(params, key).isEmpty { settings[key] = stringParam(params, key) }
        for key in ["bypass_effects", "tail", "automation"] { if let v = boolParamOrNil(params, key) { settings[key] = v } }
        return ok([
            "tool": toolName, "command": "export_tracks", "dry_run": true, "folder": destination.path, "folder_exists": folderExists,
            "would_create_folder": !folderExists, "timeout_s": timeout, "requested_settings": settings,
            "settings_note": "options you do not give keep the value the export panel shows (it remembers the last export); they are read back in the real run",
            "tracks": planned, "count": planned.count, "warnings": warnings, "blockers": blockers, "ready": blockers.isEmpty,
            "note": "nothing was opened, written or changed. Run it for real with the same parameters and confirmed: true instead of dry_run",
        ])
    }

    static func exportTracksCore(app: AXUIElement, main: AXUIElement, params: [String: Value], box: PanelBox) async -> CallTool.Result {
        let usage = "export_tracks requires folder (absolute destination folder; created if its parent exists; existing files are never overwritten), optional file_type ('AIFF' | 'WAVE'…), bit_depth ('16-bit' | '24-bit'…), range (exact title of the Range pop-up), normalize ('Off' | 'Overload Protection Only' | 'On'), bypass_effects, automation (Include Volume/Pan Automation), tail (true | false), timeout_s (default 1200); confirmed: true. One file per track, named after the track."
        let given = stringParam(params, "folder", "path")
        let raw = (given as NSString).expandingTildeInPath
        guard raw.hasPrefix("/") else { return fail("invalid_params", usage) }
        let destination = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: destination.path, isDirectory: &isDir) {
            guard isDir.boolValue, fm.isWritableFile(atPath: destination.path) else { return fail("invalid_params", "folder exists but is not a writable folder: \(destination.path)") }
        } else {
            let parent = destination.deletingLastPathComponent().path
            guard fm.fileExists(atPath: parent, isDirectory: &isDir), isDir.boolValue, fm.isWritableFile(atPath: parent) else {
                return fail("invalid_params", "neither the folder nor its parent exists (or the parent is not writable): \(destination.path)")
            }
        }
        var timeout = 1200.0
        if params["timeout_s"] != nil {
            guard let t = doubleParamOrNil(params, "timeout_s"), (10...7200).contains(t) else { return fail("invalid_params", "timeout_s must be between 10 and 7200") }
            timeout = t
        }
        // Essai à blanc : ce qui serait exporté, où, et ce qui gênerait, sans ouvrir le panneau ni rien écrire.
        if boolParamOrNil(params, "dry_run") == true {
            return exportTracksPlan(app: app, main: main, params: params, destination: destination, timeout: timeout)
        }
        guard isConfirmed(params) else { return fail("confirmation_required", "export_tracks renders every track to an audio file: call again with confirmed: true") }

        let desktop = Places.desktop
        let stageName = Places.stagingName("export")
        let stage = URL(fileURLWithPath: desktop).appendingPathComponent(stageName, isDirectory: true)
        guard !fm.fileExists(atPath: stage.path) else { return fail("file_exists", "the staging folder \(stage.path) already exists: try again") }
        do { try fm.createDirectory(at: stage, withIntermediateDirectories: false) } catch {
            return fail("staging_failed", "the staging folder could not be created on the Desktop: \(error.localizedDescription)")
        }
        // Tout ce que le dossier contient compte, fichiers cachés compris (une piste nommée « .Intro » donne « .Intro.wav »).
        // Seul le fichier de vue du Finder est ignoré.
        func staged() -> [String] { ((try? fm.contentsOfDirectory(atPath: stage.path)) ?? []).filter { $0 != ".DS_Store" }.sorted() }
        /// `rmdir` refuse un dossier non vide : rien de ce que Logic a écrit ne peut être effacé ici (revue du 11/11/2026).
        func dropStageIfEmpty() {
            guard staged().isEmpty else { return }
            _ = unlink(stage.path + "/.DS_Store")
            _ = rmdir(stage.path)
        }
        let desktopBefore = Set((try? fm.contentsOfDirectory(atPath: desktop)) ?? [])
        /// Fichiers apparus à la racine du Bureau depuis le début (si Logic n'a pas pris le dossier choisi) : signalés, pas déplacés.
        func strays() -> [String] {
            Set((try? fm.contentsOfDirectory(atPath: desktop)) ?? []).subtracting(desktopBefore).filter { $0 != stageName && $0 != ".DS_Store" }.sorted()
        }
        /// Une feuille d'alerte attachée au panneau : décrite, jamais répondue (son bouton Cancel ne doit pas être pressé).
        func sheetOn(_ p: AXUIElement) -> AXUIElement? { children(p).first { str($0, kAXRoleAttribute) == "AXSheet" } }

        func exportPanel() -> AXUIElement? {
            windows(app).first { w in
                str(w, "AXIdentifier") == "open-panel"
                    && descendants(w, maxDepth: 4, { str($0, "AXIdentifier") == "OKButton" && str($0, kAXTitleAttribute) == "Export" }).first != nil
            }
        }
        // L'état « grisé » lu menu fermé n'est pas fiable, et l'article n'est actif que si la zone Tracks a le focus clavier
        // (mesuré le 11/11/2026) : on presse, et si le panneau ne vient pas on rend le focus à la zone Tracks puis on réessaie.
        let opened = await openDialogByMenu(app: app, main: main, path: ["File", "Export", "All Tracks as Audio Files…"], appears: exportPanel)
        box.hidden = opened.hidden
        if let why = opened.why { dropStageIfEmpty(); return fail("menu_failed", why) }
        guard let panel = opened.dialog else {
            dropStageIfEmpty()
            if let alert = alertWindow(app) { return unverified(describeDialog(alert).merging(["tool": toolName, "command": "export_tracks", "error": "logic_dialog_open"]) { $1 }) }
            return fail("panel_not_found", "the export panel did not appear within 5 s (look at the screen)")
        }
        func cancel(_ code: String, _ hint: String) async -> CallTool.Result {
            for _ in 0..<3 {
                guard let p = exportPanel() else { break }
                if let sheet = sheetOn(p) {
                    return unverified(describeDialog(sheet).merging(["tool": toolName, "command": "export_tracks", "error": "logic_dialog_open", "staged_folder": stage.path,
                                                                     "hint": hint + ". Logic shows a question on the export panel: read it and answer with `dialog` (never answered automatically); the panel is still open."]) { $1 })
                }
                if let b = children(p).flatMap({ [$0] + children($0) }).first(where: { str($0, "AXIdentifier") == "CancelButton" }) { press(b) } else { _ = pressNamedButton(in: p, ["Cancel"]) }
                try? await Task.sleep(for: .milliseconds(450))
            }
            dropStageIfEmpty()
            return fail(code, hint + ". The export panel was cancelled: nothing exported.")
        }
        // 1. Dossier de dépôt : Bureau dans la barre latérale, puis le dossier neuf dans la première colonne.
        guard let root = sidebarRoot(panel, for: stage.path), root.path == desktop else { return await cancel("no_sidebar_root", "the export panel has no 'Desktop' place in its sidebar") }
        AXUIElementSetAttributeValue(root.row, "AXSelected" as CFString, kCFBooleanTrue)
        // Vue Colonnes pour lire la première colonne (en vue Liste elle n'existe pas, mesuré le 11/11/2026), vue remise ensuite.
        let previousExportView = await setPanelView(panel, app: app, to: "Columns")
        guard let hit = await waitColumnItem(panel, column: 0, filename: stageName) else {
            return await cancel("item_not_found", "the staging folder did not appear in the first column of the panel (column view expected)")
        }
        AXUIElementSetAttributeValue(hit.list, "AXSelectedChildren" as CFString, [hit.group] as CFArray)
        var chosen = false
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(150))
            if selectedFilename(panel, column: 0) == norm(stageName) { chosen = true; break }
        }
        guard chosen else { return await cancel("folder_not_selected", "the staging folder did not read back as selected in the panel") }
        if let previousExportView { await setPanelView(panel, app: app, to: previousExportView) }
        // 2. Options, par leur libellé.
        var settings: [String: Any] = [:]
        func control(_ label: String, kind: String) -> AXUIElement? {
            dialogControls(panel).first { $0.kind == kind && canon($0.label) == canon(label) }?.element
        }
        for (key, label) in [("file_type", "File Type"), ("bit_depth", "Bit Depth"), ("range", "Range"), ("normalize", "Normalize")] {
            let wanted = stringParam(params, key)
            guard !wanted.isEmpty else { continue }
            guard let popup = control(label, kind: "popup") else { return await cancel("control_not_found", "the '\(label)' pop-up was not found in the export panel") }
            if let why = await choosePopup(popup, option: wanted, app: app) { return await cancel("option_not_written", "\(label): \(why)") }
        }
        for label in ["File Type", "Bit Depth", "Range", "Normalize"] {
            if let popup = control(label, kind: "popup") { settings[label] = str(popup, kAXValueAttribute) }
        }
        // « Add resulting files to Project Browser » ferait référencer au projet des fichiers ensuite déplacés : toujours décochée.
        var boxes: [(String, Bool)] = [("Add resulting files to Project Browser", false)]
        for (key, title) in [("bypass_effects", "Bypass Effect Plug-ins"), ("tail", "Include Audio Tail"), ("automation", "Include Volume/Pan Automation")] {
            if let wanted = boolParamOrNil(params, key) { boxes.append((title, wanted)) }
        }
        for (title, wanted) in boxes {
            guard let box = descendants(panel, maxDepth: 5, { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXTitleAttribute) == title }).first else {
                return await cancel("option_not_found", "the '\(title)' checkbox was not found in the export panel")
            }
            guard await setCheckbox(box, wanted) else { return await cancel("option_not_written", "the '\(title)' checkbox did not read back as requested") }
            settings[title] = str(box, kAXValueAttribute) == "1"
        }
        // 3. Export, puis attente : le panneau se ferme, les fichiers apparaissent, leur nombre et leur taille se stabilisent.
        guard selectedFilename(panel, column: 0) == norm(stageName),
              let go = descendants(panel, maxDepth: 4, { str($0, "AXIdentifier") == "OKButton" }).first, (attr(go, kAXEnabledAttribute) as? Bool) != false else {
            return await cancel("control_not_found", "the Export button is not available, or the staging folder is no longer selected")
        }
        press(go)
        var o: [String: Any] = ["tool": toolName, "command": "export_tracks", "settings": settings]
        if let hidden = opened.hidden { o["note"] = "the \(hidden) panel was hidden during the command to give the Tracks area the keyboard focus, and is shown again at the end" }
        var panelClosed = false
        for _ in 0..<40 { try? await Task.sleep(for: .milliseconds(150)); if exportPanel() == nil { panelClosed = true; break } }
        if !panelClosed {
            var hint = "the export panel did not close after Export: it was cancelled"
            if let still = exportPanel() {
                if let sheet = sheetOn(still) {
                    o["dialog"] = describeDialog(sheet)
                    hint = "Logic shows a question on the export panel after Export: read it and answer with `dialog` (never answered automatically); the panel is still open"
                } else {
                    o["dialog"] = describeDialog(still)
                    if let b = children(still).flatMap({ [$0] + children($0) }).first(where: { str($0, "AXIdentifier") == "CancelButton" }) { press(b) }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
            let left = staged()
            dropStageIfEmpty()
            return unverified(o.merging(["error": "panel_still_open", "staged_folder": stage.path, "staged_files": left, "new_on_desktop": strays(), "hint": hint]) { $1 })
        }
        func sizes() -> Int64 { staged().reduce(Int64(0)) { $0 + (((try? fm.attributesOfItem(atPath: stage.path + "/" + $1))?[.size] as? NSNumber)?.int64Value ?? 0) } }
        let startTime = Date()
        var lastCount = -1, stableSince: Date? = nil, done = false
        var lastBytes: Int64 = -1
        while Date().timeIntervalSince(startTime) < timeout {
            try? await Task.sleep(for: .milliseconds(700))
            if Task.isCancelled { break }
            if let alert = alertWindow(app) {
                o["dialog"] = describeDialog(alert)
                return unverified(o.merging(["error": "logic_dialog_open", "staged_folder": stage.path, "staged_files": staged(), "new_on_desktop": strays(),
                                             "hint": "Logic asks a question during the export: read it and answer with `dialog` (never answered automatically). Files already written are in staged_folder."]) { $1 })
            }
            let count = staged().count, bytes = sizes()
            // « Occupé » = une fenêtre de rendu ou une question de Logic. Une fenêtre de plug-in restée ouverte (AXDialog aussi)
            // ne compte pas, ni une palette d'outils : elles bloquaient l'attente jusqu'au délai (relecture du 11/11/2026).
            let busy = windows(app).contains { str($0, kAXSubroleAttribute) == "AXSystemDialog" || (str($0, kAXSubroleAttribute) == "AXDialog" && !isPluginWindow($0) && isDialogLike($0)) } || !sheets(app).isEmpty
            if count > 0, count == lastCount, bytes == lastBytes, !busy {
                if stableSince == nil { stableSince = Date() }
                if let since = stableSince, Date().timeIntervalSince(since) >= 5 { done = true; break }   // 5 s sans nouveau fichier ni octet
            } else { stableSince = nil }
            lastCount = count; lastBytes = bytes
        }
        o["seconds"] = (Date().timeIntervalSince(startTime) * 10).rounded() / 10
        if !strays().isEmpty { o["new_on_desktop"] = strays() }
        guard done else {
            return unverified(o.merging(["staged_folder": stage.path, "staged_files": staged(),
                                         "hint": (Task.isCancelled ? "the call was cancelled" : "no stable set of files within \(Int(timeout)) s") + ": look at the screen; nothing was moved"]) { $1 })
        }
        // 4. Déplacement vers le dossier demandé, fichier par fichier, sans jamais écraser.
        if !fm.fileExists(atPath: destination.path) {
            do { try fm.createDirectory(at: destination, withIntermediateDirectories: false) } catch {
                return unverified(o.merging(["staged_folder": stage.path, "staged_files": staged(), "hint": "the destination folder could not be created: \(error.localizedDescription)"]) { $1 })
            }
        }
        var moved: [[String: Any]] = [], kept: [String] = []
        for name in staged() {
            let from = stage.appendingPathComponent(name), to = destination.appendingPathComponent(name)
            let bytes = ((try? fm.attributesOfItem(atPath: from.path))?[.size] as? NSNumber)?.int64Value ?? 0
            if fm.fileExists(atPath: to.path) { kept.append(name); continue }
            do { try fm.moveItem(at: from, to: to); moved.append(["name": name, "bytes": bytes]) } catch { kept.append(name) }
        }
        dropStageIfEmpty()
        o["folder"] = destination.path
        o["files"] = moved
        o["count"] = moved.count
        if !kept.isEmpty {
            return unverified(o.merging(["staged_folder": stage.path, "not_moved": kept,
                                         "hint": "\(kept.count) file(s) were NOT moved because a file of the same name already exists in the destination (never overwritten): they stay in staged_folder"]) { $1 })
        }
        return ok(o)
    }

    // MARK: - session_player : l'éditeur du batteur, du bassiste ou du clavier virtuel

    /// L'éditeur est le groupe « Session Player » de la fenêtre principale (volet Editors), visible quand une région de Session
    /// Player est sélectionnée. Mesuré le 11/11/2026 : ses curseurs (Complexity, Intensity, Fill Amount, Fill Complexity, Swing…)
    /// acceptent une écriture DIRECTE de leur valeur ; « Swing Type » bascule à chaque pression ; « Regenerate » rejoue la partie.
    static func sessionPlayerEditor(_ main: AXUIElement) -> AXUIElement? {
        collectLimited(main, maxDepth: 12) { str($0, kAXRoleAttribute) == "AXGroup" && str($0, kAXDescriptionAttribute) == "Session Player" }.first
    }

    /// Ce que la commande a changé au bas de la fenêtre pour montrer l'éditeur, afin de le remettre en partant.
    final class BottomPanelMemo: @unchecked Sendable { var editorsShownByUs = false; var mixerWasShown = false }

    static func sessionPlayerCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let memo = BottomPanelMemo()
        let result = await sessionPlayerCore(app: app, main: main, params: params, memo: memo)
        // L'éditeur du Session Player vit dans le volet Editors, qui partage le bas de la fenêtre avec le Mixer. Si nous
        // l'avons affiché nous-mêmes, on remet le bas de la fenêtre comme on l'a trouvé (sauf `keep_editor: true`).
        if memo.editorsShownByUs, boolParamOrNil(params, "keep_editor") != true {
            let name = memo.mixerWasShown ? "Mixer" : "Editors"
            if let box = controlBar(main, name, roles: ["AXCheckBox"]) {
                let shown = (attr(box, kAXValueAttribute) as? Int) == 1
                if memo.mixerWasShown ? !shown : shown { press(box); try? await Task.sleep(for: .milliseconds(300)) }
            }
        }
        return result
    }

    static func sessionPlayerCore(app: AXUIElement, main: AXUIElement, params: [String: Value], memo: BottomPanelMemo) async -> CallTool.Result {
        let regionName = stringParam(params, "region")
        let param = stringParam(params, "param", "name")
        let swingType = stringParam(params, "swing_type")
        let view = stringParam(params, "view")
        let regenerate = boolParamOrNil(params, "regenerate") ?? false
        let toggleName = stringParam(params, "toggle")
        let writes = !param.isEmpty || !swingType.isEmpty || !view.isEmpty || regenerate || !toggleName.isEmpty
        if writes, !isConfirmed(params) { return fail("confirmation_required", "session_player changes the performance of the Session Player region: call again with confirmed: true") }
        var o: [String: Any] = ["tool": toolName, "command": "session_player"]
        if !regionName.isEmpty {
            var p: [String: Value] = ["region": .string(regionName)]
            if let i = params["index"] { p["index"] = i } else {
                // La région d'un Session Player figure DEUX fois dans la fenêtre quand son éditeur est ouvert : dans la zone Tracks
                // et dans l'éditeur (mesuré le 11/11/2026). Sans index, on prend celle de la zone Tracks si elle est seule.
                let matches = allRegions(main).filter { regionBaseName($0) == regionName || str($0, kAXDescriptionAttribute) == regionName }
                func inTracksArea(_ e: AXUIElement) -> Bool {   // région → piste → groupe « Tracks contents »
                    var cur: AXUIElement? = e
                    for _ in 0..<6 {
                        guard let c = cur else { return false }
                        if str(c, kAXDescriptionAttribute) == "Tracks contents" { return true }
                        cur = parent(c)
                    }
                    return false
                }
                let inTracks = matches.enumerated().filter { inTracksArea($0.element) }
                if matches.count > 1, inTracks.count == 1 { p["index"] = .int(inTracks[0].offset) }
            }
            let selected = await selectCommand(app: app, main: main, params: p)
            try? await Task.sleep(for: .milliseconds(400))
            // La même région est lue deux fois (zone Tracks et éditeur) : la relecture de `select` peut donc se dire fausse.
            // Ce qui fait foi ici : l'éditeur montre bien cette région (contrôlé plus bas). Un nom introuvable reste une erreur.
            if selected.isError == true, ["region_not_found", "region_ambiguous", "invalid_params"].contains(refusalInfo(selected).code) { return selected }
        }
        var editor = sessionPlayerEditor(main)
        if editor == nil, let box = controlBar(main, "Editors", roles: ["AXCheckBox"]), (attr(box, kAXValueAttribute) as? Int) != 1 {
            memo.mixerWasShown = controlBar(main, "Mixer", roles: ["AXCheckBox"]).map { (attr($0, kAXValueAttribute) as? Int) == 1 } ?? false
            memo.editorsShownByUs = true
            press(box)
            for _ in 0..<15 { try? await Task.sleep(for: .milliseconds(100)); if let e = sessionPlayerEditor(main) { editor = e; break } }
            o["note"] = "the Editors panel was shown for this command and the bottom of the window is put back as it was afterwards (keep_editor: true leaves the editor shown)"
        }
        guard let ed = editor else {
            return fail("editor_not_found", "the Session Player editor is not shown: give region: '<exact name of a Session Player region>' (it is selected, and the Editors panel shows its editor), or select such a region first")
        }
        func all(_ role: String) -> [AXUIElement] { descendants(ed, maxDepth: 9, { str($0, kAXRoleAttribute) == role && !str($0, kAXDescriptionAttribute).isEmpty }) }
        func sliders() -> [AXUIElement] { all("AXSlider").filter { !["Horizontal Zoom", "Vertical Zoom"].contains(str($0, kAXDescriptionAttribute)) } }
        func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        func snapshot() -> [String: Any] {
            var s: [String: Any] = [:]
            s["regions"] = descendants(ed, maxDepth: 8, { str($0, kAXRoleAttribute) == "AXLayoutItem" && str($0, kAXDescriptionAttribute) != "cycle region" }).map { str($0, kAXDescriptionAttribute) }
            s["sliders"] = sliders().map { e -> [String: Any] in
                ["param": str(e, kAXDescriptionAttribute), "value": round1(num(e, kAXValueAttribute) ?? .nan),
                 "min": num(e, kAXMinValueAttribute) ?? NSNull() as Any, "max": num(e, kAXMaxValueAttribute) ?? NSNull() as Any]
            }
            s["buttons"] = all("AXButton").filter { !str($0, kAXValueAttribute).isEmpty }.map { ["name": str($0, kAXDescriptionAttribute), "value": str($0, kAXValueAttribute)] }
            s["toggles"] = all("AXCheckBox").filter { str($0, kAXDescriptionAttribute) != "Horizontal Auto Zoom" }.map { ["name": str($0, kAXDescriptionAttribute), "on": str($0, kAXValueAttribute) == "1"] }
            s["view"] = all("AXRadioButton").first { str($0, kAXValueAttribute) == "1" }.map { str($0, kAXDescriptionAttribute) } ?? ""
            return s
        }
        if !regionName.isEmpty {
            let shown = (snapshot()["regions"] as? [String]) ?? []
            guard shown.contains(where: { $0 == regionName || $0.hasPrefix(regionName + ",") }) else {
                return fail("editor_shows_another_region", "the Session Player editor shows \(shown), not '\(regionName)': nothing written. Is it a Session Player region?")
            }
        }
        guard writes else { return ok(o.merging(snapshot()) { $1 }) }
        // Tout ce qui se contrôle sans écrire est contrôlé AVANT la première écriture (revue du 11/11/2026).
        var target = 0.0
        if !param.isEmpty {
            guard let v = doubleParamOrNil(params, "value") else { return fail("invalid_params", "param needs value (a number; see session_player {} for each slider's min and max)") }
            target = v
        }
        var toggleOn = false
        if !toggleName.isEmpty {
            guard let on = boolParamOrNil(params, "on") else { return fail("invalid_params", "toggle needs on: true | false") }
            toggleOn = on
        }
        if !view.isEmpty, !all("AXRadioButton").contains(where: { canon(str($0, kAXDescriptionAttribute)) == canon(view) }) {
            return fail("invalid_params", "view must be one of: " + all("AXRadioButton").map { str($0, kAXDescriptionAttribute) }.joined(separator: " | "))
        }
        var done: [String] = []
        var problems: [String] = []
        /// Avant toute écriture, un contrôle manquant est un refus net ; après, c'est un problème noté dans une réponse « non vérifiée ».
        func missing(_ code: String, _ message: String) -> CallTool.Result? {
            if done.isEmpty { return fail(code, message) }
            problems.append(message)
            return nil
        }
        if !view.isEmpty, let radio = all("AXRadioButton").first(where: { canon(str($0, kAXDescriptionAttribute)) == canon(view) }) {
            if str(radio, kAXValueAttribute) != "1" { press(radio); try? await Task.sleep(for: .milliseconds(500)) }
            if all("AXRadioButton").first(where: { str($0, kAXValueAttribute) == "1" }).map({ canon(str($0, kAXDescriptionAttribute)) }) == canon(view) { done.append("view") } else { problems.append("the editor view did not read back as '\(view)'") }
        }
        if !param.isEmpty {
            if let slider = sliders().first(where: { canon(str($0, kAXDescriptionAttribute)) == canon(param) }),
               let lo = num(slider, kAXMinValueAttribute), let hi = num(slider, kAXMaxValueAttribute), target >= lo, target <= hi {
                let label = str(slider, kAXDescriptionAttribute)
                o["param"] = label
                o["before"] = round1(num(slider, kAXValueAttribute) ?? .nan)
                AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, NSNumber(value: target))
                try? await Task.sleep(for: .milliseconds(400))
                let after = sliders().first(where: { str($0, kAXDescriptionAttribute) == label }).flatMap { num($0, kAXValueAttribute) } ?? .nan
                o["after"] = round1(after)
                // Tolérance proportionnelle à la plage du curseur (0,6 pour une plage de 100).
                if abs(after - target) <= max(0.0001, (hi - lo) * 0.006) { done.append("param") } else { problems.append("the slider read back \(round1(after)) instead of \(target)") }
            } else if let refusal = missing("param_not_found", "no slider named '\(param)' accepts \(target) in this view. Sliders: " + sliders().map { "\(str($0, kAXDescriptionAttribute)) [\(num($0, kAXMinValueAttribute) ?? 0)…\(num($0, kAXMaxValueAttribute) ?? 0)]" }.joined(separator: ", ") + " (other views: view: 'Details' | 'Manual')") {
                return refusal
            }
        }
        if !swingType.isEmpty {
            func button() -> AXUIElement? { all("AXButton").first { str($0, kAXDescriptionAttribute) == "Swing Type" } }
            if let first = button() {
                // Le bouton bascule à chaque pression : on s'arrête quand la valeur voulue apparaît, ou quand on est revenu à la
                // valeur de départ (tour complet : la valeur demandée n'existe pas, rien n'a changé).
                let initial = str(first, kAXValueAttribute)
                var seen = [initial]
                while canon(seen.last ?? "") != canon(swingType), seen.count <= 8 {
                    guard let b = button() else { break }
                    press(b)
                    try? await Task.sleep(for: .milliseconds(350))
                    let now = button().map { str($0, kAXValueAttribute) } ?? ""
                    seen.append(now)
                    if now == initial { break }
                }
                o["swing_type"] = seen.last ?? ""
                if canon(seen.last ?? "") == canon(swingType) { done.append("swing_type") }
                else { problems.append("Swing Type has no value '\(swingType)' (values seen: \(Array(Set(seen)).sorted().joined(separator: " | "))); it reads '\(seen.last ?? "")'") }
            } else if let refusal = missing("control_not_found", "no 'Swing Type' button in this view of the Session Player editor") {
                return refusal
            }
        }
        if !toggleName.isEmpty {
            // Cases de l'éditeur : pièces du kit (Kick, Snare, Hi-Hat closed…), verrous (Fill Amount lock, Swing lock).
            func checkbox() -> AXUIElement? { all("AXCheckBox").first { canon(str($0, kAXDescriptionAttribute)) == canon(toggleName) } }
            if let b = checkbox() {
                if (str(b, kAXValueAttribute) == "1") != toggleOn { press(b); try? await Task.sleep(for: .milliseconds(400)) }
                if checkbox().map({ (str($0, kAXValueAttribute) == "1") == toggleOn }) == true { done.append("toggle") } else { problems.append("'\(toggleName)' did not read back as \(toggleOn ? "on" : "off")") }
            } else if let refusal = missing("param_not_found", "no checkbox named '\(toggleName)' in this view. Checkboxes: " + all("AXCheckBox").map { str($0, kAXDescriptionAttribute) }.joined(separator: ", ")) {
                return refusal
            }
        }
        if regenerate {
            if let b = all("AXButton").first(where: { str($0, kAXDescriptionAttribute) == "Regenerate" }) {
                press(b)
                try? await Task.sleep(for: .milliseconds(500))
                done.append("regenerate")
                // Pressé, mais la nouvelle partie n'est pas lisible par l'Accessibilité : jamais annoncé « vérifié ».
                o["verified"] = false
                o["note_regenerate"] = "Regenerate pressed: the new performance cannot be read back through Accessibility, listen to it"
            } else if let refusal = missing("control_not_found", "no 'Regenerate' button in this view of the Session Player editor") {
                return refusal
            }
        }
        o["done"] = done
        o.merge(snapshot()) { a, _ in a }
        return problems.isEmpty ? ok(o) : unverified(o.merging(["hint": problems.joined(separator: " ; ")]) { $1 })
    }

    // MARK: - find (lecture seule) : chercher une commande dans l'inventaire des menus et des raccourcis

    struct CommandEntry { let place: String; let path: String; let shortcut: String }

    nonisolated(unsafe) static var commandIndexCache: [CommandEntry]? = nil

    static func commandIndexPath() -> String {
        Places.menusIndex
    }

    static func commandIndex() -> [CommandEntry] {
        if let cached = commandIndexCache { return cached }
        guard let data = FileManager.default.contents(atPath: commandIndexPath()),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        let entries = rows.map(commandEntry)
        commandIndexCache = entries
        return entries
    }

    /// Une ligne de l'inventaire. L'inventaire livré avec le dépôt écrit ses clés en anglais (path, place, shortcut) ; celui de
    /// l'atelier garde les siennes (chemin, lieu, raccourci). Les deux sont lus.
    static func commandEntry(_ row: [String: Any]) -> CommandEntry {
        func text(_ keys: String...) -> String { keys.lazy.compactMap { row[$0] as? String }.first ?? "" }
        return CommandEntry(place: text("place", "lieu"), path: text("path", "chemin"), shortcut: text("shortcut", "raccourci"))
    }

    static func findCommand(params: [String: Value]) -> CallTool.Result {
        let query = stringParam(params, "query", "q")
        let words = query.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else {
            return fail("invalid_params", "find requires query: words that must ALL appear in the command name or its place (e.g. 'bounce place', 'marker create'); optional kind: menu | key_command, limit (default 25, max 80). Read-only: searches the inventory of 10,636 Logic commands (menus, right-clicks, key commands).")
        }
        let kind = stringParam(params, "kind").lowercased()
        let limit = min(80, max(1, intParamOrNil(params, "limit") ?? 25))
        let index = commandIndex()
        guard !index.isEmpty else { return fail("index_not_found", "the command inventory was not found at \(commandIndexPath())") }
        // Les correspondances dans le NOM passent avant celles qui ne viennent que du lieu ; on coupe APRÈS ce tri.
        var inName: [CommandEntry] = [], inPlace: [CommandEntry] = []
        for e in index {
            let isKey = e.place.hasPrefix("Key Commands")
            if kind == "menu", isKey { continue }
            if kind == "key_command", !isKey { continue }
            let name = e.path.lowercased()
            if words.allSatisfy({ name.contains($0) }) { inName.append(e) }
            else if words.allSatisfy({ (name + " " + e.place.lowercased()).contains($0) }) { inPlace.append(e) }
        }
        let total = inName.count + inPlace.count
        let hits = Array((inName + inPlace).prefix(limit))
        return ok(["tool": toolName, "command": "find", "query": query, "total": total, "inventory_entries": index.count,
                   "results": hits.map { ["where": $0.place, "path": $0.path, "shortcut": $0.shortcut] },
                   "note": "menu-bar paths go to `menu`, local menus to `local_menu`, right-click menus to `context_menu`; a Key Commands entry with a shortcut can be sent with `key_command`"])
    }

    // MARK: - key_command : un raccourci envoyé au SEUL processus Logic

    /// Touches nommées de la fenêtre Key Commands → code de touche.
    static let namedKeys: [String: CGKeyCode] = [
        "˽": 49, "↩": 36, "⌅": 76, "⌫": 51, "⌦": 117, "⇥": 48, "←": 123, "→": 124, "↓": 125, "↑": 126,
        "⇞": 116, "⇟": 121, "⤒": 115, "⤓": 119, "⎋": 53,
    ]
    /// Pavé numérique : les chiffres affichés tels quels dans la liste sont ceux du pavé (ceux de la rangée du haut
    /// s'affichent avec le caractère du clavier : « & » pour la touche 1 sur un clavier français).
    static let keypadKeys: [String: CGKeyCode] = [
        "0": 82, "1": 83, "2": 84, "3": 85, "4": 86, "5": 87, "6": 88, "7": 89, "8": 91, "9": 92,
        "*": 67, "+": 69, "/": 75, "-": 78, "=": 81,
    ]

    /// Caractère que produit chaque touche du bloc principal, SANS modificateur, avec la disposition de clavier courante.
    static func layoutCharacters() -> [CGKeyCode: String] {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
        let data = unsafeBitCast(raw, to: CFData.self) as Data
        var out: [CGKeyCode: String] = [:]
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            for code in 0..<51 {
                var dead: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &chars)
                if status == noErr, length > 0 { out[CGKeyCode(code)] = String(utf16CodeUnits: chars, count: length) }
            }
        }
        return out
    }

    /// Commandes de Logic que nos PROPRES commandes envoient comme touche, alors que leur nom les ferait refuser à un appel
    /// libre de `key_command` : elles ne font que ce que la commande dédiée annonce, et celle-ci relit le résultat.
    /// L'appelant doit d'abord donner le clavier à la zone Tracks (`focusTracksArea`) : la même touche a un autre sens ailleurs.
    static let internalKeyCommands: Set<String> = ["toggle track record enable", "toggle autopunch mode"]

    static func keyCommandCommand(app: AXUIElement, main: AXUIElement, params: [String: Value], trusted: Bool = false) async -> CallTool.Result {
        let name = stringParam(params, "name")
        let group = stringParam(params, "group")
        guard !name.isEmpty else {
            return fail("invalid_params", "key_command requires name: the exact name of a Logic key command that HAS a shortcut (search with find {query, kind: 'key_command'}), optional group ('Global Commands', 'Main Window Tracks'…) when several share the name; confirmed: true. Logic is brought to the front and the key goes to the Logic process only. LAST RESORT: prefer `menu` when the command has a menu item.")
        }
        let keyCommands = commandIndex().filter { $0.place.hasPrefix("Key Commands") }
        let matches = keyCommands.filter { canon($0.path) == canon(name) && (group.isEmpty || $0.place.localizedCaseInsensitiveContains(group)) }
        guard !matches.isEmpty else { return fail("command_not_found", "no key command named '\(name)'" + (group.isEmpty ? "" : " in group '\(group)'") + ": search with find {query, kind: 'key_command'}") }
        let withKey = matches.filter { !$0.shortcut.isEmpty }
        guard !withKey.isEmpty else { return fail("no_shortcut", "'\(name)' has no key assigned in Logic's key commands: use its menu item instead (find {query}) or assign a key in Logic") }
        guard Set(withKey.map(\.shortcut)).count == 1 else {
            return fail("command_ambiguous", "'\(name)' exists in several groups with different keys: add group. " + withKey.map { "\($0.place.replacingOccurrences(of: "Key Commands / ", with: "")) = \($0.shortcut)" }.joined(separator: " | "))
        }
        let entry = withKey[0]
        func groupName(_ e: CommandEntry) -> String { e.place.replacingOccurrences(of: "Key Commands / ", with: "") }
        // Revue du 10/11/2026 : Logic choisit la commande d'une touche d'après la zone qui a le focus. Le nom demandé ne suffit
        // donc pas : (1) seules les commandes d'AFFICHAGE, de NAVIGATION, de SÉLECTION et de TRANSPORT passent (liste blanche) ;
        // (2) aucun mot d'action dans le nom ; (3) si la MÊME touche désigne, dans un autre groupe, une commande qui ne passerait
        // pas ces deux contrôles, elle n'est pas envoyée ; (4) le groupe « Tool Menu » ne vaut que menu des outils ouvert.
        let allowedStarts = ["show", "hide", "toggle", "open", "zoom", "go to", "scroll", "select", "deselect", "next", "previous", "play",
                             "stop", "pause", "rewind", "forward", "fast", "set locators", "set rounded locators", "move locators", "swap",
                             "catch", "cycle", "page", "unsolo", "solo", "mute"]
        let banned = ["screenset", "quit", "close", "delete", "record", "save", "bounce", "export", "import", "revert", "new ", "print", "purchase",
                      "share", "clear", "remove", "discard", "erase", "reset", "cut", "merge", "trim", "flatten", "replace", "initialize", "power",
                      "capture", "silence", "normalize", "crop", "store", "punch", "paste", "insert", "create", "convert", "split", "join",
                      "quantize", "transpose", "nudge", "repeat", "duplicate", "copy", "rename", "lock", "freeze", "tool"]
        func refusal(_ e: CommandEntry) -> String? {
            let n = e.path.lowercased()
            if trusted, internalKeyCommands.contains(n) { return nil }
            if groupName(e).lowercased().contains("tool menu") || groupName(e).lowercased().contains("step input") { return "its group only applies while its own window is open" }
            if let word = banned.first(where: { n.contains($0) }) { return "its name contains '\(word.trimmingCharacters(in: .whitespaces))'" }
            if case let .forbidden(why) = menuRisk(path: [e.path], origin: .bar) { return why }
            if !allowedStarts.contains(where: { n.hasPrefix($0) }) { return "only display, navigation, selection and transport commands are sent as keys" }
            return nil
        }
        if let why = refusal(entry) {
            return fail("forbidden_item", "'\(entry.path)' is not sent as a key command by this tool (\(why)): use its menu item with `menu`, or the dedicated command")
        }
        let sameKey = keyCommands.filter { $0.shortcut == entry.shortcut && !($0.path == entry.path && $0.place == entry.place) }
        if let twin = sameKey.first(where: { $0.place == entry.place }) {
            return fail("key_ambiguous", "in the same group, '\(twin.path)' shows the same shortcut '\(entry.shortcut)' (two different keys print the same character): the key cannot be told apart, nothing sent")
        }
        // Les groupes « Tool Menu » et « Step Input Keyboard » ne valent que leur fenêtre ouverte (menu des outils, clavier de
        // saisie pas à pas) : leurs touches n'entrent pas en collision avec celles de la fenêtre principale.
        let onlyInOwnWindow = ["tool menu", "step input keyboard"]
        // (Un appel interne de confiance a déjà donné le clavier à la zone Tracks : la touche y a son sens voulu.)
        if !trusted, let risky = sameKey.first(where: { e in !onlyInOwnWindow.contains(where: { groupName(e).lowercased().contains($0) }) && refusal(e) != nil }) {
            return fail("forbidden_item", "the same key '\(entry.shortcut)' also means '\(risky.path)' (\(groupName(risky))) when another area of Logic has the focus: it is not sent. Use the menu item of '\(entry.path)' instead.")
        }
        // Raccourci → modificateurs + touche.
        var flags: CGEventFlags = []
        var key = ""
        for ch in entry.shortcut {
            switch ch {
            case "⌃": flags.insert(.maskControl)
            case "⌥": flags.insert(.maskAlternate)
            case "⇧": flags.insert(.maskShift)
            case "⌘": flags.insert(.maskCommand)
            default: key.append(ch)
            }
        }
        var code: CGKeyCode? = namedKeys[key]
        var source = "named key"
        if code == nil, key.count == 1 {
            // Mesuré le 10/11/2026 (clavier French-PC) : Logic lie ses raccourcis à la POSITION de la touche et affiche le
            // caractère que cette touche produit avec la disposition courante (« ! » = touche « / » américaine, « & » = touche 1).
            let wanted = key.lowercased()
            let candidates = layoutCharacters().filter { $0.value.lowercased() == wanted }.map(\.key).sorted()
            // Un caractère que portent À LA FOIS une touche du bloc principal et le pavé numérique (« - », « = », « * »…) ne dit
            // pas de quelle touche il s'agit : on n'envoie rien (revue du 10/11/2026).
            if candidates.count == 1, keypadKeys[key] != nil {
                return fail("key_ambiguous", "the character '\(key)' is printed both by a main-block key and by the numeric keypad with this keyboard layout: the key cannot be told apart, nothing sent. Use the menu item instead.")
            }
            if candidates.count == 1 { code = candidates[0]; source = "keyboard layout" }
            else if candidates.isEmpty, let pad = keypadKeys[key] { code = pad; source = "numeric keypad" }
        }
        guard let keyCode = code else { return fail("key_not_mapped", "the key '\(key)' of shortcut '\(entry.shortcut)' could not be mapped to a key code with the current keyboard layout: use the menu item instead") }
        var o: [String: Any] = ["tool": toolName, "command": "key_command", "name": entry.path, "group": groupName(entry),
                                "shortcut": entry.shortcut, "key_code": Int(keyCode), "key_source": source]
        if !sameKey.isEmpty { o["same_key_elsewhere"] = sameKey.prefix(8).map { "\($0.path) (\(groupName($0)))" } }
        guard isConfirmed(params) else {
            return ok(o.merging(["verified": false, "hint": "nothing sent: call again with confirmed: true. A key command acts on the area of Logic that has the focus (see same_key_elsewhere)."]) { $1 })
        }
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: Logic is not brought to the front now. Try again in a moment.") }
        var logicPid: pid_t = 0
        guard AXUIElementGetPid(app, &logicPid) == .success else { return fail("logic_not_running", "Logic's process id is not readable") }
        guard inputIdle(0.6) else { return fail("user_busy", "the user is holding a key or moving the mouse: nothing sent") }
        let previousFront = activePid(logicApp: app, logicPid: logicPid)
        defer { giveFrontBack(to: previousFront, logicPid: logicPid) }
        guard await focusLogic(app) else { return fail("focus_failed", "Logic could not be brought to the front") }
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled, logicIsActive(app, pid: logicPid) else { return fail("focus_failed", "Logic is not the active app: nothing sent") }
        let before = windowTitles(app), sheetsBefore = sheets(app).count
        o["focused_window"] = (attr(app, kAXFocusedWindowAttribute).map { str(ax($0), kAXTitleAttribute) }) ?? ""
        // Dernier contrôle juste avant d'envoyer : l'utilisateur n'a rien repris pendant la mise au premier plan.
        guard inputIdle(0.6) else { return fail("user_busy", "the user typed or moved the mouse while Logic came to the front: nothing sent") }
        // Les touches de confiance (armement, Autopunch) n'ont leur sens que dans la zone Tracks : on relit le focus juste avant
        // (relecture du 11/11/2026 : la mise au premier plan pouvait le déplacer).
        if trusted, keyFocusArea(app) != "Tracks" {
            return fail("focus_failed", "the keyboard focus is not in the Tracks area after Logic came to the front: '\(entry.path)' was not sent")
        }
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down) else { continue }
            ev.flags = flags
            ev.postToPid(logicPid)   // au SEUL processus Logic : jamais dans une autre app, même si le focus change
            try? await Task.sleep(for: .milliseconds(60))
        }
        try? await Task.sleep(for: .milliseconds(450))
        o.merge(uiChanges(app: app, before: before, sheetsBefore: sheetsBefore)) { $1 }
        o["verified"] = false
        o["note"] = "key SENT to Logic; its effect is not read back by this command: read the state (cycle {}, select {}, dialog {}, panel…) to confirm"
        return ok(o)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
