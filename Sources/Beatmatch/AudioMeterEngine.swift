#if os(macOS)
import Accelerate
import Foundation
import os

/// Fixed-size, pre-allocated stereo ring buffer (kept for optional audio-tap callers).
///
/// Audio thread writes use os_unfair_lock_trylock — strictly wait-free, zero allocations,
/// and zero DSP on the audio thread.
final class AudioMeterRingBuffer: @unchecked Sendable {
    static let capacity = 4096
    private static let mask = capacity - 1

    private var lock = os_unfair_lock_s()
    private let leftBuf: UnsafeMutablePointer<Float>
    private let rightBuf: UnsafeMutablePointer<Float>
    private var writeIndex: Int = 0
    private var totalWritten: Int = 0

    init() {
        leftBuf = .allocate(capacity: Self.capacity)
        rightBuf = .allocate(capacity: Self.capacity)
        leftBuf.initialize(repeating: 0, count: Self.capacity)
        rightBuf.initialize(repeating: 0, count: Self.capacity)
    }

    deinit {
        leftBuf.deallocate()
        rightBuf.deallocate()
    }

    @inline(__always)
    func write(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        guard os_unfair_lock_trylock(&lock) else { return }

        let cap = Self.capacity
        let mask = Self.mask
        let srcOffset = count > cap ? (count - cap) : 0
        let n = min(count, cap)
        var w = writeIndex & mask

        let first = min(n, cap - w)
        if first > 0 {
            leftBuf.advanced(by: w).update(from: left.advanced(by: srcOffset), count: first)
            rightBuf.advanced(by: w).update(from: right.advanced(by: srcOffset), count: first)
        }
        let second = n - first
        if second > 0 {
            leftBuf.update(from: left.advanced(by: srcOffset + first), count: second)
            rightBuf.update(from: right.advanced(by: srcOffset + first), count: second)
        }
        w = (w + n) & mask
        writeIndex = w
        totalWritten &+= n

        os_unfair_lock_unlock(&lock)
    }

    func readLatest(intoLeft dstL: UnsafeMutablePointer<Float>, intoRight dstR: UnsafeMutablePointer<Float>, count: Int) -> Int {
        let n = min(count, Self.capacity)
        guard n > 0 else { return 0 }

        os_unfair_lock_lock(&lock)
        let available = min(totalWritten, n)
        if available == 0 {
            os_unfair_lock_unlock(&lock)
            return 0
        }
        let cap = Self.capacity
        let mask = Self.mask
        let start = (writeIndex - available) & mask
        let first = min(available, cap - start)
        if first > 0 {
            dstL.update(from: leftBuf.advanced(by: start), count: first)
            dstR.update(from: rightBuf.advanced(by: start), count: first)
        }
        let second = available - first
        if second > 0 {
            dstL.advanced(by: first).update(from: leftBuf, count: second)
            dstR.advanced(by: first).update(from: rightBuf, count: second)
        }
        os_unfair_lock_unlock(&lock)
        return available
    }

    func reset() {
        os_unfair_lock_lock(&lock)
        leftBuf.update(repeating: 0, count: Self.capacity)
        rightBuf.update(repeating: 0, count: Self.capacity)
        writeIndex = 0
        totalWritten = 0
        os_unfair_lock_unlock(&lock)
    }
}

struct AudioMeterSnapshot: Sendable {
    static let bandCount = 32
    static let scopeCount = 512
    static let goniometerCount = 256

    /// Reference level: 0 VU = -14 dBFS (ideal for mastered music).
    static let vuReferenceDBFS: Float = -14.0

    var vuLeftDB: Float
    var vuRightDB: Float
    /// Normalized needle deflection in 0...1 (-20 VU -> 0.0, 0 VU -> ~0.69, +3 VU -> 1.0).
    var vuLeftNorm: Float
    var vuRightNorm: Float

    var peakLeftDB: Float
    var peakRightDB: Float
    var peakHoldLeftDB: Float
    var peakHoldRightDB: Float
    var peakLEDLeft: Bool
    var peakLEDRight: Bool

    var rmsLeftDB: Float
    var rmsRightDB: Float
    var momentaryLUFS: Float
    var phaseCorrelation: Float

    var spectrum: [Float]
    var spectrumPeakHold: [Float]

    var scopeLeft: [Float]
    var scopeRight: [Float]

    var goniometerX: [Float]
    var goniometerY: [Float]

    var isAtRest: Bool

    static let silent = AudioMeterSnapshot(
        vuLeftDB: -20,
        vuRightDB: -20,
        vuLeftNorm: 0,
        vuRightNorm: 0,
        peakLeftDB: -60,
        peakRightDB: -60,
        peakHoldLeftDB: -60,
        peakHoldRightDB: -60,
        peakLEDLeft: false,
        peakLEDRight: false,
        rmsLeftDB: -60,
        rmsRightDB: -60,
        momentaryLUFS: -60,
        phaseCorrelation: 0,
        spectrum: [Float](repeating: 0, count: bandCount),
        spectrumPeakHold: [Float](repeating: 0, count: bandCount),
        scopeLeft: [Float](repeating: 0, count: scopeCount),
        scopeRight: [Float](repeating: 0, count: scopeCount),
        goniometerX: [Float](repeating: 0, count: goniometerCount),
        goniometerY: [Float](repeating: 0, count: goniometerCount),
        isAtRest: true
    )
}

/// Featherweight vDSP metering engine.
/// Pre-allocates all FFT & scratch buffers once; designed for display-synced 60 fps updates (<0.1 ms/frame).
final class AudioMeterEngine {
    static let fftSize = 1024
    static let fftLog2n: vDSP_Length = 10
    static let halfFFT = fftSize / 2
    /// Oscilloscope displays 1024 samples (~21.3 ms at 48 kHz) mapped to 512 crisp points.
    static let scopeWindowSamples = 1024
    /// Total read window: 1024 samples of trigger search headroom + 1024-sample displayed window.
    static let analysisWindowSize = 2048
    static let bandCount = AudioMeterSnapshot.bandCount
    static let scopeCount = AudioMeterSnapshot.scopeCount
    static let goniometerCount = AudioMeterSnapshot.goniometerCount

    private var sampleRate: Double

    // Pre-allocated scratch buffers
    private let bufL: UnsafeMutablePointer<Float>
    private let bufR: UnsafeMutablePointer<Float>
    private let monoBuf: UnsafeMutablePointer<Float>
    private let windowedBuf: UnsafeMutablePointer<Float>
    private let hannWindow: UnsafeMutablePointer<Float>
    private let splitReal: UnsafeMutablePointer<Float>
    private let splitImag: UnsafeMutablePointer<Float>
    private let magnitudes: UnsafeMutablePointer<Float>
    private let fftSetup: FFTSetup?

    // Precomputed 32 log-spaced FFT bin ranges (20 Hz .. 20 kHz)
    private var bandBinRanges: [(lo: Int, hi: Int)] = []

    // Persistent ballistic state
    private var vuLinearL: Float = 0
    private var vuLinearR: Float = 0
    private var peakHoldL: Float = -60
    private var peakHoldR: Float = -60
    private var peakHoldTimerL: Float = 0
    private var peakHoldTimerR: Float = 0
    private var peakLEDTimerL: Float = 0
    private var peakLEDTimerR: Float = 0
    private var smoothedPhase: Float = 0
    private var smoothedLUFS: Float = -60

    private var spectrumSmooth: [Float]
    private var spectrumPeak: [Float]
    private var spectrumPeakTimers: [Float]
    private var scopeL: [Float]
    private var scopeR: [Float]
    private var gonioX: [Float]
    private var gonioY: [Float]

    init(sampleRate: Double = 48_000) {
        self.sampleRate = max(8_000, sampleRate)
        let winN = Self.analysisWindowSize
        let fftN = Self.fftSize
        let half = Self.halfFFT

        bufL = .allocate(capacity: winN)
        bufR = .allocate(capacity: winN)
        monoBuf = .allocate(capacity: winN)
        windowedBuf = .allocate(capacity: fftN)
        hannWindow = .allocate(capacity: fftN)
        splitReal = .allocate(capacity: half)
        splitImag = .allocate(capacity: half)
        magnitudes = .allocate(capacity: half)

        bufL.initialize(repeating: 0, count: winN)
        bufR.initialize(repeating: 0, count: winN)
        monoBuf.initialize(repeating: 0, count: winN)
        windowedBuf.initialize(repeating: 0, count: fftN)
        hannWindow.initialize(repeating: 0, count: fftN)
        splitReal.initialize(repeating: 0, count: half)
        splitImag.initialize(repeating: 0, count: half)
        magnitudes.initialize(repeating: 0, count: half)

        vDSP_hann_window(hannWindow, vDSP_Length(fftN), Int32(vDSP_HANN_NORM))
        fftSetup = vDSP_create_fftsetup(Self.fftLog2n, FFTRadix(kFFTRadix2))

        spectrumSmooth = [Float](repeating: 0, count: Self.bandCount)
        spectrumPeak = [Float](repeating: 0, count: Self.bandCount)
        spectrumPeakTimers = [Float](repeating: 0, count: Self.bandCount)
        scopeL = [Float](repeating: 0, count: Self.scopeCount)
        scopeR = [Float](repeating: 0, count: Self.scopeCount)
        gonioX = [Float](repeating: 0, count: Self.goniometerCount)
        gonioY = [Float](repeating: 0, count: Self.goniometerCount)

        rebuildBandRanges()
    }

    deinit {
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
        bufL.deallocate()
        bufR.deallocate()
        monoBuf.deallocate()
        windowedBuf.deallocate()
        hannWindow.deallocate()
        splitReal.deallocate()
        splitImag.deallocate()
        magnitudes.deallocate()
    }

    func updateSampleRate(_ rate: Double) {
        guard rate > 8_000, abs(rate - sampleRate) > 1.0 else { return }
        sampleRate = rate
        rebuildBandRanges()
    }

    private func rebuildBandRanges() {
        let minFreq = 20.0
        let maxFreq = min(20_000.0, sampleRate * 0.48)
        let binHz = sampleRate / Double(Self.fftSize)
        var ranges: [(lo: Int, hi: Int)] = []
        ranges.reserveCapacity(Self.bandCount)
        for i in 0..<Self.bandCount {
            let f0 = minFreq * pow(maxFreq / minFreq, Double(i) / Double(Self.bandCount))
            let f1 = minFreq * pow(maxFreq / minFreq, Double(i + 1) / Double(Self.bandCount))
            let lo = max(1, min(Self.halfFFT - 1, Int(floor(f0 / binHz))))
            let hi = max(lo + 1, min(Self.halfFFT, Int(ceil(f1 / binHz))))
            ranges.append((lo, hi))
        }
        bandBinRanges = ranges
    }

    func reset() {
        vuLinearL = 0
        vuLinearR = 0
        peakHoldL = -60
        peakHoldR = -60
        peakHoldTimerL = 0
        peakHoldTimerR = 0
        peakLEDTimerL = 0
        peakLEDTimerR = 0
        smoothedPhase = 0
        smoothedLUFS = -60
        for i in 0..<Self.bandCount {
            spectrumSmooth[i] = 0
            spectrumPeak[i] = 0
            spectrumPeakTimers[i] = 0
        }
        for i in 0..<Self.scopeCount {
            scopeL[i] = 0
            scopeR[i] = 0
        }
        for i in 0..<Self.goniometerCount {
            gonioX[i] = 0
            gonioY[i] = 0
        }
    }

    /// Direct zero-copy metering entry point: caller fills pre-allocated scratch buffers
    /// directly from in-memory scheduled PCM buffers at the exact audible sample clock.
    func processDirect(
        dt: Float,
        isPlaying: Bool,
        fill: (_ dstL: UnsafeMutablePointer<Float>, _ dstR: UnsafeMutablePointer<Float>, _ count: Int) -> Int
    ) -> AudioMeterSnapshot {
        if !isPlaying {
            return decayTowardsRest(dt: dt)
        }
        let n = fill(bufL, bufR, Self.analysisWindowSize)
        if n < 64 {
            return decayTowardsRest(dt: dt)
        }
        return processBlock(left: bufL, right: bufR, count: n, dt: dt)
    }

    func process(from ring: AudioMeterRingBuffer, dt: Float, isPlaying: Bool) -> AudioMeterSnapshot {
        if !isPlaying {
            return decayTowardsRest(dt: dt)
        }
        let n = ring.readLatest(intoLeft: bufL, intoRight: bufR, count: Self.analysisWindowSize)
        if n < 64 {
            return decayTowardsRest(dt: dt)
        }
        return processBlock(left: bufL, right: bufR, count: n, dt: dt)
    }

    /// Runs all vDSP metering on a stereo block (ideally 2048 frames: newest 1024 for FFT/VU/Phase/Gonio,
    /// full 2048 for hysteresis-triggered 1024-sample oscilloscope). Exposed for direct headless testing.
    func processBlock(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        count: Int,
        dt: Float
    ) -> AudioMeterSnapshot {
        let totalN = min(count, Self.analysisWindowSize)
        let meterN = min(totalN, Self.fftSize)
        let meterOffset = totalN - meterN
        let mLeft = left.advanced(by: meterOffset)
        let mRight = right.advanced(by: meterOffset)
        let clampedDT = max(0.004, min(0.1, dt))
        let vLen = vDSP_Length(meterN)

        // 1. RMS & Peak (vDSP) on newest 1024 frames
        var rmsL: Float = 0
        var rmsR: Float = 0
        var peakL: Float = 0
        var peakR: Float = 0
        vDSP_rmsqv(mLeft, 1, &rmsL, vLen)
        vDSP_rmsqv(mRight, 1, &rmsR, vLen)
        vDSP_maxmgv(mLeft, 1, &peakL, vLen)
        vDSP_maxmgv(mRight, 1, &peakR, vLen)

        let rmsLDB = linearToDB(rmsL)
        let rmsRDB = linearToDB(rmsR)
        let peakLDB = linearToDB(peakL)
        let peakRDB = linearToDB(peakR)

        // 2. Analog VU ballistics (~300 ms integration time constant, frame-rate independent)
        let vuAlpha = 1.0 - exp(-clampedDT / 0.12)
        vuLinearL += (rmsL - vuLinearL) * vuAlpha
        vuLinearR += (rmsR - vuLinearR) * vuAlpha

        let vuLDB = max(-20, min(3, linearToDB(vuLinearL) - AudioMeterSnapshot.vuReferenceDBFS))
        let vuRDB = max(-20, min(3, linearToDB(vuLinearR) - AudioMeterSnapshot.vuReferenceDBFS))
        let vuLNorm = vuDBToNormalized(vuLDB)
        let vuRNorm = vuDBToNormalized(vuRDB)

        // 3. Peak hold & red Peak LED (1.5 s hold, true digital clip warning >= -0.5 dBFS)
        if peakLDB >= peakHoldL {
            peakHoldL = peakLDB
            peakHoldTimerL = 1.5
        } else if peakHoldTimerL > 0 {
            peakHoldTimerL = max(0, peakHoldTimerL - clampedDT)
        } else {
            peakHoldL = max(-60, peakHoldL - 18.0 * clampedDT)
        }

        if peakRDB >= peakHoldR {
            peakHoldR = peakRDB
            peakHoldTimerR = 1.5
        } else if peakHoldTimerR > 0 {
            peakHoldTimerR = max(0, peakHoldTimerR - clampedDT)
        } else {
            peakHoldR = max(-60, peakHoldR - 18.0 * clampedDT)
        }

        if peakLDB >= -0.5 {
            peakLEDTimerL = 1.5
        } else {
            peakLEDTimerL = max(0, peakLEDTimerL - clampedDT)
        }
        if peakRDB >= -0.5 {
            peakLEDTimerR = 1.5
        } else {
            peakLEDTimerR = max(0, peakLEDTimerR - clampedDT)
        }

        // 4. Momentary stereo loudness (~400 ms window)
        let stereoPower = 0.5 * (rmsL * rmsL + rmsR * rmsR)
        let instLUFS = stereoPower > 1e-12 ? (10.0 * log10f(stereoPower) - 0.691) : -60.0
        let lufsAlpha = 1.0 - exp(-clampedDT / 0.20)
        smoothedLUFS += (max(-60, instLUFS) - smoothedLUFS) * lufsAlpha

        // 5. Phase correlation: dot(L, R) / sqrt(dot(L, L) * dot(R, R))
        var dotLR: Float = 0
        var dotLL: Float = 0
        var dotRR: Float = 0
        vDSP_dotpr(mLeft, 1, mRight, 1, &dotLR, vLen)
        vDSP_dotpr(mLeft, 1, mLeft, 1, &dotLL, vLen)
        vDSP_dotpr(mRight, 1, mRight, 1, &dotRR, vLen)
        let denom = sqrtf(dotLL * dotRR)
        let instPhase: Float = denom > 1e-9 ? max(-1, min(1, dotLR / denom)) : 0
        let phaseAlpha = 1.0 - exp(-clampedDT / 0.10)
        smoothedPhase += (instPhase - smoothedPhase) * phaseAlpha

        // 6. Mono sum = 0.5 * (L + R) across full analysis window for FFT & scope trigger
        var halfScale: Float = 0.5
        vDSP_vasm(left, 1, right, 1, &halfScale, monoBuf, 1, vDSP_Length(totalN))

        // 7. 1024-pt real vDSP FFT -> 32 log-spaced bands (newest 1024 samples)
        if let setup = fftSetup, meterN == Self.fftSize {
            vDSP_vmul(monoBuf.advanced(by: meterOffset), 1, hannWindow, 1, windowedBuf, 1, vDSP_Length(Self.fftSize))
            windowedBuf.withMemoryRebound(to: DSPComplex.self, capacity: Self.halfFFT) { complexPtr in
                var split = DSPSplitComplex(realp: splitReal, imagp: splitImag)
                vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(Self.halfFFT))
                vDSP_fft_zrip(setup, &split, 1, Self.fftLog2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, magnitudes, 1, vDSP_Length(Self.halfFFT))
            }

            let invScale: Float = 2.0 / Float(Self.fftSize)
            let riseAlpha: Float = 1.0 - exp(-clampedDT / 0.042)
            let fallAlpha: Float = 1.0 - exp(-clampedDT / 0.14)

            for b in 0..<Self.bandCount {
                let range = bandBinRanges[b]
                var peakMag: Float = 0
                let countBins = range.hi - range.lo
                if countBins == 1 {
                    peakMag = magnitudes[range.lo]
                } else if countBins > 1 {
                    vDSP_maxv(magnitudes.advanced(by: range.lo), 1, &peakMag, vDSP_Length(countBins))
                }
                let db = linearToDB(peakMag * invScale)
                let norm = max(0, min(1, (db + 60.0) / 60.0))

                if norm > spectrumSmooth[b] {
                    spectrumSmooth[b] += (norm - spectrumSmooth[b]) * riseAlpha
                } else {
                    spectrumSmooth[b] += (norm - spectrumSmooth[b]) * fallAlpha
                }

                if spectrumSmooth[b] >= spectrumPeak[b] {
                    spectrumPeak[b] = spectrumSmooth[b]
                    spectrumPeakTimers[b] = 0.65
                } else if spectrumPeakTimers[b] > 0 {
                    spectrumPeakTimers[b] = max(0, spectrumPeakTimers[b] - clampedDT)
                } else {
                    spectrumPeak[b] = max(0, spectrumPeak[b] - 0.55 * clampedDT)
                }
            }
        }

        // 8. Hysteresis-armed rising-edge triggered stereo oscilloscope:
        //    1024-sample window (~21.3 ms at 48 kHz) mapped to 512 sub-sample interpolated points.
        //    Selects the MOST RECENT clean armed rising zero-crossing so the trace stays
        //    locked, jitter-free, and right on top of the live audible beat.
        let scopeWindow = min(Self.scopeWindowSamples, totalN)
        let maxTrigger = max(0, totalN - scopeWindow)
        var peakMono: Float = 0
        vDSP_maxmgv(monoBuf, 1, &peakMono, vDSP_Length(totalN))
        let hyst = max(0.015, peakMono * 0.12)

        var armed = false
        var foundTrigger = false
        var latestTriggerPos: Float = Float(maxTrigger)

        if maxTrigger >= 1 {
            if monoBuf[0] <= -hyst { armed = true }
            for i in 1...maxTrigger {
                let prev = monoBuf[i - 1]
                let curr = monoBuf[i]
                if prev <= -hyst {
                    armed = true
                }
                if armed && prev <= 0 && curr > 0 {
                    let slope = curr - prev
                    let frac: Float = slope > 1e-6 ? max(0, min(1, -prev / slope)) : 0
                    latestTriggerPos = Float(i - 1) + frac
                    foundTrigger = true
                    armed = false
                }
            }
        }

        let startPos = foundTrigger ? latestTriggerPos : Float(maxTrigger)
        let scopeN = Self.scopeCount
        let step = scopeWindow > 1 ? Float(scopeWindow - 1) / Float(scopeN - 1) : 0
        let lastIdx = totalN - 1
        for i in 0..<scopeN {
            let pos = startPos + Float(i) * step
            let idx0 = min(lastIdx, max(0, Int(pos)))
            let idx1 = min(lastIdx, idx0 + 1)
            let f = pos - Float(idx0)
            let l = left[idx0] + (left[idx1] - left[idx0]) * f
            let r = right[idx0] + (right[idx1] - right[idx0]) * f
            scopeL[i] = max(-1, min(1, l))
            scopeR[i] = max(-1, min(1, r))
        }

        // 9. 256-pt stereo Lissajous goniometer on newest 1024 samples
        //    (45 deg rotated: X = (L - R)/sqrt(2), Y = (L + R)/sqrt(2))
        let gonioN = Self.goniometerCount
        let strideStep = max(1, meterN / gonioN)
        let invSqrt2: Float = 0.70710678
        for i in 0..<gonioN {
            let idx = min(meterN - 1, i * strideStep)
            let l = mLeft[idx]
            let r = mRight[idx]
            gonioX[i] = max(-1, min(1, (l - r) * invSqrt2))
            gonioY[i] = max(-1, min(1, (l + r) * invSqrt2))
        }

        return AudioMeterSnapshot(
            vuLeftDB: vuLDB,
            vuRightDB: vuRDB,
            vuLeftNorm: vuLNorm,
            vuRightNorm: vuRNorm,
            peakLeftDB: peakLDB,
            peakRightDB: peakRDB,
            peakHoldLeftDB: peakHoldL,
            peakHoldRightDB: peakHoldR,
            peakLEDLeft: peakLEDTimerL > 0,
            peakLEDRight: peakLEDTimerR > 0,
            rmsLeftDB: rmsLDB,
            rmsRightDB: rmsRDB,
            momentaryLUFS: smoothedLUFS,
            phaseCorrelation: smoothedPhase,
            spectrum: spectrumSmooth,
            spectrumPeakHold: spectrumPeak,
            scopeLeft: scopeL,
            scopeRight: scopeR,
            goniometerX: gonioX,
            goniometerY: gonioY,
            isAtRest: false
        )
    }

    private func decayTowardsRest(dt: Float) -> AudioMeterSnapshot {
        let clampedDT = max(0.004, min(0.1, dt))
        let decay = exp(-clampedDT / 0.12)
        let traceDecay = exp(-clampedDT / 0.075)
        vuLinearL *= decay
        vuLinearR *= decay
        if vuLinearL < 1e-4 { vuLinearL = 0 }
        if vuLinearR < 1e-4 { vuLinearR = 0 }

        peakHoldTimerL = max(0, peakHoldTimerL - clampedDT)
        peakHoldTimerR = max(0, peakHoldTimerR - clampedDT)
        if peakHoldTimerL == 0 { peakHoldL = max(-60, peakHoldL - 36.0 * clampedDT) }
        if peakHoldTimerR == 0 { peakHoldR = max(-60, peakHoldR - 36.0 * clampedDT) }

        peakLEDTimerL = max(0, peakLEDTimerL - clampedDT)
        peakLEDTimerR = max(0, peakLEDTimerR - clampedDT)
        smoothedPhase *= decay
        if abs(smoothedPhase) < 0.005 { smoothedPhase = 0 }
        smoothedLUFS = max(-60, smoothedLUFS - 36.0 * clampedDT)

        var maxSpec: Float = 0
        for i in 0..<Self.bandCount {
            spectrumSmooth[i] *= decay
            if spectrumSmooth[i] < 0.003 { spectrumSmooth[i] = 0 }
            spectrumPeak[i] = max(0, spectrumPeak[i] - 0.9 * clampedDT)
            if spectrumPeak[i] < 0.003 { spectrumPeak[i] = 0 }
            maxSpec = max(maxSpec, max(spectrumSmooth[i], spectrumPeak[i]))
        }
        var maxScope: Float = 0
        for i in 0..<Self.scopeCount {
            scopeL[i] *= traceDecay
            scopeR[i] *= traceDecay
            if abs(scopeL[i]) < 0.002 { scopeL[i] = 0 }
            if abs(scopeR[i]) < 0.002 { scopeR[i] = 0 }
            maxScope = max(maxScope, max(abs(scopeL[i]), abs(scopeR[i])))
        }
        for i in 0..<Self.goniometerCount {
            gonioX[i] *= traceDecay
            gonioY[i] *= traceDecay
            if abs(gonioX[i]) < 0.002 { gonioX[i] = 0 }
            if abs(gonioY[i]) < 0.002 { gonioY[i] = 0 }
        }

        let vuLDB = max(-20, min(3, linearToDB(vuLinearL) - AudioMeterSnapshot.vuReferenceDBFS))
        let vuRDB = max(-20, min(3, linearToDB(vuLinearR) - AudioMeterSnapshot.vuReferenceDBFS))
        let atRest = vuLinearL == 0 && vuLinearR == 0 && maxSpec == 0 && maxScope == 0
            && peakHoldL <= -59.5 && peakHoldR <= -59.5
            && peakLEDTimerL == 0 && peakLEDTimerR == 0

        return AudioMeterSnapshot(
            vuLeftDB: vuLDB,
            vuRightDB: vuRDB,
            vuLeftNorm: vuDBToNormalized(vuLDB),
            vuRightNorm: vuDBToNormalized(vuRDB),
            peakLeftDB: -60,
            peakRightDB: -60,
            peakHoldLeftDB: peakHoldL,
            peakHoldRightDB: peakHoldR,
            peakLEDLeft: peakLEDTimerL > 0,
            peakLEDRight: peakLEDTimerR > 0,
            rmsLeftDB: -60,
            rmsRightDB: -60,
            momentaryLUFS: smoothedLUFS,
            phaseCorrelation: smoothedPhase,
            spectrum: spectrumSmooth,
            spectrumPeakHold: spectrumPeak,
            scopeLeft: scopeL,
            scopeRight: scopeR,
            goniometerX: gonioX,
            goniometerY: gonioY,
            isAtRest: atRest
        )
    }

    @inline(__always)
    private func linearToDB(_ value: Float) -> Float {
        guard value > 1e-6 else { return -60.0 }
        return max(-60.0, 20.0 * log10f(value))
    }

    /// Maps -20..+3 VU to 0..1 with an authentic analog VU curve.
    @inline(__always)
    private func vuDBToNormalized(_ vuDB: Float) -> Float {
        let clamped = max(-20.0, min(3.0, vuDB))
        let lin = powf(10.0, clamped / 20.0)
        let minLin = powf(10.0, -20.0 / 20.0)
        let maxLin = powf(10.0, 3.0 / 20.0)
        return max(0, min(1, (lin - minLin) / (maxLin - minLin)))
    }
}
#endif

