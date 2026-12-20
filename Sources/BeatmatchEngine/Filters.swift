import Foundation

/// One biquad section, a0 normalized to 1. Coefficients follow the Audio EQ Cookbook
/// bilinear transform, which matches a Butterworth section at the given Q.
struct Biquad: Sendable {
    var b0: Double
    var b1: Double
    var b2: Double
    var a1: Double
    var a2: Double

    func filtered(_ x: [Double]) -> [Double] {
        var y = [Double](repeating: 0, count: x.count)
        var z1 = 0.0
        var z2 = 0.0
        for i in 0..<x.count {
            let input = x[i]
            let output = b0 * input + z1
            z1 = b1 * input - a1 * output + z2
            z2 = b2 * input - a2 * output
            y[i] = output
        }
        return y
    }
}

enum Butterworth {
    /// Q factors for the analog Butterworth lowpass of even order, one per biquad.
    static func qs(order: Int) -> [Double] {
        precondition(order >= 2 && order % 2 == 0)
        var out: [Double] = []
        let pairs = order / 2
        for k in 0..<pairs {
            let theta = Double.pi * Double(2 * k + 1) / Double(2 * order)
            out.append(1.0 / (2.0 * sin(theta)))
        }
        return out
    }

    static func lowpass(fc: Double, sampleRate: Double, q: Double) -> Biquad {
        let k = tan(Double.pi * fc / sampleRate)
        let norm = 1.0 / (1.0 + k / q + k * k)
        return Biquad(
            b0: k * k * norm,
            b1: 2 * k * k * norm,
            b2: k * k * norm,
            a1: 2 * (k * k - 1) * norm,
            a2: (1 - k / q + k * k) * norm
        )
    }

    static func highpass(fc: Double, sampleRate: Double, q: Double) -> Biquad {
        let k = tan(Double.pi * fc / sampleRate)
        let norm = 1.0 / (1.0 + k / q + k * k)
        return Biquad(
            b0: norm,
            b1: -2 * norm,
            b2: norm,
            a1: 2 * (k * k - 1) * norm,
            a2: (1 - k / q + k * k) * norm
        )
    }

    static func lowpassSections(order: Int, fc: Double, sampleRate: Double) -> [Biquad] {
        qs(order: order).map { lowpass(fc: fc, sampleRate: sampleRate, q: $0) }
    }

    static func highpassSections(order: Int, fc: Double, sampleRate: Double) -> [Biquad] {
        qs(order: order).map { highpass(fc: fc, sampleRate: sampleRate, q: $0) }
    }
}

enum ZeroPhase {
    /// Forward-backward filtering. A 2nd-order Butterworth run this way has
    /// Linkwitz-Riley 4th-order magnitude (–6 dB at fc, approaching –24 dB/octave)
    /// and zero phase. Padding is odd reflection, long enough for a 200 Hz section to settle.
    static func filtfilt(_ sections: [Biquad], _ x: [Double], sampleRate: Double) -> [Double] {
        guard x.count >= 8, !sections.isEmpty else { return x }
        let desired = Int((0.35 * sampleRate).rounded())
        let pad = min(x.count - 1, max(32, desired))
        var y = oddExtend(x, pad)
        for section in sections {
            y = section.filtered(y)
        }
        y.reverse()
        for section in sections {
            y = section.filtered(y)
        }
        y.reverse()
        return Array(y[pad..<(pad + x.count)])
    }

    static func oddExtend(_ x: [Double], _ n: Int) -> [Double] {
        guard n > 0, x.count > n else { return x }
        var y = [Double]()
        y.reserveCapacity(x.count + 2 * n)
        let edgeL = x[0]
        for i in stride(from: n, through: 1, by: -1) {
            y.append(2 * edgeL - x[i])
        }
        y.append(contentsOf: x)
        let edgeR = x[x.count - 1]
        for i in 1...n {
            y.append(2 * edgeR - x[x.count - 1 - i])
        }
        return y
    }
}

/// Linear-phase (zero-phase) complementary crossover.
///
/// The low band is a zero-phase Linkwitz-Riley 24 dB/octave lowpass: Butterworth order 2
/// applied forward and back, which is the magnitude v7's `sosfiltfilt(butter(2))` produced.
/// Higher bands are the complementary residual, so low + mid + high equals the input
/// with no delay. v7 fades everything above the bass split as one group; the 4 kHz
/// split is still a real LR24 section so measurements and the 3-band bank stay honest.
enum Crossover {
    struct Bands {
        var low: [Double]
        var mid: [Double]
        var high: [Double]
    }

    static func lowpassLR24(_ x: [Double], fc: Double, sampleRate: Double) -> [Double] {
        let section = Butterworth.lowpass(fc: fc, sampleRate: sampleRate, q: 1 / 2.0.squareRoot())
        return ZeroPhase.filtfilt([section], x, sampleRate: sampleRate)
    }

    static func splitLowRest(_ x: [Double], fc: Double, sampleRate: Double) -> (low: [Double], rest: [Double]) {
        let low = lowpassLR24(x, fc: fc, sampleRate: sampleRate)
        var rest = [Double](repeating: 0, count: x.count)
        for i in 0..<x.count { rest[i] = x[i] - low[i] }
        return (low, rest)
    }

    static func splitThree(_ x: [Double], lowHz: Double, highHz: Double, sampleRate: Double) -> Bands {
        let lowCut = min(lowHz, highHz)
        let highCut = max(lowHz, highHz)
        let low = lowpassLR24(x, fc: lowCut, sampleRate: sampleRate)
        let belowHigh = lowpassLR24(x, fc: highCut, sampleRate: sampleRate)
        var mid = [Double](repeating: 0, count: x.count)
        var high = [Double](repeating: 0, count: x.count)
        for i in 0..<x.count {
            mid[i] = belowHigh[i] - low[i]
            high[i] = x[i] - belowHigh[i]
        }
        return Bands(low: low, mid: mid, high: high)
    }

    /// 20–150 Hz measurement band used for the bass step. Zero-phase, steep enough
    /// that a 1 kHz tone is rejected and an 80 Hz tone is kept.
    static func bassMeter(_ x: [Double], sampleRate: Double) -> [Double] {
        let hp = Butterworth.highpassSections(order: 4, fc: 20, sampleRate: sampleRate)
        let lp = Butterworth.lowpassSections(order: 4, fc: 150, sampleRate: sampleRate)
        return ZeroPhase.filtfilt(hp + lp, x, sampleRate: sampleRate)
    }
}
