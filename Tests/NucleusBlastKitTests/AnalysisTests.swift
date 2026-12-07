import AVFoundation
import MCP
import XCTest
@testable import NucleusBlastKit

/// Mesures audio, recettes et ressources : sans Logic Pro.
final class AnalysisTests: XCTestCase {
    let rate = 48000.0

    func sine(_ hz: Double, peak: Double, seconds: Double) -> [Float] {
        (0..<Int(seconds * rate)).map { Float(peak * sin(2 * .pi * hz * Double($0) / rate)) }
    }

    /// Un générateur fixe, pour que le bruit soit le même à chaque essai.
    struct Seeded { var state: UInt64; mutating func next() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) * 2 - 1 } }

    func testLevelsAndLoudnessOfAKnownSine() {
        let a = pow(10, -6.0 / 20)
        let tone = sine(1000, peak: a, seconds: 3)
        let levels = AudioMeasure.levels([tone, tone], sampleRate: rate)
        XCTAssertEqual(levels.peakDb[0], -6, accuracy: 0.05)
        XCTAssertEqual(levels.rmsDb[0], -9.01, accuracy: 0.05)
        XCTAssertEqual(levels.lufs ?? 0, -6, accuracy: 0.2)    // 1 kHz : la pondération K y est presque neutre
        XCTAssertEqual(levels.clippedSamples, 0)
        XCTAssertEqual(levels.silentStartSeconds, 0, accuracy: 0.001)
    }

    func testSilenceHasNoLoudnessAndIsAllSilent() {
        let quiet = [Float](repeating: 0, count: Int(rate))
        let levels = AudioMeasure.levels([quiet], sampleRate: rate)
        XCTAssertNil(levels.lufs)
        XCTAssertTrue(levels.peakDb[0].isInfinite)
        XCTAssertEqual(AudioMeasure.silenceRatio([quiet], sampleRate: rate, belowDb: -60), 1)
    }

    func testClippingAndSilentEdgesAreCounted() {
        var signal = [Float](repeating: 0, count: Int(rate))           // 1 s de silence
        signal += sine(220, peak: 1.6, seconds: 1).map { max(-1, min(1, $0)) }
        signal += [Float](repeating: 0, count: Int(rate / 2))          // 0,5 s de silence
        let levels = AudioMeasure.levels([signal], sampleRate: rate)
        XCTAssertGreaterThan(levels.clippedSamples, 1000)
        XCTAssertEqual(levels.silentStartSeconds, 1, accuracy: 0.01)
        XCTAssertEqual(levels.silentEndSeconds, 0.5, accuracy: 0.01)
    }

    func testAResonanceIsFoundInNoise() {
        var random = Seeded(state: 7)
        var previous = 0.0
        let signal: [Float] = (0..<Int(rate * 4)).map { n in
            previous = 0.97 * previous + 0.03 * random.next()
            return Float(2.4 * previous + 0.05 * sin(2 * .pi * 3000 * Double(n) / rate))
        }
        let spectrum = AudioMeasure.averageSpectrum([signal])
        XCTAssertFalse(spectrum.isEmpty)
        let found = AudioMeasure.resonances(spectrum, sampleRate: rate)
        XCTAssertTrue(found.contains { abs($0.frequency - 3000) < 20 }, "résonances : \(found)")
        let bands = AudioMeasure.bands(spectrum, sampleRate: rate)
        XCTAssertEqual(bands.count, 7)
        XCTAssertLessThan(AudioMeasure.centroid(spectrum, sampleRate: rate), 3000)
    }

    /// Écrit un fichier WAV mono de 16 bits ; il n'est complet qu'une fois l'écrivain libéré, d'où la fonction à part.
    func writeWav(_ samples: [Float], to url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                                                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16])
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for i in 0..<samples.count { buffer.floatChannelData![0][i] = samples[i] }
        try file.write(from: buffer)
    }

    func testAudioAnalyzeComparesAFileWithAReference() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nucleus-compare-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Le même bruit deux fois : brut (brillant) et filtré (sombre, et plus faible).
        var random = Seeded(state: 11)
        let white: [Float] = (0..<Int(rate * 3)).map { _ in Float(0.25 * random.next()) }
        var previous = 0.0
        let dark: [Float] = white.map { x in previous = 0.9 * previous + 0.1 * Double(x); return Float(previous) }
        let bright = folder.appendingPathComponent("bright.wav"), dull = folder.appendingPathComponent("dull.wav")
        try writeWav(white, to: bright)
        try writeWav(dark, to: dull)

        func decoded(_ r: CallTool.Result) -> [String: Any] {
            guard case .text(let t, _, _)? = r.content.first else { return [:] }
            return (try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any]) ?? [:]
        }
        func analyze(_ params: [String: Value]) async -> (result: CallTool.Result, object: [String: Any]) {
            let r = await Nucleus.handle(arguments: ["command": .string("audio_analyze"), "params": .object(params)])
            return (r, decoded(r))
        }
        let compared = await analyze(["path": .string(bright.path), "reference": .string(dull.path)])
        XCTAssertNotEqual(compared.result.isError, true)
        let difference = compared.object["difference"] as? [String: Any] ?? [:]
        let rows = difference["bands"] as? [[String: Any]] ?? []
        XCTAssertEqual(rows.count, 7)
        func band(_ prefix: String, in list: [[String: Any]]) -> [String: Any]? { list.first { ($0["band"] as? String ?? "").hasPrefix(prefix) } }
        // Le fichier brut a plus d'aigus et moins de graves que sa version filtrée, et il est plus fort.
        XCTAssertGreaterThan(band("air", in: rows)?["difference_db"] as? Double ?? 0, 2)
        XCTAssertLessThan(band("bass", in: rows)?["difference_db"] as? Double ?? 0, -2)
        XCTAssertGreaterThan(difference["rms_db"] as? Double ?? 0, 3)
        XCTAssertGreaterThan(difference["spectral_centroid_hz"] as? Double ?? 0, 1000)
        XCTAssertEqual((compared.object["reference"] as? [String: Any])?["path"] as? String, Nucleus.canonicalPath(dull.path))
        // Pour aller vers la référence : moins d'aigus, plus de graves, jamais au-delà de 6 dB.
        let moves = compared.object["toward_reference"] as? [[String: Any]] ?? []
        XCTAssertLessThan(band("air", in: moves)?["gain_db"] as? Double ?? 0, 0)
        XCTAssertGreaterThan(band("bass", in: moves)?["gain_db"] as? Double ?? 0, 0)
        XCTAssertTrue(moves.allSatisfy { abs($0["gain_db"] as? Double ?? 99) <= 6 })
        // Dans l'autre sens, les signes s'inversent.
        let reversed = await analyze(["path": .string(dull.path), "reference": .string(bright.path)])
        let back = (reversed.object["difference"] as? [String: Any])?["bands"] as? [[String: Any]] ?? []
        XCTAssertLessThan(band("air", in: back)?["difference_db"] as? Double ?? 0, -2)
        // Un fichier comparé à sa copie : aucune bande à bouger.
        let twin = folder.appendingPathComponent("twin.wav")
        try FileManager.default.copyItem(at: bright, to: twin)
        let same = await analyze(["path": .string(bright.path), "reference": .string(twin.path)])
        XCTAssertEqual((same.object["toward_reference"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((same.object["difference"] as? [String: Any])?["rms_db"] as? Double ?? 9, 0, accuracy: 0.05)
        // Refus : référence absente, référence = le fichier lui-même, référence hors du dossier permis.
        let absent = await analyze(["path": .string(bright.path), "reference": .string(dull.path + ".absent")])
        XCTAssertEqual(absent.object["error"] as? String, "file_not_found")
        let itself = await analyze(["path": .string(bright.path), "reference": .string(bright.path)])
        XCTAssertEqual(itself.object["error"] as? String, "invalid_params")
        let outside = folder.deletingLastPathComponent().appendingPathComponent("nucleus-outside-\(UUID().uuidString).wav")
        try writeWav(dark, to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let refused = await analyze(["path": .string(bright.path), "reference": .string(outside.path), "within": .string(folder.path)])
        XCTAssertEqual(refused.object["error"] as? String, "outside_folder")
    }

    func testAudioAnalyzeReadsAFileAndReportsFailedChecks() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nucleus-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        // Le fichier n'est complet qu'une fois l'écrivain libéré : on l'écrit dans une fonction à part.
        func write() throws {
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
            let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                                                    AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16])
            let tone = sine(1000, peak: pow(10, -6.0 / 20), seconds: 2)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(tone.count))!
            buffer.frameLength = AVAudioFrameCount(tone.count)
            for c in 0..<2 { for i in 0..<tone.count { buffer.floatChannelData![c][i] = tone[i] } }
            try file.write(from: buffer)
        }
        try write()

        func decoded(_ r: CallTool.Result) -> [String: Any] {
            guard case .text(let t, _, _)? = r.content.first else { return [:] }
            return (try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any]) ?? [:]
        }
        let good = await Nucleus.handle(arguments: ["command": .string("audio_analyze"), "params": .object(["path": .string(url.path), "expected_duration_s": .int(2)])])
        XCTAssertNotEqual(good.isError, true)
        XCTAssertEqual(decoded(good)["peak_db"] as? Double ?? 0, -6, accuracy: 0.1)
        XCTAssertEqual(decoded(good)["sample_rate"] as? Int, 48000)
        let bad = await Nucleus.handle(arguments: ["command": .string("audio_analyze"), "params": .object(["path": .string(url.path), "max_peak_db": .int(-10)])])
        XCTAssertEqual(bad.isError, true)
        XCTAssertEqual(decoded(bad)["error"] as? String, "checks_failed")
        let missing = await Nucleus.handle(arguments: ["command": .string("audio_analyze"), "params": .object(["path": .string(url.path + ".absent")])])
        XCTAssertEqual(decoded(missing)["error"] as? String, "file_not_found")
        let outside = await Nucleus.handle(arguments: ["command": .string("audio_analyze"), "params": .object(["path": .string(url.path), "within": .string("/Users/nobody")])])
        XCTAssertEqual(decoded(outside)["error"] as? String, "outside_folder")
    }

    func testRecipesAndResourcesOnlyNameRealCommands() {
        let names = Set(Nucleus.registry.map(\.name))
        for recipe in Nucleus.recipes {
            XCTAssertFalse(recipe.steps.isEmpty, recipe.id)
            for step in recipe.steps { XCTAssertTrue(names.contains(step.command), "\(recipe.id) : \(step.command)") }
        }
        XCTAssertEqual(Set(Nucleus.recipes.map(\.id)).count, Nucleus.recipes.count)
        for resource in Nucleus.resourceSpecs {
            XCTAssertTrue(names.contains(resource.command), resource.uri)
            XTCAssertReadOnly(resource)
        }
        XCTAssertNil(Nucleus.resourceArguments(uri: "logic://nothing"))
        XCTAssertNotNil(Nucleus.resourceArguments(uri: "logic://recipes/bounce_ready"))
        XCTAssertEqual(Nucleus.resourceArguments(uri: "logic://tracks")?["command"]?.stringValue, "tracks")
    }

    /// Une ressource se lit : elle ne doit jamais porter une action d'écriture ni une confirmation.
    func XTCAssertReadOnly(_ resource: Nucleus.ResourceSpec, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(resource.params["confirmed"], resource.uri, file: file, line: line)
        if let action = resource.params["action"]?.stringValue { XCTAssertEqual(action, "plan", resource.uri, file: file, line: line) }
    }

    func testWriteAliasesNeedConfirmation() async {
        func error(_ r: CallTool.Result) -> String? {
            guard case .text(let t, _, _)? = r.content.first else { return nil }
            return (try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any])?["error"] as? String
        }
        for (command, params) in [("mute", ["strip": Value.string("X"), "enabled": .bool(true)]), ("arm", ["track": .int(0), "enabled": .bool(true)]),
                                  ("solo", ["strip": .string("X"), "enabled": .bool(false)]), ("input_monitoring", ["track": .int(0), "enabled": .bool(true)]),
                                  ("sidechain", ["track": .int(0), "slot": .int(0), "source": .string("Bus > Bus 3")])] {
            let r = await Nucleus.handle(arguments: ["command": .string(command), "params": .object(params)])
            XCTAssertEqual(error(r), "confirmation_required", command)
        }
    }

    func testGuardsFromTheSecondReview() {
        // Un pic isolé à 0 dBFS n'est pas un écrêtage ; deux échantillons de suite le sont.
        var lone = sine(1000, peak: 0.5, seconds: 0.5); lone[100] = 1.0
        XCTAssertEqual(AudioMeasure.levels([lone], sampleRate: rate).clippedSamples, 0)
        lone[101] = 1.0
        XCTAssertEqual(AudioMeasure.levels([lone], sampleRate: rate).clippedSamples, 2)
        // Une série harmonique est reconnue comme des notes.
        XCTAssertEqual(AudioMeasure.harmonicMembers([220, 440, 661, 3000]), [0, 1, 2])
        XCTAssertTrue(AudioMeasure.harmonicMembers([300, 1700, 5100]).isEmpty)
        // Plus de deux canaux : pas d'intensité plutôt qu'une fausse.
        let tone = sine(1000, peak: 0.5, seconds: 1)
        XCTAssertNil(AudioMeasure.integratedLoudness([tone, tone, tone], sampleRate: rate))
        // Libellés abrégés : jamais « Bus 1 » pour « Bus 12 ».
        XCTAssertFalse(Nucleus.sameOrAbbreviated("Bus 1", "Bus 12"))
        XCTAssertTrue(Nucleus.sameOrAbbreviated("Stereo Out…", "Stereo Output"))
        XCTAssertTrue(Nucleus.sameOrAbbreviated("bus 3", "Bus 3"))
        // Entiers exacts : jamais de plantage sur 1e20 ou une décimale.
        XCTAssertNil(exactInt(.double(1e20)))
        XCTAssertNil(exactInt(.double(2.5)))
        XCTAssertEqual(exactInt(.double(64)), 64)
        // Notes : décalage et durée bornés (la somme ne déborde plus).
        if case .success = NoteSequenceParser.parse("60,9223372036854775807,1") { XCTFail("an absurd offset must be refused") }
        if case .failure = NoteSequenceParser.parse("60,0,500;64,500,500") { XCTFail("a normal sequence must pass") }
    }

    func testStripOrderAgainstTrackOrder() {
        let tracks = ["Audio 1", "Stems", "Vox", "Audio 2", "Organ", "Organ"]
        XCTAssertTrue(Nucleus.stripsFollowTrackOrder(stripNames: ["Audio 1", "Stems", "Vox", "Audio 2", "Organ", "Organ", "Stereo Out", "Master"], trackNames: tracks))
        XCTAssertFalse(Nucleus.stripsFollowTrackOrder(stripNames: ["Audio 1", "Audio 2", "Organ", "Organ", "Stems", "Vox", "Stereo Out"], trackNames: tracks))
        // Liste de pistes défilée : seule une partie est affichée, d'un seul tenant.
        XCTAssertTrue(Nucleus.stripsFollowTrackOrder(stripNames: ["Audio 1", "Stems", "Vox", "Audio 2", "Organ", "Organ"], trackNames: ["Vox", "Audio 2"]))
    }

    func testNumbersAreWrittenShortAndPluralsAgree() {
        XCTAssertTrue(Nucleus.json(["x": -9.3]).contains("-9.3}"))
        XCTAssertEqual(Nucleus.plural(1, "track"), "1 track")
        XCTAssertEqual(Nucleus.plural(3, "track"), "3 tracks")
        XCTAssertEqual(Nucleus.slug("Classic House Organ"), "classic_house_organ")
    }
}
