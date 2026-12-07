import AppKit
import ApplicationServices
import Foundation
import MCP

/// Gestes : les commandes qui manipulent le projet à la souris et au menu (10/11/2026).
///
/// 1. GESTES DE SOURIS VÉRIFIÉS. Un vrai clic ou un vrai glisser (événements souris du système) agit sur ce qui se trouve sous
///    le pointeur à cet instant, pas sur l'objet visé (incident du 10/11 : une région cachée sous la règle, le glisser a déplacé
///    le cycle). Donc, avant tout geste :
///      - la cible est un élément de Logic nommé (région, piste, tranche, règle, cycle), jamais des coordonnées libres ;
///      - le point de départ doit être sur un écran ET l'élément réellement sous ce point doit être la cible (ou un de ses enfants) ;
///      - l'utilisateur ne doit ni taper ni cliquer (sinon refus `user_busy`) ; Logic est mis devant, le pointeur est remis en place ;
///      - `confirmed: true` est toujours exigé, et le résultat est relu (position, largeur, valeur).
/// 2. COMMANDES DÉDIÉES sans souris : inspecteur de région (`region_get`, `region_set`), fader en dB et panoramique (`fader`, `pan`),
///    mode d'automation d'une tranche (`automation_mode`), cycle (`cycle`), tempo (`tempo`).
extension Nucleus {

    static func arrangeCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        guard let app = Logic.app(),
              let main = Logic.mainWindow() else {
            return fail("logic_not_running", "Logic Pro is not running or its main window is not reachable")
        }
        AXUIElementSetMessagingTimeout(app, 2.5)
        if let alert = alertWindow(app) {
            var o = describeDialog(alert)
            o.merge(["tool": toolName, "command": command, "error": "logic_dialog_open",
                     "hint": "A Logic alert is open: read it and answer with `dialog` (never answered automatically)."]) { $1 }
            return unverified(o)
        }
        switch command {
        case "mouse": return await mouseCommand(app: app, main: main, params: params)
        case "region_move", "region_resize": return await regionGestureCommand(app: app, main: main, command: command, params: params)
        case "region_get", "region_set": return await regionInspectorCommand(app: app, main: main, command: command, params: params)
        case "fader", "pan": return await faderPanCommand(app: app, main: main, which: command, params: params)
        case "automation_mode": return await automationModeCommand(app: app, main: main, params: params)
        case "cycle": return await cycleCommand(app: app, main: main, params: params)
        case "tempo": return await tempoCommand(main: main, params: params)
        case "undo", "redo": return await undoCommand(app: app, command: command, params: params)
        default: return fail("unknown_command", command)
        }
    }

    // MARK: - undo / redo

    /// L'article d'annulation du menu Edit change de nom à chaque geste (« Undo Drag », « Undo Length Change »…) et s'appelle
    /// « Undo » tout court quand Logic est en arrière-plan : on le prend donc par sa PLACE (1er article = Undo, 2e = Redo) et on
    /// contrôle que son titre commence bien par le mot attendu. Sans `confirmed`, la commande dit seulement ce qui serait annulé.
    static func undoCommand(app: AXUIElement, command: String, params: [String: Value]) async -> CallTool.Result {
        let word = command == "undo" ? "Undo" : "Redo"
        guard let barRef = attr(app, kAXMenuBarAttribute) else { return fail("menu_bar_not_found", "Logic's menu bar is not reachable") }
        guard let edit = findTitled(menuItems(ax(barRef)), "Edit"), let menu = submenuOf(edit) else {
            return fail("menu_not_found", "Logic's Edit menu is not reachable")
        }
        var steps = 1
        if params["steps"] != nil {
            guard let n = doubleParamOrNil(params, "steps"), n == n.rounded(), (1...20).contains(n) else { return fail("invalid_params", "steps must be an integer from 1 to 20") }
            steps = Int(n)
        }
        func slot() -> AXUIElement? {
            let items = menuItems(menu)
            let i = command == "undo" ? 0 : 1
            guard items.count > i else { return nil }
            let t = str(items[i], kAXTitleAttribute)
            return (t == word || t.hasPrefix(word + " ")) && !t.hasSuffix("…") ? items[i] : nil
        }
        func titles() -> (undo: String, redo: String) {
            let items = menuItems(menu).prefix(2).map { str($0, kAXTitleAttribute) }
            return (items.first ?? "", items.count > 1 ? items[1] : "")
        }
        func state() -> [String: Any] { let t = titles(); return ["undo": t.undo, "redo": t.redo] }
        let callStarted = Date()
        /// Une touche frappée depuis le début de l'appel : Logic est devant et son menu peut s'ouvrir, on n'y touche plus.
        func userTypedSinceStart() -> Bool {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < Date().timeIntervalSince(callStarted)
        }
        /// Ouvre le menu Edit un instant puis le referme : Logic ne met à jour le nom de ses étapes que menu ouvert.
        func refreshEditMenu() async {
            guard !userTypedSinceStart() else { return }
            press(edit)
            let bare = titles()
            for _ in 0..<6 {
                try? await Task.sleep(for: .milliseconds(60))
                if titles() != bare { break }
            }
            _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            try? await Task.sleep(for: .milliseconds(120))
            // Menu toujours ouvert (il capterait les frappes) : une seconde fermeture.
            if let focused = element(app, kAXFocusedUIElementAttribute), str(focused, kAXRoleAttribute) == "AXMenuItem" {
                _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        func enabled(_ e: AXUIElement) -> Bool { (attr(e, kAXEnabledAttribute) as? Bool) ?? false }
        // `activate: true` : Logic passe devant le temps de l'appel, pour que le menu Edit donne le vrai nom de ce qui est annulé.
        let activate = boolParamOrNil(params, "activate") ?? false
        var logicPid: pid_t = 0
        AXUIElementGetPid(app, &logicPid)
        var previousFront: pid_t? = nil
        if activate {
            if await userBusy() { return fail("user_busy", "the user is typing or clicking: Logic is not brought to the front now. Try again in a moment.") }
            previousFront = activePid(logicApp: app, logicPid: logicPid)
            _ = await focusLogic(app)
            try? await Task.sleep(for: .milliseconds(400))
        }
        defer { if activate { giveFrontBack(to: previousFront, logicPid: logicPid) } }
        var o: [String: Any] = ["tool": toolName, "command": command]
        if activate {
            // Logic ne nomme l'étape que quand son menu Edit est réellement OUVERT (mesuré le 11/11/2026 : Logic devant, menu
            // fermé = « Undo » ; menu ouvert = « Undo Load Patch »). On l'ouvre donc un instant, on lit, on le referme aussitôt.
            // Le clavier a été trouvé calme juste avant (userBusy) et Logic est devant.
            if let first = slot(), str(first, kAXTitleAttribute) == word { await refreshEditMenu() }
            o["logic_frontmost"] = activePid(logicApp: app, logicPid: logicPid) == logicPid
        }
        guard let first = slot(), enabled(first) else {
            // Logic derrière, les titres du menu Edit sont ceux de sa dernière ouverture : « Can't Undo » peut être périmé
            // (mesuré le 11/11/2026 : « Can't Undo » lu derrière, « Undo Quantize Parameter Change » lu menu ouvert).
            guard activate else {
                return fail("\(command)_state_unknown", "Logic's Edit menu, read in the background, says \(state()), but that may be out of date: call again with activate: true to read it fresh")
            }
            return fail("nothing_to_\(command)", "Logic has nothing to \(command) now (Edit menu, read open: \(state()))")
        }
        guard isConfirmed(params) else {
            var hint = "nothing done: call again with confirmed: true to \(command) it"
            if str(first, kAXTitleAttribute) == word {
                hint += activate
                    ? ". Logic's Edit menu still says only '\(word)' after coming to the front: the step's name could not be read"
                    : ". Logic is in the background, so its menu only says '\(word)': add activate: true to read what exactly would be \(command)ne"
            }
            return ok(o.merging(["next": str(first, kAXTitleAttribute), "hint": hint]) { $1 })
        }
        let before = windowTitles(app), sheetsBefore = sheets(app).count
        var done: [String] = []
        var unread = false
        for _ in 0..<steps {
            guard !Task.isCancelled, let item = slot(), enabled(item) else { break }
            let title = str(item, kAXTitleAttribute)
            let was = titles()
            // Relecture du 11/11/2026 : entre deux pas, Logic est devant ; si l'utilisateur s'est remis à taper, on s'arrête.
            if activate, userTypedSinceStart() {
                o["stopped"] = "the user started typing: no further step was taken"
                break
            }
            guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { break }
            done.append(title)
            // Relecture : les titres du menu Edit changent après un pas (avec un temps de retard, 1,5 s au plus).
            var changed = false
            for _ in 0..<(activate ? 4 : 10) {
                try? await Task.sleep(for: .milliseconds(150))
                if activate, alertWindow(app) == nil { await refreshEditMenu() }
                if titles() != was { changed = true; break }
            }
            if alertWindow(app) != nil { break }   // Logic pose une question : on s'arrête, on ne répond pas.
            if !changed { unread = true; break }   // titres inchangés : on ne presse pas plusieurs fois à l'aveugle (revue du 10/11)
        }
        o["pressed"] = done
        o["now"] = state()
        o.merge(uiChanges(app: app, before: before, sheetsBefore: sheetsBefore)) { $1 }
        if done.count == steps, !unread { return ok(o) }
        if done.count == steps {
            o["verified"] = false
            o["note"] = activate
                ? "pressed, but the Edit menu read the same before and after: two steps in a row with the same name ('\(done.last ?? word)') cannot be told apart this way. Read the project to check (tracks, select, the Piano Roll…)"
                : "pressed, but the Edit menu titles did not change (in the background Logic only shows a generic '\(word)'; two identical steps in a row also look the same): this step could not be read back. Check the project, or use activate: true."
            return ok(o)
        }
        return unverified(o.merging(["hint": "\(done.count) of \(steps) steps pressed: Logic had nothing more to \(command), it asked a question, or the menu titles could not be read back after a step (use activate: true for several steps)"]) { $1 })
    }

    static func isConfirmed(_ params: [String: Value]) -> Bool {
        if case .value(true) = strictBoolParam(params, "confirmed") { return true }
        return false
    }

    // MARK: - Géométrie

    static func frameOf(_ e: AXUIElement) -> CGRect {
        var size = CGSize.zero
        size = sizeOf(e)
        return CGRect(origin: position(e), size: size)
    }

    /// Les coordonnées de l'Accessibilité ont leur origine en haut à gauche de l'écran principal.
    static func pointOnScreen(_ p: CGPoint) -> Bool {
        let screens = NSScreen.screens
        guard let primaryH = screens.first?.frame.height else { return false }
        return screens.contains { s in
            CGRect(x: s.frame.minX, y: primaryH - s.frame.maxY, width: s.frame.width, height: s.frame.height).insetBy(dx: 2, dy: 2).contains(p)
        }
    }

    static func elementAt(_ p: CGPoint) -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 1)
        var el: AXUIElement?
        return AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &el) == .success ? el : nil
    }

    static func isSameOrDescendant(_ hit: AXUIElement, of target: AXUIElement) -> Bool {
        var cur: AXUIElement? = hit
        for _ in 0..<14 {
            guard let c = cur else { return false }
            if CFEqual(c, target) { return true }
            cur = parent(c)
        }
        return false
    }

    /// Une position lue dans l'aide d'une région (« 66 bars 2 beats 2 divisions 13 ticks ») en mesures, 1 = début de la mesure 1.
    /// Mesure à 4 temps supposée pour la fraction : 4 temps, 16 divisions, 3 840 ticks par mesure.
    static func barPosition(bars: Int, beats: Int?, divisions: Int?, ticks: Int?) -> Double {
        Double(bars) + Double((beats ?? 1) - 1) / 4 + Double((divisions ?? 1) - 1) / 16 + Double((ticks ?? 1) - 1) / 3840
    }

    /// Début et fin d'une région d'après son aide : « Region starts at 1 bar  and ends at 66 bars 2 beats 2 divisions 13 ticks , … ».
    static func regionBounds(help: String) -> (start: Double, end: Double, whole: Bool)? {
        let place = #"(\d+) bars?(?: (\d+) beats?)?(?: (\d+) divisions?)?(?: (\d+) ticks?)?"#
        guard let rx = try? NSRegularExpression(pattern: "starts at " + place + #"\s+and ends at "# + place + #"\s*,"#),
              let m = rx.firstMatch(in: help, range: NSRange(help.startIndex..., in: help)) else { return nil }
        func int(_ group: Int) -> Int? { Range(m.range(at: group), in: help).flatMap { Int(help[$0]) } }
        guard let startBars = int(1), let endBars = int(5) else { return nil }
        let start = barPosition(bars: startBars, beats: int(2), divisions: int(3), ticks: int(4))
        let end = barPosition(bars: endBars, beats: int(6), divisions: int(7), ticks: int(8))
        guard end > start else { return nil }
        return (start, end, (2...4).allSatisfy { int($0) == nil } && (6...8).allSatisfy { int($0) == nil })
    }

    /// Échelle horizontale de la zone Tracks, lue sur une région : x de la mesure 1 et pixels par mesure. Une région aux bornes
    /// en mesures ENTIÈRES d'abord (« Region starts at 1 bar  and ends at 9 bars , … » : exact). À défaut, une région aux bornes
    /// quelconques (06/12/2026 : un projet fait de fichiers audio importés n'a aucune région calée sur des mesures entières, et
    /// l'échelle restait illisible ; la fraction suppose une mesure à 4 temps).
    static func timelineScale(_ main: AXUIElement) -> (barOneX: CGFloat, perBar: CGFloat)? {
        var fallback: (barOneX: CGFloat, perBar: CGFloat)? = nil
        for r in allRegions(main) {
            guard let bounds = regionBounds(help: str(r, kAXHelpAttribute)) else { continue }
            let f = frameOf(r)
            guard f.width > 8 else { continue }
            let perBar = f.width / CGFloat(bounds.end - bounds.start)
            let scale = (f.minX - CGFloat(bounds.start - 1) * perBar, perBar)
            if bounds.whole { return scale }
            if fallback == nil { fallback = scale }
        }
        return fallback
    }

    static func regionSpan(_ r: AXUIElement) -> String {
        let help = str(r, kAXHelpAttribute)
        return String(help.components(separatedBy: " ,").first ?? help).replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Premier plan et présence de l'utilisateur

    /// Pid de l'app qui a le clavier : propriétaire de la première fenêtre normale, de l'avant vers l'arrière, d'après le serveur
    /// de fenêtres (`NSWorkspace.frontmostApplication` vieillit dans ce serveur, voir ProcessUtils.logicOwnsTheKeyboard).
    static func frontPid() -> pid_t? {
        guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in infos where (info[kCGWindowLayer as String] as? Int) == 0 {
            return info[kCGWindowOwnerPID as String] as? pid_t
        }
        return nil
    }

    /// Logic dit-il lui-même qu'il est l'app active ? (attribut AXFrontmost de l'application, lu en direct ; mesuré le 10/11.)
    static func logicIsActive(_ app: AXUIElement, pid: pid_t) -> Bool {
        (attr(app, kAXFrontmostAttribute) as? Bool) ?? (frontPid() == pid)
    }

    /// Pid de l'app qui a le clavier MAINTENANT. La fenêtre du dessus ne suffit pas : une app sans fenêtre peut être active
    /// (le Finder, bureau cliqué) pendant que la fenêtre de Logic est au-dessus des autres. Dans ce cas on rend le Finder.
    static func activePid(logicApp app: AXUIElement, logicPid: pid_t) -> pid_t? {
        let top = frontPid()
        guard top == logicPid else { return top }
        if logicIsActive(app, pid: logicPid) { return logicPid }
        return NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier
    }

    /// Rend le premier plan à l'app qui l'avait avant le geste, tout de suite, si Logic y est encore : les frappes de
    /// l'utilisateur ne doivent pas partir dans Logic pendant les relectures qui suivent (revue du 10/11/2026).
    static func giveFrontBack(to previous: pid_t?, logicPid: pid_t) {
        guard let previous, previous != logicPid, frontPid() == logicPid || logicIsActive(AXUIElementCreateApplication(logicPid), pid: logicPid),
              let other = NSRunningApplication(processIdentifier: previous) else {
            mouseDebug("giveFrontBack: nothing to do (previous=\(String(describing: previous)) logic=\(logicPid) front=\(String(describing: frontPid())))")
            return
        }
        let accepted = other.activate(options: [])
        mouseDebug("giveFrontBack: activate \(other.localizedName ?? "?") accepted=\(accepted)")
    }

    /// Inactivité stricte : ni frappe, ni touche de modification, ni clic, ni mouvement, ni glisser, ni molette, ni geste de
    /// trackpad depuis `seconds`, et aucun bouton ni touche de modification tenus enfoncés en ce moment.
    static func inputIdle(_ seconds: Double) -> Bool {
        var types: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved,
                                    .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        for raw: UInt32 in [29, 30] { if let t = CGEventType(rawValue: raw) { types.append(t) } }   // gestes du trackpad (pincement)
        let idle = types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
        guard idle >= seconds else { return false }
        for b in [CGMouseButton.left, .right, .center] where CGEventSource.buttonState(.combinedSessionState, button: b) { return false }
        let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
        return CGEventSource.flagsState(.combinedSessionState).intersection(modifiers).isEmpty
    }

    /// Code et explication d'un refus rendu par `fail` (pour le citer dans un résultat plus large).
    static func refusalInfo(_ r: CallTool.Result) -> (code: String, hint: String) {
        guard case .text(let text, _, _) = r.content.first, let data = text.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ("refused", "") }
        return ((o["error"] as? String) ?? "refused", (o["hint"] as? String) ?? "")
    }

    /// Coordonnée en entier pour un message, sans jamais planter sur un nombre géant ou non fini.
    static func safePx(_ v: CGFloat) -> Int { v.isFinite ? Int(max(-1_000_000, min(1_000_000, v))) : 0 }

    /// Zone où un glisser a le droit de finir : la partie VISIBLE du conteneur de la cible (son AXScrollArea), sans ses bords,
    /// près desquels Logic fait défiler la vue tout seul. À défaut, la fenêtre de la cible.
    static func dropZone(_ target: AXUIElement) -> CGRect? {
        var cur: AXUIElement? = target
        for _ in 0..<14 {
            guard let c = cur else { return nil }
            let role = str(c, kAXRoleAttribute)
            if role == "AXScrollArea" { return frameOf(c).insetBy(dx: 24, dy: 2) }
            if role == "AXWindow" { return frameOf(c).insetBy(dx: 8, dy: 8) }
            cur = parent(c)
        }
        return nil
    }

    /// Journal de mise au point : n'écrit que si la variable d'environnement NUCLEUS_BLAST_DEBUG donne un chemin de fichier.
    static func mouseDebug(_ line: @autoclosure () -> String) {
        guard let path = Places.debugLog,
              let data = (line() + "\n").data(using: .utf8) else { return }
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(data); h.closeFile() }
        else { FileManager.default.createFile(atPath: path, contents: data) }
    }

    /// Un seul geste de souris à la fois, entre appels ET entre processus (chaque session a son serveur) : verrou de fichier.
    static func gestureLock() -> Int32? {
        let fd = open(Places.gestureLock, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return nil }
        return fd
    }

    // MARK: - Cœur : geste de souris vérifié

    enum MouseGesture { case click, doubleClick, drag(to: CGPoint) }

    /// Fait le geste si, et seulement si, toutes les vérifications passent. nil = fait ; sinon le refus.
    /// L'APPELANT attend d'abord le calme (`userBusy`), PUIS mesure la cible (`frame`, `start`, arrivée) : ici il n'y a plus
    /// d'attente longue, seulement des contrôles immédiats, pour que la mesure ne vieillisse pas (revue du 10/11/2026).
    /// `exact` : l'élément sous le pointeur doit être la cible ELLE-MÊME, pas un de ses enfants (15/11/2026 : cliquer l'en-tête
    /// d'une piste pour la sélectionner ne doit jamais tomber sur son bouton Mute ou Solo).
    static func verifiedMouse(app: AXUIElement, target: AXUIElement, frame: CGRect, start: CGPoint, gesture: MouseGesture, exact: Bool = false) async -> CallTool.Result? {
        var logicPid: pid_t = 0
        guard AXUIElementGetPid(app, &logicPid) == .success else { return fail("logic_not_running", "Logic's process id is not readable") }
        var dest: CGPoint? = nil
        if case let .drag(to) = gesture { dest = to }
        guard start.x.isFinite, start.y.isFinite, dest.map({ $0.x.isFinite && $0.y.isFinite }) ?? true else {
            return fail("invalid_params", "the gesture coordinates are not finite numbers")
        }
        guard pointOnScreen(start) else {
            return fail("target_off_screen", "the point to grab (\(safePx(start.x)), \(safePx(start.y))) is not on a screen: the Logic window is partly outside the display, or the target is scrolled out of view")
        }
        if let to = dest {
            guard pointOnScreen(to) else {
                return fail("destination_off_screen", "the drop point (\(safePx(to.x)), \(safePx(to.y))) is not on a screen: scroll or zoom the Tracks area first")
            }
            guard let zone = dropZone(target), zone.contains(to) else {
                return fail("destination_out_of_area", "the drop point (\(safePx(to.x)), \(safePx(to.y))) is outside the visible area that holds the target, or too close to its edge (Logic scrolls by itself there): scroll or zoom first, or make a shorter move")
            }
        }
        guard !Task.isCancelled else { return fail("cancelled", "the call was cancelled: nothing done") }
        let busyNow = "the user is typing, holding a key or a button, or moving the mouse: no gesture is made and Logic is not brought to the front. Try again in a moment."
        guard CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) >= 3.0, inputIdle(0.6) else { return fail("user_busy", busyNow) }
        guard let lock = gestureLock() else {
            return fail("busy", "another mouse gesture of this tool is in progress (this session or another one): try again in a moment")
        }
        defer { flock(lock, LOCK_UN); close(lock) }
        let previousFront = activePid(logicApp: app, logicPid: logicPid)
        mouseDebug("start: previousFront=\(String(describing: previousFront)) logic=\(logicPid) start=\(start) dest=\(String(describing: dest))")
        func refuse(_ code: String, _ hint: String) -> CallTool.Result {
            giveFrontBack(to: previousFront, logicPid: logicPid)
            return fail(code, hint)
        }
        guard await focusLogic(app) else { return refuse("focus_failed", "Logic could not be brought to the front") }
        try? await Task.sleep(for: .milliseconds(350))
        // La cible est toujours à la place mesurée (ni zoom, ni défilement, ni déplacement depuis la mesure).
        let nowFrame = frameOf(target)
        guard abs(nowFrame.minX - frame.minX) <= 1.5, abs(nowFrame.minY - frame.minY) <= 1.5,
              abs(nowFrame.width - frame.width) <= 1.5, abs(nowFrame.height - frame.height) <= 1.5 else {
            return refuse("target_moved", "the target moved or changed size since it was measured (zoom, scroll): nothing done. Try again.")
        }
        // Ce qui est RÉELLEMENT sous le point de départ, maintenant que Logic est devant.
        guard let hit = elementAt(start) else { return refuse("target_covered", "nothing readable under the point to grab") }
        var hitPid: pid_t = 0
        AXUIElementGetPid(hit, &hitPid)
        // `exact` : la cible elle-même, ou (Logic 13, mesuré le 15/11/2026) son conteneur direct quand le point est dans le cadre
        // de la cible : sur une zone vide d'un en-tête de piste, Logic 13 rend la liste des en-têtes, aucun contrôle n'est dessous.
        let exactHit = CFEqual(hit, target) || (parent(target).map { CFEqual(hit, $0) } == true && nowFrame.contains(start))
        guard hitPid == logicPid, exact ? exactHit : isSameOrDescendant(hit, of: target) else {
            let what = "\(str(hit, kAXRoleAttribute)) '\(str(hit, kAXDescriptionAttribute))\(str(hit, kAXTitleAttribute))'"
            return refuse("target_covered", "the element under the pointer is not the target but \(what)\(hitPid == logicPid ? "" : " of another app"): the target is hidden (scrolled under the ruler, covered by a window): nothing done")
        }
        // Et sous le point d'arrivée : toujours Logic (jamais un dépôt dans une autre app).
        if let to = dest {
            var dropPid: pid_t = 0
            if let drop = elementAt(to) { AXUIElementGetPid(drop, &dropPid) }
            guard dropPid == logicPid else { return refuse("destination_covered", "the drop point is covered by another app's window: nothing done") }
        }
        // Dernier contrôle juste avant d'agir : l'utilisateur n'a rien repris entre-temps, l'appel n'a pas été annulé.
        guard !Task.isCancelled, inputIdle(0.6) else { return refuse("user_busy", busyNow) }
        let before = CGEvent(source: nil)?.location ?? start
        func pointer() -> CGPoint { CGEvent(source: nil)?.location ?? CGPoint(x: -9999, y: -9999) }
        func near(_ a: CGPoint, _ b: CGPoint, _ tolerance: CGFloat) -> Bool { abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance }
        func post(_ type: CGEventType, _ p: CGPoint, clicks: Int64 = 1, delta: CGPoint = .zero) {
            guard let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
            ev.flags = []   // jamais de touche de modification héritée du clavier (Option-glisser = copie dans Logic)
            ev.setIntegerValueField(.mouseEventClickState, value: clicks)
            // Un glisser porte son déplacement, comme une vraie souris : tirer le bord d'une région suit ces écarts (mesuré le 10/11).
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.x.rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.y.rounded()))
            ev.post(tap: .cghidEventTap)
        }
        post(.mouseMoved, start)
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled, near(pointer(), start, 12) else {
            return refuse("user_busy", "the pointer did not stay on the target (the user is moving the mouse) or the call was cancelled: no click made")
        }
        var interrupted = false
        var endPoint = start
        switch gesture {
        case .click:
            post(.leftMouseDown, start); try? await Task.sleep(for: .milliseconds(70)); post(.leftMouseUp, start)
        case .doubleClick:
            post(.leftMouseDown, start); try? await Task.sleep(for: .milliseconds(60)); post(.leftMouseUp, start)
            try? await Task.sleep(for: .milliseconds(90))
            post(.leftMouseDown, start, clicks: 2); try? await Task.sleep(for: .milliseconds(60)); post(.leftMouseUp, start, clicks: 2)
        case let .drag(to):
            post(.leftMouseDown, start)
            try? await Task.sleep(for: .milliseconds(220))
            let distance = max(abs(to.x - start.x), abs(to.y - start.y))
            let steps = min(160, max(24, Int(distance / 12)))
            let stepLength = distance / CGFloat(steps)
            var last = start
            for i in 1...steps {
                // Le pointeur n'est plus où le dernier pas l'a mis : l'utilisateur a repris la souris. Ou l'appel est annulé.
                if Task.isCancelled || !near(pointer(), last, stepLength + 14) {
                    mouseDebug("interrupted step \(i)/\(steps) cancelled=\(Task.isCancelled) pointer=\(pointer()) expected=\(last) stepLength=\(stepLength)")
                    interrupted = true; break
                }
                mouseDebug("step \(i) pointer=\(pointer()) last=\(last)")
                let f = CGFloat(i) / CGFloat(steps)
                let p = CGPoint(x: start.x + (to.x - start.x) * f, y: start.y + (to.y - start.y) * f)
                post(.leftMouseDragged, p, delta: CGPoint(x: p.x - last.x, y: p.y - last.y))
                last = p
                try? await Task.sleep(for: .milliseconds(22))
            }
            if !interrupted {
                try? await Task.sleep(for: .milliseconds(260))
                if Task.isCancelled || !near(pointer(), to, 14) {
                    mouseDebug("interrupted at end cancelled=\(Task.isCancelled) pointer=\(pointer()) to=\(to)")
                    interrupted = true
                }
            }
            if interrupted {
                // On ne lâche jamais l'objet au milieu : retour au point de prise, et dépôt là.
                post(.leftMouseDragged, start, delta: CGPoint(x: start.x - last.x, y: start.y - last.y))
                try? await Task.sleep(for: .milliseconds(60))
                post(.leftMouseUp, start)
            } else {
                post(.leftMouseUp, to)
                endPoint = to
            }
        }
        try? await Task.sleep(for: .milliseconds(350))
        // Le pointeur n'est remis à sa place que si l'utilisateur ne l'a pas repris.
        if !interrupted, near(pointer(), endPoint, 14) { CGWarpMouseCursorPosition(before) }
        mouseDebug("after gesture: previousFront=\(String(describing: previousFront)) logic=\(logicPid) front=\(String(describing: frontPid()))")
        giveFrontBack(to: previousFront, logicPid: logicPid)
        mouseDebug("after giveFrontBack: front=\(String(describing: frontPid()))")
        if interrupted {
            return fail("gesture_interrupted", "the user took the mouse back, or the call was cancelled, during the drag: the item was brought back to where it was grabbed and released there. Look at the screen; use undo if something moved.")
        }
        return nil
    }

    // MARK: - mouse (générique, sur une cible nommée)

    static func mouseTargets(app: AXUIElement, main: AXUIElement, kind: String, name: String) -> [AXUIElement] {
        switch kind {
        case "ruler":
            return collectLimited(main, maxDepth: 12) { str($0, kAXRoleAttribute) == "AXLayoutArea" && str($0, kAXDescriptionAttribute) == "Tracks time ruler" }
        case "cycle":
            return collectLimited(main, maxDepth: 13) { str($0, kAXRoleAttribute) == "AXLayoutItem" && str($0, kAXDescriptionAttribute) == "cycle region" }
        case "region", "track", "lane", "strip":
            return contextTargets(app: app, main: main, kind: kind, name: name)
        default:
            return []
        }
    }

    static func mouseCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let action = stringParam(params, "action").lowercased()
        let kind = stringParam(params, "target").lowercased()
        let name = stringParam(params, "name")
        guard ["click", "double_click", "drag"].contains(action), ["region", "track", "lane", "strip", "ruler", "cycle"].contains(kind) else {
            return fail("invalid_params", "mouse requires action: click | double_click | drag, target: region | track | lane | strip | ruler | cycle, name (not for ruler / cycle), optional index, where to grab inside the target: fx, fy (0..1, default 0.5) or bar (timeline position), and for drag: to_fx / to_fy, or to_bar, or bars (delta), or dx / dy (pixels); confirmed: true")
        }
        guard isConfirmed(params) else { return fail("confirmation_required", "a real mouse gesture acts on the project: call again with confirmed: true") }
        // Bornes : aucune entrée ne doit donner une coordonnée géante (revue du 10/11/2026).
        for (key, limit) in [("bar", 10000.0), ("to_bar", 10000.0), ("bars", 1000.0), ("dx", 10000.0), ("dy", 10000.0)] where params[key] != nil {
            guard let v = doubleParamOrNil(params, key), abs(v) <= limit else { return fail("invalid_params", "\(key) must be a number between -\(Int(limit)) and \(Int(limit))") }
        }
        // On attend le calme AVANT de mesurer la cible, pour que la mesure ne vieillisse pas pendant l'attente.
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: no mouse gesture is made now. Try again in a moment.") }
        let matches = mouseTargets(app: app, main: main, kind: kind, name: name)
        let (indexGiven, indexError) = indexParam(params)
        if let indexError { return indexError }
        guard !matches.isEmpty else { return fail("target_not_found", "no \(kind) matching '\(name)' is visible in the main window") }
        guard matches.count == 1 || indexGiven != nil else {
            return fail("target_ambiguous", "\(matches.count) \(kind) elements match '\(name)': add index (0 = highest on screen)")
        }
        guard (indexGiven ?? 0) < matches.count else { return fail("invalid_params", "index out of range (0..\(matches.count - 1))") }
        let element = matches[indexGiven ?? 0]
        let f = frameOf(element)
        let scale = timelineScale(main)
        func unit(_ key: String, _ fallback: Double) -> Double? {
            guard params[key] != nil else { return fallback }
            guard let v = doubleParamOrNil(params, key), (0...1).contains(v) else { return nil }
            return v
        }
        // Règle : la moitié HAUTE allume ou éteint le cycle au clic (mesuré le 10/11/2026), la moitié BASSE place la tête de lecture.
        // Par défaut on vise donc le bas de la règle.
        guard let fx = unit("fx", 0.5), let fy = unit("fy", kind == "ruler" ? 0.8 : 0.5) else { return fail("invalid_params", "fx and fy must be between 0 and 1") }
        var start = CGPoint(x: f.minX + f.width * CGFloat(fx), y: f.minY + f.height * CGFloat(fy))
        if let bar = doubleParamOrNil(params, "bar") {
            guard let scale else { return fail("no_timeline_scale", "no visible region with whole-bar boundaries to measure the timeline: use fx instead of bar") }
            start.x = scale.barOneX + CGFloat(bar - 1) * scale.perBar
        }
        var gesture = MouseGesture.click
        var o: [String: Any] = ["tool": toolName, "command": "mouse", "action": action, "target": kind, "element": str(element, kAXDescriptionAttribute),
                                "from": [safePx(start.x), safePx(start.y)]]
        if action == "double_click" { gesture = .doubleClick }
        if action == "drag" {
            var to = start
            if let toBar = doubleParamOrNil(params, "to_bar") {
                guard let scale else { return fail("no_timeline_scale", "no visible region with whole-bar boundaries to measure the timeline: use dx instead of to_bar") }
                to.x = scale.barOneX + CGFloat(toBar - 1) * scale.perBar
            } else if let bars = doubleParamOrNil(params, "bars") {
                guard let scale else { return fail("no_timeline_scale", "no visible region with whole-bar boundaries to measure the timeline: use dx instead of bars") }
                to.x = start.x + CGFloat(bars) * scale.perBar
            } else if params["to_fx"] != nil || params["to_fy"] != nil {
                guard let tx = unit("to_fx", fx), let ty = unit("to_fy", fy) else { return fail("invalid_params", "to_fx and to_fy must be between 0 and 1") }
                to = CGPoint(x: f.minX + f.width * CGFloat(tx), y: f.minY + f.height * CGFloat(ty))
            }
            to.x += CGFloat(doubleParamOrNil(params, "dx") ?? 0)
            to.y += CGFloat(doubleParamOrNil(params, "dy") ?? 0)
            guard abs(to.x - start.x) >= 2 || abs(to.y - start.y) >= 2 else { return fail("invalid_params", "the drag has no distance: give to_bar, bars, to_fx / to_fy, or dx / dy") }
            gesture = .drag(to: to)
            o["to"] = [safePx(to.x), safePx(to.y)]
        }
        let frameBefore = f
        if let refuse = await verifiedMouse(app: app, target: element, frame: f, start: start, gesture: gesture) { return refuse }
        let after = frameOf(element)
        o["frame_before"] = [safePx(frameBefore.minX), safePx(frameBefore.minY), safePx(frameBefore.width), safePx(frameBefore.height)]
        o["frame_after"] = [safePx(after.minX), safePx(after.minY), safePx(after.width), safePx(after.height)]
        // Le geste est parti, mais son effet musical n'est pas relu ici : on ne l'annonce donc pas « vérifié » (revue du 10/11).
        o["verified"] = false
        o["note"] = "gesture SENT, effect NOT read back by this command: frames are those of the target before and after; read the project state (region_get, cycle {}, select {}, a screenshot) to confirm the result"
        return ok(o)
    }

    // MARK: - region_move / region_resize

    static func regionGestureCommand(app: AXUIElement, main: AXUIElement, command: String, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "region", "name")
        guard !name.isEmpty else { return fail("invalid_params", "\(command) requires region (exact name), optional index, bars (±n, decimals allowed)" + (command == "region_move" ? " or to_bar" : " and edge: end | start") + ", confirmed: true") }
        guard isConfirmed(params) else { return fail("confirmation_required", "\(command) changes the arrangement with a real mouse drag: call again with confirmed: true") }
        // On attend le calme AVANT de mesurer la région et l'échelle, pour que la mesure ne vieillisse pas pendant l'attente.
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: no mouse gesture is made now. Try again in a moment.") }
        let matches = allRegions(main).filter { regionBaseName($0) == name || str($0, kAXDescriptionAttribute) == name }
        let (indexGiven, indexError) = indexParam(params)
        if let indexError { return indexError }
        guard !matches.isEmpty else {
            let names = Array(Set(allRegions(main).map(regionBaseName))).sorted().prefix(30).joined(separator: " | ")
            return fail("region_not_found", "no region named '\(name)' in the visible arrangement. Regions: \(names)")
        }
        guard matches.count == 1 || indexGiven != nil else { return fail("region_ambiguous", "\(matches.count) regions are named '\(name)': add index (0 = highest on screen)") }
        guard (indexGiven ?? 0) < matches.count else { return fail("invalid_params", "index out of range (0..\(matches.count - 1))") }
        let region = matches[indexGiven ?? 0]
        guard let scale = timelineScale(main) else {
            return fail("no_timeline_scale", "no visible region with whole-bar boundaries to measure the timeline (pixels per bar): cannot convert bars to a distance")
        }
        let f = frameOf(region)
        guard f.width >= 12, f.height >= 12 else { return fail("region_too_small", "the region is too small on screen to grab safely: zoom in") }
        var bars: Double
        if command == "region_move", let toBar = doubleParamOrNil(params, "to_bar") {
            let currentStart = 1 + Double((f.minX - scale.barOneX) / scale.perBar)
            bars = toBar - currentStart
        } else if let b = doubleParamOrNil(params, "bars") {
            bars = b
        } else {
            return fail("invalid_params", "\(command) requires bars (±n)" + (command == "region_move" ? " or to_bar" : ""))
        }
        guard abs(bars) >= 0.01, abs(bars) <= 400 else { return fail("invalid_params", "bars must be between 0.01 and 400 in absolute value") }
        let dx = CGFloat(bars) * scale.perBar
        let start: CGPoint
        var edge = ""
        if command == "region_move" {
            // Corps de la région, loin des coins (redimensionnement en bas, boucle en haut à droite).
            start = CGPoint(x: f.minX + max(10, min(f.width * 0.4, 60)), y: f.minY + f.height * 0.38)
        } else {
            edge = stringParam(params, "edge", default: "end").lowercased()
            guard edge == "end" || edge == "start" else { return fail("invalid_params", "edge must be end | start") }
            // Coin bas : zone de redimensionnement d'une région.
            start = CGPoint(x: edge == "end" ? f.maxX - 3 : f.minX + 3, y: f.maxY - 6)
        }
        // Un déplacement plus petit que ce que la relecture sait distinguer ne serait pas vérifiable.
        guard abs(dx) >= 6 else { return fail("move_too_small", "at this zoom the move is under 6 pixels and could not be read back: zoom in horizontally, or give a larger value") }
        let to = CGPoint(x: start.x + dx, y: start.y)
        let spanBefore = regionSpan(region)
        let baseName = regionBaseName(region)
        func sameRow() -> [AXUIElement] { allRegions(main).filter { regionBaseName($0) == baseName && abs(frameOf($0).minY - f.minY) < 4 } }
        let countBefore = sameRow().count
        if let refuse = await verifiedMouse(app: app, target: region, frame: f, start: start, gesture: .drag(to: to)) { return refuse }
        // Relecture : sur la même ligne, une région de ce nom est à la place attendue, PLUS AUCUNE n'est à l'ancienne place avec
        // l'ancienne largeur (sinon le glisser a été ignoré et c'est une voisine de même nom qu'on regarde), et leur nombre n'a
        // pas changé (sinon une copie a été créée). Logic aimante sur la grille : tolérance d'un demi-temps, jamais plus que la
        // moitié du déplacement demandé. L'arbre d'Accessibilité met parfois plus d'une demi-seconde à se mettre à jour.
        let expectedMinX = command == "region_move" || edge == "start" ? f.minX + dx : f.minX
        let expectedWidth = command == "region_move" ? f.width : (edge == "end" ? f.width + dx : f.width - dx)
        let tolerance = min(max(4, scale.perBar / 8), abs(dx) / 2)
        var now: AXUIElement? = nil
        var landed = false, vacated = false, countAfter = countBefore
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(300))
            let again = sameRow()
            countAfter = again.count
            now = again.min { abs(frameOf($0).minX - expectedMinX) < abs(frameOf($1).minX - expectedMinX) }
            vacated = !again.contains { abs(frameOf($0).minX - f.minX) <= 1.5 && abs(frameOf($0).width - f.width) <= 1.5 }
            if let n = now {
                let g = frameOf(n)
                landed = abs(g.minX - expectedMinX) <= tolerance && abs(g.width - expectedWidth) <= tolerance
            }
            if landed, vacated { break }
        }
        var o: [String: Any] = ["tool": toolName, "command": command, "region": name, "bars": bars, "pixels_per_bar": Double(scale.perBar),
                                "before": spanBefore]
        if !edge.isEmpty { o["edge"] = edge }
        guard let now else { return unverified(o.merging(["hint": "the region was not found again after the drag: look at the screen"]) { $1 }) }
        o["after"] = regionSpan(now)
        if countAfter != countBefore {
            return unverified(o.merging(["hint": "there are now \(countAfter) regions of that name on the track instead of \(countBefore): a copy may have been made. Look at the screen; use undo."]) { $1 })
        }
        return landed && vacated ? ok(o) : unverified(o.merging(["hint": "the region did not land where expected (drag ignored, snap, No Overlap drag mode, or a neighbouring region): compare before / after"]) { $1 })
    }

    // MARK: - Inspecteur de région : region_get / region_set

    struct InspectorRow { let label: String; let kind: String; let control: AXUIElement; let value: String }

    static func inspectorGroup(_ main: AXUIElement) -> AXUIElement? {
        collectLimited(main, maxDepth: 6) { str($0, kAXRoleAttribute) == "AXGroup" && str($0, kAXDescriptionAttribute) == "Inspector" }.first
    }

    /// Le bloc « Region: » de l'inspecteur et ses lignes (libellé à gauche, contrôle à droite).
    static func regionInspector(_ main: AXUIElement) -> (title: String, rows: [InspectorRow], more: AXUIElement?)? {
        guard let insp = inspectorGroup(main) else { return nil }
        let blocks = collectLimited(insp, maxDepth: 4) { e in
            str(e, kAXRoleAttribute) == "AXGroup" && children(e).contains { str($0, kAXRoleAttribute) == "AXStaticText" && str($0, kAXValueAttribute).hasPrefix("Region") }
        }
        guard let block = blocks.first else { return nil }
        let title = children(block).first { str($0, kAXRoleAttribute) == "AXTextField" }.map { str($0, kAXValueAttribute) } ?? ""
        guard let outline = collectLimited(block, maxDepth: 4, { str($0, kAXRoleAttribute) == "AXOutline" }).first else { return (title, [], nil) }
        func leaves(_ e: AXUIElement, _ d: Int) -> [AXUIElement] {
            let ks = children(e)
            return ks.isEmpty || d == 0 ? [e] : ks.flatMap { leaves($0, d - 1) }
        }
        var rows: [InspectorRow] = []
        var more: AXUIElement? = nil
        let kinds = ["AXCheckBox": "checkbox", "AXSlider": "slider", "AXPopUpButton": "popup", "AXTextField": "field"]
        for r in children(outline) where str(r, kAXRoleAttribute) == "AXRow" {
            let ls = leaves(r, 3)
            if let tri = ls.first(where: { str($0, kAXRoleAttribute) == "AXDisclosureTriangle" }) { more = tri; continue }
            guard ls.count >= 2, let first = ls.first, let last = ls.last else { continue }
            let label = str(first, kAXValueAttribute).trimmingCharacters(in: CharacterSet(charactersIn: ": ").union(.whitespaces))
            guard !label.isEmpty, label != "-", let kind = kinds[str(last, kAXRoleAttribute)] else { continue }
            rows.append(InspectorRow(label: label, kind: kind, control: last, value: str(last, kAXValueAttribute)))
        }
        return (title, rows, more)
    }

    static func regionInspectorCommand(app: AXUIElement, main: AXUIElement, command: String, params: [String: Value]) async -> CallTool.Result {
        let setting = command == "region_set"
        if setting, !isConfirmed(params) { return fail("confirmation_required", "region_set changes the selected region's parameters: call again with confirmed: true") }
        // L'inspecteur doit être affiché (case « Inspector » de la barre de contrôle).
        var shownByUs = false
        if inspectorGroup(main) == nil, let box = controlBar(main, "Inspector", roles: ["AXCheckBox"]) {
            press(box); shownByUs = true
            for _ in 0..<15 { try? await Task.sleep(for: .milliseconds(100)); if inspectorGroup(main) != nil { break } }
        }
        let regionName = stringParam(params, "region")
        if !regionName.isEmpty {
            var p: [String: Value] = ["region": .string(regionName)]
            if let i = params["index"] { p["index"] = i }
            let sel = await selectCommand(app: app, main: main, params: p)
            if sel.isError == true { return sel }
            try? await Task.sleep(for: .milliseconds(300))
        }
        // Logic 13 (15/11/2026) : inspecteur à plat, sans tableau (RegionInspector13.swift).
        if Logic.isVersion13OrLater {
            return await regionInspector13Command(app: app, main: main, command: command, params: params, shownByUs: shownByUs, regionName: regionName)
        }
        guard var insp = regionInspector(main) else {
            return fail("inspector_not_found", "the Region inspector is not readable (Inspector panel hidden, or its Region block is collapsed)")
        }
        // Revue du 10/11/2026 : l'inspecteur écrit dans TOUTE la sélection, y compris des régions hors de l'écran restées
        // sélectionnées. On n'écrit donc que si son titre est bien le nom demandé, seul.
        if setting, !regionName.isEmpty, insp.title != regionName {
            return fail("selection_not_exclusive", "the Region inspector shows '\(insp.title)', not '\(regionName)' alone (other regions are still selected, perhaps outside the visible area): nothing written. Use select {none: true}, then try again.")
        }
        var base: [String: Any] = ["tool": toolName, "command": command, "inspected": insp.title]
        if shownByUs { base["note"] = "the Inspector panel was hidden: it is now shown" }
        func listing(_ rows: [InspectorRow]) -> [[String: Any]] { rows.map { ["param": $0.label, "kind": $0.kind, "value": $0.value] } }
        if !setting {
            base["params"] = listing(insp.rows)
            if let m = insp.more, str(m, kAXValueAttribute) == "0" { base["more"] = "collapsed (region_set opens it when the parameter is not in the list)" }
            return ok(base)
        }
        let wanted = stringParam(params, "param", "name")
        guard !wanted.isEmpty else { return fail("invalid_params", "region_set requires param (see region_get) and value | on | option") }
        func match(_ rows: [InspectorRow]) -> InspectorRow? { rows.first { canon($0.label) == canon(wanted) } }
        var row = match(insp.rows)
        if row == nil, let m = insp.more, str(m, kAXValueAttribute) == "0" {
            press(m)   // déplie « More » (Delay, Gain, fondus…)
            try? await Task.sleep(for: .milliseconds(450))
            if let again = regionInspector(main) { insp = again; row = match(again.rows) }
        }
        guard let row else {
            return fail("param_not_found", "no Region inspector parameter named '\(wanted)'. Parameters: " + insp.rows.map(\.label).joined(separator: ", "))
        }
        base["param"] = row.label; base["kind"] = row.kind; base["before"] = row.value
        func reread() -> String { regionInspector(main)?.rows.first { $0.label == row.label }?.value ?? str(row.control, kAXValueAttribute) }
        switch row.kind {
        case "checkbox":
            guard let on = boolParamOrNil(params, "on", "value") else { return fail("invalid_params", "'\(row.label)' is a checkbox: give on: true | false") }
            if (row.value == "1") != on { press(row.control); try? await Task.sleep(for: .milliseconds(350)) }
            let after = reread()
            base["after"] = after
            return (after == "1") == on ? ok(base) : unverified(base.merging(["hint": "the checkbox did not read back the requested state"]) { $1 })
        case "slider":
            guard let v = doubleParamOrNil(params, "value"), v.isFinite else { return fail("invalid_params", "'\(row.label)' needs value (number)") }
            // Écriture directe d'abord (Transpose, Velocity Offset), puis pas à pas si le curseur n'accepte pas l'écriture (Q-Swing).
            AXUIElementSetAttributeValue(row.control, kAXValueAttribute as CFString, NSNumber(value: v))
            try? await Task.sleep(for: .milliseconds(250))
            var cur = num(row.control, kAXValueAttribute) ?? .nan
            var guardN = 0
            // Une valeur illisible (NaN) arrête tout : sans elle, 200 décréments partaient à l'aveugle (relecture du 11/11/2026).
            while cur.isFinite, cur != v, guardN < 200 {
                let step = v > cur ? kAXIncrementAction : kAXDecrementAction
                _ = AXUIElementPerformAction(row.control, step as CFString)
                try? await Task.sleep(for: .milliseconds(25))
                let next = num(row.control, kAXValueAttribute) ?? .nan
                if next == cur || (v > cur) != (v > next) && next != v { cur = next; break }
                cur = next; guardN += 1
            }
            let after = reread()
            base["after"] = after
            return Double(after) == v ? ok(base) : unverified(base.merging(["hint": "the parameter stopped at another value (out of range, or a coarser step)"]) { $1 })
        case "popup":
            let option = segments(stringParam(params, "option", "value"))
            if await keyboardBusy() { return fail("user_busy", busyHint) }
            press(row.control)
            guard let root = await visibleMenu(near: row.control, app: app) else { return fail("menu_open_failed", "the '\(row.label)' menu did not open") }
            let origin = MenuOrigin.local(menu: row.label, window: "Region inspector")
            let outcome = await walkOpenMenu(root: root, app: app, path: option, origin: origin, confirmed: true, listOnly: option.isEmpty)
            switch outcome {
            case let .failure(code, hint): return fail(code, hint)
            case let .listed(entries): return ok(base.merging(["options": entries]) { $1 })
            case .pressed:
                try? await Task.sleep(for: .milliseconds(400))
                let after = reread()
                base["after"] = after
                // Le pop-up doit lire l'option choisie (un simple changement ne prouve pas que ce soit la bonne).
                return canon(after) == canon(option.last ?? "") ? ok(base)
                    : unverified(base.merging(["hint": after == row.value ? "the pop-up still shows the previous value" : "the pop-up reads '\(after)', not '\(option.last ?? "")'"]) { $1 })
            }
        default:
            guard let value = params["value"]?.stringValue else { return fail("invalid_params", "'\(row.label)' needs value (text)") }
            AXUIElementSetAttributeValue(row.control, kAXValueAttribute as CFString, value as CFTypeRef)
            try? await Task.sleep(for: .milliseconds(300))
            let after = reread()
            base["after"] = after
            return after == value ? ok(base) : unverified(base.merging(["hint": "this field does not accept a direct write: use the generic mouse or the Event Float instead"]) { $1 })
        }
    }

    // MARK: - Tranches : fader en dB, panoramique, mode d'automation

    static func pickStrip(_ strips: [AXUIElement], name: String, track: Int?) -> (AXUIElement?, String) {
        if let track {
            guard !strips.isEmpty else { return (nil, "the Mixer is not visible: call panel {name: 'Mixer', on: true} first") }
            guard track >= 0, track < strips.count else { return (nil, "track index out of range (0..\(strips.count - 1))") }
            if !name.isEmpty, str(strips[track], kAXDescriptionAttribute) != name { return (nil, "strip \(track) is '\(str(strips[track], kAXDescriptionAttribute))', not '\(name)'") }
            return (strips[track], "")
        }
        let hits = strips.filter { str($0, kAXDescriptionAttribute) == name }
        return hits.count == 1 ? (hits[0], "") : (nil, "\(hits.count) mixer strips named '\(name)': use track (mixer index). Strips: " + strips.map { str($0, kAXDescriptionAttribute) }.joined(separator: " | "))
    }

    /// Loi du fader de Logic, MESURÉE le 10/11/2026 dans un Mixer visible : valeur brute du curseur (0 à 233) → niveau en dB.
    /// 0 = -∞, 173 = 0,0 dB, 233 = +6,0 dB. L'affichage du niveau ne se met pas à jour quand la tranche est hors de l'écran : on
    /// ne s'y fie donc pas, on se fie à cette table et à la valeur brute, qui se relit toujours.
    static let faderLaw: [Double] = [
        -.infinity, -95.0, -90.0, -85.0, -80.0, -75.0, -70.0, -65.0, -60.0, -58.0, -56.0, -54.0, -52.0,
        -50.0, -48.0, -46.0, -44.0, -42.0, -41.0, -40.0, -39.0, -38.0, -37.0, -36.0, -35.0, -34.0,
        -33.0, -32.0, -31.0, -30.0, -29.5, -29.0, -28.5, -28.0, -27.5, -27.0, -26.5, -26.0, -25.5,
        -25.0, -24.5, -24.0, -23.5, -23.0, -22.5, -22.0, -21.5, -21.0, -20.5, -20.0, -19.5, -19.0,
        -18.5, -18.0, -17.8, -17.6, -17.4, -17.2, -17.0, -16.8, -16.6, -16.4, -16.2, -16.0, -15.8,
        -15.6, -15.4, -15.2, -15.0, -14.8, -14.6, -14.4, -14.2, -14.0, -13.8, -13.6, -13.4, -13.2,
        -13.0, -12.8, -12.6, -12.4, -12.2, -12.0, -11.8, -11.6, -11.4, -11.2, -11.0, -10.8, -10.6,
        -10.4, -10.2, -10.0, -9.8, -9.6, -9.4, -9.2, -9.0, -8.8, -8.6, -8.4, -8.2, -8.0,
        -7.8, -7.6, -7.4, -7.2, -7.0, -6.8, -6.6, -6.4, -6.2, -6.0, -5.9, -5.8, -5.7,
        -5.6, -5.5, -5.4, -5.3, -5.2, -5.1, -5.0, -4.9, -4.8, -4.7, -4.6, -4.5, -4.4,
        -4.3, -4.2, -4.1, -4.0, -3.9, -3.8, -3.7, -3.6, -3.5, -3.4, -3.3, -3.2, -3.1,
        -3.0, -2.9, -2.8, -2.7, -2.6, -2.5, -2.4, -2.3, -2.2, -2.1, -2.0, -1.9, -1.8,
        -1.7, -1.6, -1.5, -1.4, -1.3, -1.2, -1.1, -1.0, -0.9, -0.8, -0.7, -0.6, -0.5,
        -0.4, -0.3, -0.2, -0.1, 0.0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8,
        0.9, 1.0, 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 1.8, 1.9, 2.0, 2.1,
        2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 2.9, 3.0, 3.1, 3.2, 3.3, 3.4,
        3.5, 3.6, 3.7, 3.8, 3.9, 4.0, 4.1, 4.2, 4.3, 4.4, 4.5, 4.6, 4.7,
        4.8, 4.9, 5.0, 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 6.0,
    ]

    static func faderPanCommand(app: AXUIElement, main: AXUIElement, which: String, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "strip", "name")
        let track = intParamOrNil(params, "track")
        guard !name.isEmpty || track != nil else {
            return fail("invalid_params", which == "fader" ? "fader requires strip (exact name) or track (mixer index), and db (e.g. -6, 0, +3 ; '-inf' for silence); without db it reads the level"
                : "pan requires strip or track, and value (-64 = left … 0 = centre … 63 = right); without value it reads the pan")
        }
        let strips = stripsIn(window: main)
        guard !strips.isEmpty else { return fail("mixer_not_visible", "no mixer strip in the main window: show the Mixer first (panel {name: 'Mixer', on: true})") }
        let (found, problem) = pickStrip(strips, name: name, track: track)
        guard let strip = found else { return fail("strip_not_found", problem) }
        let stripName = str(strip, kAXDescriptionAttribute)
        // Dans le Mixer en fenêtre séparée, les descriptions sont en un mot (« volumeFader »).
        let sliderNames = which == "fader" ? ["volume fader", "volumeFader"] : ["pan"]
        guard let slider = children(strip).first(where: { str($0, kAXRoleAttribute) == "AXSlider" && sliderNames.contains(str($0, kAXDescriptionAttribute)) }) else {
            return fail("control_not_found", "'\(stripName)' has no \(which) control")
        }
        func raw() -> Double { num(slider, kAXValueAttribute) ?? .nan }
        /// Une écriture = un cran vers la valeur écrite (mesuré le 10/11/2026) : on avance cran par cran, avec relecture.
        func stepTo(_ target: Double, limit: Int) async {
            for _ in 0..<limit {
                let c = raw()
                if c == target || c.isNaN { return }
                AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, NSNumber(value: c + (target > c ? 1 : -1)))
                try? await Task.sleep(for: .milliseconds(16))
                if raw() == c { return }   // butée
            }
        }
        var o: [String: Any] = ["tool": toolName, "command": which, "strip": stripName]
        guard !raw().isNaN else { return fail("logic_unreadable", "the \(which) value of '\(stripName)' could not be read (Logic busy?): nothing done, try again") }
        if which == "pan" {
            guard params["value"] != nil else { return ok(o.merging(["value": raw()]) { $1 }) }
            guard let v = doubleParamOrNil(params, "value"), (-64...63).contains(v), v == v.rounded() else { return fail("invalid_params", "pan value must be an integer from -64 to 63") }
            guard isConfirmed(params) else { return fail("confirmation_required", "pan changes the mix: call again with confirmed: true") }
            o["before"] = raw()
            await stepTo(v, limit: 140)
            o["after"] = raw()
            return raw() == v ? ok(o) : unverified(o.merging(["hint": "the pan knob stopped at another value"]) { $1 })
        }
        func db(_ r: Double) -> Any {
            guard r >= 0, Int(r) < faderLaw.count else { return NSNull() }
            let v = faderLaw[Int(r)]
            return v.isInfinite ? "-inf" : v
        }
        guard !raw().isNaN, num(slider, kAXMaxValueAttribute) == Double(faderLaw.count - 1) else {
            return fail("fader_scale_unknown", "this fader does not have the measured 0..233 scale: level not set")
        }
        guard params["db"] != nil else { return ok(o.merging(["db": db(raw())]) { $1 }) }
        let wantedText = params["db"]?.stringValue?.lowercased() ?? ""
        let target: Double
        if wantedText.contains("inf") { target = -Double.infinity }
        else if let v = doubleParamOrNil(params, "db"), (-96...6).contains(v) { target = v }
        else { return fail("invalid_params", "db must be a number from -96 to +6, or '-inf'") }
        guard isConfirmed(params) else { return fail("confirmation_required", "fader changes the mix: call again with confirmed: true") }
        // Cran le plus proche de la cible dans la loi mesurée.
        let goal = target.isInfinite ? 0 : (1..<faderLaw.count).min { abs(faderLaw[$0] - target) < abs(faderLaw[$1] - target) } ?? 173
        o["before_db"] = db(raw())
        await stepTo(Double(goal), limit: 260)
        o["after_db"] = db(raw())
        o["requested_db"] = target.isInfinite ? "-inf" : target as Any
        return raw() == Double(goal) ? ok(o) : unverified(o.merging(["hint": "the fader stopped before the target position"]) { $1 })
    }

    static func automationModeCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "strip", "name")
        let track = intParamOrNil(params, "track")
        let mode = stringParam(params, "mode")
        let modes = ["Read", "Touch", "Latch", "Write"]
        guard !name.isEmpty || track != nil else { return fail("invalid_params", "automation_mode requires strip (exact name) or track (mixer index), and mode: Read | Touch | Latch | Write (without mode it reads)") }
        func group(_ strip: AXUIElement) -> AXUIElement? { children(strip).first { str($0, kAXRoleAttribute) == "AXGroup" && str($0, kAXDescriptionAttribute).localizedCaseInsensitiveContains("automation") } }
        func current(_ g: AXUIElement) -> String { String(str(g, kAXDescriptionAttribute).components(separatedBy: ",").first ?? "") }
        var strips = stripsIn(window: main)
        var (found, problem) = pickStrip(strips, name: name, track: track)
        var o: [String: Any] = ["tool": toolName, "command": "automation_mode"]
        if mode.isEmpty {
            guard let strip = found, let g = group(strip) else { return fail(strips.isEmpty ? "mixer_not_visible" : "strip_not_found", found == nil ? problem : "that strip shows no automation control") }
            return ok(o.merging(["strip": str(strip, kAXDescriptionAttribute), "mode": current(g)]) { $1 })
        }
        guard let wanted = modes.first(where: { $0.caseInsensitiveCompare(mode) == .orderedSame }) else { return fail("invalid_params", "mode must be Read | Touch | Latch | Write") }
        guard isConfirmed(params) else { return fail("confirmation_required", "automation_mode changes how the track reads or writes automation: call again with confirmed: true") }
        // Le bouton du menu doit être visible : sinon, Mixer en fenêtre séparée (même parade que mute / solo).
        var mixerWindow: AXUIElement? = nil
        var openedByUs = false
        var button = found.flatMap(group).flatMap { g in children(g).first { str($0, kAXDescriptionAttribute) == "list" } }
        if button == nil || !isVisibleInWindow(button!) {
            let mainNames = strips.map { str($0, kAXDescriptionAttribute) }
            mixerWindow = windows(app).first { isOwnMixerWindow($0, main: main) }
            if mixerWindow == nil, let barRef = attr(app, kAXMenuBarAttribute),
               let item = findTitled(menuItems(ax(barRef)), "Window").flatMap(submenuOf).flatMap({ findTitled(menuItems($0), "Open Mixer") }) {
                press(item)
                for _ in 0..<30 {
                    try? await Task.sleep(for: .milliseconds(100))
                    mixerWindow = windows(app).first { isOwnMixerWindow($0, main: main) }
                    if let mw = mixerWindow, !stripsIn(window: mw).isEmpty { break }
                }
                openedByUs = mixerWindow != nil
            }
            guard let mw = mixerWindow else { return fail("mixer_window_unavailable", "the automation control is not visible and the separate Mixer window did not open") }
            try? await Task.sleep(for: .milliseconds(300))
            strips = stripsIn(window: mw)
            if track != nil, !mainNames.isEmpty, mainNames != strips.map({ str($0, kAXDescriptionAttribute) }) {
                if openedByUs, let close = attr(mw, kAXCloseButtonAttribute) { press(ax(close)) }
                return fail("strip_order_mismatch", "the separate Mixer window does not list the same strips as the main window: address the strip by name")
            }
            (found, problem) = pickStrip(strips, name: name, track: track)
            button = found.flatMap(group).flatMap { g in children(g).first { str($0, kAXDescriptionAttribute) == "list" } }
        }
        func closeIfOpened() async {
            if openedByUs, let mw = mixerWindow { await closeWindow(mw) }
        }
        guard let strip = found, let g = group(strip), let button, isVisibleInWindow(button) else {
            await closeIfOpened()
            return fail(found == nil ? "strip_not_found" : "control_not_visible", found == nil ? problem : "the automation menu of that strip is not visible")
        }
        o["strip"] = str(strip, kAXDescriptionAttribute); o["before"] = current(g)
        if current(g) != wanted {
            if await keyboardBusy() { await closeIfOpened(); return fail("user_busy", busyHint) }
            press(button)
            var found = await visibleMenu(near: button, app: app)
            if found == nil { found = await openedMenu(near: button, app: app) }   // ce menu n'est pas toujours rattaché au bouton
            guard let menu = found else { await closeIfOpened(); return fail("menu_open_failed", "the automation mode menu did not open (look at the screen)") }
            guard let item = findTitled(menuItems(menu), wanted), (attr(item, kAXEnabledAttribute) as? Bool) != false else {
                await cancelMenu(menu, app: app); await closeIfOpened()
                return fail("mode_not_found", "'\(wanted)' is not available in that menu")
            }
            press(item)
            try? await Task.sleep(for: .milliseconds(450))
        }
        let after = group(strip).map(current) ?? ""
        await closeIfOpened()
        o["after"] = after
        return after == wanted ? ok(o) : unverified(o.merging(["hint": "the strip did not read back the requested mode"]) { $1 })
    }

    // MARK: - cycle, tempo

    static func cycleRegion(_ main: AXUIElement) -> AXUIElement? {
        collectLimited(main, maxDepth: 13) { str($0, kAXRoleAttribute) == "AXLayoutItem" && str($0, kAXDescriptionAttribute) == "cycle region" }.first
    }

    static func cycleState(_ main: AXUIElement) -> [String: Any] {
        var o: [String: Any] = [:]
        if let box = controlBar(main, "Cycle", roles: ["AXCheckBox"]) { o["cycle_on"] = (attr(box, kAXValueAttribute) as? Int) == 1 }
        if let c = cycleRegion(main), let s = timelineScale(main) {
            let f = frameOf(c)
            o["start_bar"] = (Double(1 + (f.minX - s.barOneX) / s.perBar) * 100).rounded() / 100
            o["end_bar"] = (Double(1 + (f.maxX - s.barOneX) / s.perBar) * 100).rounded() / 100
        }
        return o
    }

    static func cycleCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        var o: [String: Any] = ["tool": toolName, "command": "cycle"]
        let on = boolParamOrNil(params, "on")
        let fromSelection = boolParamOrNil(params, "selection") ?? false
        let start = doubleParamOrNil(params, "start"), end = doubleParamOrNil(params, "end")
        let wantsEdges = params["start"] != nil || params["end"] != nil
        // Aucune clé inconnue n'est acceptée en silence (12/11/2026 : start_bar / end_bar ignorés, réponse « verified »).
        let strangers = params.keys.filter { !["on", "selection", "start", "end", "confirmed"].contains($0) }.sorted()
        guard strangers.isEmpty else {
            return fail("invalid_params", "cycle does not take \(strangers.joined(separator: ", ")): use on, selection, or start and end (bars). Nothing done")
        }
        guard on != nil || fromSelection || wantsEdges else { return ok(o.merging(cycleState(main)) { $1 }) }
        // Tout est validé AVANT le premier geste (revue du 10/11/2026) : aucun changement partiel sur une erreur de paramètre.
        if wantsEdges {
            guard let s = start, let e = end, s >= 1, e > s, e <= 10000 else { return fail("invalid_params", "give both start and end (bars, 1 <= start < end <= 10000)") }
            guard !fromSelection else { return fail("invalid_params", "give either selection: true or start / end, not both") }
        }
        guard isConfirmed(params) else { return fail("confirmation_required", "cycle changes the cycle area: call again with confirmed: true") }
        o["before"] = cycleState(main)
        var changed = false
        /// Après un premier changement, un échec n'est plus un simple refus : on rend l'état avant / après.
        func stop(_ code: String, _ hint: String) -> CallTool.Result {
            guard changed else { return fail(code, hint) }
            return unverified(o.merging(["error": code, "after": cycleState(main),
                                         "hint": hint + ". The cycle was ALREADY changed by this call: compare before / after."]) { $1 })
        }
        if fromSelection {
            guard let barRef = attr(app, kAXMenuBarAttribute),
                  let item = findTitled(menuItems(ax(barRef)), "Navigate").flatMap(submenuOf).flatMap({ findTitled(menuItems($0), "Set Rounded Locators by Selection and Enable Cycle") }),
                  (attr(item, kAXEnabledAttribute) as? Bool) != false else {
                return fail("menu_item_not_found", "'Navigate > Set Rounded Locators by Selection and Enable Cycle' is not available (nothing selected?)")
            }
            press(item); changed = true
            try? await Task.sleep(for: .milliseconds(500))
        }
        if let s = start, let e = end {
            // Le cycle doit être affiché pour être tiré par ses bords.
            if let box = controlBar(main, "Cycle", roles: ["AXCheckBox"]), (attr(box, kAXValueAttribute) as? Int) != 1 {
                press(box); changed = true
                try? await Task.sleep(for: .milliseconds(400))
            }
            guard let scale0 = timelineScale(main) else { return stop("no_timeline_scale", "no visible region with whole-bar boundaries to measure the timeline: select a region and use selection: true instead") }
            guard let c0 = cycleRegion(main) else { return stop("cycle_not_found", "the cycle area is not visible in the ruler") }
            // Ordre des deux bords : celui qui s'éloigne d'abord, pour ne jamais croiser l'autre.
            let rightFirst = scale0.barOneX + CGFloat(s - 1) * scale0.perBar >= frameOf(c0).maxX - 1
            for edge in rightFirst ? ["end", "start"] : ["start", "end"] {
                // Calme d'abord, mesure ensuite : rien n'est mesuré avant une attente.
                if await userBusy() { return stop("user_busy", "the user is typing or clicking: no mouse gesture is made now") }
                guard let scale = timelineScale(main), let c = cycleRegion(main) else { return stop("cycle_not_found", "the cycle area or the timeline scale is no longer readable") }
                let f = frameOf(c)
                let wantedX = scale.barOneX + CGFloat((edge == "end" ? e : s) - 1) * scale.perBar
                let from = CGPoint(x: edge == "end" ? f.maxX - 2 : f.minX + 2, y: f.midY)
                let to = CGPoint(x: wantedX, y: f.midY)
                if abs(to.x - from.x) < 3 { continue }
                if let refuse = await verifiedMouse(app: app, target: c, frame: f, start: from, gesture: .drag(to: to)) {
                    let why = refusalInfo(refuse)
                    return changed ? stop(why.code, "the \(edge) edge of the cycle was not dragged: \(why.hint)") : refuse
                }
                changed = true
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        if let on, let box = controlBar(main, "Cycle", roles: ["AXCheckBox"]), ((attr(box, kAXValueAttribute) as? Int) == 1) != on {
            press(box); changed = true
            try? await Task.sleep(for: .milliseconds(400))
        }
        let after = cycleState(main)
        o["after"] = after
        var good = true
        if let on { good = good && (after["cycle_on"] as? Bool) == on }
        if fromSelection, on != false { good = good && (after["cycle_on"] as? Bool) == true }
        if let s = start, let e = end {
            good = good && abs(((after["start_bar"] as? Double) ?? -99) - s) <= 0.13 && abs(((after["end_bar"] as? Double) ?? -99) - e) <= 0.13
        }
        return good ? ok(o) : unverified(o.merging(["hint": "the cycle did not read back as requested (snap, or the ruler scale could not be measured)"]) { $1 })
    }

    static func tempoCommand(main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        guard let slider = controlBar(main, "Tempo", roles: ["AXSlider"]) else { return fail("control_not_found", "the Tempo display was not found in the control bar") }
        // Logic rend le tempo en simple précision (108.61689758… pour 108,6169) : on le lit à ses quatre décimales.
        func value() -> Double { num(slider, kAXValueAttribute).map { ($0 * 10000).rounded() / 10000 } ?? .nan }
        guard !value().isNaN else { return fail("logic_unreadable", "the Tempo display could not be read (Logic busy?): nothing done, try again") }
        var o: [String: Any] = ["tool": toolName, "command": "tempo", "before": value()]
        guard params["bpm"] != nil else { return ok(["tool": toolName, "command": "tempo", "bpm": value()]) }
        guard let asked = doubleParamOrNil(params, "bpm"), (5...990).contains(asked) else {
            return fail("invalid_params", "bpm must be a number from 5 to 990 (up to 4 decimals, e.g. 123.63)")
        }
        // Tempo décimal (06/12/2026) : un fichier venu d'ailleurs (un stem, une chanson générée) est rarement à un tempo entier.
        let bpm = (asked * 10000).rounded() / 10000
        guard isConfirmed(params) else { return fail("confirmation_required", "tempo changes the project tempo: call again with confirmed: true") }
        // L'afficheur de la barre de contrôle n'accepte que des entiers par l'Accessibilité (mesuré le 06/12/2026 sur Logic 13 :
        // 123,63 écrit, 123 relu). Un tempo décimal passe par la Tempo List, où chaque décimale a son curseur : c'est
        // l'événement de la mesure 1, qui EST le tempo du projet. Même chemin quand le tempo COURANT a des décimales : l'afficheur
        // ne change que la partie entière et les garderait (124 demandé depuis 98,6062 : 123,6062 relu).
        if bpm != bpm.rounded() || abs(value() - value().rounded()) > 0.00005 {
            guard let app = Logic.app() else { return fail("logic_not_running", "Logic Pro is not running or not reachable through Accessibility") }
            let set = await tempoEventCommand(app: app, main: main, params: ["action": .string("set"), "bar": .int(1), "bpm": .double(bpm), "confirmed": .bool(true)])
            o["after"] = value()
            o["set_through"] = "Tempo List"
            if set.isError == true {
                let r = resultObject(set)
                return unverified(o.merging(["hint": "the decimal tempo was not confirmed in the Tempo List: " + ((r["hint"] as? String) ?? (r["error"] as? String) ?? "see tempo_event {}")]) { $1 })
            }
            if let events = resultObject(set)["after"] as? [[String: Any]], let first = events.first, let read = first["bpm"] as? Double { o["after"] = read }
            return ok(o)
        }
        AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, NSNumber(value: bpm))
        try? await Task.sleep(for: .milliseconds(250))
        var n = 0
        while value() != bpm, n < 1000 {   // si l'écriture n'avance que d'un cran, on répète
            let c = value()
            AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, NSNumber(value: bpm))
            try? await Task.sleep(for: .milliseconds(15))
            if value() == c { break }
            n += 1
        }
        o["after"] = value()
        return value() == bpm ? ok(o) : unverified(o.merging(["hint": "the Tempo display stopped at another value"]) { $1 })
    }
}
