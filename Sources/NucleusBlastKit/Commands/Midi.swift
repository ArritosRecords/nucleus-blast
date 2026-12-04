import AppKit
import CoreMIDI
import Foundation
import MCP

/// Le MIDI joué en direct.
///
/// Le serveur crée un port MIDI virtuel, « Nucleus Blast », que Logic reçoit comme un clavier branché. Ce qu'on y envoie
/// est joué par la piste d'instrument sélectionnée (ou armée) : notes, accords, contrôleurs, changement de programme,
/// pitch bend, aftertouch, SysEx, séquence jouée en temps réel, commandes de transport MMC.
/// Le son ne se relit pas : `verified` reste faux, sauf pour MMC, dont l'effet se lit sur le transport.
final class MidiPort: @unchecked Sendable {
    static let shared = MidiPort()
    static let name = "Nucleus Blast"
    private let lock = NSLock()
    private var client = MIDIClientRef()
    private var source = MIDIEndpointRef()
    private(set) var createdAt: Date? = nil

    /// Crée le port à la première demande. Rend nil si tout va bien, sinon ce qui a échoué.
    func ensure() -> String? {
        lock.lock(); defer { lock.unlock() }
        if source != 0 { return nil }
        var status = MIDIClientCreateWithBlock(MidiPort.name as CFString, &client) { _ in }
        guard status == noErr else { return "the MIDI client could not be created (CoreMIDI error \(status))" }
        status = MIDISourceCreateWithProtocol(client, MidiPort.name as CFString, ._1_0, &source)
        guard status == noErr else { return "the virtual MIDI port could not be created (CoreMIDI error \(status))" }
        createdAt = Date()
        return nil
    }

    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return source != 0 }

    /// Envoie un message MIDI (de 1 à 3 octets, ou un SysEx entier) tout de suite.
    @discardableResult
    func send(_ bytes: [UInt8]) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        guard source != 0, !bytes.isEmpty else { return -1 }
        // L'ancienne liste de paquets en octets convient à tout, SysEx compris ; CoreMIDI la traduit pour les récepteurs.
        let capacity = MemoryLayout<MIDIPacketList>.size + bytes.count + 64
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: MemoryLayout<MIDIPacketList>.alignment)
        defer { buffer.deallocate() }
        let list = buffer.bindMemory(to: MIDIPacketList.self, capacity: 1)
        var packet = MIDIPacketListInit(list)
        packet = bytes.withUnsafeBufferPointer { MIDIPacketListAdd(list, capacity, packet, 0, bytes.count, $0.baseAddress!) }
        return MIDIReceived(source, list)
    }
}

extension Nucleus {
    static func midiEndpointName(_ endpoint: MIDIEndpointRef) -> String {
        var name: Unmanaged<CFString>?
        guard MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &name) == noErr, let value = name?.takeRetainedValue() else { return "?" }
        return value as String
    }

    static func midiPorts() -> [String: Any] {
        let sources = (0..<MIDIGetNumberOfSources()).map { midiEndpointName(MIDIGetSource($0)) }
        let destinations = (0..<MIDIGetNumberOfDestinations()).map { midiEndpointName(MIDIGetDestination($0)) }
        return ["sources": sources, "destinations": destinations, "our_port": MidiPort.name, "our_port_open": MidiPort.shared.isOpen]
    }

    static func midiCommand(params: [String: Value]) async -> CallTool.Result {
        let action = stringParam(params, "action").lowercased()
        let actions = ["ports", "note", "chord", "cc", "program", "pitch_bend", "aftertouch", "sysex", "play", "mmc", "panic", "step"]
        var o: [String: Any] = ["tool": toolName, "command": "midi", "action": action.isEmpty ? "ports" : action]
        if action.isEmpty || action == "ports" {
            // Lister n'ouvre pas le port, sauf si on le demande.
            if boolParamOrNil(params, "open") == true, let why = MidiPort.shared.ensure() { return fail("midi_unavailable", why) }
            return ok(o.merging(midiPorts()) { $1 }.merging(["note": "read only. Our port opens at the first message sent (or with open: true) and stays open while this server runs; Logic receives it like a keyboard, on the selected or armed instrument track"]) { $1 })
        }
        guard actions.contains(action) else { return fail("invalid_params", "midi takes action: " + actions.joined(separator: " | ")) }
        // Tout ce qui suit fait jouer ou règle l'instrument : confirmation exigée.
        guard case .value(true) = strictBoolParam(params, "confirmed") else {
            return fail("confirmation_required", "midi \(action) plays or changes the instrument of the selected track (it can be heard, and it is recorded if Logic is recording): call again with confirmed: true")
        }
        let firstUse = !MidiPort.shared.isOpen
        if let why = MidiPort.shared.ensure() { return fail("midi_unavailable", why) }
        // Un port tout neuf : Logic met un instant à le voir.
        if firstUse { try? await Task.sleep(for: .milliseconds(1200)) }
        o["port"] = MidiPort.name
        o["verified"] = false
        func channel() -> UInt8? {
            let c = intParamOrNil(params, "channel") ?? 1
            return (1...16).contains(c) ? UInt8(c - 1) : nil
        }
        guard let ch = channel() else { return fail("invalid_params", "channel must be 1…16") }
        func in7(_ key: String, _ fallback: Int? = nil) -> UInt8? {
            guard let v = intParamOrNil(params, key) ?? fallback, (0...127).contains(v) else { return nil }
            return UInt8(v)
        }
        let listening = "sent, not verified: sound cannot be read back. Logic plays it on the selected or armed software instrument track"

        switch action {
        case "note", "chord":
            var pitches: [UInt8] = []
            if action == "note" {
                guard let p = in7("pitch") else { return fail("invalid_params", "midi note needs pitch: 0…127 (60 = middle C)") }
                pitches = [p]
            } else {
                guard case .array(let raw)? = params["pitches"], !raw.isEmpty, raw.count <= 16 else { return fail("invalid_params", "midi chord needs pitches: [60, 64, 67] (16 at most)") }
                for v in raw {
                    guard let i = exactInt(v), (0...127).contains(i) else { return fail("invalid_params", "each pitch must be 0…127") }
                    pitches.append(UInt8(i))
                }
            }
            guard let velocity = in7("velocity", 100), velocity >= 1 else { return fail("invalid_params", "velocity must be 1…127") }
            let duration = intParamOrNil(params, "duration_ms") ?? 500
            guard (10...10_000).contains(duration) else { return fail("invalid_params", "duration_ms must be 10…10000") }
            for p in pitches { MidiPort.shared.send([0x90 | ch, p, velocity]) }
            try? await Task.sleep(for: .milliseconds(duration))
            for p in pitches { MidiPort.shared.send([0x80 | ch, p, 0]) }
            return ok(o.merging(["pitches": pitches.map(Int.init), "velocity": Int(velocity), "duration_ms": duration, "channel": Int(ch) + 1, "note": listening]) { $1 })

        case "cc":
            guard let controller = in7("controller"), let value = in7("value") else { return fail("invalid_params", "midi cc needs controller: 0…127 and value: 0…127") }
            MidiPort.shared.send([0xB0 | ch, controller, value])
            return ok(o.merging(["controller": Int(controller), "value": Int(value), "channel": Int(ch) + 1,
                                 "note": "sent, not verified. A controller that Logic has learned (Logic Pro > Control Surfaces > Controller Assignments) moves what it is assigned to"]) { $1 })

        case "program":
            guard let program = in7("program") else { return fail("invalid_params", "midi program needs program: 0…127") }
            MidiPort.shared.send([0xC0 | ch, program])
            return ok(o.merging(["program": Int(program), "channel": Int(ch) + 1, "note": listening]) { $1 })

        case "pitch_bend":
            guard let bend = intParamOrNil(params, "value"), (-8192...8191).contains(bend) else { return fail("invalid_params", "midi pitch_bend needs value: -8192…8191 (0 = centre)") }
            let raw = bend + 8192
            MidiPort.shared.send([0xE0 | ch, UInt8(raw & 0x7F), UInt8((raw >> 7) & 0x7F)])
            return ok(o.merging(["value": bend, "channel": Int(ch) + 1, "note": listening + ". Send value: 0 to centre it again"]) { $1 })

        case "aftertouch":
            guard let pressure = in7("pressure") else { return fail("invalid_params", "midi aftertouch needs pressure: 0…127 (and pitch: 0…127 for one key only)") }
            if params["pitch"] != nil {
                guard let pitch = in7("pitch") else { return fail("invalid_params", "pitch must be 0…127") }
                MidiPort.shared.send([0xA0 | ch, pitch, pressure])
                o["pitch"] = Int(pitch)
            } else {
                MidiPort.shared.send([0xD0 | ch, pressure])
            }
            return ok(o.merging(["pressure": Int(pressure), "channel": Int(ch) + 1, "note": listening]) { $1 })

        case "sysex":
            guard case .array(let raw)? = params["bytes"], raw.count >= 3, raw.count <= 512 else { return fail("invalid_params", "midi sysex needs bytes: [240, …, 247] (3 to 512 numbers)") }
            var bytes: [UInt8] = []
            for v in raw {
                guard let i = exactInt(v), (0...255).contains(i) else { return fail("invalid_params", "each byte must be 0…255") }
                bytes.append(UInt8(i))
            }
            guard bytes.first == 0xF0, bytes.last == 0xF7, bytes.dropFirst().dropLast().allSatisfy({ $0 < 0x80 }) else {
                return fail("invalid_params", "a SysEx message starts with 240, ends with 247, and holds only values below 128 in between")
            }
            MidiPort.shared.send(bytes)
            return ok(o.merging(["bytes_sent": bytes.count, "note": "sent, not verified"]) { $1 })

        case "play":
            let text = stringParam(params, "notes")
            let parsed: [NoteSequenceParser.ParsedNote]
            switch NoteSequenceParser.parse(text) {
            case .failure(let error): return fail("invalid_notes", error.hint)
            case .success(let p): parsed = p
            }
            guard !parsed.isEmpty, parsed.count <= 512 else { return fail("invalid_notes", "midi play needs notes: 'pitch,offsetMs,durMs[,velocity[,channel]];…' (1 to 512 notes)") }
            let end = parsed.map { $0.offsetMs + $0.durationMs }.max() ?? 0
            guard end <= 120_000 else { return fail("invalid_notes", "a sequence played live lasts 2 minutes at most (this one: \(end / 1000) s): use sequence to write longer parts") }
            // Débuts et fins, dans l'ordre du temps ; à temps égal les fins d'abord.
            var events: [(ms: Int, order: Int, bytes: [UInt8])] = []
            for n in parsed {
                events.append((n.offsetMs, 1, [0x90 | n.channel, n.pitch, n.velocity]))
                events.append((n.offsetMs + n.durationMs, 0, [0x80 | n.channel, n.pitch, 0]))
            }
            events.sort { $0.ms != $1.ms ? $0.ms < $1.ms : $0.order < $1.order }
            let started = Date()
            for event in events {
                let wait = Double(event.ms) / 1000 - Date().timeIntervalSince(started)
                if wait > 0.001 { try? await Task.sleep(for: .milliseconds(Int(wait * 1000))) }
                MidiPort.shared.send(event.bytes)
            }
            return ok(o.merging(["notes_played": parsed.count, "seconds": (Date().timeIntervalSince(started) * 10).rounded() / 10, "note": listening]) { $1 })

        case "mmc":
            let codes: [String: UInt8] = ["stop": 0x01, "play": 0x02, "deferred_play": 0x03, "fast_forward": 0x04, "rewind": 0x05, "record": 0x06, "record_exit": 0x07, "pause": 0x09]
            let what = stringParam(params, "mmc", "send").lowercased()
            guard let main = Logic.mainWindow() else { return fail("no_project_window", "no project window is open in Logic Pro") }
            let playingBefore = isPlaying(main)
            let positionBefore = positionText(main)
            if what == "locate" {
                // MMC Locate vise une position en heures, minutes, secondes, images : F0 7F 7F 06 44 06 01 hh mm ss ff sf F7.
                guard let seconds = doubleParamOrNil(params, "seconds"), seconds >= 0, seconds < 82_800 else { return fail("invalid_params", "midi mmc locate needs seconds: position from the start of the song") }
                // Logic place la mesure 1 à 01:00:00:00 par défaut (Project Settings > Synchronization) : un MMC Locate à 10 s sans
                // ce décalage tombe avant la mesure 1 (mesuré le 11/11/2026 : position « -8.1 »). `start_hours` le change.
                let startHours = intParamOrNil(params, "start_hours") ?? 1
                guard (0...22).contains(startHours) else { return fail("invalid_params", "start_hours must be 0…22 (the project's SMPTE start hour, 1 by default)") }
                let total = seconds + Double(startHours * 3600)
                guard total < 86_400 else { return fail("invalid_params", "seconds + start_hours must stay under 24 hours (MMC counts hours on 5 bits)") }
                let whole = Int(total)
                let frames = Int((total - Double(whole)) * 25)
                MidiPort.shared.send([0xF0, 0x7F, 0x7F, 0x06, 0x44, 0x06, 0x01, UInt8(0x20 | (whole / 3600)), UInt8((whole / 60) % 60), UInt8(whole % 60), UInt8(frames), 0x00, 0xF7])
                o["seconds"] = seconds
                o["smpte_start_hours"] = startHours
            } else {
                guard let code = codes[what] else { return fail("invalid_params", "midi mmc needs mmc: " + (codes.keys.sorted() + ["locate"]).joined(separator: " | ")) }
                MidiPort.shared.send([0xF0, 0x7F, 0x7F, 0x06, code, 0xF7])
            }
            try? await Task.sleep(for: .milliseconds(600))
            let playingAfter = isPlaying(main)
            o["mmc"] = what
            o["playing_before"] = playingBefore ?? NSNull()
            o["playing_after"] = playingAfter ?? NSNull()
            // Ce qui se relit : la lecture démarre sur play, s'arrête sur stop.
            // « Vérifié » seulement si l'état a CHANGÉ dans le bon sens : un stop envoyé à un transport déjà arrêté ne prouve rien.
            if what == "locate", let seconds = o["seconds"] as? Double, let tempo = Double(str(controlBar(main, "Tempo") ?? inert, kAXValueAttribute)), tempo > 0 {
                // Position attendue en mesures (4 temps par mesure, tempo constant) : relue dans l'affichage, à une mesure près.
                let expectedBar = 1 + Int(seconds * tempo / 60 / 4)
                o["position"] = positionText(main)
                o["expected_bar"] = expectedBar
                // Vérifié seulement si la tête a BOUGÉ et arrive près de la mesure attendue (déjà là = rien de prouvé).
                if let bar = currentBar(main) { o["verified"] = abs(bar - expectedBar) <= 1 && positionText(main) != positionBefore }
            }
            if what == "play" { o["verified"] = playingBefore == false && playingAfter == true }
            if what == "stop" || what == "pause" { o["verified"] = playingBefore == true && playingAfter == false }
            if o["verified"] as? Bool != true {
                o["note"] = "sent. Logic obeys MMC only when it is told to listen (File > Project Settings > Synchronization > MIDI > Listen to MIDI Machine Control Input). For the transport, the commands transport and record are more direct"
            }
            return ok(o)

        case "step":
            return await stepInput(params: params, channel: ch, base: o)

        case "panic":
            // Tout éteindre : fin de toutes les notes et pédale relâchée, sur les 16 canaux.
            for c in 0..<16 {
                MidiPort.shared.send([0xB0 | UInt8(c), 123, 0])
                MidiPort.shared.send([0xB0 | UInt8(c), 64, 0])
            }
            return ok(o.merging(["note": "all notes off and sustain released on the 16 channels: sent, not verified"]) { $1 })

        default:
            return fail("invalid_params", "midi takes action: " + actions.joined(separator: " | "))
        }
    }

    // MARK: - Entrée pas à pas

    /// Nom d'une hauteur MIDI tel que Logic l'écrit dans le Piano Roll : 60 = C3, dièses en « ♯ » (« G♯1 »).
    static func logicPitchName(_ pitch: Int) -> String {
        let names = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
        return names[pitch % 12] + String(pitch / 12 - 2)
    }

    /// Les notes que montre le Piano Roll (description « Note at …, C5 »), dans l'ordre où Logic les donne.
    static func pianoRollNotes(_ main: AXUIElement) -> (area: AXUIElement?, notes: [String]) {
        guard let area = descendant(main, maxDepth: 14, where: { str($0, kAXRoleAttribute) == "AXLayoutArea" && str($0, kAXDescriptionAttribute) == "Piano Roll" }) else {
            return (nil, [])
        }
        return (area, children(area).map { str($0, kAXDescriptionAttribute) }.filter { $0.hasPrefix("Note at ") })
    }

    /// `midi {action: 'step', pitches: [60, 62, 64] | pitch, velocity?}` : entrée pas à pas. Chaque hauteur part comme une note
    /// courte par notre port ; avec « MIDI In (Step Record) » actif dans le Piano Roll, Logic l'écrit dans la région ouverte à la
    /// tête de lecture et avance d'un pas. Chaque note est relue dans le Piano Roll (mesuré le 11/11/2026 : C5 apparu, 111 → 112).
    static func stepInput(params: [String: Value], channel ch: UInt8, base: [String: Any]) async -> CallTool.Result {
        var o = base
        guard let app = Logic.app(), let main = Logic.mainWindow() else { return fail("logic_not_running", "Logic Pro is not running or its project window is not reachable") }
        var pitches: [Int] = []
        if case .array(let raw)? = params["pitches"] {
            for v in raw {
                guard let i = exactInt(v), (0...127).contains(i) else { return fail("invalid_params", "each pitch must be 0…127") }
                pitches.append(i)
            }
        } else if let p = intParamOrNil(params, "pitch"), (0...127).contains(p) {
            pitches = [p]
        }
        guard !pitches.isEmpty, pitches.count <= 64 else { return fail("invalid_params", "midi step needs pitch: 0…127 or pitches: [60, 62, 64] (64 at most), one step each") }
        let velocity = intParamOrNil(params, "velocity") ?? 100
        guard (1...127).contains(velocity) else { return fail("invalid_params", "velocity must be 1…127") }
        if let blocked = openDialogRefusal(app, command: "midi") { return blocked }
        guard pianoRollNotes(main).area != nil else {
            return fail("piano_roll_not_shown", "step input writes into the region open in the Piano Roll: select a MIDI region (select {region}) and show the editor (panel {name: 'Editors', on: true})")
        }
        // La case « MIDI In (Step Record) » de l'éditeur : allumée pour la durée de l'appel si elle était éteinte, puis remise.
        guard let box = descendant(main, maxDepth: 9, where: { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute).hasPrefix("MIDI In (Step Record)") }) else {
            return fail("control_not_found", "the 'MIDI In (Step Record)' button of the Piano Roll was not found")
        }
        let wasOn = str(box, kAXValueAttribute) == "1"
        if !wasOn {
            press(box)
            for _ in 0..<8 { try? await Task.sleep(for: .milliseconds(100)); if str(box, kAXValueAttribute) == "1" { break } }
            guard str(box, kAXValueAttribute) == "1" else { return fail("control_not_written", "'MIDI In (Step Record)' did not read back as on: nothing sent") }
        }
        func restore() async {
            if !wasOn, str(box, kAXValueAttribute) == "1" { press(box); try? await Task.sleep(for: .milliseconds(200)) }
        }
        var entered: [[String: Any]] = []
        var missing: [Int] = []
        for pitch in pitches {
            let before = pianoRollNotes(main).notes
            MidiPort.shared.send([0x90 | ch, UInt8(pitch), UInt8(velocity)])
            try? await Task.sleep(for: .milliseconds(120))
            MidiPort.shared.send([0x80 | ch, UInt8(pitch), 0])
            let name = logicPitchName(pitch)
            var added: [String] = []
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(100))
                var remaining = before
                added = pianoRollNotes(main).notes.filter { note in
                    if let i = remaining.firstIndex(of: note) { remaining.remove(at: i); return false }
                    return true
                }
                if added.contains(where: { $0.hasSuffix(", " + name) }) { break }
            }
            if let note = added.first(where: { $0.hasSuffix(", " + name) }) {
                entered.append(["pitch": pitch, "name": name, "at": String(note.dropFirst("Note at ".count).prefix { $0 != "," }).trimmingCharacters(in: .whitespaces)])
            } else {
                missing.append(pitch)
                break   // une note qui n'entre pas : on ne continue pas à l'aveugle
            }
        }
        await restore()
        o["entered"] = entered
        o["midi_in_was_on"] = wasOn
        o["position_after"] = positionText(main)
        guard missing.isEmpty else {
            return unverified(o.merging(["verified": false, "hint": "pitch \(missing[0]) (\(logicPitchName(missing[0]))) did not appear in the Piano Roll: stopped there. Is the region open in the Piano Roll, and its track selected?"]) { $1 })
        }
        o["verified"] = true
        o["note"] = "each note was read back in the Piano Roll. The step length is Logic's own setting; undo {activate: true} names the step to take back"
        return ok(o)
    }
}
