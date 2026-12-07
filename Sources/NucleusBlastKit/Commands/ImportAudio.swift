import AppKit
import ApplicationServices
import Foundation
import MCP

/// Importer un fichier audio dans l'arrangement (08/11/2026).
///
/// `import_audio {path, confirmed: true}` : pose un fichier audio (WAV, AIFF, CAF, MP3, M4A, FLAC)
/// dans l'arrangement, par File ▸ Import ▸ Audio File…, comme on le ferait à la main. Logic place le
/// fichier à la tête de lecture, sur la piste sélectionnée (ou sur une nouvelle piste audio).
///
/// AUCUNE FRAPPE, tout passe par l'Accessibilité (mesuré en direct le 08/11/2026, Creator Studio 12.3.1) :
///   - le menu est pressé (AXPress) ;
///   - la fenêtre « Open File » IGNORE les touches envoyées au seul processus Logic (« / » et Échap sans effet) :
///     on navigue donc comme à la souris, mais par l'Accessibilité : ligne de la barre latérale (AXSelected),
///     puis, dans la vue en colonnes, chaque dossier puis le fichier (AXSelectedChildren de la colonne) ;
///   - la sélection est RELUE (nom du fichier sélectionné + bouton Open actif) avant de presser Open ;
///   - un dialogue de Logic après l'import (tempo, fréquence d'échantillonnage…) n'est JAMAIS répondu à notre
///     place : on s'arrête et on rapporte son texte ;
///   - la région ajoutée est RELUE dans l'arrangement (avant / après) : la réponse dit ce qui a été vu.
/// En cas d'échec en cours de route, la fenêtre de choix est refermée par son bouton Cancel.
extension Nucleus {
    static let importAudioExtensions: Set<String> = ["wav", "wave", "aif", "aiff", "aifc", "caf", "mp3", "m4a", "flac"]
    static let filePanelCommitTitles: Set<String> = ["Import", "Open", "Add", "Choose", "Importer", "Ouvrir"]

    static func importAudioCommand(params: [String: Value]) async -> CallTool.Result {
        let rawPath = stringParam(params, "path", "file")
        let path = (rawPath as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else {
            return fail("invalid_params", "import_audio requires `path`: the absolute path of an audio file")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return fail("file_not_found", "no audio file at \(path)")
        }
        let ext = (path as NSString).pathExtension.lowercased()
        guard importAudioExtensions.contains(ext) else {
            return fail("unsupported_format", "'.\(ext)' is not an audio format this command imports ("
                + importAudioExtensions.sorted().joined(separator: ", ") + ")")
        }
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        // Règle (08/11/2026) : chanson NEUVE → « import » (le projet prend le tempo du fichier) ;
        // chanson DÉJÀ CONFIGURÉE → « keep » (Don't Import). Sans ce paramètre, le dialogue est rapporté, jamais répondu.
        let tempoChoice = stringParam(params, "tempo").lowercased()
        guard ["", "import", "keep"].contains(tempoChoice) else {
            return fail("invalid_params", "tempo must be 'import' (new song: take the file's tempo) or 'keep' (configured song: Don't Import)")
        }
        guard confirmed else {
            return fail("confirmation_required", "import_audio adds an audio region to the open project, at the playhead, "
                + "on the selected track (Logic may create a new audio track): call again with confirmed: true")
        }
        guard let app = Logic.app() else {
            return fail("logic_not_running", "Logic Pro is not running or not reachable through Accessibility")
        }
        AXUIElementSetMessagingTimeout(app, 2.0)
        if let report = alertReport(app, stage: "before_import") { return report }
        if filePanel(app) != nil {
            return fail("file_panel_already_open", "a file panel is already open in Logic: close it first")
        }
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let before = regionSnapshot()

        // 1. File ▸ Import ▸ Audio File… (Accessibilité, aucune frappe)
        guard var leaf = await importAudioMenuItem(app) else {
            return fail("menu_not_found", "File > Import > Audio File… was not found in Logic's menu bar")
        }
        // Logic ne revalide « Audio File… » qu'avec Logic DEVANT et le menu File OUVERT (mesuré le 15/11/2026 sur Logic 12 :
        // lu inactif derrière, et devant menu fermé, alors qu'une piste audio était sélectionnée ; actif menu ouvert). Si
        // l'article se lit inactif et que l'utilisateur ne tape pas, Logic passe devant un instant, File s'ouvre, et l'article est
        // pressé dans le menu ouvert s'il y est actif ; le premier plan est rendu aussitôt.
        var pressedInOpenMenu = false
        if (attr(leaf, kAXEnabledAttribute) as? Bool) == false, !(await userBusy(timeout: 5)),
           let bar = menuBar(app), let fileItem = children(bar).first(where: { ["File", "Fichier"].contains(str($0, kAXTitleAttribute)) }),
           let fileMenu = children(fileItem).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) {
            var logicPid: pid_t = 0
            AXUIElementGetPid(app, &logicPid)
            let previousFront = activePid(logicApp: app, logicPid: logicPid)
            _ = await focusLogic(app)
            try? await Task.sleep(for: .milliseconds(300))
            press(fileItem)
            try? await Task.sleep(for: .milliseconds(300))
            if let fresh = await importAudioMenuItem(app), (attr(fresh, kAXEnabledAttribute) as? Bool) != false {
                leaf = fresh
                press(fresh)
                pressedInOpenMenu = true
            } else {
                _ = AXUIElementPerformAction(fileMenu, kAXCancelAction as CFString)
                try? await Task.sleep(for: .milliseconds(150))
            }
            giveFrontBack(to: previousFront, logicPid: logicPid)
        }
        guard pressedInOpenMenu || (attr(leaf, kAXEnabledAttribute) as? Bool) != false else {
            return fail("menu_disabled", "File > Import > Audio File… is disabled: Logic enables it only while an AUDIO track is selected and a project is open (seen on Logic 12 and 13, 15/11/2026). Select an audio track with track_select, then import again")
        }
        if !pressedInOpenMenu { press(leaf) }
        var panel: AXUIElement?
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(100))
            if let p = filePanel(app) { panel = p; break }
        }
        guard let panel else {
            if let report = alertReport(app, stage: "after_menu") { return report }
            return fail("panel_not_found", "the Import Audio File panel did not appear within 6 s")
        }

        // 2. Navigation par l'Accessibilité, SANS AUCUNE FRAPPE (mesuré le 08/11/2026 : la fenêtre « Open File »
        //    ignore les touches envoyées au seul processus Logic ; en revanche la barre latérale accepte
        //    AXSelected sur une ligne, et chaque colonne (AXList dans AXContents) accepte AXSelectedChildren).
        let fileURL = URL(fileURLWithPath: path).standardizedFileURL
        let dirPath = fileURL.deletingLastPathComponent().path
        guard let root = sidebarRoot(panel, for: dirPath) else {
            await cancelFilePanel(app)
            return fail("no_sidebar_root", "no sidebar place of the file panel contains \(dirPath) (home, Desktop, Downloads, "
                + "Documents, Music, Applications or a mounted volume): move the file there. Panel closed, nothing imported")
        }
        AXUIElementSetAttributeValue(root.row, "AXSelected" as CFString, kCFBooleanTrue)
        let previousView = await setPanelView(panel, app: app, to: "Columns")
        let rest = String(dirPath.dropFirst(root.path.count)).split(separator: "/").map(String.init)
        let steps = rest + [fileURL.lastPathComponent]
        for (column, name) in steps.enumerated() {
            guard let hit = await waitColumnItem(panel, column: column, filename: name) else {
                if let previousView { await setPanelView(panel, app: app, to: previousView) }
                await cancelFilePanel(app)
                return fail("item_not_found", "'\(name)' did not appear in column \(column + 1) of the file panel "
                    + "(column view expected). Panel closed, nothing imported")
            }
            AXUIElementSetAttributeValue(hit.list, "AXSelectedChildren" as CFString, [hit.group] as CFArray)
        }

        // 3. Relecture de la sélection (vue Colonnes), vue de l'utilisateur remise, puis bouton d'import (Accessibilité)
        var selected = false
        for _ in 0..<50 {
            try? await Task.sleep(for: .milliseconds(100))
            if selectedFilename(panel, column: steps.count - 1) == norm(fileURL.lastPathComponent) { selected = true; break }
        }
        if let previousView { await setPanelView(panel, app: app, to: previousView) }
        var committedTitle: String?
        for _ in 0..<(selected ? 30 : 0) {
            guard let button = commitButton(panel), (attr(button, kAXEnabledAttribute) as? Bool) == true else { try? await Task.sleep(for: .milliseconds(100)); continue }
            committedTitle = str(button, kAXTitleAttribute)
            press(button)
            break
        }
        guard let committedTitle else {
            await cancelFilePanel(app)
            return fail("selection_not_confirmed", "the file was not shown as selected with an enabled Open/Import button within 7 s "
                + "(panel closed, nothing imported)")
        }
        // Un gros fichier, ou un fichier que Logic convertit à la fréquence du projet, garde la fenêtre ouverte bien plus de 6 s
        // (mesuré le 06/12/2026 : un WAV 48 kHz de 24 Mo sur un disque externe ; la fenêtre était refermée par Cancel et la
        // commande disait « échec » alors que la région arrivait). On attend jusqu'à 60 s, et dès qu'une alerte de Logic se
        // montre on la rend.
        var panelClosed = false
        var tempoAnswer: String?
        for tick in 0..<400 {
            try? await Task.sleep(for: .milliseconds(150))
            if tempoAnswer == nil, !tempoChoice.isEmpty, let answered = answerTempoDialog(app, choice: tempoChoice) {
                tempoAnswer = answered
                continue
            }
            if filePanel(app) == nil { panelClosed = true; break }
            if tick >= 40, tick % 7 == 0, alertReport(app, stage: "after_import_button") != nil { break }
        }
        guard panelClosed else {
            if let report = alertReport(app, stage: "after_import_button", extra: ["import_button": committedTitle, "path": path]) {
                return report
            }
            await cancelFilePanel(app)
            return fail("panel_still_open", "'\(committedTitle)' was pressed but the file panel stayed open: panel closed, check the arrangement")
        }

        // 4. Dialogue éventuel de Logic après l'import : jamais répondu à notre place (sauf le tempo, si `tempo` est donné)
        try? await Task.sleep(for: .milliseconds(400))
        if tempoAnswer == nil, !tempoChoice.isEmpty, let answered = answerTempoDialog(app, choice: tempoChoice) {
            tempoAnswer = answered
            try? await Task.sleep(for: .milliseconds(600))
        }
        if let report = alertReport(app, stage: "after_import", extra: ["import_button": committedTitle, "path": path]) {
            return report
        }

        // 5. Relecture : région(s) apparue(s) dans l'arrangement
        var added: [RegionInfo] = []
        var after = before
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(250))
            after = regionSnapshot()
            added = newRegions(before: before, after: after)
            if added.contains(where: { $0.name.localizedCaseInsensitiveContains(stem) || stem.localizedCaseInsensitiveContains($0.name) }) { break }
        }
        let matching = added.filter { $0.name.localizedCaseInsensitiveContains(stem) || stem.localizedCaseInsensitiveContains($0.name) }
        var out: [String: Any] = [
            "tool": toolName, "command": "import_audio", "path": path, "import_button": committedTitle,
            "track_count_before": before.trackCount, "track_count_after": after.trackCount,
            "tempo_dialog": tempoAnswer ?? (tempoChoice.isEmpty ? "not_requested" : "not_shown"),
            "added_regions": added.map { ["name": $0.name, "track_index": $0.trackIndex, "start_bar": $0.startBar,
                                          "end_bar": $0.endBar, "kind": $0.kind] },
        ]
        if matching.isEmpty {
            out["hint"] = after.complete
                ? "Import was pressed but no new region named like '\(stem)' was read in the arrangement"
                : "Import was pressed but no new region named like '\(stem)' was read in the VISIBLE arrangement area "
                    + "(the region may be outside the view): check on screen"
            return unverified(out)
        }
        let r = matching[0]
        out["region"] = ["name": r.name, "track_index": r.trackIndex, "start_bar": r.startBar, "end_bar": r.endBar, "kind": r.kind]
        return ok(out)
    }

    // MARK: - Menu File ▸ Import ▸ Audio File…

    static func importAudioMenuItem(_ app: AXUIElement) async -> AXUIElement? {
        guard let bar = menuBar(app) else { return nil }
        let fileTitles: Set<String> = ["File", "Fichier"]
        guard let fileItem = children(bar).first(where: { fileTitles.contains(str($0, kAXTitleAttribute)) }),
              let fileMenu = children(fileItem).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) else { return nil }
        let importTitles: Set<String> = ["Import", "Importer"]
        guard let importItem = children(fileMenu).first(where: { importTitles.contains(str($0, kAXTitleAttribute)) }),
              let importMenu = children(importItem).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) else { return nil }
        return children(importMenu).first { item in
            let t = str(item, kAXTitleAttribute)
            return t.hasPrefix("Audio File") || t.hasPrefix("Fichier audio")
        }
    }

    // MARK: - Fenêtre de choix de fichier

    /// La fenêtre de choix : une fenêtre de Logic (ou une feuille d'une fenêtre) qui porte un bouton
    /// Import / Open, sans être une fenêtre de plug-in.
    static func filePanel(_ app: AXUIElement) -> AXUIElement? {
        // Un panneau de fichiers est une fenêtre à part (jamais la fenêtre du projet ni le Mixer) ou une feuille posée sur
        // une fenêtre. La fenêtre du projet elle-même est écartée : son volet Browsers porte un bouton du même titre
        // (faux positif vu le 11/11/2026 : « a file panel is already open » sans aucun panneau).
        for w in windows(app) {
            let ordinary = str(w, kAXSubroleAttribute) == "AXStandardWindow"
            let candidates = (ordinary ? [] : [w]) + children(w).filter { str($0, kAXRoleAttribute) == "AXSheet" }
            for candidate in candidates where viewButton(candidate) == nil && commitButton(candidate) != nil { return candidate }
        }
        return nil
    }

    static func commitButton(_ panel: AXUIElement) -> AXUIElement? {
        if let def = attr(panel, "AXDefaultButton").map({ ax($0) }),
           filePanelCommitTitles.contains(str(def, kAXTitleAttribute)) { return def }
        return descendant(panel, maxDepth: 5) {
            str($0, kAXRoleAttribute) == "AXButton" && filePanelCommitTitles.contains(str($0, kAXTitleAttribute))
        }
    }

    static func norm(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }

    /// Emplacements de la barre latérale qu'on sait relier à un chemin (le reste, favoris maison compris, est ignoré).
    static func sidebarRoot(_ panel: AXUIElement, for dir: String) -> (row: AXUIElement, path: String)? {
        guard let sidebar = descendant(panel, maxDepth: 4, where: {
            str($0, kAXRoleAttribute) == "AXOutline" && str($0, kAXDescriptionAttribute) == "sidebar"
        }) else { return nil }
        let home = NSHomeDirectory()
        var known: [String: String] = [
            NSUserName(): home, "Desktop": home + "/Desktop", "Downloads": home + "/Downloads",
            "Documents": home + "/Documents", "Music": home + "/Music", "Applications": "/Applications",
        ]
        for volume in (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? [] {
            known[volume] = "/Volumes/" + volume
        }
        var best: (row: AXUIElement, path: String)?
        // Section « Media » (15/11/2026, Logic 13 sur macOS 26) : son « Music » est la bibliothèque Musique d'Apple, pas le
        // dossier ~/Music ; le choisir montrait la médiathèque et l'import échouait (« 'Logic' did not appear in column 1 »).
        var inMedia = false
        for row in children(sidebar) where str(row, kAXRoleAttribute) == "AXRow" {
            guard let label = descendant(row, maxDepth: 3, where: { str($0, kAXRoleAttribute) == "AXStaticText" }) else { continue }
            let text = str(label, kAXValueAttribute)
            if text == "Media", known["Media"] == nil { inMedia = true; continue }   // un volume nommé « Media » reste un volume
            if ["Favorites", "Locations", "Tags", "Shared", "iCloud", "Recents"].contains(text) { inMedia = false }
            if inMedia, ["Music", "Photos", "Movies"].contains(text) { continue }   // seules les entrées de la médiathèque sont écartées
            guard let rootPath = known[text] else { continue }
            let inside = dir == rootPath || dir.hasPrefix(rootPath + "/")
            if inside, rootPath.count > (best?.path.count ?? -1) { best = (row, rootPath) }
        }
        return best
    }

    /// La liste de fichiers de la colonne `column` (vue en colonnes : AXBrowser ▸ AXColumns ▸ AXContents ▸ AXList).
    static func columnList(_ panel: AXUIElement, column: Int) -> AXUIElement? {
        guard let browser = descendant(panel, maxDepth: 5, where: { str($0, kAXRoleAttribute) == "AXBrowser" }),
              let columns = attr(browser, "AXColumns") as? [AXUIElement], column < columns.count,
              let contents = attr(columns[column], "AXContents") as? [AXUIElement] else { return nil }
        return contents.first { str($0, kAXRoleAttribute) == "AXList" }
    }

    /// La vue du panneau de fichiers (« Icons », « List », « Columns »), lue sur son bouton « View Options ».
    static func panelView(_ panel: AXUIElement) -> (button: AXUIElement, current: String)? {
        guard let button = descendant(panel, maxDepth: 6, where: { str($0, "AXIdentifier") == "View Options" }) else { return nil }
        // Le bouton se décrit « List » en liste mais « column view » en colonnes (mesuré le 11/11/2026) : on rend toujours le
        // titre de l'article du menu (Icons, List, Columns, Gallery), seul nom fiable pour y revenir.
        let d = str(button, kAXDescriptionAttribute).lowercased()
        let current = d.contains("column") ? "Columns" : d.contains("list") ? "List" : d.contains("icon") ? "Icons" : d.contains("gallery") ? "Gallery" : str(button, kAXDescriptionAttribute)
        return (button, current)
    }

    /// Met le panneau dans la vue demandée par son menu « View Options », relue. Rend la vue d'avant (pour la remettre), ou
    /// nil si rien n'a changé ou si le bouton manque. Mesuré le 11/11/2026 : en vue Liste, la navigation par colonnes échouait.
    @discardableResult
    static func setPanelView(_ panel: AXUIElement, app: AXUIElement, to wanted: String) async -> String? {
        guard let view = panelView(panel), view.current != wanted else { return nil }
        press(view.button)
        var menu: AXUIElement? = nil
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(80))
            menu = children(view.button).first { str($0, kAXRoleAttribute) == "AXMenu" } ?? descendant(panel, maxDepth: 8, where: { str($0, kAXRoleAttribute) == "AXMenu" })
            if menu != nil { break }
        }
        guard let menu, let item = children(menu).first(where: { str($0, kAXTitleAttribute) == wanted }) else {
            await cancelMenu(menu, app: app)
            return nil
        }
        press(item)
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(80)); if panelView(panel)?.current == wanted { break } }
        return panelView(panel)?.current == wanted ? view.current : nil
    }

    static func waitColumnItem(_ panel: AXUIElement, column: Int, filename: String) async -> (list: AXUIElement, group: AXUIElement)? {
        let wanted = norm(filename)
        // Lecture d'abord, attente ensuite, par pas courts (12/11/2026 : 150 ms perdus par colonne avant la première lecture).
        for _ in 0..<150 {
            if let list = columnList(panel, column: column),
               let group = children(list).first(where: { g in children(g).contains { sameFilename(norm(str($0, "AXFilename")), wanted) } }) {
                return (list, group)
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return nil
    }

    /// Le panneau de Logic montre un projet en paquet sans son extension (« Song » pour Song.logicx, mesuré le 12/11/2026).
    static func sameFilename(_ shown: String, _ wanted: String) -> Bool {
        shown == wanted || (wanted.hasSuffix(".logicx") && !shown.isEmpty && shown + ".logicx" == wanted)
    }

    static func selectedFilename(_ panel: AXUIElement, column: Int) -> String? {
        guard let list = columnList(panel, column: column),
              let selected = (attr(list, "AXSelectedChildren") as? [AXUIElement])?.first else { return nil }
        return children(selected).map { norm(str($0, "AXFilename")) }.first { !$0.isEmpty }
    }

    /// Ferme la fenêtre de choix par son bouton Cancel (Accessibilité, aucune frappe).
    static func cancelFilePanel(_ app: AXUIElement) async {
        for _ in 0..<3 {
            guard let p = filePanel(app) else { return }
            if let cancel = descendant(p, maxDepth: 4, where: {
                str($0, kAXRoleAttribute) == "AXButton" && ["Cancel", "Annuler"].contains(str($0, kAXTitleAttribute))
            }) { press(cancel) }
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    // MARK: - Dialogue d'alerte

    /// Le SEUL dialogue auquel l'outil répond : « The added audio file contains tempo information. Do you want to
    /// import it into this project? » (boutons « Don’t Import » / « Import », mesuré le 08/11/2026), et seulement
    /// quand l'appelant a donné `tempo`. Renvoie le titre du bouton pressé.
    static func answerTempoDialog(_ app: AXUIElement, choice: String) -> String? {
        guard let alert = windows(app).first(where: { w in
            str(w, kAXSubroleAttribute) == "AXDialog"
                && children(w).contains { str($0, kAXRoleAttribute) == "AXStaticText" && str($0, kAXValueAttribute).contains("contains tempo information") }
        }) else { return nil }
        let buttons = children(alert).filter { str($0, kAXRoleAttribute) == "AXButton" }
        let wanted = buttons.first { b in
            let t = str(b, kAXTitleAttribute).replacingOccurrences(of: "\u{2019}", with: "'")
            return choice == "import" ? t == "Import" : t == "Don't Import"
        }
        guard let wanted else { return nil }
        press(wanted)
        return str(wanted, kAXTitleAttribute)
    }

    static func alertReport(_ app: AXUIElement, stage: String, command: String = "import_audio", extra: [String: Any] = [:]) -> CallTool.Result? {
        guard let alert = windows(app).first(where: { str($0, kAXSubroleAttribute) == "AXDialog" && str($0, kAXDescriptionAttribute) == "alert" }) else { return nil }
        let texts = children(alert).filter { str($0, kAXRoleAttribute) == "AXStaticText" }.map { str($0, kAXValueAttribute) }
        let buttons = children(alert).filter { str($0, kAXRoleAttribute) == "AXButton" }.map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
        var o: [String: Any] = [
            "tool": toolName, "command": command, "success": false, "verified": false, "error": "logic_dialog_open",
            "stage": stage, "hint": "A Logic alert is open: read it and answer with dialog {action: 'press', button, confirmed: true} (it is never answered automatically), then call again.",
            "dialog_text": texts, "dialog_buttons": buttons,
        ]
        o.merge(extra) { $1 }
        return toolTextResult(json(o), isError: true)
    }

    // MARK: - Relecture des régions

    struct RegionSnapshot {
        var regions: [RegionInfo] = []
        var trackCount = 0
        var complete = false
    }

    /// Clé SANS l'index de piste : une piste insérée au-dessus décale les index des régions existantes.
    static func regionKey(_ r: RegionInfo) -> String { "\(r.name)|\(r.startBar)|\(r.endBar)|\(r.kind)" }

    /// Régions présentes après et pas avant (comptage : deux régions identiques sur deux pistes comptent deux fois).
    static func newRegions(before: RegionSnapshot, after: RegionSnapshot) -> [RegionInfo] {
        var counts: [String: Int] = [:]
        for r in before.regions { counts[regionKey(r), default: 0] += 1 }
        var added: [RegionInfo] = []
        for r in after.regions {
            let k = regionKey(r)
            if let n = counts[k], n > 0 { counts[k] = n - 1 } else { added.append(r) }
        }
        return added
    }

    /// Les régions visibles de l'arrangement, lues à l'instant. `complete` = chaque piste de la liste montre son couloir.
    static func regionSnapshot() -> RegionSnapshot {
        guard let main = Logic.mainWindow() else { return RegionSnapshot() }
        let seen = Logic.regions(main)
        return RegionSnapshot(regions: seen.regions, trackCount: seen.trackCount,
                              complete: seen.trackCount > 0 && seen.laneCount >= seen.trackCount)
    }
}
