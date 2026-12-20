import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// One bar of the outgoing or incoming song, beat-aligned, compact enough to
/// show a text model what the audio is doing without sending samples.
public struct BarPortrait: Sendable, Equatable {
    /// Sequential bar number from the first downbeat.
    public var index: Int
    /// Beat index where the bar starts.
    public var startBeat: Int
    public var start: Double
    /// RMS loudness, 0 (silence) … 5 (hot).
    public var energy: Int
    /// S B Lm M Hm P A, each 0…5. High means that band holds a lot of this bar and the bar is loud.
    public var bands: [Int]
    /// Harmonic minus percussive energy in 200–1500 Hz when beats exist, otherwise spectral peakiness there.
    public var tonality: Double
    public var centroidHz: Double
    /// 0 = C … 11 = B.
    public var pitchClass: Int
    /// Krumhansl key of the section this bar belongs to, for example "Am".
    public var keyName: String
    public var chroma: [Double]
    /// side / (side + mid), 0 mono … 1 pure side.
    public var width: Double
    /// Pearson correlation of L and R. Below 0 the channels are out of phase.
    public var correlation: Double
    /// (R − L) / (R + L), −1 left … +1 right.
    public var balance: Double
    public var crestDB: Double
    public var plrDB: Double
    public var percussion: Int
    public var vocal: Double
    public var tag: String
    /// Built-in classifier drum confidence, 0 when the classifier has not run.
    public var drumScore: Double
    /// Built-in classifier melodic-instrument confidence.
    public var melodicScore: Double
    public var hummingScore: Double
    public var fiddleScore: Double
    /// Personal-model confidence for `kun trommer`, nil when that model has not scored the bar.
    public var personalDrum: Double?
    /// Top label from the personal model, empty when it has not scored the bar.
    public var personalLabel: String

    public init(
        index: Int,
        startBeat: Int,
        start: Double,
        energy: Int,
        bands: [Int],
        tonality: Double,
        centroidHz: Double,
        pitchClass: Int,
        keyName: String,
        chroma: [Double] = [Double](repeating: 0, count: 12),
        width: Double,
        correlation: Double,
        balance: Double,
        crestDB: Double,
        plrDB: Double,
        percussion: Int,
        vocal: Double,
        tag: String,
        drumScore: Double = 0,
        melodicScore: Double = 0,
        hummingScore: Double = 0,
        fiddleScore: Double = 0,
        personalDrum: Double? = nil,
        personalLabel: String = ""
    ) {
        self.index = index
        self.startBeat = startBeat
        self.start = start
        self.energy = energy
        self.bands = bands
        self.tonality = tonality
        self.centroidHz = centroidHz
        self.pitchClass = pitchClass
        self.keyName = keyName
        self.chroma = chroma.count == 12 ? chroma : [Double](repeating: 0, count: 12)
        self.width = width
        self.correlation = correlation
        self.balance = balance
        self.crestDB = crestDB
        self.plrDB = plrDB
        self.percussion = percussion
        self.vocal = vocal
        self.tag = tag
        self.drumScore = drumScore
        self.melodicScore = melodicScore
        self.hummingScore = hummingScore
        self.fiddleScore = fiddleScore
        self.personalDrum = personalDrum
        self.personalLabel = personalLabel
    }

    public func voiced(_ probability: Double, thresholds: DrumAlone.Thresholds = .standard) -> BarPortrait {
        var copy = self
        copy.vocal = probability
        copy.tag = BarAnalysis.tag(
            energy: energy,
            tonality: tonality,
            percussion: percussion,
            vocal: probability,
            drum: drumScore,
            melodic: melodicScore,
            personal: personalDrum,
            thresholds: thresholds
        )
        return copy
    }

    /// Rewrites the tag from the scores already stored on the bar.
    public func retagged(_ thresholds: DrumAlone.Thresholds) -> BarPortrait {
        var copy = self
        copy.tag = BarAnalysis.tag(
            energy: energy,
            tonality: tonality,
            percussion: percussion,
            vocal: vocal,
            drum: drumScore,
            melodic: melodicScore,
            personal: personalDrum,
            thresholds: thresholds
        )
        return copy
    }

    /// Keeps the stronger classifier score from a slice that covers this bar.
    public func absorbing(
        vocal: Double,
        drum: Double,
        melodic: Double,
        humming: Double,
        fiddle: Double,
        personal: [String: Double] = [:],
        thresholds: DrumAlone.Thresholds = .standard
    ) -> BarPortrait {
        var copy = self
        copy.vocal = max(copy.vocal, vocal)
        copy.drumScore = max(copy.drumScore, drum)
        copy.melodicScore = max(copy.melodicScore, melodic)
        copy.hummingScore = max(copy.hummingScore, humming)
        copy.fiddleScore = max(copy.fiddleScore, fiddle)
        var merged = personal
        if let existing = copy.personalDrum {
            merged["kun trommer"] = max(existing, merged["kun trommer"] ?? 0)
        }
        if let drum = merged["kun trommer"] {
            copy.personalDrum = drum
        }
        if let best = merged.max(by: { $0.value < $1.value }), best.value > 0 {
            copy.personalLabel = best.key
        }
        return copy.retagged(thresholds)
    }
}

public struct SongPortrait: Sendable, Equatable {
    public var bars: [BarPortrait]
    public var keyName: String

    public init(bars: [BarPortrait], keyName: String) {
        self.bars = bars
        self.keyName = keyName
    }

    public func withVocals(_ values: [Int: Double]) -> SongPortrait {
        let bars = self.bars.map { bar in
            guard let vocal = values[bar.index] else { return bar }
            return bar.voiced(vocal)
        }
        return SongPortrait(bars: bars, keyName: keyName)
    }

    public func retagged(_ thresholds: DrumAlone.Thresholds) -> SongPortrait {
        SongPortrait(bars: bars.map { $0.retagged(thresholds) }, keyName: keyName)
    }

    public var meanBands: [Int] {
        guard !bars.isEmpty else { return [Int](repeating: 0, count: 7) }
        return (0..<7).map { band in
            let mean = bars.reduce(0.0) { $0 + Double($1.bands[band]) } / Double(bars.count)
            return Int(mean.rounded())
        }
    }
}

public enum KeyEstimate {
    public static let majorProfile: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    public static let minorProfile: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    public static let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    public static func pitchName(_ pitchClass: Int) -> String {
        names[(pitchClass % 12 + 12) % 12]
    }

    /// Krumhansl–Schmuckler: Pearson correlation against the major and minor profiles at every tonic.
    public static func estimate(_ chroma: [Double]) -> (name: String, tonic: Int, minor: Bool) {
        var bestName = "?"
        var bestTonic = 0
        var bestMinor = false
        var bestScore = -Double.greatestFiniteMagnitude
        let vector = chroma.count == 12 ? chroma : [Double](repeating: 0, count: 12)
        for tonic in 0..<12 {
            let major = correlation(vector, rotated(majorProfile, tonic: tonic))
            let minor = correlation(vector, rotated(minorProfile, tonic: tonic))
            if major > bestScore {
                bestScore = major
                bestName = pitchName(tonic)
                bestTonic = tonic
                bestMinor = false
            }
            if minor > bestScore {
                bestScore = minor
                bestName = pitchName(tonic) + "m"
                bestTonic = tonic
                bestMinor = true
            }
        }
        return (bestName, bestTonic, bestMinor)
    }

    /// Same tonic, relative major/minor, or a neighbour on the circle of fifths.
    public static func compatible(_ left: String, _ right: String) -> Bool {
        guard let a = parsed(left), let b = parsed(right) else { return true }
        if a.tonic == b.tonic { return true }
        if a.minor != b.minor {
            let major = a.minor ? b.tonic : a.tonic
            let minor = a.minor ? a.tonic : b.tonic
            if (minor - major + 12) % 12 == 9 { return true }
        }
        return fifthsDistance(a.tonic, b.tonic) <= 1
    }

    public static func fifthsDistance(_ left: Int, _ right: Int) -> Int {
        let order = [0, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10, 5]
        let ia = order.firstIndex(of: (left % 12 + 12) % 12) ?? 0
        let ib = order.firstIndex(of: (right % 12 + 12) % 12) ?? 0
        let delta = abs(ia - ib)
        return min(delta, 12 - delta)
    }

    private static func parsed(_ name: String) -> (tonic: Int, minor: Bool)? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "?" else { return nil }
        let minor = trimmed.hasSuffix("m") && !trimmed.hasSuffix("#m") ? true : trimmed.hasSuffix("m")
        let root = minor ? String(trimmed.dropLast()) : trimmed
        guard let tonic = names.firstIndex(of: root) else { return nil }
        return (tonic, minor)
    }

    private static func rotated(_ profile: [Double], tonic: Int) -> [Double] {
        (0..<12).map { profile[($0 - tonic + 12) % 12] }
    }

    private static func correlation(_ left: [Double], _ right: [Double]) -> Double {
        let n = Double(left.count)
        guard n > 1 else { return 0 }
        let meanL = left.reduce(0, +) / n
        let meanR = right.reduce(0, +) / n
        var num = 0.0
        var denL = 0.0
        var denR = 0.0
        for i in 0..<left.count {
            let a = left[i] - meanL
            let b = right[i] - meanR
            num += a * b
            denL += a * a
            denR += b * b
        }
        if denL < 1e-18 || denR < 1e-18 { return 0 }
        return num / sqrt(denL * denR)
    }
}

public enum BarText {
    public static let bandNames = ["S", "B", "Lm", "M", "Hm", "P", "A"]

    public static let legend = """
    E energi 0–5. S sub <60 Hz, B bass 60–200, Lm low-mid 200–500, M mid 500–1500, Hm high-mid 1,5–4 kHz, P presence 4–8 kHz, A air >8 kHz (nivå 0–5).
    ton tonalitet i 200–1500 Hz (dB). cen spektralsentroid (Hz). Neste felt er dominerende toneklasse, deretter toneart (Krumhansl).
    w stereobredde 0–1 (side/(side+mid)). c korrelasjon L/R, under 0 er fasefeil. bal balanse, −1 venstre og +1 høyre.
    cr crestfaktor i dB. plr peak minus loudness i dB. perc perkusjon 0–5. voc vokal 0–1.
    tag: rytme = rytme-kun, kun trommer, melodi, vokal, stille. 12x3 betyr tre like takter fra takt 12.
    """

    public static func line(_ bar: BarPortrait, count: Int = 1) -> String {
        let head = count > 1 ? "\(bar.index)x\(count)" : "\(bar.index)"
        return "\(head)|\(clock(bar.start))|\(body(bar))"
    }

    public static func body(_ bar: BarPortrait) -> String {
        let bands = zip(bandNames, bar.bands).map { "\($0)\($1)" }.joined(separator: " ")
        return String(
            format: "E%d|%@|ton%.1f|cen%.0f|%@|%@|w%.2f|c%.2f|bal%.2f|cr%.0f|plr%.0f|perc%d|voc%.2f|%@",
            bar.energy,
            bands,
            bar.tonality,
            bar.centroidHz.rounded(),
            KeyEstimate.pitchName(bar.pitchClass),
            bar.keyName,
            bar.width,
            bar.correlation,
            bar.balance,
            bar.crestDB.rounded(),
            bar.plrDB.rounded(),
            bar.percussion,
            bar.vocal,
            bar.tag
        )
    }

    /// Consecutive bars that match apart from index and start time become one line.
    public static func serialize(_ bars: [BarPortrait]) -> String {
        guard !bars.isEmpty else { return "" }
        var lines: [String] = []
        var run = bars[0]
        var count = 1
        for bar in bars.dropFirst() {
            if body(bar) == body(run) {
                count += 1
            } else {
                lines.append(line(run, count: count))
                run = bar
                count = 1
            }
        }
        lines.append(line(run, count: count))
        return lines.joined(separator: "\n")
    }

    /// Last bars of A and first bars of B, shrunk until the text fits the character budget.
    public static func window(
        outgoing: [BarPortrait],
        incoming: [BarPortrait],
        budget: Int = 3500,
        bars: Int = 16
    ) -> String {
        var count = max(1, bars)
        var text = compose(outgoing, incoming, count)
        while text.count > budget && count > 1 {
            count = max(1, count * 2 / 3)
            text = compose(outgoing, incoming, count)
        }
        return text
    }

    public static func clock(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let whole = Int(clamped)
        let minutes = whole / 60
        let remain = clamped - Double(minutes * 60)
        if minutes >= 60 {
            let hours = minutes / 60
            return String(format: "%d:%02d:%04.1f", hours, minutes % 60, remain)
        }
        return String(format: "%d:%04.1f", minutes, remain)
    }

    private static func compose(_ outgoing: [BarPortrait], _ incoming: [BarPortrait], _ count: Int) -> String {
        let a = Array(outgoing.suffix(count))
        let b = Array(incoming.prefix(count))
        return "A\n\(serialize(a))\nB\n\(serialize(b))"
    }
}

public enum BarAnalysis {
    public static let bandEdges: [(name: String, lo: Double, hi: Double)] = [
        ("S", 0, 60),
        ("B", 60, 200),
        ("Lm", 200, 500),
        ("M", 500, 1500),
        ("Hm", 1500, 4000),
        ("P", 4000, 8000),
        ("A", 8000, 1e9)
    ]

    /// "vDSP" when Accelerate is linked (float FFT, with the calibrated double vDSP as fallback). Linux reports "portable".
    public static var fftBackend: String {
        #if canImport(Accelerate)
        return "vDSP"
        #else
        return "portable"
        #endif
    }

    public static func tag(
        energy: Int,
        tonality: Double,
        percussion: Int,
        vocal: Double,
        drum: Double = 0,
        melodic: Double = 0,
        personal: Double? = nil,
        thresholds: DrumAlone.Thresholds = .standard
    ) -> String {
        if energy <= 1 { return "stille" }
        if vocal >= 0.35 { return "vokal" }
        if DrumAlone.agrees(drum: drum, melodic: melodic, tonality: tonality, personal: personal, thresholds: thresholds) {
            return "kun trommer"
        }
        if tonality > 6 { return "melodi" }
        return "rytme"
    }

    /// One window, at the source rate. No resampling.
    public static func analyze(
        left: [Int16],
        right: [Int16],
        sampleRate: Double,
        index: Int = 0,
        startBeat: Int = 0,
        start: Double = 0,
        beats: [ClassifiedBeat] = [],
        vocal: Double = 0
    ) -> BarPortrait {
        let count = min(left.count, right.count)
        let safeRate = sampleRate > 0 ? sampleRate : 48_000
        guard count > 16 else {
            return empty(index: index, startBeat: startBeat, start: start)
        }
        let power = averagedPower(left: left, right: right, count: count)
        let bands = bandLevels(power: power, sampleRate: safeRate, energyRMS: rmsDB(left: left, right: right, count: count))
        let energy = energyLevel(rmsDB(left: left, right: right, count: count))
        let tonality = beats.isEmpty
            ? spectralTonality(power: power, sampleRate: safeRate)
            : Math.mean(beats.map(\.tonality))
        let percussion = beats.isEmpty
            ? fluxPercussion(left: left, right: right, count: count)
            : rhythmPercussion(beats)
        let stereo = stereoImage(left: left, right: right, count: count)
        let dynamics = dynamics(left: left, right: right, count: count, sampleRate: safeRate)
        let chroma = chromaVector(power: power, sampleRate: safeRate)
        let pitch = dominantPitch(chroma)
        let key = KeyEstimate.estimate(chroma).name
        return BarPortrait(
            index: index,
            startBeat: startBeat,
            start: start,
            energy: energy,
            bands: bands,
            tonality: tonality,
            centroidHz: centroid(power: power, sampleRate: safeRate),
            pitchClass: pitch,
            keyName: key,
            chroma: chroma,
            width: stereo.width,
            correlation: stereo.correlation,
            balance: stereo.balance,
            crestDB: dynamics.crest,
            plrDB: dynamics.plr,
            percussion: percussion,
            vocal: vocal,
            tag: tag(energy: energy, tonality: tonality, percussion: percussion, vocal: vocal)
        )
    }

    public static func song(
        audio: SongAudio,
        grid: BeatGrid,
        beats: [ClassifiedBeat] = [],
        vocalByBar: [Int: Double] = [:]
    ) -> SongPortrait {
        guard let last = grid.indices.max() else { return SongPortrait(bars: [], keyName: "?") }
        let byIndex = Dictionary(uniqueKeysWithValues: beats.map { ($0.index, $0) })
        let mod = ((grid.downbeatMod4 % 4) + 4) % 4
        var startBeat = mod
        var bars: [BarPortrait] = []
        var ordinal = 0
        while startBeat + 4 <= last + 1 {
            let t0 = grid.time(startBeat)
            let t1 = grid.time(startBeat + 4)
            let s0 = max(0, Math.iround(t0 * audio.sampleRate))
            let s1 = min(audio.frameCount, Math.iround(t1 * audio.sampleRate))
            if s1 - s0 > 16 {
                let sliceBeats = (startBeat..<(startBeat + 4)).compactMap { byIndex[$0] }
                let bar = analyze(
                    left: Array(audio.left[s0..<s1]),
                    right: Array(audio.right[s0..<s1]),
                    sampleRate: audio.sampleRate,
                    index: ordinal,
                    startBeat: startBeat,
                    start: t0,
                    beats: sliceBeats,
                    vocal: vocalByBar[ordinal] ?? 0
                )
                bars.append(bar)
                ordinal += 1
            }
            startBeat += 4
        }
        let summed = bars.reduce(into: [Double](repeating: 0, count: 12)) { sum, bar in
            for i in 0..<12 { sum[i] += bar.chroma[i] }
        }
        let songKey = bars.isEmpty ? "?" : KeyEstimate.estimate(summed).name
        let section = 8
        var keyed = bars
        var offset = 0
        while offset < keyed.count {
            let end = min(keyed.count, offset + section)
            var chroma = [Double](repeating: 0, count: 12)
            for bar in keyed[offset..<end] {
                for i in 0..<12 { chroma[i] += bar.chroma[i] }
            }
            let name = KeyEstimate.estimate(chroma).name
            for i in offset..<end { keyed[i].keyName = name }
            offset = end
        }
        return SongPortrait(bars: keyed, keyName: songKey)
    }

    public static func level(_ db: Double) -> Int {
        if db < -42 { return 0 }
        if db < -30 { return 1 }
        if db < -20 { return 2 }
        if db < -12 { return 3 }
        if db < -6 { return 4 }
        return 5
    }

    private static func empty(index: Int, startBeat: Int, start: Double) -> BarPortrait {
        BarPortrait(
            index: index,
            startBeat: startBeat,
            start: start,
            energy: 0,
            bands: [Int](repeating: 0, count: 7),
            tonality: 0,
            centroidHz: 0,
            pitchClass: 0,
            keyName: "?",
            width: 0,
            correlation: 1,
            balance: 0,
            crestDB: 0,
            plrDB: 0,
            percussion: 0,
            vocal: 0,
            tag: "stille"
        )
    }

    private static func energyLevel(_ db: Double) -> Int {
        if db < -48 { return 0 }
        if db < -36 { return 1 }
        if db < -24 { return 2 }
        if db < -18 { return 3 }
        if db < -12 { return 4 }
        return 5
    }

    private static func rmsDB(left: [Int16], right: [Int16], count: Int) -> Double {
        var sum = 0.0
        for i in 0..<count {
            let l = Double(left[i]) / 32768.0
            let r = Double(right[i]) / 32768.0
            sum += l * l + r * r
        }
        let mean = sum / Double(max(1, count * 2))
        return 20 * log10(max(sqrt(mean), 1e-12))
    }

    private static func bandLevels(power: [Double], sampleRate: Double, energyRMS: Double) -> [Int] {
        let n = max(1, (power.count - 1) * 2)
        var sums = [Double](repeating: 0, count: 7)
        var total = 0.0
        for k in 1..<power.count {
            let hz = Double(k) * sampleRate / Double(n)
            total += power[k]
            for (index, edge) in bandEdges.enumerated() where hz >= edge.lo && hz < edge.hi {
                sums[index] += power[k]
            }
        }
        let loud = energyLevel(energyRMS)
        guard total > 0 else { return [Int](repeating: 0, count: 7) }
        return sums.map { sum in
            let share = sum / total
            let shape: Int
            if share > 0.50 { shape = 5 }
            else if share > 0.20 { shape = 4 }
            else if share > 0.08 { shape = 3 }
            else if share > 0.03 { shape = 2 }
            else if share > 0.01 { shape = 1 }
            else { shape = 0 }
            return min(shape, loud)
        }
    }

    private static func centroid(power: [Double], sampleRate: Double) -> Double {
        let n = max(1, (power.count - 1) * 2)
        var weighted = 0.0
        var total = 0.0
        for k in 1..<power.count {
            let hz = Double(k) * sampleRate / Double(n)
            weighted += hz * power[k]
            total += power[k]
        }
        if total <= 0 { return 0 }
        return weighted / total
    }

    private static func chromaVector(power: [Double], sampleRate: Double) -> [Double] {
        let n = max(1, (power.count - 1) * 2)
        var chroma = [Double](repeating: 0, count: 12)
        for k in 1..<power.count {
            let hz = Double(k) * sampleRate / Double(n)
            guard hz >= 40, hz <= 5000, power[k] > 0 else { continue }
            let midi = 69.0 + 12.0 * log2(hz / 440.0)
            var pc = Int(midi.rounded()) % 12
            if pc < 0 { pc += 12 }
            chroma[pc] += power[k]
        }
        return chroma
    }

    private static func dominantPitch(_ chroma: [Double]) -> Int {
        var best = 0
        var bestValue = -1.0
        for (index, value) in chroma.enumerated() where value > bestValue {
            bestValue = value
            best = index
        }
        return best
    }

    private static func spectralTonality(power: [Double], sampleRate: Double) -> Double {
        let n = max(1, (power.count - 1) * 2)
        var values: [Double] = []
        for k in 1..<power.count {
            let hz = Double(k) * sampleRate / Double(n)
            if hz >= 200 && hz < 1500 { values.append(power[k]) }
        }
        guard values.count >= 4 else { return 0 }
        let peak = values.max() ?? 0
        let sorted = values.sorted()
        let median = sorted[sorted.count / 2]
        if median <= 0 || peak <= 0 { return 0 }
        return 10 * log10(peak / median)
    }

    private static func fluxPercussion(left: [Int16], right: [Int16], count: Int) -> Int {
        let n = 2048
        guard count >= n * 2 else { return 0 }
        let hops = min(4, count / n)
        var previous: [Double] = []
        var flux = 0.0
        var used = 0
        for hop in 0..<hops {
            let start = hop * n
            var frame = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let l = Float(left[start + i]) / 32768
                let r = Float(right[start + i]) / 32768
                frame[i] = 0.5 * (l + r)
            }
            let power = SpectrumPower.of(frame)
            if !previous.isEmpty {
                var sum = 0.0
                for k in 0..<min(previous.count, power.count) {
                    sum += max(0, power[k] - previous[k])
                }
                let denom = power.reduce(0, +) + 1e-12
                flux += sum / denom
                used += 1
            }
            previous = power
        }
        if used == 0 { return 0 }
        let mean = flux / Double(used)
        if mean < 0.05 { return 0 }
        if mean < 0.12 { return 1 }
        if mean < 0.22 { return 2 }
        if mean < 0.35 { return 3 }
        if mean < 0.5 { return 4 }
        return 5
    }

    private static func rhythmPercussion(_ beats: [ClassifiedBeat]) -> Int {
        guard !beats.isEmpty else { return 0 }
        let rhythm = beats.filter { $0.rhythmPresent && !$0.tonal }.count
        let fraction = Double(rhythm) / Double(beats.count)
        return Int((fraction * 5).rounded())
    }

    private static func stereoImage(left: [Int16], right: [Int16], count: Int) -> (width: Double, correlation: Double, balance: Double) {
        var sumL = 0.0
        var sumR = 0.0
        var sumLL = 0.0
        var sumRR = 0.0
        var sumLR = 0.0
        var midEnergy = 0.0
        var sideEnergy = 0.0
        for i in 0..<count {
            let l = Double(left[i]) / 32768.0
            let r = Double(right[i]) / 32768.0
            sumL += l
            sumR += r
            sumLL += l * l
            sumRR += r * r
            sumLR += l * r
            let mid = 0.5 * (l + r)
            let side = 0.5 * (l - r)
            midEnergy += mid * mid
            sideEnergy += side * side
        }
        let n = Double(count)
        let varL = sumLL - sumL * sumL / n
        let varR = sumRR - sumR * sumR / n
        let cov = sumLR - sumL * sumR / n
        let correlation: Double
        if varL <= 1e-18 || varR <= 1e-18 {
            correlation = 1
        } else {
            correlation = max(-1, min(1, cov / sqrt(varL * varR)))
        }
        let width = sideEnergy / (midEnergy + sideEnergy + 1e-18)
        let rmsL = sqrt(sumLL / n)
        let rmsR = sqrt(sumRR / n)
        let balance = (rmsR - rmsL) / (rmsR + rmsL + 1e-18)
        return (width, correlation, balance)
    }

    private static func dynamics(left: [Int16], right: [Int16], count: Int, sampleRate: Double) -> (crest: Double, plr: Double) {
        var peak = 0.0
        var sum = 0.0
        for i in 0..<count {
            let l = Double(left[i]) / 32768.0
            let r = Double(right[i]) / 32768.0
            peak = max(peak, abs(l), abs(r))
            sum += l * l + r * r
        }
        let rms = sqrt(sum / Double(max(1, count * 2)))
        let crest = 20 * log10(max(peak, 1e-12) / max(rms, 1e-12))
        let duration = Double(count) / sampleRate
        let plr: Double
        if duration >= 0.4 {
            let loudness = Loudness.momentary(left: left, right: right, sampleRate: sampleRate)
            plr = 20 * log10(max(peak, 1e-12)) - loudness
        } else {
            plr = crest
        }
        return (crest, plr)
    }

    private static func averagedPower(left: [Int16], right: [Int16], count: Int) -> [Double] {
        let nFFT = 8192
        if count <= nFFT {
            let n = nextPowerOfTwo(max(count, 16))
            return averageChannelPower(left: left, right: right, count: count, nFFT: n, hops: 1)
        }
        let hops = min(4, count / nFFT)
        return averageChannelPower(left: left, right: right, count: count, nFFT: nFFT, hops: max(1, hops))
    }

    private static func averageChannelPower(left: [Int16], right: [Int16], count: Int, nFFT: Int, hops: Int) -> [Double] {
        var sum = [Double](repeating: 0, count: nFFT / 2 + 1)
        let hop = nFFT
        for h in 0..<hops {
            let start = min(count - 1, h * hop)
            let end = min(count, start + nFFT)
            var l = [Float](repeating: 0, count: nFFT)
            var r = [Float](repeating: 0, count: nFFT)
            let length = max(0, end - start)
            if length > 0 {
                for i in 0..<length {
                    let window = hann(i, length)
                    l[i] = Float(left[start + i]) / 32768 * window
                    r[i] = Float(right[start + i]) / 32768 * window
                }
            }
            let pL = SpectrumPower.of(l)
            let pR = SpectrumPower.of(r)
            let bins = min(sum.count, pL.count, pR.count)
            for k in 0..<bins { sum[k] += 0.5 * (pL[k] + pR[k]) }
        }
        let scale = 1 / Double(max(1, hops))
        return sum.map { $0 * scale }
    }

    private static func hann(_ index: Int, _ length: Int) -> Float {
        guard length > 1 else { return 1 }
        return Float(0.5 * (1 - cos(2 * Double.pi * Double(index) / Double(length - 1))))
    }

    private static func nextPowerOfTwo(_ value: Int) -> Int {
        var p = 16
        while p < value { p <<= 1 }
        return p
    }
}

enum SpectrumPower {
    static func of(_ samples: [Float]) -> [Double] {
        let n = samples.count
        guard n >= 16, n.nonzeroBitCount == 1 else { return [] }
        #if canImport(Accelerate)
        if let accelerated = FloatVDSP.power(samples) { return accelerated }
        #endif
        let real = samples.map(Double.init)
        let imag = [Double](repeating: 0, count: n)
        let fft = FFTEngine.forward(real: real, imag: imag)
        var power = [Double](repeating: 0, count: n / 2 + 1)
        for k in 0...n / 2 {
            power[k] = fft.real[k] * fft.real[k] + fft.imag[k] * fft.imag[k]
        }
        return power
    }
}

#if canImport(Accelerate)
/// Single-precision vDSP complex FFT. A size is kept only when a bin-centred sine peaks in that bin.
enum FloatVDSP {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var setups: [Int: FFTSetup] = [:]
        var accepted: Set<Int> = []
        var rejected: Set<Int> = []
    }

    private static let state = State()

    static func power(_ samples: [Float]) -> [Double]? {
        let n = samples.count
        state.lock.lock()
        defer { state.lock.unlock() }
        if state.rejected.contains(n) { return nil }
        guard let setup = setup(n) else {
            state.rejected.insert(n)
            return nil
        }
        if !state.accepted.contains(n) {
            guard probe(n, setup) else {
                state.rejected.insert(n)
                return nil
            }
            state.accepted.insert(n)
        }
        return magnitudes(samples, setup: setup)
    }

    private static func setup(_ n: Int) -> FFTSetup? {
        if let existing = state.setups[n] { return existing }
        let log2n = vDSP_Length(log2(Double(n)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        state.setups[n] = setup
        return setup
    }

    private static func probe(_ n: Int, _ setup: FFTSetup) -> Bool {
        var sine = [Float](repeating: 0, count: n)
        for i in 0..<n {
            sine[i] = sin(2 * Float.pi * 5 * Float(i) / Float(n))
        }
        let power = magnitudes(sine, setup: setup)
        guard power.count > 6 else { return false }
        var best = 1
        for k in 2..<(n / 2) where power[k] > power[best] { best = k }
        return best == 5
    }

    private static func magnitudes(_ samples: [Float], setup: FFTSetup) -> [Double] {
        let n = samples.count
        let log2n = vDSP_Length(log2(Double(n)))
        var real = samples
        var imag = [Float](repeating: 0, count: n)
        real.withUnsafeMutableBufferPointer { re in
            imag.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            }
        }
        var power = [Double](repeating: 0, count: n / 2 + 1)
        for k in 0...n / 2 {
            power[k] = Double(real[k] * real[k] + imag[k] * imag[k])
        }
        return power
    }
}
#endif
