import Foundation

/// Studio-grade 64-bit stereo tempo-synced dub/tape Echo-Out with parallel 4-channel Hadamard
/// FDN dark reverb wash for melodic-clash transitions.
///
/// Captures the final 2.0 beats of outgoing A's dry melody (aRest) leading up to tB0 into a
/// dotted-eighth (0.75 * periodB) stereo ping-pong delay. The first repeat retains full melodic
/// presence while subsequent repeats progressively warm and darken through gentle 1-pole
/// feedback filters (180 Hz HPF + 4800 Hz LPF), decaying smoothly over 3-4 bars behind B.
/// The wet output blooms through a 3-stage Schroeder all-pass diffuser plus a parallel 4-channel
/// unitary Hadamard FDN dark reverb wash (~2.2 s RT60, 3500 Hz damping).
///
/// Pure 64-bit Double DSP at native sample rate — zero resampling, zero clicks, bit-exact
/// preservation outside [nAExact, nBExact).
public enum EchoOut {
    /// Delay time in beats (dotted eighth).
    public static let delayBeats = 0.75
    /// Length of the dry musical motif capture window before tB0, in beats.
    public static let sendBeats = 2.0
    /// Short raised-cosine fade on both ends of the send window, in beats.
    public static let sendFadeBeats = 0.15
    /// Crisp click-free cut/release ramp right AT/AFTER tCut (~20-30 ms), in beats.
    public static let cutRampBeats = 0.05
    /// Feedback gain per repeat (calibrated for lush 3-4 bar decay).
    public static let feedback = 0.88
    /// Gentle 1-pole tape feedback high-pass cutoff (Hz) — keeps sub-bass clean without thinning body.
    public static let hpfHz = 150.0
    /// Gentle 1-pole tape feedback low-pass cutoff (Hz) — progressive analog warmth on repeats.
    public static let lpfHz = 4800.0
    /// Schroeder all-pass diffusion coefficient.
    public static let diffuserGain = 0.42
    /// Parallel 4-channel Hadamard FDN dark reverb parameters.
    public static let fdnMix = 0.28
    public static let fdnRT60Seconds = 2.2
    public static let fdnDampingHz = 3500.0
    /// Wet echo-bus level relative to dry A melody (calibrated so repeat 1 sits -2 to -5 dB below dry).
    public static let wetGain = 0.88
    /// Maximum echo tail room after tB0 (6 bars = 24 beats), with 4-beat smooth safety fade.
    public static let maxTailBeats = 24.0
    public static let safetyFadeBeats = 4.0

    private struct OnePoleLPF {
        var a: Double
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
        var a: Double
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

    private struct AllPass {
        var buffer: [Double]
        var index: Int = 0
        var g: Double

        init(delaySamples: Int, gain: Double) {
            self.buffer = [Double](repeating: 0, count: max(1, delaySamples))
            self.g = gain
        }

        mutating func process(_ x: Double) -> Double {
            let delayed = buffer[index]
            let w = x + g * delayed
            let y = -g * w + delayed
            buffer[index] = w
            index += 1
            if index >= buffer.count { index = 0 }
            return y
        }
    }

    /// 4-channel unitary Hadamard Feedback Delay Network dark reverb wash.
    private struct HadamardFDN4 {
        var d0: [Double]; var i0 = 0; var g0: Double; var lp0: OnePoleLPF
        var d1: [Double]; var i1 = 0; var g1: Double; var lp1: OnePoleLPF
        var d2: [Double]; var i2 = 0; var g2: Double; var lp2: OnePoleLPF
        var d3: [Double]; var i3 = 0; var g3: Double; var lp3: OnePoleLPF

        init(sampleRate: Double, rt60: Double, dampingHz: Double) {
            let scale = sampleRate / 48000.0
            func scaledOdd(_ base48k: Int) -> Int {
                let n = max(17, Int((Double(base48k) * scale).rounded()))
                return (n % 2 == 0) ? (n + 1) : n
            }
            // Prime lengths at 48 kHz: ~37 ms, ~47 ms, ~59 ms, ~71 ms
            let n0 = scaledOdd(1777)
            let n1 = scaledOdd(2251)
            let n2 = scaledOdd(2833)
            let n3 = scaledOdd(3407)
            self.d0 = [Double](repeating: 0, count: n0)
            self.d1 = [Double](repeating: 0, count: n1)
            self.d2 = [Double](repeating: 0, count: n2)
            self.d3 = [Double](repeating: 0, count: n3)
            self.g0 = pow(10.0, -3.0 * (Double(n0) / sampleRate) / rt60)
            self.g1 = pow(10.0, -3.0 * (Double(n1) / sampleRate) / rt60)
            self.g2 = pow(10.0, -3.0 * (Double(n2) / sampleRate) / rt60)
            self.g3 = pow(10.0, -3.0 * (Double(n3) / sampleRate) / rt60)
            self.lp0 = OnePoleLPF(cutoffHz: dampingHz, sampleRate: sampleRate)
            self.lp1 = OnePoleLPF(cutoffHz: dampingHz, sampleRate: sampleRate)
            self.lp2 = OnePoleLPF(cutoffHz: dampingHz, sampleRate: sampleRate)
            self.lp3 = OnePoleLPF(cutoffHz: dampingHz, sampleRate: sampleRate)
        }

        mutating func process(left inL: Double, right inR: Double) -> (Double, Double) {
            let y0 = lp0.process(d0[i0]) * g0
            let y1 = lp1.process(d1[i1]) * g1
            let y2 = lp2.process(d2[i2]) * g2
            let y3 = lp3.process(d3[i3]) * g3

            // Unitary 4x4 Hadamard feedback matrix (energy-preserving)
            let h0 = 0.5 * (y0 + y1 + y2 + y3)
            let h1 = 0.5 * (y0 - y1 + y2 - y3)
            let h2 = 0.5 * (y0 + y1 - y2 - y3)
            let h3 = 0.5 * (y0 - y1 - y2 + y3)

            d0[i0] = h0 + 0.5 * inL
            d1[i1] = h1 + 0.5 * inR
            d2[i2] = h2 + 0.5 * inL
            d3[i3] = h3 - 0.5 * inR

            i0 += 1; if i0 >= d0.count { i0 = 0 }
            i1 += 1; if i1 >= d1.count { i1 = 0 }
            i2 += 1; if i2 >= d2.count { i2 = 0 }
            i3 += 1; if i3 >= d3.count { i3 = 0 }

            return (0.5 * (y0 + y2), 0.5 * (y1 - y3))
        }
    }

    public struct Tail: Sendable {
        public var startIndex: Int
        public var left: [Double]
        public var right: [Double]
    }

    /// Renders the isolated stereo echo-out tail in [startIndex ..< startIndex + left.count]
    /// (indices relative to origin in MixRenderer's working buffer).
    public static func render(
        aRestLeft: [Double],
        aRestRight: [Double],
        origin: Int,
        outputCount: Int,
        sampleRate: Double,
        tCut: Double,
        periodB: Double,
        aGain: Double,
        nAExact: Int,
        nBExact: Int
    ) -> Tail? {
        guard outputCount > 32, sampleRate > 0, periodB > 0 else { return nil }
        let cutRamp = cutRampBeats * periodB
        let sendStartTime = tCut - sendBeats * periodB
        let sendInEnd = sendStartTime + sendFadeBeats * periodB
        let sendEndTime = tCut + cutRamp
        let maxTailTime = min(Double(nBExact) / sampleRate, tCut + maxTailBeats * periodB)
        guard maxTailTime > tCut else { return nil }
        let safetyFadeStart = max(tCut, maxTailTime - safetyFadeBeats * periodB)

        let startFrame = max(origin, Int((sendStartTime * sampleRate).rounded(.down)))
        let endFrame = min(origin + outputCount, min(nBExact, Int((maxTailTime * sampleRate).rounded(.up))))
        let startIdx = startFrame - origin
        let endIdx = endFrame - origin
        let count = endIdx - startIdx
        guard count > 0 else { return nil }

        let delaySamples = max(1, Int((delayBeats * periodB * sampleRate).rounded()))
        var bufL = [Double](repeating: 0, count: delaySamples)
        var bufR = [Double](repeating: 0, count: delaySamples)
        var delayPos = 0

        // Gentle 1-pole filters applied ONLY inside the feedback return so repeat 1 keeps full presence.
        var hpfL = OnePoleHPF(cutoffHz: hpfHz, sampleRate: sampleRate)
        var hpfR = OnePoleHPF(cutoffHz: hpfHz, sampleRate: sampleRate)
        var lpfL = OnePoleLPF(cutoffHz: lpfHz, sampleRate: sampleRate)
        var lpfR = OnePoleLPF(cutoffHz: lpfHz, sampleRate: sampleRate)

        let scale = sampleRate / 48000.0
        func scaledOdd(_ base48k: Int) -> Int {
            let n = max(3, Int((Double(base48k) * scale).rounded()))
            return (n % 2 == 0) ? (n + 1) : n
        }
        var apL1 = AllPass(delaySamples: scaledOdd(811), gain: diffuserGain)
        var apL2 = AllPass(delaySamples: scaledOdd(1399), gain: diffuserGain)
        var apL3 = AllPass(delaySamples: scaledOdd(2063), gain: diffuserGain)
        var apR1 = AllPass(delaySamples: scaledOdd(823), gain: diffuserGain)
        var apR2 = AllPass(delaySamples: scaledOdd(1423), gain: diffuserGain)
        var apR3 = AllPass(delaySamples: scaledOdd(2087), gain: diffuserGain)

        var fdn = HadamardFDN4(sampleRate: sampleRate, rt60: fdnRT60Seconds, dampingHz: fdnDampingHz)

        var outL = [Double](repeating: 0, count: count)
        var outR = [Double](repeating: 0, count: count)

        for k in 0..<count {
            let i = startIdx + k
            let tIndex = origin + i
            let time = Double(tIndex) / sampleRate

            // Capture full 2.0-beat musical motif of dry aRest right up to tCut, ramping out cleanly over [tCut, tCut + cutRamp].
            var sendL = 0.0
            var sendR = 0.0
            if time >= sendStartTime && time < sendEndTime && i >= 0 && i < aRestLeft.count && i < aRestRight.count {
                let winIn = Curves.raisedCosine(time, sendStartTime, sendInEnd, 0.0, 1.0)
                let winOut = Curves.raisedCosine(time, tCut, sendEndTime, 1.0, 0.0)
                let fader = Curves.raisedCosine(time, tCut - 4.0 * periodB, tCut, 1.0, aGain)
                let g = winIn * winOut * fader
                sendL = aRestLeft[i] * g
                sendR = aRestRight[i] * g
            }

            // Read dotted-eighth delay taps at full presence for repeat 1.
            let tapL = bufL[delayPos]
            let tapR = bufR[delayPos]

            // Progressive 1-pole tape darkening ONLY on the feedback return (unity-RMS ping-pong L<->R).
            let filtL = lpfL.process(hpfL.process(tapL))
            let filtR = lpfR.process(hpfR.process(tapR))
            bufL[delayPos] = sendL + feedback * filtR
            bufR[delayPos] = sendR + feedback * filtL
            delayPos += 1
            if delayPos >= delaySamples { delayPos = 0 }

            // Diffuse wet echo taps through 3-stage Schroeder all-pass + parallel Hadamard FDN wash.
            let diffL = apL3.process(apL2.process(apL1.process(tapL)))
            let diffR = apR3.process(apR2.process(apR1.process(tapR)))
            let (revL, revR) = fdn.process(left: diffL, right: diffR)
            let wetL = (1.0 - fdnMix) * diffL + fdnMix * revL
            let wetR = (1.0 - fdnMix) * diffR + fdnMix * revR

            // Open wet bus cleanly over [tCut, tCut + cutRamp], complementary to dry A's cut; apply safety tail fade and bit-exact guard.
            if tIndex >= nAExact && tIndex < nBExact && time >= tCut {
                let openEnv = Curves.raisedCosine(time, tCut, sendEndTime, 0.0, 1.0)
                let tailEnv = Curves.raisedCosine(time, safetyFadeStart, maxTailTime, 1.0, 0.0)
                let g = wetGain * openEnv * tailEnv
                outL[k] = wetL * g
                outR[k] = wetR * g
            }
        }

        return Tail(startIndex: startIdx, left: outL, right: outR)
    }

    /// Renders and mixes the echo-out tail into the working stereo mix and A-contribution buffers.
    static func apply(
        aRestLeft: [Double],
        aRestRight: [Double],
        origin: Int,
        outputCount: Int,
        sampleRate: Double,
        tCut: Double,
        periodB: Double,
        aGain: Double,
        nAExact: Int,
        nBExact: Int,
        outLeft: inout [Double],
        outRight: inout [Double],
        contribAL: inout [Double],
        contribAR: inout [Double]
    ) {
        guard let tail = render(
            aRestLeft: aRestLeft,
            aRestRight: aRestRight,
            origin: origin,
            outputCount: outputCount,
            sampleRate: sampleRate,
            tCut: tCut,
            periodB: periodB,
            aGain: aGain,
            nAExact: nAExact,
            nBExact: nBExact
        ) else { return }

        let base = tail.startIndex
        for k in 0..<tail.left.count {
            let idx = base + k
            guard idx >= 0 && idx < outputCount else { continue }
            let wl = tail.left[k]
            let wr = tail.right[k]
            outLeft[idx] += wl
            outRight[idx] += wr
            contribAL[idx] += wl
            contribAR[idx] += wr
        }
    }
}
