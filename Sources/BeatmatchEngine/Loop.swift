import Foundation

public struct LoopPick: Sendable, Equatable {
    public var startBeat: Int
    public var lengthBeats: Int
    public var meanTonality: Double
    public var meanMelodic: Double
    public var clean: Bool
    /// False when the winning segment was not on the detected phrase phase.
    /// It is still bar-aligned (it starts on a downbeat).
    public var onPreferredPhrase: Bool
    /// True when picked by the AI-assisted (Apple SoundAnalysis) 1- or 2-bar rhythm-pocket fallback.
    public var rhythmPocket: Bool = false

    public var bars: Int { lengthBeats / 4 }

    public init(
        startBeat: Int,
        lengthBeats: Int,
        meanTonality: Double,
        meanMelodic: Double,
        clean: Bool,
        onPreferredPhrase: Bool
    ) {
        self.startBeat = startBeat
        self.lengthBeats = lengthBeats
        self.meanTonality = meanTonality
        self.meanMelodic = meanMelodic
        self.clean = clean
        self.onPreferredPhrase = onPreferredPhrase
    }
}

public enum LoopDetector {
    /// Longest clean phrase-aligned segment, 16 beats then 8, matching `loop_detect.py`.
    /// A segment is clean only when every beat is non-tonal and rhythm is present.
    /// Equal lengths break toward the lowest mean melodic level (300–4000 Hz).
    ///
    /// The prototype searched one phrase offset. Beat indices from a fresh grid can land
    /// the same musical loop on the other downbeat-aligned phase, so if the preferred
    /// phase has no clean segment the other bar-aligned phases are tried. A 4-bar loop
    /// still beats a 2-bar loop.
    public static func pick(
        beats: [ClassifiedBeat],
        downbeatMod4: Int,
        phraseOffset: Int,
        allowedLengths: [Int] = [16, 8],
        bars: [BarPortrait] = []
    ) -> LoopPick? {
        let byIndex = Dictionary(uniqueKeysWithValues: beats.map { ($0.index, $0) })
        guard let maxIndex = beats.map(\.index).max() else { return nil }
        let beatCount = maxIndex + 1
        for length in allowedLengths {
            let phases = phases(length: length, downbeatMod: downbeatMod4, preferred: phraseOffset)
            for (phaseIndex, phase) in phases.enumerated() {
                let candidates = cleanCandidates(
                    byIndex: byIndex,
                    beatCount: beatCount,
                    length: length,
                    phase: phase
                )
                if let best = candidates.min(by: { lhs, rhs in
                    let lhsDrums = DrumAlone.covers(startBeat: lhs.startBeat, lengthBeats: length, bars: bars)
                    let rhsDrums = DrumAlone.covers(startBeat: rhs.startBeat, lengthBeats: length, bars: bars)
                    if lhsDrums != rhsDrums { return lhsDrums }
                    if lhs.meanMelodic != rhs.meanMelodic { return lhs.meanMelodic < rhs.meanMelodic }
                    if lhs.meanTonality != rhs.meanTonality { return lhs.meanTonality < rhs.meanTonality }
                    return lhs.startBeat < rhs.startBeat
                }) {
                    return LoopPick(
                        startBeat: best.startBeat,
                        lengthBeats: length,
                        meanTonality: best.meanTonality,
                        meanMelodic: best.meanMelodic,
                        clean: true,
                        onPreferredPhrase: phaseIndex == 0
                    )
                }
            }
        }
        // Fallback when no non-tonal rhythm-only segment exists: allow rhythmic segments
        // containing voices or melody, keeping bar/phrase alignment and preferring later
        // segments near the end of the outgoing song.
        for length in allowedLengths {
            let phases = phases(length: length, downbeatMod: downbeatMod4, preferred: phraseOffset)
            for (phaseIndex, phase) in phases.enumerated() {
                let candidates = rhythmicCandidates(
                    byIndex: byIndex,
                    beatCount: beatCount,
                    length: length,
                    phase: phase
                )
                if let best = candidates.min(by: { lhs, rhs in
                    if lhs.startBeat != rhs.startBeat { return lhs.startBeat > rhs.startBeat }
                    if lhs.meanMelodic != rhs.meanMelodic { return lhs.meanMelodic < rhs.meanMelodic }
                    return lhs.meanTonality < rhs.meanTonality
                }) {
                    return LoopPick(
                        startBeat: best.startBeat,
                        lengthBeats: length,
                        meanTonality: best.meanTonality,
                        meanMelodic: best.meanMelodic,
                        clean: false,
                        onPreferredPhrase: phaseIndex == 0
                    )
                }
            }
        }
        return nil
    }

    /// Evaluate one explicit segment. Used when the listener overrides the start.
    public static func inspect(beats: [ClassifiedBeat], start: Int, length: Int) -> LoopPick? {
        let byIndex = Dictionary(uniqueKeysWithValues: beats.map { ($0.index, $0) })
        var chosen: [ClassifiedBeat] = []
        for k in start..<(start + length) {
            guard let beat = byIndex[k] else { return nil }
            chosen.append(beat)
        }
        let clean = chosen.allSatisfy { !$0.tonal && $0.rhythmPresent }
        return LoopPick(
            startBeat: start,
            lengthBeats: length,
            meanTonality: Math.mean(chosen.map(\.tonality)),
            meanMelodic: Math.mean(chosen.map(\.melodic)),
            clean: clean,
            onPreferredPhrase: true
        )
    }

    /// Every rhythmic 4-bar and 2-bar segment, preferred phrase first, including
    /// segments with voices or melody. Clean (non-tonal) segments are listed first
    /// within each length and phase. 1 bar is not listed: it stays a manual override.
    public static func list(
        beats: [ClassifiedBeat],
        downbeatMod4: Int,
        phraseOffset: Int,
        allowedLengths: [Int] = [16, 8]
    ) -> [LoopPick] {
        let byIndex = Dictionary(uniqueKeysWithValues: beats.map { ($0.index, $0) })
        guard let maxIndex = beats.map(\.index).max() else { return [] }
        let beatCount = maxIndex + 1
        var found: [LoopPick] = []
        for length in allowedLengths where length == 16 || length == 8 {
            let phases = phases(length: length, downbeatMod: downbeatMod4, preferred: phraseOffset)
            for (phaseIndex, phase) in phases.enumerated() {
                let candidates = rhythmicCandidates(
                    byIndex: byIndex,
                    beatCount: beatCount,
                    length: length,
                    phase: phase
                ).sorted { lhs, rhs in
                    if lhs.clean != rhs.clean { return lhs.clean }
                    return lhs.startBeat < rhs.startBeat
                }
                for candidate in candidates {
                    found.append(LoopPick(
                        startBeat: candidate.startBeat,
                        lengthBeats: length,
                        meanTonality: candidate.meanTonality,
                        meanMelodic: candidate.meanMelodic,
                        clean: candidate.clean,
                        onPreferredPhrase: phaseIndex == 0
                    ))
                }
            }
        }
        return found
    }

    private struct Candidate {
        var startBeat: Int
        var meanTonality: Double
        var meanMelodic: Double
        var clean: Bool
    }

    private static func cleanCandidates(
        byIndex: [Int: ClassifiedBeat],
        beatCount: Int,
        length: Int,
        phase: Int
    ) -> [Candidate] {
        candidates(byIndex: byIndex, beatCount: beatCount, length: length, phase: phase, requireNonTonal: true)
    }

    private static func rhythmicCandidates(
        byIndex: [Int: ClassifiedBeat],
        beatCount: Int,
        length: Int,
        phase: Int
    ) -> [Candidate] {
        candidates(byIndex: byIndex, beatCount: beatCount, length: length, phase: phase, requireNonTonal: false)
    }

    private static func candidates(
        byIndex: [Int: ClassifiedBeat],
        beatCount: Int,
        length: Int,
        phase: Int,
        requireNonTonal: Bool
    ) -> [Candidate] {
        let step = length == 8 ? 8 : (length == 4 ? 4 : 16)
        var start = phase % step
        if start < 0 { start += step }
        var out: [Candidate] = []
        while start + length <= beatCount {
            var segment: [ClassifiedBeat] = []
            var complete = true
            for k in start..<(start + length) {
                guard let beat = byIndex[k] else {
                    complete = false
                    break
                }
                segment.append(beat)
            }
            if complete, segment.allSatisfy({ $0.rhythmPresent && (!requireNonTonal || !$0.tonal) }) {
                out.append(Candidate(
                    startBeat: start,
                    meanTonality: Math.mean(segment.map(\.tonality)),
                    meanMelodic: Math.mean(segment.map(\.melodic)),
                    clean: segment.allSatisfy { !$0.tonal }
                ))
            }
            start += step
        }
        return out
    }

    /// Downbeat-aligned residues. The preferred phrase phase is first.
    static func phases(length: Int, downbeatMod: Int, preferred: Int) -> [Int] {
        let down = positiveMod(downbeatMod, 4)
        if length <= 4 {
            return [down]
        }
        if length == 8 {
            let base = down % 4
            let options = [base, base + 4]
            let pref = positiveMod(preferred, 8)
            if options.contains(pref) {
                return [pref] + options.filter { $0 != pref }
            }
            return options
        }
        let options = (0..<4).map { down + 4 * $0 }
        let pref = positiveMod(preferred, 16)
        if options.contains(pref) {
            return [pref] + options.filter { $0 != pref }
        }
        return options
    }

    private static func positiveMod(_ value: Int, _ modulus: Int) -> Int {
        let m = value % modulus
        return m >= 0 ? m : m + modulus
    }
}

public enum BassSwap {
    /// Minimum overlap after B's entry so the gradual fade of A's mids and highs
    /// into B has room (at least 2 bars) instead of becoming an abrupt cut.
    public static let minimumOverlapBeats = 8
    /// Primary early search window from the first eligible downbeat (8 bars = 32 beats).
    public static let earlyWindowBeats = 32
    /// Extended fallback window when B has a quiet/ambient intro (16 bars = 64 beats).
    public static let extendedWindowBeats = 64
    /// Alignment score threshold (0...1) for accepting an early bar as aligned within tolerance.
    /// BeatGrid inliers already enforce +/-40 ms onset tolerance per beat; 0.80 allows minor
    /// bar-level variation (e.g. 3 of 4 beats on-grid) without requiring an exact match.
    public static let alignmentThreshold = 0.80
    /// Tie tolerance when selecting the earliest bar among the highest-scoring candidates.
    public static let scoreTieTolerance = 0.05

    private struct Candidate {
        var beat: Int
        var score: Double
        var solid: Bool
    }

    /// Choose an early downbeat of B (after the melodic cut and at least 2 bars after B enters)
    /// where B's bass beats land approximately on the same beat positions as A's loop,
    /// independent of bass loudness.
    public static func choose(
        beats: [ClassifiedBeat],
        loopBeats: [ClassifiedBeat],
        entryBeat: Int,
        earliestBeat: Int,
        downbeatMod4: Int,
        latestBeat: Int,
        loopStartBeat: Int? = nil,
        rampBeats: Int = 32
    ) -> (beat: Int, compromised: Bool)? {
        guard !beats.isEmpty else { return nil }
        let medianBass = Math.percentile(beats.map(\.low), 50)
        let byIndex = Dictionary(uniqueKeysWithValues: beats.map { ($0.index, $0) })

        // Extract A's bar-level bass-beat pattern normalized to A's own peak (loudness-independent).
        let loopBase = loopStartBeat ?? loopBeats.map(\.index).min() ?? 0
        var aSums = [Double](repeating: 0, count: 4)
        var aCounts = [Int](repeating: 0, count: 4)
        for beat in loopBeats {
            let pos = positiveMod(beat.index - loopBase, 4)
            aSums[pos] += beat.low
            aCounts[pos] += 1
        }
        let aWeight: [Double]
        let aActive: [Bool]
        if aCounts.contains(where: { $0 > 0 }) {
            let aLow = (0..<4).map { p in
                aCounts[p] > 0 ? aSums[p] / Double(aCounts[p]) : (medianBass - 12.0)
            }
            let aPeak = aLow.max() ?? 0
            aWeight = aLow.map { Math.clamp(($0 - (aPeak - 12.0)) / 12.0, 0.0, 1.0) }
            aActive = aLow.map { $0 >= aPeak - 6.0 }
        } else {
            aWeight = [1.0, 0.5, 0.5, 0.5]
            aActive = [true, false, false, false]
        }

        let down = positiveMod(downbeatMod4, 4)
        var start = max(entryBeat + minimumOverlapBeats, earliestBeat)
        let remainder = positiveMod(start - down, 4)
        if remainder != 0 { start += 4 - remainder }
        guard start + 3 <= latestBeat else { return nil }

        let earlyEnd = min(latestBeat - 3, start + earlyWindowBeats)
        let extendedEnd = min(latestBeat - 3, start + extendedWindowBeats)

        var candidates: [Candidate] = []
        var beat = start
        while beat + 3 <= latestBeat {
            var present: [Double] = []
            var raw = [Double?](repeating: nil, count: 4)
            for k in 0..<4 {
                if let row = byIndex[beat + k] {
                    raw[k] = row.low
                    present.append(row.low)
                }
            }
            if !present.isEmpty {
                let barMean = Math.mean(present)
                let barMax = present.max() ?? barMean
                let bRef = max(barMax, medianBass - 6.0)
                var bWeight = [Double](repeating: 0.0, count: 4)
                for k in 0..<4 {
                    if let v = raw[k] {
                        bWeight[k] = Math.clamp((v - (bRef - 12.0)) / 12.0, 0.0, 1.0)
                    }
                }
                var dot = 0.0
                var na = 0.0
                var nb = 0.0
                var activeTotal = 0
                var activeMatched = 0
                for k in 0..<4 {
                    let aPos = positiveMod(rampBeats + (beat + k - entryBeat), 4)
                    let aw = aWeight[aPos]
                    let bw = bWeight[k]
                    dot += aw * bw
                    na += aw * aw
                    nb += bw * bw
                    if aActive[aPos] {
                        activeTotal += 1
                        if bw >= 0.45 { activeMatched += 1 }
                    }
                }
                let cosSim = (na > 1e-9 && nb > 1e-9) ? (dot / (na * nb).squareRoot()) : 0.0
                let coverage = activeTotal > 0 ? Double(activeMatched) / Double(activeTotal) : 1.0
                let score = 0.6 * cosSim + 0.4 * coverage
                let solid = present.count >= 2 && barMean >= medianBass - 6.0
                candidates.append(Candidate(beat: beat, score: score, solid: solid))
            }
            beat += 4
        }

        guard !candidates.isEmpty else { return nil }

        func pickEarliestAligned(from pool: [Candidate]) -> Candidate? {
            guard !pool.isEmpty else { return nil }
            if let firstGood = pool.first(where: { $0.score >= alignmentThreshold }) {
                return firstGood
            }
            guard let bestScore = pool.map(\.score).max() else { return nil }
            return pool.first(where: { $0.score >= bestScore - scoreTieTolerance }) ?? pool.first
        }

        let earlySolid = candidates.filter { $0.beat <= earlyEnd && $0.solid }
        if let chosen = pickEarliestAligned(from: earlySolid) {
            return (chosen.beat, false)
        }

        let extendedSolid = candidates.filter { $0.beat <= extendedEnd && $0.solid }
        if let chosen = pickEarliestAligned(from: extendedSolid) {
            return (chosen.beat, false)
        }

        let anySolid = candidates.filter { $0.solid }
        if let chosen = pickEarliestAligned(from: anySolid) {
            return (chosen.beat, false)
        }

        let earlyAny = candidates.filter { $0.beat <= earlyEnd }
        if let chosen = pickEarliestAligned(from: earlyAny) ?? pickEarliestAligned(from: candidates) {
            return (chosen.beat, true)
        }
        return nil
    }

    private static func positiveMod(_ value: Int, _ modulus: Int) -> Int {
        let m = value % modulus
        return m >= 0 ? m : m + modulus
    }
}

public enum MelodicCut {
    /// v7 cuts A's mids and highs over the beat before B's first tonal beat,
    /// finishing on the beat before the melody (B's beat 5 → cut from beat 3 to 4).
    public static func window(firstTonalBeat: Int?) -> (start: Int, end: Int, melodyStartsImmediately: Bool) {
        guard let first = firstTonalBeat else {
            return (3, 4, false)
        }
        if first <= 1 {
            return (0, 1, true)
        }
        return (first - 2, first - 1, false)
    }
}
