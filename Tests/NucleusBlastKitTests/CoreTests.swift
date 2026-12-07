import MCP
import XCTest
@testable import NucleusBlastKit

/// Tests des parties pures : ils tournent sans Logic Pro.
final class ParamsTests: XCTestCase {
    func testStringParamReadsTextNumbersAndFallback() {
        let p: [String: Value] = ["name": .string("Audio 1"), "slot": .int(3), "gain": .double(2.0), "ratio": .double(2.5)]
        XCTAssertEqual(stringParam(p, "name"), "Audio 1")
        XCTAssertEqual(stringParam(p, "missing", "name"), "Audio 1")
        XCTAssertEqual(stringParam(p, "slot"), "3")
        XCTAssertEqual(stringParam(p, "gain"), "2")
        XCTAssertEqual(stringParam(p, "ratio"), "2.5")
        XCTAssertEqual(stringParam(p, "missing"), "")
        XCTAssertEqual(stringParam(p, "missing", default: "list"), "list")
    }

    func testNumbersAcceptTextAndRefuseNonsense() {
        let p: [String: Value] = ["a": .int(7), "b": .double(8.0), "c": .string(" 9 "), "d": .double(1.5), "e": .string("1,5"), "f": .string("abc")]
        XCTAssertEqual(intParamOrNil(p, "a"), 7)
        XCTAssertEqual(intParamOrNil(p, "b"), 8)
        XCTAssertEqual(intParamOrNil(p, "c"), 9)
        XCTAssertNil(intParamOrNil(p, "d"))
        XCTAssertNil(intParamOrNil(p, "f"))
        XCTAssertEqual(doubleParamOrNil(p, "d"), 1.5)
        XCTAssertEqual(doubleParamOrNil(p, "e"), 1.5)
        XCTAssertEqual(doubleParamOrNil(p, "a"), 7)
        XCTAssertNil(doubleParamOrNil(p, "f"))
    }

    func testBooleansAndStrictConfirmation() {
        let p: [String: Value] = ["on": .bool(true), "t": .string("off"), "n": .int(1), "x": .string("maybe"), "confirmed": .string("true")]
        XCTAssertEqual(boolParamOrNil(p, "on"), true)
        XCTAssertEqual(boolParamOrNil(p, "t"), false)
        XCTAssertEqual(boolParamOrNil(p, "n"), true)
        XCTAssertNil(boolParamOrNil(p, "x"))
        // Une confirmation ne s'obtient qu'avec un vrai booléen : le texte "true" n'est pas un accord.
        XCTAssertEqual(strictBoolParam(p, "confirmed"), .invalid)
        XCTAssertEqual(strictBoolParam(["confirmed": .bool(true)], "confirmed"), .value(true))
        XCTAssertEqual(strictBoolParam([:], "confirmed"), .missing)
    }
}

final class MidiFileTests: XCTestCase {
    func testVariableLengthQuantity() {
        XCTAssertEqual(SMFWriter.variableLength(0), [0x00])
        XCTAssertEqual(SMFWriter.variableLength(127), [0x7F])
        XCTAssertEqual(SMFWriter.variableLength(128), [0x81, 0x00])
        XCTAssertEqual(SMFWriter.variableLength(16383), [0xFF, 0x7F])
        XCTAssertEqual(SMFWriter.variableLength(16384), [0x81, 0x80, 0x00])
    }

    func testMillisecondsToTicks() {
        // À 120, une noire dure 500 ms et vaut 480 ticks.
        let t = SMFWriter.msToTicks(offsetMs: 500, durationMs: 250, tempo: 120)
        XCTAssertEqual(t.offsetTicks, 480)
        XCTAssertEqual(t.durationTicks, 240)
        XCTAssertEqual(SMFWriter.msToTicks(offsetMs: 0, durationMs: 0, tempo: 120).durationTicks, 1)
    }

    func testFileLayoutAndNoteOrder() throws {
        let notes = [
            SMFWriter.NoteEvent(pitch: 60, offsetTicks: 0, durationTicks: 480, velocity: 100, channel: 0),
            SMFWriter.NoteEvent(pitch: 64, offsetTicks: 480, durationTicks: 480, velocity: 90, channel: 0),
        ]
        let data = try SMFWriter.generate(events: notes, bar: 1, tempo: 120, timeSignature: (4, 4))
        let bytes = [UInt8](data)
        XCTAssertEqual(Array(bytes[0..<4]), Array("MThd".utf8))
        XCTAssertEqual(Array(bytes[8..<14]), [0, 0, 0, 1, 0x01, 0xE0])   // format 0, une piste, 480 ticks par noire
        XCTAssertEqual(Array(bytes[14..<18]), Array("MTrk".utf8))
        // Tempo 120 = 500 000 microsecondes par noire = 07 A1 20.
        XCTAssertEqual(Array(bytes[22..<29]), [0x00, 0xFF, 0x51, 0x03, 0x07, 0xA1, 0x20])
        XCTAssertEqual(Array(bytes.suffix(4)), [0x00, 0xFF, 0x2F, 0x00])
        // Au tick 480, la fin de la première note (80 3C) passe avant le début de la seconde (90 40).
        let off = bytes.firstRange(of: [0x80, 0x3C, 0x00])!
        let on = bytes.firstRange(of: [0x90, 0x40, 0x5A])!
        XCTAssertLessThan(off.lowerBound, on.lowerBound)
        // La longueur annoncée de la piste est la vraie.
        let declared = Int(bytes[18]) << 24 | Int(bytes[19]) << 16 | Int(bytes[20]) << 8 | Int(bytes[21])
        XCTAssertEqual(declared, bytes.count - 22)
    }

    func testBarOffsetAndRefusals() throws {
        let note = [SMFWriter.NoteEvent(pitch: 60, offsetTicks: 0, durationTicks: 10, velocity: 100, channel: 0)]
        let atBar3 = [UInt8](try SMFWriter.generate(events: note, bar: 3, tempo: 120, timeSignature: (4, 4)))
        // Deux mesures de 4/4 = 3 840 ticks = 9E 00 en longueur variable, juste avant le début de note.
        XCTAssertNotNil(atBar3.firstRange(of: [0x9E, 0x00, 0x90, 0x3C, 0x64]))
        XCTAssertThrowsError(try SMFWriter.generate(events: note, bar: 0, tempo: 120, timeSignature: (4, 4)))
        XCTAssertThrowsError(try SMFWriter.generate(events: note, bar: 1, tempo: 2, timeSignature: (4, 4)))
        XCTAssertThrowsError(try SMFWriter.generate(events: note, bar: 1, tempo: 120, timeSignature: (4, 3)))
    }

    func testTimeSignatureBytesAndLongSequencesAreRefused() throws {
        let note = [SMFWriter.NoteEvent(pitch: 60, offsetTicks: 0, durationTicks: 10, velocity: 100, channel: 0)]
        let sixEight = [UInt8](try SMFWriter.generate(events: note, bar: 2, tempo: 90, timeSignature: (6, 8)))
        // Signature 6/8 : numérateur 6, dénominateur 2^3, 24 horloges, 8 triples croches.
        XCTAssertNotNil(sixEight.firstRange(of: [0x00, 0xFF, 0x58, 0x04, 0x06, 0x03, 24, 8]))
        // Une mesure de 6/8 = 6 croches = 1 440 ticks = 8B 20.
        XCTAssertNotNil(sixEight.firstRange(of: [0x8B, 0x20, 0x90, 0x3C, 0x64]))
        let far = [SMFWriter.NoteEvent(pitch: 60, offsetTicks: 0x0FFF_FFFF, durationTicks: 10, velocity: 100, channel: 0)]
        XCTAssertThrowsError(try SMFWriter.generate(events: far, bar: 1, tempo: 120, timeSignature: (4, 4)))
    }

    func testNotesSeparatedByWindowsLineEnds() throws {
        let parsed = try NoteSequenceParser.parse("60,0,480\r\n64,500,480\r\n").get()
        XCTAssertEqual(parsed.map(\.pitch), [60, 64])
    }

    func testNoteParser() throws {
        let parsed = try NoteSequenceParser.parse("60,0,480; 64,500,480,90 ;67,1000,480,110,9").get()
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0].velocity, 100)
        XCTAssertEqual(parsed[1].velocity, 90)
        XCTAssertEqual(parsed[2].channel, 9)
        for bad in ["128,0,10", "60,-1,10", "60,0,0", "60,0", "60,0,10,0", "60,0,10,100,16", "do,0,10"] {
            if case .success = NoteSequenceParser.parse(bad) { XCTFail("accepté à tort : \(bad)") }
        }
        XCTAssertNotNil(NoteSequenceParser.smfTimingViolation(in: try NoteSequenceParser.parse("60,1800000,10").get()))
        XCTAssertNil(NoteSequenceParser.smfTimingViolation(in: parsed))
    }
}

final class LogicLabelTests: XCTestCase {
    func testTrackLabels() {
        XCTAssertEqual(Logic.trackIndex(fromLabel: "Track 1 “Audio 1”"), 0)
        XCTAssertEqual(Logic.trackIndex(fromLabel: "Track 12 “Bass”, mute"), 11)
        XCTAssertNil(Logic.trackIndex(fromLabel: "Mixer"))
        XCTAssertNil(Logic.trackIndex(fromLabel: "Track “x”"))
        XCTAssertEqual(Logic.trackName(fromLabel: "Track 3 “My Song - nappes (Vocals)”, solo"), "My Song - nappes (Vocals)")
        XCTAssertEqual(Logic.trackName(fromLabel: "Track 4 “Say “hi””"), "Say “hi”")
    }

    func testBarsReadFromRegionHelp() {
        XCTAssertEqual(Logic.bar(inSpan: "9 bars 153 ticks"), 9)
        XCTAssertEqual(Logic.bar(inSpan: "1 bar"), 1)
        XCTAssertEqual(Logic.bar(inSpan: "4 beats 4 divisions 226 ticks"), 1)   // Logic tait la mesure 1
        XCTAssertEqual(Logic.bar(inSpan: "17 bars 2 beats"), 17)
    }

    func testWholeRegionHelpAsLogicWritesIt() {
        let audio = Logic.parseRegionHelp("Region starts at 4 beats 4 divisions 226 ticks  and ends at 9 bars 153 ticks , Audio region. Contains audio data.")
        XCTAssertEqual(audio.startBar, 1)
        XCTAssertEqual(audio.endBar, 9)
        XCTAssertEqual(audio.kind, "audio")
        let midi = Logic.parseRegionHelp("Region starts at 1 bar  and ends at 9 bars , MIDI region. Contains MIDI note and controller data.")
        XCTAssertEqual(midi.startBar, 1)
        XCTAssertEqual(midi.endBar, 9)
        XCTAssertEqual(midi.kind, "midi")
        let later = Logic.parseRegionHelp("Region starts at 17 bars 3 beats  and ends at 33 bars , Drummer region.")
        XCTAssertEqual(later.startBar, 17)
        XCTAssertEqual(later.endBar, 33)
        XCTAssertEqual(later.kind, "drummer")
        // Un texte inattendu ne fait rien planter : mesure 1, type inconnu.
        let odd = Logic.parseRegionHelp("Something else entirely")
        XCTAssertEqual(odd.startBar, 1)
        XCTAssertEqual(odd.kind, "region")
    }

    func testPluginNamesAsLogicShortensThem() {
        XCTAssertTrue(Nucleus.nameMatches("Stereo Delay", "St-Delay"))
        XCTAssertTrue(Nucleus.nameMatches("ValhallaDelay", "ValhallaDe"))
        XCTAssertTrue(Nucleus.nameMatches("Channel EQ", "channel eq"))
        XCTAssertFalse(Nucleus.nameMatches("Tape Delay", "St-Delay"))
        XCTAssertFalse(Nucleus.nameMatches("Compressor", "Channel EQ"))
        XCTAssertFalse(Nucleus.nameMatches("Compressor", ""))
        XCTAssertFalse(Nucleus.nameMatches("Echo", "EQ"))   // trop court pour une abréviation
    }
}

final class RegistryTests: XCTestCase {
    func testEveryCommandIsUniqueAndDocumented() {
        let names = Nucleus.registry.map(\.name)
        XCTAssertEqual(Set(names).count, names.count, "deux commandes portent le même nom")
        for spec in Nucleus.registry {
            XCTAssertFalse(spec.summary.isEmpty, spec.name)
            XCTAssertTrue(spec.usage.contains(spec.name + " {"), "l'usage de \(spec.name) ne montre pas la commande avec ses paramètres")
            XCTAssertEqual(spec.name, spec.name.lowercased())
        }
        for domain in CommandDomain.allCases {
            XCTAssertFalse(Nucleus.registry.filter { $0.domain == domain }.isEmpty, domain.rawValue)
        }
        for (old, new) in Nucleus.commandAliases { XCTAssertNotNil(Nucleus.commandsByName[new], "\(old) vise une commande absente") }
    }

    func testToolDescriptionStaysShortAndNamesEveryCommand() {
        let description = Nucleus.tool.description ?? ""
        XCTAssertLessThan(description.count, 2500)
        let listed = Set(description.components(separatedBy: CharacterSet(charactersIn: " ,:.·")).filter { !$0.isEmpty })
        for spec in Nucleus.registry { XCTAssertTrue(listed.contains(spec.name), spec.name) }
        XCTAssertEqual(Nucleus.tool.name, "logic")
    }

    func testSuggestionsAndEditDistance() {
        XCTAssertEqual(Nucleus.editDistance("fader", "fader"), 0)
        XCTAssertEqual(Nucleus.editDistance("fadr", "fader"), 1)
        XCTAssertEqual(Nucleus.editDistance("", "abc"), 3)
        XCTAssertEqual(Nucleus.suggestions(for: "fadr").first, "fader")
        XCTAssertTrue(Nucleus.suggestions(for: "export").contains("export_tracks"))
        XCTAssertTrue(Nucleus.suggestions(for: "region").contains("region_get"))
        XCTAssertTrue(Nucleus.suggestions(for: "zzzzzzzz").isEmpty)
        // Les mots qu'un agent tape volontiers mènent à la bonne commande, pas à un nom qui leur ressemble.
        XCTAssertEqual(Nucleus.suggestions(for: "play").first, "transport")
        XCTAssertEqual(Nucleus.suggestions(for: "volume").first, "fader")
        XCTAssertTrue(Nucleus.suggestions(for: "rename_track").contains("track_rename"))
        XCTAssertFalse(Nucleus.suggestions(for: "setup").contains("set"))
        XCTAssertTrue(Nucleus.suggestions(for: "in").isEmpty)
        XCTAssertTrue(Nucleus.suggestions(for: "x").isEmpty)
    }

    func testConfirmationRulesAreStatedAndApplied() async {
        // Toute commande qui peut modifier le projet annonce qu'elle veut une confirmation, et son usage le montre.
        for spec in Nucleus.registry where spec.changes {
            XCTAssertTrue(spec.needsConfirmation, spec.name)
            XCTAssertTrue(spec.usage.contains("confirmed"), "l'usage de \(spec.name) ne parle pas de confirmed")
        }
        // Appliqué à l'entrée, avant tout geste : sans Logic, la réponse est quand même le refus.
        for (command, params) in [("set", ["track": Value.int(0), "slot": .int(0), "param": .string("x"), "value": .int(1)]),
                                  ("mute", ["track": .int(0), "on": .bool(true)]),
                                  ("instrument", ["name": .string("x")]),
                                  ("preset", ["track": .int(0), "slot": .int(0), "name": .string("x")])] {
            let refused = decoded(await Nucleus.handle(arguments: ["command": .string(command), "params": .object(params)]))
            XCTAssertEqual(refused["error"] as? String, "confirmation_required", command)
        }
        // Un texte "true" n'est pas un accord.
        let text = decoded(await Nucleus.handle(arguments: ["command": .string("set"), "params": .object(["confirmed": .string("true")])]))
        XCTAssertEqual(text["error"] as? String, "confirmation_required")
    }

    func testParamsGivenAsTextAreReadOrRefused() async {
        let ok = decoded(await Nucleus.handle(arguments: ["command": .string("help"), "params": .string("{\"command\": \"bounce\"}")]))
        XCTAssertTrue((ok["usage"] as? String ?? "").contains("bounce {path"))
        let bad = decoded(await Nucleus.handle(arguments: ["command": .string("help"), "params": .string("not json")]))
        XCTAssertEqual(bad["error"] as? String, "invalid_params")
    }

    private func decoded(_ result: CallTool.Result) -> [String: Any] {
        guard case .text(let text, _, _)? = result.content.first,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return [:] }
        return object
    }

    func testUnknownAndEmptyCommandsAreRefusedCleanly() async {
        let unknown = await Nucleus.handle(arguments: ["command": .string("fadr")])
        XCTAssertEqual(unknown.isError, true)
        XCTAssertEqual(decoded(unknown)["error"] as? String, "unknown_command")
        XCTAssertTrue((decoded(unknown)["hint"] as? String ?? "").contains("fader"))
        let empty = await Nucleus.handle(arguments: [:])
        XCTAssertEqual(decoded(empty)["error"] as? String, "invalid_params")
    }

    func testHelpListsEverythingAndAcceptsFlatParams() async {
        let all = decoded(await Nucleus.handle(arguments: ["command": .string("help")]))
        XCTAssertEqual(all["count"] as? Int, Nucleus.registry.count)
        XCTAssertEqual((all["domains"] as? [[String: Any]])?.count, CommandDomain.allCases.count)
        // Paramètres posés à plat, à côté de `command` : acceptés.
        let one = decoded(await Nucleus.handle(arguments: ["command": .string("help"), "command_name": .string("x"), "name": .string("bounce")]))
        XCTAssertTrue((one["usage"] as? String ?? "").contains("bounce {path"))
        let domain = decoded(await Nucleus.handle(arguments: ["command": .string("HELP"), "params": .object(["domain": .string("mixer")])]))
        XCTAssertEqual(domain["title"] as? String, "Mixer and routing")
    }

    func testReplyEncodingNeverBreaksOnBadNumbers() {
        let text = Nucleus.json(["a": Double.nan, "b": [Double.infinity, 1.5], "c": ["d": CGFloat.nan]])
        let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        XCTAssertNotNil(object)
        XCTAssertTrue(object?["a"] is NSNull)
    }

    /// 11/11/2026 : les commandes après lesquelles Logic peut se mettre devant tout seul (projet qui finit de charger).
    func testFrontWatchCommandsThatMayChangeTheProject() {
        func args(_ command: String, _ params: [String: Value] = [:]) -> [String: Value] { ["command": .string(command), "params": .object(params)] }
        XCTAssertTrue(FrontWatch.mayChangeProject(args("project", ["action": "open"])))
        XCTAssertTrue(FrontWatch.mayChangeProject(args("project", ["action": "new"])))
        XCTAssertTrue(FrontWatch.mayChangeProject(args("project", ["action": "close"])))
        XCTAssertFalse(FrontWatch.mayChangeProject(args("project")))
        XCTAssertFalse(FrontWatch.mayChangeProject(args("project", ["action": "save"])))
        XCTAssertTrue(FrontWatch.mayChangeProject(args("dialog", ["action": "press", "button": "Save"])))
        XCTAssertFalse(FrontWatch.mayChangeProject(args("dialog")))
        XCTAssertTrue(FrontWatch.mayChangeProject(args("app", ["action": "launch"])))
        XCTAssertFalse(FrontWatch.mayChangeProject(args("app")))
        XCTAssertFalse(FrontWatch.mayChangeProject(args("tracks")))
        let step: Value = .object(["command": "project", "params": .object(["action": "open"])])
        XCTAssertTrue(FrontWatch.mayChangeProject(args("batch", ["steps": .array([step])])))
        XCTAssertFalse(FrontWatch.mayChangeProject(args("batch", ["steps": .array([.object(["command": "tracks"])])])))
    }
}

/// Blocs d'arrangement (13/11/2026) : le patch livré avec un template n'est qu'un dossier de réglages, posé sans rien écraser ;
/// un export MIDI est relu avant d'être rangé.
final class BlockFilesTests: XCTestCase {
    private var root: URL!
    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("nb-tests-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func makePatch(_ name: String, in folder: URL, extra: [String: String] = [:], data: Bool = true) -> URL {
        let bundle = folder.appendingPathComponent(name + ".patch", isDirectory: true)
        try? FileManager.default.createDirectory(at: bundle.appendingPathComponent("Kick"), withIntermediateDirectories: true)
        if data { try? Data("d".utf8).write(to: bundle.appendingPathComponent("data.plist")) }
        try? Data("c".utf8).write(to: bundle.appendingPathComponent("#Root.cst"))
        try? Data("c".utf8).write(to: bundle.appendingPathComponent("Kick/Kick.cst"))
        for (file, text) in extra { try? Data(text.utf8).write(to: bundle.appendingPathComponent(file)) }
        return bundle
    }

    func testPatchNames() {
        XCTAssertNil(Nucleus.patchNameProblem("NB Afro House Pad"))
        for bad in ["", " x", "x ", "../x", "a/b", "a:b", ".hidden", "a\\b", String(repeating: "x", count: 81), "a\u{0007}b"] {
            XCTAssertNotNil(Nucleus.patchNameProblem(bad), bad)
        }
    }

    func testPatchBundleHoldsOnlySettings() {
        let templates = root.appendingPathComponent("tpl", isDirectory: true)
        try? FileManager.default.createDirectory(at: templates, withIntermediateDirectories: true)
        XCTAssertNil(Nucleus.patchBundleProblem(makePatch("Good", in: templates)))
        XCTAssertNotNil(Nucleus.patchBundleProblem(makePatch("NoData", in: templates, data: false)))
        XCTAssertNotNil(Nucleus.patchBundleProblem(makePatch("Script", in: templates, extra: ["run.sh": "#!/bin/sh"])))
        XCTAssertNotNil(Nucleus.patchBundleProblem(makePatch("App", in: templates, extra: ["tool": "binary"])), "a file without extension")
        let linked = makePatch("Linked", in: templates)
        try? FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("secret.plist"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        XCTAssertNotNil(Nucleus.patchBundleProblem(linked))
        XCTAssertNotNil(Nucleus.patchBundleProblem(templates.appendingPathComponent("Missing.patch")))
    }

    func testInstallNeverOverwritesAndRefusesWhatIsNotAPatch() {
        let templates = root.appendingPathComponent("tpl", isDirectory: true), user = root.appendingPathComponent("user", isDirectory: true)
        try? FileManager.default.createDirectory(at: templates, withIntermediateDirectories: true)
        _ = makePatch("NB Pad", in: templates)
        let first = Nucleus.installTemplatePatch(named: "NB Pad", from: templates, to: user)
        XCTAssertTrue(first.installed); XCTAssertNil(first.problem)
        XCTAssertTrue(FileManager.default.fileExists(atPath: user.appendingPathComponent("NB Pad.patch/Kick/Kick.cst").path))
        // Déjà là : laissé tel quel, même si le template en livre un autre.
        try? Data("mine".utf8).write(to: user.appendingPathComponent("NB Pad.patch/data.plist"))
        let second = Nucleus.installTemplatePatch(named: "NB Pad", from: templates, to: user)
        XCTAssertFalse(second.installed); XCTAssertNil(second.problem)
        XCTAssertEqual(try? String(contentsOf: user.appendingPathComponent("NB Pad.patch/data.plist"), encoding: .utf8), "mine")
        // Un patch d'usine (rien de livré) : rien à faire, pas d'erreur.
        let factory = Nucleus.installTemplatePatch(named: "Lo-Fi Funk", from: templates, to: user)
        XCTAssertFalse(factory.installed); XCTAssertNil(factory.problem)
        // Un dossier qui n'est pas un patch, un nom qui sort du dossier, un lien vers ailleurs : refusés, rien n'est posé.
        _ = makePatch("NB Bad", in: templates, extra: ["payload.command": "x"])
        XCTAssertNotNil(Nucleus.installTemplatePatch(named: "NB Bad", from: templates, to: user).problem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: user.appendingPathComponent("NB Bad.patch").path))
        XCTAssertNotNil(Nucleus.installTemplatePatch(named: "../NB Pad", from: templates, to: user).problem)
        let outside = makePatch("Outside", in: root)
        try? FileManager.default.createSymbolicLink(at: templates.appendingPathComponent("NB Link.patch"), withDestinationURL: outside)
        XCTAssertNotNil(Nucleus.installTemplatePatch(named: "NB Link", from: templates, to: user).problem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: user.appendingPathComponent("NB Link.patch").path))
    }

    func testMidiFileIsReadBack() {
        // Format 0, une piste : nom de piste, deux notes (la seconde en « running status »), note-off par vélocité 0, fin de piste.
        var track: [UInt8] = [0x00, 0xFF, 0x03, 0x03, 0x50, 0x61, 0x64]
        track += [0x00, 0x90, 60, 100, 0x60, 62, 90, 0x60, 60, 0, 0x00, 62, 0, 0x00, 0xFF, 0x2F, 0x00]
        var file: [UInt8] = Array("MThd".utf8) + [0, 0, 0, 6, 0, 0, 0, 1, 0x01, 0xE0] + Array("MTrk".utf8)
        file += [0, 0, 0, UInt8(track.count)] + track
        let summary = Nucleus.midiFileSummary(Data(file))
        XCTAssertEqual(summary?.notes, 2)
        XCTAssertEqual(summary?.pitches, [60, 62])
        XCTAssertEqual(summary?.division, 480)
        XCTAssertNil(Nucleus.midiFileSummary(Data("not a midi file".utf8)))
        XCTAssertNil(Nucleus.midiFileSummary(Data(file.dropLast(6))), "a truncated track")
    }
}

/// Le choix d'un template par son nom, ou par une partie seule (« nappe ») dans le genre du projet ouvert (13/11/2026).
final class TemplatePickTests: XCTestCase {
    private func t(_ slug: String, _ phrase: String, genre: String = "", part: String = "", aliases: [String] = []) -> Nucleus.TemplateInfo {
        var info = Nucleus.TemplateInfo(slug: slug, project: nil, title: slug, phrase: phrase, summary: "", tempo: nil, tracks: nil)
        info.genre = genre; info.part = part; info.aliases = aliases
        return info
    }
    private var all: [Nucleus.TemplateInfo] {
        [t("afro-house-beat", "afro house beat", genre: "afro house", part: "beat"),
         t("afro-house-pad", "afro house pad", genre: "afro house", part: "pad", aliases: ["nappe"]),
         t("afro-house-bass", "afro house bass", genre: "afro house", part: "bass"),
         t("techno-beat", "techno beat", genre: "techno", part: "beat"),
         t("techno-pad", "techno pad", genre: "techno", part: "pad", aliases: ["nappe"]),
         t("markers", "markers")]
    }

    func testFullNameWins() {
        XCTAssertEqual(Nucleus.templatePick(all, wanted: "Afro House Pad").chosen?.slug, "afro-house-pad")
        XCTAssertEqual(Nucleus.templatePick(all, wanted: "markers", projectName: "Techno Beat").chosen?.slug, "markers")
    }

    func testPartAloneTakesTheGenreOfTheOpenProject() {
        XCTAssertEqual(Nucleus.templatePick(all, wanted: "nappe", projectName: "Afro House Beat 2").chosen?.slug, "afro-house-pad")
        XCTAssertEqual(Nucleus.templatePick(all, wanted: "pad", projectName: "Techno Beat.logicx").chosen?.slug, "techno-pad")
        XCTAssertEqual(Nucleus.templatePick(all, wanted: "bass", projectName: "My Song").chosen?.slug, "afro-house-bass", "only one genre has a bass")
    }

    func testGenreGivenWinsOverTheProjectName() {
        XCTAssertEqual(Nucleus.templatePick(all, wanted: "nappe", genre: "techno", projectName: "Afro House Beat").chosen?.slug, "techno-pad")
        XCTAssertEqual(Nucleus.templatePick(all, wanted: "pad", genre: "Afro House").chosen?.slug, "afro-house-pad")
    }

    func testNoGuessWhenTheGenreIsUnknown() {
        let r = Nucleus.templatePick(all, wanted: "nappe", projectName: "My Song")
        XCTAssertNil(r.chosen)
        XCTAssertTrue(r.problem.contains("afro house") && r.problem.contains("techno"), r.problem)
        XCTAssertNil(Nucleus.templatePick(all, wanted: "beat", projectName: "").chosen)
        XCTAssertNil(Nucleus.templatePick(all, wanted: "choir", projectName: "Afro House Beat").chosen)
        XCTAssertNil(Nucleus.templatePick(all, wanted: "  ").chosen)
    }
}

/// Les droits d'un template d'étapes (12/11/2026, après la revue de sécurité : le contrôle se fait sur ce que la commande
/// recevra vraiment, lu comme elle le lit).
final class ArmByNameTests: XCTestCase {
    /// Essai du 04/12/2026 dans un projet neuf (Mixer et inspecteur masqués) : une piste d'instrument au nom unique s'arme.
    func testAUniqueNameNeedsNoRank() {
        XCTAssertTrue(Nucleus.armHeaderIsUnique(headers: 1, strips: 1))
        XCTAssertFalse(Nucleus.armHeaderIsUnique(headers: 2, strips: 2), "two tracks share the name: the rank decides")
        XCTAssertFalse(Nucleus.armHeaderIsUnique(headers: 1, strips: 2))
        XCTAssertFalse(Nucleus.armHeaderIsUnique(headers: 0, strips: 1), "the track is not in the track list")
    }

    /// Essai du 04/12/2026 : navigateur de sons affiché, chercher dans toute la fenêtre prenait deux minutes.
    func testSearchesStayOutOfTheSoundBrowser() {
        XCTAssertFalse(Nucleus.inspectorWorthSearching(boxValue: 0), "Inspector box off: no search at all")
        XCTAssertTrue(Nucleus.inspectorWorthSearching(boxValue: 1))
        XCTAssertTrue(Nucleus.inspectorWorthSearching(boxValue: nil), "box not readable: search anyway")
        XCTAssertTrue(Nucleus.isSoundBrowserPanel(role: "AXGroup", description: "Browser"), "Logic 13")
        XCTAssertTrue(Nucleus.isSoundBrowserPanel(role: "AXGroup", description: "Library"), "Logic 12")
        XCTAssertFalse(Nucleus.isSoundBrowserPanel(role: "AXGroup", description: "Tracks"))
        XCTAssertFalse(Nucleus.isSoundBrowserPanel(role: "AXGroup", description: "Inspector"))
        XCTAssertFalse(Nucleus.isSoundBrowserPanel(role: "AXCheckBox", description: "Browser"), "the control bar button is not the panel")
    }
}

final class MenusIndexTests: XCTestCase {
    func testBothSetsOfKeysAreRead() {
        let shipped = Nucleus.commandEntry(["path": "Bounce > Project or Section…", "place": "Logic Pro menu bar / Menu bar / File menu", "shortcut": "⌘B"])
        let workshop = Nucleus.commandEntry(["chemin": "Bounce > Project or Section…", "lieu": "Barre de menus", "raccourci": "⌘B"])
        XCTAssertEqual(shipped.path, "Bounce > Project or Section…")
        XCTAssertEqual(shipped.place, "Logic Pro menu bar / Menu bar / File menu")
        XCTAssertEqual(shipped.shortcut, "⌘B")
        XCTAssertEqual(workshop.path, shipped.path)
        XCTAssertEqual(workshop.place, "Barre de menus")
        XCTAssertEqual(workshop.shortcut, "⌘B")
        XCTAssertEqual(Nucleus.commandEntry([:]).path, "")
    }

    /// L'inventaire livré : toutes ses lignes se lisent, ses lieux sont en anglais, les Key Commands gardent leur préfixe
    /// (le code s'en sert pour les reconnaître).
    func testShippedInventoryIsReadableAndInEnglish() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/menus-index.json")
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        XCTAssertGreaterThan(rows.count, 9000)
        let entries = rows.map(Nucleus.commandEntry)
        XCTAssertFalse(entries.contains { $0.path.isEmpty || $0.place.isEmpty }, "a line without path or place")
        XCTAssertGreaterThan(entries.filter { $0.place.hasPrefix("Key Commands") }.count, 1000)
        let french = entries.filter { e in ["clic droit", "menu local", "fenêtre", "bouton", "Barre de menus", "«"].contains { e.place.contains($0) } }
        XCTAssertTrue(french.isEmpty, "places still in French, e.g. \(french.first?.place ?? "")")
    }
}

final class TemplateStepTests: XCTestCase {
    private func problem(_ name: String, _ params: [String: Value], names: Set<String>? = nil) -> String? {
        Nucleus.templateStepProblem(name, params, createdNames: names)
    }

    func testOnlyAdditiveCommands() {
        XCTAssertNotNil(problem("track_delete", ["index": 0]))
        XCTAssertNotNil(problem("project", ["action": "close"]))
        XCTAssertNotNil(problem("menu", ["path": "File > Save"]))
        XCTAssertNil(problem("new_tracks", ["type": "audio", "count": 1]))
        XCTAssertNil(problem("panel", ["name": "Mixer", "on": true]))
    }

    /// Relecture de sécurité du 04/12/2026 : un template ne dérègle pas une piste qu'il n'a pas créée.
    func testSendFaderAndPanAreNotTemplateSteps() {
        XCTAssertNotNil(problem("send", ["track": 0, "slot": 0, "bus": "none"]))
        XCTAssertNotNil(problem("fader", ["track": 0, "db": "-inf"]))
        XCTAssertNotNil(problem("pan", ["strip": "Lead Vocal", "value": -64]))
        for name in ["send", "fader", "pan"] { XCTAssertFalse(Nucleus.templateStepCommands.contains(name), name) }
    }

    func testArmAndMonitoringOnlyReachTheCreatedTrack() {
        for name in ["arm", "input_monitoring"] {
            // Contrôle d'avant : la cible est écrite comme la variable, et rien d'autre ne vise une piste.
            XCTAssertNil(problem(name, ["track_index": "$track", "strip": "$created", "on": true]), name)
            XCTAssertNil(problem(name, ["track_index": "$track"]), "\(name): a plain read of the created track")
            XCTAssertNotNil(problem(name, ["track_index": 3, "on": true]), "\(name): a written position is any track of the project")
            XCTAssertNotNil(problem(name, ["track_index": "3", "on": true]), name)
            XCTAssertNotNil(problem(name, ["strip": "Lead Vocal", "on": true]), "\(name): a strip name alone")
            XCTAssertNotNil(problem(name, ["track_index": "$track", "only": true]), "\(name): only would disarm every other track")
            XCTAssertNotNil(problem(name, ["track_index": "$track", "toggle": true]), name)
            XCTAssertNotNil(problem(name, ["track_index": "$track", "track": 2, "on": true]), name)
            XCTAssertNotNil(problem(name, ["track_index": "$track", "name": "Lead Vocal", "on": true]), name)
            XCTAssertNotNil(problem(name, ["Track_Index": "$track", "on": true]), "\(name): a key the command would not read")
            XCTAssertNotNil(problem(name, ["track_index": "$track", "on": "$created"]), name)
            // Contrôle final : la place est celle de la piste créée, et aucune autre.
            func final(_ params: [String: Value], names: Set<String>, track: Int?) -> String? {
                Nucleus.templateStepProblem(name, params, createdNames: names, createdTrack: track)
            }
            XCTAssertNil(final(["track_index": 4, "strip": "Audio 1", "on": true], names: ["Audio 1"], track: 4), name)
            XCTAssertNotNil(final(["track_index": 4, "strip": "Audio 1", "on": true], names: ["Audio 1"], track: 5), name)
            XCTAssertNotNil(final(["track_index": 4, "on": true], names: ["Audio 1"], track: nil), "\(name): no track was created")
            // La création n'a pas rendu de place : la commande vise par le nom, qui doit être celui d'une piste créée.
            XCTAssertNil(final(["track_index": "$track", "strip": "Audio 1", "on": true], names: ["Audio 1"], track: nil), name)
            XCTAssertNotNil(final(["track_index": "$track", "strip": "Lead Vocal", "on": true], names: ["Audio 1"], track: nil), name)
            XCTAssertNotNil(final(["track_index": "$track", "on": true], names: ["Audio 1"], track: nil), name)
            XCTAssertNotNil(final(["strip": "Audio 1", "on": true], names: ["Audio 1"], track: nil), "\(name): the variable was not written")
        }
    }

    /// Une place n'est pas une identité : avant d'armer, la piste est relue, et c'est son nom qui décide.
    func testArmTargetIsReadAgainBeforeTheGesture() {
        let live: [(index: Int, name: String)] = [(0, "Lead Vocal"), (1, "Audio 1"), (2, "Bass")]
        func target(_ index: Int?, _ strip: String?, _ names: Set<String>, _ tracks: [(index: Int, name: String)]) -> Bool {
            Nucleus.templateTrackTargetIsCreated(index: index, strip: strip, createdNames: names, liveTracks: tracks)
        }
        XCTAssertTrue(target(1, nil, ["Audio 1"], live))
        XCTAssertFalse(target(0, nil, ["Audio 1"], live), "the list moved: this place now holds an older track")
        XCTAssertFalse(target(7, nil, ["Audio 1"], live), "no track at this place")
        XCTAssertFalse(target(1, nil, [], live))
        // Par le nom, quand la place n'est pas connue : une seule piste doit le porter.
        XCTAssertTrue(target(nil, "Audio 1", ["Audio 1"], live))
        XCTAssertFalse(target(nil, "Lead Vocal", ["Audio 1"], live))
        XCTAssertFalse(target(nil, "Audio 1", ["Audio 1"], live + [(3, "Audio 1")]), "two tracks share the name: the older one could be taken")
        XCTAssertFalse(target(nil, "Audio 1", ["Audio 1"], []))
        XCTAssertFalse(target(nil, nil, ["Audio 1"], live))
        XCTAssertTrue(Nucleus.templateStepsThatMoveTracks.contains("track_stack"))
    }

    /// Les templates livrés avec le dépôt passent tous le contrôle d'avant : un garde-fou durci ne doit pas en casser un.
    func testShippedTemplatesPassTheStepCheck() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Templates")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        XCTAssertGreaterThanOrEqual(files.count, 16)
        var steps = 0
        for file in files {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any], file.lastPathComponent)
            for step in (object["steps"] as? [[String: Any]]) ?? [] {
                let name = (step["command"] as? String) ?? ""
                var raw: [String: Value] = [:]
                for (k, v) in (step["params"] as? [String: Any]) ?? [:] { raw[k] = Nucleus.templateValue(v, [:]) }
                XCTAssertNil(Nucleus.templateStepProblem(name, raw), "\(file.lastPathComponent): \(name)")
                steps += 1
            }
        }
        XCTAssertGreaterThan(steps, 30)
    }

    func testMarkersMayOnlyBeCreated() {
        XCTAssertNil(problem("marker", [:]))
        XCTAssertNil(problem("marker", ["action": "create", "bar": 9, "name": "Verse"]))
        XCTAssertNotNil(problem("marker", ["action": "delete", "marker": 1]))
        XCTAssertNotNil(problem("marker", ["action": " Delete ", "marker": 1]))
        XCTAssertNotNil(problem("marker", ["action": "anything else", "marker": 1]), "an unknown action falls into the command's default branch")
        XCTAssertNotNil(problem("marker", ["action": "$created"]))
        XCTAssertNotNil(problem("marker", ["Action": "delete"]))
        XCTAssertNotNil(problem("marker", ["action": 3]))
    }

    func testCleanupStepsAreListed() {
        XCTAssertNil(problem("project_cleanup", [:]))
        XCTAssertNil(problem("project_cleanup", ["action": "apply", "step": "clear_solo"]))
        XCTAssertNil(problem("project_cleanup", ["action": "APPLY", "step_id": "clear_arm"]))
        XCTAssertNotNil(problem("project_cleanup", ["action": "Apply", "step": "rename_default_names"]))
        XCTAssertNotNil(problem("project_cleanup", ["action": "apply"]))
        XCTAssertNotNil(problem("project_cleanup", ["action": "apply", "step": "clear_solo", "step_id": "rename_default_names"]))
        XCTAssertNotNil(problem("project_cleanup", ["action": "apply", "step": "$created"]))
        XCTAssertNotNil(problem("project_cleanup", ["action": "erase"]))
    }

    func testSettingsOnlyOnPluginsTheTemplateInserted() {
        // Avant tout geste : tranche et slot sont les variables rendues par l'insert du template.
        XCTAssertNil(problem("set", ["track": "$strip", "slot": "$slot", "param": "Ratio", "display": 2]))
        XCTAssertNotNil(problem("set", ["track": 0, "slot": 0, "param": "Ratio", "display": 2]), "a plug-in the user already had")
        XCTAssertNotNil(problem("set", ["window": "Lead Vox", "param": "Ratio", "display": 2]))
        XCTAssertNotNil(problem("set", ["track": "$strip", "slot": "$slot", "window": "Lead Vox", "param": "Ratio"]), "window wins over track + slot in the command")
        XCTAssertNotNil(problem("set", ["track": "$strip", "slot": "$slot", "Strip": 3, "param": "Ratio"]))
        XCTAssertNotNil(problem("set", ["TRACK": "$strip", "slot": "$slot", "param": "Ratio"]))
        XCTAssertNotNil(problem("set", ["track": "$strip", "insert": "$slot", "param": "Ratio"]))
        // Contrôle final : la paire tranche:slot est celle d'un plug-in posé par ce template.
        XCTAssertNil(Nucleus.templateStepProblem("set", ["track": 7, "slot": 1, "param": "Ratio"], inserted: ["7:1"]))
        XCTAssertNotNil(Nucleus.templateStepProblem("set", ["track": 7, "slot": 0, "param": "Ratio"], inserted: ["7:1"]))
        XCTAssertNotNil(Nucleus.templateStepProblem("set", ["track": "$strip", "slot": "$slot", "param": "Ratio"], inserted: []), "no insert ran: the variables are still text")
    }

    func testInsertedPluginIsAnIdentityNotARank() {
        // Revue de sécurité du 13/11/2026 : même rang, autre tranche ou autre plug-in = refus.
        let posed = (strip: "Stereo Out", plugin: "Compressor")
        XCTAssertTrue(Nucleus.templateInsertUnchanged(recorded: posed, live: (strip: "Stereo Out", plugin: "Compressor")))
        XCTAssertFalse(Nucleus.templateInsertUnchanged(recorded: posed, live: (strip: "Lead Vox", plugin: "Compressor")), "a new track shifted the mixer")
        XCTAssertFalse(Nucleus.templateInsertUnchanged(recorded: posed, live: (strip: "Stereo Out", plugin: "Limiter")))
        XCTAssertFalse(Nucleus.templateInsertUnchanged(recorded: posed, live: nil), "the slot is empty or the strip is gone")
        XCTAssertFalse(Nucleus.templateInsertUnchanged(recorded: nil, live: (strip: "Stereo Out", plugin: "Compressor")), "nothing was inserted there")
        for step in ["new_tracks", "sequence", "import_midi", "track_stack", "instrument"] {
            XCTAssertTrue(Nucleus.templateStepsThatMoveStrips.contains(step), "\(step) can shift the mixer strips")
        }
        XCTAssertFalse(Nucleus.templateStepsThatMoveStrips.contains("set"))
        XCTAssertFalse(Nucleus.templateStepsThatMoveStrips.contains("close"))
    }

    func testSoundsLoadOnlyOnTracksTheTemplateCreated() {
        // Avant tout geste : la cible est la variable $created, sous la clé track_name et aucune autre.
        XCTAssertNil(problem("instrument", ["name": "Natural Vocal", "track_name": "$created"]))
        XCTAssertNotNil(problem("instrument", ["name": "Lo-Fi Funk", "index": "$track"]))
        XCTAssertNotNil(problem("instrument", ["name": "Lo-Fi Funk", "number": "$track"]), "number is 1-based: it would aim at the neighbour")
        XCTAssertNotNil(problem("instrument", ["name": "Lo-Fi Funk", "INDEX": "$track"]), "a key the command does not read leaves the selected track as target")
        XCTAssertNotNil(problem("instrument", ["name": "Lo-Fi Funk", "Track_Name": "$created"]))
        XCTAssertNotNil(problem("instrument", ["name": "Lo-Fi Funk", "track_name": "$created", "index": 0]))
        XCTAssertNotNil(problem("instrument", ["name": "Studio Grand", "index": 0]))
        XCTAssertNotNil(problem("instrument", ["name": "Studio Grand", "track_name": "Lead"]))
        XCTAssertNotNil(problem("instrument", ["name": "Studio Grand"]))
        XCTAssertNotNil(problem("instrument", ["name": "$created", "track_name": "$created"]))
        // Au moment de jouer : le nom réel est celui d'une piste créée par le template.
        XCTAssertNil(problem("instrument", ["name": "Natural Vocal", "track_name": "Audio 2"], names: ["Audio 2"]))
        XCTAssertNotNil(problem("instrument", ["name": "Natural Vocal", "track_name": "Lead"], names: ["Audio 2"]))
        XCTAssertNotNil(problem("instrument", ["name": "Natural Vocal", "track_name": "Audio 2", "index": 0], names: ["Audio 2"]))
        XCTAssertNotNil(problem("library", ["path": "Bass/Sub", "load": true]))
        XCTAssertNotNil(problem("library", ["scan": "panel", "save": true]))
        XCTAssertNil(problem("library", ["path": "Bass"]))
    }

    func testPlugInsAreAddedNeverReplaced() {
        XCTAssertNil(problem("insert", ["strip": "Stereo Out", "path": "Dynamics > Limiter"]))
        XCTAssertNotNil(problem("insert", ["strip": "Stereo Out", "path": "No Plug-in", "replace": "Compressor"]))
        XCTAssertNotNil(problem("insert", ["strip": "Stereo Out", "path": "No Plug-in", "Replace": "Compressor"]))
    }
}

final class UnknownParamsTests: XCTestCase {
    func testKeysMissingFromTheUsageAreReported() {
        let usage = "cycle {} reads on/off and its bars. cycle {on: true | false} | {selection: true} | {start: 5, end: 13}, each with confirmed: true."
        XCTAssertEqual(Nucleus.unknownParams(["start": 1, "end": 9, "confirmed": true], usage: usage), [])
        XCTAssertEqual(Nucleus.unknownParams(["start_bar": 1, "end_bar": 9, "on": true], usage: usage), ["end_bar", "start_bar"])
        XCTAssertEqual(Nucleus.unknownParams([:], usage: usage), [])
    }

    // MARK: - Lecture des notes d'un fichier MIDI

    func testNotesAreReadBackFromAMidiFileWithTheirBars() throws {
        // Quatre notes écrites à partir de la mesure 5, à 3 temps par mesure : relues à leur place.
        let events: [SMFWriter.NoteEvent] = [
            .init(pitch: 60, offsetTicks: 0, durationTicks: 480, velocity: 100, channel: 0),
            .init(pitch: 64, offsetTicks: 480, durationTicks: 240, velocity: 90, channel: 0),
            .init(pitch: 67, offsetTicks: 480, durationTicks: 960, velocity: 80, channel: 0),
            .init(pitch: 48, offsetTicks: 1440, durationTicks: 120, velocity: 70, channel: 1),
        ]
        let data = try SMFWriter.generate(events: events, bar: 5, tempo: 96.5, timeSignature: (3, 4))
        let content = try XCTUnwrap(Nucleus.midiFileContent(data))
        XCTAssertEqual(content.division, 480)
        XCTAssertEqual(content.numerator, 3)
        XCTAssertEqual(content.denominator, 4)
        XCTAssertEqual(content.bpm ?? 0, 96.5, accuracy: 0.001)
        XCTAssertEqual(content.notes.map(\.pitch), [60, 64, 67, 48])
        XCTAssertEqual(content.notes.map(\.lengthTicks), [480, 240, 960, 120])
        XCTAssertEqual(content.notes.map(\.velocity), [100, 90, 80, 70])
        XCTAssertEqual(content.notes.map(\.channel), [1, 1, 1, 2])
        XCTAssertEqual(content.notes.first?.tick, 4 * 3 * 480)
        // Le même décompte que le résumé qui servait déjà à export_midi.
        XCTAssertEqual(Nucleus.midiFileSummary(data)?.notes, content.notes.count)

        let report = Nucleus.notesReport(content, limit: 3)
        XCTAssertEqual(report["count"] as? Int, 4)
        XCTAssertEqual(report["returned"] as? Int, 3)
        XCTAssertEqual(report["truncated"] as? Bool, true)
        XCTAssertEqual(report["time_signature"] as? String, "3/4")
        XCTAssertEqual(report["first_bar"] as? Int, 5)
        XCTAssertEqual(report["channels"] as? [Int], [1, 2])
        XCTAssertEqual(report["columns"] as? [String], ["bar", "beat", "pitch", "name", "length_beats", "velocity", "channel"])
        let rows = try XCTUnwrap(report["notes"] as? [[Any]])
        XCTAssertEqual(rows[0][0] as? Int, 5)
        XCTAssertEqual(rows[0][1] as? Double, 1)
        XCTAssertEqual(rows[0][3] as? String, "C3")
        XCTAssertEqual(rows[1][1] as? Double, 2)
        XCTAssertEqual(rows[1][4] as? Double, 0.5)
        XCTAssertEqual(rows[2][4] as? Double, 2)
        // La quatrième note commence au premier temps de la mesure 6 (3 temps par mesure).
        let all = try XCTUnwrap(Nucleus.notesReport(content, limit: 10)["notes"] as? [[Any]])
        XCTAssertEqual(all[3][0] as? Int, 6)
        XCTAssertEqual(all[3][1] as? Double, 1)
        XCTAssertEqual((Nucleus.notesReport(content, limit: 10)["lowest"] as? [String: Any])?["name"] as? String, "C2")
    }

    func testAMidiFileThatCannotBeReadGivesNoNotes() throws {
        let data = try SMFWriter.generate(events: [.init(pitch: 60, offsetTicks: 0, durationTicks: 480, velocity: 100, channel: 0)],
                                          bar: 1, tempo: 120, timeSignature: (4, 4))
        XCTAssertNil(Nucleus.midiFileContent(Data("not a midi file".utf8)))
        XCTAssertNil(Nucleus.midiFileContent(Data(data.dropLast(6))), "a truncated track")
        // Un temps compté en images (SMPTE) n'est pas lu comme des ticks.
        var smpte = [UInt8](data)
        smpte[12] = 0xE7
        XCTAssertNil(Nucleus.midiFileContent(Data(smpte)))
        // Une note jamais relâchée dure jusqu'à la fin de sa piste ; un fichier sans note se lit, vide.
        var bytes: [UInt8] = Array("MThd".utf8) + [0, 0, 0, 6, 0, 0, 0, 1, 1, 0xE0]
        let track: [UInt8] = [0, 0x90, 60, 100, 0x83, 0x60, 0xFF, 0x2F, 0]
        bytes += Array("MTrk".utf8) + [0, 0, 0, UInt8(track.count)] + track
        let open = try XCTUnwrap(Nucleus.midiFileContent(Data(bytes)))
        XCTAssertEqual(open.notes, [Nucleus.MidiNote(tick: 0, lengthTicks: 480, pitch: 60, velocity: 100, channel: 1)])
        XCTAssertEqual(Nucleus.noteName(60), "C3")
        XCTAssertEqual(Nucleus.noteName(0), "C-2")
        XCTAssertEqual(Nucleus.noteName(127), "G8")
    }
}
