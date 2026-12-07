import AppKit
import ApplicationServices
import Foundation
import MCP

/// Piloter Logic SANS JAMAIS le mettre au premier plan
/// ni taper au clavier, pour que l'utilisateur puisse écrire dans son terminal pendant que l'agent travaille (ses lettres
/// partaient dans Logic et déclenchaient des raccourcis : S = solo, espace = lecture…).
///
/// Tout passe par l'Accessibilité, mesuré en direct le 08/11/2026 sur Creator Studio 12.3.1 :
///   - barre de contrôle : case « Play » (valeur 1 = lecture), bouton « Stop », curseurs « bar » / « beat » (AXIncrement,
///     AXDecrement), curseur « Tempo » ; cases des panneaux « Mixer », « Library », « Loop Browser », « Editors »… ;
///   - menu du clic droit d'une région : action AXShowMenu (renvoie -25204 mais le menu s'ouvre), éléments lus par
///     leur position à l'écran (AXUIElementCopyElementAtPosition), titre vérifié avant de presser ;
///   - Stem Splitter : feuille avec 6 cases et un bouton « Apply » (description) ;
///   - import MIDI : File ▸ Import ▸ MIDI File…, même fenêtre de choix que l'audio (barre latérale + colonnes).
extension Nucleus {
    static let panelNames = ["Mixer", "Library", "Inspector", "Editors", "Loop Browser", "Browsers", "Smart Controls",
                             "List Editors", "Note Pads", "Toolbar", "Quick Help"]
    /// Éléments du menu du clic droit d'une région que l'outil accepte de presser (rien de destructif).
    static let regionMenuAllowed: Set<String> = ["Mute Regions/Cells", "Unmute Regions/Cells", "Stem Splitter…"]

    static func controlCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        guard let app = Logic.app(),
              let main = Logic.mainWindow() else {
            return fail("logic_not_running", "Logic Pro is not running or its main window is not reachable")
        }
        AXUIElementSetMessagingTimeout(app, 2.0)
        if let report = alertReport(app, stage: "before_\(command)", command: command) { return report }
        switch command {
        case "transport": return await transportCommand(main: main, params: params)
        case "control_bar": return await controlBarCommand(main: main, params: params)
        case "import_midi": return await importMidiCommand(app: app, main: main, params: params)
        case "export_midi": return await exportMidiCommand(app: app, main: main, params: params)
        case "region_notes": return await regionNotesCommand(app: app, main: main, params: params)
        case "mixer": return mixerOverviewCommand(main: main)
        case "record": return await recordCommand(app: app, main: main, params: params)
        case "goto": return await gotoCommand(main: main, params: params)
        case "panel": return await panelCommand(main: main, params: params)
        case "sequence": return await sequenceCommand(app: app, main: main, params: params)
        case "region_menu": return await regionMenuCommand(app: app, main: main, params: params)
        case "stem_split": return await stemSplitCommand(app: app, main: main, params: params)
        case "insert": return await insertCommand(app: app, main: main, params: params)
        default: return fail("unknown_command", command)
        }
    }

    // MARK: - Barre de contrôle

    static func position(_ e: AXUIElement) -> CGPoint {
        var p = CGPoint.zero
        p = pointOf(e)
        return p
    }

    /// Un contrôle de la barre de contrôle par sa description (le plus haut à l'écran : « Solo » existe aussi dans les pistes).
    /// Le nom d'un contrôle sans le raccourci que Logic 13 colle parfois à sa description après trois espaces
    /// (« Stop   0 », relevé le 15/11/2026 ; « Play » reste « Play »).
    static func controlName(_ description: String) -> String {
        guard let gap = description.range(of: "   ") else { return description }
        return String(description[..<gap.lowerBound])
    }

    static func controlBar(_ main: AXUIElement, _ desc: String, roles: Set<String> = ["AXButton", "AXCheckBox", "AXSlider"]) -> AXUIElement? {
        var hits: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            if roles.contains(str(e, kAXRoleAttribute)), controlName(str(e, kAXDescriptionAttribute)) == desc { hits.append(e) }
            guard depth > 0 else { return }
            for c in children(e) { walk(c, depth - 1) }
        }
        // D'abord la barre de contrôle elle-même (Logic 13 : une barre d'outils et un groupe « Control Bar »), puis toute la
        // fenêtre si rien n'y est : sur Logic 13 un parcours complet coûtait plus d'une seconde à CHAQUE contrôle cherché.
        for zone in Logic.areas(main, "Control Bar") { walk(zone, 6) }
        if hits.isEmpty { walk(main, 7) }
        return hits.min { position($0).y < position($1).y }
    }

    static func isPlaying(_ main: AXUIElement) -> Bool? {
        guard let play = controlBar(main, "Play") else { return nil }
        return (attr(play, kAXValueAttribute) as? Int).map { $0 == 1 }
    }

    static func transportCommand(main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        var action = stringParam(params, "action").lowercased()
        // Sans action : l'état du transport, en lecture seule.
        if action.isEmpty { return ok(["tool": toolName, "command": "transport", "action": "read"].merging(transportState(main)) { $1 }) }
        let steps = min(max(intParamOrNil(params, "bars") ?? 1, 1), 9999)
        switch action {
        case "rewind", "back": return await moveBars(main, by: -steps, command: "transport", action: "rewind")
        case "forward", "fast_forward": return await moveBars(main, by: steps, command: "transport", action: "forward")
        case "start", "beginning":
            let reached = await gotoBar(main, bar: 1, beat: 1)
            let o: [String: Any] = ["tool": toolName, "command": "transport", "action": "start", "position": reached.position]
            return reached.ok ? ok(o) : unverified(o.merging(["hint": "the position display did not read back 1.1"]) { $1 })
        default: break
        }
        // Logic n'a pas de pause distincte : Stop arrête la lecture et laisse la tête où elle est.
        let paused = action == "pause"
        if paused { action = "stop" }
        guard ["play", "stop"].contains(action) else {
            return fail("invalid_params", "transport takes action: play | stop | pause | rewind | forward | start (nothing = read the state); rewind and forward take bars: n")
        }
        let wantPlaying = action == "play"
        if isPlaying(main) == wantPlaying {
            return ok(["tool": toolName, "command": "transport", "action": action, "playing": wantPlaying, "note": "already in that state"])
        }
        guard let button = controlBar(main, wantPlaying ? "Play" : "Stop") else {
            return fail("control_not_found", "the \(wantPlaying ? "Play" : "Stop") control was not found in the control bar")
        }
        press(button)
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if isPlaying(main) == wantPlaying {
                return ok(["tool": toolName, "command": "transport", "action": action, "playing": wantPlaying,
                           "position": positionText(main)])
            }
        }
        return unverified(["tool": toolName, "command": "transport", "action": action, "playing": isPlaying(main) ?? NSNull(),
                           "hint": "the Play control did not read back the requested state within 2 s"])
    }

    /// Un curseur de la POSITION DE LECTURE (« bar », « beat », « division », « tick »). Mesuré le 13/11/2026 sur le projet de
    /// En affichage personnalisé, la barre de contrôle montre aussi les deux locators du cycle, avec des curseurs du
    /// même nom, et celui du locator gauche est plus HAUT à l'écran que celui de la position. `controlBar` (« le plus haut »)
    /// prenait donc le locator : `goto` croyait déplacer la tête de lecture et ne la bougeait pas. La position est toujours le
    /// groupe le plus à GAUCHE ; les locators sont à sa droite.
    static func positionSlider(_ main: AXUIElement, _ desc: String) -> AXUIElement? {
        var hits: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            if str(e, kAXRoleAttribute) == "AXSlider", str(e, kAXDescriptionAttribute) == desc { hits.append(e) }
            guard depth > 0 else { return }
            for c in children(e) { walk(c, depth - 1) }
        }
        for zone in Logic.areas(main, "Control Bar") { walk(zone, 6) }
        if hits.isEmpty { walk(main, 7) }
        guard let top = hits.map({ position($0).y }).min() else { return nil }
        // Seulement la barre de contrôle (ses deux lignes), puis le plus à gauche.
        return hits.filter { position($0).y <= top + 45 }.min { position($0).x < position($1).x }
    }

    static func positionText(_ main: AXUIElement) -> String {
        let bar = positionSlider(main, "bar").map { str($0, kAXValueAttribute) } ?? "?"
        let beat = positionSlider(main, "beat").map { str($0, kAXValueAttribute) } ?? "?"
        return "\(bar).\(beat)"
    }

    /// Amène un curseur de position (« bar » ou « beat ») à `target`, avec relecture. Mesuré le 08/11/2026 :
    /// AXIncrement / AXDecrement font un saut de 10, une écriture d'AXValue avance d'UN cran vers la valeur écrite.
    /// Donc : sauts de 10 tant que l'écart est ≥ 10, puis écritures de la cible.
    static func stepSlider(_ slider: AXUIElement, to target: Int, maxSteps: Int) async -> Int? {
        func value() -> Int? { Int(str(slider, kAXValueAttribute)) }
        for _ in 0..<maxSteps {
            guard let v = value() else { return nil }
            if v == target { return v }
            if abs(target - v) >= 10 {
                _ = AXUIElementPerformAction(slider, (target > v ? kAXIncrementAction : kAXDecrementAction) as CFString)
            } else {
                _ = AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, NSNumber(value: target))
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return value()
    }

    static func gotoBar(_ main: AXUIElement, bar: Int, beat: Int = 1) async -> (ok: Bool, position: String) {
        guard let barSlider = positionSlider(main, "bar"), let beatSlider = positionSlider(main, "beat") else { return (false, "?") }
        let current = Int(str(barSlider, kAXValueAttribute)) ?? 1
        let b = await stepSlider(barSlider, to: bar, maxSteps: abs(current - bar) / 10 + 30)
        let t = await stepSlider(beatSlider, to: beat, maxSteps: 12)
        // Pile sur le temps : après une lecture arrêtée, la tête reste entre deux temps (3.4.2.33 le 13/11/2026), et ce qui est
        // posé « à la tête de lecture » tombait alors hors grille. Division et tick sont ramenés à 1 quand ils sont affichés.
        var exact = true
        for (name, steps) in [("division", 12), ("tick", 60)] {
            guard let slider = positionSlider(main, name), Int(str(slider, kAXValueAttribute)) != nil else { continue }
            if await stepSlider(slider, to: 1, maxSteps: steps) != 1 { exact = false }
        }
        return (b == bar && t == beat && exact, positionText(main))
    }

    static func gotoCommand(main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        // Déplacement relatif : `bars: -4` recule de quatre mesures depuis la tête de lecture.
        if params["bar"] == nil, let delta = intParamOrNil(params, "bars"), (-9999...9999).contains(delta) {
            return await moveBars(main, by: delta, command: "goto", action: "relative")
        }
        guard let bar = intParamOrNil(params, "bar"), (1...9999).contains(bar) else {
            return fail("invalid_params", "goto requires bar: 1..9999 (optional beat: 1..16), or bars: ±n to move from the playhead")
        }
        let beat = intParamOrNil(params, "beat") ?? 1
        let reached = await gotoBar(main, bar: bar, beat: beat)
        let o: [String: Any] = ["tool": toolName, "command": "goto", "requested": "\(bar).\(beat)", "position": reached.position,
                                "playing": isPlaying(main) ?? NSNull()]
        return reached.ok ? ok(o) : unverified(o.merging(["hint": "the position display did not read back the requested bar/beat"]) { $1 })
    }

    static func panelCommand(main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "name", "panel")
        guard let canonical = panelNames.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
            return fail("invalid_params", "panel name must be one of: " + panelNames.joined(separator: ", "))
        }
        guard let box = controlBar(main, canonical, roles: ["AXCheckBox"]) else {
            return fail("control_not_found", "the '\(canonical)' button was not found in the control bar")
        }
        func shown() -> Bool? { (attr(box, kAXValueAttribute) as? Int).map { $0 == 1 } }
        // Sans `on` ni `toggle`, c'est une LECTURE : la case n'est pas pressée.
        guard let want = boolParamOrNil(params, "on", "show") ?? (boolParamOrNil(params, "toggle") == true ? !(shown() ?? false) : nil) else {
            return ok(["tool": toolName, "command": "panel", "panel": canonical, "shown": shown() ?? NSNull(),
                       "note": "read only: give on: true | false to show or hide it, or toggle: true to flip it"])
        }
        // Certains volets se partagent une place (Mixer et Editors en bas, Library et Inspector à gauche…) : en montrer un en
        // cache un autre (mesuré le 11/11/2026 : Editors affiché = Mixer masqué). On le dit, pour qu'on puisse le remettre.
        func states() -> [String: Bool] {
            var out: [String: Bool] = [:]
            for other in panelNames where other != canonical {
                if let b = controlBar(main, other, roles: ["AXCheckBox"]), let v = attr(b, kAXValueAttribute) as? Int { out[other] = v == 1 }
            }
            return out
        }
        let othersBefore = states()
        if shown() != want {
            press(box)
            for _ in 0..<15 { try? await Task.sleep(for: .milliseconds(100)); if shown() == want { break } }
        }
        var o: [String: Any] = ["tool": toolName, "command": "panel", "panel": canonical, "shown": shown() ?? NSNull()]
        let othersAfter = states()
        let hidden = othersBefore.filter { $0.value && othersAfter[$0.key] == false }.map(\.key).sorted()
        let alsoShown = othersBefore.filter { !$0.value && othersAfter[$0.key] == true }.map(\.key).sorted()
        if !hidden.isEmpty { o["also_hidden"] = hidden; o["note"] = "Logic hid " + hidden.joined(separator: ", ") + " to make room: show it again with panel {name, on: true} when done" }
        if !alsoShown.isEmpty { o["also_shown"] = alsoShown }
        return shown() == want ? ok(o) : unverified(o.merging(["hint": "the panel button did not read back the requested state"]) { $1 })
    }

    // MARK: - MIDI sans frappe (File ▸ Import ▸ MIDI File…)

    static func sequenceCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        let notes = stringParam(params, "notes")
        guard !notes.isEmpty else { return fail("invalid_params", "sequence requires notes: 'pitch,offsetMs,durMs[,vel[,ch]];…'") }
        let bar = intParamOrNil(params, "bar") ?? 1
        guard (1...9999).contains(bar) else { return fail("invalid_params", "bar must be 1..9999") }
        guard let tempo = doubleParamOrNil(params, "tempo")
            ?? controlBar(main, "Tempo").flatMap({ Double(str($0, kAXValueAttribute)) ?? (attr($0, kAXValueAttribute) as? Double) }) else {
            return fail("tempo_unreadable", "the project tempo could not be read in the control bar: give tempo: <bpm>")
        }
        guard tempo.isFinite, tempo >= 5, tempo <= 990 else { return fail("invalid_params", "tempo must be a number from 5 to 990") }
        // Le fichier place les notes en comptant les mesures dans cette signature. Logic ne dit pas la sienne par
        // l'Accessibilité : 4/4 par défaut, à donner si le morceau en a une autre.
        var signature = (4, 4)
        let signatureText = stringParam(params, "time_signature", "signature")
        if !signatureText.isEmpty {
            let parts = signatureText.split(separator: "/").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == 2, (1...32).contains(parts[0]), [1, 2, 4, 8, 16, 32].contains(parts[1]) else {
                return fail("invalid_params", "time_signature must look like '4/4', '3/4', '6/8' or '12/8'")
            }
            signature = (parts[0], parts[1])
        }
        guard confirmed else {
            return fail("confirmation_required", "sequence creates a NEW MIDI track with a region at bar \(bar): call again with confirmed: true")
        }
        let parsed: [NoteSequenceParser.ParsedNote]
        switch NoteSequenceParser.parse(notes) {
        case .failure(let error): return fail("invalid_notes", error.hint)
        case .success(let p): parsed = p
        }
        if let violation = NoteSequenceParser.smfTimingViolation(in: parsed) { return fail("invalid_notes", violation) }
        guard !parsed.isEmpty, parsed.count <= 1024 else { return fail("invalid_notes", "1 to 1024 notes") }
        let events = parsed.map { n -> SMFWriter.NoteEvent in
            let t = SMFWriter.msToTicks(offsetMs: n.offsetMs, durationMs: n.durationMs, tempo: tempo)
            return SMFWriter.NoteEvent(pitch: n.pitch, offsetTicks: t.offsetTicks, durationTicks: t.durationTicks,
                                       velocity: n.velocity, channel: n.channel)
        }
        // Dossier VISIBLE dans le panneau de fichiers de Logic (il ne montre pas ~/Library) : voir `Places`.
        let dir = Places.midiImport
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let file = dir.appendingPathComponent("sequence-\(stamp).mid")
        // Les données d'abord : si elles sont refusées, rien n'a encore été créé sur le disque.
        let data: Data
        // 15/11/2026 : les notes partent du début du fichier et c'est l'IMPORT qui se fait à la mesure demandée. Avant, le fichier
        // portait des mesures vides devant les notes et s'importait à la mesure 1 : Logic retire ces mesures vides, et la
        // région tombait à la mesure 1 (vu le 13/11 sur une piste « TR Fill » demandée à la mesure 4, et sur Logic 13).
        do { data = try SMFWriter.generate(events: events, bar: 1, tempo: tempo, timeSignature: signature) }
        catch { return fail("smf_write_failed", "\(error)") }
        let createdByUs = !FileManager.default.fileExists(atPath: dir.path)
        // Relecture du 11/11/2026 : un fichier du même nom déjà là n'est jamais écrasé ni supprimé ; le nettoyage ne vise que ce
        // que cet appel a créé, et n'est armé qu'après la création réussie.
        guard !FileManager.default.fileExists(atPath: file.path) else { return fail("file_exists", "\(file.path) already exists: try again in a second") }
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch { return fail("smf_write_failed", "\(error)") }
        defer { if createdByUs { _ = rmdir(dir.path) } }
        guard FileManager.default.createFile(atPath: file.path, contents: data) else { return fail("smf_write_failed", "the MIDI file could not be written in \(dir.path)") }
        defer { try? FileManager.default.removeItem(at: file) }

        return await importMidiFile(app: app, main: main, file: file, atBar: bar, command: "sequence",
                                    extra: ["notes_written": events.count, "tempo": tempo, "bar": bar])
    }

    /// Importe un fichier MIDI par File > Import > MIDI File… (panneau parcouru par l'Accessibilité, sans frappe) : Logic crée
    /// une piste et y pose une région, qui est relue. La tête de lecture est d'abord amenée à `atBar` : l'import s'y cale.
    static func importMidiFile(app: AXUIElement, main: AXUIElement, file: URL, atBar: Int, command: String, extra: [String: Any]) async -> CallTool.Result {
        if isPlaying(main) == true, let stop = controlBar(main, "Stop") {
            press(stop)
            for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(100)); if isPlaying(main) == false { break } }
        }
        let home = await gotoBar(main, bar: atBar)
        guard home.ok else { return fail("goto_failed", "could not bring the playhead to bar \(atBar) (position \(home.position))") }
        let before = regionSnapshot()

        guard let leaf = await importMenuItem(app, prefix: "MIDI File") else {
            return fail("menu_not_found", "File > Import > MIDI File… was not found")
        }
        press(leaf)
        let started = Date()
        func at() -> Double { (Date().timeIntervalSince(started) * 100).rounded() / 100 }
        var timing: [String: Any] = [:]
        var panel: AXUIElement?
        for _ in 0..<150 { try? await Task.sleep(for: .milliseconds(40)); if let p = filePanel(app) { panel = p; break } }
        guard let panel else { return alertReport(app, stage: "after_menu", command: "import_midi") ?? fail("panel_not_found", "the MIDI import panel did not appear") }
        timing["panel"] = at()
        switch await navigateAndCommit(app: app, panel: panel, path: file.path) {
        case .failure(let code, let hint): return fail(code, hint)
        case .success: break
        }
        timing["committed"] = at()
        // Dialogue de tempo propre à l'import MIDI : refusé (le tempo du projet reste le sien).
        var tempoDeclined: String?
        for _ in 0..<45 {
            if let answered = declineMIDITempoDialog(app) { tempoDeclined = answered; break }
            if filePanel(app) == nil, alertWindow(app) == nil, regionSnapshot().regions.count > before.regions.count { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let report = alertReport(app, stage: "after_import", command: "import_midi", extra: ["path": file.path]) { return report }
        var added: [RegionInfo] = []
        var after = before
        for _ in 0..<50 {
            after = regionSnapshot()
            added = newRegions(before: before, after: after).filter { $0.kind == "midi" }
            if !added.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(80))
        }
        timing["region_read"] = at()
        var o: [String: Any] = [
            "seconds_at": timing,
            "tool": toolName, "command": command,
            "track_count_before": before.trackCount, "track_count_after": after.trackCount,
            "tempo_dialog": tempoDeclined ?? "not_shown",
            "added_regions": added.map { ["name": $0.name, "track_index": $0.trackIndex, "start_bar": $0.startBar, "end_bar": $0.endBar] },
        ]
        o.merge(extra) { $1 }
        guard let r = added.first else {
            o["hint"] = "the import ran but no new MIDI region was read in the arrangement: check on screen"
            return unverified(o)
        }
        o["created_track_index"] = r.trackIndex
        o["start_bar"] = r.startBar
        o["end_bar"] = r.endBar
        // 13/11/2026 : la région doit commencer à la mesure demandée. Elle était posée à la mesure 4 pour une demande à la
        // mesure 1 (tête de lecture mal placée) et la réponse disait pourtant « verified ».
        guard r.startBar == atBar else {
            o["hint"] = "the region was imported at bar \(r.startBar), not at bar \(atBar) as asked: move it (select it, goto {bar}, local_menu Edit > Move > To Playhead) or undo"
            return unverified(o)
        }
        return ok(o)
    }

    /// import_midi {path, bar?, confirmed} : importe un fichier MIDI qui existe déjà. Le panneau de fichiers de Logic n'atteint
    /// pas tous les dossiers : le fichier est d'abord copié dans le dossier de transit, et c'est la copie qui est importée
    /// (les notes sont recopiées dans le projet, la copie peut donc être retirée ensuite).
    static func importMidiCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        guard case .value(true) = strictBoolParam(params, "confirmed") else {
            return fail("confirmation_required", "import_midi creates new tracks and regions in the project: call again with confirmed: true")
        }
        let path = (stringParam(params, "path") as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { return fail("invalid_params", "import_midi needs path: absolute path of a .mid or .midi file") }
        let source = URL(fileURLWithPath: path)
        guard ["mid", "midi", "smf"].contains(source.pathExtension.lowercased()) else { return fail("invalid_params", "the file must end with .mid or .midi") }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue else { return fail("file_not_found", "no file at \(path)") }
        guard let head = FileHandle(forReadingAtPath: path)?.readData(ofLength: 4), head == Data("MThd".utf8) else {
            return fail("not_a_midi_file", "\(source.lastPathComponent) does not start like a standard MIDI file")
        }
        let bar = intParamOrNil(params, "bar") ?? 1
        guard (1...9999).contains(bar) else { return fail("invalid_params", "bar must be 1..9999") }
        let dir = Places.midiImport
        let createdByUs = !FileManager.default.fileExists(atPath: dir.path)
        let copy = dir.appendingPathComponent("import-\(Int(Date().timeIntervalSince1970))-" + source.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: copy.path) else { return fail("file_exists", "\(copy.path) already exists: try again in a second") }
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch { return fail("copy_failed", "the transit folder could not be created: \(error.localizedDescription)") }
        defer { if createdByUs { _ = rmdir(dir.path) } }
        do { try FileManager.default.copyItem(at: source, to: copy) }
        catch { return fail("copy_failed", "the file could not be copied for the import: \(error.localizedDescription)") }
        // La copie n'est supprimée qu'une fois créée par cet appel.
        defer { try? FileManager.default.removeItem(at: copy) }
        return await importMidiFile(app: app, main: main, file: copy, atBar: bar, command: "import_midi", extra: ["path": path, "bar": bar])
    }

    static func importMenuItem(_ app: AXUIElement, prefix: String) async -> AXUIElement? {
        guard let bar = menuBar(app),
              let fileItem = children(bar).first(where: { str($0, kAXTitleAttribute) == "File" }),
              let fileMenu = children(fileItem).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }),
              let importItem = children(fileMenu).first(where: { str($0, kAXTitleAttribute) == "Import" }),
              let importMenu = children(importItem).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) else { return nil }
        return children(importMenu).first { str($0, kAXTitleAttribute).hasPrefix(prefix) }
    }

    enum PanelOutcome { case success, failure(String, String) }

    /// Barre latérale puis colonnes, sélection relue, bouton de validation pressé, fenêtre refermée.
    static func navigateAndCommit(app: AXUIElement, panel: AXUIElement, path: String) async -> PanelOutcome {
        let fileURL = URL(fileURLWithPath: path).standardizedFileURL
        let dirPath = fileURL.deletingLastPathComponent().path
        guard let root = sidebarRoot(panel, for: dirPath) else {
            await cancelFilePanel(app)
            return .failure("no_sidebar_root", "no sidebar place contains \(dirPath): panel closed")
        }
        AXUIElementSetAttributeValue(root.row, "AXSelected" as CFString, kCFBooleanTrue)
        // Navigation par colonnes : le panneau passe en vue Colonnes, puis retrouve la vue de l'utilisateur avant validation.
        let previousView = await setPanelView(panel, app: app, to: "Columns")
        let steps = String(dirPath.dropFirst(root.path.count)).split(separator: "/").map(String.init) + [fileURL.lastPathComponent]
        for (column, name) in steps.enumerated() {
            guard let hit = await waitColumnItem(panel, column: column, filename: name) else {
                if let previousView { await setPanelView(panel, app: app, to: previousView) }
                await cancelFilePanel(app)
                return .failure("item_not_found", "'\(name)' did not appear in column \(column + 1): panel closed")
            }
            AXUIElementSetAttributeValue(hit.list, "AXSelectedChildren" as CFString, [hit.group] as CFArray)
        }
        // La sélection se relit en vue Colonnes ; puis la vue de l'utilisateur (Liste, Icônes…) est remise, et seulement
        // ensuite on valide : chacun garde sa configuration.
        var selected = false
        for _ in 0..<125 {
            if let shown = selectedFilename(panel, column: steps.count - 1), sameFilename(shown, norm(fileURL.lastPathComponent)) { selected = true; break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        if let previousView { await setPanelView(panel, app: app, to: previousView) }
        var committed = false
        if selected {
            for _ in 0..<75 {
                guard let button = commitButton(panel), (attr(button, kAXEnabledAttribute) as? Bool) == true else { try? await Task.sleep(for: .milliseconds(40)); continue }
                press(button); committed = true; break
            }
        }
        guard committed else {
            await cancelFilePanel(app)
            return .failure("selection_not_confirmed", "the file was not shown as selected with an enabled button: panel closed")
        }
        for _ in 0..<120 {
            try? await Task.sleep(for: .milliseconds(50))
            if filePanel(app) == nil || alertWindow(app) != nil { return .success }
        }
        return .success
    }

    static func alertWindow(_ app: AXUIElement) -> AXUIElement? {
        windows(app).first { str($0, kAXSubroleAttribute) == "AXDialog" && str($0, kAXDescriptionAttribute) == "alert" }
    }

    /// Le dialogue de tempo de l'IMPORT MIDI (texte contenant « tempo ») : « No » / « Don't Import ». Rien d'autre.
    static func declineMIDITempoDialog(_ app: AXUIElement) -> String? {
        guard let dialog = windows(app).first(where: { w in
            str(w, kAXSubroleAttribute) == "AXDialog"
                && children(w).contains { str($0, kAXRoleAttribute) == "AXStaticText" && str($0, kAXValueAttribute).localizedCaseInsensitiveContains("tempo") }
        }) else { return nil }
        let decline = children(dialog).first { b in
            guard str(b, kAXRoleAttribute) == "AXButton" else { return false }
            let t = str(b, kAXTitleAttribute).replacingOccurrences(of: "\u{2019}", with: "'")
            return t == "No" || t == "Don't Import"
        }
        guard let decline else { return nil }
        press(decline)
        return str(decline, kAXTitleAttribute)
    }

    // MARK: - Menu du clic droit d'une région

    static func regionItems(_ main: AXUIElement, named name: String) -> [AXUIElement] {
        var hits: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            if str(e, kAXRoleAttribute) == "AXLayoutItem", str(e, kAXHelpAttribute).localizedCaseInsensitiveContains("region"),
               str(e, kAXDescriptionAttribute) == name { hits.append(e) }
            guard depth > 0 else { return }
            for c in children(e) { walk(c, depth - 1) }
        }
        walk(main, 14)
        return hits.sorted { position($0).y < position($1).y }
    }

    /// Ouvre le menu du clic droit de la région et presse `item` (titre vérifié, liste blanche).
    static func pressRegionMenuItem(region: AXUIElement, item: String) async -> Bool {
        // Logic 13 (15/11/2026) : « Stem Splitter… » est passé dans le sous-menu « Processing » du menu contextuel de la
        // région ; on parcourt alors le menu ouvert par l'Accessibilité (le repérage à l'écran ci-dessous ne voit que le 1er niveau).
        if Logic.isVersion13OrLater, item == "Stem Splitter…", let app = Logic.app() {
            if await waitKeyboardQuiet() >= 89.5 { return false }
            _ = AXUIElementPerformAction(region, "AXShowMenu" as CFString)
            guard let root = await openedMenu(near: region, app: app) else { return false }
            if case .pressed = await walkOpenMenu(root: root, app: app, path: ["Processing", item], origin: .context, confirmed: true, listOnly: false) { return true }
            return false
        }
        // Relecture du 11/11/2026 : un clavier qui ne se calme pas = on n'ouvre rien ; un menu ouvert dont l'article manque est
        // refermé (Échap au seul processus Logic) au lieu de rester ouvert à capter les frappes ; tests de position bornés.
        if await waitKeyboardQuiet() >= 89.5 { return false }
        _ = AXUIElementPerformAction(region, "AXShowMenu" as CFString)
        let origin = position(region)
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.25)
        var sawMenu = false
        var pressed = false
        defer {
            if sawMenu, !pressed, let app = Logic.app() {
                var pid: pid_t = 0
                if AXUIElementGetPid(app, &pid) == .success { postKey(pid, 53) }
            }
        }
        for _ in 0..<3 {
            for dx in [60, 120] {
                for y in stride(from: 1400, through: 20, by: -8) {
                    var el: AXUIElement?
                    if AXUIElementCopyElementAtPosition(sys, Float(origin.x) + Float(dx), Float(y), &el) == .success, let el,
                       str(el, kAXRoleAttribute) == "AXMenuItem" {
                        sawMenu = true
                        if str(el, kAXTitleAttribute) == item {
                            press(el)
                            pressed = true
                            return true
                        }
                    }
                }
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    static func regionMenuCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "region", "name")
        let item = stringParam(params, "item")
        guard !name.isEmpty, regionMenuAllowed.contains(item) else {
            return fail("invalid_params", "region_menu requires region (exact region name as shown) and item, one of: "
                + regionMenuAllowed.sorted().joined(separator: ", "))
        }
        let matches = regionItems(main, named: name)
        let index = intParamOrNil(params, "index") ?? 0
        guard !matches.isEmpty else { return fail("region_not_found", "no region named '\(name)' in the visible arrangement") }
        guard matches.count == 1 || params["index"] != nil else {
            return fail("region_ambiguous", "\(matches.count) regions are named '\(name)': add index (0 = highest on screen)")
        }
        guard index >= 0, index < matches.count else { return fail("invalid_params", "index out of range (0..\(matches.count - 1))") }
        let key = regionKey(matches[index])
        let mutedBefore = str(matches[index], kAXDescriptionAttribute).contains(", muted")
        guard await pressRegionMenuItem(region: matches[index], item: item) else {
            return fail("menu_item_not_found", "'\(item)' was not found in the region's context menu (the menu was closed)")
        }
        try? await Task.sleep(for: .milliseconds(500))
        let mutedNow = regionItems(main, named: name + ", muted").count
        let names = regionItems(main, named: name).count + mutedNow
        // Ce qui se relit : l'état muet de LA région visée, retrouvée par son identité (relecture du 11/11/2026 : compter les
        // régions muettes de ce nom passait si une autre l'était déjà).
        let target = allRegions(main).first { regionKey($0) == key }
        let targetMuted = target.map { str($0, kAXDescriptionAttribute).contains(", muted") }
        var o: [String: Any] = ["tool": toolName, "command": "region_menu", "region": name, "item": item,
                                "muted_now": mutedNow, "regions_with_that_name": names, "target_muted": targetMuted ?? NSNull()]
        // « Stem Splitter… » ouvre une feuille : rien à vérifier ici.
        // « Mute Regions/Cells » BASCULE dans Logic 12.3.1 (mesuré le 11/11/2026 : pas d'article Unmute dans le menu d'une
        // région muette) : l'état attendu est l'inverse de l'état d'avant.
        o["muted_before"] = mutedBefore
        if item.hasPrefix("Mute") { o["verified"] = targetMuted == !mutedBefore }
        else if item.hasPrefix("Unmute") { o["verified"] = targetMuted == false }
        else { o["verified"] = false; o["note"] = "the item was pressed: read the sheet with dialog {}" }
        return ok(o)
    }

    // MARK: - Stem Splitter

    static func stemSplitCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let name = stringParam(params, "region", "name")
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        guard !name.isEmpty else { return fail("invalid_params", "stem_split requires region (exact audio region name)") }
        guard confirmed else { return fail("confirmation_required", "stem_split adds stem tracks (Separate All Stems): call again with confirmed: true") }
        let matches = regionItems(main, named: name)
        guard matches.count == 1 else { return fail(matches.isEmpty ? "region_not_found" : "region_ambiguous", "\(matches.count) regions named '\(name)'") }
        let before = regionSnapshot()
        // La région seule sélectionnée : avec plusieurs régions sélectionnées, Logic 13 grise « Stem Splitter… » (mesuré le
        // 15/11/2026 juste après un premier découpage, qui laisse les six stems sélectionnés).
        let selection = await selectCommand(app: app, main: main, params: ["region": .string(name)])
        if selection.isError == true { return selection }
        guard let target = regionItems(main, named: name).first,
              await pressRegionMenuItem(region: target, item: "Stem Splitter…") else {
            return fail("menu_item_not_found", "'Stem Splitter…' was not found, or is disabled, in the region's context menu (Logic 13: Processing > Stem Splitter…; Logic disables it on some regions)")
        }
        var sheet: AXUIElement?
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(100))
            sheet = children(main).first { str($0, kAXRoleAttribute) == "AXSheet" }
            if sheet != nil { break }
        }
        guard let sheet else { return fail("sheet_not_found", "the Stem Splitter sheet did not appear") }
        let boxes = descendants(sheet, maxDepth: 8) { str($0, kAXRoleAttribute) == "AXCheckBox" && (attr($0, kAXEnabledAttribute) as? Bool) == true }
        let checked = boxes.filter { (attr($0, kAXValueAttribute) as? Int) == 1 }.map { str($0, kAXDescriptionAttribute) }
        guard let apply = descendants(sheet, maxDepth: 8, { str($0, kAXRoleAttribute) == "AXButton" && str($0, kAXDescriptionAttribute) == "Apply" }).first else {
            return fail("apply_not_found", "the Stem Splitter sheet has no Apply button")
        }
        press(apply)
        var added: [RegionInfo] = []
        for _ in 0..<120 {   // la séparation peut prendre du temps
            try? await Task.sleep(for: .milliseconds(500))
            added = newRegions(before: before, after: regionSnapshot()).filter { $0.kind == "audio" && $0.name.hasPrefix(name + " (") }
            if added.count >= max(1, checked.count - 1) { break }
        }
        let o: [String: Any] = ["tool": toolName, "command": "stem_split", "region": name, "stems_requested": checked,
                                "stem_regions": added.map { ["name": $0.name, "track_index": $0.trackIndex] }]
        if added.isEmpty { return unverified(o.merging(["hint": "no stem region read yet (still processing?): check on screen"]) { $1 }) }
        // Tous les stems demandés doivent se lire (Logic en regroupe parfois un : on tolère un de moins).
        let complete = added.count >= max(1, checked.count - 1)
        return complete ? ok(o) : unverified(o.merging(["hint": "\(added.count) stem region(s) read for \(checked.count) stems requested: still processing, or some stems are empty"]) { $1 })
    }

    static func descendants(_ e: AXUIElement, maxDepth: Int, _ match: (AXUIElement) -> Bool) -> [AXUIElement] {
        var found: [AXUIElement] = []
        if match(e) { found.append(e) }
        guard maxDepth > 0 else { return found }
        for c in children(e) { found += descendants(c, maxDepth: maxDepth - 1, match) }
        return found
    }

    // MARK: - Clavier calme (un menu ouvert capte le clavier de l'utilisateur)

    /// Attend que personne n'ait tapé depuis `quiet` secondes (mesure système, aucune permission requise), au plus `timeout`.
    /// Renvoie le temps attendu. Mesuré le 08/11/2026 : un menu de Logic ouvert en arrière-plan prend les frappes du
    /// terminal puis se referme ; curseurs, boutons et cases ne sont pas concernés.
    @discardableResult
    static func waitKeyboardQuiet(quiet: Double = 3.0, timeout: Double = 90) async -> Double {
        func idle() -> Double { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) }
        var waited = 0.0
        while idle() < quiet && waited < timeout {
            try? await Task.sleep(for: .milliseconds(250))
            waited += 0.25
        }
        return waited
    }

    // MARK: - Poser ou remplacer un plug-in sans focus

    /// insert {strip | track, path: 'Dynamics > Compressor', configuration?: 'Stereo', slot?: 2, replace?: '<plug-in en place>', confirmed}
    /// Emplacement VIDE de la tranche (celui demandé, sinon le premier sous le dernier plug-in posé) ou, avec `replace`, bouton « list » de l'emplacement occupé :
    /// choisir un plug-in dans ce menu remplace celui en place (comme à la souris). Racine du menu = celle qui propose
    /// « Dynamics » ou « No Plug-in » (un sous-menu peut s'ouvrir tout seul sous la souris). Relu dans la tranche.
    static func insertCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        let path = stringParam(params, "path", "plugin").components(separatedBy: ">").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let replace = stringParam(params, "replace")
        let configuration = stringParam(params, "configuration")
        guard !path.isEmpty else { return fail("invalid_params", "insert requires path: 'Dynamics > Compressor' or 'Audio Units > Maker > Plugin'") }
        guard confirmed else { return fail("confirmation_required", "insert changes the strip's plug-ins" + (replace.isEmpty ? "" : " (REPLACES '\(replace)')") + ": call again with confirmed: true") }
        let strips = fastMixerStrips()
        let stripName = stringParam(params, "strip", "name")
        let strip: AXUIElement?
        if !stripName.isEmpty {
            let hits = strips.filter { str($0, kAXDescriptionAttribute) == stripName }
            guard hits.count == 1 else {
                return fail(hits.isEmpty ? "strip_not_found" : "strip_name_ambiguous",
                            "\(hits.count) mixer strips named '\(stripName)': use track (mixer index) instead")
            }
            strip = hits[0]
        } else if let track = intParamOrNil(params, "track", "index"), track >= 0, track < strips.count {
            strip = strips[track]
        } else {
            return fail("invalid_params", "insert requires strip (exact name) or track (mixer index); the mixer must be shown (panel {name: Mixer})")
        }
        guard let strip else { return fail("strip_not_found", "strip not found") }
        let stripDesc = str(strip, kAXDescriptionAttribute)
        let stripIndex = strips.firstIndex { CFEqual($0, strip) }
        // Après une insertion, Logic RECONSTRUIT la tranche (l'ancien élément AX est vide) : relire une tranche fraîche.
        func freshStrip() -> AXUIElement {
            let now = fastMixerStrips()
            let byName = now.filter { str($0, kAXDescriptionAttribute) == stripDesc }
            if byName.count == 1 { return byName[0] }
            if let i = stripIndex, i < now.count { return now[i] }
            return strip
        }
        func occupied() -> [InsertSlot] { Logic.insertSlots(of: freshStrip()).filter(\.occupied) }
        func inserts() -> [String] { occupied().map { $0.name ?? "?" } }
        func sameName(_ a: String, _ b: String) -> Bool { nameMatches(a, b) || nameMatches(b, a) }
        let before = inserts()
        let slots = Logic.insertSlots(of: strip)
        let wantedSlot = intParamOrNil(params, "slot")
        if let wantedSlot, !(wantedSlot >= 0 && wantedSlot < slots.count) {
            return fail("slot_out_of_range", "slot \(wantedSlot) is out of range: \(slots.count) insert slots on this strip (0 = top)")
        }
        // L'emplacement visé, par son rang (0 = le plus haut) : c'est LUI qu'on relit après.
        let chosen: InsertSlot?
        if replace.isEmpty {
            // Pose : l'emplacement demandé, sinon le premier vide SOUS le dernier plug-in posé (la suite de la chaîne, sans trou).
            if let wantedSlot {
                guard !slots[wantedSlot].occupied else {
                    return fail("slot_occupied", "slot \(wantedSlot) holds '\(slots[wantedSlot].name ?? "?")': use replace: '<its name>' to replace it, or another slot")
                }
                chosen = slots[wantedSlot]
            } else {
                let lastLoaded = slots.last(where: \.occupied)?.index ?? -1
                chosen = slots.first(where: { !$0.occupied && $0.index > lastLoaded })
            }
        } else {
            // Remplacement ou retrait : l'emplacement qui porte ce nom. Deux emplacements du même nom → il faut dire lequel.
            let matching = slots.filter { $0.occupied && sameName(replace, $0.name ?? "") }
            if let wantedSlot {
                guard slots[wantedSlot].occupied, sameName(replace, slots[wantedSlot].name ?? "") else {
                    return fail("slot_mismatch", "slot \(wantedSlot) holds '\(slots[wantedSlot].name ?? "nothing")', not '\(replace)'. Inserts: \(slots.filter(\.occupied).map { "\($0.index):\($0.name ?? "?")" }.joined(separator: " "))")
                }
                chosen = slots[wantedSlot]
            } else {
                guard matching.count <= 1 else {
                    return fail("insert_ambiguous", "\(matching.count) inserts are named '\(replace)' (slots \(matching.map { String($0.index) }.joined(separator: ", "))): add slot")
                }
                chosen = matching.first
            }
        }
        let opener: AXUIElement? = replace.isEmpty ? chosen?.element : chosen.flatMap { slot in children(slot.element).first { str($0, kAXDescriptionAttribute) == "list" } }
        guard let chosen, let opener else {
            return fail("slot_not_found", replace.isEmpty ? "no empty audio insert slot visible on this strip (inserts: \(before))"
                                                          : "no insert named '\(replace)' on this strip (inserts: \(before))")
        }
        var lastError = ""
        for attempt in 1...2 {
            let waited = await waitKeyboardQuiet()
            press(opener)
            var root: AXUIElement?
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(100))
                var candidates: [AXUIElement] = []
                var node: AXUIElement? = opener
                for _ in 0..<8 {
                    guard let cur = node else { break }
                    candidates += descendants(cur, maxDepth: 2) { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }
                    node = parent(cur)
                }
                candidates += descendants(app, maxDepth: 3) { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }
                root = candidates.first { let ts = itemTitles($0); return ts.contains("Dynamics") || ts.contains("No Plug-in") }
                if root != nil { break }
            }
            guard let root else { lastError = "the plug-in menu did not open (attempt \(attempt), waited \(waited) s for a quiet keyboard)"; continue }
            var current = root
            var failed = false
            for (i, seg) in path.enumerated() {
                guard let item = menuItem(in: current, titled: seg) else {
                    lastError = "'\(seg)' not in the menu; offered: " + itemTitles(current).prefix(30).joined(separator: ", ")
                    _ = AXUIElementPerformAction(root, kAXCancelAction as CFString); failed = true; break
                }
                let hasSub = children(item).contains { str($0, kAXRoleAttribute) == "AXMenu" }
                if i == path.count - 1 && !hasSub { press(item); break }
                guard let sub = await openSubmenu(item) else {
                    lastError = "submenu of '\(seg)' did not open"; _ = AXUIElementPerformAction(root, kAXCancelAction as CFString); failed = true; break
                }
                if i == path.count - 1 {
                    // dernier niveau = configuration de canal (Stereo, Mono, Mono->Stereo, Dual Mono)
                    let configs = itemTitles(sub)
                    let wanted = !configuration.isEmpty ? configuration : (configs.contains("Stereo") ? "Stereo" : (configs.count == 1 ? configs[0] : ""))
                    guard !wanted.isEmpty, let leaf = menuItem(in: sub, titled: wanted) else {
                        lastError = "choose configuration among: " + configs.joined(separator: ", ")
                        _ = AXUIElementPerformAction(root, kAXCancelAction as CFString); failed = true; break
                    }
                    press(leaf)
                } else {
                    current = sub
                }
            }
            if failed { if lastError.hasPrefix("'") || lastError.hasPrefix("choose") { break } else { continue } }
            // Logic reconstruit la tranche : on relit L'EMPLACEMENT VISÉ jusqu'à y voir le résultat attendu (2,4 s au plus).
            // Une lecture vide passagère (tranche en reconstruction) ne compte pas.
            let leafName = path.last!
            let removal = leafName.caseInsensitiveCompare("No Plug-in") == .orderedSame
            var after = before
            var done = false
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(200))
                let now = Logic.insertSlots(of: freshStrip())
                guard !now.isEmpty else { continue }
                after = now.filter(\.occupied).map { $0.name ?? "?" }
                if removal {
                    // Retrait : un plug-in de moins sur la tranche, et un de moins qui porte ce nom.
                    done = after.count == before.count - 1
                        && after.filter({ sameName(replace, $0) }).count == before.filter({ sameName(replace, $0) }).count - 1
                } else if chosen.index < now.count {
                    // Pose ou remplacement : le nom demandé se lit DANS l'emplacement visé (pas seulement quelque part sur la tranche).
                    let slot = now[chosen.index]
                    done = slot.occupied && sameName(leafName, slot.name ?? "")
                        && (replace.isEmpty ? after.count == before.count + 1 : after.count == before.count)
                }
                if done { break }
            }
            var o: [String: Any] = ["tool": toolName, "command": "insert", "strip": stripDesc, "slot": chosen.index,
                                    "track": stripIndex.map { $0 as Any } ?? NSNull(),
                                    "inserts_before": before, "inserts_after": after, "keyboard_wait_s": waited,
                                    "replaced": replace.isEmpty ? NSNull() : replace]
            if removal { o["removed"] = done }
            return done ? ok(o) : unverified(o.merging(["hint": removal ? "the strip does not read as one '\(replace)' fewer: read it again before retrying"
                                                                        : "'\(leafName)' was not read in slot \(chosen.index) after the menu: read the strip again before retrying"]) { $1 })
        }
        return fail("insert_failed", lastError)
    }

    // MARK: - Filet de sécurité : rendre le clavier

    /// Si Logic est passé au premier plan pendant un appel alors qu'une autre app l'était avant (le terminal de
    /// l'utilisateur), on la remet devant : ses frappes ne doivent jamais finir dans Logic.
    /// Revue du 10/11/2026 : l'app de devant est demandée au serveur de fenêtres (`frontPid`), `NSWorkspace` n'étant qu'un secours.
    static func frontmostNow() -> NSRunningApplication? {
        guard let top = frontPid() else { return NSWorkspace.shared.frontmostApplication }
        // La fenêtre du dessus est celle de Logic : on lui demande s'il est vraiment l'app active (sinon c'est une app sans
        // fenêtre, le Finder, qui a le clavier).
        if let logic = Logic.app() {
            var logicPid: pid_t = 0
            if AXUIElementGetPid(logic, &logicPid) == .success, top == logicPid,
               let active = activePid(logicApp: logic, logicPid: logicPid) {
                return NSRunningApplication(processIdentifier: active)
            }
        }
        return NSRunningApplication(processIdentifier: top)
    }

    static func frontmostToken() -> NSRunningApplication? {
        let token = frontmostNow()
        mouseDebug("token: front before the call = \(token?.localizedName ?? "?") (top window pid \(String(describing: frontPid())))")
        return token
    }

    /// Vrai si l'appel a duré plus de 20 s et que l'utilisateur a tapé, cliqué ou fait défiler depuis son début.
    /// Quand le serveur a mis Logic devant pour la dernière fois (nil : jamais).
    nonisolated(unsafe) static var lastServerActivation: Date? = nil

    /// Vrai si c'est l'UTILISATEUR qui a choisi l'application de devant pendant un appel long : il a cliqué depuis le début
    /// de l'appel, et depuis la dernière fois où le serveur a lui-même mis Logic devant. Les frappes ne comptent pas :
    /// taper dans son terminal pendant qu'une commande attend n'est pas choisir Logic (relecture du 11/11/2026 : après 90 s
    /// d'attente du clavier, Logic restait devant et recevait la suite des frappes).
    static func userChoseFrontApp(since started: Date) -> Bool {
        let elapsed = Date().timeIntervalSince(started)
        guard elapsed > 20 else { return false }
        let sinceClick = [CGEventType.leftMouseDown, .rightMouseDown]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
        guard sinceClick < elapsed - 2 else { return false }
        if let activation = lastServerActivation, activation >= started {
            return sinceClick < Date().timeIntervalSince(activation) - 0.5
        }
        return true
    }

    /// Dernier filet, après CHAQUE appel (10/11/2026) : une demande d'activation peut être ignorée par macOS. On relit donc
    /// un quart de seconde plus tard, en demandant à Logic lui-même s'il est encore l'app active, et on redemande une fois.
    static func ensureFrontRestored(previous: NSRunningApplication?) async {
        guard let previous, previous.bundleIdentifier?.lowercased().contains("logic") != true,
              let logic = Logic.app() else { return }
        var logicPid: pid_t = 0
        guard AXUIElementGetPid(logic, &logicPid) == .success else { return }
        // On regarde pendant 1,5 s : macOS ignore parfois une demande, et Logic peut repasser devant un instant après (une
        // fenêtre qu'il referme, un volet qu'il réaffiche). On ne s'arrête que sur deux lectures de suite « Logic derrière ».
        var calm = 0
        for attempt in 0..<6 {
            try? await Task.sleep(for: .milliseconds(250))
            if logicIsActive(logic, pid: logicPid) {
                calm = 0
                mouseDebug("ensureFrontRestored: Logic still active after the call, activating \(previous.localizedName ?? "?") again (attempt \(attempt + 1))")
                previous.activate(options: [])
            } else {
                calm += 1
                if calm >= 2 { return }
            }
        }
    }

    static func restoreFrontmost(previous: NSRunningApplication?) {
        guard let previous, previous.bundleIdentifier?.lowercased().contains("logic") != true,
              let front = frontmostNow(), front.processIdentifier != previous.processIdentifier,
              front.bundleIdentifier?.lowercased().contains("logic") == true else { return }
        mouseDebug("restoreFrontmost: activate \(previous.localizedName ?? "?")")
        previous.activate(options: [])
    }
}
