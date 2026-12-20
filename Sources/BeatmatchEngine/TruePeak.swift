import Foundation

/// 4× windowed-sinc true-peak estimate. Used only to decide a fader gain.
/// The mix itself is never resampled.
enum TruePeak {
    private static let filter: [Double] = design()

    static func linear(left: [Double], right: [Double]) -> Double {
        max(peak(left), peak(right))
    }

    static func decibels(left: [Double], right: [Double]) -> Double {
        20 * log10(max(linear(left: left, right: right), 1e-12))
    }

    static func peak(_ x: [Double]) -> Double {
        if x.isEmpty { return 0 }
        if x.count == 1 { return abs(x[0]) }
        let h = filter
        let outCount = (x.count - 1) * 4 + h.count
        var acc = [Double](repeating: 0, count: outCount)
        for k in 0..<x.count {
            let base = 4 * k
            let sample = x[k]
            for i in 0..<h.count {
                let dest = base + i
                if dest < acc.count { acc[dest] += sample * h[i] }
            }
        }
        // The 4× tail rings above a constant until every tap is on the
        // signal. Measure the settled interior; raw samples still cover the ends.
        let margin = x.count > 400 ? h.count : 0
        let last = min(acc.count, 4 * (x.count - 1) + 1)
        var maxAbs = 0.0
        if margin < last {
            for i in margin..<last { maxAbs = max(maxAbs, abs(acc[i])) }
        }
        for sample in x { maxAbs = max(maxAbs, abs(sample)) }
        return maxAbs
    }

    private static func design() -> [Double] {
        let length = 97
        let mid = (length - 1) / 2
        let factor = 4.0
        var h = [Double](repeating: 0, count: length)
        for i in 0..<length {
            let x = Double(i - mid) / factor
            let sinc = abs(x) < 1e-12 ? 1.0 : sin(Double.pi * x) / (Double.pi * x)
            h[i] = sinc * kaiser(index: i, length: length, beta: 10)
        }
        // Each 4× phase must pass DC at unity. Normalizing only the
        // phase-0 taps leaves the in-between phases hot and a constant
        // reads above its sample value.
        for phase in 0..<4 {
            var sum = 0.0
            var i = phase
            while i < length {
                sum += h[i]
                i += 4
            }
            if abs(sum) > 1e-12 {
                var j = phase
                while j < length {
                    h[j] /= sum
                    j += 4
                }
            }
        }
        return h
    }

    private static func kaiser(index: Int, length: Int, beta: Double) -> Double {
        if length <= 1 { return 1 }
        let t = 2 * Double(index) / Double(length - 1) - 1
        let inside = max(0, 1 - t * t)
        return bessel0(beta * inside.squareRoot()) / bessel0(beta)
    }

    private static func bessel0(_ x: Double) -> Double {
        var sum = 1.0
        var term = 1.0
        for k in 1...20 {
            term *= (x * x) / (4 * Double(k) * Double(k))
            sum += term
            if term < 1e-12 * sum { break }
        }
        return sum
    }
}
