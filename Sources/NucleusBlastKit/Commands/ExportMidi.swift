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

    /// Une note lue dans un fichier MIDI : son début et sa durée en ticks, depuis le début du fichier.
    struct MidiNote: Equatable { let tick: Int; let lengthTicks: Int; let pitch: Int; let velocity: Int; let channel: Int }

    /// Les notes d'un fichier MIDI standard, avec ce qu'il faut pour les situer : ticks par noire, mesure et tempo du début.
    struct MidiContent { let format: Int; let tracks: Int; let division: Int; let numerator: Int; let denominator: Int; let bpm: Double?; let notes: [MidiNote] }

    /// Lit toutes les notes d'un fichier MIDI standard (chaque note-on apparié à son note-off, par canal et par hauteur).
    /// Rend nil si le fichier n'est pas lisible jusqu'au bout, ou s'il compte le temps en images (SMPTE) et non en ticks.
    static func midiFileContent(_ data: Data) -> MidiContent? {
        let b = [UInt8](data)
        guard b.count >= 14, Array(b[0..<4]) == Array("MThd".utf8) else { return nil }
        func u32(_ i: Int) -> Int { Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) }
        func u16(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
        let headerLength = u32(4)
        guard headerLength >= 6, 8 + headerLength <= b.count else { return nil }
        let format = u16(8), division = u16(12)
        guard division & 0x8000 == 0, division > 0 else { return nil }
        var i = 8 + headerLength
        var tracks = 0
        var numerator = 4, denominator = 4, sawSignature = false
        var bpm: Double? = nil
        var notes: [MidiNote] = []
        while i + 8 <= b.count {
            guard Array(b[i..<i + 4]) == Array("MTrk".utf8) else { return nil }
            let end = i + 8 + u32(i + 4)
            guard end <= b.count else { return nil }
            var p = i + 8
            var running: UInt8 = 0
            var tick = 0
            var held: [Int: [(tick: Int, velocity: Int)]] = [:]   // clé : canal × 128 + hauteur
            /// Une quantité à longueur variable (4 octets au plus), lue à `p`.
            func quantity() -> Int? {
                var n = 0
                for _ in 0..<4 {
                    guard p < end else { return nil }
                    let byte = b[p]
                    p += 1
                    n = n << 7 | Int(byte & 0x7F)
                    if byte & 0x80 == 0 { return n }
                }
                return nil
            }
            while p < end {
                guard let delta = quantity() else { return nil }
                tick += delta
                guard p < end else { break }
                var status = b[p]
                if status & 0x80 != 0 { p += 1 } else { status = running }
                switch status {
                case 0xFF:
                    guard p < end else { return nil }
                    let type = b[p]
                    p += 1
                    guard let n = quantity(), p + n <= end else { return nil }
                    if type == 0x51, n == 3, bpm == nil {
                        let microseconds = Int(b[p]) << 16 | Int(b[p + 1]) << 8 | Int(b[p + 2])
                        if microseconds > 0 { bpm = 60_000_000 / Double(microseconds) }
                    }
                    if type == 0x58, n >= 2, !sawSignature, b[p] > 0, b[p + 1] < 8 {
                        numerator = Int(b[p]); denominator = 1 << Int(b[p + 1]); sawSignature = true
                    }
                    p += n
                case 0xF0, 0xF7:
                    guard let n = quantity(), p + n <= end else { return nil }
                    p += n
                default:
                    guard status & 0x80 != 0, status < 0xF0 else { return nil }   // octet de données sans statut : fichier illisible
                    running = status
                    let kind = status & 0xF0, channel = Int(status & 0x0F)
                    let size = (kind == 0xC0 || kind == 0xD0) ? 1 : 2
                    guard p + size <= end else { return nil }
                    if kind == 0x90 || kind == 0x80 {
                        let pitch = Int(b[p]), velocity = Int(b[p + 1]), key = channel * 128 + pitch
                        if kind == 0x90, velocity > 0 {
                            held[key, default: []].append((tick, velocity))
                        } else if var waiting = held[key], !waiting.isEmpty {
                            let start = waiting.removeFirst()
                            held[key] = waiting
                            notes.append(MidiNote(tick: start.tick, lengthTicks: max(0, tick - start.tick), pitch: pitch, velocity: start.velocity, channel: channel + 1))
                        }
                    }
                    p += size
                }
            }
            // Une note jamais relâchée dure jusqu'à la fin de sa piste.
            for (key, waiting) in held {
                for start in waiting {
                    notes.append(MidiNote(tick: start.tick, lengthTicks: max(0, tick - start.tick), pitch: key % 128, velocity: start.velocity, channel: key / 128 + 1))
                }
            }
            tracks += 1
            i = end
        }
        guard tracks > 0 else { return nil }
        notes.sort { ($0.tick, $0.pitch, $0.channel) < ($1.tick, $1.pitch, $1.channel) }
        return MidiContent(format: format, tracks: tracks, division: division, numerator: numerator, denominator: denominator, bpm: bpm, notes: notes)
    }

    /// Le nom d'une note comme Logic l'affiche : 60 = C3.
    static func noteName(_ pitch: Int) -> String {
        ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"][((pitch % 12) + 12) % 12] + String(pitch / 12 - 2)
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

    /// Les étapes communes à `export_midi` et à `region_notes` : la région sélectionnée seule, le panneau d'export de Logic
    /// rempli d'un nom unique, puis le fichier retrouvé là où Logic l'a écrit. Rend le fichier, ou la réponse d'échec à
    /// rendre telle quelle. Une question de Logic est rendue, jamais répondue.
    static func exportRegionAsMidi(app: AXUIElement, main: AXUIElement, region: String, params: [String: Value],
                                   command: String) async -> (file: URL?, info: [String: Any], failure: CallTool.Result?) {
        if await userBusy() { return (nil, [:], fail("user_busy", "the user is typing or clicking: the menu was not opened, nothing exported")) }

        // 1. La région, seule sélectionnée (relue).
        var selection: [String: Value] = ["region": .string(region), "exclusive": .bool(true)]
        if let index = params["index"] { selection["index"] = index }
        let selected = await selectCommand(app: app, main: main, params: selection)
        let selectedInfo = resultObject(selected)
        guard selected.isError != true, (selectedInfo["verified"] as? Bool) == true, (selectedInfo["selected_count"] as? NSNumber)?.intValue == 1 else {
            var r = selectedInfo
            r["command"] = command; r["stage"] = "selection"
            r["hint"] = (r["hint"] as? String) ?? "the region could not be selected alone: nothing exported"
            return (nil, [:], toolTextResult(json(r.merging(["success": false, "verified": false]) { $1 }), isError: true))
        }
        var o: [String: Any] = ["tool": toolName, "command": command, "region": region]

        // 2. Le panneau d'export de Logic.
        func panel() -> AXUIElement? {
            (sheets(app) + windows(app)).first { w in
                str(w, kAXTitleAttribute).contains("MIDI") && dialogControls(w).contains { $0.kind == "field" && canon($0.label).hasPrefix("save as") }
            }
        }
        if panel() == nil, let why = await pressBarItemFresh(app, ["File", "Export", "Selection as MIDI File…"]) {
            return (nil, o, fail("menu_failed", why == reallyDisabled ? "'File > Export > Selection as MIDI File…' is disabled (is the selected region a MIDI region?)" : why))
        }
        var found: AXUIElement? = nil
        for _ in 0..<45 { try? await Task.sleep(for: .milliseconds(100)); if let p = panel() { found = p; break } }
        guard let panel = found else {
            return (nil, o, alertReport(app, stage: "after_menu", command: command) ?? fail("panel_not_found", "Logic's MIDI export panel did not open"))
        }
        func cancelPanel() { _ = pressNamedButton(in: panel, ["Cancel"]) }
        guard let field = dialogControls(panel).first(where: { $0.kind == "field" && canon($0.label).hasPrefix("save as") })?.element else {
            cancelPanel()
            return (nil, o, fail("control_not_found", "the name field of the export panel was not found: cancelled"))
        }
        // Un nom que rien d'autre ne porte : c'est par lui que le fichier est retrouvé.
        let temporary = "nb-export-" + UUID().uuidString.prefix(8).lowercased()
        AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, temporary as CFTypeRef)
        for _ in 0..<6 { try? await Task.sleep(for: .milliseconds(50)); if str(field, kAXValueAttribute) == temporary { break } }
        guard str(field, kAXValueAttribute) == temporary else {
            cancelPanel()
            return (nil, o, fail("name_not_written", "the name field reads '\(str(field, kAXValueAttribute))': cancelled, nothing exported"))
        }
        o["panel_folder"] = dialogControls(panel).first { $0.kind == "popup" && canon($0.label).hasPrefix("where") }?.value ?? ""
        guard pressNamedButton(in: panel, ["Save"]) else {
            cancelPanel()
            return (nil, o, fail("button_not_found", "the Save button of the export panel was not found: cancelled"))
        }

        // 3. Le fichier, retrouvé par son nom. Une question de Logic est rendue, jamais répondue.
        let folders = exportSearchFolders(projectPath: Logic.projectPath(of: main))
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(100))
            if let report = alertReport(app, stage: "after_save", command: command) { return (nil, o, report) }
            if let hit = folders.map({ $0.appendingPathComponent(temporary + ".mid") }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                return (hit, o, nil)
            }
        }
        return (nil, o, unverified(o.merging(["hint": "Logic closed the panel but no file named \(temporary).mid was found in \(folders.map { $0.path }.joined(separator: ", ")): look in the folder the panel showed ('\(o["panel_folder"] ?? "")')"]) { $1 }))
    }

    /// Lire les notes d'UNE région MIDI : Logic l'exporte dans un fichier provisoire, qui est lu puis supprimé.
    /// Mesuré le 06/12/2026 sur Logic 13.0 : le fichier garde la position de la région dans le projet (le tick 0 est la mesure 1).
    static func regionNotesCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let usage = "region_notes {region: 'name', index?, limit?: 500}"
        let region = stringParam(params, "region", "name")
        guard !region.isEmpty else { return fail("invalid_params", "region_notes needs region: the exact name of ONE MIDI region. " + usage) }
        var limit = 500
        if params["limit"] != nil {
            guard let given = intParamOrNil(params, "limit"), (1...5000).contains(given) else { return fail("invalid_params", "limit must be between 1 and 5000") }
            limit = given
        }
        let exported = await exportRegionAsMidi(app: app, main: main, region: region, params: params, command: "region_notes")
        guard let file = exported.file else { return exported.failure ?? fail("export_failed", "the region was not exported") }
        // Le fichier provisoire ne reste jamais : il est supprimé quoi qu'il arrive ensuite.
        defer { try? FileManager.default.removeItem(at: file) }
        var content = midiFileContent((try? Data(contentsOf: file)) ?? Data())
        if content == nil { try? await Task.sleep(for: .milliseconds(300)); content = midiFileContent((try? Data(contentsOf: file)) ?? Data()) }
        guard let content else { return fail("unreadable_midi", "what Logic exported for '\(region)' could not be read as a MIDI file (the temporary file was removed)") }
        var o = exported.info
        o.merge(notesReport(content, limit: limit)) { $1 }
        o["temporary_file_removed"] = !FileManager.default.fileExists(atPath: file.path) || (try? FileManager.default.removeItem(at: file)) != nil
        if content.notes.isEmpty { return unverified(o.merging(["hint": "the region was exported but holds no note: was the right region selected?"]) { $1 }) }
        return ok(o)
    }

    /// Les notes d'un fichier MIDI, situées en mesures et en temps : une ligne courte par note.
    static func notesReport(_ content: MidiContent, limit: Int) -> [String: Any] {
        func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
        let ticksPerBeat = Double(content.division) * 4 / Double(content.denominator)
        let ticksPerBar = ticksPerBeat * Double(content.numerator)
        let manyChannels = Set(content.notes.map(\.channel)).count > 1
        let rows: [[Any]] = content.notes.prefix(limit).map { note in
            let bar = Int(Double(note.tick) / ticksPerBar)
            let beat = (Double(note.tick) - Double(bar) * ticksPerBar) / ticksPerBeat
            var row: [Any] = [bar + 1, round3(beat + 1), note.pitch, noteName(note.pitch), round3(Double(note.lengthTicks) / ticksPerBeat), note.velocity]
            if manyChannels { row.append(note.channel) }
            return row
        }
        var o: [String: Any] = [
            "count": content.notes.count, "returned": rows.count,
            "columns": ["bar", "beat", "pitch", "name", "length_beats", "velocity"] + (manyChannels ? ["channel"] : []),
            "notes": rows, "time_signature": "\(content.numerator)/\(content.denominator)",
            "note": "bar and beat are counted from bar 1 of the project in the time signature of the file's start (a time signature change before the region would shift them); a beat is one \(content.denominator == 4 ? "quarter note" : "1/\(content.denominator) note"); pitch 60 is \(noteName(60)), as Logic shows it",
            "as_played_note": "these are the notes as Logic plays them: its export applies the region's playback parameters (a region with Transpose +12 gives its notes 12 semitones higher than the Piano Roll shows). region_get reads those parameters",
        ]
        let channels = Set(content.notes.map(\.channel)).sorted()
        if channels != [1], !channels.isEmpty { o["channels"] = channels }
        if let bpm = content.bpm { o["tempo"] = (bpm * 10000).rounded() / 10000 }
        if let first = content.notes.first, let last = content.notes.map({ $0.tick + $0.lengthTicks }).max() {
            o["first_bar"] = Int(Double(first.tick) / ticksPerBar) + 1
            o["end_bar"] = round3(Double(last) / ticksPerBar + 1)
            o["lowest"] = content.notes.map(\.pitch).min().map { ["pitch": $0, "name": noteName($0)] as [String: Any] }
            o["highest"] = content.notes.map(\.pitch).max().map { ["pitch": $0, "name": noteName($0)] as [String: Any] }
        }
        if rows.count < content.notes.count { o["truncated"] = true; o["hint"] = "only the first \(rows.count) notes are listed: raise limit (5000 at most)" }
        return o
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
        let exported = await exportRegionAsMidi(app: app, main: main, region: region, params: params, command: "export_midi")
        guard let written = exported.file else { return exported.failure ?? fail("export_failed", "the region was not exported") }
        var o = exported.info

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
