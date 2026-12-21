import Foundation

public enum TransitionPlanner {
    public static func plan(
        outgoing: [ClassifiedBeat],
        incoming: [ClassifiedBeat],
        outgoingGrid: BeatGrid,
        incomingGrid: BeatGrid,
        parameters: TransitionParameters,
        outgoingBars: [BarPortrait] = [],
        outgoingMeasurements: [BeatMeasurement] = [],
        incomingMeasurements: [BeatMeasurement] = [],
        outgoingSoundScores: [Int: BeatSoundScore] = [:],
        incomingSoundScores: [Int: BeatSoundScore] = [:],
        outgoingFrames: Int? = nil
    ) -> TransitionPlan {
        var warnings: [String] = []
        let outgoingBeats = unique(outgoing)
        let incomingBeats = unique(incoming)
        if outgoingGrid.sampleRate != incomingGrid.sampleRate {
            return refused(
                "These two songs are not the same sample rate (\(formatRate(outgoingGrid.sampleRate)) and \(formatRate(incomingGrid.sampleRate))). Phadio does not resample."
            )
        }
        let initialLoop = chooseLoop(
            outgoingBeats,
            grid: outgoingGrid,
            parameters: parameters,
            bars: outgoingBars,
            measurements: outgoingMeasurements,
            soundScores: outgoingSoundScores,
            outgoingFrames: outgoingFrames,
            warnings: &warnings
        )
        guard let initialLoop else {
            return refused(
                "No rhythmic segment found in the outgoing song. Set a loop start manually to override."
            )
        }
        let entry = max(0, parameters.bEntryBeat)
        let userLoopOverride = parameters.loopDisabled != nil
            || parameters.loopStartBeat != nil
            || parameters.loopBars != nil
            || parameters.loopLengthBeats != nil
        let tempoStretch = octaveFoldedStretch(periodA: outgoingGrid.period, periodB: incomingGrid.period)
        let bAtmosphericIntro = isBeatlessAtmosphericIntro(incomingMeasurements: incomingMeasurements, entry: entry)
        let autoLoopDisabled = !userLoopOverride && initialLoop.sparseFallback && (tempoStretch > 0.08 || bAtmosphericIntro)

        let loop: LoopPick
        if autoLoopDisabled {
            loop = chooseStraightHandoffAnchor(
                outgoingBeats,
                grid: outgoingGrid,
                outgoingFrames: outgoingFrames,
                fallback: initialLoop
            )
        } else {
            loop = initialLoop
        }

        if !loop.onPreferredPhrase && !loop.sparseFallback && parameters.loopStartBeat == nil && !autoLoopDisabled {
            warnings.append("The loop is on a bar, but not on the phrase downbeat the grid preferred.")
        }

        let rampBeats: Int
        if autoLoopDisabled {
            let bars = parameters.rampBars == 8 ? 3 : min(parameters.rampBars, 3)
            rampBeats = max(4, bars * 4)
        } else {
            rampBeats = max(4, autoRampBars(parameters: parameters, periodA: outgoingGrid.period, periodB: incomingGrid.period) * 4)
        }

        let cut: (start: Int, end: Int, melodyStartsImmediately: Bool)
        if let finish = parameters.aCutFinishBeat {
            let end = max(entry + 1, finish)
            cut = (end - 1, end, false)
            let first = firstTonal(incomingBeats, atOrAfter: entry)
            if let first, end > first {
                warnings.append("A's melodic cut finishes after B's first melodic beat (\(first)). The two melodies can overlap.")
            }
        } else if autoLoopDisabled {
            cut = (entry + 15, entry + 16, false)
        } else {
            cut = MelodicCut.window(firstTonalBeat: firstTonal(incomingBeats, atOrAfter: entry))
            if cut.melodyStartsImmediately {
                warnings.append("B's melody is already present on the entry beat, so A's mids are cut immediately. Check this transition by ear.")
            }
        }

        let swap: (beat: Int, compromised: Bool)
        if autoLoopDisabled && parameters.bassSwapBeat == nil {
            let down = positiveMod(incomingGrid.downbeatMod4, 4)
            var beat = entry + 8
            let rem = positiveMod(beat - down, 4)
            if rem != 0 { beat += 4 - rem }
            swap = (beat, false)
        } else {
            swap = chooseSwap(
                incoming: incomingBeats,
                outgoingLoop: outgoingBeats,
                loop: loop,
                rampBeats: rampBeats,
                entry: entry,
                cutEnd: cut.end,
                downbeat: incomingGrid.downbeatMod4,
                parameters: parameters,
                warnings: &warnings
            )
        }

        var phraseCutoffBeat: Int? = nil
        if parameters.aCutFinishBeat == nil && !autoLoopDisabled {
            if let detected = PhraseCutoff.detect(
                outgoing: outgoingBeats,
                outgoingMeasurements: outgoingMeasurements,
                outgoingSoundScores: outgoingSoundScores,
                outgoingGrid: outgoingGrid,
                outgoingFrames: outgoingFrames,
                loop: loop,
                rampBeats: rampBeats,
                entryBeat: entry,
                downbeatMod4: incomingGrid.downbeatMod4,
                plannedSwapBeat: swap.beat
            ) {
                phraseCutoffBeat = max(swap.beat, detected.cutoffBeat)
            }
        }
        if parameters.lowHz >= parameters.highHz {
            warnings.append("The low crossover is not below the high crossover. The render will swap them.")
        }
        let vocalGuard = VocalClashGuard.detect(
            outgoingSoundScores: outgoingSoundScores,
            incomingSoundScores: incomingSoundScores,
            loop: loop,
            entryBeat: entry,
            cutEndBeat: cut.end,
            swapBeat: swap.beat,
            phraseCutoffBeat: phraseCutoffBeat,
            manualCutActive: parameters.aCutFinishBeat != nil
        )
        if vocalGuard != nil, let pc = phraseCutoffBeat, (pc - entry) > 24 {
            phraseCutoffBeat = nil
        }
        let melodicClashCut = autoLoopDisabled ? false : MelodicClashCut.detect(
            outgoing: outgoingBeats,
            incoming: incomingBeats,
            outgoingMeasurements: outgoingMeasurements,
            incomingMeasurements: incomingMeasurements,
            outgoingSoundScores: outgoingSoundScores,
            incomingSoundScores: incomingSoundScores,
            loop: loop,
            entryBeat: entry,
            vocalGuard: vocalGuard,
            manualCutActive: parameters.aCutFinishBeat != nil
        )
        if melodicClashCut {
            phraseCutoffBeat = nil
        }
        let aLoopTonal = outgoingBeats.contains {
            $0.index >= loop.startBeat && $0.index < loop.startBeat + loop.lengthBeats && $0.tonal
        }
        let bEntryTonal = cut.melodyStartsImmediately || incomingBeats.contains {
            $0.index >= entry && $0.index < entry + 4 && $0.tonal
        }
        let autoStaggeredEQExit: Bool
        if parameters.staggeredEQExit == nil {
            autoStaggeredEQExit = autoLoopDisabled || melodicClashCut || (aLoopTonal && bEntryTonal)
        } else {
            autoStaggeredEQExit = false
        }
        if parameters.lowHz >= outgoingGrid.sampleRate * 0.45 {
            return refused("The bass crossover is too close to the Nyquist frequency.")
        }
        return TransitionPlan(
            loop: loop,
            rampBeats: rampBeats,
            entryBeat: entry,
            cutStartBeat: cut.start,
            cutEndBeat: cut.end,
            swapBeat: swap.beat,
            swapCompromised: swap.compromised,
            phraseCutoffBeat: phraseCutoffBeat,
            vocalGuard: vocalGuard,
            melodicClashCut: melodicClashCut,
            autoLoopDisabled: autoLoopDisabled,
            autoStaggeredEQExit: autoStaggeredEQExit,
            warnings: warnings,
            refused: false,
            refusal: nil
        )
    }

    public static func timeline(
        plan: TransitionPlan,
        outgoingGrid: BeatGrid,
        incomingGrid: BeatGrid,
        outgoingFrames: Int,
        incomingFrames: Int,
        parameters: TransitionParameters
    ) -> TransitionTimeline? {
        guard let loop = plan.loop, !plan.refused else { return nil }
        guard let geometry = try? GeometryBuilder.build(
            sampleRate: outgoingGrid.sampleRate,
            aGrid: outgoingGrid,
            bGrid: incomingGrid,
            aFrames: outgoingFrames,
            bFrames: incomingFrames,
            aStart: 0,
            loopStartBeat: loop.startBeat,
            loopBeats: loop.lengthBeats,
            loopDisabled: plan.effectiveLoopDisabled(for: parameters),
            loopStartTrimMs: parameters.loopStartTrimMs ?? 0,
            loopEndTrimMs: parameters.loopEndTrimMs ?? 0,
            rampBeats: plan.rampBeats,
            entryBeat: plan.entryBeat,
            cutStartBeat: plan.cutStartBeat,
            cutEndBeat: plan.cutEndBeat,
            swapBeat: plan.swapBeat,
            phraseCutoffBeat: plan.phraseCutoffBeat,
            vocalGuard: plan.vocalGuard,
            manualCutActive: parameters.aCutFinishBeat != nil,
            extendCutByOneLoop: (!plan.effectiveLoopDisabled(for: parameters)) && (parameters.loopReverseMode == .forwardThenReverse),
            staggeredEQExit: plan.effectiveStaggeredEQExit(for: parameters),
            bShiftSamples: 0,
            lowHz: parameters.lowHz,
            highHz: parameters.highHz,
            aFaderDB: parameters.aFaderDB,
            bGainDB: parameters.bGainDB,
            ceilingDBTP: parameters.ceilingDBTP
        ) else { return nil }
        let bar = 4 * outgoingGrid.period
        return TransitionTimeline(
            loopDisabled: geometry.loopDisabled,
            loopStart: geometry.tR,
            loopLength: Double(geometry.loopLength) / geometry.sampleRate,
            bEntry: geometry.tB0,
            rampEnd: geometry.tB0,
            cutStart: geometry.tCut0,
            cutEnd: geometry.tCut1,
            swap: geometry.tSwap,
            staggerHighEnd: geometry.tStaggerHighEnd,
            staggerEnd: geometry.tStaggerEnd,
            exactUntil: Double(max(0, geometry.nAExact - geometry.ditherRamp)) / geometry.sampleRate,
            exactBFrom: Double(geometry.outputFrames) / geometry.sampleRate,
            windowStart: max(0, geometry.tR - bar),
            windowEnd: max(max(max(max(geometry.tSwap, geometry.tPhraseCutoff ?? geometry.tSwap), geometry.tBMidRevealEnd ?? geometry.tSwap), geometry.tCut1), geometry.tStaggerEnd ?? geometry.tSwap) + bar
        )
    }

    /// Automatic tempo-ramp length. rampBars == 8 (the default) means automatic: 4 bars
    /// when the octave-folded tempo difference is at most 4 %, 6 bars up to 8 %, else 8.
    /// Any other rampBars value is a manual choice and is used as is. Never below 4 bars,
    /// so the teasers keep their 4-bar runway.
    /// Octave-folded tempo stretch ratio between Track A and Track B (e.g. 0.136 for 13.6%).
    public static func octaveFoldedStretch(periodA: Double, periodB: Double) -> Double {
        guard periodA > 0, periodB > 0 else { return 0 }
        var r = periodA / periodB
        while r > 1.5 { r /= 2 }
        while r < 0.75 { r *= 2 }
        return abs(r - 1)
    }

    /// True when Track B's opening 16 beats from entry are beatless / low-bass atmospheric
    /// (low band weak while melodic/mid content is clearly present).
    public static func isBeatlessAtmosphericIntro(incomingMeasurements: [BeatMeasurement], entry: Int) -> Bool {
        let window = incomingMeasurements.filter { $0.index >= entry && $0.index < entry + 16 }
        guard window.count >= 4 else { return false }
        let meanLow = window.map(\.low20to150).reduce(0, +) / Double(window.count)
        let meanMel = window.map(\.melodic300to4000).reduce(0, +) / Double(window.count)
        return meanLow < 28.0 && meanMel > 36.0
    }

    /// Anchors a straight handoff (Loop = Off) on Track A's last clean downbeat roughly 10-14 s
    /// before the end of Track A so A plays out through its natural tail without running dry.
    private static func chooseStraightHandoffAnchor(
        _ beats: [ClassifiedBeat],
        grid: BeatGrid,
        outgoingFrames: Int?,
        fallback: LoopPick
    ) -> LoopPick {
        guard grid.period > 0, grid.sampleRate > 0 else { return fallback }
        let maxIndex = beats.map(\.index).max() ?? fallback.startBeat
        let duration: Double = {
            if let f = outgoingFrames { return Double(f) / grid.sampleRate }
            return grid.time(maxIndex + 1)
        }()
        let targetSec = max(grid.c0, duration - 12.0)
        let down = positiveMod(grid.downbeatMod4, 4)
        let targetBeat = Int(((targetSec - grid.c0) / grid.period).rounded())
        var bestBeat = targetBeat
        let rem = positiveMod(bestBeat - down, 4)
        if rem != 0 {
            bestBeat -= rem
        }
        let maxAllowedBeat: Int = {
            if let f = outgoingFrames {
                return Int(floor((Double(f) / grid.sampleRate - grid.c0) / grid.period)) - 4
            }
            return maxIndex - 4
        }()
        let minAllowedBeat = max(0, Int(ceil(-grid.c0 / grid.period)))
        // Search downbeats near the 10-14 s tail window first, preferring 12 s before end.
        let candidates = (-8...8).map { bestBeat + $0 * 4 }.filter { $0 >= minAllowedBeat && $0 <= maxAllowedBeat }
        let sorted = candidates.sorted { lhs, rhs in
            let tL = duration - grid.time(lhs)
            let tR = duration - grid.time(rhs)
            let inL = tL >= 10.0 && tL <= 14.0
            let inR = tR >= 10.0 && tR <= 14.0
            if inL != inR { return inL }
            return abs(tL - 12.0) < abs(tR - 12.0)
        }
        for candidate in sorted {
            if var pick = LoopDetector.inspect(
                beats: beats,
                start: candidate,
                length: 4,
                grid: grid,
                outgoingFrames: outgoingFrames
            ) {
                pick.sparseFallback = true
                return pick
            }
        }
        return fallback
    }

    static func autoRampBars(parameters: TransitionParameters, periodA: Double, periodB: Double) -> Int {
        guard parameters.rampBars == 8, periodA > 0, periodB > 0 else { return parameters.rampBars }
        let diff = octaveFoldedStretch(periodA: periodA, periodB: periodB)
        if diff <= 0.04 { return 4 }
        if diff <= 0.08 { return 6 }
        return 8
    }

    private static func chooseLoop(
        _ beats: [ClassifiedBeat],
        grid: BeatGrid,
        parameters: TransitionParameters,
        bars: [BarPortrait],
        measurements: [BeatMeasurement] = [],
        soundScores: [Int: BeatSoundScore] = [:],
        outgoingFrames: Int? = nil,
        warnings: inout [String]
    ) -> LoopPick? {
        let forcedBeats = parameters.loopLengthBeats.map { min(32, max(2, $0)) }
        if let start = parameters.loopStartBeat {
            let length = forcedBeats ?? (max(1, parameters.loopBars ?? 2) * 4)
            if let exact = LoopDetector.inspect(
                beats: beats,
                start: start,
                length: length,
                grid: grid,
                outgoingFrames: outgoingFrames
            ) {
                return exact
            }
            // Clamp out-of-bounds manual loop start into the valid song range so a manual
            // override never forces a refusal.
            if grid.sampleRate > 0, grid.period > 0 {
                let minStart = max(0, Int(ceil(-grid.c0 / grid.period)))
                let maxFrames = outgoingFrames ?? max(64, Math.iround(grid.time((beats.map(\.index).max() ?? 0) + 1) * grid.sampleRate))
                for tryLength in [length, 8, 4, 2] where tryLength >= 2 {
                    let maxStart = Int(floor((Double(maxFrames) / grid.sampleRate - grid.c0) / grid.period)) - tryLength
                    if maxStart >= minStart {
                        let clamped = min(max(start, minStart), maxStart)
                        if let fallback = LoopDetector.inspect(
                            beats: beats,
                            start: clamped,
                            length: tryLength,
                            grid: grid,
                            outgoingFrames: outgoingFrames
                        ) {
                            warnings.append("Manual loop start was clamped to fit inside the outgoing song.")
                            return fallback
                        }
                    }
                }
            }
            return nil
        }
        let minPercent = min(max(parameters.minLoopPositionPercent, 0), 100)
        let beatIndexMax = beats.map(\.index).max() ?? 0
        let duration: Double = {
            if let f = outgoingFrames, grid.sampleRate > 0 { return Double(f) / grid.sampleRate }
            return grid.time(beatIndexMax + 1)
        }()
        func minBeat(forPercent pct: Int) -> Int {
            guard pct > 0, grid.period > 0, duration > 0 else { return Int.min }
            let t = Double(pct) / 100.0 * duration
            return Int(ceil((t - grid.c0) / grid.period))
        }
        // Respect the Earliest threshold first; if nothing fits, relax in 5 % steps so we
        // pick the latest valid window instead of refusing.
        var pct = minPercent
        while true {
            let floorBeat = minBeat(forPercent: pct)
            var stepWarnings: [String] = []
            if let pick = autoLoop(beats, grid: grid, parameters: parameters, bars: bars, measurements: measurements, soundScores: soundScores, outgoingFrames: outgoingFrames, minStartBeat: floorBeat, warnings: &stepWarnings) {
                warnings.append(contentsOf: stepWarnings)
                if pct < minPercent {
                    warnings.append("No usable loop after the Earliest setting (\(minPercent) %) — using the latest valid loop (from \(pct) %).")
                }
                if let forcedBeats {
                    if let exact = LoopDetector.inspect(
                        beats: beats,
                        start: pick.startBeat,
                        length: forcedBeats,
                        grid: grid,
                        outgoingFrames: outgoingFrames
                    ) {
                        return exact
                    }
                    if grid.sampleRate > 0, grid.period > 0 {
                        let minStart = max(0, Int(ceil(-grid.c0 / grid.period)))
                        let maxFrames = outgoingFrames ?? max(64, Math.iround(grid.time((beats.map(\.index).max() ?? 0) + 1) * grid.sampleRate))
                        let maxStart = Int(floor((Double(maxFrames) / grid.sampleRate - grid.c0) / grid.period)) - forcedBeats
                        if maxStart >= minStart {
                            let clamped = min(max(pick.startBeat, minStart), maxStart)
                            if let fallback = LoopDetector.inspect(
                                beats: beats,
                                start: clamped,
                                length: forcedBeats,
                                grid: grid,
                                outgoingFrames: outgoingFrames
                            ) {
                                return fallback
                            }
                        }
                    }
                }
                return pick
            }
            if pct <= 0 { return nil }
            pct = max(0, pct - 5)
        }
    }

    private static func autoLoop(
        _ allBeats: [ClassifiedBeat],
        grid: BeatGrid,
        parameters: TransitionParameters,
        bars: [BarPortrait],
        measurements: [BeatMeasurement],
        soundScores: [Int: BeatSoundScore],
        outgoingFrames: Int?,
        minStartBeat: Int,
        warnings: inout [String]
    ) -> LoopPick? {
        let beats = minStartBeat == Int.min ? allBeats : allBeats.filter { $0.index >= minStartBeat }
        guard !beats.isEmpty else { return nil }
        let lengths: [Int]
        if let bars = parameters.loopBars {
            lengths = [max(1, bars) * 4]
            if bars == 1 {
                warnings.append("A 1-bar loop is an override. Automatic detection only considers 4 bars, then 2.")
            }
        } else {
            lengths = [16, 8]
        }
        let standard = LoopDetector.pick(
            beats: beats,
            downbeatMod4: grid.downbeatMod4,
            phraseOffset: grid.phraseOffset,
            allowedLengths: lengths,
            bars: bars
        )
        // Prefer a short pure-rhythm pocket (2 bars, or 1 bar when clearly cleaner) over a
        // long melody+rhythm loop, whether or not the 4/2-bar standard pick is clean.
        if parameters.loopBars == nil, !soundScores.isEmpty {
            let cap = standard.map { $0.clean ? $0.meanTonality + 1.0 : $0.meanTonality }
            for from in [RhythmPocket.searchFromFraction, 0.35] {
                if let pocket = RhythmPocket.find(
                    beats: beats,
                    measurements: measurements,
                    soundScores: soundScores,
                    downbeatMod4: grid.downbeatMod4,
                    maxTonality: cap,
                    searchFrom: from
                ) {
                    return pocket
                }
            }
            // Second tier, only when the standard pick carries melody: a 1-2 bar pocket with
            // somewhat more melody allowed (x1.6) but clearly less tonal than that pick.
            if let std = standard, !std.clean,
               let pocket = RhythmPocket.find(
                   beats: beats,
                   measurements: measurements,
                   soundScores: soundScores,
                   downbeatMod4: grid.downbeatMod4,
                   maxTonality: std.meanTonality - 2.0,
                   searchFrom: 0.35,
                   melodicScale: 1.6
               ) {
                return pocket
            }
        }
        if let standard {
            return standard
        }
        if let sparse = LoopDetector.pickSparseFallback(
            beats: beats,
            grid: grid,
            allowedLengths: lengths,
            outgoingFrames: outgoingFrames,
            soundScores: soundScores
        ), sparse.startBeat >= minStartBeat {
            warnings.append("Sparse or irregular beat grid in the outgoing song — using best-effort loop fallback. Check by ear or set a manual loop start.")
            return sparse
        }
        return nil
    }

    private static func chooseSwap(
        incoming: [ClassifiedBeat],
        outgoingLoop: [ClassifiedBeat],
        loop: LoopPick,
        rampBeats: Int,
        entry: Int,
        cutEnd: Int,
        downbeat: Int,
        parameters: TransitionParameters,
        warnings: inout [String]
    ) -> (beat: Int, compromised: Bool) {
        let loopBeats = outgoingLoop.filter { $0.index >= loop.startBeat && $0.index < loop.startBeat + loop.lengthBeats }
        let earliest = cutEnd + 4
        let latest = incoming.map(\.index).max() ?? earliest
        if let forced = parameters.bassSwapBeat {
            let beat = max(entry + 1, forced)
            let residue = positiveMod(beat - positiveMod(downbeat, 4), 4)
            if residue != 0 {
                warnings.append("The bass swap is not on a downbeat of B.")
            }
            if beat < earliest {
                warnings.append("The bass swap is very close to the melodic cut.")
            }
            return (beat, false)
        }
        if let chosen = BassSwap.choose(
            beats: incoming,
            loopBeats: loopBeats,
            entryBeat: entry,
            earliestBeat: earliest,
            downbeatMod4: downbeat,
            latestBeat: latest,
            loopStartBeat: loop.startBeat,
            rampBeats: rampBeats
        ) {
            if chosen.compromised {
                warnings.append("No early bar of B had bass beats aligned with A's loop. The swap uses the best available early bar.")
            }
            return chosen
        }
        warnings.append("B has no downbeat with a bass measurement after the cut. The swap is placed one bar after the cut.")
        var beat = max(entry + 4, earliest)
        let down = positiveMod(downbeat, 4)
        let remainder = positiveMod(beat - down, 4)
        if remainder != 0 { beat += 4 - remainder }
        return (beat, true)
    }

    private static func firstTonal(_ beats: [ClassifiedBeat], atOrAfter: Int) -> Int? {
        beats.filter { $0.index >= atOrAfter && $0.tonal }.map(\.index).min()
    }

    private static func unique(_ beats: [ClassifiedBeat]) -> [ClassifiedBeat] {
        var seen = Set<Int>()
        return beats.filter { seen.insert($0.index).inserted }
    }

    private static func refused(_ message: String) -> TransitionPlan {
        TransitionPlan(
            loop: nil,
            rampBeats: 32,
            entryBeat: 0,
            cutStartBeat: 3,
            cutEndBeat: 4,
            swapBeat: 16,
            swapCompromised: false,
            warnings: [],
            refused: true,
            refusal: message
        )
    }

    private static func formatRate(_ rate: Double) -> String {
        if rate == rate.rounded() { return "\(Int(rate)) Hz" }
        return String(format: "%.1f Hz", rate)
    }

    private static func positiveMod(_ value: Int, _ modulus: Int) -> Int {
        let m = value % modulus
        return m >= 0 ? m : m + modulus
    }
}
