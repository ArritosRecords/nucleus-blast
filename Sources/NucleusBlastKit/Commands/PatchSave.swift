import AppKit
import ApplicationServices
import Foundation
import MCP

/// Garder le SON d'une piste (instrument, effets, réglages) comme
/// patch de la Bibliothèque, et poser chez l'utilisateur le patch qui accompagne un bloc de template.
///
/// Mesuré le 13/11/2026 sur Logic 12.3.1 :
///  - le bouton « Save… » en bas de la Bibliothèque ouvre « Save Patch as… », déjà placé dans le dossier des patches de
///    l'utilisateur (menu Where = « Instrument ») ; le nom s'écrit dans « Save As » sans frappe ;
///  - le patch est un dossier `<nom>.patch` (data.plist, #Root.cst, com.apple.musicapps.metadata.plist) ;
///  - rechargé sur une piste neuve, il ramène toute la chaîne d'effets (Channel EQ, ChromaGlow, Limiter + le Tape Delay ajouté) ;
///  - un patch COPIÉ par fichier dans ce dossier est vu par Logic tout de suite, sans redémarrage, sous le nom de son dossier.
extension Nucleus {
    /// Le dossier des patches d'instrument de l'utilisateur (celui que montre « Save Patch as… »).
    static var userPatchFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/Audio Music Apps/Patches/Instrument", isDirectory: true)
    }

    /// Un nom de patch acceptable : du texte simple, sans séparateur de chemin, ni point en tête, 80 caractères au plus.
    static func patchNameProblem(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == name else { return "the patch name is empty or starts / ends with a space" }
        guard name.count <= 80 else { return "the patch name is longer than 80 characters" }
        guard !name.contains("/"), !name.contains(":"), !name.contains("\\"), !name.hasPrefix("."), !name.contains("..") else {
            return "the patch name cannot contain / : \\ or '..', nor start with a dot"
        }
        guard name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return "the patch name holds a control character" }
        return nil
    }

    /// Ce qu'un dossier de patch a le droit de contenir quand il vient d'un template (donc peut-être d'un tiers) : des fichiers
    /// de réglages, rien d'autre. Rend nil si le dossier est acceptable.
    static func patchBundleProblem(_ bundle: URL) -> String? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: bundle.path, isDirectory: &isDir), isDir.boolValue else { return "the patch folder is missing" }
        // Le dossier lui-même n'est pas un lien, et il ne sort pas du dossier qui le contient.
        guard (try? bundle.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return "the patch folder is a link" }
        let allowed: Set<String> = ["cst", "plist", "pst", "aupreset"]
        guard let walker = fm.enumerator(at: bundle, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey], options: []) else {
            return "the patch folder cannot be read"
        }
        var files = 0, bytes = 0, hasData = false
        for case let item as URL in walker {
            guard let v = try? item.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey]) else { return "an item of the patch cannot be read" }
            if v.isSymbolicLink == true { return "the patch holds a link (\(item.lastPathComponent)): refused" }
            if walker.level > 3 { return "the patch folder is nested too deep" }
            if v.isDirectory == true { continue }
            guard v.isRegularFile == true else { return "the patch holds something that is not a plain file (\(item.lastPathComponent))" }
            if item.lastPathComponent == ".DS_Store" { continue }
            guard allowed.contains(item.pathExtension.lowercased()) else { return "the patch holds a file that is not a setting (\(item.lastPathComponent)): only .cst, .plist, .pst, .aupreset" }
            files += 1
            bytes += v.fileSize ?? 0
            if walker.level == 1, item.lastPathComponent == "data.plist" { hasData = true }
            if files > 400 || bytes > 20_000_000 { return "the patch is too large (more than 400 files or 20 MB)" }
        }
        return hasData ? nil : "the patch folder has no data.plist: it is not a Logic patch"
    }

    /// Pose le patch d'un template dans le dossier des patches de l'utilisateur, s'il n'y est pas déjà. Jamais d'écrasement :
    /// un patch du même nom déjà présent est laissé tel quel (et c'est lui qui sera chargé). Rend (installé, problème).
    static func installTemplatePatch(named name: String, from templates: URL, to destinationFolder: URL = userPatchFolder) -> (installed: Bool, problem: String?) {
        if let problem = patchNameProblem(name) { return (false, problem) }
        let fm = FileManager.default
        let target = destinationFolder.appendingPathComponent(name + ".patch", isDirectory: true)
        if fm.fileExists(atPath: target.path) { return (false, nil) }
        let source = templates.appendingPathComponent(name + ".patch", isDirectory: true)
        guard fm.fileExists(atPath: source.path) else { return (false, nil) }   // pas de patch livré : un patch d'usine, sans doute
        // La source est bien DANS le dossier des templates, liens résolus (un lien vers ailleurs est refusé plus bas aussi).
        guard source.resolvingSymlinksInPath().deletingLastPathComponent().path == templates.resolvingSymlinksInPath().path else {
            return (false, "the patch of this template is not a plain folder of the templates folder")
        }
        if let problem = patchBundleProblem(source) { return (false, problem) }
        do {
            try fm.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: target)
        } catch { return (false, "the patch could not be copied to \(target.path): \(error.localizedDescription)") }
        return (true, nil)
    }

    /// patch_save {name, index? | track_name?, confirmed} : enregistre le son de la piste (sélectionnée par la commande) comme
    /// patch utilisateur. Rien n'est écrasé ; la piste, ses régions et le projet ne changent pas.
    static func patchSaveCommand(params: [String: Value]) async -> CallTool.Result {
        let usage = "patch_save {name: 'My Pad', index?: track list position | track_name?: 'Pad', confirmed: true}"
        let name = stringParam(params, "name", "patch")
        if let problem = patchNameProblem(name) { return fail("invalid_params", problem + ". " + usage) }
        let target = userPatchFolder.appendingPathComponent(name + ".patch", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            return fail("file_exists", "a patch named '\(name)' already exists (\(target.path)): nothing is ever overwritten, choose another name")
        }
        guard isConfirmed(params) else { return fail("confirmation_required", "patch_save writes a patch in the user Library: call again with confirmed: true") }
        guard let app = Logic.app(), let main = Logic.mainWindow() else { return fail("logic_not_running", "Logic Pro is not running or its main window is not reachable") }
        AXUIElementSetMessagingTimeout(app, 1.5)
        if let report = alertReport(app, stage: "before_patch_save", command: "patch_save") { return report }
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: nothing was opened, nothing saved") }

        // 1. La piste dont on garde le son : sélectionnée ici, seule, et relue.
        if params["index"] != nil || params["number"] != nil || params["track_name"] != nil {
            var sel: [String: Value] = [:]
            if let v = params["index"] { sel["index"] = v }
            if let v = params["number"] { sel["number"] = v }
            if let v = params["track_name"] { sel["name"] = v }
            let selection = await trackSelectCommand(app: app, main: main, params: sel)
            guard selection.isError != true else { return selection }
        }
        let selected = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
            .map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }
        guard selected.count == 1 else {
            return fail("selection_not_single", "\(selected.count) tracks are selected: give index or track_name so that exactly one track is saved")
        }
        var o: [String: Any] = ["tool": toolName, "command": "patch_save", "track": selected[0], "name": name]

        // 2. Ce qui ouvre le panneau « Save Patch as… ». Logic 12 : le bouton « Save… » de la Bibliothèque. Logic 13 (mesuré le
        // 15/11/2026) : le menu « More » (…) sous la table du Browser, article « Save Patch for Selected Track… » ; ce menu est un
        // enfant du groupe « soundLibrary/LocalMenuBar », pas une fenêtre. Le panneau qui s'ouvre est le même.
        var restoreLibrary: () async -> Void = {}
        var opener: AXUIElement? = nil
        if Logic.isVersion13OrLater {
            let shown = await showBrowser13(main)
            restoreLibrary = { if shown.openedByUs { hideBrowser13(main) } }
            guard let zone = shown.zone, let more = browser13Parts(zone).more else {
                await restoreLibrary(); return fail("control_not_found", "the Logic 13 Browser or its More (…) button was not found")
            }
            press(more)
            var menu: AXUIElement? = nil
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(100))
                if let bar = browser13Parts(zone).localMenuBar, let m = children(bar).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) { menu = m; break }
            }
            let item = menu.flatMap { m in children(m).first { str($0, kAXTitleAttribute).hasPrefix("Save Patch for Selected Track") } }
            guard let item else {
                if let menu { _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
                else if let focused = element(app, kAXFocusedUIElementAttribute), str(focused, kAXRoleAttribute) == "AXMenuItem" {
                    // Un menu ouvert ailleurs capterait les frappes de l'utilisateur : Échap au seul processus Logic.
                    var pid: pid_t = 0
                    if AXUIElementGetPid(app, &pid) == .success { postKey(pid, 53) }
                }
                await restoreLibrary(); return fail("control_not_found", "the Browser's More menu has no 'Save Patch for Selected Track…' item")
            }
            guard (attr(item, kAXEnabledAttribute) as? Bool) != false else {
                if let menu { _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
                await restoreLibrary(); return fail("save_disabled", "'Save Patch for Selected Track…' is disabled for this track (nothing to save as a patch)")
            }
            opener = item
        } else {
            func libraryShown() -> Bool { (controlBar(main, "Library", roles: ["AXCheckBox"]).flatMap { attr($0, kAXValueAttribute) as? Int } ?? 0) == 1 }
            let libraryWasShown = libraryShown()
            if !libraryWasShown { _ = await panelCommand(main: main, params: ["name": .string("Library"), "on": .bool(true)]) }
            restoreLibrary = { if !libraryWasShown { _ = await panelCommand(main: main, params: ["name": .string("Library"), "on": .bool(false)]) } }
            func saveButton() -> AXUIElement? {
                guard let now = Logic.mainWindow() else { return nil }
                return descendants(now, maxDepth: 8) { str($0, kAXRoleAttribute) == "AXGroup" && str($0, kAXDescriptionAttribute) == "Library" }
                    .lazy.flatMap { descendants($0, maxDepth: 6) { str($0, kAXRoleAttribute) == "AXButton" && str($0, kAXTitleAttribute) == "Save…" } }.first
            }
            var button: AXUIElement? = nil
            for _ in 0..<20 { if let b = saveButton() { button = b; break }; try? await Task.sleep(for: .milliseconds(100)) }
            guard let button else { await restoreLibrary(); return fail("control_not_found", "the Save… button of the Library was not found") }
            guard (attr(button, kAXEnabledAttribute) as? Bool) != false else {
                await restoreLibrary(); return fail("save_disabled", "the Library's Save… button is disabled for this track (nothing to save as a patch)")
            }
            opener = button
        }
        func panel() -> AXUIElement? {
            (sheets(app) + windows(app)).first { w in
                str(w, kAXTitleAttribute).hasPrefix("Save Patch") && dialogControls(w).contains { $0.kind == "field" && canon($0.label).hasPrefix("save as") }
            }
        }
        // Le panneau est modal : l'appui ne rend la main qu'à sa fermeture. Il part donc à part, et on guette le panneau.
        guard let opener else { await restoreLibrary(); return fail("control_not_found", "nothing opens the Save Patch panel") }
        let box = UncheckedElement(opener)
        Task.detached { _ = AXUIElementPerformAction(box.element, kAXPressAction as CFString) }
        var found: AXUIElement? = nil
        for _ in 0..<50 { try? await Task.sleep(for: .milliseconds(100)); if let p = panel() { found = p; break } }
        guard let panel = found else {
            await restoreLibrary()
            return alertReport(app, stage: "after_save_button", command: "patch_save") ?? fail("panel_not_found", "the 'Save Patch as…' panel did not open")
        }
        func cancelPanel() { _ = pressNamedButton(in: panel, ["Cancel"]) }
        // 3. Le panneau doit être dans le dossier des patches de l'utilisateur (c'est là qu'on relira le fichier).
        let folderShown = dialogControls(panel).first { $0.kind == "popup" && canon($0.label).hasPrefix("where") }?.value ?? ""
        o["panel_folder"] = folderShown
        guard folderShown == userPatchFolder.lastPathComponent else {
            cancelPanel(); await restoreLibrary()
            return fail("unexpected_folder", "the save panel shows the folder '\(folderShown)', not '\(userPatchFolder.lastPathComponent)' (the user patches): cancelled, nothing saved")
        }
        guard let field = dialogControls(panel).first(where: { $0.kind == "field" && canon($0.label).hasPrefix("save as") })?.element else {
            cancelPanel(); await restoreLibrary(); return fail("control_not_found", "the name field of the panel was not found: cancelled")
        }
        AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, name as CFTypeRef)
        for _ in 0..<6 { try? await Task.sleep(for: .milliseconds(50)); if str(field, kAXValueAttribute) == name { break } }
        guard str(field, kAXValueAttribute) == name else {
            cancelPanel(); await restoreLibrary()
            return fail("name_not_written", "the name field reads '\(str(field, kAXValueAttribute))': cancelled, nothing saved")
        }
        guard pressNamedButton(in: panel, ["Save"]) else { cancelPanel(); await restoreLibrary(); return fail("button_not_found", "the Save button was not found: cancelled") }
        // 4. Le patch, relu sur le disque. Une question de Logic (« existe déjà ») est rendue, jamais répondue.
        var written = false
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(100))
            if let report = alertReport(app, stage: "after_save", command: "patch_save") { await restoreLibrary(); return report }
            if FileManager.default.fileExists(atPath: target.appendingPathComponent("data.plist").path) { written = true; break }
        }
        await restoreLibrary()
        guard written else { return unverified(o.merging(["hint": "no patch was read at \(target.path) within 6 s"]) { $1 }) }
        o["path"] = target.path
        // Logic 13 renomme la piste au nom du patch qu'on vient d'enregistrer (« Studio Grand » devenue « NB Essai L13 Patch »,
        // mesuré le 15/11/2026) : on le dit, sans renommer derrière lui.
        if let now = Logic.trackHeaders(main).first(where: { (attr($0, kAXSelectedAttribute) as? Bool) ?? false })
            .map({ Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }), now != selected[0] {
            o["track_after"] = now
            o["track_note"] = "Logic renamed the track after the saved patch (it does so when the track still had the sound's name); rename it with track_rename if needed"
        }
        let files = (FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.lastPathComponent } ?? []).filter { $0 != ".DS_Store" }
        o["files"] = files.count
        // Les échantillons dont ce son a besoin, tels que Logic les note dans le patch (utile pour dire quel pack il faut).
        if let data = try? Data(contentsOf: target.appendingPathComponent("com.apple.musicapps.metadata.plist")),
           let meta = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let checks = meta["FileChecks"] as? [String] {
            o["needs"] = checks.map { ($0 as NSString).lastPathComponent }
        }
        return ok(o)
    }
}

/// Un élément d'Accessibilité passé à une tâche détachée (AXUIElement n'est pas marqué Sendable).
struct UncheckedElement: @unchecked Sendable {
    let element: AXUIElement
    init(_ element: AXUIElement) { self.element = element }
}
