import MCP
import XCTest
@testable import NucleusBlastKit

/// Tests du jeu de stems : noms, ordre, tempo, marqueurs, lecture de zip. Ils tournent sans Logic Pro.
final class StemSetTests: XCTestCase {
    // MARK: - Noms et ordre

    func testNumberedSetIsOrderedAndLosesItsNumbers() {
        // Les noms d'un vrai zip de stems (06/12/2026), donnés dans le désordre.
        let files = ["8 Other.wav", "2 Drums.wav", "0 Lead Vocals.wav", "1 Backing Vocals.wav", "3 Bass.wav", "4 Guitar.wav", "5 Keyboard.wav", "6 Percussion.wav", "7 Synth.wav"]
        let ordered = StemSet.ordered(files)
        XCTAssertEqual(ordered.first, "0 Lead Vocals.wav")
        XCTAssertEqual(ordered.last, "8 Other.wav")
        XCTAssertEqual(StemSet.trackNames(for: ordered), ["Lead Vocals", "Backing Vocals", "Drums", "Bass", "Guitar", "Keyboard", "Percussion", "Synth", "Other"])
    }

    func testNumberThatIsPartOfTheNameIsKept() {
        // « 808 Bass » et « 12 String Guitar » ne sont pas une numérotation : rien n'est retiré.
        XCTAssertEqual(StemSet.trackNames(for: ["808 Bass.wav", "12 String Guitar.wav"]), ["808 Bass", "12 String Guitar"])
        XCTAssertEqual(StemSet.trackNames(for: ["808 Bass.wav"]), ["808 Bass"])
        // Une numérotation à trou ou en double n'en est pas une.
        XCTAssertNil(StemSet.numbering(["1 Drums", "3 Bass"]))
        XCTAssertNil(StemSet.numbering(["1 Drums", "1 Bass"]))
        XCTAssertEqual(StemSet.numbering(["01 - Drums", "02 - Bass"]), [1, 2])
    }

    func testCommonPrefixIsRemovedOnlyAtASeparator() {
        XCTAssertEqual(StemSet.trackNames(for: ["Worry - Drums.wav", "Worry - Bass.wav", "Worry - Lead Vocals.wav"]), ["Drums", "Bass", "Lead Vocals"])
        XCTAssertEqual(StemSet.trackNames(for: ["Song (Vocals).mp3", "Song (Instrumental).mp3"]), ["Vocals", "Instrumental"])
        XCTAssertEqual(StemSet.trackNames(for: ["song_drums.wav", "song_bass.wav"]), ["drums", "bass"])
        // Un début commun au milieu d'un mot reste en place.
        XCTAssertEqual(StemSet.trackNames(for: ["Backing Vocals.wav", "Bass.wav"]), ["Backing Vocals", "Bass"])
        XCTAssertEqual(StemSet.trackNames(for: ["Lead Vocals.wav", "Lead Guitar.wav"]), ["Lead Vocals", "Lead Guitar"])
        // Retirer le début commun ne doit jamais laisser un nom vide ou deux noms pareils.
        XCTAssertEqual(StemSet.trackNames(for: ["Mix - .wav", "Mix - Bass.wav"]), ["Mix -", "Mix - Bass"])
    }

    func testAStemAlreadyInIsRecognisedWhenTheFolderGrew() {
        // 07/12/2026 : un premier appel avec un seul fichier nomme la piste comme le fichier ; le dossier reçoit ensuite les
        // onze autres stems, le préfixe commun est retiré et la piste prévue devient « Drums ». La batterie ne se réimporte pas.
        let one = ["NB demo Suno 01 - Drums.wav"]
        XCTAssertEqual(StemSet.trackNames(for: one), ["NB demo Suno 01 - Drums"])
        let project = [(name: "NB demo Suno 01 - Drums", regions: ["NB demo Suno 01 - Drums"])]
        XCTAssertTrue(StemSet.isAlreadyIn(file: "/stems/NB demo Suno 01 - Drums.wav", track: "Drums", rows: project))
        XCTAssertFalse(StemSet.isAlreadyIn(file: "/stems/NB demo Suno 01 - Bass.wav", track: "Bass", rows: project))
        // Une piste renommée par l'utilisateur garde son stem.
        XCTAssertTrue(StemSet.isAlreadyIn(file: "Drums.wav", track: "Drums", rows: [(name: "Kit", regions: ["drums"])]))
        // « Vocals » n'est pas « Backing Vocals » : sans le nom de piste prévu, seule l'égalité exacte compte.
        let backing = [(name: "Backing Vocals", regions: ["Backing Vocals"])]
        XCTAssertFalse(StemSet.isAlreadyIn(file: "Vocals.wav", track: "Vocals", rows: backing))
        XCTAssertTrue(StemSet.isAlreadyIn(file: "Backing Vocals.wav", track: "Backing Vocals", rows: backing))
        // L'ancienne règle reste : piste au nom prévu, région qui ressemble au fichier (Logic ajoute « _1 », « #01 »).
        XCTAssertTrue(StemSet.isAlreadyIn(file: "Song - Bass.wav", track: "Bass", rows: [(name: "Bass", regions: ["Song - Bass_1"])]))
        XCTAssertFalse(StemSet.isAlreadyIn(file: "Song - Bass.wav", track: "Bass", rows: [(name: "Bass", regions: [])]))
        XCTAssertFalse(StemSet.isAlreadyIn(file: "", track: "", rows: project))
    }

    func testUnnumberedFilesFollowFinderOrder() {
        XCTAssertEqual(StemSet.ordered(["drums 10.wav", "drums 2.wav", "Bass.wav"]), ["Bass.wav", "drums 2.wav", "drums 10.wav"])
    }

    func testAudioFilesOnly() {
        XCTAssertTrue(StemSet.isAudio("Drums.WAV"))
        XCTAssertTrue(StemSet.isAudio("folder/Bass.flac"))
        XCTAssertFalse(StemSet.isAudio("notes.txt"))
        XCTAssertFalse(StemSet.isAudio("._Drums.wav"))
        XCTAssertFalse(StemSet.isAudio("Drums"))
    }

    func testPanelReachableFolders() {
        let home = "/home/someone"
        XCTAssertTrue(StemSet.panelReachable("/home/someone/Music/Stems", home: home))
        XCTAssertTrue(StemSet.panelReachable("/Volumes/Disk/Stems", home: home))
        XCTAssertFalse(StemSet.panelReachable("/home/someone/Library/Caches/x", home: home))
        XCTAssertFalse(StemSet.panelReachable("/home/someone/.hidden/x", home: home))
        XCTAssertFalse(StemSet.panelReachable("/private/tmp/x", home: home))
    }

    // MARK: - Tempo

    func testTempoWrittenInAName() {
        XCTAssertEqual(StemSet.bpm(inName: "My Song Stems (122.99999999999999BPM)"), 123)
        XCTAssertEqual(StemSet.bpm(inName: "My Song 98,5 bpm"), 98.5)
        XCTAssertEqual(StemSet.bpm(inName: "Take_128BPM_final"), 128)
        XCTAssertNil(StemSet.bpm(inName: "Stems 2026"))
        XCTAssertNil(StemSet.bpm(inName: "999 BPM"))
    }

    func testGridFromBeatsKeepsDecimals() {
        // 300 temps à 123,63 BPM, premier temps fort à 30 ms, avec un petit flottement de mesure.
        let step: Double = 60 / 123.63
        var beats: [(time: Double, position: Int)] = []
        for i in 0..<300 {
            let wobble: Double = i % 2 == 0 ? 0.002 : -0.002
            beats.append((time: 0.030 + step * Double(i) + wobble, position: i % 4 + 1))
        }
        let grid = StemSet.grid(beats: beats)
        XCTAssertNotNil(grid)
        XCTAssertEqual(grid?.bpm ?? 0, 123.63, accuracy: 0.002)
        XCTAssertEqual(grid?.firstDownbeat ?? -1, 0.030, accuracy: 0.003)
        XCTAssertLessThan(grid?.maxOffMs ?? 99, 3)
        XCTAssertEqual(grid?.beats, 300)
        // Trop peu de temps, ou des temps absurdes : pas de grille (et surtout pas d'arrêt du programme).
        XCTAssertNil(StemSet.grid(beats: Array(beats.prefix(7))))
        var absurd: [(time: Double, position: Int)] = [], flat: [(time: Double, position: Int)] = []
        for i in 0..<20 { absurd.append((time: Double(i) * 1e300, position: 1)); flat.append((time: 1.0, position: 1)) }
        XCTAssertNil(StemSet.grid(beats: absurd))
        XCTAssertNil(StemSet.grid(beats: flat))
    }

    func testGridFindsALateFirstDownbeat() {
        // Deux temps de levée, puis le premier temps fort.
        var beats: [(time: Double, position: Int)] = []
        for i in 0..<40 { beats.append((time: 0.5 * Double(i), position: (i + 2) % 4 + 1)) }
        XCTAssertEqual(StemSet.grid(beats: beats)?.firstDownbeat ?? -1, 1.0, accuracy: 0.001)
    }

    func testTempoDigitsForTheTempoList() {
        XCTAssertEqual(Nucleus.tempoDigits(123.63).whole, 123)
        XCTAssertEqual(Nucleus.tempoDigits(123.63).decimals, [6, 3, 0, 0])
        XCTAssertEqual(Nucleus.tempoDigits(98.0625).decimals, [0, 6, 2, 5])
        XCTAssertEqual(Nucleus.tempoDigits(124).decimals, [0, 0, 0, 0])
        XCTAssertEqual(Nucleus.tempoDigits(141.9999).whole, 141)
        XCTAssertEqual(Nucleus.tempoDigits(141.9999).decimals, [9, 9, 9, 9])
        XCTAssertEqual(Nucleus.tempoText(123), "123")
        XCTAssertEqual(Nucleus.tempoText(123.63), "123.63")
        XCTAssertEqual(Nucleus.tempoText(98.0625), "98.0625")
    }

    // MARK: - Carte de tempo

    /// Des temps réguliers : `bars` mesures de quatre temps, le premier temps fort à `lead` secondes, une durée par mesure.
    private func beatList(lead: Double, barSeconds: [Double], pickupBeats: Int = 0) -> [(time: Double, position: Int)] {
        var out: [(time: Double, position: Int)] = []
        if pickupBeats > 0, let first = barSeconds.first {
            for i in 0..<pickupBeats { out.append((time: lead - Double(pickupBeats - i) * first / 4, position: 4 - pickupBeats + i + 1)) }
        }
        var t = lead
        for length in barSeconds {
            for beat in 0..<4 { out.append((time: t + Double(beat) * length / 4, position: beat + 1)) }
            t += length
        }
        return out
    }

    func testSteadySongOnTheDownbeatNeedsOneTempo() {
        let map = StemSet.tempoMap(beats: beatList(lead: 0, barSeconds: Array(repeating: 2.0, count: 40)), beatsPerBar: 4)
        XCTAssertEqual(map?.events, [StemSet.TempoEvent(bar: 1, bpm: 120)])
        XCTAssertEqual(map?.maxOffMs ?? 99, 0, accuracy: 0.1)
        XCTAssertEqual(map?.firstDownbeatBar, 1)
        XCTAssertEqual(map?.leadIn, 0)
    }

    func testAFewMillisecondsBeforeTheFirstDownbeatGoIntoBarOne() {
        // 30 ms avant le premier temps fort : la mesure 1 dure 2,03 s, puis tout est à 120.
        let map = StemSet.tempoMap(beats: beatList(lead: 0.03, barSeconds: Array(repeating: 2.0, count: 40)), beatsPerBar: 4)
        XCTAssertEqual(map?.events.map(\.bar), [1, 2])
        XCTAssertEqual(map?.events.first?.bpm ?? 0, 240 / 2.03, accuracy: 0.0001)
        XCTAssertEqual(map?.events.last?.bpm, 120)
        XCTAssertEqual(map?.firstDownbeatBar, 1)
        XCTAssertEqual(map?.lines[1] ?? 0, 2.03, accuracy: 0.0001)
        XCTAssertLessThan(map?.maxOffMs ?? 99, 0.1)
    }

    func testAPickUpGetsItsOwnShortBar() {
        // Trois temps de levée (1,5 s) : la mesure 1 de Logic est la levée, la chanson commence à la mesure 2.
        let map = StemSet.tempoMap(beats: beatList(lead: 1.5, barSeconds: Array(repeating: 2.0, count: 20), pickupBeats: 3), beatsPerBar: 4)
        XCTAssertEqual(map?.firstDownbeatBar, 2)
        XCTAssertEqual(map?.events.map(\.bar), [1, 2])
        XCTAssertEqual(map?.events.first?.bpm, 160)
        XCTAssertEqual(map?.events.last?.bpm, 120)
        XCTAssertEqual(map?.bar(at: 1.5) ?? 0, 2, accuracy: 0.0001)
    }

    func testALongSilenceIsFilledWithWholeBars() {
        // 5,03 s avant le premier temps fort : deux mesures entières au tempo de la chanson, et un reste de 1,03 s devant.
        let map = StemSet.tempoMap(beats: beatList(lead: 5.03, barSeconds: Array(repeating: 2.0, count: 20)), beatsPerBar: 4)
        XCTAssertEqual(map?.firstDownbeatBar, 4)
        XCTAssertEqual(map?.events.map(\.bar), [1, 2])
        XCTAssertEqual(map?.events.first?.bpm ?? 0, 240 / 1.03, accuracy: 0.0001)
        XCTAssertEqual(map?.bar(at: 5.03) ?? 0, 4, accuracy: 0.0001)
    }

    func testATempoThatMovesIsFollowedWithinTheTolerance() {
        // Une chanson qui accélère peu à peu, de 120 à 123,7 en 90 mesures, avec 3 ms de flottement de mesure.
        var lengths: [Double] = []
        for k in 0..<90 { lengths.append(2.0 - 0.0006 * Double(k) + (k % 2 == 0 ? 0.003 : -0.003)) }
        let beats = beatList(lead: 0.21, barSeconds: lengths)
        let map = StemSet.tempoMap(beats: beats, beatsPerBar: 4)
        XCTAssertNotNil(map)
        XCTAssertLessThanOrEqual(map?.maxOffMs ?? 99, 10.1)
        XCTAssertGreaterThan(map?.events.count ?? 0, 3)
        XCTAssertLessThanOrEqual(map?.events.count ?? 99, 48)
        // Avec un seul tempo, la même chanson sort de la grille de plusieurs centaines de millisecondes.
        XCTAssertGreaterThan(StemSet.grid(beats: beats)?.maxOffMs ?? 0, 100)
        // Chaque temps fort mesuré tombe, à la tolérance près, sur une barre de mesure de la carte.
        var t = 0.21
        for (k, length) in lengths.enumerated() where k > 0 {
            t += lengths[k - 1]
            _ = length
            let bar = map?.bar(at: t) ?? 0
            XCTAssertEqual(bar, bar.rounded(), accuracy: 0.012, "downbeat \(k)")
        }
        // Les événements sont à des mesures croissantes, dans les bornes de Logic.
        let bars = map?.events.map(\.bar) ?? []
        XCTAssertEqual(bars, bars.sorted())
        XCTAssertEqual(Set(bars).count, bars.count)
        XCTAssertTrue(map?.events.allSatisfy { (5...990).contains($0.bpm) } ?? false)
    }

    func testTooManyEventsLoosenTheTolerance() {
        // Une mesure sur deux très différente : dix millisecondes ne tiennent pas en quatre événements.
        var lengths: [Double] = []
        for k in 0..<40 { lengths.append(k % 2 == 0 ? 2.0 : 2.08) }
        let strict = StemSet.tempoMap(beats: beatList(lead: 0, barSeconds: lengths), beatsPerBar: 4, maxEvents: 48)
        XCTAssertEqual(strict?.toleranceMs, 10)
        let loose = StemSet.tempoMap(beats: beatList(lead: 0, barSeconds: lengths), beatsPerBar: 4, maxEvents: 4)
        XCTAssertNotNil(loose)
        XCTAssertGreaterThan(loose?.toleranceMs ?? 0, 10)
        XCTAssertLessThanOrEqual(loose?.events.count ?? 99, 4)
    }

    func testTempoMapRefusesWhatItCannotRead() {
        let good = beatList(lead: 0, barSeconds: Array(repeating: 2.0, count: 10))
        XCTAssertNil(StemSet.tempoMap(beats: Array(good.prefix(7)), beatsPerBar: 4))
        XCTAssertNil(StemSet.tempoMap(beats: good.reversed(), beatsPerBar: 4))
        XCTAssertNil(StemSet.tempoMap(beats: good, beatsPerBar: 0))
        XCTAssertNil(StemSet.tempoMap(beats: good, beatsPerBar: 4, atBar: 9995))
        var broken = good
        broken[5] = (time: .nan, position: 2)
        XCTAssertNil(StemSet.tempoMap(beats: broken, beatsPerBar: 4))
        // Des temps sans position : un temps sur quatre est pris pour le temps fort.
        var plain: [(time: Double, position: Int)] = []
        for beat in good { plain.append((time: beat.time, position: 0)) }
        XCTAssertEqual(StemSet.tempoMap(beats: plain, beatsPerBar: 4)?.events, [StemSet.TempoEvent(bar: 1, bpm: 120)])
        // Un tempo hors des bornes de Logic.
        XCTAssertNil(StemSet.tempoMap(beats: beatList(lead: 0, barSeconds: Array(repeating: 60.0, count: 10)), beatsPerBar: 4))
    }

    func testSectionsFollowTheTempoMap() {
        var lengths: [Double] = []
        for k in 0..<60 { lengths.append(k < 30 ? 2.0 : 1.9) }
        let map = StemSet.tempoMap(beats: beatList(lead: 0.2, barSeconds: lengths), beatsPerBar: 4)!
        // La section B commence au 31e temps fort : 0,2 + 30 × 2,0 = 60,2 s. La C, huit mesures plus loin, à 75,4 s.
        let markers = StemSet.markers(sections: [(0, "A"), (60.25, "B"), (75.4, "C"), (1e9, "far"), (-1, "before")], map: map)
        XCTAssertEqual(markers.map(\.bar), [1, 31, 39])
        XCTAssertEqual(markers.map(\.name), ["A", "B", "C"])
        XCTAssertEqual(markers[1].offBeats, 0.11, accuracy: 0.02)
    }


    func testSectionsBecomeBars() {
        // Sections d'une vraie analyse (06/12/2026), tempo 123,6 : relu dans Logic aux mesures 1, 9, 17, 34, 42, 48.
        let sections: [(start: Double, name: String)] = [(0, "A"), (16.24, "B"), (31.32, "C"), (63.12, "D"), (79.68, "D"), (92, "D")]
        let markers = StemSet.markers(sections: sections, bpm: 123.6, beatsPerBar: 4, atBar: 1)
        XCTAssertEqual(markers.map(\.bar), [1, 9, 17, 34, 42, 48])
        XCTAssertEqual(markers.map(\.name), ["A", "B", "C", "D", "D", "D"])
        XCTAssertEqual(markers[0].offBeats, 0)
        // Le fichier posé à la mesure 5 décale tout de quatre mesures.
        XCTAssertEqual(StemSet.markers(sections: sections, bpm: 123.6, beatsPerBar: 4, atBar: 5).map(\.bar), [5, 13, 21, 38, 46, 52])
    }

    func testMarkersIgnoreNonsense() {
        let odd: [(start: Double, name: String)] = [(-3, "before"), (0, "A"), (0.1, "same bar"), (1e12, "far"), (.infinity, "never")]
        XCTAssertEqual(StemSet.markers(sections: odd, bpm: 120, beatsPerBar: 4, atBar: 1).map(\.name), ["A"])
        XCTAssertEqual(StemSet.markers(sections: [(10, "x")], bpm: 0, beatsPerBar: 4, atBar: 1), [])
        // Au-delà de la mesure 9999, Logic n'a plus de place.
        XCTAssertEqual(StemSet.markers(sections: [(80_000, "late")], bpm: 300, beatsPerBar: 1, atBar: 1), [])
    }

    func testRegionBoundsReadWholeAndFractionalBars() {
        let whole = Nucleus.regionBounds(help: "Region starts at 1 bar  and ends at 9 bars , MIDI region. An editable object…")
        XCTAssertEqual(whole?.start, 1)
        XCTAssertEqual(whole?.end, 9)
        XCTAssertEqual(whole?.whole, true)
        // Texte lu sur Logic 13 pour un fichier audio importé (06/12/2026).
        let audio = Nucleus.regionBounds(help: "Region starts at 1 bar  and ends at 66 bars 2 beats 2 divisions 13 ticks , Audio region. An editable object…")
        XCTAssertEqual(audio?.start, 1)
        XCTAssertEqual(audio?.end ?? 0, 66.3156, accuracy: 0.0005)
        XCTAssertEqual(audio?.whole, false)
        XCTAssertNil(Nucleus.regionBounds(help: "Audio region."))
    }

    // MARK: - Paramètres

    func testNumbersFromTheCallerAreNeverInfinite() {
        XCTAssertEqual(Nucleus.number(.string("123,63")), 123.63)
        XCTAssertEqual(Nucleus.number(.int(4)), 4)
        XCTAssertNil(Nucleus.number(.string("nan")))
        XCTAssertNil(Nucleus.number(.string("inf")))
        XCTAssertNil(Nucleus.number(.double(.infinity)))
        XCTAssertNil(Nucleus.wholeNumber(.double(1e30)))
        XCTAssertEqual(Nucleus.wholeNumber(.string("4")), 4)
    }

    func testAnalysisGivenAsTextIsRead() {
        XCTAssertEqual(Nucleus.objectParam(.string("{\"bpm\": 123.6, \"key\": \"Db minor\"}"))?["key"]?.stringValue, "Db minor")
        XCTAssertNil(Nucleus.objectParam(.string("not json")))
        XCTAssertEqual(Nucleus.arrayParam(.string("[1, 2]"))?.count, 2)
    }

    // MARK: - Plan (sans Logic)

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nucleus-stems-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testPlanFromAFolder() throws {
        let dir = try scratch()
        for name in ["1 Drums.wav", "0 Vocals.wav", "notes.txt", ".hidden.wav"] { try Data([1, 2, 3]).write(to: dir.appendingPathComponent(name)) }
        let (plan, failure) = Nucleus.stemPlan(params: ["path": .string(dir.path)])
        XCTAssertNil(failure)
        XCTAssertEqual(plan?.files.map { ($0 as NSString).lastPathComponent }, ["0 Vocals.wav", "1 Drums.wav"])
        XCTAssertEqual(plan?.tracks, ["Vocals", "Drums"])
    }

    func testPlanRefusals() throws {
        let dir = try scratch()
        func code(_ params: [String: Value]) -> String { Nucleus.outcome(of: Nucleus.stemPlan(params: params).failure ?? Nucleus.ok([:])).error }
        XCTAssertEqual(code(["path": .string(dir.path)]), "no_stems_found")
        XCTAssertEqual(code(["path": .string(dir.path + "/absent")]), "file_not_found")
        XCTAssertEqual(code([:]), "invalid_params")
        try Data([1]).write(to: dir.appendingPathComponent("one.wav"))
        XCTAssertEqual(code(["path": .string(dir.path + "/one.wav")]), "invalid_params")
        XCTAssertEqual(code(["paths": .array([.string(dir.path + "/one.wav"), .string(dir.path + "/absent.wav")])]), "file_not_found")
        for i in 0..<40 { try Data([1]).write(to: dir.appendingPathComponent("s\(i).wav")) }
        XCTAssertEqual(code(["path": .string(dir.path)]), "too_many_files")
    }

    // MARK: - Zip

    private func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    private func le32(_ v: UInt64) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt64($0))) & 0xFF) } }
    private func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8((v >> (8 * UInt64($0))) & 0xFF) } }

    private func crc(_ bytes: [UInt8]) -> UInt64 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            c ^= UInt32(b)
            for _ in 0..<8 { c = (c & 1) == 1 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1 }
        }
        return UInt64(c ^ 0xFFFF_FFFF)
    }

    /// Une archive zip64 minuscule, bâtie comme celles d'un service qui écrit ses zips au fil de l'eau : tailles à 0xFFFFFFFF dans
    /// la table, vraies valeurs dans le champ zip64, enregistrement zip64 et localisateur avant la fin. Fichiers non compressés.
    private func zip64(_ files: [(name: String, bytes: [UInt8])], announcedSize: UInt64? = nil, recordOffset: UInt64? = nil) -> Data {
        var out: [UInt8] = []
        var central: [UInt8] = []
        let unknown: UInt64 = 0xFFFF_FFFF
        for file in files {
            let offset = UInt64(out.count)
            let name = Array(file.name.utf8)
            let sum = crc(file.bytes)
            // En-tête local : signature, version 45, drapeaux 0x0808, méthode 0, heure, date, CRC et tailles laissés au descripteur.
            out += [0x50, 0x4B, 0x03, 0x04]
            for field in [le16(45), le16(0x0808), le16(0), le16(0), le16(0), le32(0), le32(unknown), le32(unknown), le16(name.count), le16(0)] { out += field }
            out += name
            out += file.bytes
            var extra: [UInt8] = []
            for field in [le16(1), le16(24), le64(announcedSize ?? UInt64(file.bytes.count)), le64(UInt64(file.bytes.count)), le64(offset)] { extra += field }
            central += [0x50, 0x4B, 0x01, 0x02]
            for field in [le16(45), le16(45), le16(0x0808), le16(0), le16(0), le16(0), le32(sum), le32(unknown), le32(unknown)] { central += field }
            for field in [le16(name.count), le16(extra.count), le16(0), le16(0), le16(0), le32(0), le32(unknown)] { central += field }
            central += name
            central += extra
        }
        let directoryOffset = UInt64(out.count)
        out += central
        let record = UInt64(out.count)
        let count = UInt64(files.count)
        out += [0x50, 0x4B, 0x06, 0x06]
        for field in [le64(44), le16(45), le16(45), le32(0), le32(0), le64(count), le64(count), le64(UInt64(central.count)), le64(directoryOffset)] { out += field }
        out += [0x50, 0x4B, 0x06, 0x07]
        for field in [le32(0), le64(recordOffset ?? record), le32(1)] { out += field }
        out += [0x50, 0x4B, 0x05, 0x06]
        for field in [le16(0xFFFF), le16(0xFFFF), le16(0xFFFF), le16(0xFFFF), le32(unknown), le32(unknown), le16(0)] { out += field }
        return Data(out)
    }

    func testZip64ArchiveIsListedAndExtracted() throws {
        let dir = try scratch()
        let archive = dir.appendingPathComponent("Song Stems (123BPM).zip")
        let drums = (0..<5000).map { UInt8($0 % 251) }, bass: [UInt8] = [9, 8, 7]
        try zip64([("0 Drums.wav", drums), ("1 Bass.wav", bass)]).write(to: archive)
        let entries = try StemZip.entries(of: archive)
        XCTAssertEqual(entries.map(\.name), ["0 Drums.wav", "1 Bass.wav"])
        XCTAssertEqual(entries.map(\.size), [5000, 3])
        let out = dir.appendingPathComponent("drums.wav")
        try StemZip.extract(entries[0], from: archive, to: out)
        XCTAssertEqual([UInt8](try Data(contentsOf: out)), drums)
        // Rien n'est écrasé, et aucun fichier provisoire ne traîne.
        XCTAssertThrowsError(try StemZip.extract(entries[0], from: archive, to: out)) { XCTAssertEqual(($0 as? StemZip.Failure)?.code, "file_exists") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".part") }, [])
        // Le plan de la commande lit le zip, range les stems et propose le dossier voisin.
        let (plan, failure) = Nucleus.stemPlan(params: ["path": .string(archive.path)])
        XCTAssertNil(failure)
        XCTAssertEqual(plan?.tracks, ["Drums", "Bass"])
        XCTAssertEqual(plan?.folder, dir.appendingPathComponent("Song Stems (123BPM)").path)
        XCTAssertEqual(StemSet.bpm(inName: plan?.sourceName ?? ""), 123)
    }

    func testDeflatedArchiveMadeByTheSystemIsExtracted() throws {
        let dir = try scratch()
        let text = Data(String(repeating: "kick snare hat ", count: 4000).utf8)
        try text.write(to: dir.appendingPathComponent("loop.wav"))
        let archive = dir.appendingPathComponent("made.zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-j", "-q", archive.path, dir.appendingPathComponent("loop.wav").path]
        try zip.run()
        zip.waitUntilExit()
        try XCTSkipIf(zip.terminationStatus != 0, "/usr/bin/zip is not available here")
        let entries = try StemZip.entries(of: archive)
        XCTAssertEqual(entries.first?.method, 8)
        let out = dir.appendingPathComponent("out.wav")
        try StemZip.extract(entries[0], from: archive, to: out)
        XCTAssertEqual(try Data(contentsOf: out), text)
    }

    func testDamagedOrHostileArchivesAreRefusedWithoutCrashing() throws {
        let dir = try scratch()
        func code(_ data: Data) -> String? {
            let url = dir.appendingPathComponent(UUID().uuidString + ".zip")
            try? data.write(to: url)
            do { _ = try StemZip.entries(of: url); return nil } catch { return (error as? StemZip.Failure)?.code }
        }
        XCTAssertEqual(code(Data([1, 2, 3])), "not_a_zip")
        XCTAssertEqual(code(Data(repeating: 0, count: 4000)), "not_a_zip")
        // Une taille annoncée de 16 millions de téraoctets : refusée, et la somme des tailles ne peut plus déborder.
        XCTAssertEqual(code(zip64([("a.wav", [1, 2, 3])], announcedSize: UInt64.max - 5)), "zip_entry_too_large")
        // Un localisateur qui désigne un endroit hors du fichier.
        XCTAssertEqual(code(zip64([("a.wav", [1, 2, 3])], recordOffset: UInt64.max - 10)), "zip_damaged")
        // Une archive coupée au milieu.
        let whole = zip64([("a.wav", (0..<200).map { UInt8($0) })])
        XCTAssertNotNil(code(whole.prefix(whole.count - 30)))
        // Un contenu qui ne correspond plus à sa somme de contrôle n'est pas gardé.
        var broken = [UInt8](whole)
        broken[40] ^= 0xFF
        let url = dir.appendingPathComponent("broken.zip")
        try Data(broken).write(to: url)
        let entries = try StemZip.entries(of: url)
        let out = dir.appendingPathComponent("broken.wav")
        XCTAssertThrowsError(try StemZip.extract(entries[0], from: url, to: out)) { XCTAssertEqual(($0 as? StemZip.Failure)?.code, "zip_damaged") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
    }

    // MARK: - Opérations

    func testEveryCommandDeclaresItsOperations() {
        let names = Set(Nucleus.registry.map(\.name))
        XCTAssertEqual(Set(Nucleus.operations.keys), names, "a command without operations, or operations without a command")
        for (command, list) in Nucleus.operations {
            XCTAssertFalse(list.isEmpty, command)
            XCTAssertEqual(Set(list).count, list.count, "\(command) lists an operation twice")
        }
        XCTAssertEqual(Nucleus.operationCount, Nucleus.operations.values.reduce(0) { $0 + $1.count })
        // « read » ne désigne que la lecture du réglage que la même commande écrit : elle n'est donc jamais seule.
        for (command, list) in Nucleus.operations where list.contains("read") { XCTAssertGreaterThan(list.count, 1, command) }
        XCTAssertEqual(Nucleus.operationCountOncePerControl, Nucleus.operationCount - Nucleus.operations.values.filter { $0.contains("read") }.count)
        XCTAssertLessThan(Nucleus.operationCountOncePerControl, Nucleus.operationCount)
    }

    func testACommandThatReadsAndWritesDeclaresBoth() {
        // Une commande dont l'écriture dépend de paramètres (sans eux elle lit) fait au moins deux choses : lire, et écrire.
        for spec in Nucleus.registry {
            guard case .whenGiven = spec.confirmation else { continue }
            XCTAssertGreaterThan(Nucleus.operations[spec.name]?.count ?? 0, 1, "\(spec.name) reads without its write parameters, so it has at least two operations")
        }
    }

    func testTheInventoryFigureHoldsForTheShippedFile() throws {
        // `find` annonce « over 10,000 » : vrai pour le fichier livré, et aucun nombre exact n'est recopié dans la notice
        // (l'inventaire installé peut différer de celui du dépôt : le nombre exact est donné par la réponse, inventory_entries).
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/menus-index.json")
        let rows = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        XCTAssertGreaterThan(rows.count, 10_000)
        let summary = try XCTUnwrap(Nucleus.commandsByName["find"]?.summary)
        XCTAssertTrue(summary.contains("over 10,000"), summary)
        let exact = try NSRegularExpression(pattern: #"\d{1,3},\d{3}"#)
        let figures = exact.matches(in: summary, range: NSRange(summary.startIndex..., in: summary)).compactMap { Range($0.range, in: summary).map { String(summary[$0]) } }
        XCTAssertEqual(figures, ["10,000"], "an exact inventory figure written by hand in the summary of find")
        // Les lieux du fichier livré sont en anglais : la barre de menus et les raccourcis s'y comptent.
        XCTAssertGreaterThan(rows.filter { (($0["place"] as? String) ?? "").hasPrefix("Logic Pro menu bar") }.count, 400)
        XCTAssertGreaterThan(rows.filter { (($0["place"] as? String) ?? "").hasPrefix("Key Commands") }.count, 1500)
    }

    func testOperationsCoverEveryActionTheUsageNames() throws {
        // Chaque valeur que la notice donne à `action` est une opération déclarée : la liste ne peut ni en oublier ni en inventer.
        let rx = try NSRegularExpression(pattern: #"action\??:\s*((?:'[a-z_]+'(?:\s*\|\s*)?)+)"#)
        let word = try NSRegularExpression(pattern: "'([a-z_]+)'")
        var checked = 0
        for spec in Nucleus.registry {
            let usage = spec.usage
            var named = Set<String>()
            for m in rx.matches(in: usage, range: NSRange(usage.startIndex..., in: usage)) {
                guard let r = Range(m.range(at: 1), in: usage) else { continue }
                let part = String(usage[r])
                for w in word.matches(in: part, range: NSRange(part.startIndex..., in: part)) {
                    if let wr = Range(w.range(at: 1), in: part) { named.insert(String(part[wr])) }
                }
            }
            guard !named.isEmpty else { continue }
            let declared = Set(Nucleus.operations[spec.name] ?? [])
            // Une lecture nommée par l'action (list, plan, read) est déclarée sous son nom ou comptée avec l'écriture.
            let missing = named.subtracting(declared).subtracting(["list", "plan", "read"])
            XCTAssertTrue(missing.isEmpty, "\(spec.name): the usage names \(missing.sorted()) that the operations do not list")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 8)
    }

    func testHelpGivesTheOperationCountAndTheReadmeSaysTheSame() throws {
        let help = Nucleus.outcome(of: Nucleus.helpCommand(params: [:])).object
        XCTAssertEqual((help["operations"] as? NSNumber)?.intValue, Nucleus.operationCount)
        let listed = Nucleus.outcome(of: Nucleus.helpCommand(params: ["topic": .string("operations")])).object
        XCTAssertEqual((listed["count"] as? NSNumber)?.intValue, Nucleus.operationCount)
        XCTAssertEqual(((listed["domains"] as? [[String: Any]]) ?? []).reduce(0) { $0 + (($1["operations"] as? NSNumber)?.intValue ?? 0) }, Nucleus.operationCount)
        XCTAssertEqual((listed["count_once_per_control"] as? NSNumber)?.intValue, Nucleus.operationCountOncePerControl)
        // Les chiffres du README ne sont pas écrits à la main : ils doivent être ceux du code.
        let readme = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("README.md")
        let text = try String(contentsOf: readme, encoding: .utf8)
        XCTAssertTrue(text.contains("\(Nucleus.registry.count) commands"), "README: the number of commands is not \(Nucleus.registry.count)")
        XCTAssertTrue(text.contains("\(Nucleus.operationCount) operations"), "README: the number of operations is not \(Nucleus.operationCount)")
    }

    // MARK: - Registre

    func testImportStemsIsRegisteredAndExplainsItsParameters() {
        let spec = Nucleus.commandsByName["import_stems"]
        XCTAssertNotNil(spec)
        XCTAssertEqual(spec?.domain, .files)
        XCTAssertEqual(spec?.changes, true)
        for word in ["path", "paths", "into", "bar", "bpm", "tempo", "analysis", "beats", "sections", "markers", "time_signature", "key", "dry_run", "max_seconds"] {
            XCTAssertTrue(Nucleus.unknownParams([word: .bool(true)], usage: spec?.usage ?? "").isEmpty, "\(word) is not named in the usage")
        }
        XCTAssertEqual(Nucleus.suggestions(for: "suno").first, "import_stems")
    }
}
