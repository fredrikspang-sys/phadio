import Accelerate
import Foundation
import os

// MARK: - Real-Time Time Stretcher Protocol

public protocol RealTimeTimeStretcher: AnyObject {
    func reset()
    func setTimeRatio(_ ratio: Double)
    func process(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int, isFinal: Bool)
    var available: Int { get }
    func retrieve(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) -> Int
}

public typealias RealTimeStretcherFactory = @Sendable (Double, Int) -> RealTimeTimeStretcher?

// MARK: - Public Types

public enum DeckID: Int, CaseIterable, Sendable {
    case a = 0
    case b = 1

    public var other: DeckID { self == .a ? .b : .a }
    public var label: String { self == .a ? "Deck A" : "Deck B" }
}

public struct LiveTrackData: Sendable {
    public let id: UUID
    public let title: String
    public let audio: SongAudio
    public let analysis: SongAnalysis?

    public init(id: UUID, title: String, audio: SongAudio, analysis: SongAnalysis?) {
        self.id = id
        self.title = title
        self.audio = audio
        self.analysis = analysis
    }

    public var frameCount: Int { audio.frameCount }
    public var sampleRate: Double { audio.sampleRate }
    public var duration: Double { Double(frameCount) / max(sampleRate, 1.0) }
    public var baseBPM: Double { analysis?.grid.bpm ?? 120.0 }
    public var beatPeriod: Double { analysis?.grid.period ?? (60.0 / 120.0) }
}

public struct DeckTelemetry: Sendable {
    public var hasTrack: Bool = false
    public var trackID: UUID? = nil
    public var title: String = ""
    public var isPlaying: Bool = false
    public var playheadSeconds: Double = 0
    public var durationSeconds: Double = 0
    public var baseBPM: Double = 120
    public var effectiveBPM: Double = 120
    public var tempoRatio: Double = 1.0
    public var beatPhase: Double = 0
    public var loopEnabled: Bool = false
    public var loopBars: Int = 4
    public var loopStartSeconds: Double = 0
    public var loopEndSeconds: Double = 0
    public var syncLocked: Bool = false
    public var cueEnabled: Bool = false
    public var eqLowDB: Double = 0
    public var eqMidDB: Double = 0
    public var eqHighDB: Double = 0
    public var killLow: Bool = false
    public var killMid: Bool = false
    public var killHigh: Bool = false
    public var filterValue: Double = 0
    public var fader: Double = 1.0
    public var peakL: Float = 0
    public var peakR: Float = 0
    public var peakHoldL: Float = 0
    public var peakHoldR: Float = 0
    public var clipped: Bool = false
    public var pitchBend: Double = 0
    public var playheadFrame: Int = 0
    /// Monotonic ProcessInfo.systemUptime captured in the audio render callback when playheadFrame advanced.
    public var renderTimestamp: Double = 0
    public var currentBar: Int = 1
    public var currentBeatInBar: Int = 1
    public var hotCues: [Int: Int] = [:]
    public var hasStems: Bool = false
    public var stemMask: StemMask = .allOn

    public init() {}
}

public struct LiveTelemetry: Sendable {
    public var deckA = DeckTelemetry()
    public var deckB = DeckTelemetry()
    public var masterPeakL: Float = 0
    public var masterPeakR: Float = 0
    public var masterPeakHoldL: Float = 0
    public var masterPeakHoldR: Float = 0
    public var masterClipped: Bool = false
    public var cuePeakL: Float = 0
    public var cuePeakR: Float = 0
    public var phaseOffsetBeats: Double = 0
    public var autoTransitionRemainingBars: Int = 0
    public var crossfader: Double = 0
    public var masterVolume: Double = 0.85
    public var cueVolume: Double = 0.80
    public var cueMasterMix: Double = 0.0
    public var autoTransitionActive: Bool = false
    public var autoTransitionProgress: Double = 0
    public var masterBPM: Double = 120.0

    public init() {}
}

// MARK: - 64-bit Double Biquad State (Direct Form II Transposed)

private struct BiquadState64 {
    var b0: Double = 1
    var b1: Double = 0
    var b2: Double = 0
    var a1: Double = 0
    var a2: Double = 0
    var z1: Double = 0
    var z2: Double = 0

    mutating func reset() {
        z1 = 0
        z2 = 0
    }

    mutating func setLowpass(fc: Double, sampleRate: Double, q: Double) {
        let clampedFC = min(max(fc, 10.0), sampleRate * 0.45)
        let k = tan(Double.pi * clampedFC / sampleRate)
        let norm = 1.0 / (1.0 + k / q + k * k)
        b0 = k * k * norm
        b1 = 2.0 * b0
        b2 = b0
        a1 = 2.0 * (k * k - 1.0) * norm
        a2 = (1.0 - k / q + k * k) * norm
    }

    mutating func setHighpass(fc: Double, sampleRate: Double, q: Double) {
        let clampedFC = min(max(fc, 10.0), sampleRate * 0.45)
        let k = tan(Double.pi * clampedFC / sampleRate)
        let norm = 1.0 / (1.0 + k / q + k * k)
        b0 = norm
        b1 = -2.0 * norm
        b2 = norm
        a1 = 2.0 * (k * k - 1.0) * norm
        a2 = (1.0 - k / q + k * k) * norm
    }

    mutating func setAllpass2(fc: Double, sampleRate: Double, q: Double) {
        let clampedFC = min(max(fc, 10.0), sampleRate * 0.45)
        let k = tan(Double.pi * clampedFC / sampleRate)
        let norm = 1.0 / (1.0 + k / q + k * k)
        b0 = (1.0 - k / q + k * k) * norm
        b1 = 2.0 * (k * k - 1.0) * norm
        b2 = 1.0
        a1 = b1
        a2 = b0
    }

    @inline(__always)
    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        var nz1 = b1 * x - a1 * y + z2
        var nz2 = b2 * x - a2 * y
        if abs(nz1) < 1e-25 { nz1 = 0 }
        if abs(nz2) < 1e-25 { nz2 = 0 }
        z1 = nz1
        z2 = nz2
        return y
    }
}

// MARK: - 64-bit Double 3-Band Linkwitz-Riley 4th-Order EQ (200 Hz / 2500 Hz)

private struct ThreeBandEQChannel64 {
    var lp200a = BiquadState64()
    var lp200b = BiquadState64()
    var hp200a = BiquadState64()
    var hp200b = BiquadState64()
    var ap2500 = BiquadState64()
    var lp2500a = BiquadState64()
    var lp2500b = BiquadState64()
    var hp2500a = BiquadState64()
    var hp2500b = BiquadState64()

    mutating func configure(sampleRate: Double) {
        let q = 1.0 / 2.0.squareRoot()
        lp200a.setLowpass(fc: 200.0, sampleRate: sampleRate, q: q)
        lp200b.setLowpass(fc: 200.0, sampleRate: sampleRate, q: q)
        hp200a.setHighpass(fc: 200.0, sampleRate: sampleRate, q: q)
        hp200b.setHighpass(fc: 200.0, sampleRate: sampleRate, q: q)
        ap2500.setAllpass2(fc: 2500.0, sampleRate: sampleRate, q: q)
        lp2500a.setLowpass(fc: 2500.0, sampleRate: sampleRate, q: q)
        lp2500b.setLowpass(fc: 2500.0, sampleRate: sampleRate, q: q)
        hp2500a.setHighpass(fc: 2500.0, sampleRate: sampleRate, q: q)
        hp2500b.setHighpass(fc: 2500.0, sampleRate: sampleRate, q: q)
    }

    mutating func reset() {
        lp200a.reset(); lp200b.reset()
        hp200a.reset(); hp200b.reset()
        ap2500.reset()
        lp2500a.reset(); lp2500b.reset()
        hp2500a.reset(); hp2500b.reset()
    }

    @inline(__always)
    mutating func process(_ x: Double, gLow: Double, gMid: Double, gHigh: Double) -> Double {
        let low = ap2500.process(lp200b.process(lp200a.process(x)))
        let midHigh = hp200b.process(hp200a.process(x))
        let mid = lp2500b.process(lp2500a.process(midHigh))
        let high = hp2500b.process(hp2500a.process(midHigh))
        return low * gLow + mid * gMid + high * gHigh
    }
}

private struct ThreeBandEQStereo64 {
    var left = ThreeBandEQChannel64()
    var right = ThreeBandEQChannel64()
    var curLow: Double = 1.0
    var curMid: Double = 1.0
    var curHigh: Double = 1.0
    var smoothCoeff: Double = 0.002

    mutating func configure(sampleRate: Double) {
        left.configure(sampleRate: sampleRate)
        right.configure(sampleRate: sampleRate)
        smoothCoeff = 1.0 - exp(-1.0 / max(1.0, 0.010 * sampleRate))
    }

    mutating func reset() {
        left.reset()
        right.reset()
    }

    @inline(__always)
    static func dbToLinear(_ db: Double) -> Double {
        if db <= -23.9 { return 0.0 }
        return pow(10.0, db / 20.0)
    }

    @inline(__always)
    mutating func process(l: Double, r: Double, targetLowLin tL: Double, targetMidLin tM: Double, targetHighLin tH: Double) -> (Double, Double) {
        curLow += (tL - curLow) * smoothCoeff
        curMid += (tM - curMid) * smoothCoeff
        curHigh += (tH - curHigh) * smoothCoeff
        let oL = left.process(l, gLow: curLow, gMid: curMid, gHigh: curHigh)
        let oR = right.process(r, gLow: curLow, gMid: curMid, gHigh: curHigh)
        return (oL, oR)
    }
}

// MARK: - 64-bit Double Cytomic TPT 4-Pole Bipolar Filter

private struct CytomicSVF64 {
    var ic1eq: Double = 0
    var ic2eq: Double = 0

    mutating func reset() {
        ic1eq = 0
        ic2eq = 0
    }

    @inline(__always)
    mutating func processLowpass(_ v0: Double, g: Double, k: Double) -> Double {
        let a1 = 1.0 / (1.0 + g * (g + k))
        let a2 = g * a1
        let a3 = g * a2
        let v3 = v0 - ic2eq
        let v1 = a1 * ic1eq + a2 * v3
        let v2 = ic2eq + a2 * ic1eq + a3 * v3
        var n1 = 2.0 * v1 - ic1eq
        var n2 = 2.0 * v2 - ic2eq
        if abs(n1) < 1e-25 { n1 = 0 }
        if abs(n2) < 1e-25 { n2 = 0 }
        ic1eq = n1
        ic2eq = n2
        return v2
    }

    @inline(__always)
    mutating func processHighpass(_ v0: Double, g: Double, k: Double) -> Double {
        let a1 = 1.0 / (1.0 + g * (g + k))
        let a2 = g * a1
        let a3 = g * a2
        let v3 = v0 - ic2eq
        let v1 = a1 * ic1eq + a2 * v3
        let v2 = ic2eq + a2 * ic1eq + a3 * v3
        var n1 = 2.0 * v1 - ic1eq
        var n2 = 2.0 * v2 - ic2eq
        if abs(n1) < 1e-25 { n1 = 0 }
        if abs(n2) < 1e-25 { n2 = 0 }
        ic1eq = n1
        ic2eq = n2
        return v0 - k * v1 - v2
    }
}

private struct BipolarFilterStereo64 {
    var l1 = CytomicSVF64()
    var l2 = CytomicSVF64()
    var r1 = CytomicSVF64()
    var r2 = CytomicSVF64()
    var smoothed: Double = 0.0
    var lastMode: Int = 0   // -1 = LPF, 0 = bypass, +1 = HPF
    var cachedSmoothed: Double = 2.0
    var cachedG: Double = 0.0
    var sampleRate: Double = 48000.0
    var smoothCoeff: Double = 0.002

    mutating func configure(sampleRate: Double) {
        self.sampleRate = max(sampleRate, 8000.0)
        self.smoothCoeff = 1.0 - exp(-1.0 / max(1.0, 0.012 * self.sampleRate))
        self.cachedSmoothed = 2.0
    }

    mutating func reset() {
        l1.reset(); l2.reset()
        r1.reset(); r2.reset()
        lastMode = 0
        cachedSmoothed = 2.0
    }

    @inline(__always)
    mutating func process(l: Double, r: Double, target: Double) -> (Double, Double) {
        let clampedTarget = min(1.0, max(-1.0, target))
        smoothed += (clampedTarget - smoothed) * smoothCoeff
        let mag = abs(smoothed)
        if mag < 1e-4 {
            if lastMode != 0 {
                l1.reset(); l2.reset()
                r1.reset(); r2.reset()
                lastMode = 0
            }
            return (l, r)
        }
        let mode = smoothed < 0 ? -1 : 1
        if mode != lastMode {
            l1.reset(); l2.reset()
            r1.reset(); r2.reset()
            lastMode = mode
            cachedSmoothed = 2.0
        }
        let wet = min(1.0, mag / 0.03)
        let k = 1.0 / 0.85
        let g: Double
        if abs(smoothed - cachedSmoothed) < 1e-7 {
            g = cachedG
        } else {
            let fc: Double
            if mode < 0 {
                fc = min(sampleRate * 0.44, 20000.0 * pow(150.0 / 20000.0, mag))
            } else {
                fc = min(sampleRate * 0.44, 20.0 * pow(8000.0 / 20.0, mag))
            }
            g = tan(Double.pi * fc / sampleRate)
            cachedSmoothed = smoothed
            cachedG = g
        }
        if mode < 0 {
            let fl = l2.processLowpass(l1.processLowpass(l, g: g, k: k), g: g, k: k)
            let fr = r2.processLowpass(r1.processLowpass(r, g: g, k: k), g: g, k: k)
            return (l + (fl - l) * wet, r + (fr - r) * wet)
        } else {
            let fl = l2.processHighpass(l1.processHighpass(l, g: g, k: k), g: g, k: k)
            let fr = r2.processHighpass(r1.processHighpass(r, g: g, k: k), g: g, k: k)
            return (l + (fl - l) * wet, r + (fr - r) * wet)
        }
    }
}

// MARK: - 64-bit Double Lookahead True-Peak Safety Limiter (-1.0 dBTP)

private final class TruePeakLimiter64 {
    private let lookahead: Int = 64
    private var ringL: [Double]
    private var ringR: [Double]
    private var peakRing: [Double]
    private var writeIdx: Int = 0
    private var gain: Double = 1.0
    private var attackCoeff: Double = 0.04
    private var releaseCoeff: Double = 0.001
    // -1.0 dBTP = 0.891250938...; target 0.885 leaves inter-sample margin
    private let ceiling: Double = pow(10.0, -1.0 / 20.0)
    private let targetCeiling: Double = 0.885

    init(sampleRate: Double) {
        ringL = [Double](repeating: 0, count: 64)
        ringR = [Double](repeating: 0, count: 64)
        peakRing = [Double](repeating: 0, count: 64)
        configure(sampleRate: sampleRate)
    }

    func configure(sampleRate: Double) {
        let sr = max(8000.0, sampleRate)
        // Smooth attack reaches >93% of target over the 64-sample (~1.33 ms at 48 kHz) lookahead
        attackCoeff = 1.0 - exp(-1.0 / max(1.0, 0.00045 * sr))
        releaseCoeff = 1.0 - exp(-1.0 / max(1.0, 0.060 * sr))
    }

    func reset() {
        for i in 0..<lookahead { ringL[i] = 0; ringR[i] = 0; peakRing[i] = 0 }
        writeIdx = 0
        gain = 1.0
    }

    @inline(__always)
    func process(l: Double, r: Double) -> (Double, Double) {
        let safeL = l.isFinite ? l : 0.0
        let safeR = r.isFinite ? r : 0.0

        let outL = ringL[writeIdx]
        let outR = ringR[writeIdx]
        ringL[writeIdx] = safeL
        ringR[writeIdx] = safeR
        peakRing[writeIdx] = max(abs(safeL), abs(safeR))
        writeIdx = (writeIdx + 1) & 63

        // Scan full 64-sample lookahead window peak so gain ramps smoothly BEFORE transient exits
        var windowPeak = max(abs(outL), abs(outR))
        for i in 0..<64 {
            let p = peakRing[i]
            if p > windowPeak { windowPeak = p }
        }

        let desiredGain = windowPeak > targetCeiling ? (targetCeiling / windowPeak) : 1.0
        if desiredGain < gain {
            gain += (desiredGain - gain) * attackCoeff
        } else {
            gain += (desiredGain - gain) * releaseCoeff
        }

        // Per-sample instantaneous safety guard guarantees zero overshoot above -1.0 dBTP
        let outPeak = max(abs(outL), abs(outR))
        let maxSafeGain = outPeak > targetCeiling ? (targetCeiling / outPeak) : 1.0
        let effGain = min(gain, maxSafeGain)
        if effGain < gain { gain = effGain }

        var yL = outL * effGain
        var yR = outR * effGain
        if yL > ceiling { yL = ceiling } else if yL < -ceiling { yL = -ceiling }
        if yR > ceiling { yR = ceiling } else if yR < -ceiling { yR = -ceiling }
        return (yL, yR)
    }
}

// MARK: - Per-Deck DSP State

private final class DeckDSP {
    let id: DeckID
    var sampleRate: Double
    var track: LiveTrackData?
    var stretcher: RealTimeTimeStretcher?

    // Transport & playback
    var isPlaying: Bool = false
    var playheadFrame: Double = 0.0
    var lastRenderTimestamp: Double = 0.0
    var cueFrame: Double = 0.0
    var tempoRatio: Double = 1.0  // 0.88 ... 1.12 (+12% = faster)
    var syncLocked: Bool = false

    // Loop
    var loopEnabled: Bool = false
    var loopBars: Int = 4
    var loopStartFrame: Int = 0
    var loopEndFrame: Int = 0
    private let loopCrossfadeFrames: Int = 128

    // Mixer controls
    var eqLowDB: Double = 0.0
    var eqMidDB: Double = 0.0
    var eqHighDB: Double = 0.0
    var killLow: Bool = false
    var killMid: Bool = false
    var killHigh: Bool = false
    var pitchBend: Double = 0.0
    var hotCues: [Int: Int] = [:]
    var filterValue: Double = 0.0
    var fader: Double = 1.0
    var cueEnabled: Bool = false

    // 4-stem real-time mixing (zero alloc/dictionary lookups on audio thread, ~5 ms de-click ramping)
    var stems: StemSeparationResult? = nil
    var stemVocals: StereoAudioBuffer? = nil
    var stemDrums: StereoAudioBuffer? = nil
    var stemBass: StereoAudioBuffer? = nil
    var stemOther: StereoAudioBuffer? = nil
    var stemMask: StemMask = .allOn
    var stemTargets: (Double, Double, Double, Double) = (1.0, 1.0, 1.0, 1.0) // vocals, drums, bass, other
    var stemCurrent: (Double, Double, Double, Double) = (1.0, 1.0, 1.0, 1.0)
    var stemRawTarget: Double = 1.0
    var stemRawBlend: Double = 1.0
    var stemSmoothCoeff: Double = 0.004

    // Smoothed fader & transport click-guard
    var smoothedFader: Double = 1.0
    var faderSmoothCoeff: Double = 0.002
    var fadeInRemaining: Int = 0
    private let fadeInTotal: Int = 64

    // DSP units
    var eq = ThreeBandEQStereo64()
    var filter = BipolarFilterStereo64()

    // Pre-allocated scratch buffers (zero alloc on audio thread)
    private let maxChunk = 4096
    private var inL: [Float]
    private var inR: [Float]
    private var outL: [Float]
    private var outR: [Float]
    private var srcReadFrame: Int = 0
    private var srcReadPos: Double = 0.0
    private var lastAppliedRatio: Double = 1.0

    // Telemetry peaks (decayed per block)
    var peakL: Float = 0
    var peakR: Float = 0
    var peakHoldL: Float = 0
    var peakHoldR: Float = 0
    var peakHoldTicksL: Int = 0
    var peakHoldTicksR: Int = 0
    var clipped: Bool = false

    init(id: DeckID, sampleRate: Double, stretcherFactory: RealTimeStretcherFactory?) {
        self.id = id
        self.sampleRate = sampleRate
        self.inL = [Float](repeating: 0, count: maxChunk)
        self.inR = [Float](repeating: 0, count: maxChunk)
        self.outL = [Float](repeating: 0, count: maxChunk)
        self.outR = [Float](repeating: 0, count: maxChunk)
        self.stretcher = stretcherFactory?(sampleRate, 1024)
        configure(sampleRate: sampleRate)
    }

    func configure(sampleRate: Double) {
        self.sampleRate = max(8000.0, sampleRate)
        self.faderSmoothCoeff = 1.0 - exp(-1.0 / max(1.0, 0.008 * self.sampleRate))
        self.stemSmoothCoeff = 1.0 - exp(-1.0 / max(1.0, 0.005 * self.sampleRate))
        eq.configure(sampleRate: self.sampleRate)
        filter.configure(sampleRate: self.sampleRate)
    }

    var effectiveBPM: Double {
        (track?.baseBPM ?? 120.0) * tempoRatio
    }

    func load(track: LiveTrackData) {
        self.track = track
        self.stems = nil
        self.stemVocals = nil
        self.stemDrums = nil
        self.stemBass = nil
        self.stemOther = nil
        self.stemMask = .allOn
        self.stemTargets = (1.0, 1.0, 1.0, 1.0)
        self.stemCurrent = (1.0, 1.0, 1.0, 1.0)
        self.stemRawTarget = 1.0
        self.stemRawBlend = 1.0
        self.hotCues = [:]
        self.pitchBend = 0.0
        self.clipped = false
        self.peakL = 0
        self.peakR = 0
        self.peakHoldL = 0
        self.peakHoldR = 0
        self.peakHoldTicksL = 0
        self.peakHoldTicksR = 0
        self.isPlaying = false
        self.playheadFrame = 0
        self.lastRenderTimestamp = ProcessInfo.processInfo.systemUptime
        self.srcReadFrame = 0
        self.srcReadPos = 0.0
        self.cueFrame = 0
        self.loopEnabled = false
        self.loopStartFrame = 0
        self.loopEndFrame = 0
        self.syncLocked = false
        self.tempoRatio = 1.0
        self.lastAppliedRatio = 1.0
        self.stretcher?.reset()
        self.stretcher?.setTimeRatio(1.0)
        self.eq.reset()
        self.filter.reset()
        self.fadeInRemaining = fadeInTotal
    }

    func seek(toFrame frame: Double) {
        guard let track else { return }
        let clamped = min(Double(max(0, track.frameCount - 1)), max(0.0, frame))
        playheadFrame = clamped
        lastRenderTimestamp = ProcessInfo.processInfo.systemUptime
        srcReadFrame = Int(clamped)
        srcReadPos = clamped
        stretcher?.reset()
        stretcher?.setTimeRatio(1.0 / tempoRatio)
        lastAppliedRatio = tempoRatio
        fadeInRemaining = fadeInTotal
    }

    func beatJump(bars: Int) {
        guard let track else { return }
        let beats = Double(bars * 4)
        let deltaFrames = beats * track.beatPeriod * track.sampleRate
        seek(toFrame: playheadFrame + deltaFrames)
    }

    func setLoop(enabled: Bool, bars: Int) {
        let validBars = [1, 2, 4, 8].contains(bars) ? bars : 4
        loopBars = validBars
        guard enabled, let track, track.frameCount > 0 else {
            loopEnabled = false
            return
        }
        let sr = track.sampleRate
        let startFrame: Int
        let endFrame: Int
        if let grid = track.analysis?.grid, grid.period > 0.05 {
            let curSec = playheadFrame / sr
            let nearestBeat = Int(((curSec - grid.c0) / grid.period).rounded())
            let sSec = max(0.0, grid.time(nearestBeat))
            let eSec = grid.time(nearestBeat + validBars * 4)
            startFrame = min(track.frameCount - 1, max(0, Int((sSec * sr).rounded())))
            endFrame = min(track.frameCount, max(startFrame + 1024, Int((eSec * sr).rounded())))
        } else {
            let len = Int((Double(validBars * 4) * track.beatPeriod * sr).rounded())
            startFrame = min(track.frameCount - 1, max(0, Int(playheadFrame)))
            endFrame = min(track.frameCount, startFrame + max(1024, len))
        }
        loopStartFrame = startFrame
        loopEndFrame = endFrame
        loopEnabled = true
    }

    @inline(__always)
    private static func cubicHermite(_ xm1: Double, _ x0: Double, _ x1: Double, _ x2: Double, _ t: Double) -> Double {
        let c0 = x0
        let c1 = 0.5 * (x1 - xm1)
        let c2 = xm1 - 2.5 * x0 + 2.0 * x1 - 0.5 * x2
        let c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1)
        return ((c3 * t + c2) * t + c1) * t + c0
    }

    @inline(__always)
    private func sampleTrackWithLoop(
        _ base: UnsafePointer<Int16>,
        frame: Int,
        total: Int,
        loopActive: Bool
    ) -> Double {
        let idx = min(max(0, frame), total - 1)
        let scale = 1.0 / 32768.0
        var s = Double(base[idx]) * scale
        if loopActive {
            let distToEnd = loopEndFrame - idx
            if distToEnd > 0 && distToEnd <= loopCrossfadeFrames {
                let k = loopCrossfadeFrames - distToEnd
                let wrapIdx = loopStartFrame + k
                if wrapIdx < total {
                    let t = Double(k) / Double(loopCrossfadeFrames)
                    let gOut = cos(t * Double.pi * 0.5)
                    let gIn = sin(t * Double.pi * 0.5)
                    let w = Double(base[wrapIdx]) * scale
                    s = s * gOut + w * gIn
                }
            }
        }
        return s
    }

    /// Reads count stereo Float samples at the engine's sampleRate, applying click-free crossfade on loop wrap.
    /// Uses bit-perfect direct read when track.sampleRate == sampleRate, and 4-point cubic Hermite SRC
    /// when track.sampleRate differs from engine sampleRate so pitch is never shifted.
    private func readSourceChunk(into dstL: UnsafeMutablePointer<Float>, _ dstR: UnsafeMutablePointer<Float>, count: Int) -> Bool {
        guard let track, track.frameCount > 0 else {
            for i in 0..<count { dstL[i] = 0; dstR[i] = 0 }
            return false
        }
        let total = track.frameCount
        let scale: Float = 1.0 / 32768.0
        let rateScale = track.sampleRate / sampleRate
        let needsSRC = abs(track.sampleRate - sampleRate) > 1.0
        var producedAudio = false

        // Bypass stems completely when all 4 stems are ON and rawBlend has settled at 1.0 (bit-exact original audio)
        let useStemsNow = (stemRawTarget < 0.99999 || stemRawBlend < 0.99999)
        if useStemsNow,
           let vStem = stemVocals, vStem.frameCount == total,
           let dStem = stemDrums,  dStem.frameCount == total,
           let bStem = stemBass,   bStem.frameCount == total,
           let oStem = stemOther,  oStem.frameCount == total {
            let loopActive = loopEnabled && loopEndFrame > loopStartFrame + loopCrossfadeFrames * 2
            let coeff = stemSmoothCoeff
            let (tV, tD, tB, tO) = stemTargets
            var (gV, gD, gB, gO) = stemCurrent
            let tRaw = stemRawTarget
            var gRaw = stemRawBlend
            let origScale = 1.0 / 32768.0

            track.audio.left.withUnsafeBufferPointer { origLB in
            track.audio.right.withUnsafeBufferPointer { origRB in
            vStem.left.withUnsafeBufferPointer { vLB in
            vStem.right.withUnsafeBufferPointer { vRB in
            dStem.left.withUnsafeBufferPointer { dLB in
            dStem.right.withUnsafeBufferPointer { dRB in
            bStem.left.withUnsafeBufferPointer { bLB in
            bStem.right.withUnsafeBufferPointer { bRB in
            oStem.left.withUnsafeBufferPointer { oLB in
            oStem.right.withUnsafeBufferPointer { oRB in
                let origL = origLB.baseAddress!; let origR = origRB.baseAddress!
                let vL = vLB.baseAddress!; let vR = vRB.baseAddress!
                let dL = dLB.baseAddress!; let dR = dRB.baseAddress!
                let bL = bLB.baseAddress!; let bR = bRB.baseAddress!
                let oL = oLB.baseAddress!; let oR = oRB.baseAddress!

                @inline(__always)
                func sampleStemSum(_ frame: Int, _ cV: Double, _ cD: Double, _ cB: Double, _ cO: Double, _ cRaw: Double) -> (Double, Double) {
                    let idx = min(max(0, frame), total - 1)
                    let stemBlend = 1.0 - cRaw
                    let stL = Double(vL[idx]) * cV + Double(dL[idx]) * cD + Double(bL[idx]) * cB + Double(oL[idx]) * cO
                    let stR = Double(vR[idx]) * cV + Double(dR[idx]) * cD + Double(bR[idx]) * cB + Double(oR[idx]) * cO
                    var sL = Double(origL[idx]) * origScale * cRaw + stL * stemBlend
                    var sR = Double(origR[idx]) * origScale * cRaw + stR * stemBlend
                    if loopActive {
                        let distToEnd = loopEndFrame - idx
                        if distToEnd > 0 && distToEnd <= loopCrossfadeFrames {
                            let k = loopCrossfadeFrames - distToEnd
                            let wrapIdx = loopStartFrame + k
                            if wrapIdx < total {
                                let t = Double(k) / Double(loopCrossfadeFrames)
                                let gOut = cos(t * Double.pi * 0.5)
                                let gIn = sin(t * Double.pi * 0.5)
                                let wStL = Double(vL[wrapIdx]) * cV + Double(dL[wrapIdx]) * cD + Double(bL[wrapIdx]) * cB + Double(oL[wrapIdx]) * cO
                                let wStR = Double(vR[wrapIdx]) * cV + Double(dR[wrapIdx]) * cD + Double(bR[wrapIdx]) * cB + Double(oR[wrapIdx]) * cO
                                let wL = Double(origL[wrapIdx]) * origScale * cRaw + wStL * stemBlend
                                let wR = Double(origR[wrapIdx]) * origScale * cRaw + wStR * stemBlend
                                sL = sL * gOut + wL * gIn
                                sR = sR * gOut + wR * gIn
                            }
                        }
                    }
                    return (sL, sR)
                }

                if !needsSRC {
                    for i in 0..<count {
                        if loopActive && srcReadFrame >= loopEndFrame {
                            srcReadFrame = loopStartFrame + (srcReadFrame - loopEndFrame)
                        }
                        if srcReadFrame >= total {
                            dstL[i] = 0; dstR[i] = 0
                            continue
                        }
                        producedAudio = true
                        gV += (tV - gV) * coeff
                        gD += (tD - gD) * coeff
                        gB += (tB - gB) * coeff
                        gO += (tO - gO) * coeff
                        gRaw += (tRaw - gRaw) * coeff
                        let (sL, sR) = sampleStemSum(srcReadFrame, gV, gD, gB, gO, gRaw)
                        dstL[i] = Float(sL)
                        dstR[i] = Float(sR)
                        srcReadFrame += 1
                        if loopActive && srcReadFrame >= loopEndFrame {
                            srcReadFrame = loopStartFrame
                        }
                    }
                    srcReadPos = Double(srcReadFrame)
                } else {
                    let loopLenD = Double(max(1, loopEndFrame - loopStartFrame))
                    for i in 0..<count {
                        if loopActive && srcReadPos >= Double(loopEndFrame) {
                            srcReadPos = Double(loopStartFrame) + (srcReadPos - Double(loopEndFrame)).truncatingRemainder(dividingBy: loopLenD)
                        }
                        let i0 = Int(floor(srcReadPos))
                        if i0 >= total {
                            dstL[i] = 0; dstR[i] = 0
                            continue
                        }
                        producedAudio = true
                        gV += (tV - gV) * coeff
                        gD += (tD - gD) * coeff
                        gB += (tB - gB) * coeff
                        gO += (tO - gO) * coeff
                        gRaw += (tRaw - gRaw) * coeff
                        let frac = srcReadPos - Double(i0)
                        let (lM1, rM1) = sampleStemSum(i0 - 1, gV, gD, gB, gO, gRaw)
                        let (l0,  r0)  = sampleStemSum(i0,     gV, gD, gB, gO, gRaw)
                        let (l1,  r1)  = sampleStemSum(i0 + 1, gV, gD, gB, gO, gRaw)
                        let (l2,  r2)  = sampleStemSum(i0 + 2, gV, gD, gB, gO, gRaw)
                        dstL[i] = Float(Self.cubicHermite(lM1, l0, l1, l2, frac))
                        dstR[i] = Float(Self.cubicHermite(rM1, r0, r1, r2, frac))
                        srcReadPos += rateScale
                        if loopActive && srcReadPos >= Double(loopEndFrame) {
                            srcReadPos = Double(loopStartFrame) + (srcReadPos - Double(loopEndFrame))
                        }
                    }
                    srcReadFrame = Int(srcReadPos)
                }
            }}}}}}}}}}
            stemCurrent = (gV, gD, gB, gO)
            stemRawBlend = (tRaw >= 0.99999 && gRaw >= 0.9999) ? 1.0 : gRaw
            return producedAudio
        }

        track.audio.left.withUnsafeBufferPointer { lBuf in
            track.audio.right.withUnsafeBufferPointer { rBuf in
                let lBase = lBuf.baseAddress!
                let rBase = rBuf.baseAddress!
                let loopActive = loopEnabled && loopEndFrame > loopStartFrame + loopCrossfadeFrames * 2

                if !needsSRC {
                    for i in 0..<count {
                        if loopActive && srcReadFrame >= loopEndFrame {
                            srcReadFrame = loopStartFrame + (srcReadFrame - loopEndFrame)
                        }
                        if srcReadFrame >= total {
                            dstL[i] = 0
                            dstR[i] = 0
                            continue
                        }
                        producedAudio = true
                        var sL = Float(lBase[srcReadFrame]) * scale
                        var sR = Float(rBase[srcReadFrame]) * scale

                        if loopActive {
                            let distToEnd = loopEndFrame - srcReadFrame
                            if distToEnd > 0 && distToEnd <= loopCrossfadeFrames {
                                let k = loopCrossfadeFrames - distToEnd
                                let wrapIdx = loopStartFrame + k
                                if wrapIdx < total {
                                    let t = Float(k) / Float(loopCrossfadeFrames)
                                    let gOut = cos(t * Float.pi * 0.5)
                                    let gIn = sin(t * Float.pi * 0.5)
                                    let wL = Float(lBase[wrapIdx]) * scale
                                    let wR = Float(rBase[wrapIdx]) * scale
                                    sL = sL * gOut + wL * gIn
                                    sR = sR * gOut + wR * gIn
                                }
                            }
                        }

                        dstL[i] = sL
                        dstR[i] = sR
                        srcReadFrame += 1
                        if loopActive && srcReadFrame >= loopEndFrame {
                            srcReadFrame = loopStartFrame
                        }
                    }
                    srcReadPos = Double(srcReadFrame)
                } else {
                    let loopLenD = Double(max(1, loopEndFrame - loopStartFrame))
                    for i in 0..<count {
                        if loopActive && srcReadPos >= Double(loopEndFrame) {
                            srcReadPos = Double(loopStartFrame) + (srcReadPos - Double(loopEndFrame)).truncatingRemainder(dividingBy: loopLenD)
                        }
                        let i0 = Int(floor(srcReadPos))
                        if i0 >= total {
                            dstL[i] = 0
                            dstR[i] = 0
                            continue
                        }
                        producedAudio = true
                        let frac = srcReadPos - Double(i0)
                        let lM1 = sampleTrackWithLoop(lBase, frame: i0 - 1, total: total, loopActive: loopActive)
                        let l0  = sampleTrackWithLoop(lBase, frame: i0,     total: total, loopActive: loopActive)
                        let l1  = sampleTrackWithLoop(lBase, frame: i0 + 1, total: total, loopActive: loopActive)
                        let l2  = sampleTrackWithLoop(lBase, frame: i0 + 2, total: total, loopActive: loopActive)
                        let rM1 = sampleTrackWithLoop(rBase, frame: i0 - 1, total: total, loopActive: loopActive)
                        let r0  = sampleTrackWithLoop(rBase, frame: i0,     total: total, loopActive: loopActive)
                        let r1  = sampleTrackWithLoop(rBase, frame: i0 + 1, total: total, loopActive: loopActive)
                        let r2  = sampleTrackWithLoop(rBase, frame: i0 + 2, total: total, loopActive: loopActive)
                        dstL[i] = Float(Self.cubicHermite(lM1, l0, l1, l2, frac))
                        dstR[i] = Float(Self.cubicHermite(rM1, r0, r1, r2, frac))
                        srcReadPos += rateScale
                        if loopActive && srcReadPos >= Double(loopEndFrame) {
                            srcReadPos = Double(loopStartFrame) + (srcReadPos - Double(loopEndFrame))
                        }
                    }
                    srcReadFrame = Int(srcReadPos)
                }
            }
        }
        return producedAudio
    }

    func renderStereo(frameCount: Int, dstL: UnsafeMutablePointer<Double>, dstR: UnsafeMutablePointer<Double>) {
        let n = min(frameCount, maxChunk)
        guard isPlaying, let track, track.frameCount > 0 else {
            for i in 0..<n { dstL[i] = 0; dstR[i] = 0 }
            peakL *= 0.85
            peakR *= 0.85
            return
        }

        // Clamp tempo ratio to +/- 12%
        let ratio = min(1.15, max(0.85, tempoRatio * (1.0 + pitchBend)))
        // Account for native track sample rate vs engine sample rate if they differ
        let rateScale = track.sampleRate / sampleRate
        let effectiveAdvance = ratio * rateScale

        if let stretcher {
            // readSourceChunk delivers audio at engine sampleRate, so Rubber Band only stretches by tempo ratio
            let rbTimeRatio = 1.0 / ratio
            if abs(ratio - lastAppliedRatio) > 1e-6 {
                stretcher.setTimeRatio(rbTimeRatio)
                lastAppliedRatio = ratio
            }

            // Feed Rubber Band until it has at least n output frames ready
            var guardLoops = 0
            while stretcher.available < n && guardLoops < 32 {
                let chunk = 256
                let hasData = inL.withUnsafeMutableBufferPointer { lPtr in
                    inR.withUnsafeMutableBufferPointer { rPtr in
                        readSourceChunk(into: lPtr.baseAddress!, rPtr.baseAddress!, count: chunk)
                    }
                }
                inL.withUnsafeBufferPointer { lPtr in
                    inR.withUnsafeBufferPointer { rPtr in
                        stretcher.process(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frames: chunk, isFinal: false)
                    }
                }
                if !hasData && !loopEnabled && srcReadFrame >= track.frameCount {
                    isPlaying = false
                    break
                }
                guardLoops += 1
            }

            let retrieved = outL.withUnsafeMutableBufferPointer { lPtr in
                outR.withUnsafeMutableBufferPointer { rPtr in
                    stretcher.retrieve(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frames: n)
                }
            }

            for i in 0..<retrieved {
                dstL[i] = Double(outL[i])
                dstR[i] = Double(outR[i])
            }
            if retrieved < n {
                for i in retrieved..<n { dstL[i] = 0; dstR[i] = 0 }
            }

            // Advance UI playhead accurately
            playheadFrame += Double(n) * effectiveAdvance
            if loopEnabled && loopEndFrame > loopStartFrame {
                let loopLen = Double(loopEndFrame - loopStartFrame)
                while playheadFrame >= Double(loopEndFrame) {
                    playheadFrame -= loopLen
                }
            } else if playheadFrame >= Double(track.frameCount) {
                playheadFrame = Double(track.frameCount - 1)
                isPlaying = false
            }
        } else {
            // Fallback linear interpolation if stretcher is nil
            let total = track.frameCount
            let scale = 1.0 / 32768.0
            let loopActive = loopEnabled && loopEndFrame > loopStartFrame + loopCrossfadeFrames * 2
            let useStemsNow = (stemRawTarget < 0.99999 || stemRawBlend < 0.99999)
            if useStemsNow,
               let vStem = stemVocals, vStem.frameCount == total,
               let dStem = stemDrums,  dStem.frameCount == total,
               let bStem = stemBass,   bStem.frameCount == total,
               let oStem = stemOther,  oStem.frameCount == total {
                let coeff = stemSmoothCoeff
                let (tV, tD, tB, tO) = stemTargets
                var (gV, gD, gB, gO) = stemCurrent
                let tRaw = stemRawTarget
                var gRaw = stemRawBlend
                track.audio.left.withUnsafeBufferPointer { origLB in
                track.audio.right.withUnsafeBufferPointer { origRB in
                vStem.left.withUnsafeBufferPointer { vLB in
                vStem.right.withUnsafeBufferPointer { vRB in
                dStem.left.withUnsafeBufferPointer { dLB in
                dStem.right.withUnsafeBufferPointer { dRB in
                bStem.left.withUnsafeBufferPointer { bLB in
                bStem.right.withUnsafeBufferPointer { bRB in
                oStem.left.withUnsafeBufferPointer { oLB in
                oStem.right.withUnsafeBufferPointer { oRB in
                    let origL = origLB.baseAddress!; let origR = origRB.baseAddress!
                    let vL = vLB.baseAddress!; let vR = vRB.baseAddress!
                    let dL = dLB.baseAddress!; let dR = dRB.baseAddress!
                    let bL = bLB.baseAddress!; let bR = bRB.baseAddress!
                    let oL = oLB.baseAddress!; let oR = oRB.baseAddress!
                    @inline(__always)
                    func sampleAt(_ idx: Int, _ cV: Double, _ cD: Double, _ cB: Double, _ cO: Double, _ cRaw: Double) -> (Double, Double) {
                        let stemBlend = 1.0 - cRaw
                        let stL = Double(vL[idx]) * cV + Double(dL[idx]) * cD + Double(bL[idx]) * cB + Double(oL[idx]) * cO
                        let stR = Double(vR[idx]) * cV + Double(dR[idx]) * cD + Double(bR[idx]) * cB + Double(oR[idx]) * cO
                        var sL = Double(origL[idx]) * scale * cRaw + stL * stemBlend
                        var sR = Double(origR[idx]) * scale * cRaw + stR * stemBlend
                        if loopActive {
                            let distToEnd = loopEndFrame - idx
                            if distToEnd > 0 && distToEnd <= loopCrossfadeFrames {
                                let k = loopCrossfadeFrames - distToEnd
                                let wrapIdx = loopStartFrame + k
                                if wrapIdx < total {
                                    let t = Double(k) / Double(loopCrossfadeFrames)
                                    let gOut = cos(t * Double.pi * 0.5)
                                    let gIn = sin(t * Double.pi * 0.5)
                                    let wStL = Double(vL[wrapIdx]) * cV + Double(dL[wrapIdx]) * cD + Double(bL[wrapIdx]) * cB + Double(oL[wrapIdx]) * cO
                                    let wStR = Double(vR[wrapIdx]) * cV + Double(dR[wrapIdx]) * cD + Double(bR[wrapIdx]) * cB + Double(oR[wrapIdx]) * cO
                                    let wL = Double(origL[wrapIdx]) * scale * cRaw + wStL * stemBlend
                                    let wR = Double(origR[wrapIdx]) * scale * cRaw + wStR * stemBlend
                                    sL = sL * gOut + wL * gIn
                                    sR = sR * gOut + wR * gIn
                                }
                            }
                        }
                        return (sL, sR)
                    }
                    for i in 0..<n {
                        if loopActive && playheadFrame >= Double(loopEndFrame) {
                            playheadFrame = Double(loopStartFrame) + (playheadFrame - Double(loopEndFrame))
                        }
                        let idx = Int(playheadFrame)
                        if idx >= total - 1 {
                            dstL[i] = 0; dstR[i] = 0
                            isPlaying = false
                            continue
                        }
                        gV += (tV - gV) * coeff
                        gD += (tD - gD) * coeff
                        gB += (tB - gB) * coeff
                        gO += (tO - gO) * coeff
                        gRaw += (tRaw - gRaw) * coeff
                        let frac = playheadFrame - Double(idx)
                        let (s0L, s0R) = sampleAt(idx, gV, gD, gB, gO, gRaw)
                        let (s1L, s1R) = sampleAt(idx + 1, gV, gD, gB, gO, gRaw)
                        dstL[i] = s0L * (1.0 - frac) + s1L * frac
                        dstR[i] = s0R * (1.0 - frac) + s1R * frac
                        playheadFrame += effectiveAdvance
                    }
                }}}}}}}}}}
                stemCurrent = (gV, gD, gB, gO)
                stemRawBlend = (tRaw >= 0.99999 && gRaw >= 0.9999) ? 1.0 : gRaw
            } else {
            track.audio.left.withUnsafeBufferPointer { lBuf in
                track.audio.right.withUnsafeBufferPointer { rBuf in
                    let lBase = lBuf.baseAddress!
                    let rBase = rBuf.baseAddress!
                    for i in 0..<n {
                        if loopActive && playheadFrame >= Double(loopEndFrame) {
                            playheadFrame = Double(loopStartFrame) + (playheadFrame - Double(loopEndFrame))
                        }
                        let idx = Int(playheadFrame)
                        if idx >= total - 1 {
                            dstL[i] = 0; dstR[i] = 0
                            isPlaying = false
                            continue
                        }
                        let frac = playheadFrame - Double(idx)
                        let sL = (Double(lBase[idx]) * (1.0 - frac) + Double(lBase[idx + 1]) * frac) * scale
                        let sR = (Double(rBase[idx]) * (1.0 - frac) + Double(rBase[idx + 1]) * frac) * scale
                        dstL[i] = sL
                        dstR[i] = sR
                        playheadFrame += effectiveAdvance
                    }
                }
            }
            }
        }

        lastRenderTimestamp = ProcessInfo.processInfo.systemUptime

        // Apply 64-bit 3-band EQ, 64-bit Bipolar Filter, and transport click-guard fade-in
        let targetLowLin = killLow ? 0.0 : ThreeBandEQStereo64.dbToLinear(eqLowDB)
        let targetMidLin = killMid ? 0.0 : ThreeBandEQStereo64.dbToLinear(eqMidDB)
        let targetHighLin = killHigh ? 0.0 : ThreeBandEQStereo64.dbToLinear(eqHighDB)
        var blkPeakL: Double = 0
        var blkPeakR: Double = 0
        for i in 0..<n {
            var sL = dstL[i]
            var sR = dstR[i]
            if fadeInRemaining > 0 {
                let g = Double(fadeInTotal - fadeInRemaining) / Double(fadeInTotal)
                sL *= g
                sR *= g
                fadeInRemaining -= 1
            }
            (sL, sR) = eq.process(l: sL, r: sR, targetLowLin: targetLowLin, targetMidLin: targetMidLin, targetHighLin: targetHighLin)
            (sL, sR) = filter.process(l: sL, r: sR, target: filterValue)
            dstL[i] = sL
            dstR[i] = sR
            let aL = abs(sL); let aR = abs(sR)
            if aL > blkPeakL { blkPeakL = aL }
            if aR > blkPeakR { blkPeakR = aR }
        }
        let fBlkL = Float(blkPeakL)
        let fBlkR = Float(blkPeakR)
        peakL = max(fBlkL, peakL * 0.88)
        peakR = max(fBlkR, peakR * 0.88)
        if fBlkL >= peakHoldL { peakHoldL = fBlkL; peakHoldTicksL = 45 }
        else if peakHoldTicksL > 0 { peakHoldTicksL -= 1 }
        else { peakHoldL *= 0.95 }
        if fBlkR >= peakHoldR { peakHoldR = fBlkR; peakHoldTicksR = 45 }
        else if peakHoldTicksR > 0 { peakHoldTicksR -= 1 }
        else { peakHoldR *= 0.95 }
        if fBlkL >= 0.966 || fBlkR >= 0.966 { clipped = true }
    }

    func beatPhase() -> Double {
        guard let track else { return 0 }
        let sec = playheadFrame / max(track.sampleRate, 1.0)
        if let grid = track.analysis?.grid, grid.period > 0.05 {
            let b = (sec - grid.c0) / grid.period
            let frac = b - floor(b)
            return frac
        }
        let b = sec / max(track.beatPeriod, 0.05)
        return b - floor(b)
    }

    func makeTelemetry() -> DeckTelemetry {
        var t = DeckTelemetry()
        t.hasTrack = track != nil
        t.trackID = track?.id
        t.title = track?.title ?? ""
        t.isPlaying = isPlaying
        if let track {
            t.playheadSeconds = playheadFrame / max(track.sampleRate, 1.0)
            t.durationSeconds = track.duration
            t.baseBPM = track.baseBPM
            t.effectiveBPM = effectiveBPM
            t.loopStartSeconds = Double(loopStartFrame) / max(track.sampleRate, 1.0)
            t.loopEndSeconds = Double(loopEndFrame) / max(track.sampleRate, 1.0)
        }
        t.tempoRatio = tempoRatio
        t.beatPhase = beatPhase()
        t.loopEnabled = loopEnabled
        t.loopBars = loopBars
        t.syncLocked = syncLocked
        t.cueEnabled = cueEnabled
        t.eqLowDB = eqLowDB
        t.eqMidDB = eqMidDB
        t.eqHighDB = eqHighDB
        t.killLow = killLow
        t.killMid = killMid
        t.killHigh = killHigh
        t.filterValue = filterValue
        t.fader = fader
        t.peakL = peakL
        t.peakR = peakR
        t.peakHoldL = peakHoldL
        t.peakHoldR = peakHoldR
        t.clipped = clipped
        t.pitchBend = pitchBend
        t.playheadFrame = Int(playheadFrame)
        t.renderTimestamp = lastRenderTimestamp
        t.hotCues = hotCues
        t.hasStems = (stems != nil)
        t.stemMask = stemMask
        if let track {
            let sec = playheadFrame / max(track.sampleRate, 1.0)
            let beatIdx: Int
            if let grid = track.analysis?.grid, grid.period > 0.05 {
                beatIdx = max(0, Int(floor((sec - grid.c0) / grid.period)))
            } else {
                beatIdx = max(0, Int(floor(sec / max(track.beatPeriod, 0.05))))
            }
            t.currentBar = (beatIdx / 4) + 1
            t.currentBeatInBar = (beatIdx % 4) + 1
        }
        return t
    }
}

// MARK: - Auto-Transition State

private struct AutoTransitionState {
    var active: Bool = false
    var totalBars: Int = 8
    var waitingForDownbeat: Bool = false
    var sourceDeck: DeckID = .a
    var targetDeck: DeckID = .b
    var totalFrames: Double = 1
    var elapsedFrames: Double = 0
    var startCrossfader: Double = -1.0
    var endCrossfader: Double = 1.0
}

// MARK: - LiveMixerEngine

public final class LiveMixerEngine: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    public private(set) var sampleRate: Double
    private let stretcherFactory: RealTimeStretcherFactory?

    private let deckA: DeckDSP
    private let deckB: DeckDSP
    private let limiter: TruePeakLimiter64

    // Master & Cue controls
    private var crossfader: Double = 0.0         // -1.0 (A) ... 0.0 ... +1.0 (B)
    private var smoothedCrossfader: Double = 0.0
    private var masterVolume: Double = 0.85      // 0.0 ... 1.0
    private var smoothedMasterVol: Double = 0.85
    private var cueVolume: Double = 0.80         // 0.0 ... 1.0
    private var smoothedCueVol: Double = 0.80
    private var cueMasterMix: Double = 0.0       // 0.0 = 100% Cue, 1.0 = 100% Master
    private var smoothedCueMix: Double = 0.0
    private var smoothCoeff: Double = 0.002

    private var autoTransition = AutoTransitionState()

    // Pre-allocated block scratch buffers (64-bit Double)
    private let maxBlockFrames = 4096
    private var aL: [Double]
    private var aR: [Double]
    private var bL: [Double]
    private var bR: [Double]

    // Telemetry
    private var masterPeakL: Float = 0
    private var masterPeakR: Float = 0
    private var masterPeakHoldL: Float = 0
    private var masterPeakHoldR: Float = 0
    private var masterHoldTicksL: Int = 0
    private var masterHoldTicksR: Int = 0
    private var masterClipped: Bool = false
    private var cuePeakL: Float = 0
    private var cuePeakR: Float = 0

    public init(sampleRate: Double = 48000.0, stretcherFactory: RealTimeStretcherFactory? = nil) {
        let sr = max(8000.0, sampleRate)
        self.sampleRate = sr
        self.stretcherFactory = stretcherFactory
        self.deckA = DeckDSP(id: .a, sampleRate: sr, stretcherFactory: stretcherFactory)
        self.deckB = DeckDSP(id: .b, sampleRate: sr, stretcherFactory: stretcherFactory)
        self.limiter = TruePeakLimiter64(sampleRate: sr)
        self.aL = [Double](repeating: 0, count: maxBlockFrames)
        self.aR = [Double](repeating: 0, count: maxBlockFrames)
        self.bL = [Double](repeating: 0, count: maxBlockFrames)
        self.bR = [Double](repeating: 0, count: maxBlockFrames)
        self.smoothCoeff = 1.0 - exp(-1.0 / max(1.0, 0.008 * sr))
    }

    private func deck(_ id: DeckID) -> DeckDSP {
        id == .a ? deckA : deckB
    }

    @inline(__always)
    private func withLock<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return body()
    }

    public func setSampleRate(_ newRate: Double) {
        let sr = max(8000.0, newRate)
        let needsChange = withLock { abs(sr - sampleRate) >= 1.0 }
        guard needsChange else { return }
        // Allocate new Rubber Band stretchers outside the audio lock
        let newA = stretcherFactory?(sr, 1024)
        let newB = stretcherFactory?(sr, 1024)
        var oldA: RealTimeTimeStretcher?
        var oldB: RealTimeTimeStretcher?
        withLock {
            if abs(sr - sampleRate) < 1.0 { return }
            sampleRate = sr
            smoothCoeff = 1.0 - exp(-1.0 / max(1.0, 0.008 * sr))
            deckA.configure(sampleRate: sr)
            deckB.configure(sampleRate: sr)
            oldA = deckA.stretcher
            oldB = deckB.stretcher
            deckA.stretcher = newA
            deckB.stretcher = newB
            limiter.configure(sampleRate: sr)
        }
        // Destroy old C++ stretchers outside the audio lock
        _ = oldA
        _ = oldB
    }

    // MARK: - Track & Deck Controls

    public func loadTrack(_ track: LiveTrackData, on id: DeckID) {
        var oldTrack: LiveTrackData?
        var oldStems: StemSeparationResult?
        withLock {
            let d = deck(id)
            oldTrack = d.track
            oldStems = d.stems
            d.load(track: track)
        }
        // Release previous buffers outside the audio lock
        _ = oldTrack
        _ = oldStems
    }

    public func attachStems(_ stems: StemSeparationResult?, forTrackID trackID: UUID, on id: DeckID) {
        var oldStems: StemSeparationResult?
        var oldV: StereoAudioBuffer?; var oldD: StereoAudioBuffer?; var oldB: StereoAudioBuffer?; var oldO: StereoAudioBuffer?
        let newV = stems?.stems[.vocals]
        let newD = stems?.stems[.drums]
        let newB = stems?.stems[.bass]
        let newO = stems?.stems[.other]
        withLock {
            let d = deck(id)
            guard d.track?.id == trackID else {
                oldStems = stems
                return
            }
            oldStems = d.stems
            oldV = d.stemVocals; oldD = d.stemDrums; oldB = d.stemBass; oldO = d.stemOther
            d.stems = stems
            d.stemVocals = newV; d.stemDrums = newD; d.stemBass = newB; d.stemOther = newO
            d.stemMask = .allOn
            d.stemTargets = (1.0, 1.0, 1.0, 1.0)
            d.stemCurrent = (1.0, 1.0, 1.0, 1.0)
            d.stemRawTarget = 1.0
            d.stemRawBlend = 1.0
        }
        _ = (oldStems, oldV, oldD, oldB, oldO)
    }

    public func setStemEnabled(_ kind: StemKind, enabled: Bool, on id: DeckID) {
        withLock {
            let d = deck(id)
            d.stemMask[kind] = enabled
            d.stemTargets = (
                d.stemMask.vocals ? 1.0 : 0.0,
                d.stemMask.drums  ? 1.0 : 0.0,
                d.stemMask.bass   ? 1.0 : 0.0,
                d.stemMask.other  ? 1.0 : 0.0
            )
            d.stemRawTarget = d.stemMask.isAllOn ? 1.0 : 0.0
        }
    }

    public func soloStem(_ kind: StemKind, on id: DeckID) {
        withLock {
            let d = deck(id)
            d.stemMask.solo(kind)
            d.stemTargets = (
                d.stemMask.vocals ? 1.0 : 0.0,
                d.stemMask.drums  ? 1.0 : 0.0,
                d.stemMask.bass   ? 1.0 : 0.0,
                d.stemMask.other  ? 1.0 : 0.0
            )
            d.stemRawTarget = d.stemMask.isAllOn ? 1.0 : 0.0
        }
    }

    public func resetStemsMask(on id: DeckID) {
        withLock {
            let d = deck(id)
            d.stemMask = .allOn
            d.stemTargets = (1.0, 1.0, 1.0, 1.0)
            d.stemRawTarget = 1.0
        }
    }

    public func setPlaying(_ playing: Bool, on id: DeckID) {
        withLock {
            let d = deck(id)
            guard d.track != nil else { return }
            if playing && !d.isPlaying {
                d.fadeInRemaining = 64
            }
            d.isPlaying = playing
        }
    }

    public func togglePlay(on id: DeckID) {
        withLock {
            let d = deck(id)
            guard d.track != nil else { return }
            if !d.isPlaying { d.fadeInRemaining = 64 }
            d.isPlaying.toggle()
        }
    }

    public func setCuePoint(on id: DeckID) {
        withLock {
            let d = deck(id)
            d.cueFrame = d.playheadFrame
        }
    }

    public func jumpToCue(on id: DeckID, play: Bool = false) {
        withLock {
            let d = deck(id)
            d.seek(toFrame: d.cueFrame)
            d.isPlaying = play
        }
    }

    public func seek(seconds: Double, on id: DeckID) {
        withLock {
            let d = deck(id)
            guard let track = d.track else { return }
            d.seek(toFrame: seconds * track.sampleRate)
        }
    }

    public func beatJump(bars: Int, on id: DeckID) {
        withLock {
            deck(id).beatJump(bars: bars)
        }
    }

    public func setTempoRatio(_ ratio: Double, on id: DeckID) {
        withLock {
            let clamped = min(1.12, max(0.88, ratio))
            let d = deck(id)
            d.tempoRatio = clamped
            d.syncLocked = false
            // If the other deck is sync-locked to this deck, follow our new BPM
            let other = deck(id.other)
            if other.syncLocked, let myTrack = d.track, let otherTrack = other.track, otherTrack.baseBPM > 1 {
                let targetBPM = myTrack.baseBPM * clamped
                other.tempoRatio = min(1.12, max(0.88, targetBPM / otherTrack.baseBPM))
            }
        }
    }

    public func syncDeck(_ id: DeckID, lock: Bool = true) {
        withLock {
            syncDeckLocked(id, lock: lock)
        }
    }

    private func syncDeckLocked(_ id: DeckID, lock: Bool) {
        let me = deck(id)
        let other = deck(id.other)
        guard let myTrack = me.track, let otherTrack = other.track else { return }
        guard myTrack.baseBPM > 1, otherTrack.baseBPM > 1 else { return }

        let targetBPM = otherTrack.baseBPM * other.tempoRatio
        me.tempoRatio = min(1.12, max(0.88, targetBPM / myTrack.baseBPM))
        me.syncLocked = lock

        // Phase-align to the nearest beat on the other deck's beat grid
        let otherPhase = other.beatPhase()
        let myPhase = me.beatPhase()
        var delta = otherPhase - myPhase
        if delta > 0.5 { delta -= 1.0 }
        if delta < -0.5 { delta += 1.0 }
        let shiftFrames = delta * myTrack.beatPeriod * myTrack.sampleRate
        me.seek(toFrame: me.playheadFrame + shiftFrames)
    }

    public func setLoop(enabled: Bool, bars: Int, on id: DeckID) {
        withLock {
            deck(id).setLoop(enabled: enabled, bars: bars)
        }
    }

    public func setEQ(lowDB: Double? = nil, midDB: Double? = nil, highDB: Double? = nil, on id: DeckID) {
        withLock {
            let d = deck(id)
            if let l = lowDB { d.eqLowDB = min(6.0, max(-24.0, l)) }
            if let m = midDB { d.eqMidDB = min(6.0, max(-24.0, m)) }
            if let h = highDB { d.eqHighDB = min(6.0, max(-24.0, h)) }
            if !d.isPlaying {
                d.eq.curLow = d.killLow ? 0.0 : ThreeBandEQStereo64.dbToLinear(d.eqLowDB)
                d.eq.curMid = d.killMid ? 0.0 : ThreeBandEQStereo64.dbToLinear(d.eqMidDB)
                d.eq.curHigh = d.killHigh ? 0.0 : ThreeBandEQStereo64.dbToLinear(d.eqHighDB)
            }
        }
    }

    public func setEQKill(low: Bool? = nil, mid: Bool? = nil, high: Bool? = nil, on id: DeckID) {
        withLock {
            let d = deck(id)
            if let l = low { d.killLow = l }
            if let m = mid { d.killMid = m }
            if let h = high { d.killHigh = h }
            if !d.isPlaying {
                d.eq.curLow = d.killLow ? 0.0 : ThreeBandEQStereo64.dbToLinear(d.eqLowDB)
                d.eq.curMid = d.killMid ? 0.0 : ThreeBandEQStereo64.dbToLinear(d.eqMidDB)
                d.eq.curHigh = d.killHigh ? 0.0 : ThreeBandEQStereo64.dbToLinear(d.eqHighDB)
            }
        }
    }

    public func setPitchBend(on id: DeckID, amount: Double) {
        withLock {
            deck(id).pitchBend = min(0.03, max(-0.03, amount))
        }
    }

    public func setHotCue(slot: Int, frame: Int? = nil, on id: DeckID) {
        guard (0..<4).contains(slot) else { return }
        withLock {
            let d = deck(id)
            guard d.track != nil else { return }
            d.hotCues[slot] = max(0, frame ?? Int(d.playheadFrame))
        }
    }

    public func triggerHotCue(slot: Int, on id: DeckID) {
        guard (0..<4).contains(slot) else { return }
        withLock {
            let d = deck(id)
            guard d.track != nil else { return }
            if let frame = d.hotCues[slot] {
                d.seek(toFrame: Double(frame))
            } else {
                d.hotCues[slot] = max(0, Int(d.playheadFrame))
            }
        }
    }

    public func clearHotCue(slot: Int, on id: DeckID) {
        withLock {
            deck(id).hotCues.removeValue(forKey: slot)
        }
    }

    public func loadHotCues(_ cues: [Int: Int], on id: DeckID) {
        withLock {
            deck(id).hotCues = cues
        }
    }

    public func resetClip(on id: DeckID) {
        withLock {
            deck(id).clipped = false
        }
    }

    public func resetMasterClip() {
        withLock {
            masterClipped = false
        }
    }

    public func setFilter(_ value: Double, on id: DeckID) {
        withLock {
            let d = deck(id)
            d.filterValue = min(1.0, max(-1.0, value))
            if !d.isPlaying {
                d.filter.smoothed = d.filterValue
            }
        }
    }

    public func setFader(_ value: Double, on id: DeckID) {
        withLock {
            let d = deck(id)
            d.fader = min(1.0, max(0.0, value))
            if !d.isPlaying {
                d.smoothedFader = d.fader
            }
        }
    }

    public func setCueEnabled(_ enabled: Bool, on id: DeckID) {
        withLock {
            deck(id).cueEnabled = enabled
        }
    }

    // MARK: - Master & Cue Controls

    public func setCrossfader(_ value: Double) {
        withLock {
            crossfader = min(1.0, max(-1.0, value))
            if !deckA.isPlaying && !deckB.isPlaying {
                smoothedCrossfader = crossfader
            }
        }
    }

    public func setMasterVolume(_ value: Double) {
        withLock {
            masterVolume = min(1.0, max(0.0, value))
            if !deckA.isPlaying && !deckB.isPlaying {
                smoothedMasterVol = masterVolume
            }
        }
    }

    public func setCueVolume(_ value: Double) {
        withLock {
            cueVolume = min(1.0, max(0.0, value))
            if !deckA.isPlaying && !deckB.isPlaying {
                smoothedCueVol = cueVolume
            }
        }
    }

    public func setCueMasterMix(_ value: Double) {
        withLock {
            cueMasterMix = min(1.0, max(0.0, value))
            if !deckA.isPlaying && !deckB.isPlaying {
                smoothedCueMix = cueMasterMix
            }
        }
    }

    // MARK: - Auto-Transition (4 or 8 bars)

    public func startAutoTransition(bars: Int = 8) {
        withLock {
            let validBars = bars == 4 ? 4 : 8
            let srcID: DeckID
            if deckA.isPlaying && !deckB.isPlaying {
                srcID = .a
            } else if deckB.isPlaying && !deckA.isPlaying {
                srcID = .b
            } else {
                srcID = crossfader <= 0 ? .a : .b
            }
            let dstID = srcID.other
            let src = deck(srcID)
            let dst = deck(dstID)
            guard dst.track != nil else { return }

            let activeBPM = max(60.0, min(200.0, src.track != nil ? src.effectiveBPM : dst.effectiveBPM))
            let secondsPerBar = (60.0 / activeBPM) * 4.0
            let totalFrames = max(sampleRate * 1.0, Double(validBars) * secondsPerBar * sampleRate)

            // Sync target to source if source has a track
            if src.track != nil {
                syncDeckLocked(dstID, lock: true)
            }
            dst.fader = max(dst.fader, 1.0)
            dst.eqLowDB = -24.0
            if !dst.isPlaying {
                dst.eq.curLow = 0.0
            }

            var state = AutoTransitionState()
            state.active = true
            state.sourceDeck = srcID
            state.targetDeck = dstID
            state.totalBars = validBars
            state.totalFrames = totalFrames
            state.elapsedFrames = 0
            state.startCrossfader = srcID == .a ? -1.0 : 1.0
            state.endCrossfader = dstID == .a ? -1.0 : 1.0
            crossfader = state.startCrossfader

            if !dst.isPlaying {
                if src.isPlaying && src.track?.analysis != nil {
                    state.waitingForDownbeat = true
                } else {
                    dst.isPlaying = true
                    dst.fadeInRemaining = 64
                    state.waitingForDownbeat = false
                }
            }
            autoTransition = state
        }
    }

    public func cancelAutoTransition() {
        withLock {
            autoTransition.active = false
            autoTransition.waitingForDownbeat = false
        }
    }

    public func stopAll() {
        withLock {
            deckA.isPlaying = false
            deckB.isPlaying = false
            autoTransition.active = false
            autoTransition.waitingForDownbeat = false
            limiter.reset()
        }
    }

    public func telemetry() -> LiveTelemetry {
        withLock {
            var t = LiveTelemetry()
            t.deckA = deckA.makeTelemetry()
            t.deckB = deckB.makeTelemetry()
            t.masterPeakL = masterPeakL
            t.masterPeakR = masterPeakR
            t.masterPeakHoldL = masterPeakHoldL
            t.masterPeakHoldR = masterPeakHoldR
            t.masterClipped = masterClipped
            var dPhase = t.deckB.beatPhase - t.deckA.beatPhase
            if dPhase > 0.5 { dPhase -= 1.0 }
            if dPhase < -0.5 { dPhase += 1.0 }
            t.phaseOffsetBeats = dPhase
            if autoTransition.active {
                let prog = min(1.0, max(0.0, autoTransition.elapsedFrames / max(1.0, autoTransition.totalFrames)))
                t.autoTransitionRemainingBars = max(1, Int(ceil(Double(autoTransition.totalBars) * (1.0 - prog))))
            } else {
                t.autoTransitionRemainingBars = 0
            }
            t.cuePeakL = cuePeakL
            t.cuePeakR = cuePeakR
            t.crossfader = crossfader
            t.masterVolume = masterVolume
            t.cueVolume = cueVolume
            t.cueMasterMix = cueMasterMix
            t.autoTransitionActive = autoTransition.active
            t.autoTransitionProgress = autoTransition.active
                ? min(1.0, max(0.0, autoTransition.elapsedFrames / max(1.0, autoTransition.totalFrames)))
                : 0.0
            if deckA.isPlaying && !deckB.isPlaying {
                t.masterBPM = deckA.effectiveBPM
            } else if deckB.isPlaying && !deckA.isPlaying {
                t.masterBPM = deckB.effectiveBPM
            } else {
                t.masterBPM = crossfader <= 0 ? deckA.effectiveBPM : deckB.effectiveBPM
            }
            return t
        }
    }

    // MARK: - Audio Block Rendering (64-bit Double Internal DSP)

    /// Renders frameCount frames of stereo Master and stereo Cue audio.
    /// Zero allocations on the audio thread.
    public func renderBlock(
        frameCount: Int,
        masterL: UnsafeMutablePointer<Float>,
        masterR: UnsafeMutablePointer<Float>,
        cueL: UnsafeMutablePointer<Float>,
        cueR: UnsafeMutablePointer<Float>
    ) {
        let totalN = max(0, frameCount)
        if totalN == 0 { return }

        var offset = 0
        while offset < totalN {
            let chunk = min(maxBlockFrames, totalN - offset)
            renderChunk(
                frameCount: chunk,
                masterL: masterL.advanced(by: offset),
                masterR: masterR.advanced(by: offset),
                cueL: cueL.advanced(by: offset),
                cueR: cueR.advanced(by: offset)
            )
            offset += chunk
        }
    }

    private func renderChunk(
        frameCount n: Int,
        masterL: UnsafeMutablePointer<Float>,
        masterR: UnsafeMutablePointer<Float>,
        cueL: UnsafeMutablePointer<Float>,
        cueR: UnsafeMutablePointer<Float>
    ) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        // Advance Auto-Transition if active
        if autoTransition.active {
            let src = deck(autoTransition.sourceDeck)
            let dst = deck(autoTransition.targetDeck)
            if autoTransition.waitingForDownbeat {
                // Start target deck when source beat phase wraps past 0 (downbeat/beat boundary)
                let phase = src.beatPhase()
                if phase < 0.08 || !src.isPlaying {
                    syncDeckLocked(autoTransition.targetDeck, lock: true)
                    dst.isPlaying = true
                    dst.fadeInRemaining = 64
                    autoTransition.waitingForDownbeat = false
                }
            }
            if !autoTransition.waitingForDownbeat {
                autoTransition.elapsedFrames += Double(n)
                let p = min(1.0, autoTransition.elapsedFrames / max(1.0, autoTransition.totalFrames))
                // Smooth S-curve crossfader ramp
                let smoothP = p * p * (3.0 - 2.0 * p)
                crossfader = autoTransition.startCrossfader + (autoTransition.endCrossfader - autoTransition.startCrossfader) * smoothP
                // Clean bass EQ swap in the middle window [0.30 ... 0.70]
                if p < 0.30 {
                    dst.eqLowDB = -24.0
                    src.eqLowDB = 0.0
                } else if p <= 0.70 {
                    let bp = (p - 0.30) / 0.40
                    dst.eqLowDB = -24.0 * (1.0 - bp)
                    src.eqLowDB = -24.0 * bp
                } else {
                    dst.eqLowDB = 0.0
                    src.eqLowDB = -24.0
                }
                if p >= 1.0 {
                    src.eqLowDB = 0.0
                    dst.eqLowDB = 0.0
                    crossfader = autoTransition.endCrossfader
                    autoTransition.active = false
                }
            }
        }

        // Render both decks in 64-bit Double
        aL.withUnsafeMutableBufferPointer { aLPtr in
            aR.withUnsafeMutableBufferPointer { aRPtr in
                deckA.renderStereo(frameCount: n, dstL: aLPtr.baseAddress!, dstR: aRPtr.baseAddress!)
            }
        }
        bL.withUnsafeMutableBufferPointer { bLPtr in
            bR.withUnsafeMutableBufferPointer { bRPtr in
                deckB.renderStereo(frameCount: n, dstL: bLPtr.baseAddress!, dstR: bRPtr.baseAddress!)
            }
        }

        let cueAOn = deckA.cueEnabled
        let cueBOn = deckB.cueEnabled
        let targetFaderA = deckA.fader
        let targetFaderB = deckB.fader
        let fCoeffA = deckA.faderSmoothCoeff
        let fCoeffB = deckB.faderSmoothCoeff

        var mPeakL: Double = 0
        var mPeakR: Double = 0
        var cPeakL: Double = 0
        var cPeakR: Double = 0

        for i in 0..<n {
            // Smooth mixer controls per-sample to prevent zipper noise
            deckA.smoothedFader += (targetFaderA - deckA.smoothedFader) * fCoeffA
            deckB.smoothedFader += (targetFaderB - deckB.smoothedFader) * fCoeffB
            smoothedCrossfader += (crossfader - smoothedCrossfader) * smoothCoeff
            smoothedMasterVol += (masterVolume - smoothedMasterVol) * smoothCoeff
            smoothedCueVol += (cueVolume - smoothedCueVol) * smoothCoeff
            smoothedCueMix += (cueMasterMix - smoothedCueMix) * smoothCoeff

            // Exact zero gating when fader is 0.0 (guarantees strict isolation)
            let gFaderA = targetFaderA == 0.0 && deckA.smoothedFader < 1e-6 ? 0.0 : deckA.smoothedFader
            let gFaderB = targetFaderB == 0.0 && deckB.smoothedFader < 1e-6 ? 0.0 : deckB.smoothedFader

            // Constant-power crossfader (-1 = full A, 0 = center, +1 = full B)
            let xfT = (smoothedCrossfader + 1.0) * 0.5
            let xfA = smoothedCrossfader >= 0.9999 ? 0.0 : cos(xfT * Double.pi * 0.5)
            let xfB = smoothedCrossfader <= -0.9999 ? 0.0 : sin(xfT * Double.pi * 0.5)

            let sAL = aL[i]
            let sAR = aR[i]
            let sBL = bL[i]
            let sBR = bR[i]

            let mRawL = (sAL * gFaderA * xfA + sBL * gFaderB * xfB) * smoothedMasterVol
            let mRawR = (sAR * gFaderA * xfA + sBR * gFaderB * xfB) * smoothedMasterVol

            let (mLimL, mLimR) = limiter.process(l: mRawL, r: mRawR)

            // Isolated Cue Bus: pre-fader, pre-crossfader, post-EQ & filter
            var cRawL = 0.0
            var cRawR = 0.0
            if cueAOn { cRawL += sAL; cRawR += sAR }
            if cueBOn { cRawL += sBL; cRawR += sBR }

            let mix = (cueMasterMix == 0.0 && smoothedCueMix < 1e-6) ? 0.0 : smoothedCueMix
            var cOutL = (cRawL * (1.0 - mix) + mLimL * mix) * smoothedCueVol
            var cOutR = (cRawR * (1.0 - mix) + mLimR * mix) * smoothedCueVol
            if cOutL > 0.99 { cOutL = 0.99 } else if cOutL < -0.99 { cOutL = -0.99 }
            if cOutR > 0.99 { cOutR = 0.99 } else if cOutR < -0.99 { cOutR = -0.99 }

            masterL[i] = Float(mLimL)
            masterR[i] = Float(mLimR)
            cueL[i] = Float(cOutL)
            cueR[i] = Float(cOutR)

            let amL = abs(mLimL); let amR = abs(mLimR)
            if amL > mPeakL { mPeakL = amL }
            if amR > mPeakR { mPeakR = amR }
            let acL = abs(cOutL); let acR = abs(cOutR)
            if acL > cPeakL { cPeakL = acL }
            if acR > cPeakR { cPeakR = acR }
        }

        let fML = Float(mPeakL)
        let fMR = Float(mPeakR)
        masterPeakL = max(fML, masterPeakL * 0.88)
        masterPeakR = max(fMR, masterPeakR * 0.88)
        if fML >= masterPeakHoldL { masterPeakHoldL = fML; masterHoldTicksL = 45 }
        else if masterHoldTicksL > 0 { masterHoldTicksL -= 1 }
        else { masterPeakHoldL *= 0.95 }
        if fMR >= masterPeakHoldR { masterPeakHoldR = fMR; masterHoldTicksR = 45 }
        else if masterHoldTicksR > 0 { masterHoldTicksR -= 1 }
        else { masterPeakHoldR *= 0.95 }
        if fML >= 0.966 || fMR >= 0.966 { masterClipped = true }
        cuePeakL = max(Float(cPeakL), cuePeakL * 0.88)
        cuePeakR = max(Float(cPeakR), cuePeakR * 0.88)
    }
}
