import Foundation

/// Early beat-locked rhythm loop from song B during song A's loop leading into tB0.
///
/// Primary path: selects a strong, clean non-tonal drum-only rhythmic bar (2 bars preferred,
/// else 1 bar, downbeat-aligned) from song B.
/// Fallback path: when B has no clean drum-only bar, extracts a pure-DSP stereo HPSS
/// percussive-only layer (Double-precision STFT + median-filter soft Wiener mask, zero
/// resampling, no AI models) from a 1-2 bar rhythmic groove section in B.
///
/// The loop is seamlessly spliced (4 ms Hann), stretched along the exact same RampClock
/// timeline via Rubber Band R3, downbeat-aligned with B's entry phase and onset shift,
/// sub-bass rolled off (LR24 at <=115 Hz) so it never clashes with A's sub-bass while
/// keeping kick attack and percussion clear, RMS-matched to the mix with peak limiting,
/// faded in smoothly over 4 bars leading into tB0, and handed off over 2 beats as B enters.
public enum DrumTease {
    public enum SourceMode: String, Sendable {
        case cleanDrumBar
        case hpssPercussive
        case melodyIntro
    }

    public struct Plan: Sendable {
        public var mode: SourceMode
        public var sourceStartBeat: Int
        public var sourceLengthBeats: Int
        public var teaseStartBeat: Int
        public var teaseEndBeat: Int
        public var teaseStartTime: Double
        public var tB0: Double
        public var fadeOutEndTime: Double
        public var peakGain: Double

        public var isDrumTease: Bool { mode != .melodyIntro }
        public var isMelodyTease: Bool { mode == .melodyIntro }
    }

    static let cleanDrumTargetRatio = 0.85
    static let hpssTargetRatio = 0.72
    static let targetTeaseBeats = 16
    static let fadeOutBeats = 8
    static let maxAutoGain = 10.0
    static let minAutoGain = 0.35
    static let teasePeakCeiling = 0.75
    /// melodyIntro gates: clear, bright, instrumental melodic hook in B's first 2 bars.
    static let melodyIntroMaxVocal = 0.20
    static let melodyIntroMinMeanMelodic = 0.18
    static let melodyIntroMinH15 = 18.0
    static let melodyIntroMinSawDB = -42.0

    public static func inspect(
        aGrid: BeatGrid,
        bAnalysis: SongAnalysis,
        aFrameCount: Int,
        bFrameCount: Int,
        plan transitionPlan: TransitionPlan,
        parameters: TransitionParameters = TransitionParameters(),
        bAudio: SongAudio? = nil
    ) -> Plan? {
        guard parameters.teaserDisabled != true else { return nil }
        guard let loop = transitionPlan.loop, !transitionPlan.refused else { return nil }
        guard let geometry = try? GeometryBuilder.build(
            sampleRate: aGrid.sampleRate,
            aGrid: aGrid,
            bGrid: bAnalysis.grid,
            aFrames: aFrameCount,
            bFrames: bFrameCount,
            aStart: 0,
            loopStartBeat: loop.startBeat,
            loopBeats: loop.lengthBeats,
            loopDisabled: transitionPlan.effectiveLoopDisabled(for: parameters),
            loopStartTrimMs: parameters.loopStartTrimMs ?? 0,
            loopEndTrimMs: parameters.loopEndTrimMs ?? 0,
            rampBeats: transitionPlan.rampBeats,
            entryBeat: transitionPlan.entryBeat,
            cutStartBeat: transitionPlan.cutStartBeat,
            cutEndBeat: transitionPlan.cutEndBeat,
            swapBeat: transitionPlan.swapBeat,
            phraseCutoffBeat: transitionPlan.phraseCutoffBeat,
            vocalGuard: transitionPlan.vocalGuard,
            manualCutActive: parameters.aCutFinishBeat != nil,
            extendCutByOneLoop: (!transitionPlan.effectiveLoopDisabled(for: parameters)) && (parameters.loopReverseMode == .forwardThenReverse),
            staggeredEQExit: transitionPlan.effectiveStaggeredEQExit(for: parameters),
            bShiftSamples: 0,
            lowHz: min(parameters.lowHz, parameters.highHz),
            highHz: max(parameters.lowHz, parameters.highHz),
            aFaderDB: parameters.aFaderDB,
            bGainDB: parameters.bGainDB,
            ceilingDBTP: parameters.ceilingDBTP
        ) else { return nil }
        return Self.plan(
            bAnalysis: bAnalysis,
            bFrameCount: bFrameCount,
            plan: transitionPlan,
            geometry: geometry,
            thresholds: parameters.thresholds,
            bAudio: bAudio
        )
    }

    /// Checks what is actually present right at the very beginning of song B (first 2 bars
    /// from entryBeat): distinguishes real drums (strong percussion with kick/low-end or
    /// non-tonal drum hits) from drumless rhythmic synth sequencers or melodic intros.
    public static func openingHasDrums(
        bAnalysis: SongAnalysis,
        entryBeat: Int,
        thresholds: ClassificationThresholds,
        windowBeats: Int = 8
    ) -> Bool {
        guard !bAnalysis.measurements.isEmpty else { return false }
        let classified = BeatClassifier.classify(bAnalysis.measurements, thresholds: thresholds)
        let classifiedByBeat = Dictionary(uniqueKeysWithValues: classified.map { ($0.index, $0) })
        let measByBeat = Dictionary(uniqueKeysWithValues: bAnalysis.measurements.map { ($0.index, $0) })
        let percRef = Math.percentile(bAnalysis.measurements.map(\.percussive200to4000), 50)
        let lowRef = Math.percentile(bAnalysis.measurements.map(\.low20to150), 50)
        var drumBeatsTotal = 0
        var drumBeatsBar0 = 0
        var nonTonalRhyTotal = 0
        for k in 0..<windowBeats {
            let idx = entryBeat + k
            guard let c = classifiedByBeat[idx], let m = measByBeat[idx] else { continue }
            let sc = bAnalysis.soundScores[idx]
            let saMelodicStrong = (sc?.melodic ?? 0.0) >= 0.35
            // Combine physical percussion/low/tonality with cached Apple SoundAnalysis scores:
            // when a beat is both tonal and strongly classified as melodic instrument/synth,
            // require full drum-level percussion + kick energy so sharp synth sequencers aren't
            // mistaken for real drums.
            let strongPerc: Bool
            let hasKickOrNonTonal: Bool
            if c.tonal && saMelodicStrong {
                strongPerc = c.rhythmPresent && m.percussive200to4000 >= percRef - 2.0
                hasKickOrNonTonal = m.low20to150 >= lowRef - 3.0
            } else {
                strongPerc = c.rhythmPresent && m.percussive200to4000 >= percRef - 3.5
                hasKickOrNonTonal = (m.low20to150 >= lowRef - 5.0) || !c.tonal
            }
            if strongPerc && hasKickOrNonTonal {
                drumBeatsTotal += 1
                if k < 4 { drumBeatsBar0 += 1 }
            }
            if c.rhythmPresent && !c.tonal {
                nonTonalRhyTotal += 1
            }
        }
        return drumBeatsTotal >= 2 && (drumBeatsBar0 >= 1 || nonTonalRhyTotal >= 2)
    }

    private static func rmsDB(_ audio: SongAudio, from s0: Int, to s1: Int) -> Double {
        let lo = max(0, s0)
        let hi = min(audio.frameCount, s1)
        guard hi > lo else { return -120.0 }
        var sq = 0.0
        for i in lo..<hi {
            let l = Double(audio.left[i]) / 32768.0
            let r = Double(audio.right[i]) / 32768.0
            sq += 0.5 * (l * l + r * r)
        }
        return 10.0 * log10(max(1e-12, sq / Double(hi - lo)))
    }

    static func plan(
        bAnalysis: SongAnalysis,
        bFrameCount: Int,
        plan transitionPlan: TransitionPlan,
        geometry: TransitionGeometry,
        thresholds: ClassificationThresholds,
        bAudio: SongAudio? = nil
    ) -> Plan? {
        guard geometry.rampBeats >= 4, bFrameCount > 64, !bAnalysis.measurements.isEmpty else {
            return nil
        }
        // When both A's loop and B's opening carry strong non-vocal melodies, never stack a
        // pre-entry tease on top of A's melody; Mixer performs a crisp on-beat cut at tB0.
        if transitionPlan.melodicClashCut {
            return nil
        }
        let bGrid = bAnalysis.grid
        let sr = geometry.sampleRate
        guard abs(bGrid.sampleRate - sr) < 0.5, abs(geometry.octaveScale - 1.0) < 1e-6 else { return nil }

        let classified = BeatClassifier.classify(bAnalysis.measurements, thresholds: thresholds)
        let classifiedByBeat = Dictionary(uniqueKeysWithValues: classified.map { ($0.index, $0) })
        let measByBeat = Dictionary(uniqueKeysWithValues: bAnalysis.measurements.map { ($0.index, $0) })
        let percRef = Math.percentile(bAnalysis.measurements.map(\.percussive200to4000), 50)
        let harmRef = Math.percentile(bAnalysis.measurements.map(\.harmonic200to1500), 50)

        // Always inspect what is actually available right at the very beginning of song B FIRST.
        let bStartsWithDrums = Self.openingHasDrums(
            bAnalysis: bAnalysis,
            entryBeat: transitionPlan.entryBeat,
            thresholds: thresholds
        )

        if !bStartsWithDrums {
            // Song B does NOT start with drums: never pull drums from deep inside B, fade them
            // in, and cut them off before B's drumless intro starts.
            // If VocalClashGuard is active, keep the intro clean so B's vocals are never teased
            // over A's vocal fade-out.
            if transitionPlan.vocalGuard != nil {
                return nil
            }
            // Case 2: Check if B's opening 2 bars have clear, non-vocal melodic/harmonic content
            // that can be looped in-phase into B's real entryBeat at tB0.
            let entry = transitionPlan.entryBeat
            let margin = Math.iround(0.05 * sr)
            var loopLen = 0
            for candidateLen in [8, 4] {
                let s0 = Math.iround(bGrid.time(entry) * sr)
                let s1 = Math.iround(bGrid.time(entry + candidateLen) * sr)
                if s0 >= 0 && s1 + margin <= bFrameCount && (s1 - s0) > 64 {
                    loopLen = candidateLen
                    break
                }
            }
            guard loopLen > 0 else { return nil }

            // Never awkwardly loop a lead vocal right at the start of B.
            var maxVocal = 0.0
            var maxMelodicSA = 0.0
            var hasTonalOrHarmonic = false
            for k in 0..<loopLen {
                let idx = entry + k
                if let sc = bAnalysis.soundScores[idx] {
                    maxVocal = max(maxVocal, sc.vocal)
                    maxMelodicSA = max(maxMelodicSA, sc.melodic)
                }
                if let c = classifiedByBeat[idx], c.tonal {
                    hasTonalOrHarmonic = true
                }
                if let m = measByBeat[idx], m.harmonic200to1500 >= harmRef - 8.0 {
                    hasTonalOrHarmonic = true
                }
            }
            guard maxVocal < 0.35 else { return nil }
            guard hasTonalOrHarmonic || maxMelodicSA >= 0.25 else { return nil }

            // Only loop B's intro when it is a clear, bright, purely instrumental melodic hook.
            // Dark/drony or partly vocal openings simply fade in naturally instead.
            var melSum = 0.0, melCnt = 0.0, h15Sum = 0.0, h15Cnt = 0.0
            for k in 0..<loopLen {
                if let sc = bAnalysis.soundScores[entry + k] { melSum += sc.melodic; melCnt += 1 }
                if let m = measByBeat[entry + k] { h15Sum += m.harmonic1500to4000; h15Cnt += 1 }
            }
            let meanMelodicSA = melCnt > 0 ? melSum / melCnt : 0
            let meanH15 = h15Cnt > 0 ? h15Sum / h15Cnt : -99
            guard maxVocal < Self.melodyIntroMaxVocal,
                  meanMelodicSA >= Self.melodyIntroMinMeanMelodic,
                  meanH15 >= Self.melodyIntroMinH15 else { return nil }
            if let bAudio {
                let sawDB = SynthTease.sawBandEnergyDB(
                    bAudio,
                    from: Math.iround(bGrid.time(entry) * sr),
                    to: Math.iround(bGrid.time(entry + loopLen) * sr)
                )
                guard sawDB >= Self.melodyIntroMinSawDB else { return nil }
            }

            // Verify B's opening bars are genuinely audible (not near-silent / ambient fade-in).
            if let bAudio {
                let bar0S0 = Math.iround(bGrid.time(entry) * sr)
                let bar0S1 = Math.iround(bGrid.time(entry + min(4, loopLen)) * sr)
                let fullS1 = Math.iround(bGrid.time(entry + loopLen) * sr)
                let bar0RMS = Self.rmsDB(bAudio, from: bar0S0, to: bar0S1)
                let fullRMS = Self.rmsDB(bAudio, from: bar0S0, to: fullS1)
                guard bar0RMS >= -34.0 && fullRMS >= -32.0 else { return nil }
            }

            let teaseBeats = min(targetTeaseBeats, geometry.rampBeats)
            let teaseStartBeat = max(0, geometry.rampBeats - teaseBeats)
            let handoffBeats = min(4, max(1, transitionPlan.swapBeat - entry))
            let teaseEndBeat = geometry.rampBeats + handoffBeats
            let tStart = RampClock.outputTime(
                beat: teaseStartBeat,
                loopStart: geometry.tR,
                periodA: geometry.periodA,
                periodB: geometry.periodB,
                rampBeats: geometry.rampBeats
            )
            let tFadeOut = min(geometry.tSwap, geometry.tB0 + Double(handoffBeats) * geometry.periodB)
            guard tStart >= geometry.tR - 1e-6, geometry.tB0 > tStart, tFadeOut > geometry.tB0 else {
                return nil
            }
            return Plan(
                mode: .melodyIntro,
                sourceStartBeat: entry,
                sourceLengthBeats: loopLen,
                teaseStartBeat: teaseStartBeat,
                teaseEndBeat: teaseEndBeat,
                teaseStartTime: tStart,
                tB0: geometry.tB0,
                fadeOutEndTime: tFadeOut,
                peakGain: 1.0
            )
        }

        // Adaptive handoff length: finish DrumTease cleanly as B's own percussion arrives
        // instead of lingering 8 beats over B's real drums (which causes double-drum clash).
        var firstBPercOffset: Int? = nil
        for k in 0..<8 {
            let idx = transitionPlan.entryBeat + k
            if let c = classifiedByBeat[idx], let m = measByBeat[idx],
               c.rhythmPresent && m.percussive200to4000 > percRef - 12.0 {
                firstBPercOffset = k
                break
            }
        }
        let adaptiveBaseTail: Int
        if let off = firstBPercOffset {
            adaptiveBaseTail = off <= 1 ? 2 : min(4, off)
        } else {
            adaptiveBaseTail = 4
        }

        let teaseBeats = min(targetTeaseBeats, geometry.rampBeats)
        let teaseStartBeat = max(0, geometry.rampBeats - teaseBeats)
        let baseTailBeats = min(adaptiveBaseTail, max(1, transitionPlan.swapBeat - transitionPlan.entryBeat))
        let tailBeats: Int
        if let vg = transitionPlan.vocalGuard {
            let revealHandoffEnd = min(vg.bMidRevealEndBeat, vg.bMidRevealStartBeat + 2)
            tailBeats = max(baseTailBeats, max(1, revealHandoffEnd - transitionPlan.entryBeat))
        } else {
            tailBeats = baseTailBeats
        }
        let teaseEndBeat = geometry.rampBeats + tailBeats

        let tStart = RampClock.outputTime(
            beat: teaseStartBeat,
            loopStart: geometry.tR,
            periodA: geometry.periodA,
            periodB: geometry.periodB,
            rampBeats: geometry.rampBeats
        )
        let maxFadeOut = max(geometry.tSwap, geometry.tBMidRevealEnd ?? geometry.tSwap)
        let tFadeOut = min(
            maxFadeOut,
            RampClock.outputTime(
                beat: teaseEndBeat,
                loopStart: geometry.tR,
                periodA: geometry.periodA,
                periodB: geometry.periodB,
                rampBeats: geometry.rampBeats
            )
        )
        guard tStart >= geometry.tR - 1e-6, geometry.tB0 > tStart, tFadeOut > geometry.tB0 else {
            return nil
        }
        let downbeat = positiveMod(bGrid.downbeatMod4, 4)
        let marginSamples = Math.iround(0.25 * sr)
        let maxBeatIndex = bAnalysis.measurements.map(\.index).max() ?? 1
        let outroThreshold = Int(Double(maxBeatIndex) * 0.90)

        func fitsInB(start: Int, length: Int) -> Bool {
            let s0 = Math.iround(bGrid.time(start) * sr)
            let s1 = Math.iround(bGrid.time(start + length) * sr)
            return s0 >= marginSamples && s1 + marginSamples <= bFrameCount && (s1 - s0) > 64
        }

        let sortedIndices = bAnalysis.measurements.map(\.index).sorted()

        // 1. Primary: clean non-tonal drum-only rhythmic bar (2 bars preferred, then 1 bar).
        for length in [8, 4] {
            var best: (start: Int, score: Double)? = nil
            for start in sortedIndices {
                guard positiveMod(start - downbeat, 4) == 0, fitsInB(start: start, length: length) else {
                    continue
                }
                var ok = true
                var percSum = 0.0
                var tonSum = 0.0
                for k in 0..<length {
                    let b = start + k
                    guard let c = classifiedByBeat[b], let m = measByBeat[b] else {
                        ok = false
                        break
                    }
                    if c.tonal || !c.rhythmPresent || m.percussive200to4000 <= percRef - 10.0 {
                        ok = false
                        break
                    }
                    if let sc = bAnalysis.soundScores[b], (sc.vocal >= 0.25 || sc.melodic >= 0.25) {
                        ok = false
                        break
                    }
                    percSum += m.percussive200to4000
                    tonSum += c.tonality
                }
                guard ok else { continue }
                let avgPerc = percSum / Double(length)
                let avgTon = tonSum / Double(length)
                let outroPenalty = start >= outroThreshold ? 3.0 : 0.0
                let score = avgPerc - 0.5 * max(0.0, avgTon) - outroPenalty - 0.002 * Double(max(0, start - transitionPlan.entryBeat))
                if best == nil || score > best!.score {
                    best = (start, score)
                }
            }
            if let picked = best {
                return Plan(
                    mode: .cleanDrumBar,
                    sourceStartBeat: picked.start,
                    sourceLengthBeats: length,
                    teaseStartBeat: teaseStartBeat,
                    teaseEndBeat: teaseEndBeat,
                    teaseStartTime: tStart,
                    tB0: geometry.tB0,
                    fadeOutEndTime: tFadeOut,
                    peakGain: cleanDrumTargetRatio
                )
            }
        }

        // 2. Fallback: pure-DSP stereo HPSS percussive layer from a 1-2 bar rhythmic groove section in B.
        let introLimit = transitionPlan.entryBeat + 128
        let passes: [(length: Int, maxStart: Int?)] = [
            (8, introLimit),
            (4, introLimit),
            (8, nil),
            (4, nil)
        ]
        for pass in passes {
            var best: (start: Int, score: Double)? = nil
            for start in sortedIndices {
                guard positiveMod(start - downbeat, 4) == 0, fitsInB(start: start, length: pass.length) else {
                    continue
                }
                if let maxStart = pass.maxStart, start > maxStart { continue }
                var ok = true
                var percSum = 0.0
                var harmSum = 0.0
                for k in 0..<pass.length {
                    let b = start + k
                    guard let c = classifiedByBeat[b], let m = measByBeat[b] else {
                        ok = false
                        break
                    }
                    if !c.rhythmPresent || m.percussive200to4000 <= percRef - 10.0 {
                        ok = false
                        break
                    }
                    percSum += m.percussive200to4000
                    harmSum += m.harmonic200to1500
                }
                guard ok else { continue }
                let avgPerc = percSum / Double(pass.length)
                let avgHarm = harmSum / Double(pass.length)
                let outroPenalty = start >= outroThreshold ? 4.0 : 0.0
                let distPenalty = 0.02 * Double(max(0, start - transitionPlan.entryBeat))
                let score = avgPerc + 0.35 * (avgPerc - avgHarm) - distPenalty - outroPenalty
                if best == nil || score > best!.score {
                    best = (start, score)
                }
            }
            if let picked = best {
                return Plan(
                    mode: .hpssPercussive,
                    sourceStartBeat: picked.start,
                    sourceLengthBeats: pass.length,
                    teaseStartBeat: teaseStartBeat,
                    teaseEndBeat: teaseEndBeat,
                    teaseStartTime: tStart,
                    tB0: geometry.tB0,
                    fadeOutEndTime: tFadeOut,
                    peakGain: hpssTargetRatio
                )
            }
        }

        return nil
    }

    static func apply(
        _ tease: Plan,
        b: SongAudio,
        bGrid: BeatGrid,
        transitionPlan: TransitionPlan,
        geometry: TransitionGeometry,
        stretcher: any TimeStretcher,
        origin: Int,
        outLeft: inout [Double],
        outRight: inout [Double],
        contribBL: inout [Double],
        contribBR: inout [Double],
        bGain: Double,
        aRefLeft: [Double]? = nil,
        aRefRight: [Double]? = nil,
        bRefLeft: [Double]? = nil
    ) {
        let sr = geometry.sampleRate
        let srcBeats = tease.sourceLengthBeats
        let s0 = Math.iround(bGrid.time(tease.sourceStartBeat) * sr)
        let s1 = Math.iround(bGrid.time(tease.sourceStartBeat + srcBeats) * sr)
        let srcLen = s1 - s0
        guard s0 >= 0, s1 <= b.frameCount, srcLen > 64 else { return }

        // Extract clean bar or pure-DSP stereo HPSS percussive layer (Double precision, zero resampling),
        // keeping real pre-roll and post-roll context for true overlap Hann crossfades at loop wraps.
        let srcL: [Double]
        let srcR: [Double]
        let readContextL: (Int) -> Double
        let readContextR: (Int) -> Double
        switch tease.mode {
        case .cleanDrumBar, .melodyIntro:
            var l = [Double](repeating: 0, count: srcLen)
            var r = [Double](repeating: 0, count: srcLen)
            for i in 0..<srcLen {
                l[i] = Double(b.left[s0 + i]) / 32768.0
                r[i] = Double(b.right[s0 + i]) / 32768.0
            }
            srcL = l
            srcR = r
            let maxIdx = max(0, b.frameCount - 1)
            readContextL = { relFromStart in
                let idx = Math.clamp(s0 + relFromStart, 0, maxIdx)
                return Double(b.left[idx]) / 32768.0
            }
            readContextR = { relFromStart in
                let idx = Math.clamp(s0 + relFromStart, 0, maxIdx)
                return Double(b.right[idx]) / 32768.0
            }
        case .hpssPercussive:
            let pad = Math.iround(0.5 * sr)
            let p0 = max(0, s0 - pad)
            let p1 = min(b.frameCount, s1 + pad)
            let pLen = p1 - p0
            var rawL = [Double](repeating: 0, count: pLen)
            var rawR = [Double](repeating: 0, count: pLen)
            for i in 0..<pLen {
                rawL[i] = Double(b.left[p0 + i]) / 32768.0
                rawR[i] = Double(b.right[p0 + i]) / 32768.0
            }
            let stft = STFT(nFFT: 2048, hop: 512)
            let percL = stft.synthesize(HPSS.separate(stft.analyze(rawL), margin: 1.0, power: 1.3, kernel: 15).percussive, length: pLen)
            let percR = stft.synthesize(HPSS.separate(stft.analyze(rawR), margin: 1.0, power: 1.3, kernel: 15).percussive, length: pLen)
            let off = s0 - p0
            srcL = Array(percL[off..<(off + srcLen)])
            srcR = Array(percR[off..<(off + srcLen)])
            let maxP = max(0, pLen - 1)
            readContextL = { relFromStart in
                percL[Math.clamp(off + relFromStart, 0, maxP)]
            }
            readContextR = { relFromStart in
                percR[Math.clamp(off + relFromStart, 0, maxP)]
            }
        }

        // Assemble downbeat-locked repeated loop buffer with 4 ms raised-cosine Hann splices.
        let preBeats = 2
        let postBeats = 2
        let j0 = tease.teaseStartBeat - preBeats
        let j1 = tease.teaseEndBeat + postBeats
        let totalBeats = j1 - j0 + 1
        guard totalBeats >= 2 else { return }

        func phaseOf(_ j: Int) -> Int {
            positiveMod(transitionPlan.entryBeat + (j - geometry.rampBeats) - tease.sourceStartBeat, srcBeats)
        }

        func barSampleOffset(_ k: Int) -> Int {
            if k <= 0 { return 0 }
            if k >= srcBeats { return srcLen }
            return Math.clamp(
                Math.iround((bGrid.time(tease.sourceStartBeat + k) - bGrid.time(tease.sourceStartBeat)) * sr),
                0,
                srcLen
            )
        }

        let k0 = phaseOf(j0)
        let firstOffset = barSampleOffset(k0)
        let beatsToWrap = srcBeats - k0
        let remainingAfterFirstWrap = max(0, totalBeats - beatsToWrap)
        let extraPasses = (remainingAfterFirstWrap + srcBeats - 1) / srcBeats + 1

        var assembledL: [Double] = []
        var assembledR: [Double] = []
        assembledL.reserveCapacity((extraPasses + 1) * srcLen)
        assembledR.reserveCapacity((extraPasses + 1) * srcLen)

        assembledL.append(contentsOf: srcL[firstOffset..<srcLen])
        assembledR.append(contentsOf: srcR[firstOffset..<srcLen])
        for _ in 0..<extraPasses {
            assembledL.append(contentsOf: srcL)
            assembledR.append(contentsOf: srcR)
        }

        let h = LoopAssembler.crossfadeHalf(sampleRate: sr, loopLength: srcLen)
        if h > 0 {
            for pass in 0..<extraPasses {
                let seam = (srcLen - firstOffset) + pass * srcLen
                let start = seam - h
                for i in 0..<(2 * h) {
                    let dest = start + i
                    guard dest >= 0, dest < assembledL.count else { continue }
                    let rel = i - h
                    let u = (Double(i) + 0.5) / Double(2 * h)
                    let wIn = 0.5 * (1 - cos(Double.pi * u))
                    let wOut = 1 - wIn
                    assembledL[dest] = readContextL(srcLen + rel) * wOut + readContextL(rel) * wIn
                    assembledR[dest] = readContextR(srcLen + rel) * wOut + readContextR(rel) * wIn
                }
            }
        }

        // Build exact RampClock time map from j0..j1.
        let o0 = RampClock.outputTime(
            beat: j0,
            loopStart: geometry.tR,
            periodA: geometry.periodA,
            periodB: geometry.periodB,
            rampBeats: geometry.rampBeats
        )
        var map: [TimeMapPoint] = []
        map.reserveCapacity(totalBeats)
        for step in 0..<totalBeats {
            let j = j0 + step
            let k = k0 + step
            let wrapPass = k / srcBeats
            let within = k % srcBeats
            let inFrame = wrapPass * srcLen + barSampleOffset(within) - firstOffset
            let outTime = RampClock.outputTime(
                beat: j,
                loopStart: geometry.tR,
                periodA: geometry.periodA,
                periodB: geometry.periodB,
                rampBeats: geometry.rampBeats
            )
            let outFrame = Math.iround((outTime - o0) * sr)
            if let last = map.last, inFrame <= last.inputFrame || outFrame <= last.outputFrame {
                continue
            }
            if inFrame <= 0 || outFrame <= 0 { continue }
            map.append(TimeMapPoint(inputFrame: inFrame, outputFrame: outFrame))
        }
        guard let lastPoint = map.last, lastPoint.inputFrame > 0, lastPoint.outputFrame > 0 else {
            return
        }
        let overallRatio = Double(lastPoint.outputFrame) / Double(lastPoint.inputFrame)

        guard let stretched = try? stretcher.stretch(
            left: assembledL,
            right: assembledR,
            sampleRate: sr,
            map: map,
            overallRatio: overallRatio
        ) else {
            return
        }

        let outputCount = outLeft.count
        let padSamples = Math.iround(0.5 * sr)
        let winStartTimeline = max(origin, Math.iround(tease.teaseStartTime * sr) - padSamples)
        let winEndTimeline = min(origin + outputCount, Math.iround(tease.fadeOutEndTime * sr) + padSamples)
        let winCount = winEndTimeline - winStartTimeline
        guard winCount > 32 else { return }

        let baseMo = Math.iround(o0 * sr) + geometry.bShiftSamples
        let mo: Int
        if tease.mode == .melodyIntro {
            // Sample-align MelodyTease directly to B's real entry (bRest) over [tB0, fadeOutEndTime]
            // so Rubber Band latency cancels out and the equal-power handoff at tB0 is phase-exact.
            var bAlignShift = 0
            if let bRefLeft {
                let handoffStart = max(origin, Math.iround(tease.tB0 * sr))
                let handoffEnd = min(origin + bRefLeft.count, Math.iround(tease.fadeOutEndTime * sr))
                let hLen = handoffEnd - handoffStart
                let maxLag = Math.iround(0.020 * sr)
                if hLen > Math.iround(0.2 * sr) {
                    let ref0 = handoffStart - origin
                    let cand0 = handoffStart - baseMo
                    if ref0 >= maxLag && ref0 + hLen + maxLag < bRefLeft.count &&
                       cand0 >= maxLag && cand0 + hLen + maxLag < stretched.left.count {
                        var refArr = [Double](repeating: 0, count: hLen + 2 * maxLag)
                        var candArr = [Double](repeating: 0, count: hLen + 2 * maxLag)
                        for k in 0..<refArr.count {
                            refArr[k] = bRefLeft[ref0 - maxLag + k]
                            candArr[k] = stretched.left[cand0 - maxLag + k]
                        }
                        bAlignShift = LatencyEstimator.lag(
                            reference: refArr,
                            candidate: candArr,
                            segStart: maxLag,
                            segEnd: maxLag + hLen,
                            maxLag: maxLag
                        )
                    }
                }
            }
            mo = baseMo - bAlignShift
        } else {
            let alignShift = Self.transientAlignmentShift(
                stretchedLeft: stretched.left,
                stretchedRight: stretched.right,
                refLeft: aRefLeft ?? outLeft,
                refRight: aRefRight ?? outRight,
                baseMo: baseMo,
                origin: origin,
                tStart: max(tease.teaseStartTime, tease.tB0 - 8.0 * geometry.periodB),
                tEnd: tease.tB0,
                sampleRate: sr
            )
            mo = baseMo - alignShift
        }
        var rawTeaseL = [Double](repeating: 0, count: winCount)
        var rawTeaseR = [Double](repeating: 0, count: winCount)
        for i in 0..<winCount {
            let tIndex = winStartTimeline + i
            let sIdx = tIndex - mo
            if sIdx >= 0 && sIdx < stretched.left.count {
                rawTeaseL[i] = stretched.left[sIdx]
                rawTeaseR[i] = sIdx < stretched.right.count ? stretched.right[sIdx] : stretched.left[sIdx]
            }
        }

        // High-pass filter cleanly with LR24:
        // - DrumTease: roll off sub-bass (<=115 Hz) so kick attack cuts through above A's sub-bass.
        // - MelodyTease: roll off bass below max(lowHz, 220 Hz) so B's melody never muddies A's bass before tSwap.
        let teaseLowHz = tease.mode == .melodyIntro ? max(geometry.lowHz, 220.0) : min(geometry.lowHz, 115.0)
        let bandsL = Crossover.splitThree(rawTeaseL, lowHz: teaseLowHz, highHz: geometry.highHz, sampleRate: sr)
        let bandsR = Crossover.splitThree(rawTeaseR, lowHz: teaseLowHz, highHz: geometry.highHz, sampleRate: sr)

        // RMS-match the filtered tease loop to the outgoing mix in [teaseStartTime, tB0], capped against clipping.
        var teaseSumSq = 0.0
        var aSumSq = 0.0
        var teasePeak = 0.0
        var rmsCount = 0
        for i in 0..<winCount {
            let tIndex = winStartTimeline + i
            if tIndex < geometry.nAExact || tIndex >= geometry.nBExact { continue }
            let outIdx = tIndex - origin
            guard outIdx >= 0 && outIdx < outputCount else { continue }
            let time = Double(tIndex) / sr
            if time <= tease.teaseStartTime || time >= tease.fadeOutEndTime { continue }
            let tl = bandsL.mid[i] + bandsL.high[i]
            let tr = bandsR.mid[i] + bandsR.high[i]
            let pk = max(abs(tl), abs(tr))
            if pk > teasePeak { teasePeak = pk }
            if time <= tease.tB0 {
                teaseSumSq += 0.5 * (tl * tl + tr * tr)
                aSumSq += 0.5 * (outLeft[outIdx] * outLeft[outIdx] + outRight[outIdx] * outRight[outIdx])
                rmsCount += 1
            }
        }
        guard rmsCount > 0 else { return }
        let teaseRms = sqrt(teaseSumSq / Double(rmsCount))
        let aMixRms = sqrt(aSumSq / Double(rmsCount))
        var matchedGain: Double
        if tease.mode == .melodyIntro {
            // Keep MelodyTease close to B's natural entry level (1.0) so handoff into bRest at tB0
            // has zero volume jump/dip, gently curbing only if unusually loud relative to A's mix.
            matchedGain = 1.0
            if teaseRms > 1e-6 && aMixRms > 1e-6 {
                let gentleCap = (aMixRms * 0.85) / teaseRms
                matchedGain = Math.clamp(min(1.0, gentleCap), 0.55, 1.0)
            }
            if teasePeak > 1e-6 {
                matchedGain = min(matchedGain, 0.65 / teasePeak)
            }
        } else {
            matchedGain = tease.peakGain
            if teaseRms > 1e-6 && aMixRms > 1e-6 {
                matchedGain = (aMixRms * tease.peakGain) / teaseRms
            }
            matchedGain = Math.clamp(matchedGain, minAutoGain, maxAutoGain)
            if teasePeak > 1e-6 {
                let peakLimit = tease.mode == .hpssPercussive ? 0.65 : 0.60
                matchedGain = min(matchedGain, peakLimit / teasePeak)
            }
        }
        let baseGain = matchedGain * bGain

        let knee = tease.mode == .melodyIntro ? 0.50 : (tease.mode == .hpssPercussive ? 0.30 : 0.38)
        let head = 0.10
        @inline(__always)
        func softCeiling(_ x: Double) -> Double {
            let ax = abs(x)
            if ax <= knee { return x }
            let over = (ax - knee) / head
            let shaped = knee + head * tanh(over)
            return x >= 0 ? shaped : -shaped
        }

        let tHighFadeOut = min(geometry.tSwap, geometry.tB0 + 2.0 * geometry.periodB)
        for i in 0..<winCount {
            let tIndex = winStartTimeline + i
            if tIndex < geometry.nAExact || tIndex >= geometry.nBExact { continue }
            let outIdx = tIndex - origin
            guard outIdx >= 0 && outIdx < outputCount else { continue }
            let time = Double(tIndex) / sr
            if time <= tease.teaseStartTime || time >= tease.fadeOutEndTime { continue }
            let midEnv: Double
            let highEnv: Double
            if tease.mode == .melodyIntro {
                // Smooth equal-power fade-in before tB0, then exact complementary equal-power
                // handoff into B's real entry (bRest) over [tB0, fadeOutEndTime].
                if time <= tease.tB0 {
                    let envIn = Curves.equalPowerIn(time, tease.teaseStartTime, tease.tB0)
                    midEnv = envIn
                    highEnv = envIn
                } else {
                    let envOut = Curves.equalPowerOut(time, tease.tB0, tease.fadeOutEndTime)
                    midEnv = envOut
                    highEnv = envOut
                }
            } else if time <= tease.tB0 {
                let envIn = Curves.equalPowerIn(time, tease.teaseStartTime, tease.tB0)
                midEnv = envIn
                highEnv = envIn
            } else if let revealStart = geometry.tBMidRevealStart, let revealEnd = geometry.tBMidRevealEnd {
                // Keep percussive mids bridging smoothly until B's mid band reveals, then hand off
                // crisply over 2 beats while highs hand off immediately over 2 beats as B_high enters.
                let midEnd = min(revealEnd, revealStart + 2.0 * geometry.periodB)
                midEnv = time <= revealStart ? 1.0 : Curves.equalPowerOut(time, revealStart, midEnd)
                highEnv = Curves.equalPowerOut(time, tease.tB0, tHighFadeOut)
            } else {
                let envOut = Curves.equalPowerOut(time, tease.tB0, tease.fadeOutEndTime)
                midEnv = envOut
                highEnv = envOut
            }
            let tl = softCeiling((bandsL.mid[i] * midEnv + bandsL.high[i] * highEnv) * baseGain)
            let tr = softCeiling((bandsR.mid[i] * midEnv + bandsR.high[i] * highEnv) * baseGain)
            outLeft[outIdx] += tl
            outRight[outIdx] += tr
            contribBL[outIdx] += tl
            contribBR[outIdx] += tr
        }
    }

    /// Aligns the stretched DrumTease transients directly to the outgoing mix's transients
    /// over [tStart, tEnd] using high-passed onset-envelope cross-correlation (±35 ms coarse at
    /// 1 ms resolution, then ±2 ms fine at 0.25 ms resolution). Returns the sample shift to
    /// advance DrumTease by (positive = play DrumTease earlier so late transients lock on beat).
    private static func transientAlignmentShift(
        stretchedLeft: [Double],
        stretchedRight: [Double],
        refLeft: [Double],
        refRight: [Double],
        baseMo: Int,
        origin: Int,
        tStart: Double,
        tEnd: Double,
        sampleRate sr: Double
    ) -> Int {
        let i0 = max(origin, Math.iround(tStart * sr))
        let i1 = min(origin + refLeft.count, Math.iround(tEnd * sr))
        let n = i1 - i0
        guard n > Math.iround(0.5 * sr) else { return 0 }

        var refMono = [Double](repeating: 0, count: n)
        var dtMono = [Double](repeating: 0, count: n)
        for k in 0..<n {
            let tIndex = i0 + k
            let outIdx = tIndex - origin
            if outIdx >= 0 && outIdx < refLeft.count {
                let r = outIdx < refRight.count ? refRight[outIdx] : refLeft[outIdx]
                refMono[k] = 0.5 * (refLeft[outIdx] + r)
            }
            let sIdx = tIndex - baseMo
            if sIdx >= 0 && sIdx < stretchedLeft.count {
                let r = sIdx < stretchedRight.count ? stretchedRight[sIdx] : stretchedLeft[sIdx]
                dtMono[k] = 0.5 * (stretchedLeft[sIdx] + r)
            }
        }

        func onsetEnvelope(_ x: [Double], hop: Int) -> [Double] {
            guard x.count > hop * 4 else { return [] }
            // 2-stage pre-emphasis (~1.5 kHz) so sub-bass in cleanDrumBar never masks drum attack transients.
            var hp1 = [Double](repeating: 0, count: x.count)
            for i in 1..<x.count { hp1[i] = x[i] - 0.90 * x[i - 1] }
            var hp = [Double](repeating: 0, count: x.count)
            for i in 1..<x.count { hp[i] = hp1[i] - 0.90 * hp1[i - 1] }
            let frames = x.count / hop
            var env = [Double](repeating: 0, count: frames)
            for f in 0..<frames {
                let base = f * hop
                var e = 0.0
                for j in 0..<hop {
                    let v = hp[base + j]
                    e += v * v
                }
                env[f] = sqrt(e / Double(hop))
            }
            var onset = [Double](repeating: 0, count: frames)
            for f in 1..<frames {
                let d = env[f] - env[f - 1]
                onset[f] = d > 0 ? d : 0
            }
            return onset
        }

        func searchLag(_ a: [Double], _ b: [Double], loLag: Int, hiLag: Int) -> (lag: Int, corr: Double) {
            let m = min(a.count, b.count)
            guard m > 20 else { return (0, 0) }
            var meanA = 0.0, meanB = 0.0
            for i in 0..<m { meanA += a[i]; meanB += b[i] }
            meanA /= Double(m); meanB /= Double(m)
            var normA = 0.0, normB = 0.0
            for i in 0..<m {
                let da = a[i] - meanA
                let db = b[i] - meanB
                normA += da * da
                normB += db * db
            }
            let denom = sqrt(normA * normB)
            guard denom > 1e-12 else { return (0, 0) }
            var bestL = 0
            var bestC = -1.0
            for lag in loLag...hiLag {
                let s0 = max(0, -lag)
                let s1 = min(m, m - lag)
                guard s1 > s0 else { continue }
                var s = 0.0
                for i in s0..<s1 {
                    s += (a[i] - meanA) * (b[i + lag] - meanB)
                }
                let c = s / denom
                if c > bestC {
                    bestC = c
                    bestL = lag
                }
            }
            return (bestL, bestC)
        }

        // Coarse search: ±45 ms at 2 ms hop (matches drum transient attack width)
        let coarseHop = max(1, Math.iround(0.002 * sr))
        let maxCoarse = 23 // 46 ms
        let envRefC = onsetEnvelope(refMono, hop: coarseHop)
        let envDtC = onsetEnvelope(dtMono, hop: coarseHop)
        let coarse = searchLag(envRefC, envDtC, loLag: -maxCoarse, hiLag: maxCoarse)
        guard coarse.corr >= 0.12 else { return 0 }

        // Fine search: ±3 ms around coarse peak at 0.5 ms hop
        let fineHop = max(1, Math.iround(0.0005 * sr))
        let envRefF = onsetEnvelope(refMono, hop: fineHop)
        let envDtF = onsetEnvelope(dtMono, hop: fineHop)
        let centerFine = Math.iround(Double(coarse.lag * coarseHop) / Double(fineHop))
        let fineRadius = max(2, Math.iround(0.003 * sr / Double(fineHop)))
        let fine = searchLag(envRefF, envDtF, loLag: centerFine - fineRadius, hiLag: centerFine + fineRadius)
        let shiftSamples = fine.lag * fineHop
        let maxShift = Math.iround(0.045 * sr)
        return Math.clamp(shiftSamples, -maxShift, maxShift)
    }

    private static func positiveMod(_ value: Int, _ modulus: Int) -> Int {
        let m = value % modulus
        return m >= 0 ? m : m + modulus
    }
}

