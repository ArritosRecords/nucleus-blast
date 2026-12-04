import AppKit
import ApplicationServices
import Foundation
import MCP

/// Après la réponse : Logic qui repasse devant tout seul (11/11/2026).
///
/// Constat : la nouvelle chanson s'ouvre en plein écran et recouvre le terminal. Après ouverture, il faut remettre
/// le terminal devant, pour éviter à l'utilisateur d'aller le chercher pour sa commande suivante. Mesuré : un projet
/// continue de charger APRÈS la fin de l'appel et Logic se met devant quand il a fini, alors que le filet de fin d'appel
/// (1,5 s) est passé ; l'appel suivant voyait Logic devant, le prenait pour l'app de l'utilisateur et ne rendait plus rien.
///
/// Après une commande qui ouvre, crée ou ferme un projet, on surveille donc encore un moment : si Logic repasse devant SANS
/// geste de l'utilisateur, l'app d'avant revient devant. Un clic, ou la touche Commande tenue (Cmd-Tab), au moment où Logic
/// passe devant = le choix de l'utilisateur : on s'arrête. Trois remises au plus par surveillance, pour ne jamais lutter.
/// L'appel suivant arrête la surveillance et, si Logic est passé devant tout seul entre-temps, rend l'app d'avant.
final class FrontWatch: @unchecked Sendable {
    static let shared = FrontWatch()

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var pid: pid_t = 0
    private var until = Date.distantPast
    private var userChoseLogic = false

    /// Durée de la surveillance après une commande qui charge un projet (un gros projet met plusieurs dizaines de secondes).
    static let afterProjectChange: Double = 45
    static let maxReturns = 3

    func start(previous: NSRunningApplication?, seconds: Double) {
        guard seconds > 0.5, let previous, !FrontWatch.isLogic(previous) else { return }
        let pid = previous.processIdentifier
        let end = Date().addingTimeInterval(seconds)
        lock.lock()
        task?.cancel()
        self.pid = pid
        until = end
        userChoseLogic = false
        task = Task.detached { [weak self] in await self?.run(pid: pid, until: end) }
        lock.unlock()
        Nucleus.mouseDebug("frontWatch: watching for \(Int(seconds)) s, app to protect = \(previous.localizedName ?? "?")")
    }

    /// Au début d'un appel : arrête la surveillance. Rend l'app protégée et la fin prévue si la surveillance tenait encore
    /// (pas finie, pas de choix de l'utilisateur).
    func take() -> (app: NSRunningApplication, until: Date)? {
        lock.lock()
        defer { lock.unlock() }
        task?.cancel()
        task = nil
        let end = until
        until = .distantPast
        guard !userChoseLogic, Date() < end,
              let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
        return (app, end)
    }

    private func run(pid: pid_t, until: Date) async {
        guard let logic = Logic.app() else { return }
        var logicPid: pid_t = 0
        guard AXUIElementGetPid(logic, &logicPid) == .success else { return }
        var lastPoll = Date()
        var returns = 0
        while Date() < until {
            try? await Task.sleep(for: .milliseconds(300))
            if Task.isCancelled { return }
            if Nucleus.logicIsActive(logic, pid: logicPid) {
                if FrontWatch.userGesture(since: lastPoll) {
                    markUserChoseLogic()
                    Nucleus.mouseDebug("frontWatch: the user clicked or held Command as Logic came forward: stop")
                    return
                }
                guard returns < FrontWatch.maxReturns,
                      let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
                returns += 1
                Nucleus.mouseDebug("frontWatch: Logic came to the front by itself, activating \(app.localizedName ?? "?") (\(returns))")
                app.activate(options: [])
            }
            lastPoll = Date()
        }
    }

    private func markUserChoseLogic() {
        lock.withLock { userChoseLogic = true }
    }

    /// Un clic depuis `date`, ou la touche Commande tenue maintenant (sélecteur d'apps).
    static func userGesture(since date: Date) -> Bool {
        let sinceClick = [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
        if sinceClick <= Date().timeIntervalSince(date) + 0.05 { return true }
        return CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand)
    }

    static func isLogic(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier?.lowercased().contains("logic") == true
    }

    /// Les commandes qui peuvent ouvrir, créer, fermer ou changer de projet (ou lancer Logic) : celles après lesquelles
    /// Logic peut se mettre devant une fois la réponse partie.
    static func mayChangeProject(_ arguments: [String: Value]) -> Bool {
        let command = (arguments["command"]?.stringValue ?? "").lowercased()
        let params = arguments["params"]?.objectValue ?? [:]
        let action = (params["action"]?.stringValue ?? "").lowercased()
        switch command {
        case "project": return !action.isEmpty && action != "read" && action != "save"
        case "dialog": return action == "press"
        case "app": return !action.isEmpty && action != "read"
        case "batch":
            return (params["steps"]?.arrayValue ?? []).contains { step in
                guard let object = step.objectValue else { return false }
                return mayChangeProject(["command": object["command"] ?? .null,
                                         "params": object["params"] ?? .object(object.filter { $0.key != "command" })])
            }
        default: return false
        }
    }
}
