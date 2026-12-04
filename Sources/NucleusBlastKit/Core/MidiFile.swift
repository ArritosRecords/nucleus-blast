import Foundation

// Nucleus Blast · écriture d'un fichier MIDI standard (format 0) et lecture d'une suite de notes donnée en texte.
// Sert à la commande `sequence` : les notes sont écrites dans un fichier, puis importées par Logic.

/// Suite de notes en texte : « hauteur,débutMs,duréeMs[,vélocité[,canal]] » séparées par « ; ».
enum NoteSequenceParser {
    struct ParsedNote {
        let pitch: UInt8        // 0…127
        let offsetMs: Int       // début, en millisecondes depuis le début de la séquence
        let durationMs: Int     // durée, en millisecondes
        let velocity: UInt8     // 1…127
        let channel: UInt8      // 0…15
    }

    struct ParseError: Error { let hint: String }

    static func parse(_ text: String) -> Result<[ParsedNote], ParseError> {
        var notes: [ParsedNote] = []
        let chunks = text.split(whereSeparator: { $0 == ";" || $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for (i, chunk) in chunks.enumerated() {
            let fields = chunk.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 3, fields.count <= 5 else {
                return .failure(ParseError(hint: "note \(i + 1) ('\(chunk)'): expected pitch,offsetMs,durMs[,vel[,ch]]"))
            }
            guard let pitch = Int(fields[0]), (0...127).contains(pitch) else {
                return .failure(ParseError(hint: "note \(i + 1): pitch must be 0…127 (60 = middle C)"))
            }
            // Bornes : une heure au plus chacun (relecture du 11/11/2026 : la somme débordait et faisait tomber le serveur).
            guard let offset = Int(fields[1]), (0...3_600_000).contains(offset) else {
                return .failure(ParseError(hint: "note \(i + 1): offsetMs must be a whole number of milliseconds, 0 to 3600000"))
            }
            guard let duration = Int(fields[2]), (1...3_600_000).contains(duration) else {
                return .failure(ParseError(hint: "note \(i + 1): durMs must be a whole number of milliseconds, 1 to 3600000"))
            }
            var velocity = 100
            if fields.count >= 4 {
                guard let v = Int(fields[3]), (1...127).contains(v) else {
                    return .failure(ParseError(hint: "note \(i + 1): velocity must be 1…127"))
                }
                velocity = v
            }
            var channel = 0
            if fields.count == 5 {
                guard let c = Int(fields[4]), (0...15).contains(c) else {
                    return .failure(ParseError(hint: "note \(i + 1): channel must be 0…15"))
                }
                channel = c
            }
            notes.append(ParsedNote(pitch: UInt8(pitch), offsetMs: offset, durationMs: duration, velocity: UInt8(velocity), channel: UInt8(channel)))
        }
        return .success(notes)
    }

    /// Une séquence trop longue pour un fichier raisonnable (plus de 30 minutes) est refusée, avec la raison.
    static func smfTimingViolation(in notes: [ParsedNote]) -> String? {
        let limitMs = 30 * 60 * 1000
        if let far = notes.first(where: { $0.offsetMs + $0.durationMs > limitMs }) {
            return "a note ends after 30 minutes (offset \(far.offsetMs) ms + \(far.durationMs) ms): split the sequence"
        }
        return nil
    }
}

/// Fichier MIDI standard, format 0, 480 ticks par noire.
enum SMFWriter {
    static let ticksPerQuarter = 480

    struct NoteEvent {
        let pitch: UInt8
        let offsetTicks: Int
        let durationTicks: Int
        let velocity: UInt8
        let channel: UInt8
    }

    enum WriteError: Error, CustomStringConvertible {
        case invalid(String)
        var description: String { if case .invalid(let s) = self { return s }; return "invalid" }
    }

    /// Millisecondes → ticks, au tempo donné (une noire dure 60 000 / tempo millisecondes).
    static func msToTicks(offsetMs: Int, durationMs: Int, tempo: Double) -> (offsetTicks: Int, durationTicks: Int) {
        let ticksPerMs = Double(ticksPerQuarter) * tempo / 60_000
        let offset = Int((Double(offsetMs) * ticksPerMs).rounded())
        let duration = max(1, Int((Double(durationMs) * ticksPerMs).rounded()))
        return (offset, duration)
    }

    /// Les notes sont placées à partir de la mesure `bar` (1 = début du morceau).
    static func generate(events: [NoteEvent], bar: Int, tempo: Double, timeSignature: (Int, Int)) throws -> Data {
        guard bar >= 1 else { throw WriteError.invalid("bar must be 1 or more") }
        guard tempo >= 5, tempo <= 990 else { throw WriteError.invalid("tempo must be between 5 and 990") }
        let (numerator, denominator) = timeSignature
        guard numerator >= 1, numerator <= 32, [1, 2, 4, 8, 16, 32].contains(denominator) else {
            throw WriteError.invalid("unsupported time signature \(numerator)/\(denominator)")
        }
        let ticksPerBar = ticksPerQuarter * 4 * numerator / denominator
        let shift = (bar - 1) * ticksPerBar

        // Chaque note donne deux messages : début et fin. À temps égal, les fins passent avant les débuts.
        struct Message { let tick: Int; let order: Int; let bytes: [UInt8] }
        var messages: [Message] = []
        for e in events {
            let on = shift + max(0, e.offsetTicks)
            let off = on + max(1, e.durationTicks)
            // Une longueur variable MIDI tient sur 4 octets : 28 bits.
            guard off <= 0x0FFF_FFFF else { throw WriteError.invalid("the sequence is too long for a MIDI file (bar \(bar))") }
            messages.append(Message(tick: on, order: 1, bytes: [0x90 | (e.channel & 0x0F), e.pitch & 0x7F, max(1, e.velocity & 0x7F)]))
            messages.append(Message(tick: off, order: 0, bytes: [0x80 | (e.channel & 0x0F), e.pitch & 0x7F, 0]))
        }
        messages.sort { $0.tick != $1.tick ? $0.tick < $1.tick : $0.order < $1.order }

        var track: [UInt8] = []
        // Tempo : microsecondes par noire, sur 3 octets.
        let microsPerQuarter = UInt32((60_000_000 / tempo).rounded())
        track += [0x00, 0xFF, 0x51, 0x03, UInt8((microsPerQuarter >> 16) & 0xFF), UInt8((microsPerQuarter >> 8) & 0xFF), UInt8(microsPerQuarter & 0xFF)]
        // Signature rythmique : numérateur, puissance de deux du dénominateur, 24 horloges par battue, 8 triples croches par noire.
        track += [0x00, 0xFF, 0x58, 0x04, UInt8(numerator), UInt8(denominator.trailingZeroBitCount), 24, 8]
        var last = 0
        for m in messages {
            track += variableLength(m.tick - last)
            track += m.bytes
            last = m.tick
        }
        track += [0x00, 0xFF, 0x2F, 0x00]   // fin de piste

        var data = Data()
        data.append(contentsOf: Array("MThd".utf8))
        data.append(contentsOf: bigEndian(6, bytes: 4))
        data.append(contentsOf: bigEndian(0, bytes: 2))                 // format 0
        data.append(contentsOf: bigEndian(1, bytes: 2))                 // une piste
        data.append(contentsOf: bigEndian(ticksPerQuarter, bytes: 2))
        data.append(contentsOf: Array("MTrk".utf8))
        data.append(contentsOf: bigEndian(track.count, bytes: 4))
        data.append(contentsOf: track)
        return data
    }

    /// Longueur variable du format MIDI : 7 bits par octet, bit haut à 1 sauf sur le dernier.
    static func variableLength(_ value: Int) -> [UInt8] {
        var v = max(0, value)
        var bytes: [UInt8] = [UInt8(v & 0x7F)]
        v >>= 7
        while v > 0 {
            bytes.insert(UInt8(v & 0x7F) | 0x80, at: 0)
            v >>= 7
        }
        return bytes
    }

    static func bigEndian(_ value: Int, bytes: Int) -> [UInt8] {
        (0..<bytes).reversed().map { UInt8((value >> ($0 * 8)) & 0xFF) }
    }
}
