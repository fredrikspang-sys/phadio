import Foundation

/// The v7 transition.
///
/// A plays as stored until the loop. The loop is sample-exact copies with an 8 ms
/// raised-cosine splice, then time-stretched on a beat map from
/// A's period to B's. The ramp ends before B enters. B is never stretched. A's
/// mids and highs fade gradually from B's entry until the bass swap, overlapping B
/// for the bars between them, and the bass swaps once on its downbeat.
public enum MixRenderer {
    public static func render(
        a: SongAudio,
        b: SongAudio,
        aGrid: BeatGrid,
        bGrid: BeatGrid,
        plan: TransitionPlan,
        parameters: TransitionParameters,
        aStart: Int,
        stretcher: any TimeStretcher,
        aAnalysis: SongAnalysis? = nil,
        bAnalysis: SongAnalysis? = nil,
        aStems: StemSeparationResult? = nil,
        bStems: StemSeparationResult? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> RenderedSpan {
        if isCancelled() { throw CancellationError() }
        if plan.refused {
            throw PlanError(plan.refusal ?? "This transition was refused.")
        }
        guard let loop = plan.loop else {
            throw PlanError("This transition has no loop.")
        }
        guard a.sampleRate == b.sampleRate, a.sampleRate == aGrid.sampleRate else {
            throw PlanError("Both songs must share one sample rate. Phadio does not resample.")
        }
        let sr = a.sampleRate
        var warnings = plan.warnings
        // Follow B's real groove during the overlap (local tempo/phase fit on its transients).
        let bGrid = LocalGrid.refine(
            mono: b.mono(),
            grid: bGrid,
            startBeat: plan.entryBeat,
            beats: max(4, min(32, plan.swapBeat - plan.entryBeat))
        )?.grid ?? bGrid
        let shift = measureShift(
            a: a,
            b: b,
            aGrid: aGrid,
            bGrid: bGrid,
            loop: loop,
            entry: plan.entryBeat,
            swap: plan.swapBeat
        )
        if shift.clamped {
            warnings.append("The onset alignment wanted more than 40 ms. It was limited to 40 ms so a bad detection cannot shove the downbeat.")
        }
        let loopOff = parameters.loopDisabled == true
        let effectiveReverseMode: LoopReverseMode = loopOff ? .off : parameters.loopReverseMode
        let geometry = try GeometryBuilder.build(
            sampleRate: sr,
            aGrid: aGrid,
            bGrid: bGrid,
            aFrames: a.frameCount,
            bFrames: b.frameCount,
            aStart: aStart,
            loopStartBeat: loop.startBeat,
            loopBeats: loop.lengthBeats,
            loopDisabled: loopOff,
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
            extendCutByOneLoop: effectiveReverseMode == .forwardThenReverse,
            staggeredEQExit: parameters.staggeredEQExit == true,
            bShiftSamples: shift.samples,
            lowHz: min(parameters.lowHz, parameters.highHz),
            highHz: max(parameters.lowHz, parameters.highHz),
            aFaderDB: parameters.aFaderDB,
            bGainDB: parameters.bGainDB,
            ceilingDBTP: parameters.ceilingDBTP
        )
        if geometry.nAExact <= geometry.ditherRamp {
            warnings.append("The loop sits too close to the start of this span to leave a bit-exact lead-in.")
        }
        let stemFade = Math.iround(0.05 * sr)
        let aBeatSec = aGrid.period > 0 ? aGrid.period : 60.0 / max(40.0, aGrid.bpm)
        let bBeatSec = bGrid.period > 0 ? bGrid.period : 60.0 / max(40.0, bGrid.bpm)
        let effectiveB: SongAudio
        if let maskB = parameters.bTransitionStems, maskB.anyMuted, let stemsB = bStems {
            let bEntrySample = Math.iround(bGrid.time(plan.entryBeat) * sr)
            effectiveB = stemsB.applyingMask(
                maskB,
                to: b,
                zoneStart: max(0, bEntrySample - stemFade),
                zoneEnd: min(b.frameCount, geometry.bHandoffSource),
                fadeFrames: stemFade,
                fades: parameters.bStemFades,
                beatDurationSeconds: bBeatSec
            )
        } else {
            effectiveB = b
        }
        if isCancelled() { throw CancellationError() }
        var assembled = LoopAssembler.assemble(
            aLeft: a.left,
            aRight: a.right,
            geometry: geometry,
            reverseMode: effectiveReverseMode
        )
        if let maskA = parameters.aTransitionStems, maskA.anyMuted, let stemsA = aStems {
            LoopAssembler.applyTrackAStemFades(
                assembledLeft: &assembled.left,
                assembledRight: &assembled.right,
                stemsA: stemsA,
                maskA: maskA,
                fades: parameters.aStemFades,
                beatDurationSeconds: aBeatSec,
                geometry: geometry,
                reverseMode: effectiveReverseMode,
                defaultFadeFrames: stemFade
            )
        }
        if isCancelled() { throw CancellationError() }
        let stretched = try stretcher.stretch(
            left: assembled.left,
            right: assembled.right,
            sampleRate: sr,
            map: geometry.map,
            overallRatio: geometry.overallRatio
        )
        if isCancelled() { throw CancellationError() }
        let lag = stretchLag(reference: assembled.left, candidate: stretched.left, geometry: geometry)
        let rendered = try mix(
            a: a,
            b: effectiveB,
            aGrid: aGrid,
            bGrid: bGrid,
            plan: plan,
            geometry: geometry,
            stretched: stretched,
            stretcher: stretcher,
            lag: lag,
            aAnalysis: aAnalysis,
            bAnalysis: bAnalysis,
            parameters: parameters
        )
        let measurements = measure(
            rendered: rendered,
            geometry: geometry,
            shiftSamples: shift.samples
        )
        let origin = rendered.origin
        let count = rendered.outLeft.count
        var left = [Int16](repeating: 0, count: count)
        var right = [Int16](repeating: 0, count: count)
        var noise = TPDFNoise(seed: 20261217)
        let aExact = max(0, geometry.nAExact - geometry.ditherRamp)
        for i in 0..<count {
            let t = origin + i
            let weight = Dither.weight(
                frame: t,
                rampInEnd: geometry.nAExact,
                rampOutStart: geometry.nBExact,
                ramp: geometry.ditherRamp,
                extraFadeStart: nil
            )
            let ditherL = noise.sample()
            let ditherR = noise.sample()
            if weight == 0 && t < geometry.nAExact {
                let source = aStart + t
                if source >= 0 && source < a.frameCount {
                    left[i] = a.left[source]
                    right[i] = a.right[source]
                }
            } else if weight == 0 && t >= geometry.nBExact {
                let source = t - geometry.mBExact
                if source >= 0 && source < b.frameCount {
                    left[i] = b.left[source]
                    right[i] = b.right[source]
                }
            } else {
                left[i] = Dither.quantize(sample: rendered.outLeft[i], dither: ditherL, weight: weight)
                right[i] = Dither.quantize(sample: rendered.outRight[i], dither: ditherR, weight: weight)
            }
        }
        if aExact == 0 {
            warnings.append("No sample of A in this span is a raw copy. Move the loop later in the song if you want a bit-exact lead-in.")
        }
        let ceilingCount = Int((Math.fromDB(parameters.ceilingDBTP) * 32767.0).rounded(.down))
        var exactPeak = 0
        let exactSourceEnd = min(a.frameCount, aStart + aExact)
        if exactSourceEnd > aStart {
            for i in aStart..<exactSourceEnd {
                exactPeak = max(exactPeak, abs(Int(a.left[i])), abs(Int(a.right[i])))
            }
            if exactPeak > ceilingCount {
                warnings.append("The untouched part of A already exceeds \(parameters.ceilingDBTP) dBFS at the sample peaks. Those samples stay bit-exact.")
            }
        }
        return RenderedSpan(
            left: left,
            right: right,
            sampleRate: sr,
            aSourceStart: aStart + origin,
            timelineFrames: geometry.outputFrames,
            aExactUntil: aExact,
            bExactFrom: geometry.outputFrames,
            bHandoffSource: geometry.bHandoffSource,
            bShiftSamples: shift.samples,
            measurements: measurements,
            warnings: warnings
        )
    }

    /// Transition region: raw A up to the loop, the rendered swap, then raw B.
    public static func renderExcerpt(
        a: SongAudio,
        b: SongAudio,
        aGrid: BeatGrid,
        bGrid: BeatGrid,
        plan: TransitionPlan,
        parameters: TransitionParameters,
        barsBefore: Int = 16,
        barsAfter: Int = 16,
        stretcher: any TimeStretcher,
        aAnalysis: SongAnalysis? = nil,
        bAnalysis: SongAnalysis? = nil,
        aStems: StemSeparationResult? = nil,
        bStems: StemSeparationResult? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> (left: [Int16], right: [Int16], span: RenderedSpan) {
        guard let loop = plan.loop else {
            throw PlanError(plan.refusal ?? "This transition has no loop.")
        }
        let sr = a.sampleRate
        let loopSample = Math.iround(aGrid.time(loop.startBeat) * sr)
        let lead = Math.iround(Double(max(0, barsBefore) * 4) * aGrid.period * sr)
        let aStart = max(0, loopSample - lead)
        let span = try render(
            a: a,
            b: b,
            aGrid: aGrid,
            bGrid: bGrid,
            plan: plan,
            parameters: parameters,
            aStart: aStart,
            stretcher: stretcher,
            aAnalysis: aAnalysis,
            bAnalysis: bAnalysis,
            aStems: aStems,
            bStems: bStems,
            isCancelled: isCancelled
        )
        if isCancelled() { throw CancellationError() }
        var left: [Int16] = []
        var right: [Int16] = []
        if span.aSourceStart > aStart {
            left.append(contentsOf: a.left[aStart..<span.aSourceStart])
            right.append(contentsOf: a.right[aStart..<span.aSourceStart])
        }
        left.append(contentsOf: span.left)
        right.append(contentsOf: span.right)
        let tail = Math.iround(Double(max(0, barsAfter) * 4) * bGrid.period * sr)
        let b0 = span.bHandoffSource
        let b1 = min(b.frameCount, b0 + tail)
        if b1 > b0 {
            left.append(contentsOf: b.left[b0..<b1])
            right.append(contentsOf: b.right[b0..<b1])
        }
        return (left, right, span)
    }

    private struct Mixed {
        var origin: Int
        var outLeft: [Double]
        var outRight: [Double]
        var aLeft: [Double]
        var aRight: [Double]
        var bLeft: [Double]
        var bRight: [Double]
        var bassMatchDB: Double
        var safetyGainDB: Double
    }

    private static func mix(
        a: SongAudio,
        b: SongAudio,
        aGrid: BeatGrid,
        bGrid: BeatGrid,
        plan: TransitionPlan,
        geometry: TransitionGeometry,
        stretched: StretchedBuffer,
        stretcher: any TimeStretcher,
        lag: Int,
        aAnalysis: SongAnalysis? = nil,
        bAnalysis: SongAnalysis? = nil,
        parameters: TransitionParameters? = nil
    ) throws -> Mixed {
        let sr = geometry.sampleRate
        let context = max(geometry.ditherRamp + 64, Math.iround(sr))
        let origin = max(0, geometry.nAExact - context)
        // The bass-match window reads one bar past the swap, and the zero-phase
        // crossover needs that audio in the buffer even though the file ends at the handoff.
        let measureEnd = Math.iround((geometry.tSwap + 4 * geometry.periodB) * sr) + Math.iround(0.05 * sr)
        let padTail = max(Math.iround(0.5 * sr), measureEnd - geometry.outputFrames)
        let outputCount = geometry.outputFrames - origin
        guard outputCount > 32 else {
            throw PlanError("The rendered window is empty.")
        }
        let filterCount = outputCount + padTail
        let o0 = RampClock.outputTime(
            beat: -geometry.preBeats,
            loopStart: geometry.tR,
            periodA: geometry.periodA,
            periodB: geometry.periodB,
            rampBeats: geometry.rampBeats
        )
        let mo = Math.iround(o0 * sr)
        let entrySample = Math.iround(bGrid.time(plan.entryBeat) * sr)
        let bSourceMin = plan.entryBeat <= 0 ? 0 : max(0, entrySample - Math.iround(0.020 * sr))
        let mTR = geometry.loopStartSample - geometry.aStart
        var aL = [Double](repeating: 0, count: filterCount)
        var aR = [Double](repeating: 0, count: filterCount)
        var bStretched: StretchedBuffer? = nil
        var bLag = 0
        if let bs = geometry.bStretch {
            let bCount = max(0, bs.inputEnd - bs.inputStart)
            var bInL = [Double](repeating: 0, count: bCount)
            var bInR = [Double](repeating: 0, count: bCount)
            for k in 0..<bCount {
                let idx = bs.inputStart + k
                if idx >= 0 && idx < b.frameCount {
                    bInL[k] = Double(b.left[idx]) / 32768.0
                    bInR[k] = Double(b.right[idx]) / 32768.0
                }
            }
            let stretchedB = try stretcher.stretch(
                left: bInL,
                right: bInR,
                sampleRate: sr,
                map: bs.map,
                overallRatio: bs.overallRatio
            )
            // Estimate exact lag between bStretched and native B in the 1.0x post-settle tail
            // so the 20 ms handoff to bit-exact native B is sample-aligned with zero phase jump.
            let winStart = bs.settleEndFrame + Math.iround(0.05 * sr)
            let winEnd = bs.crossfadeStart - Math.iround(0.02 * sr)
            let winLen = winEnd - winStart
            let maxLag = Math.iround(0.015 * sr)
            if winLen > Math.iround(0.2 * sr) {
                let refStart = winStart - geometry.mBExact
                let candStart = winStart - bs.timelineOrigin
                if refStart >= maxLag && refStart + winLen + maxLag < b.frameCount &&
                   candStart >= maxLag && candStart + winLen + maxLag < stretchedB.left.count {
                    var refArr = [Double](repeating: 0, count: winLen + 2 * maxLag)
                    var candArr = [Double](repeating: 0, count: winLen + 2 * maxLag)
                    for k in 0..<refArr.count {
                        let rIdx = refStart - maxLag + k
                        let cIdx = candStart - maxLag + k
                        refArr[k] = Double(b.left[rIdx]) / 32768.0
                        candArr[k] = stretchedB.left[cIdx]
                    }
                    bLag = LatencyEstimator.lag(
                        reference: refArr,
                        candidate: candArr,
                        segStart: maxLag,
                        segEnd: maxLag + winLen,
                        maxLag: maxLag
                    )
                }
            }
            bStretched = stretchedB
        }
        var bL = [Double](repeating: 0, count: filterCount)
        var bR = [Double](repeating: 0, count: filterCount)
        for i in 0..<filterCount {
            let t = origin + i
            let sourceA = geometry.aStart + t
            var originalL = 0.0
            var originalR = 0.0
            if t < mTR + Int(sr.rounded()) && sourceA >= 0 && sourceA < a.frameCount {
                originalL = Double(a.left[sourceA]) / 32768.0
                originalR = Double(a.right[sourceA]) / 32768.0
            }
            let stretchedIndex = t - mo + lag
            var stretchedL = 0.0
            var stretchedR = 0.0
            if stretchedIndex >= 0 && stretchedIndex < stretched.left.count {
                stretchedL = stretched.left[stretchedIndex]
                stretchedR = stretchedIndex < stretched.right.count ? stretched.right[stretchedIndex] : stretchedL
            }
            let blend = crossfade(t, geometry.crossfadeStart, geometry.crossfadeEnd)
            aL[i] = originalL * (1 - blend) + stretchedL * blend
            aR[i] = originalR * (1 - blend) + stretchedR * blend
            if let bs = geometry.bStretch, let sb = bStretched {
                let sIdx = t - bs.timelineOrigin + bLag
                var bsL = 0.0
                var bsR = 0.0
                if sIdx >= 0 && sIdx < sb.left.count {
                    bsL = sb.left[sIdx]
                    bsR = sIdx < sb.right.count ? sb.right[sIdx] : bsL
                }
                let nativeIdx = t - geometry.mBExact
                var natL = 0.0
                var natR = 0.0
                if nativeIdx >= bSourceMin && nativeIdx < b.frameCount {
                    natL = Double(b.left[nativeIdx]) / 32768.0
                    natR = Double(b.right[nativeIdx]) / 32768.0
                }
                let bBlend = crossfade(t, bs.crossfadeStart, bs.crossfadeEnd)
                bL[i] = bsL * (1 - bBlend) + natL * bBlend
                bR[i] = bsR * (1 - bBlend) + natR * bBlend
            } else {
                let sourceB = t - geometry.mB0
                if sourceB >= bSourceMin && sourceB < b.frameCount {
                    bL[i] = Double(b.left[sourceB]) / 32768.0
                    bR[i] = Double(b.right[sourceB]) / 32768.0
                }
            }
        }
        // Optional 64-bit native-rate LR24 low-pass (~300 Hz) on A's looped portion only.
        // Crossfaded smoothly over 40 ms starting at loop entry (mTR) so A before the loop
        // is completely untouched and there is zero click or phase jump (zero-phase LR24).
        if parameters?.aLoopLowpass == true {
            let lpL = Crossover.lowpassLR24(aL, fc: 300.0, sampleRate: sr)
            let lpR = Crossover.lowpassLR24(aR, fc: 300.0, sampleRate: sr)
            let lpFadeSamples = max(1, Math.iround(0.040 * sr))
            let lpStart = mTR
            let lpEnd = mTR + lpFadeSamples
            for i in 0..<filterCount {
                let t = origin + i
                if t >= lpEnd {
                    aL[i] = lpL[i]
                    aR[i] = lpR[i]
                } else if t >= lpStart {
                    let u = Curves.raisedCosine(Double(t), Double(lpStart), Double(lpEnd), 0, 1)
                    aL[i] = aL[i] * (1 - u) + lpL[i] * u
                    aR[i] = aR[i] * (1 - u) + lpR[i] * u
                }
            }
        }
        // Everything above the bass crossover fades as one group, as in v7.
        // The 4 kHz LR24 split is still in the path: mid + high is exactly the
        // residual, so moving 4 kHz does not change the sum. It is the boundary
        // the analysis uses between melody and the top band.
        let aBandsL = Crossover.splitThree(aL, lowHz: geometry.lowHz, highHz: geometry.highHz, sampleRate: sr)
        let aBandsR = Crossover.splitThree(aR, lowHz: geometry.lowHz, highHz: geometry.highHz, sampleRate: sr)
        let bBandsL = Crossover.splitThree(bL, lowHz: geometry.lowHz, highHz: geometry.highHz, sampleRate: sr)
        let bBandsR = Crossover.splitThree(bR, lowHz: geometry.lowHz, highHz: geometry.highHz, sampleRate: sr)
        let aSplitL = (low: aBandsL.low, rest: sum(aBandsL.mid, aBandsL.high))
        let aSplitR = (low: aBandsR.low, rest: sum(aBandsR.mid, aBandsR.high))
        let bSplitL = (low: bBandsL.low, rest: sum(bBandsL.mid, bBandsL.high))
        let bSplitR = (low: bBandsR.low, rest: sum(bBandsR.mid, bBandsR.high))
        let gmatch = bassMatch(
            aLowL: aSplitL.low,
            aLowR: aSplitR.low,
            bLowL: bSplitL.low,
            bLowR: bSplitR.low,
            geometry: geometry,
            origin: origin
        )
        let staggeredExit = (parameters?.staggeredEQExit == true) && geometry.tStaggerEnd != nil && geometry.tStaggerHighEnd != nil
        let tStaggerHighEnd = staggeredExit ? geometry.tStaggerHighEnd : nil
        let tStaggerExitEnd = staggeredExit ? geometry.tStaggerEnd : nil
        let swapKillTime = geometry.tSwap + 0.125 * geometry.periodB
        let phraseEndTime = geometry.tPhraseCutoff.map { max(swapKillTime, $0) } ?? swapKillTime
        let baseEndTime = (parameters?.loopReverseMode == .forwardThenReverse || geometry.manualCutActive)
            ? max(phraseEndTime, geometry.tCut1 + 0.125 * geometry.periodB)
            : phraseEndTime
        let endTime = tStaggerExitEnd.map { max(baseEndTime, $0 + 0.125 * geometry.periodB) } ?? baseEndTime
        let kill = Int(endTime * sr) + 2
        let manualFadeDur = 0.75 * geometry.periodB
        let phraseFadeDur = 4.0 * geometry.periodB
        let aGain = Math.fromDB(geometry.aFaderDB)
        let aFaderStart = geometry.tR
        let aFaderTarget = tStaggerExitEnd ?? geometry.tCut1
        let aFaderEnd = aFaderTarget > geometry.tR + 1e-9 ? aFaderTarget : geometry.tR + geometry.periodB
        let bGain = Math.fromDB(geometry.bGainDB)
        let match = Math.fromDB(gmatch)
        var outL = [Double](repeating: 0, count: outputCount)
        var outR = [Double](repeating: 0, count: outputCount)
        var contribAL = [Double](repeating: 0, count: outputCount)
        var contribAR = [Double](repeating: 0, count: outputCount)
        var contribBL = [Double](repeating: 0, count: outputCount)
        var contribBR = [Double](repeating: 0, count: outputCount)
        let halfSwap = 0.125 * geometry.periodB
        let thresholds = (parameters ?? TransitionParameters()).thresholds
        let teaserOff = parameters?.teaserDisabled == true
        let drumTease: DrumTease.Plan? = teaserOff ? nil : bAnalysis.flatMap {
            DrumTease.plan(
                bAnalysis: $0,
                bFrameCount: b.frameCount,
                plan: plan,
                geometry: geometry,
                thresholds: thresholds,
                bAudio: b
            )
        }
        let hasDrumTease = (drumTease?.isDrumTease == true)
        // Check adaptively whether B's opening bars actually have drums so we only duck A's
        // percussive component when drums genuinely overlap (never needlessly ducking A's drums
        // during a drumless melody tease).
        let bIntroHasPercussion: Bool = {
            guard let bAnalysis else { return false }
            return DrumTease.openingHasDrums(
                bAnalysis: bAnalysis,
                entryBeat: plan.entryBeat,
                thresholds: thresholds,
                windowBeats: 16
            )
        }()
        let reverseMode: LoopReverseMode = (parameters?.loopDisabled == true) ? .off : (parameters?.loopReverseMode ?? .off)
        let reverseFadeActive = (reverseMode != .off) && (parameters?.reverseLoopFadeToCut == true)
        let tReverseCycleStart = RampClock.outputTime(
            beat: geometry.loopBeats,
            loopStart: geometry.tR,
            periodA: geometry.periodA,
            periodB: geometry.periodB,
            rampBeats: geometry.rampBeats
        )
        let reverseFadeStart: Double
        if reverseMode == .forwardThenReverse && geometry.tCut1 > tReverseCycleStart + 1e-9 {
            reverseFadeStart = tReverseCycleStart
        } else {
            reverseFadeStart = geometry.tR
        }
        let reverseFadeEnd = geometry.tCut1 > reverseFadeStart + 1e-9 ? geometry.tCut1 : reverseFadeStart + geometry.periodB
        let melodicCut = plan.melodicClashCut && !geometry.manualCutActive && plan.vocalGuard == nil && !reverseFadeActive && !staggeredExit
        let echoOffsetBeats = (parameters ?? TransitionParameters()).echoCutOffsetBeats
        let minEchoCut = max(Double(geometry.nAExact) / sr, geometry.tB0 - 8.0 * geometry.periodB)
        let maxEchoCut = min(Double(geometry.nBExact) / sr - 0.1 * geometry.periodB, geometry.tSwap - 0.1 * geometry.periodB)
        let tEchoCut = min(max(geometry.tB0 + echoOffsetBeats * geometry.periodB, minEchoCut), maxEchoCut)
        let echoCutRamp = EchoOut.cutRampBeats * geometry.periodB
        let bRestFadeStart = melodicCut ? tEchoCut : geometry.tB0
        let bRestFadeEnd = melodicCut
            ? min(geometry.tSwap, tEchoCut + 0.15 * geometry.periodB)
            : min(geometry.tSwap, geometry.tB0 + 4 * geometry.periodB)
        let tMidHit = min(geometry.tSwap, max(geometry.tB0, geometry.tCut1 + geometry.periodB))
        let baseMidFadeEnd = min(geometry.tSwap, max(tMidHit + 8 * geometry.periodB, geometry.tB0 + 16 * geometry.periodB))
        let aMidFadeEnd = reverseMode == .forwardThenReverse ? max(baseMidFadeEnd, geometry.tCut1) : baseMidFadeEnd
        let postFadeSpan = max(4 * geometry.periodB, aMidFadeEnd - geometry.tB0)
        let earlyMidFadeStart = max(geometry.tR, geometry.tB0 - min(16 * geometry.periodB, postFadeSpan))

        // Pure-DSP Double-precision stereo HPSS on A_rest over the active drum-handoff window only.
        // Because aProcessed = aRest - (1 - aPercGain) * aPerc, it is bit-exact when aPercGain == 1.0
        // and leaves 100% of A's harmonic/vocal/melodic glide-out untouched while clearing drum clashes.
        let duckAPerc = (hasDrumTease || bIntroHasPercussion)
        let percDuckStart = hasDrumTease ? drumTease!.teaseStartTime : geometry.tB0
        let percDuckPostEnd = min(geometry.tSwap, geometry.tB0 + 3.0 * geometry.periodB)
        var aPercWinStart = 0
        var aPercL: [Double] = []
        var aPercR: [Double] = []
        var aPercMidL: [Double] = []
        var aPercMidR: [Double] = []
        if duckAPerc {
            let pad = Math.iround(0.5 * sr)
            let w0 = max(0, Math.iround(percDuckStart * sr) - origin - pad)
            let hpssEnd = max(max(aMidFadeEnd, geometry.tPhraseCutoff ?? aMidFadeEnd), tStaggerExitEnd ?? aMidFadeEnd)
            let w1 = min(outputCount, Math.iround(hpssEnd * sr) - origin + pad)
            if w1 - w0 > 2048 {
                aPercWinStart = w0
                let stft = STFT(nFFT: 2048, hop: 512)
                let sliceL = Array(aSplitL.rest[w0..<w1])
                let sliceR = Array(aSplitR.rest[w0..<w1])
                let len = w1 - w0
                aPercL = stft.synthesize(HPSS.separate(stft.analyze(sliceL), margin: 1.0, power: 2.0, kernel: 17).percussive, length: len)
                aPercR = stft.synthesize(HPSS.separate(stft.analyze(sliceR), margin: 1.0, power: 2.0, kernel: 17).percussive, length: len)
                if staggeredExit {
                    let highCut = max(geometry.lowHz, geometry.highHz)
                    aPercMidL = Crossover.lowpassLR24(aPercL, fc: highCut, sampleRate: sr)
                    aPercMidR = Crossover.lowpassLR24(aPercR, fc: highCut, sampleRate: sr)
                }
            }
        }

        for i in 0..<outputCount {
            let tIndex = origin + i
            let time = Double(tIndex) / sr
            let ride = Curves.raisedCosine(
                time,
                geometry.tSwap - 6 * geometry.periodB,
                geometry.tSwap - 4 * geometry.periodB,
                1,
                match
            )
            let aLowGain = ride * Curves.equalPowerOut(time, geometry.tSwap - halfSwap, geometry.tSwap + halfSwap)
            // EQ / phrase-end transition for A's mids and highs:
            // - Manual aCutFinishBeat: smooth equal-power fade-out onto tCut1.
            // - Automatic phrase-end cutoff: keep A's vocal/melodic phrase natural (gentle glide
            //   to 0.85) until 1 bar (4 beats) before the target downbeat, then smooth raised-cosine
            //   fade-out ending cleanly on the downbeat.
            // - Otherwise: gradual raised-cosine S-curve fade-out over up to 8 bars (32 beats,
            //   clamped to >= tR) extending into B (aMidFadeEnd, up to tB0 + 12 beats or tSwap),
            //   so A's voice/midrange tapers gently into silence while keeping A's bass solid until tSwap.
            let aRestGain: Double
            if reverseFadeActive {
                aRestGain = 1.0
            } else if geometry.manualCutActive {
                let fadeStart = max(geometry.tB0, geometry.tCut1 - manualFadeDur)
                aRestGain = Curves.equalPowerOut(time, fadeStart, geometry.tCut1)
            } else if melodicCut {
                aRestGain = Curves.raisedCosine(time, tEchoCut, tEchoCut + echoCutRamp, 1.0, 0.0)
            } else if let tCutoff = geometry.tPhraseCutoff {
                let fadeStart = max(geometry.tB0, tCutoff - phraseFadeDur)
                if fadeStart > geometry.tB0 {
                    if time < fadeStart {
                        aRestGain = Curves.raisedCosine(time, geometry.tB0, fadeStart, 1.0, 0.85)
                    } else {
                        aRestGain = Curves.raisedCosine(time, fadeStart, tCutoff, 0.85, 0.0)
                    }
                } else {
                    aRestGain = Curves.raisedCosine(time, geometry.tB0, tCutoff, 1.0, 0.0)
                }
            } else {
                aRestGain = Curves.equalPowerOut(time, earlyMidFadeStart, aMidFadeEnd)
            }
            // A-fader: smooth channel-fader pull from Ramp (tR) to Cut (tCut1) or staggered exit end.
            let fader = Curves.raisedCosine(time, aFaderStart, aFaderEnd, 1, aGain)
            let reverseFade = reverseFadeActive
                ? Curves.raisedCosine(time, reverseFadeStart, reverseFadeEnd, 1.0, 0.0)
                : 1.0
            var al: Double
            var ar: Double
            if let tHighEnd = tStaggerHighEnd, let tExit = tStaggerExitEnd {
                // Staggered 3-band Track A exit (Bass -> Highs -> Mids):
                // Low swaps out at tSwap; High clears first [tSwap, tHighEnd]; Mid lingers and fades [tHighEnd, tExit].
                let aHighGain = reverseFadeActive ? 1.0 : Curves.raisedCosine(time, geometry.tSwap, tHighEnd, 1.0, 0.0)
                let aMidGain = reverseFadeActive ? 1.0 : Curves.raisedCosine(time, tHighEnd, tExit, 1.0, 0.0)
                var aMidLVal = aBandsL.mid[i]
                var aMidRVal = aBandsR.mid[i]
                var aHighLVal = aBandsL.high[i]
                var aHighRVal = aBandsR.high[i]
                if !aPercL.isEmpty && time > percDuckStart {
                    let pIdx = i - aPercWinStart
                    if pIdx >= 0 && pIdx < aPercL.count {
                        let aPercGain: Double
                        if hasDrumTease, let tease = drumTease {
                            if time <= geometry.tB0 {
                                aPercGain = Curves.raisedCosine(time, tease.teaseStartTime, geometry.tB0, 1.0, 0.35)
                            } else {
                                aPercGain = Curves.raisedCosine(time, geometry.tB0, percDuckPostEnd, 0.35, 0.0)
                            }
                        } else {
                            aPercGain = Curves.raisedCosine(time, geometry.tB0, percDuckPostEnd, 1.0, 0.0)
                        }
                        let sub = 1.0 - aPercGain
                        let pMidL = aPercMidL[pIdx]
                        let pMidR = aPercMidR[pIdx]
                        aMidLVal -= sub * pMidL
                        aMidRVal -= sub * pMidR
                        aHighLVal -= sub * (aPercL[pIdx] - pMidL)
                        aHighRVal -= sub * (aPercR[pIdx] - pMidR)
                    }
                }
                al = (aSplitL.low[i] * aLowGain + (aMidLVal * aMidGain + aHighLVal * aHighGain) * fader) * reverseFade
                ar = (aSplitR.low[i] * aLowGain + (aMidRVal * aMidGain + aHighRVal * aHighGain) * fader) * reverseFade
            } else {
                var aRestLVal = aSplitL.rest[i]
                var aRestRVal = aSplitR.rest[i]
                if !aPercL.isEmpty && time > percDuckStart {
                    let pIdx = i - aPercWinStart
                    if pIdx >= 0 && pIdx < aPercL.count {
                        let aPercGain: Double
                        if hasDrumTease, let tease = drumTease {
                            if time <= geometry.tB0 {
                                aPercGain = Curves.raisedCosine(time, tease.teaseStartTime, geometry.tB0, 1.0, 0.35)
                            } else {
                                aPercGain = Curves.raisedCosine(time, geometry.tB0, percDuckPostEnd, 0.35, 0.0)
                            }
                        } else {
                            aPercGain = Curves.raisedCosine(time, geometry.tB0, percDuckPostEnd, 1.0, 0.0)
                        }
                        let sub = 1.0 - aPercGain
                        aRestLVal -= sub * aPercL[pIdx]
                        aRestRVal -= sub * aPercR[pIdx]
                    }
                }
                al = (aSplitL.low[i] * aLowGain + aRestLVal * aRestGain * fader) * reverseFade
                ar = (aSplitR.low[i] * aLowGain + aRestRVal * aRestGain * fader) * reverseFade
            }
            if tIndex < geometry.nAExact {
                al = aL[i]
                ar = aR[i]
            }
            if tIndex >= kill {
                al = 0
                ar = 0
            }
            let bLowGain = time < geometry.tSwap - halfSwap
                ? 0
                : Curves.equalPowerIn(time, geometry.tSwap - halfSwap, geometry.tSwap + halfSwap)
            let bHighGain = Curves.equalPowerIn(time, bRestFadeStart, bRestFadeEnd)
            let bMidGain: Double
            if let revealStart = geometry.tBMidRevealStart, let revealEnd = geometry.tBMidRevealEnd {
                bMidGain = Curves.equalPowerIn(time, revealStart, revealEnd)
            } else {
                bMidGain = bHighGain
            }
            var bl = (bBandsL.low[i] * bLowGain + bBandsL.mid[i] * bMidGain + bBandsL.high[i] * bHighGain) * bGain
            var br = (bBandsR.low[i] * bLowGain + bBandsR.mid[i] * bMidGain + bBandsR.high[i] * bHighGain) * bGain
            if tIndex >= geometry.nBExact {
                bl = bL[i]
                br = bR[i]
            }
            if let bs = geometry.bStretch {
                if tIndex < max(0, bs.timelineOrigin) {
                    bl = 0
                    br = 0
                }
            } else if tIndex < max(0, geometry.mB0) || (tIndex - geometry.mB0) < bSourceMin {
                bl = 0
                br = 0
            }
            contribAL[i] = al
            contribAR[i] = ar
            contribBL[i] = bl
            contribBR[i] = br
            outL[i] = al + bl
            outR[i] = ar + br
        }
        if melodicCut {
            EchoOut.apply(
                aRestLeft: aSplitL.rest,
                aRestRight: aSplitR.rest,
                origin: origin,
                outputCount: outputCount,
                sampleRate: sr,
                tCut: tEchoCut,
                periodB: geometry.periodB,
                aGain: aGain,
                nAExact: geometry.nAExact,
                nBExact: geometry.nBExact,
                outLeft: &outL,
                outRight: &outR,
                contribAL: &contribAL,
                contribAR: &contribAR
            )
        }
        if let drumTease {
            DrumTease.apply(
                drumTease,
                b: b,
                bGrid: bGrid,
                transitionPlan: plan,
                geometry: geometry,
                stretcher: stretcher,
                origin: origin,
                outLeft: &outL,
                outRight: &outR,
                contribBL: &contribBL,
                contribBR: &contribBR,
                bGain: bGain,
                aRefLeft: aSplitL.rest,
                aRefRight: aSplitR.rest,
                bRefLeft: bSplitL.rest
            )
        }
        let synthTease: SynthTease.Plan? = teaserOff ? nil : bAnalysis.flatMap {
            SynthTease.plan(
                bAnalysis: $0,
                bAudio: b,
                plan: plan,
                geometry: geometry,
                tCut: melodicCut ? tEchoCut : geometry.tB0,
                echoOffsetBeats: melodicCut ? echoOffsetBeats : 0.0,
                hasDrumTease: hasDrumTease,
                isMelodyTease: drumTease?.isMelodyTease == true
            )
        }
        if let synthTease {
            SynthTease.apply(
                synthTease,
                b: b,
                bGrid: bGrid,
                geometry: geometry,
                stretcher: stretcher,
                origin: origin,
                outLeft: &outL,
                outRight: &outR,
                contribAL: &contribAL,
                contribAR: &contribAR,
                contribBL: &contribBL,
                contribBR: &contribBR,
                aGain: aGain,
                bGain: bGain,
                aRefLeft: aSplitL.rest,
                aRefRight: aSplitR.rest
            )
        }
        if let aAnalysis, let bAnalysis, drumTease?.isMelodyTease != true, !melodicCut, synthTease == nil, !teaserOff {
            let teaser = BrightTeaser.plan(
                aAnalysis: aAnalysis,
                bAnalysis: bAnalysis,
                plan: plan,
                geometry: geometry,
                thresholds: (parameters ?? TransitionParameters()).thresholds
            )
            if !teaser.clips.isEmpty {
                BrightTeaser.apply(
                    teaser,
                    b: b,
                    bGrid: bGrid,
                    geometry: geometry,
                    origin: origin,
                    outLeft: &outL,
                    outRight: &outR,
                    bGain: bGain
                )
            }
        }
        let safety = safetyGain(
            left: outL,
            right: outR,
            ceilingDB: geometry.ceilingDBTP,
            from: max(0, max(0, geometry.nAExact - geometry.ditherRamp) - origin),
            until: outputCount
        )
        let aExact = max(0, geometry.nAExact - geometry.ditherRamp)
        if safety < 0.999999 {
            for i in 0..<outputCount {
                let gain = safetyCurve(
                    timeline: origin + i,
                    safety: safety,
                    exactUntil: aExact,
                    processedFrom: geometry.nAExact,
                    processedUntil: geometry.nBExact,
                    ramp: geometry.ditherRamp
                )
                outL[i] *= gain
                outR[i] *= gain
                contribAL[i] *= gain
                contribAR[i] *= gain
                contribBL[i] *= gain
                contribBR[i] *= gain
            }
        }
        return Mixed(
            origin: origin,
            outLeft: outL,
            outRight: outR,
            aLeft: contribAL,
            aRight: contribAR,
            bLeft: contribBL,
            bRight: contribBR,
            bassMatchDB: gmatch,
            safetyGainDB: 20 * log10(max(safety, 1e-12))
        )
    }

    private static func measure(rendered: Mixed, geometry: TransitionGeometry, shiftSamples: Int) -> MixMeasurements {
        let sr = geometry.sampleRate
        let origin = rendered.origin
        func slice(_ left: [Double], _ right: [Double], _ t0: Double, _ t1: Double) -> [Double] {
            let a = Math.iround(t0 * sr) - origin
            let b = Math.iround(t1 * sr) - origin
            let lo = max(0, min(a, b))
            let hi = min(left.count, max(a, b))
            guard hi - lo > 8 else { return [] }
            var mono = [Double](repeating: 0, count: hi - lo)
            for i in 0..<(hi - lo) {
                mono[i] = 0.5 * (left[lo + i] + right[lo + i])
            }
            return mono
        }
        let melodic = OverlapMeter.harmonicOverlap(
            a: slice(rendered.aLeft, rendered.aRight, geometry.tB0, geometry.tSwap),
            b: slice(rendered.bLeft, rendered.bRight, geometry.tB0, geometry.tSwap),
            sampleRate: sr,
            lowHz: 300,
            highHz: 4000
        )
        let humming = OverlapMeter.harmonicOverlap(
            a: slice(rendered.aLeft, rendered.aRight, geometry.tB0, geometry.tSwap),
            b: slice(rendered.bLeft, rendered.bRight, geometry.tB0, geometry.tSwap),
            sampleRate: sr,
            lowHz: 200,
            highHz: 1500
        )
        let mix = slice(rendered.outLeft, rendered.outRight, geometry.tSwap - 4 * geometry.periodB, geometry.tSwap + 4 * geometry.periodB)
        let swapInSlice = 4 * geometry.periodB
        let bassStep = OverlapMeter.bassStepDB(
            mix: mix,
            sampleRate: sr,
            swapTime: swapInSlice,
            beatPeriod: geometry.periodB
        )
        var peak = 0.0
        for i in 0..<rendered.outLeft.count {
            peak = max(peak, abs(rendered.outLeft[i]), abs(rendered.outRight[i]))
        }
        let aExact = max(0, geometry.nAExact - geometry.ditherRamp)
        return MixMeasurements(
            melodicOverlapSeconds: melodic.within6dB,
            melodicLevelOverlapSeconds: melodic.atMelodicLevel,
            hummingWithin6dBSeconds: humming.within6dB,
            bassStepDB: bassStep,
            truePeakDBTP: TruePeak.decibels(left: rendered.outLeft, right: rendered.outRight),
            samplePeakDBFS: 20 * log10(max(peak, 1e-12)),
            safetyGainDB: rendered.safetyGainDB,
            bassMatchDB: rendered.bassMatchDB,
            aExactSeconds: Double(aExact) / sr,
            bExactFromSeconds: Double(geometry.outputFrames) / sr,
            bShiftMilliseconds: Double(shiftSamples) / sr * 1000
        )
    }

    private static func bassMatch(
        aLowL: [Double],
        aLowR: [Double],
        bLowL: [Double],
        bLowR: [Double],
        geometry: TransitionGeometry,
        origin: Int
    ) -> Double {
        let sr = geometry.sampleRate
        func level(_ l: [Double], _ r: [Double], _ t0: Double, _ t1: Double) -> Double {
            let a = Math.iround(t0 * sr) - origin
            let b = Math.iround(t1 * sr) - origin
            let lo = max(0, a)
            let hi = min(l.count, b)
            guard hi - lo > 16 else { return -120 }
            var mono = [Double](repeating: 0, count: hi - lo)
            for i in 0..<(hi - lo) { mono[i] = 0.5 * (l[lo + i] + r[lo + i]) }
            let band = Crossover.bassMeter(mono, sampleRate: sr)
            return 20 * log10(Math.rms(band) + 1e-12)
        }
        let la = level(aLowL, aLowR, geometry.tSwap - 4 * geometry.periodB, geometry.tSwap)
        let lb = level(bLowL, bLowR, geometry.tSwap, geometry.tSwap + 4 * geometry.periodB)
        return MixGains.bassMatchDB(levelA: la, levelB: lb, faderDB: 0.0)
    }

    private static func safetyGain(
        left: [Double],
        right: [Double],
        ceilingDB: Double,
        from: Int,
        until: Int
    ) -> Double {
        let lo = max(0, min(from, left.count))
        let hi = max(lo, min(until, left.count))
        guard hi - lo > 8 else { return 1 }
        let peak = TruePeak.linear(
            left: Array(left[lo..<hi]),
            right: Array(right[lo..<hi])
        )
        let ceiling = Math.fromDB(ceilingDB)
        if peak <= ceiling || peak < 1e-9 { return 1 }
        return ceiling / peak
    }

    private static func sum(_ a: [Double], _ b: [Double]) -> [Double] {
        var out = [Double](repeating: 0, count: min(a.count, b.count))
        for i in 0..<out.count { out[i] = a[i] + b[i] }
        return out
    }

    private static func safetyCurve(
        timeline: Int,
        safety: Double,
        exactUntil: Int,
        processedFrom: Int,
        processedUntil: Int,
        ramp: Int
    ) -> Double {
        if timeline < exactUntil { return 1 }
        if timeline < processedFrom {
            let span = max(1, processedFrom - exactUntil)
            let u = Double(timeline - exactUntil) / Double(span)
            return 1 + (safety - 1) * u
        }
        if timeline < processedUntil { return safety }
        if timeline < processedUntil + ramp {
            let u = Double(timeline - processedUntil) / Double(max(1, ramp))
            return safety + (1 - safety) * u
        }
        return 1
    }

    private static func crossfade(_ index: Int, _ start: Int, _ end: Int) -> Double {
        if end <= start { return index >= end ? 1 : 0 }
        if index <= start { return 0 }
        if index >= end { return 1 }
        return Double(index - start) / Double(end - start)
    }

    private static func measureShift(
        a: SongAudio,
        b: SongAudio,
        aGrid: BeatGrid,
        bGrid: BeatGrid,
        loop: LoopPick,
        entry: Int,
        swap: Int
    ) -> (samples: Int, clamped: Bool) {
        let aTimes = (0..<loop.lengthBeats).map { aGrid.time(loop.startBeat + $0) }
        let bCount = max(4, min(32, swap - entry))
        let bTimes = (0..<bCount).map { bGrid.time(entry + $0) }
        return OnsetAlignment.sampleShift(
            aMono: a.mono(),
            aSampleRate: a.sampleRate,
            aBeatTimes: aTimes,
            bMono: b.mono(),
            bSampleRate: b.sampleRate,
            bBeatTimes: bTimes
        )
    }

    private static func stretchLag(reference: [Double], candidate: [Double], geometry: TransitionGeometry) -> Int {
        let sr = geometry.sampleRate
        let pre = geometry.loopStartSample - geometry.x0
        let start = min(Math.iround(0.2 * sr), max(0, pre / 4))
        let end = min(Math.iround(3.2 * sr), pre - Math.iround(0.05 * sr))
        guard end - start > Math.iround(0.3 * sr) else { return 0 }
        return LatencyEstimator.lag(
            reference: reference,
            candidate: candidate,
            segStart: start,
            segEnd: end,
            maxLag: Math.iround(0.0125 * sr)
        )
    }
}

enum LoopAssembler {
    /// Half of the splice, in samples. About 4 ms, and never more than a quarter of the loop.
    static func crossfadeHalf(sampleRate: Double, loopLength: Int) -> Int {
        let half = max(8, Math.iround(0.004 * sampleRate))
        return min(half, max(1, loopLength / 4))
    }

    /// Sample-exact repeats of the loop, with a steep Hann splice at each wrap.
    /// wIn + wOut is 1, so identical samples on both sides stay at their own level.
    static func assemble(
        aLeft: [Int16],
        aRight: [Int16],
        geometry: TransitionGeometry,
        reverseMode: LoopReverseMode = .off
    ) -> (left: [Double], right: [Double]) {
        assembleCore(
            readLeft: { pcm(aLeft, $0) },
            readRight: { pcm(aRight, $0) },
            sourceCount: min(aLeft.count, aRight.count),
            geometry: geometry,
            reverseMode: reverseMode
        )
    }

    /// Sample-exact repeats of the loop for Float32 stereo stem buffers, keeping full 64-bit Double
    /// precision with zero Int16 quantization.
    static func assemble(
        aLeft: [Float],
        aRight: [Float],
        geometry: TransitionGeometry,
        reverseMode: LoopReverseMode = .off
    ) -> (left: [Double], right: [Double]) {
        assembleCore(
            readLeft: { index in
                (index >= 0 && index < aLeft.count) ? Double(aLeft[index]) : 0.0
            },
            readRight: { index in
                (index >= 0 && index < aRight.count) ? Double(aRight[index]) : 0.0
            },
            sourceCount: min(aLeft.count, aRight.count),
            geometry: geometry,
            reverseMode: reverseMode
        )
    }

    /// Applies Track A's per-stem 64-bit subtractive raised-cosine fade-out directly on the
    /// assembled loop timeline (after LoopAssembler.assemble, before Rubber Band stretching).
    /// Each muted stem is assembled with the exact same geometry and reverseMode, then subtracted
    /// along one continuous raised-cosine curve from fadeStart so loop seams never re-trigger the fade.
    static func applyTrackAStemFades(
        assembledLeft: inout [Double],
        assembledRight: inout [Double],
        stemsA: StemSeparationResult,
        maskA: StemMask,
        fades: StemFadeSettings?,
        beatDurationSeconds: Double,
        geometry: TransitionGeometry,
        reverseMode: LoopReverseMode,
        defaultFadeFrames: Int
    ) {
        guard maskA.anyMuted,
              abs(stemsA.sampleRate - geometry.sampleRate) < 1.0
        else { return }
        let assembledCount = min(assembledLeft.count, assembledRight.count)
        guard assembledCount > 0 else { return }

        let assembledLoopStart = max(0, min(assembledCount, geometry.loopStartSample - geometry.x0))
        let defaultFade = max(1, defaultFadeFrames)
        let beatSec = max(0.05, beatDurationSeconds)

        for kind in StemKind.allCases where !maskA[kind] {
            guard let buf = stemsA.stems[kind] else { continue }
            let assembledStem = Self.assemble(
                aLeft: buf.left,
                aRight: buf.right,
                geometry: geometry,
                reverseMode: reverseMode
            )
            let stemFade = fades?[kind] ?? .defaultFast
            let isBeatFade = stemFade.fadeOutBeats > 1e-6
            let fadeStart = isBeatFade
                ? assembledLoopStart
                : max(0, assembledLoopStart - defaultFade)
            guard fadeStart < assembledCount else { continue }

            let rawFadeOut = isBeatFade
                ? max(1, Math.iround(stemFade.fadeOutBeats * beatSec * geometry.sampleRate))
                : defaultFade
            let fadeOutFrames = min(rawFadeOut, assembledCount - fadeStart)
            let fadeEnd = fadeStart + fadeOutFrames
            let limit = min(assembledCount, assembledStem.left.count, assembledStem.right.count)

            for i in fadeStart..<limit {
                let muteDepth: Double
                if i < fadeEnd {
                    let t = Double(i - fadeStart) / Double(fadeOutFrames)
                    muteDepth = 0.5 - 0.5 * cos(Double.pi * t)
                } else {
                    muteDepth = 1.0
                }
                assembledLeft[i] -= assembledStem.left[i] * muteDepth
                assembledRight[i] -= assembledStem.right[i] * muteDepth
            }
        }
    }

    private static func assembleCore(
        readLeft: (Int) -> Double,
        readRight: (Int) -> Double,
        sourceCount: Int,
        geometry: TransitionGeometry,
        reverseMode: LoopReverseMode
    ) -> (left: [Double], right: [Double]) {
        let x0 = geometry.x0
        let ls = geometry.loopStartSample
        let le = geometry.loopEndSample
        let length = geometry.loopLength
        let passes = max(1, geometry.passes)
        let h = Self.crossfadeHalf(sampleRate: geometry.sampleRate, loopLength: length)
        let tailLen = max(geometry.tailSamples, h + 8)
        var left: [Double] = []
        var right: [Double] = []
        func take(_ from: Int, _ to: Int) {
            for index in from..<to {
                left.append(readLeft(index))
                right.append(readRight(index))
            }
        }
        if geometry.loopDisabled {
            // Straight blend: pass Track A contiguously with zero loop wraps or splices.
            // If Track A ends before the transition finishes, fade smoothly to silence at sourceCount
            // and zero-pad the remaining tail so Rubber Band stays click-free and within bounds.
            let lastMapInput = geometry.map.last?.inputFrame ?? max(0, le - x0)
            let totalNeeded = max(max(0, ls - x0) + 64, lastMapInput + tailLen)
            let srcEnd = x0 + totalNeeded
            left.reserveCapacity(totalNeeded)
            right.reserveCapacity(totalNeeded)
            take(x0, srcEnd)
            if srcEnd > sourceCount && sourceCount > x0 {
                let endIdx = min(left.count, sourceCount - x0)
                let minFadeOrigin = max(0, ls - x0)
                let available = max(0, endIdx - minFadeOrigin)
                let fadeLen = min(Math.iround(0.050 * geometry.sampleRate), available)
                if fadeLen > 1 {
                    let fadeStart = endIdx - fadeLen
                    for j in 0..<fadeLen {
                        let u = (Double(j) + 0.5) / Double(fadeLen)
                        let gain = 0.5 * (1.0 + cos(Double.pi * u))
                        left[fadeStart + j] *= gain
                        right[fadeStart + j] *= gain
                    }
                }
            }
            return (left, right)
        }
        func appendReversedCycle() {
            for j in 0..<length {
                let src = le - 1 - j
                left.append(readLeft(src))
                right.append(readRight(src))
            }
        }
        switch reverseMode {
        case .off:
            take(x0, le)
            if passes > 1 {
                for _ in 0..<(passes - 1) { take(ls, le) }
            }
            take(ls, ls + tailLen)
            guard h > 0 else { return (left, right) }
            for k in 0..<passes {
                let seam = (le - x0) + k * length
                let start = seam - h
                for i in 0..<(2 * h) {
                    let dest = start + i
                    guard dest >= 0, dest < left.count else { continue }
                    let rel = i - h
                    let u = (Double(i) + 0.5) / Double(2 * h)
                    let wIn = 0.5 * (1 - cos(Double.pi * u))
                    let wOut = 1 - wIn
                    left[dest] = readLeft(le + rel) * wOut + readLeft(ls + rel) * wIn
                    right[dest] = readRight(le + rel) * wOut + readRight(ls + rel) * wIn
                }
            }
            return (left, right)

        case .reverse:
            // Reverse every loop cycle; keep pre-loop lead-in forward so nAExact and stretchLag stay bit-exact.
            take(x0, ls)
            for _ in 0..<passes {
                appendReversedCycle()
            }
            if length > 0 {
                for j in 0..<tailLen {
                    let src = le - 1 - (j % length)
                    left.append(readLeft(src))
                    right.append(readRight(src))
                }
            }
            guard h > 0 else { return (left, right) }
            let entrySeam = ls - x0
            for i in 0..<(2 * h) {
                let dest = entrySeam - h + i
                guard dest >= 0, dest < left.count else { continue }
                let rel = i - h
                let u = (Double(i) + 0.5) / Double(2 * h)
                let wIn = 0.5 * (1 - cos(Double.pi * u))
                let wOut = 1 - wIn
                left[dest] = readLeft(ls + rel) * wOut + readLeft(le - 1 - rel) * wIn
                right[dest] = readRight(ls + rel) * wOut + readRight(le - 1 - rel) * wIn
            }
            for k in 0..<passes {
                let seam = (le - x0) + k * length
                let start = seam - h
                for i in 0..<(2 * h) {
                    let dest = start + i
                    guard dest >= 0, dest < left.count else { continue }
                    let rel = i - h
                    let u = (Double(i) + 0.5) / Double(2 * h)
                    let wIn = 0.5 * (1 - cos(Double.pi * u))
                    let wOut = 1 - wIn
                    left[dest] = readLeft(ls - 1 - rel) * wOut + readLeft(le - 1 - rel) * wIn
                    right[dest] = readRight(ls - 1 - rel) * wOut + readRight(le - 1 - rel) * wIn
                }
            }
            return (left, right)

        case .forwardThenReverse:
            // Cycle 0 forward (contiguous with x0..<ls), cycle 1 reversed, alternating forward/reverse.
            take(x0, ls)
            for c in 0..<passes {
                if c % 2 == 0 {
                    take(ls, le)
                } else {
                    appendReversedCycle()
                }
            }
            if length > 0 {
                if passes % 2 == 0 {
                    for j in 0..<tailLen {
                        let src = ls + (j % length)
                        left.append(readLeft(src))
                        right.append(readRight(src))
                    }
                } else {
                    for j in 0..<tailLen {
                        let src = le - 1 - (j % length)
                        left.append(readLeft(src))
                        right.append(readRight(src))
                    }
                }
            }
            guard h > 0 else { return (left, right) }
            // Entry seam at ls - x0 is already sample-contiguous (forward -> forward).
            // Crossfade every alternating seam between forward and reversed cycles.
            for k in 0..<passes {
                let seam = (le - x0) + k * length
                let start = seam - h
                let fwdToRev = (k % 2 == 0)
                for i in 0..<(2 * h) {
                    let dest = start + i
                    guard dest >= 0, dest < left.count else { continue }
                    let rel = i - h
                    let u = (Double(i) + 0.5) / Double(2 * h)
                    let wIn = 0.5 * (1 - cos(Double.pi * u))
                    let wOut = 1 - wIn
                    if fwdToRev {
                        left[dest] = readLeft(le + rel) * wOut + readLeft(le - 1 - rel) * wIn
                        right[dest] = readRight(le + rel) * wOut + readRight(le - 1 - rel) * wIn
                    } else {
                        left[dest] = readLeft(ls - 1 - rel) * wOut + readLeft(ls + rel) * wIn
                        right[dest] = readRight(ls - 1 - rel) * wOut + readRight(ls + rel) * wIn
                    }
                }
            }
            return (left, right)
        }
    }

    private static func pcm(_ channel: [Int16], _ index: Int) -> Double {
        if index < 0 || index >= channel.count { return 0 }
        return Double(channel[index]) / 32768.0
    }
}

/// Short, beat-aligned previews of B's bright instruments, placed before B enters.
///
/// Used only when the outgoing song's transition section (loop start until B enters)
/// is rhythm-only by the existing beat classification, and B has bright instruments
/// early (tonal beats whose harmonic energy above 4 kHz is near B's own strong level).
/// Each clip is B audio above the bass crossover, copied sample for sample (no
/// stretching, no resampling), starting on a beat of the output clock, with short
/// raised-cosine fades at both edges. The clip level rises toward B's entry.
enum BrightTeaser {
    public struct Clip: Sendable {
        /// Output-clock beat, counted from the loop start.
        public var beat: Int
        /// Start on the output clock, seconds.
        public var outputStart: Double
        /// Start in B's file, seconds.
        public var sourceStart: Double
        public var lengthSeconds: Double
        /// Target clip RMS relative to the surrounding mix RMS, dB.
        public var gainDB: Double
    }

    public struct Plan: Sendable {
        public var applies = false
        public var reason = ""
        public var outgoingRhythmFraction = 0.0
        public var incomingBrightFraction = 0.0
        public var clips: [Clip] = []
    }

    static let windowBeats = 16
    static let stepBeats = 2
    /// Clip level relative to the surrounding mix (RMS): first clip well under it, last clip closer.
    static let firstRelativeDB = -16.0
    static let lastRelativeDB = -6.0
    /// Largest boost applied to a quiet excerpt.
    static let maxBoostDB = 36.0
    static let maxTempoDifference = 0.08
    static let rhythmOnlyLimit = 0.25
    static let brightLimit = 0.5

    static func percentile(_ values: [Double], _ q: Double) -> Double {
        let s = values.sorted()
        guard !s.isEmpty else { return 0 }
        let x = q / 100 * Double(s.count - 1)
        let i = Int(x)
        let f = x - Double(i)
        return i + 1 < s.count ? s[i] + (s[i + 1] - s[i]) * f : s[i]
    }

    static func plan(
        aAnalysis: SongAnalysis,
        bAnalysis: SongAnalysis,
        plan: TransitionPlan,
        geometry: TransitionGeometry,
        thresholds: ClassificationThresholds
    ) -> Plan {
        var result = Plan()
        guard let loop = plan.loop, !plan.refused else {
            result.reason = "ingen overgang"
            return result
        }
        let aBeats = aAnalysis.classified(thresholds)
        let section = aBeats.filter { $0.index >= loop.startBeat && $0.index < loop.startBeat + geometry.rampBeats }
        guard !section.isEmpty else {
            result.reason = "ingen slag i overgangsdelen"
            return result
        }
        let rhythmOnly = section.filter { !$0.tonal }.count
        result.outgoingRhythmFraction = Double(rhythmOnly) / Double(section.count)
        guard Double(section.count - rhythmOnly) / Double(section.count) <= rhythmOnlyLimit else {
            result.reason = "A har melodi i overgangsdelen"
            return result
        }
        let bClass = bAnalysis.classified(thresholds)
        let early = bClass.filter { $0.index >= plan.entryBeat && $0.index < plan.entryBeat + 16 }
        guard !early.isEmpty else {
            result.reason = "ingen slag tidlig i B"
            return result
        }
        let highRef = percentile(bAnalysis.measurements.map(\.harmonic4000to12000), 75)
        let brightIndex = Set(bAnalysis.measurements.filter { $0.harmonic4000to12000 >= highRef - 12 }.map(\.index))
        let bright = early.filter { $0.tonal && brightIndex.contains($0.index) }.count
        result.incomingBrightFraction = Double(bright) / Double(early.count)
        guard result.incomingBrightFraction >= brightLimit else {
            result.reason = "B har ikke lyse instrumenter tidlig"
            return result
        }
        let tempoDiff = abs(geometry.periodB / geometry.periodA - 1)
        guard tempoDiff <= maxTempoDifference else {
            result.reason = String(format: "tempoene er for ulike (%.1f %%) til at klipp kan følge takten uten strekking", tempoDiff * 100)
            return result
        }
        result.applies = true
        let ramp = geometry.rampBeats
        let first = max(1, ramp - windowBeats)
        // Keep the last beat before B enters free, so the last clip ends before B.
        let positions = Array(stride(from: first + ((ramp - first) % stepBeats), to: ramp - 1, by: stepBeats))
        var k = 0
        let count = positions.count
        for position in positions {
            let start = RampClock.outputTime(beat: position, loopStart: geometry.tR, periodA: geometry.periodA, periodB: geometry.periodB, rampBeats: ramp)
            let next = RampClock.outputTime(beat: position + 1, loopStart: geometry.tR, periodA: geometry.periodA, periodB: geometry.periodB, rampBeats: ramp)
            let localBeat = next - start
            // Half a beat long. Skip if B's half beat would not fit inside the local beat.
            let length = 0.5 * geometry.periodB
            if length > 0.9 * localBeat { continue }
            let fraction = count > 1 ? Double(k) / Double(count - 1) : 1
            let gain = firstRelativeDB + (lastRelativeDB - firstRelativeDB) * fraction
            let source = bAnalysis.grid.time(plan.entryBeat) + Double(k) * 0.5 * geometry.periodB
            result.clips.append(Clip(beat: position, outputStart: start, sourceStart: source, lengthSeconds: length, gainDB: gain))
            k += 1
        }
        if result.clips.isEmpty {
            result.applies = false
            result.reason = "ingen klipp fikk plass på takten"
        }
        return result
    }

    /// Keeps a clip from standing out above the midrange of the surrounding mix.
    /// The level set from the full-band mix RMS can put a clip such as a fiddle
    /// above the mix between 200 Hz and 2 kHz, because the bass carries most of
    /// the full-band energy. The allowed midrange level relative to the mix
    /// rises from -10 dB for the first clip to +12 dB for the last clip.
    /// The clip is only attenuated, never boosted, and its samples are only scaled.
    static let firstMidrangeLimitDB = -10.0
    static let lastMidrangeLimitDB = 12.0

    static func limitMidrange(
        _ gain: Double,
        clip: Clip,
        segL: [Double], segR: [Double], lowL: [Double], lowR: [Double],
        srcStart: Int, lo: Int, length: Int, dstStart: Int, origin: Int,
        outLeft: [Double], outRight: [Double], bGain: Double, sr: Double
    ) -> Double {
        let fraction = Math.clamp((clip.gainDB - firstRelativeDB) / (lastRelativeDB - firstRelativeDB), 0, 1)
        let allowedDB = firstMidrangeLimitDB + (lastMidrangeLimitDB - firstMidrangeLimitDB) * fraction

        var clipMidL = [Double](repeating: 0, count: segL.count)
        var clipMidR = [Double](repeating: 0, count: segR.count)
        for i in 0..<segL.count {
            clipMidL[i] = segL[i] - lowL[i]
            clipMidR[i] = segR[i] - lowR[i]
        }
        let clipBandL = Crossover.lowpassLR24(clipMidL, fc: 2000, sampleRate: sr)
        let clipBandR = Crossover.lowpassLR24(clipMidR, fc: 2000, sampleRate: sr)

        let context = Math.iround(0.25 * sr)
        let mLo = max(0, dstStart - origin - context)
        let mHi = min(outLeft.count, dstStart - origin + length + context)
        guard mHi - mLo > length else { return gain }
        let mixSliceL = Array(outLeft[mLo..<mHi])
        let mixSliceR = Array(outRight[mLo..<mHi])
        let mixLowL = Crossover.lowpassLR24(mixSliceL, fc: 200, sampleRate: sr)
        let mixLowR = Crossover.lowpassLR24(mixSliceR, fc: 200, sampleRate: sr)
        var mixRestL = [Double](repeating: 0, count: mHi - mLo)
        var mixRestR = [Double](repeating: 0, count: mHi - mLo)
        for i in 0..<(mHi - mLo) {
            mixRestL[i] = mixSliceL[i] - mixLowL[i]
            mixRestR[i] = mixSliceR[i] - mixLowR[i]
        }
        let mixBandL = Crossover.lowpassLR24(mixRestL, fc: 2000, sampleRate: sr)
        let mixBandR = Crossover.lowpassLR24(mixRestR, fc: 2000, sampleRate: sr)

        var clipSq = 0.0
        var mixSq = 0.0
        var counted = 0
        for j in 0..<length {
            let s = srcStart - lo + j
            let d = dstStart + j - origin
            let m = d - mLo
            guard d >= 0, d < outLeft.count, s >= 0, s < clipBandL.count, m >= 0, m < mixBandL.count else { continue }
            clipSq += 0.5 * (clipBandL[s] * clipBandL[s] + clipBandR[s] * clipBandR[s])
            mixSq += 0.5 * (mixBandL[m] * mixBandL[m] + mixBandR[m] * mixBandR[m])
            counted += 1
        }
        guard counted > 16, clipSq > 0, mixSq > 0 else { return gain }
        let clipMidRMS = (clipSq / Double(counted)).squareRoot() * bGain * gain
        let mixMidRMS = (mixSq / Double(counted)).squareRoot()
        let relativeDB = 20 * log10(clipMidRMS / mixMidRMS)
        if relativeDB <= allowedDB { return gain }
        return gain * Math.fromDB(allowedDB - relativeDB)
    }

    static func apply(
        _ teaser: Plan,
        b: SongAudio,
        bGrid: BeatGrid,
        geometry: TransitionGeometry,
        origin: Int,
        outLeft: inout [Double],
        outRight: inout [Double],
        bGain: Double
    ) {
        let sr = geometry.sampleRate
        let entryOut = Math.iround(geometry.tB0 * sr)
        let exactUntil = max(0, geometry.nAExact - geometry.ditherRamp)
        let context = Math.iround(0.25 * sr)
        for clip in teaser.clips {
            let length = Math.iround(clip.lengthSeconds * sr)
            let srcStart = Math.iround(clip.sourceStart * sr)
            let dstStart = Math.iround(clip.outputStart * sr)
            guard length > 64, srcStart >= 0, srcStart + length <= b.frameCount else { continue }
            guard dstStart >= exactUntil, dstStart + length <= entryOut else { continue }
            // Filter a longer slice so the zero-phase edges stay outside the clip.
            let lo = max(0, srcStart - context)
            let hi = min(b.frameCount, srcStart + length + context)
            var segL = [Double](repeating: 0, count: hi - lo)
            var segR = [Double](repeating: 0, count: hi - lo)
            for i in 0..<(hi - lo) {
                segL[i] = Double(b.left[lo + i]) / 32768.0
                segR[i] = Double(b.right[lo + i]) / 32768.0
            }
            let lowL = Crossover.splitThree(segL, lowHz: geometry.lowHz, highHz: geometry.highHz, sampleRate: sr).low
            let lowR = Crossover.splitThree(segR, lowHz: geometry.lowHz, highHz: geometry.highHz, sampleRate: sr).low
            let fade = max(8, min(Math.iround(0.012 * sr), length / 4))
            // Level: set the clip RMS relative to the mix RMS in the same window.
            var clipSq = 0.0
            var mixSq = 0.0
            var counted = 0
            for j in 0..<length {
                let s = srcStart - lo + j
                let d = dstStart + j - origin
                guard d >= 0, d < outLeft.count, s >= 0, s < segL.count else { continue }
                let cl = segL[s] - lowL[s]
                let cr = segR[s] - lowR[s]
                clipSq += 0.5 * (cl * cl + cr * cr)
                mixSq += 0.5 * (outLeft[d] * outLeft[d] + outRight[d] * outRight[d])
                counted += 1
            }
            guard counted > 16, clipSq > 0, mixSq > 0 else { continue }
            let clipRMS = (clipSq / Double(counted)).squareRoot() * bGain
            let mixRMS = (mixSq / Double(counted)).squareRoot()
            var gain = mixRMS * Math.fromDB(clip.gainDB) / clipRMS
            gain = min(gain, bGain * Math.fromDB(maxBoostDB))
            gain = limitMidrange(gain, clip: clip, segL: segL, segR: segR, lowL: lowL, lowR: lowR,
                                 srcStart: srcStart, lo: lo, length: length, dstStart: dstStart,
                                 origin: origin, outLeft: outLeft, outRight: outRight, bGain: bGain, sr: sr)
            for j in 0..<length {
                let s = srcStart - lo + j
                let d = dstStart + j - origin
                guard d >= 0, d < outLeft.count, s >= 0, s < segL.count else { continue }
                var env = 1.0
                if j < fade {
                    env = 0.5 - 0.5 * cos(Double.pi * (Double(j) + 0.5) / Double(fade))
                } else if j >= length - fade {
                    env = 0.5 - 0.5 * cos(Double.pi * (Double(length - j) - 0.5) / Double(fade))
                }
                let g = env * gain * bGain
                outLeft[d] += (segL[s] - lowL[s]) * g
                outRight[d] += (segR[s] - lowR[s]) * g
            }
        }
    }
}
