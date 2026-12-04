import AVFoundation
import Accelerate
import Foundation

// Nucleus Blast · mesures sur un fichier audio : niveaux, intensité sonore (LUFS), spectre par bandes.
// Tout est calculé ici, sans Logic : le serveur ne peut pas entendre ce que Logic joue, mais il peut mesurer un fichier
// (un bounce, un export de piste), ce qui donne à l'agent de quoi parler du son avec des chiffres.

struct AudioMeasure {
    struct Levels {
        var peakDb: [Double] = []          // crête par canal, dBFS
        var rmsDb: [Double] = []           // niveau moyen par canal, dBFS
        var dcOffset: [Double] = []        // décalage continu par canal (devrait être proche de 0)
        var clippedSamples = 0             // échantillons à pleine échelle
        var lufs: Double? = nil            // intensité intégrée (ITU-R BS.1770, avec portes)
        var silentStartSeconds = 0.0
        var silentEndSeconds = 0.0
    }

    struct Band { let name: String; let low: Double; let high: Double; var db: Double }

    static let bandEdges: [(String, Double, Double)] = [
        ("sub (20-60 Hz)", 20, 60), ("bass (60-250 Hz)", 60, 250), ("low mids (250-500 Hz)", 250, 500), ("mids (500 Hz-2 kHz)", 500, 2000),
        ("high mids (2-4 kHz)", 2000, 4000), ("presence (4-6 kHz)", 4000, 6000), ("air (6-20 kHz)", 6000, 20000),
    ]

    /// Le plus d'échantillons lus en mémoire, tous canaux confondus.
    static let maxSamples: Int64 = 96_000_000

    static func db(_ linear: Double) -> Double { linear > 0 ? 20 * log10(linear) : -.infinity }

    /// Lit un fichier en nombres flottants, canal par canal. Refuse au-delà de `maxSeconds`.
    static func read(_ url: URL, maxSeconds: Double) throws -> (channels: [[Float]], sampleRate: Double, bitDepth: Int, format: String) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        // Plafond de mémoire : 96 millions d'échantillons tous canaux confondus (environ 400 Mo par copie), quelle que soit la
        // durée demandée (relecture du 11/11/2026 : une heure en 96 kHz stéréo aurait demandé une dizaine de Go).
        let channelCount = max(Int64(format.channelCount), 1)
        let frames = AVAudioFrameCount(min(file.length, Int64(maxSeconds * format.sampleRate), maxSamples / channelCount))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw NSError(domain: "NucleusBlast", code: 1, userInfo: [NSLocalizedDescriptionKey: "the file holds no audio"])
        }
        try file.read(into: buffer, frameCount: frames)
        guard let data = buffer.floatChannelData else {
            throw NSError(domain: "NucleusBlast", code: 2, userInfo: [NSLocalizedDescriptionKey: "the audio could not be read as samples"])
        }
        let count = Int(buffer.frameLength)
        let channels = (0..<Int(format.channelCount)).map { Array(UnsafeBufferPointer(start: data[$0], count: count)) }
        let settings = file.fileFormat.settings
        let depth = (settings[AVLinearPCMBitDepthKey] as? Int) ?? 0
        let kind = file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM ? "PCM" : "compressed"
        return (channels, format.sampleRate, depth, kind)
    }

    // MARK: Niveaux

    static func levels(_ channels: [[Float]], sampleRate: Double) -> Levels {
        var out = Levels()
        for samples in channels {
            var peak: Float = 0, rms: Float = 0, mean: Float = 0
            vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
            vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
            vDSP_meanv(samples, 1, &mean, vDSP_Length(samples.count))
            out.peakDb.append(db(Double(peak)))
            out.rmsDb.append(db(Double(rms)))
            out.dcOffset.append(Double(mean))
            // Écrêtage : au-delà de la pleine échelle (fichiers flottants), ou au moins deux échantillons de suite à pleine
            // échelle. Un pic isolé à 0 dBFS (bounce normalisé) n'est pas un écrêtage.
            var run = 0
            for x in samples {
                let a = abs(x)
                if a > 1.0 { out.clippedSamples += 1; run = 0; continue }
                if a >= 0.9999 { run += 1; if run == 2 { out.clippedSamples += 2 } else if run > 2 { out.clippedSamples += 1 } } else { run = 0 }
            }
        }
        // Silence au début et à la fin : premier et dernier échantillon au-dessus de -60 dBFS, tous canaux confondus.
        let floor: Float = 0.001
        let count = channels.first?.count ?? 0
        var first = count, last = -1
        for samples in channels {
            if let i = samples.firstIndex(where: { abs($0) > floor }) { first = min(first, i) }
            if let i = samples.lastIndex(where: { abs($0) > floor }) { last = max(last, i) }
        }
        if last >= 0 {
            out.silentStartSeconds = Double(first) / sampleRate
            out.silentEndSeconds = Double(count - 1 - last) / sampleRate
        } else {
            out.silentStartSeconds = Double(count) / sampleRate
        }
        out.lufs = integratedLoudness(channels, sampleRate: sampleRate)
        return out
    }

    /// Filtre du second ordre appliqué en place.
    private static func biquad(_ x: [Float], b: [Double], a: [Double]) -> [Float] {
        var y = [Float](repeating: 0, count: x.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0..<x.count {
            let x0 = Double(x[i])
            let y0 = b[0] * x0 + b[1] * x1 + b[2] * x2 - a[1] * y1 - a[2] * y2
            x2 = x1; x1 = x0; y2 = y1; y1 = y0
            y[i] = Float(y0)
        }
        return y
    }

    /// Intensité intégrée selon ITU-R BS.1770 : pondération K (étagère des aigus puis passe-haut), blocs de 400 ms à 75 % de
    /// recouvrement, porte absolue à -70 LUFS puis porte relative à -10 LU. Canaux pondérés à 1 (stéréo et mono).
    static func integratedLoudness(_ channels: [[Float]], sampleRate fs: Double) -> Double? {
        // Au-delà de la stéréo, BS.1770 pondère chaque canal selon sa place (surround, LFE exclu) : l'ordre des canaux du fichier
        // n'est pas connu ici, donc l'intensité n'est pas calculée plutôt que fausse.
        guard channels.count <= 2, let count = channels.first?.count, count >= Int(0.4 * fs) else { return nil }
        // Étagère des aigus.
        let f0 = 1681.974450955533, gain = 3.999843853973347, q = 0.7071752369554196
        let k = tan(.pi * f0 / fs), vh = pow(10, gain / 20), vb = pow(vh, 0.4996667741545416)
        let a0 = 1 + k / q + k * k
        let shelfB = [(vh + vb * k / q + k * k) / a0, 2 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0]
        let shelfA = [1, 2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0]
        // Passe-haut.
        let f1 = 38.13547087602444, q1 = 0.5003270373238773
        let k1 = tan(.pi * f1 / fs)
        let highA = [1, 2 * (k1 * k1 - 1) / (1 + k1 / q1 + k1 * k1), (1 - k1 / q1 + k1 * k1) / (1 + k1 / q1 + k1 * k1)]
        let highB = [1.0, -2.0, 1.0]
        let weighted = channels.prefix(2).map { biquad(biquad($0, b: shelfB, a: shelfA), b: highB, a: highA) }
        let block = Int(0.4 * fs), hop = Int(0.1 * fs)
        var energies: [Double] = []
        var start = 0
        while start + block <= count {
            var sum = 0.0
            for samples in weighted {
                var meanSquare: Float = 0
                samples.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + start, 1, &meanSquare, vDSP_Length(block)) }
                sum += Double(meanSquare)
            }
            energies.append(sum)
            start += hop
        }
        func loudness(_ energy: Double) -> Double { -0.691 + 10 * log10(max(energy, 1e-12)) }
        let aboveAbsolute = energies.filter { loudness($0) > -70 }
        guard !aboveAbsolute.isEmpty else { return nil }
        let relativeGate = loudness(aboveAbsolute.reduce(0, +) / Double(aboveAbsolute.count)) - 10
        let kept = aboveAbsolute.filter { loudness($0) > relativeGate }
        guard !kept.isEmpty else { return nil }
        return loudness(kept.reduce(0, +) / Double(kept.count))
    }

    // MARK: Spectre

    /// Spectre moyen (méthode de Welch : fenêtres de Hann de 8 192 points, à moitié recouvertes) du signal réduit en mono.
    /// Rend la puissance par case de fréquence, de 0 à la moitié de la fréquence d'échantillonnage.
    static func averageSpectrum(_ channels: [[Float]], size: Int = 8192) -> [Double] {
        guard let count = channels.first?.count, count >= size else { return [] }
        var mono = [Float](repeating: 0, count: count)
        for samples in channels { vDSP_vadd(mono, 1, samples, 1, &mono, 1, vDSP_Length(count)) }
        var scale = 1 / Float(channels.count)
        vDSP_vsmul(mono, 1, &scale, &mono, 1, vDSP_Length(count))
        let log2n = vDSP_Length(log2(Double(size)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: size)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_NORM))
        var power = [Double](repeating: 0, count: size / 2)
        var frames = 0
        var real = [Float](repeating: 0, count: size / 2), imaginary = [Float](repeating: 0, count: size / 2)
        var chunk = [Float](repeating: 0, count: size)
        var magnitudes = [Float](repeating: 0, count: size / 2)
        // Au plus 600 fenêtres réparties sur tout le fichier : assez pour un spectre stable, rapide même sur un long fichier.
        let hop = max(size / 2, (count - size) / 600)
        var start = 0
        while start + size <= count {
            mono.withUnsafeBufferPointer { vDSP_vmul($0.baseAddress! + start, 1, window, 1, &chunk, 1, vDSP_Length(size)) }
            real.withUnsafeMutableBufferPointer { realPointer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                    var split = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imaginaryPointer.baseAddress!)
                    chunk.withUnsafeBufferPointer { pointer in
                        pointer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(size / 2)) }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(size / 2))
                }
            }
            for i in 0..<(size / 2) { power[i] += Double(magnitudes[i]) }
            frames += 1
            start += hop
        }
        guard frames > 0 else { return [] }
        return power.map { $0 / Double(frames) }
    }

    /// Énergie de chaque bande, en dB par rapport à l'énergie totale entre 20 Hz et 20 kHz.
    static func bands(_ spectrum: [Double], sampleRate: Double) -> [Band] {
        guard !spectrum.isEmpty else { return [] }
        let binWidth = sampleRate / 2 / Double(spectrum.count)
        func energy(_ low: Double, _ high: Double) -> Double {
            let from = max(1, Int(low / binWidth)), to = min(spectrum.count - 1, Int(high / binWidth))
            guard to >= from else { return 0 }
            return spectrum[from...to].reduce(0, +)
        }
        let total = max(energy(20, 20000), 1e-20)
        return bandEdges.map { Band(name: $0.0, low: $0.1, high: $0.2, db: 10 * log10(max(energy($0.1, $0.2), 1e-20) / total)) }
    }

    /// Centre de gravité du spectre (Hz) : plus il est haut, plus le son est brillant.
    static func centroid(_ spectrum: [Double], sampleRate: Double) -> Double {
        let binWidth = sampleRate / 2 / Double(max(spectrum.count, 1))
        var weighted = 0.0, total = 0.0
        for (i, p) in spectrum.enumerated() where Double(i) * binWidth >= 20 { weighted += Double(i) * binWidth * p; total += p }
        return total > 0 ? weighted / total : 0
    }

    /// Résonances : fréquences dont l'énergie dépasse nettement celle de leur voisinage (un tiers d'octave lissé).
    static func resonances(_ spectrum: [Double], sampleRate: Double, thresholdDb: Double = 9) -> [(frequency: Double, excessDb: Double)] {
        guard spectrum.count > 64 else { return [] }
        let binWidth = sampleRate / 2 / Double(spectrum.count)
        var found: [(Double, Double)] = []
        var i = Int(60 / binWidth)
        let last = min(spectrum.count - 2, Int(12000 / binWidth))
        while i < last {
            let f = Double(i) * binWidth
            // Voisinage : de f / 1,26 à f × 1,26, sans les quelques cases autour du pic.
            let low = max(1, Int(f / 1.26 / binWidth)), high = min(spectrum.count - 1, Int(f * 1.26 / binWidth))
            let guardBins = max(2, (high - low) / 10)
            var sum = 0.0, n = 0
            for j in low...high where abs(j - i) > guardBins { sum += spectrum[j]; n += 1 }
            if n > 4, spectrum[i] > spectrum[i - 1], spectrum[i] >= spectrum[i + 1] {
                let excess = 10 * log10(max(spectrum[i], 1e-20) / max(sum / Double(n), 1e-20))
                if excess >= thresholdDb { found.append((f, excess)) }
            }
            i += 1
        }
        // Les plus marquées d'abord, en écartant celles à moins d'un demi-ton d'une résonance déjà retenue.
        var kept: [(Double, Double)] = []
        for candidate in found.sorted(by: { $0.1 > $1.1 }) where kept.count < 6 {
            if !kept.contains(where: { abs(log2($0.0 / candidate.0)) < 1.0 / 24 }) { kept.append(candidate) }
        }
        return kept.sorted { $0.0 < $1.0 }.map { (frequency: $0.0, excessDb: $0.1) }
    }

    /// Nombre d'échantillons par canal d'un fichier, sans le lire.
    static func length(_ url: URL) throws -> Int64 { try AVAudioFile(forReading: url).length }

    /// Part du fichier presque silencieuse : proportion des blocs de 100 ms dont le niveau moyen (tous canaux) est sous `belowDb`.
    static func silenceRatio(_ channels: [[Float]], sampleRate: Double, belowDb: Double) -> Double {
        guard let count = channels.first?.count, count > 0 else { return 1 }
        let block = max(1, Int(0.1 * sampleRate))
        let threshold = pow(10, belowDb / 10)
        var quiet = 0, total = 0, start = 0
        while start < count {
            let n = min(block, count - start)
            var sum = 0.0
            for samples in channels {
                var meanSquare: Float = 0
                samples.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + start, 1, &meanSquare, vDSP_Length(n)) }
                sum += Double(meanSquare)
            }
            if sum / Double(channels.count) < threshold { quiet += 1 }
            total += 1
            start += block
        }
        return total > 0 ? Double(quiet) / Double(total) : 1
    }

    /// Les fréquences les plus fortes du spectre (maxima locaux), niveau donné par rapport à la plus forte.
    static func peaks(_ spectrum: [Double], sampleRate: Double, count: Int = 5) -> [(frequency: Double, db: Double)] {
        guard spectrum.count > 8 else { return [] }
        let binWidth = sampleRate / 2 / Double(spectrum.count)
        let from = max(2, Int(20 / binWidth)), to = min(spectrum.count - 2, Int(20000 / binWidth))
        guard to > from else { return [] }
        var maxima: [(Int, Double)] = []
        for i in from...to where spectrum[i] > spectrum[i - 1] && spectrum[i] >= spectrum[i + 1] { maxima.append((i, spectrum[i])) }
        guard let top = maxima.map(\.1).max(), top > 0 else { return [] }
        var kept: [(Int, Double)] = []
        for candidate in maxima.sorted(by: { $0.1 > $1.1 }) where kept.count < count {
            // Un seul pic par tiers d'octave.
            let f = Double(candidate.0) * binWidth
            if !kept.contains(where: { abs(log2(Double($0.0) * binWidth / f)) < 1.0 / 3 }) { kept.append(candidate) }
        }
        // Sous -40 dB par rapport au plus fort, ce n'est plus un pic du son : c'est du bruit de calcul.
        return kept.map { (frequency: Double($0.0) * binWidth, db: 10 * log10($0.1 / top)) }.filter { $0.db >= -40 }
    }

    /// Largeur à mi-puissance (-3 dB) du pic situé à `frequency`, en Hz.
    static func widthHz(_ spectrum: [Double], at frequency: Double, sampleRate: Double) -> Double {
        let binWidth = sampleRate / 2 / Double(max(spectrum.count, 1))
        let center = min(max(Int((frequency / binWidth).rounded()), 1), spectrum.count - 2)
        let half = spectrum[center] / 2
        var low = center, high = center
        while low > 1, spectrum[low - 1] > half { low -= 1 }
        while high < spectrum.count - 2, spectrum[high + 1] > half { high += 1 }
        return Double(high - low + 1) * binWidth
    }

    /// Les pics qui forment une série harmonique (au moins trois multiples entiers d'une même fondamentale, à 1,5 % près) :
    /// ce sont des NOTES jouées, pas des résonances à couper (relecture du 11/11/2026).
    static func harmonicMembers(_ frequencies: [Double]) -> Set<Int> {
        var members = Set<Int>()
        let sorted = frequencies.enumerated().sorted { $0.element < $1.element }
        for (_, f0) in sorted where f0 > 30 {
            var hits: [Int] = []
            for (i, f) in frequencies.enumerated() {
                let ratio = f / f0
                let k = ratio.rounded()
                if k >= 1, k <= 16, abs(ratio - k) / k < 0.015 { hits.append(i) }
            }
            if hits.count >= 3 { members.formUnion(hits) }
        }
        return members
    }

    /// Une impression grossière du contenu, tirée de l'équilibre des bandes et du rapport crête / niveau moyen.
    static func characterGuess(bands: [Band], centroid: Double, crestDb: Double) -> String {
        func share(_ prefix: String) -> Double { pow(10, (bands.first { $0.name.hasPrefix(prefix) }?.db ?? -200) / 10) }
        let lows = share("sub") + share("bass")
        let mids = share("low mids") + share("mids") + share("high mids")
        let highs = share("presence") + share("air")
        if lows > 0.75 { return crestDb.isFinite && crestDb > 12 ? "low and percussive (kick, sub drop)" : "low and sustained (bass, sub)" }
        if highs > 0.4 || centroid > 5000 { return crestDb.isFinite && crestDb > 12 ? "bright and percussive (hats, cymbals, percussion)" : "bright and sustained (air, noise, strings)" }
        if mids > 0.6 { return crestDb.isFinite && crestDb > 14 ? "mid-range and percussive (snare, plucks, drums)" : "mid-range and sustained (vocal, keys, guitar)" }
        return "full range (a mix, or several sources)"
    }
}
