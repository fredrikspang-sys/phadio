import Foundation

/// AI-assisted rhythm-pocket fallback for the outgoing loop. When no clean (non-tonal)
/// 4- or 2-bar loop exists, finds a downbeat-aligned 2-bar (then 1-bar) pocket in the
/// second half of the song where the cached on-Mac Apple SoundAnalysis scores say there
/// is essentially no melody and no voice, while the physical drive stays strong.
/// No models are downloaded and no stem separation is used.
public enum RhythmPocket {
    public static let maxMeanVocal = 0.12
    public static let maxPeakVocal = 0.20
    public static let maxMeanMelodic = 0.20
    public static let maxPeakMelodic = 0.30
    public static let percussiveMarginDB = 4.0
    public static let searchFromFraction = 0.45

    public static func find(
        beats: [ClassifiedBeat],
        measurements: [BeatMeasurement],
        soundScores: [Int: BeatSoundScore],
        downbeatMod4: Int,
        maxTonality: Double?,
        searchFrom: Double = searchFromFraction,
        melodicScale: Double = 1.0
    ) -> LoopPick? {
        guard !measurements.isEmpty, !soundScores.isEmpty else { return nil }
        let byIndex = Dictionary(uniqueKeysWithValues: beats.map { ($0.index, $0) })
        let meas = Dictionary(uniqueKeysWithValues: measurements.map { ($0.index, $0) })
        guard let maxIndex = beats.map(\.index).max() else { return nil }
        let beatCount = maxIndex + 1
        let percMedian = Math.percentile(measurements.map(\.percussive200to4000), 50)
        let down = ((downbeatMod4 % 4) + 4) % 4

        struct Hit { var start: Int; var tonality: Double; var melodic: Double; var aiMelodic: Double }
        var bestByLength: [Int: Hit] = [:]
        for length in [8, 4] {
            var start = Int(Double(beatCount) * searchFrom)
            while ((start - down) % 4 + 4) % 4 != 0 { start += 1 }
            var hits: [Hit] = []
            while start + length <= beatCount - 2 {
                var ok = true
                var vSum = 0.0, vMax = 0.0, mSum = 0.0, mMax = 0.0, ton = 0.0, mel = 0.0, perc = 0.0
                for k in start..<(start + length) {
                    guard let c = byIndex[k], let m = meas[k], let sc = soundScores[k], c.rhythmPresent else { ok = false; break }
                    vSum += sc.vocal; vMax = max(vMax, sc.vocal)
                    mSum += sc.melodic; mMax = max(mMax, sc.melodic)
                    ton += c.tonality; mel += c.melodic; perc += m.percussive200to4000
                }
                if ok {
                    let n = Double(length)
                    let tonMean = ton / n
                    if vSum / n < maxMeanVocal, vMax < maxPeakVocal,
                       mSum / n <= maxMeanMelodic * melodicScale, mMax <= maxPeakMelodic * melodicScale,
                       perc / n >= percMedian - percussiveMarginDB,
                       maxTonality.map({ tonMean < $0 }) ?? true {
                        hits.append(Hit(start: start, tonality: tonMean, melodic: mel / n, aiMelodic: mSum / n))
                    }
                }
                start += 4
            }
            // Cleaner AI melody first (0.05 buckets), then lower tonality, then later in the song.
            if let best = hits.min(by: { l, r in
                let lb = Int(l.aiMelodic / 0.05), rb = Int(r.aiMelodic / 0.05)
                if lb != rb { return lb < rb }
                if abs(l.tonality - r.tonality) > 1e-9 { return l.tonality < r.tonality }
                return l.start > r.start
            }) {
                bestByLength[length] = best
            }
        }
        // 2 bars by default; 1 bar when it is clearly cleaner (less AI melody and lower tonality).
        var choice: (Int, Hit)?
        if let two = bestByLength[8] { choice = (8, two) }
        if let one = bestByLength[4] {
            if let two = bestByLength[8] {
                if one.aiMelodic <= two.aiMelodic - 0.04 && one.tonality <= two.tonality - 1.0 { choice = (4, one) }
            } else {
                choice = (4, one)
            }
        }
        if let (length, best) = choice {
            var pick = LoopPick(
                startBeat: best.start,
                lengthBeats: length,
                meanTonality: best.tonality,
                meanMelodic: best.melodic,
                clean: true,
                onPreferredPhrase: true
            )
            pick.rhythmPocket = true
            return pick
        }
        return nil
    }
}
