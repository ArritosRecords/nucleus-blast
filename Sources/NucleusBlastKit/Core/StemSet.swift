import Foundation
import zlib

// Nucleus Blast · un jeu de stems (06/12/2026).
// Tout ce qui se décide SANS Logic quand on reçoit les pistes séparées d'une chanson faite ailleurs : quels fichiers, dans
// quel ordre, quel nom de piste, quel tempo, où tombent les sections. Rien ici ne touche au réseau ni à Logic : la commande
// `import_stems` s'en sert, et les tests le vérifient sans rien ouvrir.

enum StemSet {
    static let audioExtensions: Set<String> = ["wav", "wave", "aif", "aiff", "aifc", "caf", "mp3", "m4a", "flac"]
    /// Au-delà, ce n'est plus un jeu de stems : c'est un dossier d'échantillons.
    static let limit = 32

    static func isAudio(_ name: String) -> Bool {
        let last = (name as NSString).lastPathComponent
        return !last.hasPrefix(".") && audioExtensions.contains((last as NSString).pathExtension.lowercased())
    }

    // MARK: - Ordre et noms de piste

    /// Numéro en tête d'un nom de fichier : « 2 Drums » → (2, « Drums »), « 03 - Bass » → (3, « Bass »).
    static func numbered(_ base: String) -> (number: Int, rest: String)? {
        let digits = base.prefix { $0.isASCII && $0.isNumber }
        guard (1...3).contains(digits.count), let number = Int(digits) else { return nil }
        let after = base.dropFirst(digits.count)
        let rest = after.drop { " ._-".contains($0) }
        guard rest.count < after.count, !rest.isEmpty else { return nil }
        return (number, String(rest))
    }

    /// Vrai si les fichiers portent une NUMÉROTATION (0, 1, 2… ou 1, 2, 3…, sans trou ni doublon). Un nom comme « 808 Bass »
    /// ou « 12 String Guitar » seul n'en est pas une : on ne retire un nombre que s'il sert à ranger tout le jeu.
    static func numbering(_ bases: [String]) -> [Int]? {
        guard bases.count >= 2 else { return nil }
        let numbers = bases.compactMap { numbered($0)?.number }
        guard numbers.count == bases.count, Set(numbers).count == numbers.count, let low = numbers.min(), let high = numbers.max(),
              low <= 1, high - low == numbers.count - 1 else { return nil }
        return numbers
    }

    /// Les fichiers dans l'ordre de la session : celui de leur numérotation s'ils en ont une, sinon l'ordre du Finder.
    static func ordered(_ files: [String]) -> [String] {
        let bases = files.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        if let numbers = numbering(bases) { return zip(files, numbers).sorted { $0.1 < $1.1 }.map(\.0) }
        return files.sorted { ($0 as NSString).lastPathComponent.localizedStandardCompare(($1 as NSString).lastPathComponent) == .orderedAscending }
    }

    /// Le nom de piste de chaque fichier, dans l'ordre donné : sans l'extension, sans la numérotation du jeu, et sans le début
    /// commun à tous quand il se termine par un séparateur (« Worry - Drums », « Worry - Bass » → « Drums », « Bass »).

    /// Un stem est-il déjà dans le projet ? Oui quand une région porte exactement le nom du fichier (sans son extension),
    /// quelle que soit sa piste : le nom de piste prévu change quand le dossier change entre deux appels (un seul fichier
    /// « Titre - Drums », puis douze fichiers dont le préfixe commun « Titre - » est retiré), et l'utilisateur peut avoir
    /// renommé la piste. Sinon, l'ancienne règle : la piste porte le nom prévu et l'une de ses régions ressemble au fichier.
    /// `rows` : pour chaque piste, son nom et les noms de ses régions. Trouvé le 07/12/2026 : la batterie importée deux fois.
    static func isAlreadyIn(file: String, track: String, rows: [(name: String, regions: [String])]) -> Bool {
        let base = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
        guard !base.isEmpty else { return false }
        return rows.contains { row in
            if row.regions.contains(where: { $0.caseInsensitiveCompare(base) == .orderedSame }) { return true }
            return row.name == track
                && row.regions.contains { $0.localizedCaseInsensitiveContains(base) || base.localizedCaseInsensitiveContains($0) }
        }
    }

    static func trackNames(for files: [String]) -> [String] {
        var names = files.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension.trimmingCharacters(in: .whitespaces) }
        if numbering(names) != nil { names = names.map { numbered($0)?.rest ?? $0 } }
        guard names.count >= 2 else { return names }
        var prefix = names[0]
        for name in names.dropFirst() { prefix = String(zip(prefix, name).prefix { $0 == $1 }.map(\.0)) }
        // On recule jusqu'au dernier séparateur du début commun : jamais au milieu d'un mot (« Backing », « Bass » gardent tout).
        let separators: Set<Character> = ["-", "_", "(", "[", ":", "|", "–", "—"]
        var cut = prefix
        while let last = cut.last, !separators.contains(last) {
            if last == " ", let before = cut.dropLast().last(where: { $0 != " " }), separators.contains(before) { break }
            cut.removeLast()
        }
        guard !cut.isEmpty else { return names }
        let opener = cut.last { $0 != " " }
        let trimmed: [String] = names.map { name in
            var rest = String(name.dropFirst(cut.count)).trimmingCharacters(in: .whitespaces)
            if opener == "(", rest.hasSuffix(")"), !rest.contains("(") { rest.removeLast() }
            if opener == "[", rest.hasSuffix("]"), !rest.contains("[") { rest.removeLast() }
            return rest.trimmingCharacters(in: .whitespaces)
        }
        guard trimmed.allSatisfy({ !$0.isEmpty }), Set(trimmed).count == trimmed.count else { return names }
        return trimmed
    }

    // MARK: - Tempo

    /// Un tempo écrit dans un nom de fichier ou de dossier : « … Stems (122.99999999999999BPM) » → 123.
    static func bpm(inName name: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: "(\\d{2,3}(?:[.,]\\d+)?)\\s*bpm", options: [.caseInsensitive]),
              let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
              let range = Range(match.range(at: 1), in: name),
              let value = Double(name[range].replacingOccurrences(of: ",", with: ".")) else { return nil }
        let rounded = (value * 10000).rounded() / 10000
        return (30...300).contains(rounded) ? rounded : nil
    }

    struct Grid: Equatable {
        /// Le tempo moyen de la chanson, tiré de TOUS ses temps (au millième).
        let bpm: Double
        /// Où tombe le premier temps fort mesuré, en secondes depuis le début du fichier.
        let firstDownbeat: Double
        /// Le plus grand écart entre un temps mesuré et la grille régulière, en millisecondes : petit = tempo constant.
        let maxOffMs: Double
        let beats: Int
    }

    /// La grille régulière qui colle le mieux aux temps mesurés (moindres carrés). Il faut au moins 8 temps.
    static func grid(beats: [(time: Double, position: Int)]) -> Grid? {
        let n = beats.count
        guard n >= 8, n <= 100_000, beats.allSatisfy({ $0.time.isFinite && $0.time >= 0 && $0.time <= 86_400 }) else { return nil }
        let meanI = Double(n - 1) / 2
        let meanT = beats.reduce(0) { $0 + $1.time } / Double(n)
        var covariance = 0.0, variance = 0.0
        for (i, beat) in beats.enumerated() {
            covariance += (Double(i) - meanI) * (beat.time - meanT)
            variance += (Double(i) - meanI) * (Double(i) - meanI)
        }
        guard variance > 0 else { return nil }
        let step = covariance / variance
        guard step > 0.06, step < 2 else { return nil }
        let origin = meanT - step * meanI
        var worst = 0.0
        for (i, beat) in beats.enumerated() { worst = max(worst, abs(beat.time - (origin + step * Double(i)))) }
        let first = beats.firstIndex { $0.position == 1 } ?? 0
        return Grid(bpm: (60 / step * 1000).rounded() / 1000, firstDownbeat: (beats[first].time * 10000).rounded() / 10000,
                    maxOffMs: (worst * 10000).rounded() / 10, beats: n)
    }

    // MARK: - Carte de tempo

    struct TempoEvent: Equatable {
        /// La mesure de Logic où ce tempo commence.
        let bar: Int
        let bpm: Double
    }

    /// Une suite de tempos qui fait tomber les barres de mesure de Logic sur les temps forts mesurés dans la chanson.
    struct TempoMap: Equatable {
        let events: [TempoEvent]
        /// Les barres de mesure visées, en secondes depuis le début du fichier : `lines[k]` = la barre de la mesure `atBar + k`.
        let lines: [Double]
        /// Le plus grand écart, en millisecondes, entre une barre visée et celle que la carte donne vraiment.
        let maxOffMs: Double
        /// La tolérance retenue, en millisecondes (relâchée quand la carte demanderait trop d'événements).
        let toleranceMs: Double
        /// Le temps avant le premier temps fort, en secondes : la première mesure de Logic l'absorbe.
        let leadIn: Double
        /// La mesure de Logic où tombe le premier temps fort mesuré (`atBar`, ou plus loin quand le fichier commence par une levée
        /// ou un silence).
        let firstDownbeatBar: Int
        let atBar: Int
        let beatsPerBar: Int

        /// La position, en mesures de Logic (décimale), d'un instant du fichier.
        func bar(at seconds: Double) -> Double {
            guard lines.count >= 2, seconds.isFinite else { return Double(atBar) }
            let last = lines.count - 1
            if seconds >= lines[last] {
                let length = lines[last] - lines[last - 1]
                return Double(atBar + last) + min((seconds - lines[last]) / length, 100_000)
            }
            var k = 0
            while k + 1 < last, lines[k + 1] <= seconds { k += 1 }
            return Double(atBar + k) + max(0, seconds - lines[k]) / (lines[k + 1] - lines[k])
        }
    }

    /// La carte de tempo d'une chanson dont on connaît les temps. Le fichier commence à la mesure `atBar` ; chaque barre de mesure
    /// suivante vise un temps fort mesuré. Un même tempo est gardé tant que les barres restent à moins de `toleranceMs` des temps
    /// forts : une chanson au tempo fixe donne un ou deux événements, une chanson qui respire en donne un par passage.
    /// Ce qui précède le premier temps fort (quelques millisecondes, une levée, un silence) est absorbé par la première mesure,
    /// allongée d'une demi-mesure au plus, ou laissé dans une première mesure plus courte.
    static func tempoMap(beats: [(time: Double, position: Int)], beatsPerBar: Int, atBar: Int = 1,
                         toleranceMs: Double = 10, maxEvents: Int = 48) -> TempoMap? {
        guard beats.count >= 8, beats.count <= 100_000, (1...16).contains(beatsPerBar), (1...9999).contains(atBar),
              toleranceMs.isFinite, toleranceMs >= 0.5, maxEvents >= 2 else { return nil }
        guard beats.allSatisfy({ $0.time.isFinite && $0.time >= 0 && $0.time <= 86_400 }) else { return nil }
        for i in 1..<beats.count where beats[i].time <= beats[i - 1].time { return nil }
        // Les temps forts : ceux que la source désigne (position 1) ; sans cela, un temps sur `beatsPerBar` depuis le premier.
        var downbeats = beats.filter { $0.position == 1 }.map(\.time)
        if downbeats.count < 3 { downbeats = stride(from: 0, to: beats.count, by: beatsPerBar).map { beats[$0].time } }
        guard downbeats.count >= 3, downbeats.count <= 3000 else { return nil }
        let lengths = (1..<downbeats.count).map { downbeats[$0] - downbeats[$0 - 1] }.sorted()
        let median = lengths[lengths.count / 2]
        let beatSeconds = median / Double(beatsPerBar)
        guard beatSeconds > 0.06, beatSeconds < 12 else { return nil }
        // Avant le premier temps fort : des mesures entières au tempo de la chanson, puis un reste.
        var starts = downbeats
        var added = 0
        while starts[0] - median >= 0, added < 3000 { starts.insert(starts[0] - median, at: 0); added += 1 }
        let leadIn = starts[0]
        var lines: [Double] = [0]
        var firstDownbeatLine = added
        if leadIn < 0.002 || leadIn <= median / 2 {
            lines += starts.dropFirst()               // la première mesure contient le reste : elle dure un peu plus
        } else {
            lines += starts                           // le reste fait une première mesure courte : la chanson commence à la suivante
            firstDownbeatLine += 1
        }
        let last = lines.count - 1
        guard last >= 2, atBar + last <= 9999 else { return nil }

        func segments(_ tolerance: Double) -> [(from: Int, to: Int)] {
            var out: [(from: Int, to: Int)] = []
            var k = 0
            while k < last {
                var best = k + 1
                var j = k + 2
                while j <= last {
                    let slope = (lines[j] - lines[k]) / Double(j - k)
                    var fits = true
                    for m in (k + 1)..<j where abs(lines[k] + slope * Double(m - k) - lines[m]) > tolerance { fits = false; break }
                    if !fits { break }
                    best = j
                    j += 1
                }
                out.append((k, best))
                k = best
            }
            return out
        }
        var tolerance = toleranceMs / 1000
        var chosen = segments(tolerance)
        while chosen.count > maxEvents, tolerance < 0.25 {
            tolerance *= 1.5
            chosen = segments(tolerance)
        }
        guard chosen.count <= maxEvents else { return nil }

        var events: [TempoEvent] = []
        var actual = Array(repeating: 0.0, count: lines.count)
        for segment in chosen {
            let bars = Double(segment.to - segment.from)
            let bpm = (bars * Double(beatsPerBar) * 60 / (lines[segment.to] - lines[segment.from]) * 10000).rounded() / 10000
            guard bpm.isFinite, (5...990).contains(bpm) else { return nil }
            if events.last?.bpm != bpm { events.append(TempoEvent(bar: atBar + segment.from, bpm: bpm)) }
            for m in (segment.from + 1)...segment.to { actual[m] = actual[segment.from] + Double(m - segment.from) * Double(beatsPerBar) * 60 / bpm }
        }
        var worst = 0.0
        for m in 1...last { worst = max(worst, abs(actual[m] - lines[m])) }
        return TempoMap(events: events, lines: actual, maxOffMs: (worst * 10000).rounded() / 10, toleranceMs: (tolerance * 10000).rounded() / 10,
                        leadIn: (leadIn * 10000).rounded() / 10000, firstDownbeatBar: atBar + firstDownbeatLine, atBar: atBar, beatsPerBar: beatsPerBar)
    }

    /// Les débuts de section sur la barre de mesure la plus proche d'une carte de tempo.
    static func markers(sections: [(start: Double, name: String)], map: TempoMap) -> [Marker] {
        var seen = Set<Int>()
        var out: [Marker] = []
        for section in sections.sorted(by: { $0.start < $1.start }) where section.start >= 0 && section.start <= 86_400 {
            let exact = map.bar(at: section.start)
            guard exact.isFinite, exact < 10_000 else { continue }
            let bar = Int(exact.rounded())
            guard bar >= map.atBar, bar <= 9999, seen.insert(bar).inserted else { continue }
            out.append(Marker(bar: bar, name: section.name, offBeats: ((exact - exact.rounded()) * Double(map.beatsPerBar) * 100).rounded() / 100))
        }
        return out
    }

    // MARK: - Sections → marqueurs

    struct Marker: Equatable {
        let bar: Int
        let name: String
        /// Écart entre le début de la section et la barre de mesure retenue, en temps (positif = la section commence après).
        let offBeats: Double
    }

    /// Les débuts de section en mesures de Logic : le fichier commence à `atBar`, une mesure dure `beatsPerBar` temps.
    /// Deux sections qui tombent sur la même mesure n'en font qu'une (la première).
    static func markers(sections: [(start: Double, name: String)], bpm: Double, beatsPerBar: Int, atBar: Int) -> [Marker] {
        guard bpm > 0, beatsPerBar > 0 else { return [] }
        let barSeconds = Double(beatsPerBar) * 60 / bpm
        var seen = Set<Int>()
        var out: [Marker] = []
        for section in sections.sorted(by: { $0.start < $1.start }) where section.start >= 0 && section.start <= 86_400 {
            let exact = section.start / barSeconds
            guard exact.isFinite, exact < 100_000 else { continue }
            let bar = atBar + Int(exact.rounded())
            guard bar <= 9999, seen.insert(bar).inserted else { continue }
            out.append(Marker(bar: bar, name: section.name, offBeats: ((exact - exact.rounded()) * Double(beatsPerBar) * 100).rounded() / 100))
        }
        return out
    }

    /// Un dossier que la fenêtre de choix de fichier de Logic sait atteindre : le dossier personnel (hors Bibliothèque),
    /// un volume, Applications.
    static func panelReachable(_ directory: String, home: String = NSHomeDirectory()) -> Bool {
        let dir = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        if dir == home + "/Library" || dir.hasPrefix(home + "/Library/") { return false }
        if dir.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { return false }
        return dir == home || dir.hasPrefix(home + "/") || dir.hasPrefix("/Volumes/") || dir == "/Applications" || dir.hasPrefix("/Applications/")
    }
}

// MARK: - Lecture d'une archive zip

/// Lecture d'un zip sans lancer aucun programme : la table de l'archive, puis chaque fichier, décompressé par zlib et contrôlé
/// par sa somme CRC. Les noms sont aplatis par l'appelant (jamais de chemin venu de l'archive sur le disque).
enum StemZip {
    struct Entry: Equatable {
        let name: String
        let method: UInt16
        let flags: UInt16
        let crc: UInt32
        let compressed: UInt64
        let size: UInt64
        let headerOffset: UInt64
        var isDirectory: Bool { name.hasSuffix("/") }
        var isEncrypted: Bool { flags & 1 == 1 }
    }

    struct Failure: Error, Equatable {
        let code: String
        let hint: String
    }

    /// Taille maximale d'un fichier de l'archive.
    static let maxEntrySize: UInt64 = 4 << 30

    private static func u16(_ d: Data, _ at: Int) -> UInt16 { UInt16(d[d.startIndex + at]) | UInt16(d[d.startIndex + at + 1]) << 8 }
    private static func u32(_ d: Data, _ at: Int) -> UInt32 { UInt32(u16(d, at)) | UInt32(u16(d, at + 2)) << 16 }
    private static func u64(_ d: Data, _ at: Int) -> UInt64 { UInt64(u32(d, at)) | UInt64(u32(d, at + 4)) << 32 }

    /// La table de l'archive (répertoire central).
    static func entries(of url: URL) throws -> [Entry] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw Failure(code: "file_not_found", hint: "the archive could not be opened") }
        defer { try? handle.close() }
        let total = (try? handle.seekToEnd()) ?? 0
        guard total >= 22 else { throw Failure(code: "not_a_zip", hint: "the file is too short to be a zip archive") }
        let tailLength = min(total, 65_557)
        try? handle.seek(toOffset: total - tailLength)
        let tail = (try? handle.read(upToCount: Int(tailLength))) ?? Data()
        var end: Int? = nil
        var i = tail.count - 22
        while i >= 0 {
            if u32(tail, i) == 0x0605_4b50 { end = i; break }
            i -= 1
        }
        guard let end else { throw Failure(code: "not_a_zip", hint: "no zip directory was found in the file") }
        var count = UInt64(u16(tail, end + 10)), directorySize = UInt64(u32(tail, end + 12)), directoryOffset = UInt64(u32(tail, end + 16))
        // Format zip64 : les vraies valeurs sont dans un second enregistrement, que désigne un « localisateur » posé juste
        // avant la fin. Les zips de stems de Suno l'emploient toujours, même pour 200 Mo (mesuré le 06/12/2026).
        if count == 0xFFFF || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
            guard end >= 20, u32(tail, end - 20) == 0x0706_4b50 else { throw Failure(code: "zip_damaged", hint: "the zip64 locator of the archive is missing") }
            let recordOffset = u64(tail, end - 20 + 8)
            guard total >= 56, recordOffset <= total - 56 else { throw Failure(code: "zip_damaged", hint: "the zip64 record points outside the file") }
            try? handle.seek(toOffset: recordOffset)
            let record = (try? handle.read(upToCount: 56)) ?? Data()
            guard record.count == 56, u32(record, 0) == 0x0606_4b50 else { throw Failure(code: "zip_damaged", hint: "the zip64 record of the archive is damaged") }
            count = u64(record, 32); directorySize = u64(record, 40); directoryOffset = u64(record, 48)
        }
        guard count <= 100_000, directorySize <= 64_000_000, directoryOffset <= total, directorySize <= total - directoryOffset else {
            throw Failure(code: "zip_damaged", hint: "the zip directory points outside the file")
        }
        try? handle.seek(toOffset: directoryOffset)
        let directory = (try? handle.read(upToCount: Int(directorySize))) ?? Data()
        var out: [Entry] = []
        var at = 0
        for _ in 0..<Int(count) {
            guard at + 46 <= directory.count, u32(directory, at) == 0x0201_4b50 else { throw Failure(code: "zip_damaged", hint: "the zip directory is damaged") }
            let flags = u16(directory, at + 8), method = u16(directory, at + 10)
            let nameLength = Int(u16(directory, at + 28)), extraLength = Int(u16(directory, at + 30)), commentLength = Int(u16(directory, at + 32))
            guard at + 46 + nameLength + extraLength <= directory.count else { throw Failure(code: "zip_damaged", hint: "the zip directory is damaged") }
            let rawName = directory.subdata(in: (directory.startIndex + at + 46)..<(directory.startIndex + at + 46 + nameLength))
            let name = String(data: rawName, encoding: .utf8) ?? String(data: rawName, encoding: .isoLatin1) ?? ""
            var compressed = UInt64(u32(directory, at + 20)), size = UInt64(u32(directory, at + 24)), offset = UInt64(u32(directory, at + 42))
            // Champ supplémentaire zip64 (identifiant 1) : dans l'ordre taille, taille compressée, place de l'en-tête, et
            // seulement pour les valeurs notées 0xFFFFFFFF plus haut.
            var extra = at + 46 + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let id = u16(directory, extra), length = Int(u16(directory, extra + 2))
                var field = extra + 4
                guard field + length <= extraEnd else { break }
                if id == 1 {
                    if size == 0xFFFF_FFFF, field + 8 <= extra + 4 + length { size = u64(directory, field); field += 8 }
                    if compressed == 0xFFFF_FFFF, field + 8 <= extra + 4 + length { compressed = u64(directory, field); field += 8 }
                    if offset == 0xFFFF_FFFF, field + 8 <= extra + 4 + length { offset = u64(directory, field); field += 8 }
                }
                extra += 4 + length
            }
            guard compressed != 0xFFFF_FFFF, size != 0xFFFF_FFFF, offset != 0xFFFF_FFFF, offset < total, compressed <= total else {
                throw Failure(code: "zip_damaged", hint: "'\(name)' has no readable size or place in the archive")
            }
            // Les tailles viennent de l'archive, donc de n'importe qui : bornées ici, pour qu'aucune somme faite plus loin ne
            // puisse déborder (un débordement arrête le programme en Swift). 4 Go par fichier : plus de six heures de WAV stéréo.
            guard size <= maxEntrySize else {
                throw Failure(code: "zip_entry_too_large", hint: "'\(name)' is announced as larger than 4 GB: unzip the archive yourself and give the folder")
            }
            out.append(Entry(name: name, method: method, flags: flags, crc: u32(directory, at + 16), compressed: compressed, size: size, headerOffset: offset))
            at += 46 + nameLength + extraLength + commentLength
        }
        return out
    }

    /// Écrit un fichier de l'archive à `destination`, qui ne doit pas exister. Le contenu passe par un fichier provisoire :
    /// rien n'apparaît sous le nom final tant que la taille et la somme CRC ne sont pas justes.
    static func extract(_ entry: Entry, from archive: URL, to destination: URL) throws {
        guard !entry.isEncrypted else { throw Failure(code: "zip_encrypted", hint: "'\(entry.name)' is password-protected: unzip the archive yourself and give the folder") }
        guard entry.method == 0 || entry.method == 8 else {
            throw Failure(code: "zip_method_not_supported", hint: "'\(entry.name)' uses a compression this command does not read: unzip the archive in the Finder and give the folder")
        }
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path) else { throw Failure(code: "file_exists", hint: "\(destination.path) already exists: nothing is overwritten") }
        guard let input = try? FileHandle(forReadingFrom: archive) else { throw Failure(code: "file_not_found", hint: "the archive could not be opened") }
        defer { try? input.close() }
        try? input.seek(toOffset: entry.headerOffset)
        let header = (try? input.read(upToCount: 30)) ?? Data()
        guard header.count == 30, u32(header, 0) == 0x0403_4b50 else { throw Failure(code: "zip_damaged", hint: "'\(entry.name)' has no valid header in the archive") }
        try? input.seek(toOffset: entry.headerOffset + 30 + UInt64(u16(header, 26)) + UInt64(u16(header, 28)))

        let partial = destination.deletingLastPathComponent().appendingPathComponent(".nucleus-" + UUID().uuidString + ".part")
        guard manager.createFile(atPath: partial.path, contents: nil), let output = try? FileHandle(forWritingTo: partial) else {
            throw Failure(code: "write_failed", hint: "nothing can be written in \(destination.deletingLastPathComponent().path)")
        }
        var finished = false
        defer { try? output.close(); if !finished { try? manager.removeItem(at: partial) } }

        var checksum = crc32(0, nil, 0)
        var written: UInt64 = 0
        func emit(_ bytes: UnsafeRawBufferPointer) throws {
            guard !bytes.isEmpty, let base = bytes.baseAddress else { return }
            checksum = crc32(checksum, base.assumingMemoryBound(to: Bytef.self), uInt(bytes.count))
            written += UInt64(bytes.count)
            guard written <= entry.size else { throw Failure(code: "zip_damaged", hint: "'\(entry.name)' is larger than the archive says") }
            do { try output.write(contentsOf: Data(bytes: base, count: bytes.count)) }
            catch { throw Failure(code: "write_failed", hint: "writing \(destination.lastPathComponent) failed (disk full?): \(error.localizedDescription)") }
        }

        let chunk = 1 << 18
        var remaining = entry.compressed
        if entry.method == 0 {
            while remaining > 0 {
                guard let data = try? input.read(upToCount: Int(min(remaining, UInt64(chunk)))), !data.isEmpty else { break }
                remaining -= UInt64(data.count)
                try data.withUnsafeBytes { try emit($0) }
            }
        } else {
            var stream = z_stream()
            guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw Failure(code: "zip_damaged", hint: "the decompressor could not start")
            }
            defer { inflateEnd(&stream) }
            var buffer = [UInt8](repeating: 0, count: chunk)
            var status = Z_OK
            while remaining > 0, status != Z_STREAM_END {
                guard var data = try? input.read(upToCount: Int(min(remaining, UInt64(chunk)))), !data.isEmpty else { break }
                remaining -= UInt64(data.count)
                let length = data.count
                try data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    stream.next_in = raw.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_in = uInt(length)
                    repeat {
                        let produced: Int = buffer.withUnsafeMutableBufferPointer { out in
                            stream.next_out = out.baseAddress
                            stream.avail_out = uInt(chunk)
                            status = inflate(&stream, Z_NO_FLUSH)
                            return chunk - Int(stream.avail_out)
                        }
                        guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                            throw Failure(code: "zip_damaged", hint: "'\(entry.name)' could not be decompressed (the archive is damaged)")
                        }
                        try buffer.withUnsafeBytes { try emit(UnsafeRawBufferPointer(rebasing: $0[0..<produced])) }
                        if status == Z_BUF_ERROR, produced == 0 { break }
                    } while status != Z_STREAM_END && (stream.avail_in > 0 || stream.avail_out == 0)
                }
            }
        }
        guard written == entry.size, UInt32(truncatingIfNeeded: checksum) == entry.crc else {
            throw Failure(code: "zip_damaged", hint: "'\(entry.name)' did not come out whole (size or checksum differs): nothing was kept")
        }
        try? output.close()
        do { try manager.moveItem(at: partial, to: destination) }
        catch { throw Failure(code: "write_failed", hint: "\(destination.lastPathComponent) could not be put in place: \(error.localizedDescription)") }
        finished = true
    }
}
