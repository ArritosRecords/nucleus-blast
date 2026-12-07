import AVFoundation
import AppKit
import ApplicationServices
import Foundation
import MCP

/// Un jeu de stems devient une session (06/12/2026).
///
/// `import_stems {path, confirmed: true}` reçoit les pistes séparées d'une chanson faite ailleurs (un zip de stems, un dossier,
/// ou une liste de fichiers) et monte la session : une piste audio par stem, nommée, toutes calées sur la même mesure, le
/// tempo du projet posé (décimal s'il le faut), et les sections en marqueurs.
///
/// La commande ne va chercher rien nulle part : elle lit des fichiers de ce Mac. Ce que sait le service d'où vient la chanson
/// (tempo, temps, sections) lui est donné tel quel par l'agent, dans `analysis`.
///
/// Elle n'invente aucun geste : elle enchaîne `tempo`, `new_tracks`, `goto`, `import_audio`, `track_rename` et `marker`, chacun
/// relu comme d'habitude. Un stem déjà en place est sauté, donc un appel interrompu se reprend par le même appel.
extension Nucleus {
    /// La durée d'un fichier audio, lue dans son en-tête.
    static func audioSeconds(_ path: String) -> Double? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)), file.fileFormat.sampleRate > 0 else { return nil }
        let seconds = Double(file.length) / file.fileFormat.sampleRate
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    struct StemPlan {
        var files: [String] = []            // chemins absolus, dans l'ordre de la session
        var tracks: [String] = []           // nom de piste de chaque fichier
        var sourceName = ""                 // nom du zip ou du dossier (un tempo peut y être écrit)
        var archive: URL? = nil
        var entries: [StemZip.Entry] = []   // même ordre que `files`
        var folder = ""
    }

    /// Un nombre donné par l'appelant, jamais infini ni « pas un nombre » (une conversion en entier arrêterait le programme).
    static func number(_ value: Value?) -> Double? {
        let read: Double?
        switch value {
        case .double(let d)?: read = d
        case .int(let i)?: read = Double(i)
        case .string(let s)?: read = Double(s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        default: read = nil
        }
        guard let read, read.isFinite else { return nil }
        return read
    }

    /// Le même, en entier, quand il en est un de taille raisonnable.
    static func wholeNumber(_ value: Value?) -> Int? {
        guard let d = number(value), abs(d) < 1e9 else { return nil }
        return Int(d.rounded())
    }

    /// Un objet donné tel quel, ou sous forme de texte JSON (certains clients écrivent les objets imbriqués en texte).
    static func objectParam(_ value: Value?) -> [String: Value]? {
        if let object = value?.objectValue { return object }
        if case .string(let text)? = value, let data = text.data(using: .utf8), let decoded = try? JSONDecoder().decode([String: Value].self, from: data) { return decoded }
        return nil
    }

    static func arrayParam(_ value: Value?) -> [Value]? {
        if case .array(let items)? = value { return items }
        if case .string(let text)? = value, let data = text.data(using: .utf8), let decoded = try? JSONDecoder().decode([Value].self, from: data) { return decoded }
        return nil
    }

    /// Les fichiers du jeu, d'après `path` (zip ou dossier) ou `paths` (liste). Ne modifie rien.
    static func stemPlan(params: [String: Value]) -> (plan: StemPlan?, failure: CallTool.Result?) {
        var plan = StemPlan()
        let manager = FileManager.default
        func absolute(_ raw: String) -> String { (raw as NSString).expandingTildeInPath }
        if let list = arrayParam(params["paths"]) {
            let paths = list.compactMap(\.stringValue).map(absolute)
            guard paths.count == list.count, !paths.isEmpty else { return (nil, fail("invalid_params", "paths must be a list of absolute audio file paths")) }
            for path in paths {
                var isDir: ObjCBool = false
                guard path.hasPrefix("/"), manager.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return (nil, fail("file_not_found", "no audio file at \(path)")) }
                guard StemSet.isAudio(path) else { return (nil, fail("unsupported_format", "\((path as NSString).lastPathComponent) is not an audio file this command imports (\(StemSet.audioExtensions.sorted().joined(separator: ", ")))")) }
            }
            guard Set(paths.map { ($0 as NSString).lastPathComponent.lowercased() }).count == paths.count else {
                return (nil, fail("invalid_params", "two files of paths share the same name: each stem needs its own name"))
            }
            plan.files = paths   // l'ordre donné par l'appelant est gardé
            plan.sourceName = ((paths[0] as NSString).deletingLastPathComponent as NSString).lastPathComponent
            plan.folder = (paths[0] as NSString).deletingLastPathComponent
        } else {
            let path = absolute(stringParam(params, "path"))
            guard path.hasPrefix("/") else { return (nil, fail("invalid_params", "import_stems requires path (a .zip of stems or a folder of audio files) or paths (a list of audio files)")) }
            var isDir: ObjCBool = false
            guard manager.fileExists(atPath: path, isDirectory: &isDir) else { return (nil, fail("file_not_found", "nothing at \(path)")) }
            plan.sourceName = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            if isDir.boolValue {
                let names = ((try? manager.contentsOfDirectory(atPath: path)) ?? []).filter { StemSet.isAudio($0) }
                plan.files = StemSet.ordered(names).map { path + "/" + $0 }
                plan.sourceName = (path as NSString).lastPathComponent
                plan.folder = path
            } else if (path as NSString).pathExtension.lowercased() == "zip" {
                let archive = URL(fileURLWithPath: path)
                let all: [StemZip.Entry]
                do { all = try StemZip.entries(of: archive) } catch let failure as StemZip.Failure { return (nil, fail(failure.code, failure.hint)) } catch { return (nil, fail("not_a_zip", "the archive could not be read")) }
                let audio = all.filter { !$0.isDirectory && !$0.name.hasPrefix("__MACOSX/") && StemSet.isAudio($0.name) }
                let flat = audio.map { ($0.name as NSString).lastPathComponent }
                guard Set(flat.map { $0.lowercased() }).count == flat.count else {
                    return (nil, fail("invalid_params", "two files of the archive share the same name in different folders: unzip it yourself and give the folder"))
                }
                let into = absolute(stringParam(params, "into"))
                let folder = into.hasPrefix("/") ? into : (path as NSString).deletingPathExtension
                let order = StemSet.ordered(flat)
                plan.files = order.map { folder + "/" + $0 }
                plan.entries = order.compactMap { name in audio.first { ($0.name as NSString).lastPathComponent == name } }
                plan.archive = archive
                plan.folder = folder
            } else if StemSet.isAudio(path) {
                return (nil, fail("invalid_params", "path is a single audio file: use import_audio for one file, or give a folder, a .zip, or paths: [...]"))
            } else {
                return (nil, fail("unsupported_format", "path must be a folder of audio files or a .zip archive of them"))
            }
        }
        guard !plan.files.isEmpty else { return (nil, fail("no_stems_found", "no audio file (\(StemSet.audioExtensions.sorted().joined(separator: ", "))) was found there")) }
        guard plan.files.count <= StemSet.limit else {
            return (nil, fail("too_many_files", "\(plan.files.count) audio files: a set of stems has \(StemSet.limit) at most. Give the files you want with paths: [...]"))
        }
        plan.tracks = StemSet.trackNames(for: plan.files)
        return (plan, nil)
    }

    static func importStemsCommand(params: [String: Value]) async -> CallTool.Result {
        let started = Date()
        func elapsed() -> Double { (Date().timeIntervalSince(started) * 10).rounded() / 10 }
        let (found, failure) = stemPlan(params: params)
        guard let plan = found else { return failure ?? fail("invalid_params", "the stems could not be read") }

        // --- Ce que l'appelant sait de la chanson : tempo, temps, sections, tonalité.
        let analysis = objectParam(params["analysis"]) ?? [:]
        func given(_ key: String) -> Value? { if let v = params[key], !v.isNull { return v }; if let v = analysis[key], !v.isNull { return v }; return nil }
        let atBar = intParamOrNil(params, "bar") ?? 1
        guard (1...9999).contains(atBar) else { return fail("invalid_params", "bar must be 1..9999") }
        let beatsPerBar = given("time_signature") == nil ? 4 : (wholeNumber(given("time_signature")) ?? 0)
        guard (1...16).contains(beatsPerBar) else { return fail("invalid_params", "time_signature is the number of beats in a bar (1..16; 4 by default)") }
        var beats: [(time: Double, position: Int)] = []
        for item in arrayParam(given("beats")) ?? [] {
            guard let o = item.objectValue, let t = number(o["time_s"] ?? o["time"]), (0...86_400).contains(t) else { continue }
            beats.append((t, wholeNumber(o["bar_position"] ?? o["position"]) ?? 0))
        }
        let grid = StemSet.grid(beats: beats)
        var bpm: Double? = nil
        var bpmSource = "none"
        if let asked = number(params["bpm"]) {
            guard (5...990).contains(asked) else { return fail("invalid_params", "bpm must be a number from 5 to 990") }
            bpm = (asked * 10000).rounded() / 10000; bpmSource = "bpm"
        } else if let grid { bpm = grid.bpm; bpmSource = "beats (\(grid.beats) beats, least squares)" }
        else if let stated = number(analysis["bpm"]), (5...990).contains(stated) { bpm = (stated * 10000).rounded() / 10000; bpmSource = "analysis.bpm" }
        else if let named = StemSet.bpm(inName: plan.sourceName) { bpm = named; bpmSource = "name of the archive or folder" }
        let tempoChoice = stringParam(params, "tempo").lowercased()
        guard ["", "set", "keep", "map"].contains(tempoChoice) else { return fail("invalid_params", "tempo must be 'set' (the project takes the stems' tempo), 'map' (a tempo map that follows the song's beats) or 'keep'; without it the tempo is set only when the project holds no region yet") }
        // La carte de tempo est calculée dès que les temps sont connus (pour dire ce qu'elle apporterait) ; elle n'est écrite
        // qu'avec tempo: 'map'.
        let tempoMap = beats.isEmpty ? nil : StemSet.tempoMap(beats: beats, beatsPerBar: beatsPerBar, atBar: atBar)
        let wantsMap = tempoChoice == "map"
        if wantsMap {
            guard number(params["bpm"]) == nil else { return fail("invalid_params", "tempo: 'map' follows the beats: give either bpm (one tempo) or tempo: 'map', not both") }
            guard tempoMap != nil else {
                return fail("invalid_params", "tempo: 'map' needs the song's beats in order (beats: [{time_s, bar_position}], at the top level or inside analysis), at least three bars of them. Without beats, give bpm or use tempo: 'set'")
            }
        }

        var sections: [(start: Double, name: String)] = []
        var fixedMarkers: [StemSet.Marker] = []
        for item in (arrayParam(params["markers"]) ?? arrayParam(given("sections")) ?? []) {
            guard let o = item.objectValue else { continue }
            let name = String(((o["name"] ?? o["label"])?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
            guard !name.isEmpty else { continue }
            if let bar = wholeNumber(o["bar"]), (1...9999).contains(bar) { fixedMarkers.append(.init(bar: bar, name: name, offBeats: 0)) }
            else if let start = number(o["start_s"] ?? o["seconds"] ?? o["start"]) { sections.append((start, name)) }
        }
        let wantsMarkers = boolParamOrNil(params, "markers") != false
        func markerPlan(_ tempo: Double?) -> [StemSet.Marker] {
            guard wantsMarkers else { return [] }
            var all = fixedMarkers
            if wantsMap, let tempoMap { all += StemSet.markers(sections: sections, map: tempoMap) }
            else if let tempo { all += StemSet.markers(sections: sections, bpm: tempo, beatsPerBar: beatsPerBar, atBar: atBar) }
            var seen = Set<Int>()
            return all.sorted { $0.bar < $1.bar }.filter { seen.insert($0.bar).inserted }
        }
        let keyText = given("key")?.stringValue ?? ""

        // --- Le plan, tel qu'il sera rendu (dry_run) ou exécuté.
        let manager = FileManager.default
        var toExtract: [(entry: StemZip.Entry, destination: String)] = []
        for (file, entry) in zip(plan.files, plan.entries) {
            if let size = (try? manager.attributesOfItem(atPath: file))?[.size] as? NSNumber {
                guard size.uint64Value == entry.size else {
                    return fail("file_exists", "\(file) already exists with another size than in the archive: nothing is overwritten. Give into: '/another/folder', or remove that file")
                }
            } else { toExtract.append((entry, file)) }
        }
        var o: [String: Any] = ["tool": toolName, "command": "import_stems", "bar": atBar,
                                "stems": zip(plan.files, plan.tracks).map { ["file": ($0.0 as NSString).lastPathComponent, "track": $0.1] },
                                "stems_folder": plan.folder]
        if let bpm { o["bpm"] = bpm; o["bpm_source"] = wantsMap ? "average of the beats, for information: the tempo map below is what is written" : bpmSource }
        if let grid {
            o["grid"] = ["bpm": grid.bpm, "first_downbeat_ms": (grid.firstDownbeat * 10000).rounded() / 10, "max_off_ms": grid.maxOffMs]
        }
        func mapRow(_ map: StemSet.TempoMap) -> [String: Any] {
            var row: [String: Any] = ["events": map.events.map { ["bar": $0.bar, "bpm": $0.bpm] as [String: Any] }, "count": map.events.count,
                                      "max_off_ms": map.maxOffMs, "tolerance_ms": map.toleranceMs, "first_downbeat_bar": map.firstDownbeatBar]
            if map.leadIn >= 0.002 {
                let ms = Int((map.leadIn * 1000).rounded())
                row["lead_in_ms"] = ms
                row["lead_in_note"] = map.firstDownbeatBar == atBar
                    ? "the first downbeat is \(ms) ms after the start of the files: bar \(atBar) is made that much longer, and every bar line from bar \(atBar + 1) on sits on a downbeat"
                    : "the song's first downbeat sits on bar \(map.firstDownbeatBar): what comes before it (a pick-up, a silence) fills the bar(s) before"
            }
            return row
        }
        if wantsMap, let tempoMap { o["tempo_map"] = mapRow(tempoMap) }
        else if let grid, let tempoMap, tempoChoice != "keep", grid.maxOffMs > 25 || grid.firstDownbeat > 0.02 {
            o["grid_note"] = "with one tempo the music will not sit on Logic's bar lines: the song's beats move up to \(Int(grid.maxOffMs.rounded())) ms around a regular grid, and its first downbeat is \(Int((grid.firstDownbeat * 1000).rounded())) ms after the start of the files. tempo: 'map' writes \(tempoMap.events.count) tempo event(s) instead, which keep every bar line within \(Int(tempoMap.maxOffMs.rounded(.up))) ms of the song's downbeats"
        }
        if !keyText.isEmpty { o["key"] = keyText; o["key_note"] = "reported only: the project key signature is not changed" }
        if plan.archive != nil { o["archive"] = ["to_extract": toExtract.count, "already_there": plan.files.count - toExtract.count,
                                                 "bytes_to_write": toExtract.reduce(UInt64(0)) { $0 + $1.entry.size }] as [String: Any] }
        func markerRows(_ list: [StemSet.Marker]) -> [[String: Any]] { list.map { ["bar": $0.bar, "name": $0.name, "off_beats": $0.offBeats] } }

        guard StemSet.panelReachable(plan.folder) else {
            return fail("folder_not_reachable", "Logic's file panel cannot reach \(plan.folder): put the stems under your home folder (not Library, not a hidden folder) or on a mounted volume"
                + (plan.archive != nil ? ", or give into: '/a/folder/there'" : ""))
        }
        if boolParamOrNil(params, "dry_run") == true {
            o["dry_run"] = true
            o["markers"] = markerRows(markerPlan(bpm))
            if bpm == nil, !sections.isEmpty { o["markers_note"] = "sections are given in seconds: their bars will be computed from the project tempo when the command runs" }
            o["note"] = "nothing was done. With confirmed: true: " + (toExtract.isEmpty ? "" : "\(toExtract.count) file(s) are written to stems_folder; ")
                + "one audio track per stem is created, named, and its file placed at bar \(atBar)"
                + (wantsMap ? "; \(tempoMap?.events.count ?? 0) tempo event(s) are written from bar \(atBar) (tempo_map)"
                    : bpm != nil && tempoChoice != "keep" ? "; the project tempo becomes \(tempoText(bpm!)) if the project holds no region yet (or tempo: 'set')" : "")
            return ok(o)
        }
        guard isConfirmed(params) else {
            return fail("confirmation_required", "import_stems creates \(plan.files.count) audio track(s) in the open project"
                + (toExtract.isEmpty ? "" : ", writes \(toExtract.count) file(s) to \(plan.folder)")
                + (wantsMap ? ", and writes a tempo map of \(tempoMap?.events.count ?? 0) event(s)"
                    : bpm != nil && tempoChoice != "keep" ? ", and may set the project tempo to \(tempoText(bpm!))" : "")
                + ": call again with confirmed: true (dry_run: true shows the plan first)")
        }
        guard let app = Logic.app(), let main = Logic.mainWindow() else {
            return fail("logic_not_running", "Logic Pro is not running or not reachable through Accessibility")
        }
        if let report = alertReport(app, stage: "before_import", command: "import_stems") { return report }

        // --- 1. Les fichiers du zip, écrits une fois pour toutes à côté de l'archive (Logic lit ces fichiers à leur place).
        if !toExtract.isEmpty, let archive = plan.archive {
            do { try manager.createDirectory(atPath: plan.folder, withIntermediateDirectories: true) }
            catch { return fail("write_failed", "the folder \(plan.folder) could not be created: \(error.localizedDescription)") }
            let needed = toExtract.reduce(UInt64(0)) { $0 + $1.entry.size }
            if let free = (try? URL(fileURLWithPath: plan.folder).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage,
               free > 0, UInt64(free) < needed + 200_000_000 {
                return fail("disk_full", "the stems need \(needed / 1_000_000) MB and the disk of \(plan.folder) has \(free / 1_000_000) MB free: give into: '/a/folder/on/another/disk'")
            }
            for item in toExtract {
                do { try StemZip.extract(item.entry, from: archive, to: URL(fileURLWithPath: item.destination)) }
                catch let failure as StemZip.Failure { return fail(failure.code, failure.hint) }
                catch { return fail("zip_damaged", "the archive could not be read") }
            }
            o["extracted"] = toExtract.count
            o["extract_seconds"] = elapsed()
        }

        /// Une étape = une commande existante, avec ses propres relectures, notée au journal comme dans `batch`.
        func step(_ name: String, _ p: [String: Value]) async -> (good: Bool, verified: Bool, object: [String: Any]) {
            guard let spec = commandsByName[name] else { return (false, false, ["error": "unknown_command"]) }
            if spec.waitsForQuietKeyboard, await waitKeyboardQuiet(timeout: 60) >= 59.5 {
                return (false, false, ["error": "user_busy", "hint": "the user has been typing for 60 s: \(name) opens a Logic menu, which would capture the keyboard"])
            }
            let at = Date()
            prepareWalks(for: name)
            let result = await spec.run(name, p)
            let read = outcome(of: result)
            Journal.shared.add(CallRecord(at: at, command: "import_stems › " + name, params: shortParams(p), success: read.success,
                                          verified: read.verified, error: read.error, seconds: Date().timeIntervalSince(at)))
            return (read.success, read.verified, read.object)
        }
        func brief(_ object: [String: Any]) -> [String: Any] {
            var out: [String: Any] = [:]
            for key in ["error", "hint", "dialog_text", "dialog_buttons", "stage"] { if let v = object[key] { out[key] = v } }
            return out
        }
        func stopped(_ hint: String, _ extra: [String: Any] = [:]) -> CallTool.Result {
            unverified(o.merging(extra) { $1 }.merging(["seconds": elapsed(), "hint": hint]) { $1 })
        }

        // --- 2. Ce que le projet contient déjà : un stem en place est sauté (l'appel se reprend sans rien doubler).
        let before = tracksReport(main: main)
        let rowsBefore = (before["tracks"] as? [[String: Any]]) ?? []
        let projectHadRegions = !Logic.regions(main).regions.isEmpty
        func regionNames(_ row: [String: Any]) -> [String] { ((row["regions"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String } }
        func alreadyIn(_ index: Int) -> Bool {
            let base = ((plan.files[index] as NSString).lastPathComponent as NSString).deletingPathExtension
            return rowsBefore.contains { row in
                (row["name"] as? String) == plan.tracks[index]
                    && regionNames(row).contains { $0.localizedCaseInsensitiveContains(base) || base.localizedCaseInsensitiveContains($0) }
            }
        }
        let pending = plan.files.indices.filter { !alreadyIn($0) }

        // --- 3. Le tempo d'abord : un stem posé à un autre tempo que le sien ne tombe plus sur la grille.
        var tempoRow: [String: Any] = [:]
        let setTempo = !wantsMap && bpm != nil && (tempoChoice == "set" || (tempoChoice.isEmpty && !projectHadRegions))
        let budget = min(max(number(params["max_seconds"]) ?? 110, 20), 900)
        if wantsMap, let tempoMap {
            // La Tempo List est ouverte une fois pour toute la carte (chaque tempo_event la trouve ouverte), puis refermée.
            var openedList = false
            if listWindow(app, suffix: " - Tempo") == nil {
                _ = await step("local_menu", ["menu": .string("Edit"), "area": .string("tracks"), "path": .string("Tempo > Show Tempo List"), "confirmed": .bool(true)])
                for _ in 0..<30 where listWindow(app, suffix: " - Tempo") == nil { try? await Task.sleep(for: .milliseconds(100)) }
                openedList = listWindow(app, suffix: " - Tempo") != nil
            }
            func closeList() async { if openedList, let w = listWindow(app, suffix: " - Tempo") { await closeWindow(w) } }
            let listed = await step("tempo_event", [:])
            guard listed.good, let existing = listed.object["events"] as? [[String: Any]] else {
                await closeList()
                return stopped("the Tempo List could not be read: nothing was changed", ["tempo_map": mapRow(tempoMap).merging(brief(listed.object)) { $1 }])
            }
            func barOf(_ e: [String: Any]) -> Int { (e["bar"] as? NSNumber)?.intValue ?? 0 }
            func onBarLine(_ e: [String: Any]) -> Bool { ((e["position"] as? String) ?? "").split(separator: " ").dropFirst().allSatisfy { $0 == "1" } }
            let mapBars = Set(tempoMap.events.map(\.bar))
            let foreign = existing.filter { barOf($0) >= atBar && !(mapBars.contains(barOf($0)) && onBarLine($0)) }
            guard foreign.isEmpty else {
                await closeList()
                return stopped("the project already holds tempo changes that are not part of this map (tempo_map.other_events): delete them first (tempo_event {action: 'delete', bar}), or call again with tempo: 'keep' or 'set'. Nothing was changed",
                               ["tempo_map": mapRow(tempoMap).merging(["other_events": foreign]) { $1 }])
            }
            var written = 0, alreadyThere = 0, left = 0
            var eventSeconds: [Double] = []
            for (n, event) in tempoMap.events.enumerated() {
                let now = existing.first { barOf($0) == event.bar }
                if let value = (now?["bpm"] as? NSNumber)?.doubleValue, abs(value - event.bpm) < 0.00006 { alreadyThere += 1; continue }
                let average = eventSeconds.isEmpty ? 8.0 : eventSeconds.reduce(0, +) / Double(eventSeconds.count)
                if written > 0, elapsed() + average > budget { left = tempoMap.events.count - n; break }
                let at = Date()
                let done = event.bar == 1
                    ? await step("tempo", ["bpm": .double(event.bpm), "confirmed": .bool(true)])
                    : await step("tempo_event", ["action": .string(now == nil ? "create" : "set"), "bar": .int(event.bar), "bpm": .double(event.bpm), "confirmed": .bool(true)])
                guard done.good else {
                    await closeList()
                    return stopped("the tempo event at bar \(event.bar) (\(tempoText(event.bpm))) could not be written: the map is incomplete. Call again with the same parameters to continue (events already right are skipped), or with tempo: 'keep'",
                                   ["tempo_map": mapRow(tempoMap).merging(brief(done.object)) { $1 }.merging(["written": written, "already_there": alreadyThere]) { $1 }])
                }
                written += 1
                eventSeconds.append(Date().timeIntervalSince(at))
            }
            await closeList()
            o["tempo_map"] = mapRow(tempoMap).merging(["written": written, "already_there": alreadyThere]) { $1 }
            if left > 0 {
                o["tempo_map"] = mapRow(tempoMap).merging(["written": written, "already_there": alreadyThere, "left": left]) { $1 }
                o["complete"] = false
                o["seconds"] = elapsed()
                o["hint"] = "the time budget (max_seconds: \(Int(budget))) was reached while writing the tempo map, \(left) event(s) left: call import_stems again with the same parameters, what is already right is skipped"
                return ok(o)
            }
        }
        if let bpm, setTempo {
            let read = await step("tempo", [:])
            let current = (read.object["bpm"] as? NSNumber)?.doubleValue
            if let current, abs(current - bpm) < 0.00005 {
                tempoRow = ["bpm": bpm, "changed": false]
            } else {
                let set = await step("tempo", ["bpm": .double(bpm), "confirmed": .bool(true)])
                tempoRow = ["bpm": bpm, "changed": set.good, "before": current ?? NSNull()]
                guard set.good else {
                    return stopped("the project tempo could not be set to \(tempoText(bpm)): nothing was imported (stems placed at another tempo would not sit on the grid). Set it yourself with tempo, or call again with tempo: 'keep'",
                                   ["tempo": tempoRow.merging(brief(set.object)) { $1 }])
                }
            }
        } else if let bpm, !wantsMap {
            tempoRow = ["bpm": bpm, "changed": false,
                        "kept": tempoChoice == "keep" ? "tempo: 'keep'" : "the project already holds regions: its tempo is not changed without tempo: 'set'"]
        }
        if !tempoRow.isEmpty { o["tempo"] = tempoRow }

        // --- 4. Un stem après l'autre : une piste, le fichier à la mesure demandée, le nom.
        var rows: [[String: Any]] = plan.files.indices.filter { alreadyIn($0) }.map {
            ["file": (plan.files[$0] as NSString).lastPathComponent, "track": plan.tracks[$0], "status": "already_in"]
        }
        var remaining: [String] = []
        var allGood = true
        var perStem: [Double] = []
        // Un projet neuf arrive avec une piste audio vide : le premier stem la prend au lieu de laisser une piste morte en tête.
        var reuseFirst = rowsBefore.count == 1 && regionNames(rowsBefore[0]).isEmpty
            && ((rowsBefore[0]["name"] as? String) ?? "").range(of: "^Audio \\d+$", options: .regularExpression) != nil
        for (position, index) in pending.enumerated() {
            let file = plan.files[index], track = plan.tracks[index]
            let average = perStem.isEmpty ? 14.0 : perStem.reduce(0, +) / Double(perStem.count)
            if position > 0, elapsed() + average > budget {
                remaining = pending[position...].map { (plan.files[$0] as NSString).lastPathComponent }
                break
            }
            let stemStarted = Date()
            var row: [String: Any] = ["file": (file as NSString).lastPathComponent, "track": track]
            var trackIndex: Int? = nil
            if reuseFirst {
                reuseFirst = false
                let selected = await step("track_select", ["index": .int(0)])
                if selected.good { trackIndex = 0; row["reused_empty_track"] = true }
            }
            if trackIndex == nil {
                let created = await step("new_tracks", ["type": .string("audio"), "count": .int(1), "confirmed": .bool(true)])
                guard created.good else {
                    rows.append(row.merging(["status": "failed", "at": "new_tracks"]) { $1 }.merging(brief(created.object)) { $1 })
                    allGood = false
                    break
                }
                trackIndex = (created.object["created_track_index"] as? NSNumber)?.intValue
                    ?? Logic.trackHeaders(main).first { (attr($0, kAXSelectedAttribute) as? Bool) == true }.flatMap { Logic.trackIndex(fromLabel: str($0, kAXDescriptionAttribute)) }
            }
            guard let target = trackIndex else {
                rows.append(row.merging(["status": "failed", "at": "new_tracks", "hint": "the new track was created but its place in the track list could not be read"]) { $1 })
                allGood = false
                break
            }
            row["track_index"] = target
            let moved = await step("goto", ["bar": .int(atBar)])
            guard moved.good else {
                rows.append(row.merging(["status": "failed", "at": "goto"]) { $1 }.merging(brief(moved.object)) { $1 })
                allGood = false
                break
            }
            let imported = await step("import_audio", ["path": .string(file), "tempo": .string("keep"), "confirmed": .bool(true)])
            let region = imported.object["region"] as? [String: Any]
            let landedTrack = (region?["track_index"] as? NSNumber)?.intValue, landedBar = (region?["start_bar"] as? NSNumber)?.intValue
            guard imported.good, let landedTrack, let landedBar else {
                rows.append(row.merging(["status": "failed", "at": "import_audio"]) { $1 }.merging(brief(imported.object)) { $1 })
                allGood = false
                break
            }
            row["region"] = ["start_bar": landedBar, "end_bar": (region?["end_bar"] as? NSNumber)?.intValue ?? 0, "track_index": landedTrack]
            guard landedTrack == target, landedBar == atBar else {
                rows.append(row.merging(["status": "misplaced", "hint": "the file was imported, but Logic put it on track \(landedTrack) at bar \(landedBar) instead of track \(target) at bar \(atBar): nothing more was imported"]) { $1 })
                allGood = false
                break
            }
            let renamed = await step("track_rename", ["index": .int(target), "to": .string(track), "confirmed": .bool(true)])
            if renamed.good { row["status"] = "imported" } else {
                row.merge(brief(renamed.object)) { $1 }
                row["status"] = "imported_not_renamed"
                allGood = false
            }
            perStem.append(Date().timeIntervalSince(stemStarted))
            row["seconds"] = (perStem.last! * 10).rounded() / 10
            rows.append(row)
            if !renamed.good { break }   // un stem non nommé serait importé une seconde fois à la reprise : on s'arrête là
        }
        o["results"] = rows
        o["imported"] = rows.filter { ($0["status"] as? String) == "imported" }.count
        o["already_in"] = rows.filter { ($0["status"] as? String) == "already_in" }.count

        // --- 5. Les marqueurs, quand tout est en place.
        if allGood, remaining.isEmpty {
            var tempoForMarkers = bpm
            if !wantsMap, tempoForMarkers == nil || !setTempo { tempoForMarkers = ((await step("tempo", [:])).object["bpm"] as? NSNumber)?.doubleValue ?? bpm }
            let wanted = markerPlan(tempoForMarkers)
            if !wanted.isEmpty {
                let existing = (((await step("marker", [:])).object["markers"] as? [[String: Any]]) ?? []).compactMap { ($0["bar"] as? NSNumber)?.intValue }
                let missing = wanted.filter { !existing.contains($0.bar) }
                var markerInfo: [String: Any] = ["planned": markerRows(wanted), "already_there": wanted.count - missing.count]
                if !missing.isEmpty {
                    let made = await step("marker", ["action": .string("create"), "confirmed": .bool(true),
                                                     "markers": .array(missing.map { .object(["bar": .int($0.bar), "name": .string($0.name)]) })])
                    markerInfo["created"] = made.good ? missing.count : 0
                    if !made.good { markerInfo.merge(brief(made.object)) { $1 }; allGood = false }
                }
                o["markers"] = markerInfo
            }
        }

        // --- 6. Relecture d'ensemble : chaque stem a sa piste à son nom, avec une région à la mesure demandée.
        let after = (tracksReport(main: main)["tracks"] as? [[String: Any]]) ?? []
        var seen = 0
        for index in plan.files.indices {
            let hit = after.contains { row in
                (row["name"] as? String) == plan.tracks[index]
                    && ((row["regions"] as? [[String: Any]]) ?? []).contains { ($0["start_bar"] as? NSNumber)?.intValue == atBar }
            }
            if hit { seen += 1 }
        }
        o["read_back"] = ["stems_seen_in_track_list": seen, "of": plan.files.count,
                          "note": "only the tracks shown in the track list are read: a taller Logic window shows more"] as [String: Any]
        // Avec une carte de tempo : un fichier dure ce qu'il dure, donc sa fin, lue en mesures, doit tomber où la carte le dit.
        // Sinon Logic a étiré l'audio (Flex & Follow), ou la carte du projet n'est pas celle qu'on vient d'écrire.
        var lengthsOff = false
        if wantsMap, let tempoMap, beatsPerBar == 4, allGood, remaining.isEmpty {
            let ends = Logic.regionHelpTexts(main).compactMap { item -> (track: Int, end: Double)? in
                guard let bounds = regionBounds(help: item.help), Int(bounds.start.rounded()) == atBar, abs(bounds.start - bounds.start.rounded()) < 0.001 else { return nil }
                return (item.trackIndex, bounds.end)
            }
            var checked = 0, asExpected = 0
            var worst = 0.0
            for index in plan.files.indices {
                guard let row = after.first(where: { ($0["name"] as? String) == plan.tracks[index] }), let track = (row["index"] as? NSNumber)?.intValue,
                      let end = ends.first(where: { $0.track == track })?.end, let seconds = audioSeconds(plan.files[index]) else { continue }
                let expected = tempoMap.bar(at: seconds)
                checked += 1
                worst = max(worst, abs(end - expected))
                if abs(end - expected) <= 0.05 { asExpected += 1 }
            }
            if checked > 0 {
                var check: [String: Any] = ["regions_checked": checked, "end_where_the_map_says": asExpected, "largest_gap_bars": (worst * 1000).rounded() / 1000]
                if asExpected < checked {
                    lengthsOff = true
                    check["note"] = "a region does not end where the tempo map puts the end of its file: Logic stretched the audio (Flex & Follow on the region), or the project's tempo map is not the one written here. Read tempo_event {} and the region's Flex & Follow setting"
                }
                o["length_check"] = check
            }
        }
        o["seconds"] = elapsed()
        if !wantsMap, let grid, grid.firstDownbeat > 0.02 {
            o["downbeat_note"] = "the first downbeat is \(Int((grid.firstDownbeat * 1000).rounded())) ms after the start of the files: the music sits that much after Logic's bar lines"
        }
        if !remaining.isEmpty {
            o["complete"] = false
            o["remaining"] = remaining
            o["hint"] = "the time budget (max_seconds: \(Int(budget))) was reached with \(remaining.count) stem(s) left: call import_stems again with the same parameters, the stems already in are skipped"
            return allGood ? ok(o) : unverified(o)
        }
        o["complete"] = allGood
        guard allGood else {
            return unverified(o.merging(["hint": "one step did not succeed (see results): what was done stays in the project. Fix the cause, then call again with the same parameters: the stems already in are skipped"]) { $1 })
        }
        if seen < plan.files.count || lengthsOff { o["verified"] = false }
        return ok(o)
    }
}
