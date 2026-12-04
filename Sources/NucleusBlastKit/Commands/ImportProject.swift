import AppKit
import ApplicationServices
import Foundation
import MCP

/// Importer les pistes d'un autre projet Logic
/// (contenu, plug-ins, sends, entrées/sorties) par File > Import > Logic Projects…. Le panneau de fichiers est parcouru par
/// l'Accessibilité (aucune frappe), puis la vue « Track Import » du volet All Files est lue.
///
/// ÉTAT : essai NON inscrit au registre (aucune commande ne l'appelle). Mesuré le 12/11/2026 : la vue s'affiche en 2,3 s, mais un
/// Track Stack n'y est qu'une ligne et ses sous-pistes ne suivent pas ; les templates passent donc par `template` (copie d'un
/// projet modèle). Gardé pour un futur import de pistes à plat (cases Content / Plug-ins / Sends / I/O par ligne, bouton Add).
extension Nucleus {
    /// Étape 1 : ouvre le projet source dans la vue Track Import et la décrit. Rien n'est encore ajouté au projet.
    static func importProjectOpen(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let path = (stringParam(params, "path") as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), path.hasSuffix(".logicx") else { return fail("invalid_params", "import_project needs path: absolute path of a .logicx project") }
        guard FileManager.default.fileExists(atPath: path) else { return fail("file_not_found", "no project at \(path)") }
        let started = Date()
        guard let leaf = await importMenuItem(app, prefix: "Logic Projects") else {
            return fail("menu_not_found", "File > Import > Logic Projects… was not found")
        }
        press(leaf)
        var panel: AXUIElement?
        for _ in 0..<60 { try? await Task.sleep(for: .milliseconds(100)); if let p = filePanel(app) { panel = p; break } }
        guard let panel else { return alertReport(app, stage: "after_menu", command: "import_project") ?? fail("panel_not_found", "the project import panel did not appear") }
        let panelAt = Date().timeIntervalSince(started)
        switch await navigateAndCommit(app: app, panel: panel, path: path) {
        case .failure(let code, let hint): return fail(code, hint)
        case .success: break
        }
        let committedAt = Date().timeIntervalSince(started)
        if let report = alertReport(app, stage: "after_import", command: "import_project", extra: ["path": path]) { return report }
        // La vue Track Import : un bouton « Add » apparaît dans la fenêtre principale.
        var add: AXUIElement?
        for _ in 0..<50 {
            try? await Task.sleep(for: .milliseconds(100))
            add = descendants(main, maxDepth: 14) { str($0, kAXRoleAttribute) == "AXButton" && str($0, kAXTitleAttribute) == "Add" }.first
            if add != nil { break }
        }
        var o: [String: Any] = ["tool": toolName, "command": "import_project", "path": path,
                                "seconds_at": ["panel": round(panelAt * 10) / 10, "committed": round(committedAt * 10) / 10,
                                               "view": round(Date().timeIntervalSince(started) * 10) / 10]]
        guard add != nil else {
            o["hint"] = "the project was chosen but the Track Import view (button Add) was not found: check on screen"
            return unverified(o)
        }
        o["view"] = "Track Import"
        return ok(o)
    }
}
