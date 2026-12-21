import Foundation

public struct TimeMapPoint: Sendable, Equatable {
    public var inputFrame: Int
    public var outputFrame: Int
    public init(inputFrame: Int, outputFrame: Int) {
        self.inputFrame = inputFrame
        self.outputFrame = outputFrame
    }
}

public struct StretchedBuffer: Sendable {
    public var left: [Double]
    public var right: [Double]
    public init(left: [Double], right: [Double]) {
        self.left = left
        self.right = right
    }
}

public protocol TimeStretcher: Sendable {
    func stretch(
        left: [Double],
        right: [Double],
        sampleRate: Double,
        map: [TimeMapPoint],
        overallRatio: Double
    ) throws -> StretchedBuffer
}

/// Beat clock from v7: negative beats stay at A's period, the ramp integrates
/// `PA + (PB-PA) * smoothstep` with a 4001-point trapezoid, and beats after the
/// ramp run at B's period. B enters at beat `rampBeats`, so the ramp is finished
/// before B is heard.
public enum RampClock {
    public static func outputTime(
        beat: Int,
        loopStart: Double,
        periodA: Double,
        periodB: Double,
        rampBeats: Int
    ) -> Double {
        if beat <= 0 {
            return loopStart + Double(beat) * periodA
        }
        let ramp = Double(max(rampBeats, 1))
        let end = min(Double(beat), ramp)
        let steps = 4001
        var previousX = 0.0
        var previousY = periodA
        var area = 0.0
        if end > 0 {
            for i in 1..<steps {
                let x = end * Double(i) / Double(steps - 1)
                let u = x / ramp
                let y = periodA + (periodB - periodA) * Math.smoothstep(u)
                area += (x - previousX) * (previousY + y) * 0.5
                previousX = x
                previousY = y
            }
        }
        var t = loopStart + area
        if Double(beat) > ramp {
            t += (Double(beat) - ramp) * periodB
        }
        return t
    }
}

enum Curves {
    static func raisedCosine(_ t: Double, _ a: Double, _ b: Double, _ g0: Double, _ g1: Double) -> Double {
        if !(b > a) { return t >= a ? g1 : g0 }
        let u = Math.clamp((t - a) / (b - a), 0, 1)
        return g0 + (g1 - g0) * (0.5 - 0.5 * cos(Double.pi * u))
    }

    static func equalPowerOut(_ t: Double, _ a: Double, _ b: Double) -> Double {
        if t <= a { return 1 }
        if t >= b { return 0 }
        return cos(0.5 * Double.pi * (t - a) / (b - a))
    }

    static func equalPowerIn(_ t: Double, _ a: Double, _ b: Double) -> Double {
        if t <= a { return 0 }
        if t >= b { return 1 }
        return sin(0.5 * Double.pi * (t - a) / (b - a))
    }
}

/// Musical tempo matching between outgoing song A and incoming song B.
///
/// 1. Octave-folds B's period by 0.5x or 2x when B is more than sqrt(2) away
///    from A (half-time / double-time beat lock instead of extreme 40-50%+ stretches).
/// 2. When the remaining tempo difference exceeds 6%, shares the tempo bridge
///    equally in log-tempo (geometric midpoint) so song A never races or drags
///    unnaturally on its own: A glides to the midpoint, B enters beat-locked at
///    the midpoint through the overlap and bass swap, and once A is gone B
///    glides gently to its native 1.0x tempo and hands off bit-exact.
public enum TempoMatch {
    public struct Plan: Sendable, Equatable {
        /// 0.5, 1.0, or 2.0 octave multiplier applied to B's native period to match A.
        public var octaveScale: Double
        /// B's octave-folded native period (bPeriod * octaveScale).
        public var targetPeriodB: Double
        /// Beat period used during the overlap (sqrt(periodA * targetPeriodB) when split, else targetPeriodB).
        public var overlapPeriod: Double
        /// Rubber Band time ratio applied to B during the overlap (overlapPeriod / targetPeriodB).
        public var bOverlapRatio: Double
        /// True when the tempo bridge is shared between A and B's intro.
        public var splitActive: Bool
    }

    /// Tempo differences within +/-6% stay 100% on song A (song B stays untouched).
    public static let splitThresholdLog = log(1.06)

    public static func plan(periodA: Double, periodB: Double) -> Plan {
        let ratio = periodB / periodA
        let octaveScale: Double
        if ratio > sqrt(2.0) {
            octaveScale = 0.5
        } else if ratio < sqrt(0.5) {
            octaveScale = 2.0
        } else {
            octaveScale = 1.0
        }
        let targetPeriodB = periodB * octaveScale
        let logDiff = abs(log(targetPeriodB / periodA))
        if logDiff > splitThresholdLog {
            let mid = sqrt(periodA * targetPeriodB)
            return Plan(
                octaveScale: octaveScale,
                targetPeriodB: targetPeriodB,
                overlapPeriod: mid,
                bOverlapRatio: mid / targetPeriodB,
                splitActive: true
            )
        }
        return Plan(
            octaveScale: octaveScale,
            targetPeriodB: targetPeriodB,
            overlapPeriod: targetPeriodB,
            bOverlapRatio: 1.0,
            splitActive: false
        )
    }
}

struct BStretchSpec: Sendable {
    var inputStart: Int
    var inputEnd: Int
    var timelineOrigin: Int
    var settleStartFrame: Int
    var settleEndFrame: Int
    var crossfadeStart: Int
    var crossfadeEnd: Int
    var map: [TimeMapPoint]
    var overallRatio: Double
    var overlapRatio: Double
    var settleBeats: Int
}

struct TransitionGeometry: Sendable {
    var sampleRate: Double
    var loopDisabled: Bool
    var aStart: Int
    var preBeats: Int
    var x0: Int
    var loopStartSample: Int
    var loopLength: Int
    var loopEndSample: Int
    var passes: Int
    var tailSamples: Int
    var endBeat: Int
    var rampBeats: Int
    var loopBeats: Int
    var loopStartBeat: Int
    var tR: Double
    var tB0: Double
    var tCut0: Double
    var tCut1: Double
    var tSwap: Double
    var tStaggerHighEnd: Double?
    var tStaggerEnd: Double?
    var tPhraseCutoff: Double?
    var tBMidRevealStart: Double?
    var tBMidRevealEnd: Double?
    var manualCutActive: Bool
    var periodA: Double
    var periodB: Double
    var nativePeriodB: Double
    var octaveScale: Double
    var nAExact: Int
    var crossfadeStart: Int
    var crossfadeEnd: Int
    var mB0: Int
    var mBExact: Int
    var bStretch: BStretchSpec?
    var nBExact: Int
    var ditherRamp: Int
    var outputFrames: Int
    var bHandoffSource: Int
    var seamHalf: Int
    var map: [TimeMapPoint]
    var overallRatio: Double
    var bShiftSamples: Int
    var lowHz: Double
    var highHz: Double
    var aFaderDB: Double
    var bGainDB: Double
    var ceilingDBTP: Double
}

enum GeometryBuilder {
    static func build(
        sampleRate: Double,
        aGrid: BeatGrid,
        bGrid: BeatGrid,
        aFrames: Int,
        bFrames: Int,
        aStart: Int,
        loopStartBeat: Int,
        loopBeats: Int,
        loopDisabled: Bool = false,
        loopStartTrimMs: Double = 0,
        loopEndTrimMs: Double = 0,
        rampBeats: Int,
        entryBeat: Int,
        cutStartBeat: Int,
        cutEndBeat: Int,
        swapBeat: Int,
        phraseCutoffBeat: Int? = nil,
        vocalGuard: VocalGuard? = nil,
        manualCutActive: Bool = false,
        extendCutByOneLoop: Bool = false,
        staggeredEQExit: Bool = false,
        bShiftSamples: Int,
        lowHz: Double,
        highHz: Double,
        aFaderDB: Double,
        bGainDB: Double,
        ceilingDBTP: Double
    ) throws -> TransitionGeometry {
        guard aGrid.sampleRate == sampleRate, bGrid.sampleRate == sampleRate else {
            throw PlanError("Both songs must share one sample rate. Phadio does not resample.")
        }
        guard rampBeats >= 1, loopBeats >= 2 else {
            throw PlanError("The ramp needs at least one beat and the loop at least two beats.")
        }
        guard swapBeat > entryBeat else {
            throw PlanError("The bass swap has to land on a later beat than B's entry.")
        }
        guard cutEndBeat > cutStartBeat else {
            throw PlanError("A's melodic cut needs a later end beat than its start.")
        }
        let preBeats = min(4, max(0, loopStartBeat - (aGrid.indices.min() ?? loopStartBeat)))
        let startTrimSec = min(0.5, max(-0.5, loopStartTrimMs / 1000.0))
        let endTrimSec = loopDisabled ? 0.0 : min(0.5, max(-0.5, loopEndTrimMs / 1000.0))
        let hasLoopTrim = abs(startTrimSec) > 1e-9 || abs(endTrimSec) > 1e-9
        let baseLoopStartSec = aGrid.time(loopStartBeat)
        let loopStartSample: Int
        let loopEndSample: Int
        let loopLength: Int
        if loopDisabled {
            guard aFrames > 64 else {
                throw PlanError("The outgoing song is too short for a transition.")
            }
            let rawStart = Math.iround((baseLoopStartSec + startTrimSec) * sampleRate)
            loopStartSample = max(0, min(aFrames - 33, rawStart))
            let nominalLen = max(33, Math.iround(Double(loopBeats) * aGrid.period * sampleRate))
            loopEndSample = min(aFrames, loopStartSample + nominalLen)
            loopLength = max(33, loopEndSample - loopStartSample)
        } else if hasLoopTrim {
            let minLoopSamples = max(64, Math.iround(0.15 * sampleRate))
            guard aFrames >= minLoopSamples else {
                throw PlanError("The loop does not fit inside the outgoing song.")
            }
            let rawStart = Math.iround((baseLoopStartSec + startTrimSec) * sampleRate)
            let rawEnd = Math.iround((baseLoopStartSec + Double(loopBeats) * aGrid.period + endTrimSec) * sampleRate)
            let clampedStart = max(0, min(aFrames - minLoopSamples, rawStart))
            let clampedEnd = max(clampedStart + minLoopSamples, min(aFrames, rawEnd))
            loopStartSample = clampedStart
            loopEndSample = clampedEnd
            loopLength = loopEndSample - loopStartSample
        } else {
            loopStartSample = Math.iround(baseLoopStartSec * sampleRate)
            loopLength = Math.iround(Double(loopBeats) * aGrid.period * sampleRate)
            loopEndSample = loopStartSample + loopLength
        }
        guard loopStartSample >= 0, loopLength > 32, loopEndSample <= aFrames else {
            throw PlanError("The loop does not fit inside the outgoing song.")
        }
        let x0Beat = loopStartBeat - preBeats
        let x0: Int
        if hasLoopTrim {
            let preOffset = Math.iround((baseLoopStartSec - aGrid.time(x0Beat)) * sampleRate)
            x0 = max(0, min(loopStartSample, loopStartSample - preOffset))
        } else {
            x0 = max(0, Math.iround(aGrid.time(x0Beat) * sampleRate))
        }
        guard aStart >= 0, aStart <= x0 else {
            throw PlanError("Not enough of the outgoing song is left between the previous transition and this loop.")
        }
        let periodA = aGrid.period
        let nativePeriodB = bGrid.period
        var match = TempoMatch.plan(periodA: periodA, periodB: nativePeriodB)
        // Only activate B's shared settle ramp if B has enough audio after the overlap.
        let beatsAfterEntry = swapBeat - entryBeat
        if match.splitActive {
            let bEndEstimate = bGrid.time(entryBeat + beatsAfterEntry + 16)
            if bEndEstimate + 1.0 > Double(bFrames) / sampleRate {
                match = TempoMatch.Plan(
                    octaveScale: match.octaveScale,
                    targetPeriodB: match.targetPeriodB,
                    overlapPeriod: match.targetPeriodB,
                    bOverlapRatio: 1.0,
                    splitActive: false
                )
            }
        }
        let periodB = match.overlapPeriod
        let octaveScale = match.octaveScale
        let bOverlapPeriod = nativePeriodB * match.bOverlapRatio
        let tR = Double(loopStartSample - aStart) / sampleRate
        let tB0 = RampClock.outputTime(
            beat: rampBeats,
            loopStart: tR,
            periodA: periodA,
            periodB: periodB,
            rampBeats: rampBeats
        )
        let entryTime = bGrid.time(entryBeat)
        let mB0 = Math.iround(tB0 * sampleRate) - Math.iround(entryTime * sampleRate) + bShiftSamples
        func bBeatTime(_ beat: Int) -> Double {
            if match.splitActive {
                return tB0 + Double(beat - entryBeat) * bOverlapPeriod + Double(bShiftSamples) / sampleRate
            }
            return Double(mB0) / sampleRate + bGrid.time(beat)
        }
        let applyLoopExtension = extendCutByOneLoop && !manualCutActive && !loopDisabled
        let effectiveCutStartBeat = applyLoopExtension ? (cutStartBeat + loopBeats) : cutStartBeat
        let effectiveCutEndBeat = applyLoopExtension ? (cutEndBeat + loopBeats) : cutEndBeat
        let tCut0 = bBeatTime(effectiveCutStartBeat)
        let tCut1 = bBeatTime(effectiveCutEndBeat)
        let tSwap = tB0 + Double(beatsAfterEntry) * bOverlapPeriod
        let jSwap = rampBeats + max(1, Int(ceil(Double(beatsAfterEntry) / octaveScale)))
        let jCutEnd = (applyLoopExtension || manualCutActive)
            ? rampBeats + max(1, Int(ceil(Double(max(1, effectiveCutEndBeat - entryBeat)) / octaveScale)))
            : jSwap
        let tPhraseCutoff: Double?
        let jCutoff: Int
        if let cutoffBeat = phraseCutoffBeat {
            let cutoffAfterEntry = max(1, cutoffBeat - entryBeat)
            jCutoff = rampBeats + max(1, Int(ceil(Double(cutoffAfterEntry) / octaveScale)))
            tPhraseCutoff = tB0 + Double(cutoffAfterEntry) * bOverlapPeriod
        } else {
            jCutoff = jSwap
            tPhraseCutoff = nil
        }
        let tBMidRevealStart: Double?
        let tBMidRevealEnd: Double?
        let jVocalEnd: Int
        if let vg = vocalGuard {
            let startAfterEntry = max(1, vg.bMidRevealStartBeat - entryBeat)
            let endAfterEntry = max(startAfterEntry + 1, vg.bMidRevealEndBeat - entryBeat)
            tBMidRevealStart = tB0 + Double(startAfterEntry) * bOverlapPeriod
            tBMidRevealEnd = tB0 + Double(endAfterEntry) * bOverlapPeriod
            jVocalEnd = rampBeats + max(2, Int(ceil(Double(endAfterEntry) / octaveScale)))
        } else {
            tBMidRevealStart = nil
            tBMidRevealEnd = nil
            jVocalEnd = jSwap
        }
        let tStaggerHighEnd: Double?
        let tStaggerEnd: Double?
        let jStaggerEnd: Int
        if staggeredEQExit {
            let desiredExtraBeats: Int
            if manualCutActive && effectiveCutEndBeat > swapBeat + 2 {
                desiredExtraBeats = effectiveCutEndBeat - swapBeat
            } else if let cutoffBeat = phraseCutoffBeat, cutoffBeat > swapBeat + 16 {
                desiredExtraBeats = cutoffBeat - swapBeat
            } else {
                desiredExtraBeats = 16
            }
            let bRemainSec = Double(bFrames) / sampleRate - bGrid.time(swapBeat) - 0.25
            let maxExtraBeats = max(0, Int(floor(bRemainSec / nativePeriodB)))
            let staggerExtraBeats = min(desiredExtraBeats, maxExtraBeats)
            if staggerExtraBeats >= 2 {
                let exitEnd = tSwap + Double(staggerExtraBeats) * bOverlapPeriod
                let exitDur = exitEnd - tSwap
                let highFadeDur = min(0.5 * exitDur, 16.0 * bOverlapPeriod)
                tStaggerHighEnd = tSwap + highFadeDur
                tStaggerEnd = exitEnd
                jStaggerEnd = rampBeats + max(1, Int(ceil(Double(beatsAfterEntry + staggerExtraBeats) / octaveScale)))
            } else {
                tStaggerHighEnd = nil
                tStaggerEnd = nil
                jStaggerEnd = jSwap
            }
        } else {
            tStaggerHighEnd = nil
            tStaggerEnd = nil
            jStaggerEnd = jSwap
        }
        let endBeat = max(max(max(max(jSwap, jCutoff), jVocalEnd), jCutEnd), jStaggerEnd) + (loopDisabled ? 4 : loopBeats)
        let passes = Int(ceil(Double(endBeat) / Double(loopBeats)))
        let seamHalf = max(8, Math.iround(0.0025 * sampleRate))
        let tailSamples = Math.iround(4 * periodA * sampleRate) + Math.iround(sampleRate)
        let map = timeMap(
            aGrid: aGrid,
            sampleRate: sampleRate,
            loopStartBeat: loopStartBeat,
            loopBeats: loopBeats,
            preBeats: preBeats,
            x0: x0,
            loopStartSample: loopStartSample,
            loopEndSample: loopEndSample,
            loopLength: loopLength,
            hasLoopTrim: hasLoopTrim,
            loopDisabled: loopDisabled,
            endBeat: endBeat,
            tR: tR,
            periodA: periodA,
            periodB: periodB,
            rampBeats: rampBeats
        )
        guard let last = map.last, last.inputFrame > 0 else {
            throw PlanError("The tempo map for this transition is empty.")
        }
        let ratio = Double(last.outputFrame) / Double(last.inputFrame)
        // 20 ms linear crossfade ending 10 ms before the loop, matching v7.
        // A short lead-in simply has no bit-exact prefix; it is not a failed transition.
        let nAExact = max(0, Math.iround((tR - 0.030) * sampleRate))
        let crossfadeStart = nAExact
        let crossfadeEnd = max(nAExact, Math.iround((tR - 0.010) * sampleRate))
        let swapHalf = 0.25 * periodB / 2
        let latestEnd = max(
            max(
                max(
                    max(tSwap + swapHalf, tPhraseCutoff ?? (tSwap + swapHalf)),
                    tBMidRevealEnd ?? (tSwap + swapHalf)
                ),
                (applyLoopExtension || manualCutActive) ? (tCut1 + swapHalf) : 0
            ),
            tStaggerEnd.map { $0 + swapHalf } ?? 0
        )
        let ditherRamp = max(1, Math.iround(0.05 * sampleRate))
        var bStretch: BStretchSpec? = nil
        var mBExact = mB0
        var nBExact = Int(ceil(latestEnd * sampleRate)) + max(1, Math.iround(0.001 * sampleRate))

        if match.splitActive {
            let bOverlapBeats = max(
                beatsAfterEntry + 2,
                Int(ceil((latestEnd + 0.05 - tB0) / bOverlapPeriod))
            )
            let bPostBeats = 3
            let bDurationSec = Double(bFrames) / sampleRate
            let afterOverlapSec = bDurationSec - bGrid.time(entryBeat + bOverlapBeats + bPostBeats + 2)
            let availableSettleBeats = Int(floor(afterOverlapSec / nativePeriodB))
            let desiredSettleBeats = max(16, min(32, rampBeats))
            let bSettleBeats = min(desiredSettleBeats, availableSettleBeats)
            if bSettleBeats >= 8 {
                let entrySample = Math.iround(entryTime * sampleRate)
                let bPre = min(entrySample, Math.iround(2.0 * nativePeriodB * sampleRate))
                let bInputStart = max(0, entrySample - bPre)
                let bEntryInFrame = entrySample - bInputStart
                let bEntryOutFrame = Math.iround(Double(bEntryInFrame) * match.bOverlapRatio)
                let timelineOrigin = Math.iround(tB0 * sampleRate) + bShiftSamples - bEntryOutFrame
                let tBSettleStart = tB0 + Double(bOverlapBeats) * bOverlapPeriod
                let bTotalBeats = bOverlapBeats + bSettleBeats + bPostBeats
                let bInputEnd = min(bFrames, Math.iround(bGrid.time(entryBeat + bTotalBeats + 2) * sampleRate))

                var bMap: [TimeMapPoint] = []
                bMap.reserveCapacity(bTotalBeats + 1)
                for k in 0...bTotalBeats {
                    let inFrame = Math.iround(bGrid.time(entryBeat + k) * sampleRate) - bInputStart
                    let outTime: Double
                    if k <= bOverlapBeats {
                        outTime = tB0 + Double(k) * bOverlapPeriod
                    } else {
                        outTime = RampClock.outputTime(
                            beat: k - bOverlapBeats,
                            loopStart: tBSettleStart,
                            periodA: bOverlapPeriod,
                            periodB: nativePeriodB,
                            rampBeats: bSettleBeats
                        )
                    }
                    let outFrame = Math.iround((outTime - tB0) * sampleRate) + bEntryOutFrame
                    if let lastP = bMap.last, inFrame <= lastP.inputFrame || outFrame <= lastP.outputFrame {
                        continue
                    }
                    if inFrame <= 0 || outFrame <= 0 { continue }
                    bMap.append(TimeMapPoint(inputFrame: inFrame, outputFrame: outFrame))
                }
                if let lastB = bMap.last, lastB.inputFrame > 0, bInputEnd > bInputStart + 64 {
                    let kEnd = bOverlapBeats + bSettleBeats
                    let tSettleEnd = RampClock.outputTime(
                        beat: bSettleBeats,
                        loopStart: tBSettleStart,
                        periodA: bOverlapPeriod,
                        periodB: nativePeriodB,
                        rampBeats: bSettleBeats
                    )
                    let settleStartFrame = Math.iround(tBSettleStart * sampleRate) + bShiftSamples
                    let settleEndFrame = Math.iround(tSettleEnd * sampleRate) + bShiftSamples
                    let bEndSource = Math.iround(bGrid.time(entryBeat + kEnd) * sampleRate)
                    let candidateMBExact = settleEndFrame - bEndSource
                    let bXfStart = settleEndFrame + Math.iround(1.0 * nativePeriodB * sampleRate)
                    let bXfEnd = bXfStart + max(16, Math.iround(0.020 * sampleRate))
                    let candidateNBExact = max(nBExact, bXfEnd + max(1, Math.iround(0.005 * sampleRate)))
                    let candidateOutFrames = candidateNBExact + ditherRamp
                    let candidateHandoff = candidateOutFrames - candidateMBExact
                    if candidateHandoff >= 0 && candidateHandoff < bFrames {
                        bStretch = BStretchSpec(
                            inputStart: bInputStart,
                            inputEnd: bInputEnd,
                            timelineOrigin: timelineOrigin,
                            settleStartFrame: settleStartFrame,
                            settleEndFrame: settleEndFrame,
                            crossfadeStart: bXfStart,
                            crossfadeEnd: bXfEnd,
                            map: bMap,
                            overallRatio: Double(lastB.outputFrame) / Double(lastB.inputFrame),
                            overlapRatio: match.bOverlapRatio,
                            settleBeats: bSettleBeats
                        )
                        mBExact = candidateMBExact
                        nBExact = candidateNBExact
                    }
                }
            }
        }

        let outputFrames = nBExact + ditherRamp
        guard outputFrames > nAExact + ditherRamp else {
            throw PlanError("This transition is too short to finish the bass swap.")
        }
        let bHandoffSource = outputFrames - mBExact
        guard bHandoffSource >= 0, bHandoffSource < bFrames else {
            throw PlanError("B does not contain enough audio after the bass swap.")
        }
        return TransitionGeometry(
            sampleRate: sampleRate,
            loopDisabled: loopDisabled,
            aStart: aStart,
            preBeats: preBeats,
            x0: x0,
            loopStartSample: loopStartSample,
            loopLength: loopLength,
            loopEndSample: loopEndSample,
            passes: passes,
            tailSamples: tailSamples,
            endBeat: endBeat,
            rampBeats: rampBeats,
            loopBeats: loopBeats,
            loopStartBeat: loopStartBeat,
            tR: tR,
            tB0: tB0,
            tCut0: tCut0,
            tCut1: tCut1,
            tSwap: tSwap,
            tStaggerHighEnd: tStaggerHighEnd,
            tStaggerEnd: tStaggerEnd,
            tPhraseCutoff: tPhraseCutoff,
            tBMidRevealStart: tBMidRevealStart,
            tBMidRevealEnd: tBMidRevealEnd,
            manualCutActive: manualCutActive,
            periodA: periodA,
            periodB: periodB,
            nativePeriodB: nativePeriodB,
            octaveScale: octaveScale,
            nAExact: nAExact,
            crossfadeStart: crossfadeStart,
            crossfadeEnd: crossfadeEnd,
            mB0: mB0,
            mBExact: mBExact,
            bStretch: bStretch,
            nBExact: nBExact,
            ditherRamp: ditherRamp,
            outputFrames: outputFrames,
            bHandoffSource: bHandoffSource,
            seamHalf: seamHalf,
            map: map,
            overallRatio: ratio,
            bShiftSamples: bShiftSamples,
            lowHz: lowHz,
            highHz: highHz,
            aFaderDB: aFaderDB,
            bGainDB: bGainDB,
            ceilingDBTP: ceilingDBTP
        )
    }

    static func inputSample(
        beat: Int,
        grid: BeatGrid,
        sampleRate: Double,
        loopStartBeat: Int,
        loopBeats: Int,
        x0: Int,
        loopStartSample: Int,
        loopEndSample: Int,
        loopLength: Int,
        hasLoopTrim: Bool = false,
        loopDisabled: Bool = false
    ) -> Int {
        if loopDisabled {
            if !hasLoopTrim {
                return Math.iround(grid.time(loopStartBeat + beat) * sampleRate) - x0
            }
            let offset = Math.iround((grid.time(loopStartBeat + beat) - grid.time(loopStartBeat)) * sampleRate)
            return max(0, loopStartSample + offset - x0)
        }
        if !hasLoopTrim {
            if beat < loopBeats {
                return Math.iround(grid.time(loopStartBeat + beat) * sampleRate) - x0
            }
            let pass = beat / loopBeats
            let within = beat % loopBeats
            return (loopEndSample - x0) + (pass - 1) * loopLength
                + Math.iround(grid.time(loopStartBeat + within) * sampleRate) - loopStartSample
        }
        if beat < 0 {
            let preOffset = Math.iround((grid.time(loopStartBeat) - grid.time(loopStartBeat + beat)) * sampleRate)
            return max(0, loopStartSample - preOffset - x0)
        }
        let pass = beat / loopBeats
        let within = beat % loopBeats
        let withinOffset = Math.iround((Double(within) / Double(loopBeats)) * Double(loopLength))
        return (loopStartSample - x0) + pass * loopLength + withinOffset
    }

    private static func timeMap(
        aGrid: BeatGrid,
        sampleRate: Double,
        loopStartBeat: Int,
        loopBeats: Int,
        preBeats: Int,
        x0: Int,
        loopStartSample: Int,
        loopEndSample: Int,
        loopLength: Int,
        hasLoopTrim: Bool,
        loopDisabled: Bool,
        endBeat: Int,
        tR: Double,
        periodA: Double,
        periodB: Double,
        rampBeats: Int
    ) -> [TimeMapPoint] {
        let o0 = RampClock.outputTime(
            beat: -preBeats,
            loopStart: tR,
            periodA: periodA,
            periodB: periodB,
            rampBeats: rampBeats
        )
        var map: [TimeMapPoint] = []
        if preBeats == 0 && endBeat < 0 { return map }
        for beat in (-preBeats)...endBeat {
            let input = inputSample(
                beat: beat,
                grid: aGrid,
                sampleRate: sampleRate,
                loopStartBeat: loopStartBeat,
                loopBeats: loopBeats,
                x0: x0,
                loopStartSample: loopStartSample,
                loopEndSample: loopEndSample,
                loopLength: loopLength,
                hasLoopTrim: hasLoopTrim,
                loopDisabled: loopDisabled
            )
            let outputTime = RampClock.outputTime(
                beat: beat,
                loopStart: tR,
                periodA: periodA,
                periodB: periodB,
                rampBeats: rampBeats
            )
            let output = Math.iround((outputTime - o0) * sampleRate)
            if let last = map.last, input <= last.inputFrame || output <= last.outputFrame {
                continue
            }
            if input < 0 || output < 0 { continue }
            map.append(TimeMapPoint(inputFrame: input, outputFrame: output))
        }
        return map
    }
}
