import Foundation
import Accelerate

/// General, adaptive 64-bit stereo rhythmic synth/saw teaser for transitions where incoming
/// song B opens calmly/darkly (or with vocals/humming) before a sharp, bright, purely
/// instrumental synth/saw lead enters later in B's opening.
///
/// STRICT VOCAL GATE: Never chops vocals or humming. Requires cached Apple SoundAnalysis
/// scores on every beat of the candidate motif with maxVocal < 0.20 and meanVocal < 0.12.
///
/// DSP pipeline (pure 64-bit Double at native sample rate, zero resampling, zero clicks):
/// 1. Extracts a downbeat-aligned 2-bar (8-beat) bright saw motif from B and time-stretches
///    it via Rubber Band R3 phase-locked to A's RampClock beat grid leading into tCut.
/// 2. Isolates the saw-lead band with a 64-bit LR24 high-pass filter (480 Hz), a subtle
///    +3.5 dB saw-bite presence shelf (1800 Hz), and a click-free Cytomic TPT SVF low-pass
///    filter sweeping smoothly from 2400 Hz (bar -4) to 9000 Hz (tCut).
/// 3. Calibrates active chop-hit RMS directly against A's local RMS (rising from -10 dB on
///    bar -4 up to -2 dB on bar -1) with 8 ms raised-cosine gate edges, while dynamically
///    carving -4 dB from A's >500 Hz upper-mids ONLY during active chop hits (keeping A's
///    bass and low-mids 100% solid).
/// 4. Adds a subtle tempo-synced stereo ping-pong dub delay (0.75 * periodB, feedback 0.38,
///    500-5500 Hz feedback filters, 28% wet) that blooms organically into A's Echo-Out and B.
public enum SynthTease {
    /// Source motif length in beats (2 bars).
    public static let sourceBeats = 8
    /// Active teaser build length before tCut, in beats (4 bars).
    public static let teaseBeats = 16
    /// Lead-in and tail padding around Rubber Band R3 stretch, in beats.
    static let padBeats = 4
    /// Raised-cosine chop gate edge time in seconds (click-free).
    public static let gateEdgeSeconds = 0.008
    /// High-pass cutoff (Hz) keeping A's bass and low-mids completely clear while retaining saw body.
    public static let hpfHz = 480.0
    /// Progressive low-pass sweep start and end cutoffs (Hz).
    public static let lpfStartHz = 1800.0
    public static let lpfEndHz = 9000.0
    /// Saw-bite presence high-shelf (+3.5 dB at 1800 Hz) so saw harmonics slice cleanly through A.
    public static let presenceShelfHz = 1800.0
    public static let presenceShelfDB = 3.5
    /// Dynamic upper-mid (>500 Hz) sidechain carve on A during active chop hits (-4.0 dB = 0.37 depth).
    public static let aCarveHz = 500.0
    public static let aCarveDepth = 0.37
    /// Strict Apple SoundAnalysis vocal ceilings (ZERO vocal chops).
    public static let maxVocalCeiling = 0.20
    public static let meanVocalCeiling = 0.12
    /// Sudden calm-to-strong-melody gates (vs the 2 bars right before the motif).
    public static let prevCalmCeilingDB = -40.0
    public static let minStepJumpDB = 7.5
    public static let minStepH15DB = 8.0
    public static let minStepH4DB = 6.0
    public static let minStrongTonalityDB = 9.0
    public static let minStrongMelodic = 0.35

    public struct Motif: Sendable, Equatable {
        public var sourceStartBeat: Int
        public var sourceBeats: Int
        public var baseSawDB: Double
        public var candSawDB: Double
        public var sawJumpDB: Double
        public var h15JumpDB: Double
        public var h4to12DB: Double
        public var tonalityDB: Double
        public var meanVocal: Double
        public var maxVocal: Double
        public var meanMelodic: Double
    }

    struct Plan: Sendable {
        var motif: Motif
        var jCut: Double
        var teaseStartTime: Double
        var teaseEndTime: Double
    }

    // MARK: - 64-bit DSP primitives

    private struct Biquad {
        let b0: Double, b1: Double, b2: Double
        let a1: Double, a2: Double
        var z1: Double = 0
        var z2: Double = 0

        static func hpf(cutoffHz: Double, q: Double, sampleRate: Double) -> Biquad {
            let fc = min(max(20.0, cutoffHz), sampleRate * 0.45)
            let w0 = 2.0 * Double.pi * fc / sampleRate
            let cosW0 = cos(w0)
            let sinW0 = sin(w0)
            let alpha = sinW0 / (2.0 * q)
            let a0 = 1.0 + alpha
            return Biquad(
                b0: ((1.0 + cosW0) * 0.5) / a0,
                b1: (-(1.0 + cosW0)) / a0,
                b2: ((1.0 + cosW0) * 0.5) / a0,
                a1: (-2.0 * cosW0) / a0,
                a2: (1.0 - alpha) / a0
            )
        }

        static func highShelf(cutoffHz: Double, gainDB: Double, q: Double, sampleRate: Double) -> Biquad {
            let fc = min(max(40.0, cutoffHz), sampleRate * 0.45)
            let A = pow(10.0, gainDB / 40.0)
            let w0 = 2.0 * Double.pi * fc / sampleRate
            let cosW0 = cos(w0)
            let sinW0 = sin(w0)
            let alpha = sinW0 / (2.0 * q)
            let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha
            let a0 = (A + 1.0) - (A - 1.0) * cosW0 + twoSqrtAAlpha
            return Biquad(
                b0: (A * ((A + 1.0) + (A - 1.0) * cosW0 + twoSqrtAAlpha)) / a0,
                b1: (-2.0 * A * ((A - 1.0) + (A + 1.0) * cosW0)) / a0,
                b2: (A * ((A + 1.0) + (A - 1.0) * cosW0 - twoSqrtAAlpha)) / a0,
                a1: (2.0 * ((A - 1.0) - (A + 1.0) * cosW0)) / a0,
                a2: ((A + 1.0) - (A - 1.0) * cosW0 - twoSqrtAAlpha) / a0
            )
        }

        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    /// 64-bit Linkwitz-Riley 24 dB/oct high-pass (two cascaded Butterworth 2nd-order stages).
    private struct LR24HPF {
        var s1: Biquad
        var s2: Biquad

        init(cutoffHz: Double, sampleRate: Double) {
            let q = 1.0 / sqrt(2.0)
            self.s1 = Biquad.hpf(cutoffHz: cutoffHz, q: q, sampleRate: sampleRate)
            self.s2 = Biquad.hpf(cutoffHz: cutoffHz, q: q, sampleRate: sampleRate)
        }

        mutating func process(_ x: Double) -> Double {
            s2.process(s1.process(x))
        }
    }

    /// Cytomic/TPT 2-pole State Variable Low-Pass Filter — unconditionally stable and
    /// click-free under continuous per-sample cutoff modulation.
    private struct TPTLowPass {
        var ic1eq: Double = 0
        var ic2eq: Double = 0
        let k: Double

        init(q: Double = 0.78) {
            self.k = 1.0 / max(0.5, q)
        }

        mutating func process(_ x: Double, cutoffHz: Double, sampleRate: Double) -> Double {
            let fc = min(max(40.0, cutoffHz), sampleRate * 0.45)
            let g = tan(Double.pi * fc / sampleRate)
            let a1 = 1.0 / (1.0 + g * (g + k))
            let a2 = g * a1
            let a3 = g * a2
            let v3 = x - ic2eq
            let v1 = a1 * ic1eq + a2 * v3
            let v2 = ic2eq + a2 * ic1eq + a3 * v3
            ic1eq = 2.0 * v1 - ic1eq
            ic2eq = 2.0 * v2 - ic2eq
            return v2
        }
    }

    private struct OnePoleLPF {
        let a: Double
        var z: Double = 0

        init(cutoffHz: Double, sampleRate: Double) {
            let fc = min(max(20.0, cutoffHz), sampleRate * 0.45)
            self.a = exp(-2.0 * Double.pi * fc / sampleRate)
        }

        mutating func process(_ x: Double) -> Double {
            z = (1.0 - a) * x + a * z
            return z
        }
    }

    private struct OnePoleHPF {
        let a: Double
        var z: Double = 0

        init(cutoffHz: Double, sampleRate: Double) {
            let fc = min(max(10.0, cutoffHz), sampleRate * 0.45)
            self.a = exp(-2.0 * Double.pi * fc / sampleRate)
        }

        mutating func process(_ x: Double) -> Double {
            z = (1.0 - a) * x + a * z
            return x - z
        }
    }

    // MARK: - Band-energy analysis (1.5-6 kHz saw-lead band)

    static func sawBandEnergyDB(_ audio: SongAudio, from s0: Int, to s1: Int) -> Double {
        let lo = max(0, s0)
        let hi = min(audio.frameCount, s1)
        let n = hi - lo
        let nFFT = 2048
        let hop = 1024
        guard n >= nFFT else { return -120.0 }

        var mono = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let l = Double(audio.left[lo + i]) / 32768.0
            let r = (lo + i) < audio.right.count ? Double(audio.right[lo + i]) / 32768.0 : l
            mono[i] = 0.5 * (l + r)
        }

        let log2n = vDSP_Length(11)
        guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else { return -120.0 }
        defer { vDSP_destroy_fftsetupD(setup) }

        var win = [Double](repeating: 0, count: nFFT)
        vDSP_hann_windowD(&win, vDSP_Length(nFFT), Int32(vDSP_HANN_NORM))

        let half = nFFT / 2
        let binHz = audio.sampleRate / Double(nFFT)
        let kLo = max(1, Int(ceil(1500.0 / binHz)))
        let kHi = min(half - 1, Int(floor(6000.0 / binHz)))
        guard kHi >= kLo else { return -120.0 }

        var real = [Double](repeating: 0, count: half)
        var imag = [Double](repeating: 0, count: half)
        var buf = [Double](repeating: 0, count: nFFT)
        var acc = 0.0
        var frames = 0
        var pos = 0

        while pos + nFFT <= n {
            for i in 0..<nFFT { buf[i] = mono[pos + i] * win[i] }
            buf.withUnsafeBufferPointer { bPtr in
                bPtr.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: half) { cPtr in
                    real.withUnsafeMutableBufferPointer { rBuf in
                        imag.withUnsafeMutableBufferPointer { iBuf in
                            var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                            vDSP_ctozD(cPtr, 2, &split, 1, vDSP_Length(half))
                            vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                            for k in kLo...kHi {
                                acc += rBuf[k] * rBuf[k] + iBuf[k] * iBuf[k]
                            }
                        }
                    }
                }
            }
            frames += 1
            pos += hop
        }

        guard frames > 0 else { return -120.0 }
        let power = acc / (Double(frames) * Double(nFFT) * Double(nFFT))
        return 10.0 * log10(max(1e-12, power))
    }

    // MARK: - General Adaptive Motif Detector

    /// Scans incoming song B's opening (bars 4..30, downbeat-aligned) for a contrasting bright,
    /// purely instrumental synth/saw entry after a calmer/darker opening.
    public static func findMotif(
        bAnalysis: SongAnalysis,
        bAudio: SongAudio,
        plan: TransitionPlan
    ) -> Motif? {
        guard plan.vocalGuard == nil else { return nil }
        // Require cached Apple SoundAnalysis scores so we NEVER risk chopping vocals.
        guard !bAnalysis.soundScores.isEmpty else { return nil }

        let grid = bAnalysis.grid
        let sr = bAudio.sampleRate
        let entry = plan.entryBeat
        let totalBeats = grid.times.count
        guard totalBeats >= entry + 24 else { return nil }

        let measByBeat = Dictionary(uniqueKeysWithValues: bAnalysis.measurements.map { ($0.index, $0) })

        // 1. Measure B's opening 4-bar baseline (bars 0..4).
        let baseStartSample = Math.iround(grid.time(entry) * sr)
        let baseEndSample = Math.iround(grid.time(entry + 16) * sr)
        let baseSawDB = sawBandEnergyDB(bAudio, from: baseStartSample, to: baseEndSample)

        // Only fire when B's opening is genuinely calm/dark (not already a blazing bright saw lead).
        guard baseSawDB < -43.0 else { return nil }

        var baseH15Sum = 0.0
        var baseH15Cnt = 0
        for b in entry..<(entry + 16) {
            if let m = measByBeat[b] {
                baseH15Sum += m.harmonic1500to4000
                baseH15Cnt += 1
            }
        }
        guard baseH15Cnt >= 4 else { return nil }
        let baseH15 = baseH15Sum / Double(baseH15Cnt)

        // 2. Scan downbeat-aligned 2-bar (8-beat) candidate windows from bar 4 to bar 30.
        var firstCand = entry + 16
        let mod = ((grid.downbeatMod4 % 4) + 4) % 4
        while ((firstCand % 4) + 4) % 4 != mod {
            firstCand += 1
        }
        let maxCand = min(totalBeats - sourceBeats - 1, entry + 120)
        guard firstCand <= maxCand else { return nil }

        var bestMotif: Motif?
        var cand = firstCand
        while cand <= maxCand {
            var tonalSum = 0.0
            var h15Sum = 0.0
            var h4Sum = 0.0
            var vSum = 0.0
            var vMax = 0.0
            var mSum = 0.0
            var valid = true

            for b in cand..<(cand + sourceBeats) {
                guard let m = measByBeat[b], let sc = bAnalysis.soundScores[b] else {
                    valid = false
                    break
                }
                tonalSum += (m.harmonic200to1500 - m.percussive200to1500)
                h15Sum += m.harmonic1500to4000
                h4Sum += m.harmonic4000to12000
                vSum += sc.vocal
                vMax = max(vMax, sc.vocal)
                mSum += sc.melodic
            }

            if valid {
                let n = Double(sourceBeats)
                let meanV = vSum / n
                let meanM = mSum / n
                let meanTonal = tonalSum / n
                let meanH15 = h15Sum / n
                let meanH4 = h4Sum / n
                let h15Jump = meanH15 - baseH15

                // Fast metadata gates before FFT: strict vocal exclusion + tonal saw harmonics.
                if vMax < maxVocalCeiling,
                   meanV < meanVocalCeiling,
                   meanTonal >= 6.0,
                   meanH4 >= 3.0,
                   meanM >= 0.25,
                   h15Jump >= 8.0 {
                    let s0 = Math.iround(grid.time(cand) * sr)
                    let s1 = Math.iround(grid.time(cand + sourceBeats) * sr)
                    let candSawDB = sawBandEnergyDB(bAudio, from: s0, to: s1)
                    let sawJump = candSawDB - baseSawDB

                    // Fredrik's rule: only a very strong melody arriving AT ONCE from a calm part.
                    // Compare against the 2 bars immediately before the motif (not just the opening).
                    var prevH15 = 0.0, prevH4 = 0.0, prevCnt = 0.0
                    for pb in max(0, cand - 8)..<cand {
                        if let pm = measByBeat[pb] {
                            prevH15 += pm.harmonic1500to4000
                            prevH4 += pm.harmonic4000to12000
                            prevCnt += 1
                        }
                    }
                    let prevSawDB = sawBandEnergyDB(
                        bAudio,
                        from: Math.iround(grid.time(max(entry, cand - 8)) * sr),
                        to: s0
                    )
                    let stepJump = candSawDB - prevSawDB
                    let stepH15 = prevCnt > 0 ? meanH15 - prevH15 / prevCnt : 0
                    let stepH4 = prevCnt > 0 ? meanH4 - prevH4 / prevCnt : 0
                    let suddenFromCalm = prevCnt >= 4
                        && prevSawDB <= prevCalmCeilingDB
                        && stepJump >= minStepJumpDB
                        && stepH15 >= minStepH15DB
                        && stepH4 >= minStepH4DB
                        && meanTonal >= minStrongTonalityDB
                        && meanM >= minStrongMelodic

                    if sawJump >= 8.0 && suddenFromCalm {
                        let candidate = Motif(
                            sourceStartBeat: cand,
                            sourceBeats: sourceBeats,
                            baseSawDB: baseSawDB,
                            candSawDB: candSawDB,
                            sawJumpDB: sawJump,
                            h15JumpDB: h15Jump,
                            h4to12DB: meanH4,
                            tonalityDB: meanTonal,
                            meanVocal: meanV,
                            maxVocal: vMax,
                            meanMelodic: meanM
                        )
                        if let existing = bestMotif {
                            if cand == existing.sourceStartBeat + 4, candidate.candSawDB > existing.candSawDB + 1.5 {
                                bestMotif = candidate
                            }
                            break
                        } else {
                            bestMotif = candidate
                        }
                    }
                }
            }
            cand += 4
        }

        return bestMotif
    }

    // MARK: - Transition Planner Integration

    static func plan(
        bAnalysis: SongAnalysis,
        bAudio: SongAudio,
        plan: TransitionPlan,
        geometry: TransitionGeometry,
        tCut: Double,
        echoOffsetBeats: Double,
        hasDrumTease: Bool,
        isMelodyTease: Bool
    ) -> Plan? {
        guard !hasDrumTease, !isMelodyTease, !geometry.manualCutActive, plan.vocalGuard == nil else {
            return nil
        }
        guard let motif = findMotif(bAnalysis: bAnalysis, bAudio: bAudio, plan: plan) else {
            return nil
        }

        let jCut = Double(geometry.rampBeats) + echoOffsetBeats
        let jStart = jCut - Double(teaseBeats)
        let teaseStartTime = outputTime(forBeat: jStart, geometry: geometry)
        let nAExactTime = Double(geometry.nAExact) / geometry.sampleRate

        guard teaseStartTime >= nAExactTime + 0.05, tCut > teaseStartTime + 1.0 else {
            return nil
        }

        return Plan(
            motif: motif,
            jCut: jCut,
            teaseStartTime: teaseStartTime,
            teaseEndTime: tCut
        )
    }

    /// Continuous RampClock beat-to-output-time mapping (supports fractional echoOffsetBeats).
    static func outputTime(forBeat beat: Double, geometry: TransitionGeometry) -> Double {
        if beat >= Double(geometry.rampBeats) {
            return geometry.tB0 + (beat - Double(geometry.rampBeats)) * geometry.periodB
        }
        let bFloor = Int(floor(beat))
        let frac = beat - Double(bFloor)
        let t0 = RampClock.outputTime(
            beat: bFloor,
            loopStart: geometry.tR,
            periodA: geometry.periodA,
            periodB: geometry.periodB,
            rampBeats: geometry.rampBeats
        )
        if frac <= 1e-9 { return t0 }
        let t1 = RampClock.outputTime(
            beat: bFloor + 1,
            loopStart: geometry.tR,
            periodA: geometry.periodA,
            periodB: geometry.periodB,
            rampBeats: geometry.rampBeats
        )
        return t0 + frac * (t1 - t0)
    }

    // MARK: - Chop Gate Schedule

    private struct ChopWindow {
        let startRelBeat: Double
        let endRelBeat: Double
        let gainDB: Double
    }

    /// Generates the 4-bar rhythmic chop pattern relative to tCut (beats -16...0).
    /// Target active-chop RMS rises from -10 dB (bar -4) to -2 dB (bar -1) relative to A.
    private static func chopSchedule() -> [ChopWindow] {
        // Progressively unfolding phrases: 0.45-beat glimpses -> 1-beat -> 2-beat -> full bar into tCut.
        return [
            // Bar -4: two brief glimpses
            ChopWindow(startRelBeat: -14.50, endRelBeat: -14.05, gainDB: -10.0),
            ChopWindow(startRelBeat: -12.50, endRelBeat: -12.05, gainDB: -9.0),
            // Bar -3: two 1-beat phrases on the beat
            ChopWindow(startRelBeat: -11.00, endRelBeat: -10.00, gainDB: -8.0),
            ChopWindow(startRelBeat: -9.00,  endRelBeat: -8.00,  gainDB: -7.0),
            // Bar -2: 1-beat pickup, then a 2-beat half-bar phrase
            ChopWindow(startRelBeat: -8.00,  endRelBeat: -7.00,  gainDB: -6.0),
            ChopWindow(startRelBeat: -6.00,  endRelBeat: -4.00,  gainDB: -5.0),
            // Bar -1: 3.75-beat phrase held straight into tCut
            ChopWindow(startRelBeat: -3.75,  endRelBeat: 0.00,   gainDB: -4.0),
        ]
    }

    /// Continuous musical fade-in over the teaser: smoothstep in dB from -26 dB (u = 0) to 0 dB (u >= 0.75, bar -1).
    public static let fadeFloorDB = -26.0
    public static func fadeInDB(_ u: Double) -> Double {
        let x = Math.clamp(u / 0.75, 0.0, 1.0)
        let s = x * x * (3.0 - 2.0 * x)
        return fadeFloorDB * (1.0 - s)
    }
    /// Sidechain carve depth on A (dB, <= 0), ramping linearly 0 -> -4 dB by bar -1.
    public static func carveDB(_ u: Double) -> Double {
        -4.0 * Math.clamp(u / 0.75, 0.0, 1.0)
    }

    private static func positiveMod(_ a: Int, _ m: Int) -> Int {
        let r = a % m
        return r < 0 ? r + m : r
    }

    // MARK: - 64-bit Stereo Renderer

    struct IsolatedRender {
        let startTimeline: Int
        let left: [Double]
        let right: [Double]
        /// Smooth 0...1 chop gate envelope (8 ms raised-cosine edges) for dynamic A carving.
        let gateEnv: [Double]
    }

    static func renderIsolated(
        _ tease: Plan,
        b: SongAudio,
        bGrid: BeatGrid,
        geometry: TransitionGeometry,
        stretcher: any TimeStretcher,
        origin: Int,
        outputCount: Int,
        aRefLeft: [Double],
        aRefRight: [Double]
    ) -> IsolatedRender? {
        let sr = geometry.sampleRate
        let srcBeats = tease.motif.sourceBeats
        let srcStart = tease.motif.sourceStartBeat
        let tSrc0 = bGrid.time(srcStart)
        let tSrc1 = bGrid.time(srcStart + srcBeats)
        let s0 = max(0, Math.iround(tSrc0 * sr))
        let s1 = min(b.frameCount, Math.iround(tSrc1 * sr))
        let srcLen = s1 - s0
        guard srcLen > 2048 else { return nil }

        // Extract 64-bit stereo motif from B.
        var srcL = [Double](repeating: 0, count: srcLen)
        var srcR = [Double](repeating: 0, count: srcLen)
        for i in 0..<srcLen {
            srcL[i] = Double(b.left[s0 + i]) / 32768.0
            srcR[i] = (s0 + i) < b.right.count ? Double(b.right[s0 + i]) / 32768.0 : srcL[i]
        }

        // Assemble 3 passes (24 beats = 4-beat lead-in + 16-beat teaser + 4-beat tail)
        // with raised-cosine loop seams so Rubber Band R3 has steady-state context.
        let totalBeats = padBeats + teaseBeats + padBeats
        let passes = (totalBeats + srcBeats - 1) / srcBeats
        var assembledL: [Double] = []
        var assembledR: [Double] = []
        assembledL.reserveCapacity(passes * srcLen)
        assembledR.reserveCapacity(passes * srcLen)
        for _ in 0..<passes {
            assembledL.append(contentsOf: srcL)
            assembledR.append(contentsOf: srcR)
        }

        let h = LoopAssembler.crossfadeHalf(sampleRate: sr, loopLength: srcLen)
        if h > 0 {
            for pass in 1..<passes {
                let seam = pass * srcLen
                let start = seam - h
                for i in 0..<(2 * h) {
                    let dest = start + i
                    guard dest >= 0, dest < assembledL.count else { continue }
                    let rel = i - h
                    let maxIdx = max(0, b.frameCount - 1)
                    let outIdx = Math.clamp(s1 + rel, 0, maxIdx)
                    let inIdx = Math.clamp(s0 + rel, 0, maxIdx)
                    let outL = Double(b.left[outIdx]) / 32768.0
                    let outR = outIdx < b.right.count ? Double(b.right[outIdx]) / 32768.0 : outL
                    let inL = Double(b.left[inIdx]) / 32768.0
                    let inR = inIdx < b.right.count ? Double(b.right[inIdx]) / 32768.0 : inL
                    let u = (Double(i) + 0.5) / Double(2 * h)
                    let wIn = 0.5 * (1.0 - cos(Double.pi * u))
                    let wOut = 1.0 - wIn
                    assembledL[dest] = outL * wOut + inL * wIn
                    assembledR[dest] = outR * wOut + inR * wIn
                }
            }
        }

        let j0 = tease.jCut - Double(teaseBeats + padBeats)
        let o0 = outputTime(forBeat: j0, geometry: geometry)

        func barSampleOffset(_ withinBeat: Int) -> Int {
            let t = bGrid.time(srcStart + withinBeat) - tSrc0
            return Math.iround(t * sr)
        }

        var map: [TimeMapPoint] = []
        map.reserveCapacity(totalBeats)
        for step in 1...totalBeats {
            let wrapPass = step / srcBeats
            let within = step % srcBeats
            let inFrame = wrapPass * srcLen + barSampleOffset(within)
            let outTime = outputTime(forBeat: j0 + Double(step), geometry: geometry)
            let outFrame = Math.iround((outTime - o0) * sr)
            if inFrame <= 0 || outFrame <= 0 { continue }
            if let last = map.last, inFrame <= last.inputFrame || outFrame <= last.outputFrame {
                continue
            }
            map.append(TimeMapPoint(inputFrame: inFrame, outputFrame: outFrame))
        }
        guard let lastPoint = map.last, lastPoint.inputFrame > 0, lastPoint.outputFrame > 0 else {
            return nil
        }
        let overallRatio = Double(lastPoint.outputFrame) / Double(lastPoint.inputFrame)

        guard let stretched = try? stretcher.stretch(
            left: assembledL,
            right: assembledR,
            sampleRate: sr,
            map: map,
            overallRatio: overallRatio
        ) else {
            return nil
        }

        // Render window: from teaseStartTime (bar -4) through tCut + 2 bars of dub-delay tail.
        let tailDuration = 8.0 * geometry.periodB
        let renderEndTime = min(tease.teaseEndTime + tailDuration, Double(geometry.nBExact) / sr)
        let winStart = max(max(origin, geometry.nAExact), Math.iround(tease.teaseStartTime * sr))
        let winEnd = min(min(origin + outputCount, geometry.nBExact), Math.iround(renderEndTime * sr))
        let winCount = winEnd - winStart
        guard winCount > 64 else { return nil }

        let baseMo = Math.iround(o0 * sr)
        let tStart = tease.teaseStartTime
        let tCut = tease.teaseEndTime
        let teaseSpan = max(1e-6, tCut - tStart)

        // Step 1: Extract stretched stereo signal and apply 64-bit LR24 HPF (480 Hz)
        // + +3.5 dB saw-bite presence shelf (1800 Hz) + progressive Cytomic TPT SVF LPF (2400 -> 9000 Hz).
        var filtL = [Double](repeating: 0, count: winCount)
        var filtR = [Double](repeating: 0, count: winCount)
        var hpfL = LR24HPF(cutoffHz: hpfHz, sampleRate: sr)
        var hpfR = LR24HPF(cutoffHz: hpfHz, sampleRate: sr)
        var shelfL = Biquad.highShelf(cutoffHz: presenceShelfHz, gainDB: presenceShelfDB, q: 1.0 / sqrt(2.0), sampleRate: sr)
        var shelfR = Biquad.highShelf(cutoffHz: presenceShelfHz, gainDB: presenceShelfDB, q: 1.0 / sqrt(2.0), sampleRate: sr)
        var lpfL = TPTLowPass(q: 0.78)
        var lpfR = TPTLowPass(q: 0.78)

        let lpfRatio = lpfEndHz / lpfStartHz
        let cutIdx = max(0, min(winCount, Math.iround(tCut * sr) - winStart))

        // Warm up filters with 0.25s lead-in from stretched buffer so bar -4 has zero startup transient.
        let warmSamples = Math.iround(0.25 * sr)
        for k in stride(from: warmSamples, through: 1, by: -1) {
            let sIdx = (winStart - k) - baseMo
            let xl = (sIdx >= 0 && sIdx < stretched.left.count) ? stretched.left[sIdx] : 0.0
            let xr = (sIdx >= 0 && sIdx < stretched.right.count) ? stretched.right[sIdx] : xl
            _ = lpfL.process(shelfL.process(hpfL.process(xl)), cutoffHz: lpfStartHz, sampleRate: sr)
            _ = lpfR.process(shelfR.process(hpfR.process(xr)), cutoffHz: lpfStartHz, sampleRate: sr)
        }

        for i in 0..<cutIdx {
            let timeline = winStart + i
            let sIdx = timeline - baseMo
            let xl = (sIdx >= 0 && sIdx < stretched.left.count) ? stretched.left[sIdx] : 0.0
            let xr = (sIdx >= 0 && sIdx < stretched.right.count) ? stretched.right[sIdx] : xl
            let t = Double(timeline) / sr
            let u = min(1.0, max(0.0, (t - tStart) / teaseSpan))
            let fc = lpfStartHz * pow(lpfRatio, u)
            filtL[i] = lpfL.process(shelfL.process(hpfL.process(xl)), cutoffHz: fc, sampleRate: sr)
            filtR[i] = lpfR.process(shelfR.process(hpfR.process(xr)), cutoffHz: fc, sampleRate: sr)
        }

        // Step 2: Measure overall A and filtered saw RMS over [tStart, tCut].
        var aSq = 0.0
        var aCnt = 0
        var sSq = 0.0
        for i in 0..<cutIdx {
            let sl = filtL[i]
            let srVal = filtR[i]
            sSq += 0.5 * (sl * sl + srVal * srVal)
            let aIdx = (winStart + i) - origin
            if aIdx >= 0 && aIdx < aRefLeft.count {
                let al = aRefLeft[aIdx]
                let ar = aIdx < aRefRight.count ? aRefRight[aIdx] : al
                aSq += 0.5 * (al * al + ar * ar)
                aCnt += 1
            }
        }
        let overallSawRMS = sqrt(max(1e-12, sSq / Double(max(1, cutIdx))))
        let overallARMS = aCnt > 0 ? sqrt(max(1e-12, aSq / Double(aCnt))) : 0.1

        // Step 3: Build tempo-locked rhythmic chop envelope (8 ms raised-cosine edges)
        // with per-chop active-RMS calibration so every hit lands cleanly at its target dB rel A.
        var dryL = [Double](repeating: 0, count: winCount)
        var dryR = [Double](repeating: 0, count: winCount)
        var gateEnv = [Double](repeating: 0, count: winCount)
        let chops = chopSchedule()
        let edgeSamples = max(1, Math.iround(gateEdgeSeconds * sr))

        for chop in chops {
            let cStartTime = outputTime(forBeat: tease.jCut + chop.startRelBeat, geometry: geometry)
            let cEndTime = min(tCut, outputTime(forBeat: tease.jCut + chop.endRelBeat, geometry: geometry))
            let i0 = max(0, Math.iround(cStartTime * sr) - winStart)
            let i1 = min(cutIdx, Math.iround(cEndTime * sr) - winStart)
            let len = i1 - i0
            guard len > 2 else { continue }

            // Blend local chop saw RMS with overall saw RMS so filter sweep on bar -4 stays on-target
            // without over-amplifying any quiet gap inside a motif.
            var cSq = 0.0
            for idx in i0..<i1 {
                cSq += 0.5 * (filtL[idx] * filtL[idx] + filtR[idx] * filtR[idx])
            }
            let localSawRMS = sqrt(max(1e-12, cSq / Double(len)))
            let refSawRMS = 0.65 * localSawRMS + 0.35 * overallSawRMS
            let chopMatch = Math.clamp(overallARMS / max(1e-6, refSawRMS), 0.25, 16.0)
            let uChop = Math.clamp((cStartTime - tStart) / teaseSpan, 0.0, 1.0)
            let gain = chopMatch * Math.fromDB(chop.gainDB + fadeInDB(uChop))

            let phraseEdge = (chop.endRelBeat - chop.startRelBeat) >= 1.0 ? max(edgeSamples, Math.iround(0.012 * sr)) : edgeSamples
            let eLen = min(phraseEdge, len / 2)
            for k in 0..<len {
                let w: Double
                if k < eLen {
                    let u = (Double(k) + 0.5) / Double(eLen)
                    w = 0.5 * (1.0 - cos(Double.pi * u))
                } else if k >= len - eLen {
                    let u = (Double(len - 1 - k) + 0.5) / Double(eLen)
                    w = 0.5 * (1.0 - cos(Double.pi * u))
                } else {
                    w = 1.0
                }
                let idx = i0 + k
                dryL[idx] += filtL[idx] * gain * w
                dryR[idx] += filtR[idx] * gain * w
                if w > gateEnv[idx] { gateEnv[idx] = w }
            }
        }

        // Step 4: Subtle tempo-synced stereo ping-pong dub delay (0.75 * periodB, feedback 0.38,
        // 500 Hz HPF + 5500 Hz LPF in feedback, 28% wet).
        let delayBase = 0.75 * geometry.periodB
        let delaySamplesL = max(1, Math.iround((delayBase - 0.004) * sr))
        let delaySamplesR = max(1, Math.iround((delayBase + 0.004) * sr))
        var bufL = [Double](repeating: 0, count: delaySamplesL)
        var bufR = [Double](repeating: 0, count: delaySamplesR)
        var idxL = 0
        var idxR = 0
        var fbHpfL = OnePoleHPF(cutoffHz: 500.0, sampleRate: sr)
        var fbHpfR = OnePoleHPF(cutoffHz: 500.0, sampleRate: sr)
        var fbLpfL = OnePoleLPF(cutoffHz: 5500.0, sampleRate: sr)
        var fbLpfR = OnePoleLPF(cutoffHz: 5500.0, sampleRate: sr)
        let fb = 0.38
        let wetMix = 0.28

        var outL = [Double](repeating: 0, count: winCount)
        var outR = [Double](repeating: 0, count: winCount)

        let tailFadeSamples = min(winCount - cutIdx, Math.iround(2.0 * geometry.periodB * sr))
        let tailFadeStart = winCount - tailFadeSamples

        for i in 0..<winCount {
            let dl = dryL[i]
            let dr = dryR[i]

            let tapL = bufL[idxL]
            let tapR = bufR[idxR]

            let nextL = dl + fb * fbLpfL.process(fbHpfL.process(tapR))
            let nextR = dr + fb * fbLpfR.process(fbHpfR.process(tapL))
            bufL[idxL] = nextL
            bufR[idxR] = nextR
            idxL += 1; if idxL >= delaySamplesL { idxL = 0 }
            idxR += 1; if idxR >= delaySamplesR { idxR = 0 }

            var yl = dl + wetMix * tapL
            var yr = dr + wetMix * tapR

            if i >= tailFadeStart && tailFadeSamples > 0 {
                let u = Double(i - tailFadeStart) / Double(tailFadeSamples)
                let fade = 0.5 * (1.0 + cos(Double.pi * min(1.0, max(0.0, u))))
                yl *= fade
                yr *= fade
            }

            outL[i] = yl
            outR[i] = yr
        }

        return IsolatedRender(startTimeline: winStart, left: outL, right: outR, gateEnv: gateEnv)
    }

    static func apply(
        _ tease: Plan,
        b: SongAudio,
        bGrid: BeatGrid,
        geometry: TransitionGeometry,
        stretcher: any TimeStretcher,
        origin: Int,
        outLeft: inout [Double],
        outRight: inout [Double],
        contribAL: inout [Double],
        contribAR: inout [Double],
        contribBL: inout [Double],
        contribBR: inout [Double],
        aGain: Double,
        bGain: Double,
        aRefLeft: [Double],
        aRefRight: [Double]
    ) {
        guard let rendered = renderIsolated(
            tease,
            b: b,
            bGrid: bGrid,
            geometry: geometry,
            stretcher: stretcher,
            origin: origin,
            outputCount: outLeft.count,
            aRefLeft: aRefLeft,
            aRefRight: aRefRight
        ) else {
            return
        }

        let sr = geometry.sampleRate
        let outputCount = outLeft.count

        // Prepare 64-bit LR24 HPF at 500 Hz on A's rest band for click-free dynamic upper-mid carving
        // during active chop hits (keeps A's bass and low-mids <500 Hz 100% solid).
        var aCarveHpfL = LR24HPF(cutoffHz: aCarveHz, sampleRate: sr)
        var aCarveHpfR = LR24HPF(cutoffHz: aCarveHz, sampleRate: sr)
        let warm = Math.iround(0.25 * sr)
        for k in stride(from: warm, through: 1, by: -1) {
            let aIdx = (rendered.startTimeline - k) - origin
            if aIdx >= 0 && aIdx < aRefLeft.count {
                _ = aCarveHpfL.process(aRefLeft[aIdx])
                _ = aCarveHpfR.process(aIdx < aRefRight.count ? aRefRight[aIdx] : aRefLeft[aIdx])
            }
        }

        for i in 0..<rendered.left.count {
            let timeline = rendered.startTimeline + i
            let dst = timeline - origin
            let aHighL: Double
            let aHighR: Double
            if dst >= 0 && dst < aRefLeft.count {
                aHighL = aCarveHpfL.process(aRefLeft[dst])
                aHighR = aCarveHpfR.process(dst < aRefRight.count ? aRefRight[dst] : aRefLeft[dst])
            } else {
                aHighL = 0
                aHighR = 0
            }

            guard timeline >= geometry.nAExact, timeline < geometry.nBExact else { continue }
            guard dst >= 0, dst < outputCount else { continue }

            // Dynamic -4 dB upper-mid (>500 Hz) carve on A ONLY when a saw chop gate is open.
            let g = rendered.gateEnv[i]
            if g > 1e-6 {
                let time = Double(timeline) / sr
                let fader = Curves.raisedCosine(
                    time,
                    geometry.tB0 - 4.0 * geometry.periodB,
                    geometry.tB0,
                    1.0,
                    aGain
                )
                let uT = Math.clamp((time - tease.teaseStartTime) / max(1e-6, tease.teaseEndTime - tease.teaseStartTime), 0.0, 1.0)
                let depth = 1.0 - Math.fromDB(carveDB(uT))
                let carveL = depth * g * aHighL * fader
                let carveR = depth * g * aHighR * fader
                outLeft[dst] -= carveL
                outRight[dst] -= carveR
                contribAL[dst] -= carveL
                contribAR[dst] -= carveR
            }

            let sl = rendered.left[i] * bGain
            let srVal = rendered.right[i] * bGain
            outLeft[dst] += sl
            outRight[dst] += srVal
            contribBL[dst] += sl
            contribBR[dst] += srVal
        }
    }
}

