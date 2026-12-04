import AppKit
import ApplicationServices
import Foundation
import MCP

/// Sortir UNE région MIDI du projet dans un
/// fichier `.mid`, par File > Export > Selection as MIDI File….
///
/// Mesuré le 13/11/2026 sur Logic 12.3.1 : le panneau « Save MIDI File as: » ne donne pas son dossier par l'Accessibilité (le menu
/// « Where » ne lit que son nom) et un dossier ne s'y choisit pas sans frappe. On y écrit donc un nom unique, Logic enregistre où
/// son panneau se trouve, puis le fichier est retrouvé par ce nom, relu (c'est bien un fichier MIDI, avec des notes) et déplacé à
/// l'endroit demandé. Rien n'est jamais écrasé.
extension Nucleus {
    /// Ce que contient un fichier MIDI standard : format, pistes, division, nombre de notes (note-on de vélocité > 0).
    /// Rend nil si ce n'est pas un fichier MIDI lisible jusqu'au bout.
    static func midiFileSummary(_ data: Data) -> (format: Int, tracks: Int, division: Int, notes: Int, pitches: Set<Int>)? {
        let b = [UInt8](data)
        guard b.count >= 14, Array(b[0..<4]) == Array("MThd".utf8) else { return nil }
        func u32(_ i: Int) -> Int { Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) }
        func u16(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
        let headerLength = u32(4)
        guard headerLength >= 6, 8 + headerLength <= b.count else { return nil }
        let format = u16(8), declared = u16(10), division = u16(12)
        var i = 8 + headerLength
        var tracks = 0, notes = 0
        var pitches = Set<Int>()
        while i + 8 <= b.count {
            guard Array(b[i..<i + 4]) == Array("MTrk".utf8) else { return nil }
            let length = u32(i + 4)
            let end = i + 8 + length
            guard end <= b.count else { return nil }
            var p = i + 8
            var running: UInt8 = 0
            while p < end {
                // Temps delta (quantité à longueur variable, 4 octets au plus).
                var guardBytes = 0
                while p < end, b[p] & 0x80 != 0, guardBytes < 4 { p += 1; guardBytes += 1 }
                p += 1
                guard p < end else { break }
                var status = b[p]
                if status & 0x80 != 0 { p += 1 } else { status = running }
                switch status {
                case 0xFF:
                    guard p < end else { return nil }
                    p += 1   // type du méta-événement
                    var n = 0, k = 0
                    while p < end, k < 4 { n = n << 7 | Int(b[p] & 0x7F); let more = b[p] & 0x80 != 0; p += 1; k += 1; if !more { break } }
                    p += n
                case 0xF0, 0xF7:
                    var n = 0, k = 0
                    while p < end, k < 4 { n = n << 7 | Int(b[p] & 0x7F); let more = b[p] & 0x80 != 0; p += 1; k += 1; if !more { break } }
                    p += n
                default:
                    guard status & 0x80 != 0 else { return nil }   // octet de données sans statut : fichier illisible
                    running = status
                    let kind = status & 0xF0
                    let size = (kind == 0xC0 || kind == 0xD0) ? 1 : 2
                    guard p + size <= end else { return nil }
                    if kind == 0x90, b[p + 1] > 0 { notes += 1; pitches.insert(Int(b[p])) }
                    p += size
                }
            }
            tracks += 1
            i = end
        }
        guard tracks > 0, tracks == declared || declared == 0 || tracks <= declared else { return nil }
        return (format, tracks, division, notes, pitches)
    }

    /// Les dossiers où Logic a pu poser l'export : celui du projet d'abord, puis les dossiers habituels de l'utilisateur.
    static func exportSearchFolders(projectPath: String?) -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var folders: [URL] = []
        if let projectPath {
            let project = URL(fileURLWithPath: projectPath)
            folders += [project.deletingLastPathComponent(), project.deletingLastPathComponent().deletingLastPathComponent()]
        }
        folders += ["Music/Logic", "Desktop", "Documents", "Downloads", "Music", "Music/Logic/Bounces", ""].map { $0.isEmpty ? home : home.appendingPathComponent($0) }
        var seen = Set<String>()
        return folders.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    static func exportMidiCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let usage = "export_midi {region: 'name', index?, path: '/absolute/file.mid', confirmed: true}"
        let region = stringParam(params, "region", "name")
        guard !region.isEmpty else { return fail("invalid_params", "export_midi needs region: the exact name of ONE MIDI region. " + usage) }
        var path = (stringParam(params, "path") as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { return fail("invalid_params", "export_midi needs path: where to write the file. " + usage) }
        if !path.lowercased().hasSuffix(".mid") { path += ".mid" }
        let wanted = URL(fileURLWithPath: path).standardizedFileURL
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: wanted.deletingLastPathComponent().path, isDirectory: &isFolder), isFolder.boolValue else {
            return fail("folder_not_found", "the folder \(wanted.deletingLastPathComponent().path) does not exist")
        }
        guard !FileManager.default.fileExists(atPath: wanted.path) else { return fail("file_exists", "\(wanted.path) already exists: nothing is ever overwritten, choose another name") }
        guard isConfirmed(params) else { return fail("confirmation_required", "export_midi changes the region selection and writes a file: call again with confirmed: true") }
        if await userBusy() { return fail("user_busy", "the user is typing or clicking: the menu was not opened, nothing exported") }

        // 1. La région, seule sélectionnée (relue).
        var selection: [String: Value] = ["region": .string(region), "exclusive": .bool(true)]
        if let index = params["index"] { selection["index"] = index }
        let selected = await selectCommand(app: app, main: main, params: selection)
        let selectedInfo = resultObject(selected)
        guard selected.isError != true, (selectedInfo["verified"] as? Bool) == true, (selectedInfo["selected_count"] as? NSNumber)?.intValue == 1 else {
            var r = selectedInfo
            r["command"] = "export_midi"; r["stage"] = "selection"
            r["hint"] = (r["hint"] as? String) ?? "the region could not be selected alone: nothing exported"
            return toolTextResult(json(r.merging(["success": false, "verified": false]) { $1 }), isError: true)
        }
        var o: [String: Any] = ["tool": toolName, "command": "export_midi", "region": region]

        // 2. Le panneau d'export de Logic.
        func panel() -> AXUIElement? {
            (sheets(app) + windows(app)).first { w in
                str(w, kAXTitleAttribute).contains("MIDI") && dialogControls(w).contains { $0.kind == "field" && canon($0.label).hasPrefix("save as") }
            }
        }
        if panel() == nil, let why = await pressBarItemFresh(app, ["File", "Export", "Selection as MIDI File…"]) {
            return fail("menu_failed", why == reallyDisabled ? "'File > Export > Selection as MIDI File…' is disabled (is the selected region a MIDI region?)" : why)
        }
        var found: AXUIElement? = nil
        for _ in 0..<45 { try? await Task.sleep(for: .milliseconds(100)); if let p = panel() { found = p; break } }
        guard let panel = found else {
            return alertReport(app, stage: "after_menu", command: "export_midi") ?? fail("panel_not_found", "Logic's MIDI export panel did not open")
        }
        func cancelPanel() { _ = pressNamedButton(in: panel, ["Cancel"]) }
        guard let field = dialogControls(panel).first(where: { $0.kind == "field" && canon($0.label).hasPrefix("save as") })?.element else {
            cancelPanel(); return fail("control_not_found", "the name field of the export panel was not found: cancelled")
        }
        // Un nom que rien d'autre ne porte : c'est par lui que le fichier est retrouvé.
        let temporary = "nb-export-" + UUID().uuidString.prefix(8).lowercased()
        AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, temporary as CFTypeRef)
        for _ in 0..<6 { try? await Task.sleep(for: .milliseconds(50)); if str(field, kAXValueAttribute) == temporary { break } }
        guard str(field, kAXValueAttribute) == temporary else {
            cancelPanel(); return fail("name_not_written", "the name field reads '\(str(field, kAXValueAttribute))': cancelled, nothing exported")
        }
        o["panel_folder"] = dialogControls(panel).first { $0.kind == "popup" && canon($0.label).hasPrefix("where") }?.value ?? ""
        guard pressNamedButton(in: panel, ["Save"]) else { cancelPanel(); return fail("button_not_found", "the Save button of the export panel was not found: cancelled") }

        // 3. Le fichier, retrouvé par son nom. Une question de Logic est rendue, jamais répondue.
        let folders = exportSearchFolders(projectPath: Logic.projectPath(of: main))
        var written: URL? = nil
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(100))
            if let report = alertReport(app, stage: "after_save", command: "export_midi") { return report }
            if let hit = folders.map({ $0.appendingPathComponent(temporary + ".mid") }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                written = hit; break
            }
        }
        guard let written else {
            return unverified(o.merging(["hint": "Logic closed the panel but no file named \(temporary).mid was found in \(folders.map { $0.path }.joined(separator: ", ")): look in the folder the panel showed ('\(o["panel_folder"] ?? "")')"]) { $1 })
        }
        // 4. Relu : c'est un fichier MIDI, et il porte des notes.
        var summary = midiFileSummary((try? Data(contentsOf: written)) ?? Data())
        if summary == nil { try? await Task.sleep(for: .milliseconds(300)); summary = midiFileSummary((try? Data(contentsOf: written)) ?? Data()) }
        guard let summary else {
            return unverified(o.merging(["written_at": written.path, "hint": "the exported file is not a readable MIDI file: it was left where Logic wrote it"]) { $1 })
        }
        // 5. À l'endroit demandé (jamais par-dessus un fichier : revérifié au dernier moment).
        guard !FileManager.default.fileExists(atPath: wanted.path) else {
            return unverified(o.merging(["written_at": written.path, "hint": "\(wanted.path) appeared meanwhile: the export was left at written_at"]) { $1 })
        }
        do { try FileManager.default.moveItem(at: written, to: wanted) }
        catch { return unverified(o.merging(["written_at": written.path, "hint": "the export could not be moved to \(wanted.path): \(error.localizedDescription)"]) { $1 }) }
        o["path"] = wanted.path
        o["notes"] = summary.notes
        o["pitches"] = summary.pitches.sorted()
        o["midi_format"] = summary.format
        o["midi_tracks"] = summary.tracks
        o["division"] = summary.division
        if summary.notes == 0 { return unverified(o.merging(["hint": "the file was written but holds no note: was the right region selected?"]) { $1 }) }
        return ok(o)
    }
}
