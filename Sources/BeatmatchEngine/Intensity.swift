import Foundation

/// Acoustic intensity read from a finished analysis, optionally tightened by bar portraits.
/// High-frequency brightness is not a term: a fiddle or flute must not outrank a dark, driving track.
/// Nothing here opens a file or runs another STFT.
public struct IntensityFeatures: Sendable, Equatable {
    public var bpm: Double
    public var effectiveBPM: Double
    /// Mean body level. With a portrait this is an RMS estimate on a dBFS scale; otherwise spectral band dB.
    public var loudnessDB: Double
    public var peakDB: Double
    public var bassDB: Double
    public var lowMidDB: Double
    /// Each of these is 0...1 before the playlist blend.
    public var loudness: Double
    public var bass: Double
    public var drum: Double
    public var tempo: Double
    public var pulse: Double
    public var absolute: Double
    public var calmBars: Int
    public var denseBars: Int
    public var barCount: Int
    public var tags: [String]

    public init(
        bpm: Double,
        effectiveBPM: Double,
        loudnessDB: Double,
        peakDB: Double,
        bassDB: Double,
        lowMidDB: Double,
        loudness: Double,
        bass: Double,
        drum: Double,
        tempo: Double,
        pulse: Double,
        absolute: Double,
        calmBars: Int,
        denseBars: Int,
        barCount: Int,
        tags: [String]
    ) {
        self.bpm = bpm
        self.effectiveBPM = effectiveBPM
        self.loudnessDB = loudnessDB
        self.peakDB = peakDB
        self.bassDB = bassDB
        self.lowMidDB = lowMidDB
        self.loudness = loudness
        self.bass = bass
        self.drum = drum
        self.tempo = tempo
        self.pulse = pulse
        self.absolute = absolute
        self.calmBars = calmBars
        self.denseBars = denseBars
        self.barCount = barCount
        self.tags = tags
    }
}

public enum IntensityScore {
    public static let loudnessWeight = 0.26
    public static let bassWeight = 0.24
    public static let drumWeight = 0.28
    public static let tempoWeight = 0.12
    public static let pulseWeight = 0.10
    /// Absolute level keeps most of the score so a calm playlist is not stretched to 100%.
    public static let absoluteBlend = 0.62
    public static let relativeBlend = 0.38
    /// Songs this close keep their absolute scores instead of a min-max stretch.
    public static let similarSpread = 0.06
    /// Grids faster than this are folded to half-time before the small tempo term.
    public static let doubleTimeBPM = 155.0

    /// Half-time when the grid is a fast double. 155 stays put; 156 becomes 78.
    public static func effectiveBPM(_ bpm: Double) -> Double {
        guard bpm.isFinite, bpm > 0 else { return 0 }
        if bpm > doubleTimeBPM { return bpm / 2 }
        return bpm
    }

    public static func features(_ analysis: SongAnalysis, portrait: SongPortrait? = nil) -> IntensityFeatures {
        let bpm = analysis.grid.bpm
        let effective = effectiveBPM(bpm)
        let tempo = unit(effective, low: 90, high: 145)
        let beats = analysis.measurements
        let bars = portrait?.bars ?? []
        guard !beats.isEmpty else {
            return packed(
                bpm: bpm,
                effective: effective,
                loudnessDB: -80,
                peakDB: -80,
                bassDB: -80,
                lowMidDB: -80,
                loudness: 0,
                bass: 0,
                drum: 0,
                tempo: tempo,
                pulse: 0,
                calm: 0,
                dense: 0,
                count: 0,
                tags: []
            )
        }
        let bodies = beats.map(body)
        let spectralMean = mean(bodies)
        let spectralPeak = Math.percentile(bodies, 85)
        let spectralLoud = 0.65 * unit(spectralMean, low: -32, high: 8) + 0.35 * unit(spectralPeak, low: -32, high: 8)
        let low = mean(beats.map(\.low20to150))
        let lowMid = mean(beats.map { max($0.percussive200to1500, $0.harmonic200to1500) })
        let bass = 0.6 * unit(low, low: -36, high: 0) + 0.4 * unit(lowMid, low: -28, high: 4)
        let percussion = beats.map(\.percussive200to4000)
        let punch = mean(beats.map { $0.percussive200to1500 - $0.harmonic200to1500 })
        let acousticDrum = 0.45 * unit(mean(percussion), low: -34, high: 4)
            + 0.35 * unit(Math.percentile(percussion, 90), low: -24, high: 8)
            + 0.20 * unit(punch, low: -4, high: 14)
        var drum = acousticDrum
        var loudness = spectralLoud
        var loudnessDB = spectralMean
        var peakDB = spectralPeak
        if !bars.isEmpty {
            let levels = bars.map { waveformDB($0.energy) }
            let waveform = 0.65 * unit(mean(levels), low: -28, high: -8) + 0.35 * unit(Math.percentile(levels, 85), low: -28, high: -8)
            loudness = 0.75 * waveform + 0.25 * spectralLoud
            loudnessDB = mean(levels)
            peakDB = Math.percentile(levels, 85)
            let drums = bars.map(\.drumScore)
            if drums.contains(where: { $0 > 0.05 }) {
                let classifier = min(1, 0.6 * mean(drums) + 0.4 * Math.percentile(drums, 90))
                let crest = unit(Math.percentile(bars.map(\.crestDB), 90), low: 8, high: 20)
                drum = 0.62 * classifier + 0.23 * acousticDrum + 0.15 * crest
            }
        }
        let beatPulse = pulseFraction(beats)
        let pulse: Double
        if bars.isEmpty {
            pulse = beatPulse
        } else {
            let dense = bars.filter { $0.energy >= 4 || $0.drumScore >= 0.55 || $0.percussion >= 4 }.count
            pulse = 0.55 * beatPulse + 0.45 * Double(dense) / Double(bars.count)
        }
        let distribution = distribution(beats: beats, bars: bars)
        return packed(
            bpm: bpm,
            effective: effective,
            loudnessDB: loudnessDB,
            peakDB: peakDB,
            bassDB: low,
            lowMidDB: lowMid,
            loudness: loudness,
            bass: bass,
            drum: drum,
            tempo: tempo,
            pulse: pulse,
            calm: distribution.calm,
            dense: distribution.dense,
            count: distribution.count,
            tags: tags(of: bars)
        )
    }

    /// One score per song, aligned with `analyses`. A missing analysis stays at 0.5
    /// and does not move the scale. Analysed songs keep an absolute level, with a
    /// partial min-max only when the playlist actually spans a range.
    public static func scores(analyses: [SongAnalysis?], portraits: [SongPortrait?] = []) -> [Double] {
        let absolutes: [Double?] = analyses.enumerated().map { index, analysis in
            guard let analysis else { return nil }
            let portrait = index < portraits.count ? portraits[index] : nil
            return features(analysis, portrait: portrait).absolute
        }
        let blended = blend(absolutes.compactMap { $0 })
        var cursor = 0
        return absolutes.map { value in
            guard value != nil else { return 0.5 }
            let next = blended[cursor]
            cursor += 1
            return next
        }
    }

    /// One compact line for the on-device model. Keys are fixed so a prompt stays small.
    public static func facts(name: String, analysis: SongAnalysis?, portrait: SongPortrait?) -> String {
        guard let analysis else { return "name=\(name) | not_analysed=1" }
        let row = features(analysis, portrait: portrait)
        let tagText = row.tags.isEmpty ? "ingen" : row.tags.joined(separator: ",")
        return String(
            format: "name=%@ | eff_bpm=%.1f | raw_bpm=%.1f | loudness_db=%.1f | peak_db=%.1f | drum_score=%.2f | bass_db=%.1f | lowmid_db=%.1f | pulse=%.2f | bars=%d | dense=%d | calm=%d | tags=%@",
            name,
            row.effectiveBPM,
            row.bpm,
            row.loudnessDB,
            row.peakDB,
            row.drum,
            row.bassDB,
            row.lowMidDB,
            row.pulse,
            row.barCount,
            row.denseBars,
            row.calmBars,
            tagText
        )
    }

    private static func packed(
        bpm: Double,
        effective: Double,
        loudnessDB: Double,
        peakDB: Double,
        bassDB: Double,
        lowMidDB: Double,
        loudness: Double,
        bass: Double,
        drum: Double,
        tempo: Double,
        pulse: Double,
        calm: Int,
        dense: Int,
        count: Int,
        tags: [String]
    ) -> IntensityFeatures {
        let absolute = loudnessWeight * loudness
            + bassWeight * bass
            + drumWeight * drum
            + tempoWeight * tempo
            + pulseWeight * pulse
        return IntensityFeatures(
            bpm: bpm,
            effectiveBPM: effective,
            loudnessDB: loudnessDB,
            peakDB: peakDB,
            bassDB: bassDB,
            lowMidDB: lowMidDB,
            loudness: loudness,
            bass: bass,
            drum: drum,
            tempo: tempo,
            pulse: pulse,
            absolute: absolute,
            calmBars: calm,
            denseBars: dense,
            barCount: count,
            tags: tags
        )
    }

    private static func blend(_ values: [Double]) -> [Double] {
        guard values.count > 1 else { return values }
        let low = values.min() ?? 0
        let high = values.max() ?? 0
        let width = high - low
        if !width.isFinite || width < similarSpread { return values }
        return values.map { value in
            let relative = (value - low) / width
            return absoluteBlend * value + relativeBlend * relative
        }
    }

    /// Body of the beat: sub, kick and low-mid. Air and fiddle bands are left out.
    private static func body(_ beat: BeatMeasurement) -> Double {
        mean([
            beat.low20to150,
            beat.percussive200to4000,
            beat.percussive200to1500,
            beat.harmonic200to1500
        ])
    }

    /// Bar energy is an RMS bucket: 2 is about −30 dBFS, 5 is −8 dBFS or hotter.
    private static func waveformDB(_ energy: Int) -> Double {
        let centers = [-54.0, -42, -30, -21, -15, -8]
        return centers[min(centers.count - 1, max(0, energy))]
    }

    private static func pulseFraction(_ beats: [BeatMeasurement]) -> Double {
        let pulses = beats.map { max($0.percussive200to4000, $0.low20to150) }
        guard !pulses.isEmpty else { return 0 }
        let floor = Math.percentile(pulses, 40) - 3
        let count = Double(pulses.count)
        let strong = Double(pulses.filter { $0 > -20 }.count) / count
        let steady = Double(pulses.filter { $0 >= floor && $0 > -26 }.count) / count
        return 0.65 * strong + 0.35 * steady
    }

    private static func distribution(beats: [BeatMeasurement], bars: [BarPortrait]) -> (calm: Int, dense: Int, count: Int) {
        if !bars.isEmpty {
            let calm = bars.filter { $0.energy <= 2 && $0.drumScore < 0.35 && $0.percussion <= 2 }.count
            let dense = bars.filter { $0.energy >= 4 || $0.drumScore >= 0.55 || $0.percussion >= 4 }.count
            return (calm, dense, bars.count)
        }
        let calm = beats.filter { body($0) < -24 && $0.percussive200to4000 < -20 }.count
        let dense = beats.filter { body($0) > -8 && $0.percussive200to4000 > -12 }.count
        return (calm, dense, beats.count)
    }

    private static func tags(of bars: [BarPortrait]) -> [String] {
        guard !bars.isEmpty else { return [] }
        let vocal = mean(bars.map(\.vocal))
        let fiddle = mean(bars.map(\.fiddleScore))
        let drum = mean(bars.map(\.drumScore))
        let melodic = mean(bars.map(\.melodicScore))
        let humming = mean(bars.map(\.hummingScore))
        var tags: [String] = []
        if vocal >= 0.35 { tags.append("vokal") }
        if fiddle >= 0.30 { tags.append("fele") }
        if drum >= 0.45 { tags.append("trommer") }
        if melodic >= 0.40 && fiddle < 0.30 { tags.append("melodisk") }
        if humming >= 0.35 { tags.append("nynning") }
        let labels = bars.map(\.tag).filter { !$0.isEmpty && $0 != "stille" }
        if let common = mode(labels), !tags.contains(common) { tags.append(common) }
        let personal = bars.map(\.personalLabel).filter { !$0.isEmpty }
        if let common = mode(personal), !tags.contains(common) { tags.append(common) }
        return tags
    }

    private static func mode(_ labels: [String]) -> String? {
        var counts: [String: Int] = [:]
        for label in labels { counts[label, default: 0] += 1 }
        return counts.max { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key > rhs.key
        }?.key
    }

    private static func unit(_ value: Double, low: Double, high: Double) -> Double {
        guard value.isFinite else { return 0 }
        let width = high - low
        guard width > 1e-9 else { return 0 }
        return min(1, max(0, (value - low) / width))
    }

    private static func mean(_ values: [Double]) -> Double {
        let finite = values.filter(\.isFinite)
        guard !finite.isEmpty else { return 0 }
        return finite.reduce(0, +) / Double(finite.count)
    }

    /// Feature row saved with a listener rating. Brightness is recorded here so a
    /// personal model can learn from it, and it is not part of `absolute`.
    public static func vector(_ analysis: SongAnalysis, portrait: SongPortrait? = nil) -> IntensityVector {
        let row = features(analysis, portrait: portrait)
        let beats = analysis.measurements
        let bars = portrait?.bars ?? []
        return IntensityVector(
            effectiveBPM: row.effectiveBPM,
            rawBPM: row.bpm,
            drumDrive: row.drum,
            loudnessDB: row.loudnessDB,
            bassDB: row.bassDB,
            lowMidDB: row.lowMidDB,
            pulse: row.pulse,
            centroidHz: centroidHz(beats: beats, bars: bars),
            crestDB: crestDB(beats: beats, bars: bars),
            width: bars.isEmpty ? 0 : min(1, max(0, mean(bars.map(\.width)))),
            vocal: bars.isEmpty ? 0 : min(1, max(0, mean(bars.map(\.vocal)))),
            drumsOnly: drumsOnly(beats: beats, bars: bars),
            acoustic: row.absolute
        )
    }

    private static func centroidHz(beats: [BeatMeasurement], bars: [BarPortrait]) -> Double {
        let measured = bars.map(\.centroidHz).filter { $0 > 1 }
        if !measured.isEmpty { return mean(measured) }
        var moment = 0.0
        var weight = 0.0
        for beat in beats {
            addPower(&moment, &weight, beat.low20to150, 85)
            addPower(&moment, &weight, beat.harmonic200to1500, 850)
            addPower(&moment, &weight, beat.harmonic1500to4000, 2_750)
            addPower(&moment, &weight, beat.harmonic4000to12000, 8_000)
        }
        return weight > 0 ? moment / weight : 1_000
    }

    private static func addPower(_ moment: inout Double, _ weight: inout Double, _ db: Double, _ hertz: Double) {
        guard db.isFinite else { return }
        let power = pow(10, db / 10)
        guard power.isFinite, power > 0 else { return }
        moment += power * hertz
        weight += power
    }

    private static func crestDB(beats: [BeatMeasurement], bars: [BarPortrait]) -> Double {
        if !bars.isEmpty { return mean(bars.map(\.crestDB)) }
        let bodies = beats.map(body)
        guard bodies.count > 1 else { return 0 }
        return Math.percentile(bodies, 90) - Math.percentile(bodies, 10)
    }

    private static func drumsOnly(beats: [BeatMeasurement], bars: [BarPortrait]) -> Double {
        if !bars.isEmpty {
            let hits = bars.filter { bar in
                bar.tag == "kun trommer" || (bar.drumScore >= 0.45 && bar.melodicScore <= 0.25 && bar.vocal < 0.3)
            }.count
            return Double(hits) / Double(bars.count)
        }
        guard !beats.isEmpty else { return 0 }
        let hits = beats.filter { beat in
            let punch = beat.percussive200to1500 - beat.harmonic200to1500
            return punch > 3 && beat.percussive200to4000 > -24
        }.count
        return Double(hits) / Double(beats.count)
    }
}

/// Target intensity across the playlist. Positions run from 0 (start) to 1 (end).
public struct IntensityCurve: Sendable, Equatable, Codable {
    public static let minimumCount = 5
    public static let maximumCount = 9

    public var values: [Double]

    public init(values: [Double]) {
        let clamped = values.map { value in
            guard value.isFinite else { return 0.0 }
            return min(1, max(0, value))
        }
        if (Self.minimumCount...Self.maximumCount).contains(clamped.count) {
            self.values = clamped
        } else {
            self.values = Self.calmPeak
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let values = try container.decode([Double].self)
        self.init(values: values)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(values)
    }

    private static let calmPeak: [Double] = [0.2, 0.35, 0.65, 0.95, 0.7, 0.4, 0.2]
    private static let build: [Double] = [0.15, 0.25, 0.4, 0.55, 0.7, 0.85, 0.95]
    private static let peaks: [Double] = [0.2, 0.75, 0.4, 0.5, 0.95, 0.6, 0.2]
    private static let level: [Double] = [0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5]

    public static let calmPeakCalm = IntensityCurve(values: calmPeak)
    public static let steadyBuild = IntensityCurve(values: build)
    public static let twoPeaks = IntensityCurve(values: peaks)
    public static let flat = IntensityCurve(values: level)

    public var labels: [String] {
        let count = values.count
        return (0..<count).map { index in
            if index == 0 { return "Start" }
            if index == count - 1 { return "Slutt" }
            if count % 2 == 1 && index == count / 2 { return "Midt" }
            let percent = Int((Double(index) / Double(count - 1) * 100).rounded())
            return "\(percent)%"
        }
    }

    public func position(of index: Int) -> Double {
        guard values.count > 1, values.indices.contains(index) else { return 0 }
        return Double(index) / Double(values.count - 1)
    }

    /// Where song `index` sits when `count` songs share the playlist.
    public static func slot(_ index: Int, of count: Int) -> Double {
        guard count > 1 else { return 0.5 }
        let clamped = min(count - 1, max(0, index))
        return Double(clamped) / Double(count - 1)
    }

    /// Catmull-Rom through the setpoints, held inside 0...1.
    public func value(at position: Double) -> Double {
        let count = values.count
        guard count > 0 else { return 0 }
        if count == 1 { return values[0] }
        let x = min(1, max(0, position.isFinite ? position : 0))
        let scaled = x * Double(count - 1)
        let index = min(count - 2, max(0, Int(scaled)))
        let u = scaled - Double(index)
        let p0 = values[max(0, index - 1)]
        let p1 = values[index]
        let p2 = values[index + 1]
        let p3 = values[min(count - 1, index + 2)]
        let u2 = u * u
        let u3 = u2 * u
        let raw = 0.5 * (
            (2 * p1) +
            (-p0 + p2) * u +
            (2 * p0 - 5 * p1 + 4 * p2 - p3) * u2 +
            (-p0 + 3 * p1 - 3 * p2 + p3) * u3
        )
        guard raw.isFinite else { return p1 }
        return min(1, max(0, raw))
    }

    public func setting(_ index: Int, to value: Double) -> IntensityCurve {
        guard values.indices.contains(index) else { return self }
        var copy = values
        let next = value.isFinite ? min(1, max(0, value)) : values[index]
        copy[index] = next
        return IntensityCurve(values: copy)
    }

    public func resampled(count: Int) -> IntensityCurve {
        let n = min(Self.maximumCount, max(Self.minimumCount, count))
        if n == values.count { return self }
        let next = (0..<n).map { index in
            value(at: Double(index) / Double(n - 1))
        }
        return IntensityCurve(values: next)
    }
}

public struct IntensitySong: Sendable, Equatable {
    public var bpm: Double?
    public var intensity: Double

    public init(bpm: Double?, intensity: Double) {
        self.bpm = bpm
        self.intensity = intensity.isFinite ? min(1, max(0, intensity)) : 0.5
    }
}

public struct IntensityFit: Sendable, Equatable {
    public var intensity: Double
    public var tempo: Double
    public var combined: Double
    public var percent: Int

    public init(intensity: Double, tempo: Double, combined: Double, percent: Int) {
        self.intensity = intensity
        self.tempo = tempo
        self.combined = combined
        self.percent = percent
    }
}

public struct IntensityPlan: Sendable, Equatable {
    public var order: [Int]
    public var fit: IntensityFit

    public init(order: [Int], fit: IntensityFit) {
        self.order = order
        self.fit = fit
    }
}

public enum IntensityPlanner {
    /// How much of the score is "song sits on the curve". The rest is tempo smoothness.
    public static let intensityWeight = 0.7
    public static let tempoWeight = 0.3
    /// A 40 BPM jump between neighbours uses the whole tempo penalty.
    public static let bpmSpan = 40.0

    public static func assess(order: [Int], songs: [IntensitySong], curve: IntensityCurve) -> IntensityFit {
        let count = songs.count
        guard count > 0, order.count == count else {
            return IntensityFit(intensity: 1, tempo: 1, combined: 1, percent: 100)
        }
        var intensityError = 0.0
        for slot in 0..<count {
            let song = songs[order[slot]]
            let target = curve.value(at: IntensityCurve.slot(slot, of: count))
            intensityError += abs(song.intensity - target)
        }
        let intensity = 1 - intensityError / Double(count)
        var tempoError = 0.0
        if count > 1 {
            for slot in 0..<(count - 1) {
                tempoError += bpmPenalty(songs[order[slot]].bpm, songs[order[slot + 1]].bpm)
            }
        }
        let tempo = count > 1 ? 1 - tempoError / Double(count - 1) : 1
        let combined = intensityWeight * intensity + tempoWeight * tempo
        return IntensityFit(
            intensity: intensity,
            tempo: tempo,
            combined: combined,
            percent: percent(combined)
        )
    }

    /// Greedy placement, then swap refinement. Locked ends keep songs 0 and n−1.
    /// The current order is kept when a search is not a strict improvement.
    public static func plan(songs: [IntensitySong], curve: IntensityCurve, lockEnds: Bool) -> IntensityPlan {
        let count = songs.count
        let identity = Array(0..<count)
        let identityFit = assess(order: identity, songs: songs, curve: curve)
        guard count > 1 else {
            return IntensityPlan(order: identity, fit: identityFit)
        }
        var order = greedy(songs: songs, curve: curve, lockEnds: lockEnds)
        refine(&order, songs: songs, curve: curve, lockEnds: lockEnds)
        let fitted = assess(order: order, songs: songs, curve: curve)
        if fitted.combined <= identityFit.combined + 1e-9 {
            return IntensityPlan(order: identity, fit: identityFit)
        }
        return IntensityPlan(order: order, fit: fitted)
    }

    static func bpmPenalty(_ left: Double?, _ right: Double?) -> Double {
        guard let left, let right, left.isFinite, right.isFinite else { return 0 }
        return min(1, abs(left - right) / bpmSpan)
    }

    private static func percent(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return min(100, max(0, Int((value * 100).rounded())))
    }

    private static func greedy(songs: [IntensitySong], curve: IntensityCurve, lockEnds: Bool) -> [Int] {
        let count = songs.count
        var used = Array(repeating: false, count: count)
        var order = Array(repeating: 0, count: count)
        let locked = lockEnds && count >= 2
        if locked {
            order[0] = 0
            order[count - 1] = count - 1
            used[0] = true
            used[count - 1] = true
        }
        let start = locked ? 1 : 0
        let end = locked ? count - 1 : count
        for slot in start..<end {
            let target = curve.value(at: IntensityCurve.slot(slot, of: count))
            let previous = slot > 0 ? order[slot - 1] : nil
            var bestIndex = 0
            var bestCost = Double.greatestFiniteMagnitude
            var found = false
            for candidate in 0..<count where !used[candidate] {
                let intensity = abs(songs[candidate].intensity - target)
                let tempo = previous.map { bpmPenalty(songs[$0].bpm, songs[candidate].bpm) } ?? 0
                let cost = intensityWeight * intensity + tempoWeight * tempo
                if !found || cost < bestCost - 1e-12 || (abs(cost - bestCost) <= 1e-12 && candidate < bestIndex) {
                    bestCost = cost
                    bestIndex = candidate
                    found = true
                }
            }
            order[slot] = bestIndex
            used[bestIndex] = true
        }
        return order
    }

    private static func refine(_ order: inout [Int], songs: [IntensitySong], curve: IntensityCurve, lockEnds: Bool) {
        let count = order.count
        let locked = lockEnds && count >= 2
        let lower = locked ? 1 : 0
        let upper = locked ? count - 1 : count
        guard upper - lower >= 2 else { return }
        for _ in 0..<8 {
            var improved = false
            var best = cost(order, songs: songs, curve: curve)
            for left in lower..<upper {
                for right in (left + 1)..<upper {
                    order.swapAt(left, right)
                    let next = cost(order, songs: songs, curve: curve)
                    if next < best - 1e-12 {
                        best = next
                        improved = true
                    } else {
                        order.swapAt(left, right)
                    }
                }
            }
            if !improved { return }
        }
    }

    private static func cost(_ order: [Int], songs: [IntensitySong], curve: IntensityCurve) -> Double {
        let fit = assess(order: order, songs: songs, curve: curve)
        return 1 - fit.combined
    }
}
