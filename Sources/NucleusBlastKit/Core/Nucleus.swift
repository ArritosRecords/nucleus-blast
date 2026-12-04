import AppKit
import ApplicationServices
import Foundation
import MCP

/// Nucleus : l'espace de noms de toutes les commandes de Nucleus Blast.
///
/// Ce fichier porte le socle commun : la forme des réponses et la lecture de l'Accessibilité de macOS. Chaque domaine
/// (plug-ins, mixer, régions, menus, fichiers…) l'étend dans son propre fichier de `Commands/`.
///
/// Trois règles tiennent tout le code :
///   1. on relit ce qu'on vient de faire, et la réponse dit ce qui a été OBSERVÉ, jamais ce qui a été espéré ;
///   2. on ne prend jamais le clavier de l'utilisateur, et on lui rend l'application qu'il utilisait ;
///   3. un dialogue de Logic n'est jamais répondu à sa place.
enum Nucleus {
    // MARK: - Réponses

    /// Réussite relue : `success: true`, et `verified: true` sauf si la commande a dit le contraire.
    static func ok(_ o: [String: Any]) -> CallTool.Result {
        var o = o; o["success"] = true; if o["verified"] == nil { o["verified"] = true }
        return toolTextResult(json(o))
    }

    static func unverified(_ o: [String: Any]) -> CallTool.Result {
        var o = o; o["success"] = false; o["verified"] = false
        return toolTextResult(json(o), isError: true)
    }

    static func fail(_ code: String, _ hint: String) -> CallTool.Result {
        // « Logic absent » alors que Logic tourne SANS projet ouvert (fenêtre « Choose a Project », après un lancement ou un
        // Cancel) : l'agent de l'utilisateur ne voit pas l'écran, la réponse doit lui dire exactement quoi faire (11/11/2026).
        if code == "logic_not_running", let state = noProjectState() {
            return toolTextResult(json(["tool": toolName, "success": false, "verified": false, "error": "no_project_open", "hint": state]), isError: true)
        }
        return toolTextResult(json(["tool": toolName, "success": false, "verified": false, "error": code, "hint": hint]), isError: true)
    }

    /// Logic tourne mais aucun projet n'est ouvert : le message à rendre ; nil sinon.
    static func noProjectState() -> String? {
        guard Logic.running() != nil, let app = Logic.app(), Logic.projectWindows().isEmpty else { return nil }
        let chooser = windows(app).contains { str($0, "AXIdentifier") == "newProjectDialog" }
        return (chooser ? "Logic is running but no project is open: it shows its 'Choose a Project' window. " : "Logic is running but no project is open. ")
            + "Call project {action: 'new', type?: 'audio', count?: 12, name?: 'Song', in?: '~/Desktop', confirmed: true} to create one (tracks and save included), or project {action: 'open', path, confirmed: true}."
    }

    /// Un nombre non fini (NaN, infini : lecture d'Accessibilité ratée) ferait lever une exception à JSONSerialization, que
    /// `try?` n'attrape pas : le serveur tomberait. On le remplace par null (revue du 10/11/2026).
    static func jsonSafe(_ v: Any) -> Any {
        if let d = v as? [String: Any] { return d.mapValues(jsonSafe) }
        if let a = v as? [Any] { return a.map(jsonSafe) }
        if let x = v as? Double, !x.isFinite { return NSNull() }
        // Un Double de Swift s'écrit sous sa forme la plus courte (-9.3, pas -9.3000000000000007). Les nombres venus de
        // l'Accessibilité (NSNumber, booléens compris) ne sont pas touchés.
        if type(of: v) == Double.self, let x = v as? Double { return NSDecimalNumber(string: "\(x)") }
        if let x = v as? CGFloat, !x.isFinite { return NSNull() }
        if let x = v as? Float, !x.isFinite { return NSNull() }
        return v
    }

    static func json(_ o: [String: Any]) -> String {
        let o = jsonSafe(o)
        guard JSONSerialization.isValidJSONObject(o) else { return "{\"error\":\"encoding\",\"success\":false}" }
        guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{\"error\":\"encoding\"}" }
        return s
    }

    // MARK: - Lecture de l'Accessibilité

    static func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    static func str(_ e: AXUIElement, _ name: String) -> String {
        guard let v = attr(e, name) else { return "" }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    static func num(_ e: AXUIElement, _ name: String) -> Double? {
        (attr(e, name) as? NSNumber)?.doubleValue
    }

    /// Zones de l'interface que les parcours d'arbre ne traversent pas pendant la commande en cours. Mesuré le 15/11/2026 sur
    /// Logic Pro 13.0 : le « Browser » de la fenêtre principale (qui remplace la Bibliothèque et le navigateur de boucles du 12)
    /// expose environ 33 000 éléments d'Accessibilité, et le parcourir prend 100 s ; `project {}` dépassait 90 s. Seules les
    /// commandes qui travaillent DANS le Browser le traversent (voir `commandsInsideBrowser`).
    nonisolated(unsafe) static var skippedSubtrees: [AXUIElement] = []

    static func children(_ e: AXUIElement) -> [AXUIElement] {
        let all = (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        guard !skippedSubtrees.isEmpty else { return all }
        return all.filter { child in !skippedSubtrees.contains { CFEqual($0, child) } }
    }

    /// Les commandes qui ont besoin de lire ou de presser quelque chose dans le Browser de Logic 13 (sons, patches, boucles).
    static let commandsInsideBrowser: Set<String> = ["library", "instrument", "patch_save", "template"]

    /// À appeler avant chaque commande : met de côté le Browser de Logic 13, sauf pour les commandes qui y travaillent.
    static func prepareWalks(for command: String) {
        skippedSubtrees = []
        guard !commandsInsideBrowser.contains(command), let main = Logic.mainWindow() else { return }
        skippedSubtrees = ((attr(main, kAXChildrenAttribute) as? [AXUIElement]) ?? []).filter {
            str($0, kAXRoleAttribute) == "AXGroup" && str($0, kAXDescriptionAttribute) == "Browser"
        }
    }

    static func windows(_ app: AXUIElement) -> [AXUIElement] {
        (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    }

    static func firstChild(_ e: AXUIElement, role: String, desc: String) -> AXUIElement? {
        children(e).first { str($0, kAXRoleAttribute) == role && str($0, kAXDescriptionAttribute) == desc }
    }

    static func press(_ e: AXUIElement) {
        _ = AXUIElementPerformAction(e, kAXPressAction as CFString)
    }

    // MARK: - Lectures typées

    /// Un élément qui ne répond à rien : rendu à la place d'une valeur du mauvais type, pour ne jamais planter.
    static let inert: AXUIElement = AXUIElementCreateApplication(-1)

    /// La référence vue comme un élément d'Accessibilité ; `inert` si elle n'en est pas un.
    static func ax(_ ref: AnyObject) -> AXUIElement {
        CFGetTypeID(ref) == AXUIElementGetTypeID() ? (ref as! AXUIElement) : inert
    }

    /// Un attribut qui est lui-même un élément (parent, fenêtre, barre de menus, bouton de fermeture…).
    static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let ref = attr(e, name), CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    static func parent(_ e: AXUIElement) -> AXUIElement? { element(e, kAXParentAttribute) }

    static func menuBar(_ app: AXUIElement) -> AXUIElement? { element(app, kAXMenuBarAttribute) }

    /// Taille d'un élément à l'écran (zéro si illisible).
    static func sizeOf(_ e: AXUIElement) -> CGSize {
        var size = CGSize.zero
        if let ref = attr(e, kAXSizeAttribute), CFGetTypeID(ref) == AXValueGetTypeID() { AXValueGetValue(ref as! AXValue, .cgSize, &size) }
        return size
    }

    /// Coin haut gauche d'un élément à l'écran (zéro si illisible).
    static func pointOf(_ e: AXUIElement) -> CGPoint {
        var point = CGPoint.zero
        if let ref = attr(e, kAXPositionAttribute), CFGetTypeID(ref) == AXValueGetTypeID() { AXValueGetValue(ref as! AXValue, .cgPoint, &point) }
        return point
    }
}
