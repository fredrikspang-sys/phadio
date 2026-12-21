import Foundation

/// Lightweight in-RAM track snapshot for intensity-preserving transition rematching.
/// Built exclusively from already-loaded SongAnalysis and optional SongPortrait data.
public struct RematchTrack: Sendable {
    public var id: UUID
    public var title: String
    /// Effective intensity level in 1...4 (manual 1–4 rank if set, otherwise bucketed from displayed intensity).
    public var intensityLevel: Int
    public var analysis: SongAnalysis?
    public var portrait: SongPortrait?
    public var frameCount: Int
    public var sampleRate: Double

    public init(
        id: UUID,
        title: String,
        intensityLevel: Int,
        analysis: SongAnalysis?,
        portrait: SongPortrait? = nil,
        frameCount: Int = 0,
        sampleRate: Double = 48_000
    ) {
        self.id = id
        self.title = title
        self.intensityLevel = min(4, max(1, intensityLevel))
        self.analysis = analysis
        self.portrait = portrait
        self.frameCount = frameCount
        self.sampleRate = sampleRate
    }
}

/// Directed compatibility score for transitioning from Track A's outro into Track B's intro.
public struct TransitionCompatibility: Sendable, Equatable {
    public var fromID: UUID
    public var toID: UUID
    /// Overall compatibility in 0...100.
    public var overall: Double
    /// Octave-folded BPM stretch compatibility in 0...100.
    public var tempoScore: Double
    /// Camelot/key and transition-zone chroma compatibility in 0...100.
    public var harmonyScore: Double
    /// Loop cleanliness and vocal/melodic clash avoidance in 0...100.
    public var clashScore: Double
    /// Outro-A to intro-B spectral and bass/body continuity in 0...100.
    public var energyScore: Double
    /// Effective BPM stretch percentage (0 = exact match).
    public var bpmStretchPercent: Double
    /// True when the transition is weak (score < 55, severe tempo stretch, or severe vocal/melodic clash).
    public var isWeak: Bool

    public init(
        fromID: UUID,
        toID: UUID,
        overall: Double,
        tempoScore: Double,
        harmonyScore: Double,
        clashScore: Double,
        energyScore: Double,
        bpmStretchPercent: Double,
        isWeak: Bool
    ) {
        self.fromID = fromID
        self.toID = toID
        self.overall = overall
        self.tempoScore = tempoScore
        self.harmonyScore = harmonyScore
        self.clashScore = clashScore
        self.energyScore = energyScore
        self.bpmStretchPercent = bpmStretchPercent
        self.isWeak = isWeak
    }
}

/// Summary of one contiguous intensity group before and after rematching.
public struct RematchGroupSummary: Sendable, Equatable, Identifiable {
    public var id: Int { groupIndex }
    public var groupIndex: Int
    public var intensityLevel: Int
    public var trackCount: Int
    public var beforeAvgScore: Double
    public var afterAvgScore: Double
    public var beforeWeakCount: Int
    public var afterWeakCount: Int

    public init(
        groupIndex: Int,
        intensityLevel: Int,
        trackCount: Int,
        beforeAvgScore: Double,
        afterAvgScore: Double,
        beforeWeakCount: Int,
        afterWeakCount: Int
    ) {
        self.groupIndex = groupIndex
        self.intensityLevel = intensityLevel
        self.trackCount = trackCount
        self.beforeAvgScore = beforeAvgScore
        self.afterAvgScore = afterAvgScore
        self.beforeWeakCount = beforeWeakCount
        self.afterWeakCount = afterWeakCount
    }
}

/// Non-destructive preview of an intensity-preserving queue rematch.
public struct RematchPreview: Sendable, Equatable {
    public var originalOrder: [UUID]
    public var proposedOrder: [UUID]
    public var beforeAvgScore: Double
    public var afterAvgScore: Double
    public var beforeWeakCount: Int
    public var afterWeakCount: Int
    public var groupSummaries: [RematchGroupSummary]
    public var beforePairScores: [TransitionCompatibility]
    public var afterPairScores: [TransitionCompatibility]
    public var elapsedMs: Double
    public var hasChanges: Bool

    public init(
        originalOrder: [UUID],
        proposedOrder: [UUID],
        beforeAvgScore: Double,
        afterAvgScore: Double,
        beforeWeakCount: Int,
        afterWeakCount: Int,
        groupSummaries: [RematchGroupSummary],
        beforePairScores: [TransitionCompatibility],
        afterPairScores: [TransitionCompatibility],
        elapsedMs: Double,
        hasChanges: Bool
    ) {
        self.originalOrder = originalOrder
        self.proposedOrder = proposedOrder
        self.beforeAvgScore = beforeAvgScore
        self.afterAvgScore = afterAvgScore
        self.beforeWeakCount = beforeWeakCount
        self.afterWeakCount = afterWeakCount
        self.groupSummaries = groupSummaries
        self.beforePairScores = beforePairScores
        self.afterPairScores = afterPairScores
        self.elapsedMs = elapsedMs
        self.hasChanges = hasChanges
    }
}

/// Purely in-RAM transition compatibility scorer and within-intensity path optimizer.
/// Reorders tracks strictly inside contiguous intensity runs while jointly optimizing
/// inter-group bridge transitions.
public enum IntensityRematcher {
    /// Penalty applied per weak transition in the path objective so weak/clashing pairs are eliminated first.
    public static let weakTransitionPenalty: Double = 25.0
    /// Threshold below which a transition is flagged as weak.
    public static let weakScoreThreshold: Double = 55.0
    /// Maximum group size for exact Held-Karp all-endpoint DP.
    public static let exactDPLimit: Int = 13

    /// Maps a 0...1 intensity score to a 1...4 bucket aligned with IntensityRankStore (1=0%, 2=33%, 3=67%, 4=100%).
    public static func bucket(for score: Double) -> Int {
        guard score.isFinite else { return 2 }
        let clamped = min(1.0, max(0.0, score))
        return min(4, max(1, Int((clamped * 3.0).rounded()) + 1))
    }

    /// Scores a single directed transition from outgoing Track A to incoming Track B purely from RAM.
    public static func score(
        from outgoing: RematchTrack,
        to incoming: RematchTrack,
        thresholds: ClassificationThresholds = .v7
    ) -> TransitionCompatibility {
        let a = buildProfile(for: outgoing, thresholds: thresholds)
        let b = buildProfile(for: incoming, thresholds: thresholds)
        return scorePair(from: a, to: b)
    }

    /// Computes an intensity-preserving rematch preview purely from RAM analysis data.
    public static func rematch(
        tracks: [RematchTrack],
        thresholds: ClassificationThresholds = .v7
    ) -> RematchPreview {
        let startTime = CFAbsoluteTimeGetCurrent()
        let n = tracks.count
        let originalOrder = tracks.map(\.id)

        guard n >= 2 else {
            let elapsed = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
            let singleGroup = n == 1 ? [
                RematchGroupSummary(
                    groupIndex: 0,
                    intensityLevel: tracks[0].intensityLevel,
                    trackCount: 1,
                    beforeAvgScore: 0,
                    afterAvgScore: 0,
                    beforeWeakCount: 0,
                    afterWeakCount: 0
                )
            ] : []
            return RematchPreview(
                originalOrder: originalOrder,
                proposedOrder: originalOrder,
                beforeAvgScore: 0,
                afterAvgScore: 0,
                beforeWeakCount: 0,
                afterWeakCount: 0,
                groupSummaries: singleGroup,
                beforePairScores: [],
                afterPairScores: [],
                elapsedMs: elapsed,
                hasChanges: false
            )
        }

        // 1. Precompute per-track outro & intro profiles once in O(N).
        let profiles = tracks.map { buildProfile(for: $0, thresholds: thresholds) }

        // 2. Partition into contiguous intensity runs.
        var groups: [(level: Int, indices: [Int])] = []
        for idx in 0..<n {
            let level = tracks[idx].intensityLevel
            if let last = groups.last, last.level == level {
                groups[groups.count - 1].indices.append(idx)
            } else {
                groups.append((level: level, indices: [idx]))
            }
        }

        // 3. Lazily cache only needed directed pair scores (within each group + adjacent bridges).
        var pairCache = [Int: TransitionCompatibility]()
        pairCache.reserveCapacity(n * 16)

        func pair(_ i: Int, _ j: Int) -> TransitionCompatibility {
            let key = i * n + j
            if let cached = pairCache[key] { return cached }
            let computed = scorePair(from: profiles[i], to: profiles[j])
            pairCache[key] = computed
            return computed
        }

        func weight(_ i: Int, _ j: Int) -> Double {
            let c = pair(i, j)
            return c.overall - (c.isWeak ? weakTransitionPenalty : 0.0)
        }

        // Evaluate original order.
        let beforePairs = (0..<(n - 1)).map { pair($0, $0 + 1) }
        let beforeObj = (0..<(n - 1)).reduce(0.0) { $0 + weight($1, $1 + 1) }

        // 4. Solve optimal internal paths per group (keyed by start & end local index).
        struct GroupPathTable {
            var indices: [Int]
            /// best[s][e] = (internalObjective, globalTrackIndicesPath)
            var best: [[(score: Double, path: [Int])?]]
        }

        let tables: [GroupPathTable] = groups.map { group in
            let idxs = group.indices
            let k = idxs.count
            if k == 1 {
                return GroupPathTable(indices: idxs, best: [[(0.0, idxs)]])
            }
            if k <= exactDPLimit {
                let table = solveExactHeldKarp(indices: idxs, weight: weight)
                return GroupPathTable(indices: idxs, best: table)
            } else {
                let table = solveHeuristicLargeGroup(indices: idxs, weight: weight)
                return GroupPathTable(indices: idxs, best: table)
            }
        }

        // 5. Global DP across groups to jointly pick optimal internal paths + bridge pairs.
        let gCount = tables.count
        var dpScore = [[Double]]()
        var dpPrevEnd = [[Int]]()
        var dpStart = [[Int]]()

        for g in 0..<gCount {
            let k = tables[g].indices.count
            dpScore.append([Double](repeating: -Double.greatestFiniteMagnitude, count: k))
            dpPrevEnd.append([Int](repeating: -1, count: k))
            dpStart.append([Int](repeating: -1, count: k))
        }

        // Base case: group 0
        do {
            let k0 = tables[0].indices.count
            for e in 0..<k0 {
                var bestVal = -Double.greatestFiniteMagnitude
                var bestS = -1
                for s in 0..<k0 {
                    guard let entry = tables[0].best[s][e] else { continue }
                    if entry.score > bestVal {
                        bestVal = entry.score
                        bestS = s
                    }
                }
                dpScore[0][e] = bestVal
                dpStart[0][e] = bestS
            }
        }

        // Transitions between adjacent groups
        if gCount > 1 {
            for g in 1..<gCount {
                let prevK = tables[g - 1].indices.count
                let curK = tables[g].indices.count
                // Precompute best incoming bridge for each start s in group g
                var bestBridgeScore = [Double](repeating: -Double.greatestFiniteMagnitude, count: curK)
                var bestBridgePrevEnd = [Int](repeating: -1, count: curK)
                for s in 0..<curK {
                    let sGlobal = tables[g].indices[s]
                    for pe in 0..<prevK {
                        let prevVal = dpScore[g - 1][pe]
                        guard prevVal > -1e100 else { continue }
                        let peGlobal = tables[g - 1].indices[pe]
                        let cand = prevVal + weight(peGlobal, sGlobal)
                        if cand > bestBridgeScore[s] {
                            bestBridgeScore[s] = cand
                            bestBridgePrevEnd[s] = pe
                        }
                    }
                }
                for e in 0..<curK {
                    var bestVal = -Double.greatestFiniteMagnitude
                    var bestS = -1
                    var bestPE = -1
                    for s in 0..<curK {
                        guard bestBridgePrevEnd[s] >= 0, let entry = tables[g].best[s][e] else { continue }
                        let cand = bestBridgeScore[s] + entry.score
                        if cand > bestVal {
                            bestVal = cand
                            bestS = s
                            bestPE = bestBridgePrevEnd[s]
                        }
                    }
                    dpScore[g][e] = bestVal
                    dpStart[g][e] = bestS
                    dpPrevEnd[g][e] = bestPE
                }
            }
        }

        // Backtrack optimal global path.
        var bestFinalEnd = 0
        var bestFinalObj = -Double.greatestFiniteMagnitude
        let lastK = tables[gCount - 1].indices.count
        for e in 0..<lastK {
            if dpScore[gCount - 1][e] > bestFinalObj {
                bestFinalObj = dpScore[gCount - 1][e]
                bestFinalEnd = e
            }
        }

        var proposedIndices = [Int]()
        proposedIndices.reserveCapacity(n)
        if bestFinalObj > beforeObj + 0.25 {
            var groupPaths = [[Int]](repeating: [], count: gCount)
            var curEnd = bestFinalEnd
            for g in stride(from: gCount - 1, through: 0, by: -1) {
                let s = dpStart[g][curEnd]
                if s >= 0, let entry = tables[g].best[s][curEnd] {
                    groupPaths[g] = entry.path
                } else {
                    groupPaths[g] = tables[g].indices
                }
                if g > 0 {
                    curEnd = dpPrevEnd[g][curEnd]
                    if curEnd < 0 { curEnd = 0 }
                }
            }
            for gp in groupPaths {
                proposedIndices.append(contentsOf: gp)
            }
        } else {
            proposedIndices = Array(0..<n)
        }

        // Safety check: ensure valid permutation
        if proposedIndices.count != n || Set(proposedIndices).count != n {
            proposedIndices = Array(0..<n)
        }

        let proposedOrder = proposedIndices.map { tracks[$0].id }
        let hasChanges = proposedOrder != originalOrder
        let afterPairs = (0..<(n - 1)).map { pair(proposedIndices[$0], proposedIndices[$0 + 1]) }

        let beforeAvg = meanScore(beforePairs)
        let afterAvg = meanScore(afterPairs)
        let beforeWeak = beforePairs.filter(\.isWeak).count
        let afterWeak = afterPairs.filter(\.isWeak).count

        // Per-group summaries (internal transitions within each group; for 1-track groups, 0 internal transitions).
        var groupSummaries: [RematchGroupSummary] = []
        var offset = 0
        for (gIdx, group) in groups.enumerated() {
            let count = group.indices.count
            let internalBefore: [TransitionCompatibility]
            let internalAfter: [TransitionCompatibility]
            if count >= 2 {
                internalBefore = Array(beforePairs[offset..<(offset + count - 1)])
                internalAfter = Array(afterPairs[offset..<(offset + count - 1)])
            } else {
                internalBefore = []
                internalAfter = []
            }
            groupSummaries.append(
                RematchGroupSummary(
                    groupIndex: gIdx,
                    intensityLevel: group.level,
                    trackCount: count,
                    beforeAvgScore: meanScore(internalBefore),
                    afterAvgScore: meanScore(internalAfter),
                    beforeWeakCount: internalBefore.filter(\.isWeak).count,
                    afterWeakCount: internalAfter.filter(\.isWeak).count
                )
            )
            offset += count
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        return RematchPreview(
            originalOrder: originalOrder,
            proposedOrder: proposedOrder,
            beforeAvgScore: beforeAvg,
            afterAvgScore: afterAvg,
            beforeWeakCount: beforeWeak,
            afterWeakCount: afterWeak,
            groupSummaries: groupSummaries,
            beforePairScores: beforePairs,
            afterPairScores: afterPairs,
            elapsedMs: elapsedMs,
            hasChanges: hasChanges
        )
    }

    // MARK: - Track Profile Extraction (O(N) pure RAM)

    private struct TrackProfile {
        var id: UUID
        var hasAnalysis: Bool
        var bpm: Double
        var hasCleanLoop: Bool
        var loopCleanScore: Double
        // Outro (Track A)
        var outroVocal: Double
        var outroMelodic: Double
        var outroLowDB: Double
        var outroMidDB: Double
        var outroHighDB: Double
        var outroBodyDB: Double
        var outroChroma: [Double]?
        var outroKey: String
        // Intro (Track B)
        var introImmediateVocal: Double
        var introImmediateMelodic: Double
        var introCleanBeats: Int
        var introLowDB: Double
        var introMidDB: Double
        var introHighDB: Double
        var introBodyDB: Double
        var introChroma: [Double]?
        var introKey: String
    }

    private static func buildProfile(
        for track: RematchTrack,
        thresholds: ClassificationThresholds
    ) -> TrackProfile {
        guard let analysis = track.analysis, !analysis.measurements.isEmpty else {
            return TrackProfile(
                id: track.id,
                hasAnalysis: false,
                bpm: 0,
                hasCleanLoop: false,
                loopCleanScore: 0.5,
                outroVocal: 0,
                outroMelodic: 0,
                outroLowDB: -20,
                outroMidDB: -20,
                outroHighDB: -25,
                outroBodyDB: -20,
                outroChroma: nil,
                outroKey: "?",
                introImmediateVocal: 0,
                introImmediateMelodic: 0,
                introCleanBeats: 8,
                introLowDB: -20,
                introMidDB: -20,
                introHighDB: -25,
                introBodyDB: -20,
                introChroma: nil,
                introKey: "?"
            )
        }

        let grid = analysis.grid
        let measurements = analysis.measurements
        let soundScores = analysis.soundScores
        let bars = track.portrait?.bars ?? []
        let classified = analysis.classified(thresholds)
        let byBeat = Dictionary(uniqueKeysWithValues: measurements.map { ($0.index, $0) })
        let classifiedByBeat = Dictionary(uniqueKeysWithValues: classified.map { ($0.index, $0) })
        let maxBeat = measurements.last?.index ?? 0

        // --- Outro (Track A) ---
        let loopPick = LoopDetector.pick(
            beats: classified,
            downbeatMod4: grid.downbeatMod4,
            phraseOffset: grid.phraseOffset,
            allowedLengths: [16, 8],
            bars: bars
        )

        let hasCleanLoop = loopPick?.clean == true && loopPick?.sparseFallback != true
        let loopCleanScore: Double
        let outroStartBeat: Int
        let outroEndBeat: Int

        if let pick = loopPick, pick.clean, !pick.sparseFallback {
            loopCleanScore = pick.lengthBeats >= 16 ? 1.0 : 0.88
            outroStartBeat = pick.startBeat
            outroEndBeat = pick.startBeat + pick.lengthBeats
        } else if let pick = loopPick, !pick.sparseFallback {
            loopCleanScore = 0.60
            outroStartBeat = pick.startBeat
            outroEndBeat = pick.startBeat + pick.lengthBeats
        } else {
            loopCleanScore = 0.35
            // Last active ~32 beats before trailing silence
            let activeEnd = lastActiveBeat(measurements: measurements) ?? maxBeat
            outroStartBeat = max(0, activeEnd - 32)
            outroEndBeat = activeEnd + 1
        }

        let outroRange = outroStartBeat..<max(outroStartBeat + 1, outroEndBeat)
        let outroBands = bandAverages(in: outroRange, byBeat: byBeat)
        let outroPresence = vocalAndMelodic(
            in: outroRange,
            soundScores: soundScores,
            classifiedByBeat: classifiedByBeat,
            bars: bars
        )
        let outroChromaInfo = regionChromaAndKey(
            startBeat: outroStartBeat,
            endBeat: outroEndBeat,
            bars: bars,
            fallbackKey: track.portrait?.keyName ?? "?"
        )

        // --- Intro (Track B) ---
        let entryBeat = firstActiveBeat(measurements: measurements) ?? 0
        let introNearEnd = min(maxBeat + 1, entryBeat + 8)
        let introFullEnd = min(maxBeat + 1, entryBeat + 16)
        let introNearRange = entryBeat..<max(entryBeat + 1, introNearEnd)
        let introFullRange = entryBeat..<max(entryBeat + 1, introFullEnd)

        let introBands = bandAverages(in: introFullRange, byBeat: byBeat)
        let introNearPresence = vocalAndMelodic(
            in: introNearRange,
            soundScores: soundScores,
            classifiedByBeat: classifiedByBeat,
            bars: bars
        )

        // Count clean rhythmic beats from entry before vocal/melodic presence arrives
        var cleanBeats = 0
        for b in entryBeat..<min(maxBeat + 1, entryBeat + 32) {
            let ss = soundScores[b]
            let v = ss?.vocal ?? 0
            let m = ss?.melodic ?? 0
            let tonal = (classifiedByBeat[b]?.tonal == true) ? 1.0 : 0.0
            if v >= 0.30 || m >= 0.45 || (soundScores.isEmpty && tonal > 0.5) {
                break
            }
            cleanBeats += 1
        }

        let introChromaInfo = regionChromaAndKey(
            startBeat: entryBeat,
            endBeat: introFullEnd,
            bars: bars,
            fallbackKey: track.portrait?.keyName ?? "?"
        )

        return TrackProfile(
            id: track.id,
            hasAnalysis: true,
            bpm: grid.bpm,
            hasCleanLoop: hasCleanLoop,
            loopCleanScore: loopCleanScore,
            outroVocal: outroPresence.vocal,
            outroMelodic: outroPresence.melodic,
            outroLowDB: outroBands.low,
            outroMidDB: outroBands.mid,
            outroHighDB: outroBands.high,
            outroBodyDB: outroBands.body,
            outroChroma: outroChromaInfo.chroma,
            outroKey: outroChromaInfo.key,
            introImmediateVocal: introNearPresence.vocal,
            introImmediateMelodic: introNearPresence.melodic,
            introCleanBeats: cleanBeats,
            introLowDB: introBands.low,
            introMidDB: introBands.mid,
            introHighDB: introBands.high,
            introBodyDB: introBands.body,
            introChroma: introChromaInfo.chroma,
            introKey: introChromaInfo.key
        )
    }

    private static func firstActiveBeat(measurements: [BeatMeasurement]) -> Int? {
        let bodies = measurements.map { max($0.low20to150, $0.percussive200to4000, $0.melodic300to4000) }
        guard !bodies.isEmpty else { return nil }
        let peak = Math.percentile(bodies, 90)
        let floor = peak - 24.0
        for (i, b) in bodies.enumerated() where b >= floor {
            return measurements[i].index
        }
        return measurements.first?.index
    }

    private static func lastActiveBeat(measurements: [BeatMeasurement]) -> Int? {
        let bodies = measurements.map { max($0.low20to150, $0.percussive200to4000, $0.melodic300to4000) }
        guard !bodies.isEmpty else { return nil }
        let peak = Math.percentile(bodies, 90)
        let floor = peak - 24.0
        for i in stride(from: bodies.count - 1, through: 0, by: -1) where bodies[i] >= floor {
            return measurements[i].index
        }
        return measurements.last?.index
    }

    private static func bandAverages(
        in range: Range<Int>,
        byBeat: [Int: BeatMeasurement]
    ) -> (low: Double, mid: Double, high: Double, body: Double) {
        var lowSum = 0.0
        var midSum = 0.0
        var highSum = 0.0
        var bodySum = 0.0
        var count = 0
        for b in range {
            guard let m = byBeat[b] else { continue }
            let mid = max(m.harmonic200to1500, m.percussive200to1500)
            let high = max(m.harmonic1500to4000, m.harmonic4000to12000)
            let body = max(m.low20to150, m.percussive200to4000, m.melodic300to4000)
            lowSum += m.low20to150
            midSum += mid
            highSum += high
            bodySum += body
            count += 1
        }
        guard count > 0 else { return (-20, -20, -25, -20) }
        let inv = 1.0 / Double(count)
        return (lowSum * inv, midSum * inv, highSum * inv, bodySum * inv)
    }

    private static func vocalAndMelodic(
        in range: Range<Int>,
        soundScores: [Int: BeatSoundScore],
        classifiedByBeat: [Int: ClassifiedBeat],
        bars: [BarPortrait]
    ) -> (vocal: Double, melodic: Double) {
        var vocalValues: [Double] = []
        var melodicValues: [Double] = []
        var tonalCount = 0
        var beatCount = 0

        for b in range {
            if let ss = soundScores[b] {
                vocalValues.append(ss.vocal)
                melodicValues.append(ss.melodic)
            }
            if let cb = classifiedByBeat[b] {
                beatCount += 1
                if cb.tonal { tonalCount += 1 }
            }
        }

        let vocal: Double
        let melodic: Double
        if !vocalValues.isEmpty {
            let vMean = vocalValues.reduce(0, +) / Double(vocalValues.count)
            let vMax = vocalValues.max() ?? 0
            vocal = 0.55 * vMean + 0.45 * vMax

            let mMean = melodicValues.reduce(0, +) / Double(melodicValues.count)
            let mMax = melodicValues.max() ?? 0
            let tonalFrac = beatCount > 0 ? Double(tonalCount) / Double(beatCount) : 0
            melodic = min(1.0, 0.50 * mMean + 0.25 * mMax + 0.25 * tonalFrac)
        } else {
            // Fallback to BarPortrait vocal/melodic scores if per-beat SoundAnalysis is absent
            let overlapping = bars.filter { $0.startBeat + 4 > range.lowerBound && $0.startBeat < range.upperBound }
            if !overlapping.isEmpty {
                let vMean = overlapping.map(\.vocal).reduce(0, +) / Double(overlapping.count)
                let mMean = overlapping.map(\.melodicScore).reduce(0, +) / Double(overlapping.count)
                let tonalFrac = beatCount > 0 ? Double(tonalCount) / Double(beatCount) : 0
                vocal = vMean
                melodic = max(mMean, tonalFrac * 0.85)
            } else {
                let tonalFrac = beatCount > 0 ? Double(tonalCount) / Double(beatCount) : 0
                vocal = 0
                melodic = tonalFrac * 0.85
            }
        }

        return (min(1.0, max(0.0, vocal)), min(1.0, max(0.0, melodic)))
    }

    private static func regionChromaAndKey(
        startBeat: Int,
        endBeat: Int,
        bars: [BarPortrait],
        fallbackKey: String
    ) -> (chroma: [Double]?, key: String) {
        guard !bars.isEmpty else { return (nil, fallbackKey) }
        let selected = bars.filter { $0.startBeat + 4 > startBeat && $0.startBeat < endBeat }
        let source = selected.isEmpty ? bars : selected
        var sum = [Double](repeating: 0, count: 12)
        for bar in source where bar.chroma.count == 12 {
            for i in 0..<12 { sum[i] += max(0, bar.chroma[i]) }
        }
        let norm = sqrt(sum.reduce(0) { $0 + $1 * $1 })
        guard norm > 1e-12 else { return (nil, fallbackKey) }
        let unit = sum.map { $0 / norm }
        let est = KeyEstimate.estimate(unit)
        return (unit, est.name)
    }

    // MARK: - Directed Pairwise Scoring S(A -> B)

    private static func scorePair(from a: TrackProfile, to b: TrackProfile) -> TransitionCompatibility {
        guard a.hasAnalysis, b.hasAnalysis, a.bpm > 1, b.bpm > 1 else {
            return TransitionCompatibility(
                fromID: a.id,
                toID: b.id,
                overall: 50,
                tempoScore: 50,
                harmonyScore: 50,
                clashScore: 50,
                energyScore: 50,
                bpmStretchPercent: 0,
                isWeak: false
            )
        }

        // 1. Tempo compatibility (octave-folded)
        let candidates: [(bpm: Double, folded: Bool)] = [
            (b.bpm, false),
            (b.bpm * 2.0, true),
            (b.bpm * 0.5, true),
        ]
        var bestPct = Double.greatestFiniteMagnitude
        var usedFold = false
        for c in candidates where c.bpm > 1 {
            let ratio = max(a.bpm, c.bpm) / min(a.bpm, c.bpm)
            let pct = (ratio - 1.0) * 100.0
            let adjusted = pct + (c.folded ? 1.0 : 0.0)
            if adjusted < bestPct + (usedFold ? 1.0 : 0.0) {
                bestPct = pct
                usedFold = c.folded
            }
        }
        var tempoScore = tempoCompatibilityScore(percentDiff: bestPct)
        if usedFold { tempoScore = max(0, tempoScore - 4.0) }
        let severeStretch = bestPct > 12.0

        // 2. Harmony compatibility (Camelot/fifths + transition-zone chroma)
        var harmonyScore: Double
        if let ca = a.outroChroma, let cb = b.introChroma {
            let cosine = cosineSimilarity(ca, cb)
            let chromaPts = Math.clamp(cosine * 100.0, 0, 100)
            if let keyPts = keyCompatibilityScore(a.outroKey, b.introKey) {
                harmonyScore = 0.55 * keyPts + 0.45 * chromaPts
            } else {
                harmonyScore = chromaPts
            }
        } else if let keyPts = keyCompatibilityScore(a.outroKey, b.introKey) {
            harmonyScore = keyPts
        } else {
            // Portrait/chroma not computed yet: neutral baseline, higher when A has a clean rhythmic outro
            harmonyScore = a.hasCleanLoop ? 76.0 : 66.0
        }
        // Pure rhythmic outro transitions cleanly into any key
        if a.hasCleanLoop && a.outroMelodic < 0.28 && a.outroVocal < 0.15 {
            harmonyScore = max(harmonyScore, 78.0)
        }

        // 3. Clash / loop cleanliness
        let vocalOverlap = min(a.outroVocal, b.introImmediateVocal)
        let melodicOverlap = min(a.outroMelodic, b.introImmediateMelodic)
        // Compatible keys soften melodic overlap slightly
        let melodicMitigation = harmonyScore >= 82.0 ? 0.65 : (harmonyScore >= 65.0 ? 0.85 : 1.0)
        let cleanIntroBonus = min(12.0, Double(b.introCleanBeats) * 1.2)
        let rawClash = 40.0
            + a.loopCleanScore * 48.0
            + cleanIntroBonus
            - vocalOverlap * 62.0
            - melodicOverlap * 36.0 * melodicMitigation
        let clashScore = Math.clamp(rawClash, 0, 100)
        let severeClash = vocalOverlap > 0.35 || (!a.hasCleanLoop && melodicOverlap > 0.55 && harmonyScore < 55.0)

        // 4. Energy / spectral continuity
        let bassDiff = abs(a.outroLowDB - b.introLowDB)
        let bodyDiff = abs(a.outroBodyDB - b.introBodyDB)
        let tiltA = a.outroHighDB - a.outroMidDB
        let tiltB = b.introHighDB - b.introMidDB
        let tiltDiff = abs(tiltA - tiltB)

        let bassCont = dbContinuityScore(diffDB: bassDiff, ideal: 2.5, softLimit: 18.0)
        let bodyCont = dbContinuityScore(diffDB: bodyDiff, ideal: 2.5, softLimit: 18.0)
        let tiltCont = dbContinuityScore(diffDB: tiltDiff, ideal: 3.0, softLimit: 20.0)
        let energyScore = 0.45 * bassCont + 0.35 * bodyCont + 0.20 * tiltCont

        let overall = Math.clamp(
            0.34 * tempoScore + 0.24 * harmonyScore + 0.24 * clashScore + 0.18 * energyScore,
            0,
            100
        )
        let isWeak = overall < weakScoreThreshold || severeStretch || severeClash

        return TransitionCompatibility(
            fromID: a.id,
            toID: b.id,
            overall: overall,
            tempoScore: tempoScore,
            harmonyScore: harmonyScore,
            clashScore: clashScore,
            energyScore: energyScore,
            bpmStretchPercent: bestPct,
            isWeak: isWeak
        )
    }

    private static func tempoCompatibilityScore(percentDiff p: Double) -> Double {
        if p <= 0 { return 100 }
        if p <= 2.0 { return 100.0 - (p / 2.0) * 5.0 }
        if p <= 5.0 { return 95.0 - ((p - 2.0) / 3.0) * 13.0 }
        if p <= 8.0 { return 82.0 - ((p - 5.0) / 3.0) * 18.0 }
        if p <= 12.0 { return 64.0 - ((p - 8.0) / 4.0) * 26.0 }
        if p <= 18.0 { return 38.0 - ((p - 12.0) / 6.0) * 26.0 }
        return max(0.0, 12.0 - (p - 18.0) * 1.2)
    }

    private static func dbContinuityScore(diffDB: Double, ideal: Double, softLimit: Double) -> Double {
        if diffDB <= ideal { return 100.0 }
        let t = min(1.0, (diffDB - ideal) / max(1.0, softLimit - ideal))
        return 100.0 * (1.0 - 0.90 * t)
    }

    private static func cosineSimilarity(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot = 0.0
        var na = 0.0
        var nb = 0.0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = sqrt(na * nb)
        return denom > 1e-12 ? Math.clamp(dot / denom, 0, 1) : 0
    }

    private static func parseKey(_ name: String) -> (tonic: Int, minor: Bool)? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "?" else { return nil }
        let minor = trimmed.hasSuffix("m")
        let root = minor ? String(trimmed.dropLast()) : trimmed
        guard let tonic = KeyEstimate.names.firstIndex(of: root) else { return nil }
        return (tonic, minor)
    }

    private static func keyCompatibilityScore(_ left: String, _ right: String) -> Double? {
        guard let a = parseKey(left), let b = parseKey(right) else { return nil }
        if a.tonic == b.tonic && a.minor == b.minor { return 100 }
        // Relative major / minor (Camelot same number, A <-> B)
        if a.minor != b.minor {
            let major = a.minor ? b.tonic : a.tonic
            let minor = a.minor ? a.tonic : b.tonic
            if (minor - major + 12) % 12 == 9 { return 96 }
        }
        // Parallel major / minor
        if a.tonic == b.tonic { return 78 }
        // Circle of fifths distance on relative major tonic (true Camelot wheel distance)
        let camA = a.minor ? (a.tonic + 3) % 12 : a.tonic
        let camB = b.minor ? (b.tonic + 3) % 12 : b.tonic
        let dist = KeyEstimate.fifthsDistance(camA, camB)
        switch dist {
        case 0: return 96
        case 1: return a.minor == b.minor ? 88 : 76
        case 2: return a.minor == b.minor ? 58 : 50
        case 3: return 38
        case 4: return 26
        default: return 18
        }
    }

    // MARK: - Exact Held-Karp All-Endpoints Solver (k <= 13)

    private static func solveExactHeldKarp(
        indices: [Int],
        weight: (Int, Int) -> Double
    ) -> [[(score: Double, path: [Int])?]] {
        let k = indices.count
        // Precompute local k x k weight matrix
        var w = [[Double]](repeating: [Double](repeating: 0, count: k), count: k)
        for i in 0..<k {
            for j in 0..<k where i != j {
                w[i][j] = weight(indices[i], indices[j])
            }
        }

        var result = [[(score: Double, path: [Int])?]](
            repeating: [(score: Double, path: [Int])?](repeating: nil, count: k),
            count: k
        )

        let m = k - 1
        let maskCount = 1 << m
        let negInf = -1e150

        // Run Held-Karp once per fixed start node s; remaining m nodes are mapped to 0..<m.
        var dp = [Double](repeating: negInf, count: maskCount * m)
        var parent = [Int8](repeating: -1, count: maskCount * m)

        for s in 0..<k {
            var others = [Int]()
            others.reserveCapacity(m)
            for node in 0..<k where node != s { others.append(node) }

            // Reset DP table
            for idx in 0..<dp.count {
                dp[idx] = negInf
                parent[idx] = -1
            }

            // Initialize single-step paths s -> others[i]
            for i in 0..<m {
                let mask = 1 << i
                dp[mask * m + i] = w[s][others[i]]
            }

            let fullMask = maskCount - 1
            for mask in 1..<fullMask {
                let base = mask * m
                var rem = mask
                while rem != 0 {
                    let i = rem.trailingZeroBitCount
                    rem &= rem - 1
                    let cur = dp[base + i]
                    guard cur > negInf * 0.5 else { continue }
                    let fromNode = others[i]
                    var avail = fullMask ^ mask
                    while avail != 0 {
                        let j = avail.trailingZeroBitCount
                        avail &= avail - 1
                        let nextMask = mask | (1 << j)
                        let nextIdx = nextMask * m + j
                        let cand = cur + w[fromNode][others[j]]
                        if cand > dp[nextIdx] {
                            dp[nextIdx] = cand
                            parent[nextIdx] = Int8(i)
                        }
                    }
                }
            }

            // Reconstruct best path for every end node e != s
            let fullBase = fullMask * m
            for endLocal in 0..<m {
                let score = dp[fullBase + endLocal]
                guard score > negInf * 0.5 else { continue }
                let eNode = others[endLocal]
                var rev = [Int]()
                rev.reserveCapacity(k)
                var curMask = fullMask
                var cur = endLocal
                while cur >= 0 {
                    rev.append(indices[others[cur]])
                    let prev = Int(parent[curMask * m + cur])
                    curMask ^= (1 << cur)
                    cur = prev
                }
                rev.append(indices[s])
                rev.reverse()
                result[s][eNode] = (score, rev)
            }
        }

        return result
    }

    // MARK: - Heuristic Multi-Start + 2-opt + Or-opt Solver (k > 13)

    private static func solveHeuristicLargeGroup(
        indices: [Int],
        weight: (Int, Int) -> Double
    ) -> [[(score: Double, path: [Int])?]] {
        let k = indices.count
        var w = [[Double]](repeating: [Double](repeating: 0, count: k), count: k)
        for i in 0..<k {
            for j in 0..<k where i != j {
                w[i][j] = weight(indices[i], indices[j])
            }
        }

        func pathScore(_ order: [Int]) -> Double {
            var total = 0.0
            for i in 0..<(order.count - 1) {
                total += w[order[i]][order[i + 1]]
            }
            return total
        }

        func improve(_ initial: [Int]) -> [Int] {
            var order = initial
            var improved = true
            var passes = 0
            while improved && passes < 40 {
                improved = false
                passes += 1
                // Directed 2-opt (reversing segment i...j, recomputing directed cost)
                var currentScore = pathScore(order)
                for i in 0..<(k - 1) {
                    for j in (i + 1)..<k {
                        var candidate = order
                        candidate[i...j].reverse()
                        let sc = pathScore(candidate)
                        if sc > currentScore + 1e-6 {
                            order = candidate
                            currentScore = sc
                            improved = true
                        }
                    }
                }
                // Or-opt: relocate segments of length 1, 2, or 3
                for segLen in 1...min(3, k - 1) {
                    for i in 0...(k - segLen) {
                        let seg = Array(order[i..<(i + segLen)])
                        var remainder = order
                        remainder.removeSubrange(i..<(i + segLen))
                        for ins in 0...remainder.count where ins != i {
                            var candidate = remainder
                            candidate.insert(contentsOf: seg, at: ins)
                            let sc = pathScore(candidate)
                            if sc > currentScore + 1e-6 {
                                order = candidate
                                currentScore = sc
                                improved = true
                                break
                            }
                        }
                        if improved { break }
                    }
                    if improved { break }
                }
            }
            return order
        }

        var result = [[(score: Double, path: [Int])?]](
            repeating: [(score: Double, path: [Int])?](repeating: nil, count: k),
            count: k
        )

        func record(_ order: [Int]) {
            let s = order[0]
            let e = order[order.count - 1]
            let sc = pathScore(order)
            if let existing = result[s][e], existing.score >= sc { return }
            result[s][e] = (sc, order.map { indices[$0] })
        }

        // Seed with original order and multi-start greedy from every vertex
        record(Array(0..<k))
        record(improve(Array(0..<k)))

        for start in 0..<k {
            var used = [Bool](repeating: false, count: k)
            var order = [start]
            order.reserveCapacity(k)
            used[start] = true
            var cur = start
            for _ in 1..<k {
                var bestNext = -1
                var bestW = -Double.greatestFiniteMagnitude
                for cand in 0..<k where !used[cand] {
                    if w[cur][cand] > bestW {
                        bestW = w[cur][cand]
                        bestNext = cand
                    }
                }
                order.append(bestNext)
                used[bestNext] = true
                cur = bestNext
            }
            record(order)
            record(improve(order))
        }

        return result
    }

    private static func meanScore(_ pairs: [TransitionCompatibility]) -> Double {
        guard !pairs.isEmpty else { return 0 }
        return pairs.reduce(0.0) { $0 + $1.overall } / Double(pairs.count)
    }
}
