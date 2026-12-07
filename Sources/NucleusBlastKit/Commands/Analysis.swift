import AppKit
import ApplicationServices
import Foundation
import MCP

/// Mesurer un fichier audio, et faire le tour d'un projet avant de le rendre.
///
/// - `audio_analyze {path}` : durée, format, crête, niveau moyen, intensité (LUFS), silences ; `spectrum: true` ajoute
///   l'énergie par bandes, le centre de gravité, les résonances ; `eq: true` propose des coupes à poser avec `eq_band`.
///   Tout est mesuré sur le fichier : le serveur n'entend pas ce que Logic joue.
/// - `project_audit {}` : ce qui gêne un bounce ou un export, lu sans rien changer (solos oubliés, pistes armées,
///   noms en double, pistes vides, instrument absent, dialogue ouvert…), avec les gestes de ménage proposés.
/// - `project_cleanup {action: plan | apply}` : le plan de ménage, puis un geste à la fois, relu.
extension Nucleus {
    static let analysisCommands: Set<String> = ["audio_analyze", "project_audit", "project_cleanup"]

    static func analysisCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        if command == "audio_analyze" { return audioAnalyzeCommand(params: params) }
        guard let app = Logic.app(), let main = Logic.mainWindow() else {
            return fail("logic_not_running", "Logic Pro is not running or its project window is not reachable (see health {})")
        }
        AXUIElementSetMessagingTimeout(app, 2.5)
        switch command {
        case "project_audit":
            let audit = await projectAudit(app: app, main: main, withMarkers: boolParamOrNil(params, "markers") ?? true)
            return ok(audit.report.merging(["tool": toolName, "command": "project_audit"]) { $1 })
        case "project_cleanup": return await projectCleanupCommand(app: app, main: main, params: params)
        default: return fail("unknown_command", command)
        }
    }

    // MARK: - audio_analyze

    /// Le vrai chemin d'un fichier, liens suivis (`realpath`) ; le chemin simplement normalisé s'il n'existe pas.
    static func canonicalPath(_ path: String) -> String {
        if let resolved = realpath(path, nil) { defer { free(resolved) }; return String(cString: resolved) }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func round1(_ x: Double) -> Any { x.isFinite ? (x * 10).rounded() / 10 : "-inf" as Any }
    private static func round2(_ x: Double) -> Double { (x * 100).rounded() / 100 }

    static func audioAnalyzeCommand(params: [String: Value]) -> CallTool.Result {
        let usage = "audio_analyze needs path (an audio file: WAV, AIFF, CAF, MP3, M4A…). Optional: spectrum: true, eq: true, reference: '/another file to compare with', "
            + "within: '/folder' (refuse a file outside it), max_seconds (default 900), and checks: min_duration_s, expected_duration_s, "
            + "max_duration_drift_s, min_file_size_bytes, max_peak_db, max_silence_ratio, near_silence_db, expected_sample_rate, expected_channels"
        let given = stringParam(params, "path", "file").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !given.isEmpty else { return fail("invalid_params", usage) }
        let path = canonicalPath((given as NSString).expandingTildeInPath)
        guard given.hasPrefix("/") || given.hasPrefix("~") else { return fail("invalid_params", "path must be absolute (or start with ~): '\(given)'") }
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else { return fail("file_not_found", "no file at \(path)") }
        guard !isDirectory.boolValue else { return fail("invalid_params", "\(path) is a folder: give one audio file") }
        // `within` : garde-fou pour un agent à qui l'on a dit « ne lis que dans ce dossier ».
        let within = stringParam(params, "within", "output_root").trimmingCharacters(in: .whitespacesAndNewlines)
        if params["within"] != nil || params["output_root"] != nil {
            let root = canonicalPath((within as NSString).expandingTildeInPath)
            guard root.hasPrefix("/"), root.count > 1 else { return fail("invalid_params", "within must be an absolute folder") }
            guard path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return fail("outside_folder", "\(path) is not inside \(root): not read") }
        }
        // `reference` : un second fichier, comparé au premier (niveaux et équilibre des bandes). Contrôlé avant toute lecture.
        var referencePath: String? = nil
        if params["reference"] != nil || params["compare_to"] != nil {
            let givenReference = stringParam(params, "reference", "compare_to").trimmingCharacters(in: .whitespacesAndNewlines)
            guard givenReference.hasPrefix("/") || givenReference.hasPrefix("~") else {
                return fail("invalid_params", "reference must be the absolute path of an audio file (or start with ~)")
            }
            let candidate = canonicalPath((givenReference as NSString).expandingTildeInPath)
            var referenceIsDirectory: ObjCBool = false
            guard fm.fileExists(atPath: candidate, isDirectory: &referenceIsDirectory) else { return fail("file_not_found", "no reference file at \(candidate)") }
            guard !referenceIsDirectory.boolValue else { return fail("invalid_params", "\(candidate) is a folder: reference must be one audio file") }
            if params["within"] != nil || params["output_root"] != nil {
                let root = canonicalPath((within as NSString).expandingTildeInPath)
                guard candidate.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return fail("outside_folder", "\(candidate) is not inside \(root): not read") }
            }
            guard candidate != path else { return fail("invalid_params", "reference is the file itself: give another file to compare it with") }
            referencePath = candidate
        }
        var maxSeconds = 900.0
        if params["max_seconds"] != nil {
            guard let m = doubleParamOrNil(params, "max_seconds", "max_input_duration_seconds"), (1...3600).contains(m) else {
                return fail("invalid_params", "max_seconds must be between 1 and 3600")
            }
            maxSeconds = m
        }
        let fileSize = ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
        if let limit = intParamOrNil(params, "max_file_size_bytes", "max_input_file_size_bytes"), fileSize > Int64(limit) {
            return fail("file_too_large", "the file is \(fileSize) bytes, above max_file_size_bytes \(limit): not read")
        }

        let url = URL(fileURLWithPath: path)
        let read: (channels: [[Float]], sampleRate: Double, bitDepth: Int, format: String)
        let totalFrames: Int64
        do {
            totalFrames = try AVAudioFileLength(url)
            read = try AudioMeasure.read(url, maxSeconds: maxSeconds)
        } catch {
            return fail("unreadable_audio", "the file could not be read as audio: \(error.localizedDescription)")
        }
        let sampleRate = read.sampleRate
        let analysedFrames = read.channels.first?.count ?? 0
        let duration = Double(totalFrames) / sampleRate
        let complete = Int64(analysedFrames) >= totalFrames
        let levels = AudioMeasure.levels(read.channels, sampleRate: sampleRate)
        let peak = levels.peakDb.max() ?? -.infinity
        let rmsLinear = read.channels.isEmpty ? 0 : sqrt(levels.rmsDb.map { $0.isFinite ? pow(10, $0 / 10) : 0 }.reduce(0, +) / Double(read.channels.count))
        let rms = AudioMeasure.db(rmsLinear)

        // Part du fichier presque silencieuse : blocs de 100 ms dont le niveau moyen est sous le seuil.
        let nearSilenceDb = doubleParamOrNil(params, "near_silence_db", "near_silence_dbfs") ?? -60
        let silenceRatio = AudioMeasure.silenceRatio(read.channels, sampleRate: sampleRate, belowDb: nearSilenceDb)

        var o: [String: Any] = [
            "tool": toolName, "command": "audio_analyze", "path": path, "file_size_bytes": fileSize,
            "format": read.format, "sample_rate": Int(sampleRate), "channels": read.channels.count,
            "duration_s": round2(duration), "analysed_s": round2(Double(analysedFrames) / sampleRate), "complete": complete,
            "peak_db": round1(peak), "peak_db_per_channel": levels.peakDb.map(round1),
            "rms_db": round1(rms), "rms_db_per_channel": levels.rmsDb.map(round1),
            "crest_db": peak.isFinite && rms.isFinite ? round1(peak - rms) : NSNull() as Any,
            "lufs_integrated": levels.lufs.map(round1) ?? NSNull() as Any,
            "clipped_samples": levels.clippedSamples,
            "dc_offset": levels.dcOffset.map { ($0 * 100000).rounded() / 100000 },
            "silence_at_start_s": round2(levels.silentStartSeconds), "silence_at_end_s": round2(levels.silentEndSeconds),
            "silence_ratio": round2(silenceRatio), "near_silence_db": nearSilenceDb,
            "note": "measured on the file itself (the server cannot hear what Logic plays). lufs_integrated follows ITU-R BS.1770 with gating; peak is the sample peak, not the true peak",
        ]
        if read.bitDepth > 0 { o["bit_depth"] = read.bitDepth }
        if !complete {
            let cappedByMemory = Double(analysedFrames) < min(Double(totalFrames), maxSeconds * sampleRate) - 1
            o["partial_reason"] = cappedByMemory
                ? "only the first \(Int(Double(analysedFrames) / sampleRate)) s were analysed (memory limit of \(AudioMeasure.maxSamples / 1_000_000) million samples): bounce a shorter section to measure the rest"
                : "only the first \(Int(maxSeconds)) s were analysed: raise max_seconds (3600 at most) to read more"
        }
        if read.channels.count > 2 { o["lufs_note"] = "loudness is not computed for more than 2 channels (BS.1770 weights each surround channel by its position, unknown here)" }
        if !peak.isFinite { o["silent"] = true }

        // Contrôles demandés : chacun dit ce qui était attendu, ce qui a été mesuré, et s'il passe.
        var checks: [[String: Any]] = []
        func check(_ name: String, expected: Any, measured: Any, _ passed: Bool) {
            checks.append(["check": name, "expected": expected, "measured": measured, "passed": passed])
        }
        var badParam: String? = nil
        func number(_ keys: String...) -> Double? {
            for key in keys where params[key] != nil {
                guard let v = doubleParamOrNil(params, key), v.isFinite else { badParam = key; return nil }
                return v
            }
            return nil
        }
        if let v = number("min_duration_s", "min_duration_seconds") { check("min_duration_s", expected: v, measured: round2(duration), duration >= v) }
        if let v = number("expected_duration_s", "expected_duration_seconds") {
            let drift = number("max_duration_drift_s", "max_duration_drift_seconds") ?? 0.5
            check("expected_duration_s", expected: "\(v) ± \(drift)", measured: round2(duration), abs(duration - v) <= drift)
        }
        if let v = number("min_file_size_bytes") { check("min_file_size_bytes", expected: v, measured: fileSize, Double(fileSize) >= v) }
        if let v = number("max_peak_db", "max_peak_dbfs") { check("max_peak_db", expected: v, measured: round1(peak), !peak.isFinite || peak <= v) }
        if let v = number("max_silence_ratio") { check("max_silence_ratio", expected: v, measured: round2(silenceRatio), silenceRatio <= v) }
        if let v = number("expected_sample_rate") { check("expected_sample_rate", expected: v, measured: Int(sampleRate), v == sampleRate) }
        if let v = number("expected_channels", "expected_channel_count") { check("expected_channels", expected: v, measured: read.channels.count, v == Double(read.channels.count)) }
        if let v = number("min_lufs") { check("min_lufs", expected: v, measured: levels.lufs.map(round1) ?? NSNull() as Any, (levels.lufs ?? -.infinity) >= v) }
        if let v = number("max_lufs") { check("max_lufs", expected: v, measured: levels.lufs.map(round1) ?? NSNull() as Any, (levels.lufs ?? -.infinity) <= v) }
        if boolParamOrNil(params, "no_clipping") == true { check("no_clipping", expected: 0, measured: levels.clippedSamples, levels.clippedSamples == 0) }
        if let badParam { return fail("invalid_params", "\(badParam) must be a number") }

        let wantsEq = boolParamOrNil(params, "eq", "recommend_eq") == true
        if boolParamOrNil(params, "spectrum") == true || wantsEq {
            let spectrum = peak.isFinite ? AudioMeasure.averageSpectrum(read.channels) : []
            if !peak.isFinite {
                o["spectrum_note"] = "the file is silent: there is no spectrum to read"
                if wantsEq { o["eq"] = [] as [Any]; o["eq_reason"] = "the file is silent" }
            } else if spectrum.isEmpty {
                o["spectrum_note"] = "the file is too short for a spectrum (8192 samples needed)"
            } else {
                let binWidth = sampleRate / 2 / Double(spectrum.count)
                let bands = AudioMeasure.bands(spectrum, sampleRate: sampleRate)
                o["bands"] = bands.map { band -> [String: Any] in
                    // Une bande au-dessus de la moitié de la fréquence d'échantillonnage n'a rien de mesurable.
                    let measured = band.low < sampleRate / 2
                    return ["band": band.name, "from_hz": band.low, "to_hz": band.high, "share_db": measured ? round1(band.db) : NSNull() as Any, "measured": measured]
                }
                o["bands_note"] = "share_db is each band's energy relative to the whole 20 Hz-20 kHz energy (0 dB would be all of it)"
                let centroid = AudioMeasure.centroid(spectrum, sampleRate: sampleRate)
                o["spectral_centroid_hz"] = centroid.rounded()
                let found = AudioMeasure.resonances(spectrum, sampleRate: sampleRate)
                let harmonic = AudioMeasure.harmonicMembers(found.map(\.frequency))
                let resonances = found.enumerated().filter { !harmonic.contains($0.offset) }.map(\.element)
                o["resonances"] = resonances.map { ["frequency_hz": ($0.frequency).rounded(), "above_neighbourhood_db": round1($0.excessDb)] as [String: Any] }
                if !harmonic.isEmpty {
                    o["harmonic_peaks"] = found.enumerated().filter { harmonic.contains($0.offset) }.map { ["frequency_hz": $0.element.frequency.rounded()] as [String: Any] }
                    o["harmonic_note"] = "these peaks form a harmonic series: they are notes being played, not resonances, and no cut is proposed for them"
                }
                o["frequency_peaks"] = AudioMeasure.peaks(spectrum, sampleRate: sampleRate).map { ["frequency_hz": $0.frequency.rounded(), "level_db": round1($0.db)] as [String: Any] }
                o["frequency_resolution_hz"] = round2(binWidth)
                o["character_guess"] = AudioMeasure.characterGuess(bands: bands, centroid: centroid, crestDb: peak - rms)
                o["character_note"] = "a coarse guess from the spectrum balance, not a measurement: noise reads as percussive, a pure tone as sustained"
                if wantsEq {
                    // Sous un certain niveau il n'y a rien à égaliser : on le dit au lieu de proposer.
                    var floorDb = -36.0
                    if let level = doubleParamOrNil(params, "minimum_level") { floorDb = level * 40 - 60 }
                    if let v = doubleParamOrNil(params, "min_rms_db") { floorDb = v }
                    if !rms.isFinite || rms < floorDb {
                        o["eq"] = [] as [Any]
                        o["eq_reason"] = "the file is too quiet (rms \(round1(rms)) dB, floor \(round1(floorDb)) dB) for a recommendation to mean anything"
                    } else {
                        let cuts = resonances.map { resonance -> [String: Any] in
                            let width = AudioMeasure.widthHz(spectrum, at: resonance.frequency, sampleRate: sampleRate)
                            let limited = width <= 2.5 * binWidth
                            let q = min(max(resonance.frequency / max(width, binWidth), 0.5), 16)
                            let over = resonance.excessDb - 9
                            var confidence = min(max(over / 9, 0), 1)
                            if limited { confidence = min(confidence, 0.5) }
                            return ["type": "peak", "frequency_hz": resonance.frequency.rounded(), "gain_db": -round2(min(max(over / 2 + 2, 2), 6)),
                                    "q": round2(q), "q_is_lower_bound": limited, "prominence_db": round1(resonance.excessDb), "confidence": round2(confidence),
                                    "reason": "a narrow peak stands \(round1(resonance.excessDb)) dB above its third-octave neighbourhood"]
                        }
                        o["eq"] = cuts
                        o["eq_reason"] = cuts.isEmpty ? "no narrow resonance stands 9 dB or more above its neighbourhood: nothing to cut on these grounds"
                            : "cuts to try, weakest confidence = just above the detection threshold. Apply one with eq_band {track, slot, band: 'peak1'…, frequency, gain, q, confirmed: true}, then listen: the ears decide"
                    }
                }
            }
        }
        if let referencePath {
            // Comparaison : les niveaux des deux fichiers, puis l'équilibre de leurs bandes, côte à côte.
            let other: (channels: [[Float]], sampleRate: Double, bitDepth: Int, format: String)
            let otherFrames: Int64
            do {
                otherFrames = try AVAudioFileLength(URL(fileURLWithPath: referencePath))
                other = try AudioMeasure.read(URL(fileURLWithPath: referencePath), maxSeconds: maxSeconds)
            } catch {
                return fail("unreadable_audio", "the reference could not be read as audio: \(error.localizedDescription)")
            }
            let otherLevels = AudioMeasure.levels(other.channels, sampleRate: other.sampleRate)
            let otherPeak = otherLevels.peakDb.max() ?? -.infinity
            let otherRmsLinear = other.channels.isEmpty ? 0 : sqrt(otherLevels.rmsDb.map { $0.isFinite ? pow(10, $0 / 10) : 0 }.reduce(0, +) / Double(other.channels.count))
            let otherRms = AudioMeasure.db(otherRmsLinear)
            let otherDuration = Double(otherFrames) / other.sampleRate
            func delta(_ a: Double, _ b: Double) -> Any { a.isFinite && b.isFinite ? round1(a - b) : NSNull() as Any }
            var reference: [String: Any] = [
                "path": referencePath, "sample_rate": Int(other.sampleRate), "channels": other.channels.count, "duration_s": round2(otherDuration),
                "peak_db": round1(otherPeak), "rms_db": round1(otherRms),
                "crest_db": otherPeak.isFinite && otherRms.isFinite ? round1(otherPeak - otherRms) : NSNull() as Any,
                "lufs_integrated": otherLevels.lufs.map(round1) ?? NSNull() as Any,
            ]
            var difference: [String: Any] = [
                "peak_db": delta(peak, otherPeak), "rms_db": delta(rms, otherRms), "crest_db": delta(peak - rms, otherPeak - otherRms),
                "lufs": delta(levels.lufs ?? .nan, otherLevels.lufs ?? .nan), "duration_s": round2(duration - otherDuration),
            ]
            let mine = peak.isFinite ? AudioMeasure.averageSpectrum(read.channels) : []
            let theirs = otherPeak.isFinite ? AudioMeasure.averageSpectrum(other.channels) : []
            if mine.isEmpty || theirs.isEmpty {
                o["toward_reference"] = [] as [Any]
                o["toward_reference_note"] = "one of the two files is silent or shorter than 8192 samples: only the levels are compared"
            } else {
                // Une bande presque vide (moins d'un millionième de l'énergie) n'a pas de chiffre qui veuille dire quelque chose.
                let floorDb = -60.0
                let top = min(sampleRate, other.sampleRate) / 2
                var rows: [[String: Any]] = [], moves: [[String: Any]] = []
                for (a, b) in zip(AudioMeasure.bands(mine, sampleRate: sampleRate), AudioMeasure.bands(theirs, sampleRate: other.sampleRate)) where a.low < top {
                    var row: [String: Any] = ["band": a.name, "from_hz": a.low, "to_hz": a.high,
                                              "this_file_db": round1(max(a.db, floorDb)), "reference_db": round1(max(b.db, floorDb))]
                    if a.db < floorDb, b.db < floorDb {
                        row["difference_db"] = NSNull()
                        row["note"] = "almost nothing in this band in either file"
                    } else {
                        let d = max(a.db, floorDb) - max(b.db, floorDb)
                        row["difference_db"] = round1(d)
                        if abs(d) >= 2 { moves.append(["band": a.name, "from_hz": a.low, "to_hz": a.high, "gain_db": round1(max(-6, min(6, -d)))]) }
                    }
                    rows.append(row)
                }
                difference["bands"] = rows
                let centroid = AudioMeasure.centroid(mine, sampleRate: sampleRate), otherCentroid = AudioMeasure.centroid(theirs, sampleRate: other.sampleRate)
                reference["spectral_centroid_hz"] = otherCentroid.rounded()
                difference["spectral_centroid_hz"] = (centroid - otherCentroid).rounded()
                o["toward_reference"] = moves
                o["toward_reference_note"] = moves.isEmpty
                    ? "no band is 2 dB or more away from the reference's balance: nothing to move on these grounds"
                    : "broad moves that would bring this file's balance closer to the reference: the opposite of each difference of 2 dB or more, never beyond 6 dB. A starting point for eq_band on the track or the output, then listen: the ears decide. Loudness is a separate matter (difference.lufs)"
            }
            o["reference"] = reference
            o["difference"] = difference
            o["difference_note"] = "this file minus the reference: +2 means this file has 2 dB more. Band figures compare the BALANCE of each file (each band against that file's own 20 Hz-20 kHz total), not its level: read lufs, rms_db and peak_db for the level"
        }
        if !checks.isEmpty {
            o["checks"] = checks
            let failed = checks.filter { ($0["passed"] as? Bool) == false }.compactMap { $0["check"] as? String }
            o["checks_passed"] = failed.isEmpty
            if !failed.isEmpty {
                return unverified(o.merging(["error": "checks_failed", "hint": "the file was read, but these checks did not pass: " + failed.joined(separator: ", ")]) { $1 })
            }
        }
        return ok(o)
    }

    /// Nombre total d'échantillons par canal d'un fichier audio.
    private static func AVAudioFileLength(_ url: URL) throws -> Int64 { try AudioMeasure.length(url) }

    // MARK: - project_audit

    struct AuditStep {
        let id: String
        let what: String
        let why: String
        let risk: String
        /// Vrai si `project_cleanup {action: 'apply', step}` sait le faire lui-même.
        let appliesItself: Bool
        /// Ce qu'il faut de plus pour l'appliquer (des noms, par exemple).
        let needs: String?
        /// La commande équivalente, pour qui préfère la passer lui-même.
        let command: [String: Any]?
        /// Les pistes visées (index de la liste des pistes).
        let tracks: [Int]

        var json: [String: Any] {
            var o: [String: Any] = ["id": id, "what": what, "why": why, "risk": risk, "applies_itself": appliesItself, "tracks": tracks]
            if let needs { o["needs"] = needs }
            if let command { o["by_hand"] = command }
            return o
        }
    }

    struct TrackFacts {
        let index: Int
        let name: String
        let mute: Bool?
        let solo: Bool?
        let armed: Bool?
        let regionKinds: [String]
        /// Index de sa tranche dans le Mixer, quand le Mixer est visible et que la correspondance est sûre.
        let strip: Int?
        let instrument: InstrumentSlot
    }

    enum InstrumentSlot: Equatable { case notAnInstrument, loaded(String), empty, unknown }

    /// L'instrument d'une tranche : ce n'est pas une tranche d'instrument, il est chargé (son nom), l'emplacement est vide,
    /// ou on ne sait pas. Une tranche d'instrument se reconnaît à son emplacement d'effet MIDI ; l'instrument est le
    /// plug-in posé entre cet emplacement et le premier effet audio.
    static func instrumentSlot(of strip: AXUIElement) -> InstrumentSlot {
        let kids = children(strip)
        func help(_ e: AXUIElement) -> String { str(e, kAXHelpAttribute) }
        // Hors de la vue (volet Mixer trop court), Logic décrit l'emplacement d'instrument « input » et son état est périmé
        // (mesuré le 11/11/2026 : ES2 lu « input », contourné, alors qu'il jouait) : on ne lit que ce qui est visible.
        if let empty = kids.first(where: { str($0, kAXRoleAttribute) == "AXButton" && help($0).hasPrefix("Instrument slot") }) {
            return isVisibleInWindow(empty) ? .empty : .unknown
        }
        guard let midi = kids.first(where: { help($0).hasPrefix("MIDI Effect slot") || str($0, kAXDescriptionAttribute) == "MIDI plug-in" }) else {
            return .notAnInstrument
        }
        let midiTop = position(midi).y
        let firstEffectTop = Logic.insertSlots(of: strip).map { position($0.element).y }.min() ?? .greatestFiniteMagnitude
        let between = kids.filter { kid in
            guard str(kid, kAXRoleAttribute) == "AXGroup" else { return false }
            let parts = children(kid).map { str($0, kAXDescriptionAttribute) }
            let top = position(kid).y
            return parts.contains("bypass") && parts.contains("open") && top > midiTop && top < firstEffectTop
        }
        if let instrument = between.min(by: { position($0).y < position($1).y }) {
            let name = str(instrument, kAXDescriptionAttribute)
            guard isVisibleInWindow(instrument), name != "input", !name.isEmpty else { return .unknown }
            return .loaded(name)
        }
        return .unknown
    }

    /// Vrai si les tranches du Mixer suivent l'ordre des pistes : la suite des noms des pistes affichées se retrouve, d'un seul
    /// tenant, dans la suite des noms des tranches qui portent un nom de piste. Mesuré le 11/11/2026 : après un tri de pistes
    /// annulé, Logic a remis la liste des pistes mais PAS l'ordre des tranches ; apparier les pistes de même nom par leur rang
    /// visait alors la mauvaise tranche.
    static func stripsFollowTrackOrder(stripNames: [String], trackNames: [String]) -> Bool {
        guard !trackNames.isEmpty else { return true }
        let known = Set(trackNames)
        let filtered = stripNames.filter { known.contains($0) }
        guard filtered.count >= trackNames.count else { return false }
        for start in 0...(filtered.count - trackNames.count) where Array(filtered[start..<(start + trackNames.count)]) == trackNames { return true }
        return false
    }

    /// Un nom porté par une seule piste et une seule tranche s'apparie toujours ; un nom partagé, seulement si les tranches
    /// suivent l'ordre des pistes.
    static func rankMatchAllowed(sameCount: Int, strips: [AXUIElement], headers: [AXUIElement]) -> Bool {
        sameCount == 1 || stripsFollowTrackOrder(stripNames: strips.map { str($0, kAXDescriptionAttribute) },
                                                 trackNames: headers.map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) })
    }

    /// La tranche du Mixer de chaque piste de la liste : même nom, même rang parmi les pistes de ce nom. Rien quand le compte
    /// des tranches et des pistes d'un nom diffère, ni pour un nom partagé quand les ordres diffèrent (on ne devine pas).
    static func stripIndexByTrack(headers: [AXUIElement], strips: [AXUIElement]) -> [Int: Int] {
        let stripNames = strips.map { str($0, kAXDescriptionAttribute) }
        let ordersAgree = stripsFollowTrackOrder(stripNames: stripNames, trackNames: headers.map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) })
        var byName: [String: [Int]] = [:]
        for header in headers {
            let label = str(header, kAXDescriptionAttribute)
            guard let index = Logic.trackIndex(fromLabel: label) else { continue }
            byName[Logic.trackName(fromLabel: label), default: []].append(index)
        }
        var map: [Int: Int] = [:]
        for (name, trackIndexes) in byName {
            let sameStrips = stripNames.indices.filter { stripNames[$0] == name }
            guard sameStrips.count == trackIndexes.count, sameStrips.count == 1 || ordersAgree else { continue }
            for (rank, trackIndex) in trackIndexes.sorted().enumerated() { map[trackIndex] = sameStrips[rank] }
        }
        return map
    }

    static let defaultTrackName = try! NSRegularExpression(pattern: #"^(Audio|Inst|MIDI|Aux|Track|Instrument|Drummer|External MIDI|Software Instrument)\s*\d*$"#)

    static func plural(_ n: Int, _ noun: String) -> String { n == 1 ? "1 \(noun)" : "\(n) \(noun)s" }

    static func slug(_ text: String) -> String {
        let mapped = text.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "_" }
        let joined = String(mapped).split(separator: "_").joined(separator: "_")
        return joined.isEmpty ? "unnamed" : String(joined.prefix(40))
    }

    /// Le tour du projet, sans rien changer. Rend le rapport, et les faits par piste pour qui applique un geste ensuite.
    static func projectAudit(app: AXUIElement, main: AXUIElement, withMarkers: Bool) async -> (report: [String: Any], steps: [AuditStep], tracks: [TrackFacts]) {
        var findings: [[String: Any]] = []
        func finding(_ code: String, _ severity: String, _ area: String, _ message: String, tracks: [Int] = []) {
            var f: [String: Any] = ["code": code, "severity": severity, "area": area, "message": message]
            if !tracks.isEmpty { f["tracks"] = tracks }
            findings.append(f)
        }
        var steps: [AuditStep] = []

        // Un dialogue ouvert bloque tout bounce et tout export, et la plupart des commandes.
        let dialog = alertWindow(app) ?? sheets(app).last ?? windows(app).first(where: { isDialogLike($0) })
        if let dialog {
            let described = describeDialog(dialog)
            let said = ((described["texts"] as? [String])?.first ?? described["title"] as? String ?? "").prefix(160)
            finding("dialog_open", "blocker", "system", "a Logic dialog is open and waits for an answer" + (said.isEmpty ? "" : " ('\(said)')") + ": read it with dialog {} and answer it first")
        }

        let project = projectReport(app: app, main: main)
        if (project["saved_once"] as? Bool) == false {
            finding("project_never_saved", "warn", "project", "the project has never been saved: it lives only in Logic's memory (project {action: 'save_as', …})")
        } else if (project["save_enabled_last_seen"] as? Bool) == true {
            finding("unsaved_changes", "info", "project", "File > Save was enabled the last time the File menu was read: there may be unsaved changes")
        }
        let transport = transportState(main)
        if (transport["recording"] as? Bool) == true {
            finding("recording_in_progress", "blocker", "transport", "Logic is recording: stop first (record {action: 'stop', confirmed: true})")
        } else if (transport["playing"] as? Bool) == true {
            finding("playing", "warn", "transport", "Logic is playing: stop before a bounce or an export (transport {action: 'stop'})")
        }
        if transport["playing"] is NSNull { finding("transport_unread", "warn", "transport", "the play state could not be read in the control bar") }
        if (transport["cycle_on"] as? Bool) == true {
            finding("cycle_on", "info", "transport", "the cycle is on: a bounce takes the cycle range by default, and recording starts at the cycle start")
        }

        // Pistes : en-têtes de la liste, régions visibles, et tranche du Mixer quand il est montré.
        let headers = Logic.trackHeaders(main)
        let seen = Logic.regions(main)
        let strips = fastMixerStrips()
        let stripOf = stripIndexByTrack(headers: headers, strips: strips)
        // La tranche de gauche de l'inspecteur est celle de la piste sélectionnée : son instrument y est toujours visible.
        let inspector = inspectorLeftStrip(main)
        let selectedHeaders = headers.filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
        var facts: [TrackFacts] = []
        for header in headers {
            let row = trackRow(header, regions: seen.regions)
            let index = row["index"] as? Int ?? -1
            let kinds = (row["regions"] as? [[String: Any]] ?? []).compactMap { $0["kind"] as? String }
            let strip = stripOf[index]
            var instrument = strip.map { instrumentSlot(of: strips[$0]) } ?? .unknown
            if instrument == .unknown, selectedHeaders.count == 1, CFEqual(selectedHeaders[0], header), let inspector,
               str(inspector, kAXDescriptionAttribute) == (row["name"] as? String ?? "") {
                instrument = instrumentSlot(of: inspector)
            }
            facts.append(TrackFacts(index: index, name: row["name"] as? String ?? "", mute: row["mute"] as? Bool, solo: row["solo"] as? Bool,
                                    armed: row["record_enabled"] as? Bool, regionKinds: kinds, strip: strip, instrument: instrument))
        }
        if headers.isEmpty {
            finding("no_tracks", "info", "tracks", "no track is shown in the track list (empty project, or the Tracks area is hidden)")
        }
        if seen.laneCount < seen.trackCount {
            finding("regions_partly_read", "warn", "regions", "\(seen.trackCount) tracks are listed but only \(seen.laneCount) lanes are visible in the Tracks area: regions of the hidden lanes are not counted (make the Tracks area taller, or zoom {fit: true})")
        }
        // Noms en double.
        var groups: [String: [Int]] = [:]
        for f in facts where !f.name.isEmpty { groups[f.name, default: []].append(f.index) }
        for (name, indexes) in groups.sorted(by: { $0.value[0] < $1.value[0] }) where indexes.count > 1 {
            finding("duplicate_track_names", "warn", "tracks", "\(indexes.count) tracks are named '\(name)': an export gives them numbered file names, and commands by name cannot tell them apart", tracks: indexes)
            steps.append(AuditStep(id: "rename_duplicates_\(slug(name))", what: "Give each of the \(indexes.count) tracks named '\(name)' its own name.",
                                   why: "exported files and name-based commands need distinct names", risk: "low",
                                   appliesItself: true, needs: "names: {\"<track index>\": \"new name\", …} for the tracks to rename (the others keep their name)",
                                   command: ["command": "track_rename", "params": ["index": indexes[0], "to": "…", "confirmed": true] as [String: Any]], tracks: indexes))
        }
        // Noms par défaut ou vides.
        let placeholders = facts.filter { f in
            f.name.trimmingCharacters(in: .whitespaces).isEmpty
                || defaultTrackName.firstMatch(in: f.name, range: NSRange(f.name.startIndex..., in: f.name)) != nil
        }.map(\.index)
        if !placeholders.isEmpty {
            finding("default_track_names", "warn", "tracks", "\(plural(placeholders.count, "track")) still \(placeholders.count == 1 ? "has" : "have") a default or empty name: exported files will be hard to tell apart", tracks: placeholders)
            steps.append(AuditStep(id: "rename_default_names", what: "Name the tracks that still have a default name.",
                                   why: "a file called 'Audio 2.wav' says nothing to whoever receives it", risk: "low",
                                   appliesItself: true, needs: "names: {\"<track index>\": \"new name\", …}",
                                   command: ["command": "track_rename", "params": ["index": placeholders[0], "to": "…", "confirmed": true] as [String: Any]], tracks: placeholders))
        }
        // Pistes sans région visible.
        let empty = facts.filter { $0.regionKinds.isEmpty }.map(\.index)
        if !empty.isEmpty, !headers.isEmpty {
            finding("empty_tracks", "info", "tracks", "\(plural(empty.count, "track")) \(empty.count == 1 ? "shows" : "show") no region" + (seen.laneCount < seen.trackCount ? " (among the lanes that are visible)" : ""), tracks: empty)
            steps.append(AuditStep(id: "review_empty_tracks", what: "Look at the tracks without any region; delete only the ones you do not need.",
                                   why: "empty tracks export as silent files", risk: "medium: deleting a track cannot be undone by this server once the project is saved",
                                   appliesItself: false, needs: nil,
                                   command: ["command": "track_delete", "params": ["index": empty[0], "confirmed": true] as [String: Any]], tracks: empty))
        }
        // Mute, solo, armement.
        let soloed = facts.filter { $0.solo == true }.map(\.index)
        let muted = facts.filter { $0.mute == true }.map(\.index)
        let armed = facts.filter { $0.armed == true }.map(\.index)
        let unread = facts.filter { $0.mute == nil || $0.solo == nil }.map(\.index)
        if !soloed.isEmpty {
            finding("soloed_tracks", "warn", "export", "\(plural(soloed.count, "track")) \(soloed.count == 1 ? "is" : "are") soloed: a bounce would carry nothing else", tracks: soloed)
            steps.append(AuditStep(id: "clear_solo", what: "Turn solo off on every soloed track.", why: "a forgotten solo silences the rest of the mix in a bounce",
                                   risk: "low", appliesItself: true, needs: nil,
                                   command: ["command": "solo", "params": ["strip": facts.first { $0.index == soloed[0] }?.name ?? "", "on": false, "confirmed": true] as [String: Any]], tracks: soloed))
        }
        if !muted.isEmpty { finding("muted_tracks", "info", "export", "\(plural(muted.count, "track")) \(muted.count == 1 ? "is" : "are") muted: silent in a bounce (maybe on purpose)", tracks: muted) }
        if !armed.isEmpty {
            finding("armed_tracks", "warn", "export", "\(plural(armed.count, "track")) \(armed.count == 1 ? "is" : "are") record-enabled: Record would write there", tracks: armed)
            steps.append(AuditStep(id: "clear_arm", what: "Turn record-enable off on every armed track.", why: "an armed track records as soon as Record is pressed",
                                   risk: "low", appliesItself: true, needs: nil,
                                   command: ["command": "arm", "params": ["strip": facts.first { $0.index == armed[0] }?.name ?? "", "on": false, "confirmed": true] as [String: Any]], tracks: armed))
        }
        let mutedAndSoloed = facts.filter { $0.mute == true && $0.solo == true }.map(\.index)
        if !mutedAndSoloed.isEmpty { finding("muted_and_soloed", "warn", "tracks", "tracks both muted and soloed: which one is meant?", tracks: mutedAndSoloed) }
        let mutedAndArmed = facts.filter { $0.mute == true && $0.armed == true }.map(\.index)
        if !mutedAndArmed.isEmpty { finding("muted_and_armed", "warn", "tracks", "tracks both muted and record-enabled", tracks: mutedAndArmed) }
        if !unread.isEmpty {
            finding("track_switches_unread", "warn", "tracks", "the Mute or Solo switch of \(plural(unread.count, "track header")) is not shown, so their state is unknown, not off (right-click a track header > Track Header Components)", tracks: unread)
        }

        // Mixer : plug-ins posés, instruments absents.
        var mixer: [String: Any] = ["visible": !strips.isEmpty, "strip_count": strips.count]
        if strips.isEmpty {
            finding("mixer_not_visible", "warn", "mixer", "the Mixer is not shown: plug-ins and instruments were not read")
            steps.append(AuditStep(id: "show_mixer", what: "Show the Mixer, then run the audit again.", why: "plug-ins, instruments and outputs are read on the mixer strips",
                                   risk: "none: it only changes what is on screen", appliesItself: true, needs: nil,
                                   command: ["command": "panel", "params": ["name": "Mixer", "on": true] as [String: Any]], tracks: []))
        } else {
            var occupied: [[String: Any]] = []
            for (index, strip) in strips.enumerated() {
                for slot in Logic.insertSlots(of: strip) where slot.occupied {
                    occupied.append(["track": index, "strip": str(strip, kAXDescriptionAttribute), "slot": slot.index, "name": slot.name ?? "?"])
                }
            }
            mixer["plugins"] = occupied
            if !occupied.isEmpty { finding("plugins_present", "info", "plugins", "\(plural(occupied.count, "effect plug-in")) inserted (listed under mixer.plugins)") }
            // Régions MIDI sur une tranche d'instrument vide : rien ne sonnera.
            let silentInstruments = facts.filter { $0.instrument == .empty && $0.regionKinds.contains("midi") }.map(\.index)
            if !silentInstruments.isEmpty {
                finding("midi_regions_without_instrument", "blocker", "export", "MIDI regions sit on tracks whose instrument slot is empty: they will render as silence", tracks: silentInstruments)
            }
            // Régions MIDI sur une piste sans tranche d'instrument reconnue : MIDI externe probable, rien dans un bounce.
            let external = facts.filter { $0.regionKinds.contains("midi") && $0.strip != nil && $0.instrument == .notAnInstrument }.map(\.index)
            if !external.isEmpty {
                finding("midi_regions_without_sound_source", "blocker", "export", "MIDI regions sit on tracks whose strip holds no software instrument (External MIDI?): an offline bounce does not record what an outside synth plays", tracks: external)
            }
            // Instrument « External » (piste MIDI externe) : il envoie le MIDI à un appareil extérieur ; un bounce hors ligne
            // n'en garde rien, sauf si l'appareil revient par une entrée audio réglée dans le plug-in.
            let externalPlugin = facts.filter { fact in
                guard case .loaded(let name) = fact.instrument else { return false }
                return name.hasPrefix("External") && fact.regionKinds.contains("midi")
            }.map(\.index)
            if !externalPlugin.isEmpty {
                finding("midi_regions_on_external_instrument", "warn", "export", "MIDI regions play through the External instrument (an outside synth): an offline bounce only carries it if its audio comes back through the plug-in's input, and only in a real-time bounce", tracks: externalPlugin)
            }
            let notRead = facts.filter { $0.strip != nil && $0.instrument == .unknown && $0.regionKinds.contains("midi") }.map(\.index)
            if !notRead.isEmpty {
                finding("instruments_not_read", "info", "mixer", "the instrument slot of \(plural(notRead.count, "track")) with MIDI regions is out of view in the Mixer, so whether it holds an instrument was not checked (make the Mixer taller)", tracks: notRead)
            }
            let unmatched = facts.filter { $0.strip == nil }.map(\.index)
            if !unmatched.isEmpty {
                finding("strips_not_matched", "info", "mixer", "\(plural(unmatched.count, "track")) could not be matched to one mixer strip by name (the Mixer shows another set of strips, or names differ): their instrument was not checked", tracks: unmatched)
            }
        }

        // Marqueurs : la Marker List s'ouvre le temps de la lecture, puis se referme.
        var markerRows: [[String: Any]]? = nil
        if withMarkers, dialog == nil {
            let listed = await markerCommand(app: app, main: main, params: ["action": .string("list")])
            if listed.isError != true, case .text(let text, _, _)? = listed.content.first, let data = text.data(using: .utf8),
               let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let rows = decoded["markers"] as? [[String: Any]] {
                markerRows = rows.map { ["bar": $0["bar"] ?? NSNull(), "name": $0["name"] ?? ""] }
                if rows.isEmpty {
                    finding("no_markers", "info", "markers", "the project has no marker: sections (intro, verse, drop…) are not named")
                    steps.append(AuditStep(id: "plan_markers", what: "Decide the section names and their bars, then create the markers.",
                                           why: "markers make 'go to the drop' and section bounces possible", risk: "low", appliesItself: false, needs: nil,
                                           command: ["command": "marker", "params": ["action": "create", "bar": 1, "name": "Intro", "confirmed": true] as [String: Any]], tracks: []))
                }
            } else {
                finding("markers_unread", "info", "markers", "the Marker List could not be read")
            }
        }

        let worst = findings.contains { $0["severity"] as? String == "blocker" } ? "blocked"
            : (findings.contains { $0["severity"] as? String == "warn" } ? "attention" : "clean")
        var report: [String: Any] = [
            "status": worst, "read_only": true,
            "project": project, "transport": transport,
            "tracks": ["count": facts.count, "soloed": soloed, "muted": muted, "armed": armed, "empty": empty,
                       "names": facts.map { ["index": $0.index, "name": $0.name] as [String: Any] }] as [String: Any],
            "regions": ["visible": seen.regions.count, "lanes_visible": seen.laneCount] as [String: Any],
            "mixer": mixer,
            "instruments": facts.compactMap { fact -> [String: Any]? in
                switch fact.instrument {
                case .loaded(let name): return ["index": fact.index, "instrument": name]
                case .empty: return ["index": fact.index, "instrument": NSNull()]
                case .unknown: return fact.strip == nil ? nil : ["index": fact.index, "instrument": "not read"]
                case .notAnInstrument: return nil
                }
            },
            "findings": findings,
            "cleanup": steps.map(\.json),
            "note": "status: clean (nothing found), attention (warnings), blocked (a bounce or an export would fail or come out wrong). Nothing was changed. Apply a step with project_cleanup {action: 'apply', step: '<id>', confirmed: true}",
        ]
        if let markerRows { report["markers"] = markerRows }
        return (report, steps, facts)
    }

    // MARK: - project_cleanup

    static func projectCleanupCommand(app: AXUIElement, main: AXUIElement, params: [String: Value]) async -> CallTool.Result {
        let action = stringParam(params, "action", default: "plan").lowercased()
        guard ["plan", "apply"].contains(action) else {
            return fail("invalid_params", "project_cleanup action: plan (default, read-only) | apply {step: '<id from the plan>', confirmed: true}")
        }
        if action == "plan" {
            let audit = await projectAudit(app: app, main: main, withMarkers: boolParamOrNil(params, "markers") ?? true)
            return ok(["tool": toolName, "command": "project_cleanup", "action": "plan", "status": audit.report["status"] ?? "",
                       "steps": audit.steps.map(\.json), "count": audit.steps.count,
                       "note": audit.steps.isEmpty ? "nothing to clean up" : "nothing was changed. Apply one step at a time: project_cleanup {action: 'apply', step: '<id>', confirmed: true}"])
        }
        let stepID = stringParam(params, "step", "step_id").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stepID.isEmpty else { return fail("invalid_params", "project_cleanup apply needs step: an id from project_cleanup {action: 'plan'}") }
        guard isConfirmed(params) else { return fail("confirmation_required", "project_cleanup apply changes the project: call again with confirmed: true") }
        if let blocked = openDialogRefusal(app, command: "project_cleanup") { return blocked }
        // Le plan est refait à chaque appel : on n'applique jamais un geste décrit par l'appelant, seulement un geste que
        // l'état du projet justifie maintenant.
        let audit = await projectAudit(app: app, main: main, withMarkers: false)
        guard let step = audit.steps.first(where: { $0.id == stepID }) else {
            return fail("unknown_step", "no step '\(stepID)' in the plan of the project as it is now. Steps: " + (audit.steps.isEmpty ? "none" : audit.steps.map(\.id).joined(separator: ", ")))
        }
        var o: [String: Any] = ["tool": toolName, "command": "project_cleanup", "action": "apply", "step": step.id, "what": step.what]
        guard step.appliesItself else {
            return fail("step_not_automatic", "'\(step.id)' is a decision, not a gesture: \(step.what) By hand: \(json(step.command ?? [:]))")
        }
        func name(_ index: Int) -> String { audit.tracks.first { $0.index == index }?.name ?? "" }

        switch step.id {
        case "show_mixer":
            let shown = await panelCommand(main: main, params: ["name": .string("Mixer"), "on": .bool(true)])
            guard shown.isError != true else { return shown }
            return ok(o.merging(["mixer_strips": fastMixerStrips().count]) { $1 })

        case "clear_solo", "clear_arm":
            let which = step.id == "clear_solo" ? "solo" : "arm"
            var done: [[String: Any]] = []
            for index in step.tracks {
                // La tranche de la piste, par son index dans le Mixer quand on le connaît, sinon par son nom.
                // Par la place dans la liste des pistes : sûr même avec des noms partagés ou un Mixer masqué.
                let target: [String: Value] = ["track_index": .int(index), "on": .bool(false), "confirmed": .bool(true)]
                let result = await muteSoloCommand(app: app, main: main, which: which, params: target)
                done.append(["track_index": index, "name": name(index), "cleared": result.isError != true])
                if result.isError == true {
                    return unverified(o.merging(["done": done, "hint": "\(which) could not be turned off on track \(index) '\(name(index))': stopped there. Call \(which) on it to see why"]) { $1 })
                }
            }
            // Relecture d'ensemble dans les en-têtes de piste.
            try? await Task.sleep(for: .milliseconds(250))
            let box = which == "solo" ? "solo" : "record_enabled"
            let still = Logic.trackHeaders(main).map { trackRow($0, regions: []) }.filter { ($0[box] as? Bool) == true }.compactMap { $0["index"] as? Int }
            o["done"] = done
            o["still_on"] = still
            return still.isEmpty ? ok(o) : unverified(o.merging(["hint": "\(still.count) tracks still read \(which) on"]) { $1 })

        default:
            guard step.id.hasPrefix("rename_") else { return fail("step_not_automatic", "'\(step.id)' has no automatic gesture") }
            guard let names = params["names"]?.objectValue, !names.isEmpty else {
                return fail("invalid_params", "'\(step.id)' needs names: {\"<track index>\": \"new name\", …} for tracks among \(step.tracks)")
            }
            // Tout est contrôlé avant le premier renommage.
            var wanted: [(index: Int, to: String)] = []
            for (key, value) in names {
                guard let index = Int(key), step.tracks.contains(index) else { return fail("invalid_params", "names key '\(key)' is not one of the tracks of this step: \(step.tracks)") }
                guard let to = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !to.isEmpty, to.count <= 120 else {
                    return fail("invalid_params", "names['\(key)'] must be a non-empty text of 120 characters at most")
                }
                wanted.append((index, to))
            }
            if Set(wanted.map(\.to)).count != wanted.count {
                return fail("invalid_params", "the new names must differ from each other")
            }
            // Un nouveau nom ne doit pas recréer un doublon avec une piste qui garde le sien.
            let kept = audit.tracks.filter { fact in !wanted.contains { $0.index == fact.index } }.map(\.name)
            if let clash = wanted.first(where: { kept.contains($0.to) }) {
                return fail("invalid_params", "'\(clash.to)' is already the name of another track: it would make a new duplicate")
            }
            var done: [[String: Any]] = []
            for item in wanted.sorted(by: { $0.index < $1.index }) {
                let result = await trackCommand(command: "track_rename", params: ["index": .int(item.index), "to": .string(item.to), "confirmed": .bool(true)])
                done.append(["track_index": item.index, "before": name(item.index), "requested": item.to, "renamed": result.isError != true])
                if result.isError == true {
                    return unverified(o.merging(["done": done, "hint": "track \(item.index) could not be renamed: stopped there. Call track_rename on it to see why"]) { $1 })
                }
            }
            o["done"] = done
            let allGood = wanted.allSatisfy { trackName(main, index: $0.index) == $0.to }
            return allGood ? ok(o) : unverified(o.merging(["hint": "the track list does not read back every requested name: see tracks {}"]) { $1 })
        }
    }
}
