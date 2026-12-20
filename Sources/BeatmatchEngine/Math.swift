import Foundation

enum Math {
    static func iround(_ x: Double) -> Int {
        Int(x.rounded(.toNearestOrAwayFromZero))
    }

    static func clamp<T: Comparable>(_ x: T, _ lo: T, _ hi: T) -> T {
        min(hi, max(lo, x))
    }

    static func smoothstep(_ u: Double) -> Double {
        let x = clamp(u, 0, 1)
        return x * x * (3 - 2 * x)
    }

    /// Linear percentile, matching NumPy's default (`method="linear"`).
    static func percentile(_ values: [Double], _ percent: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        if values.count == 1 { return values[0] }
        let sorted = values.sorted()
        let q = clamp(percent, 0, 100) / 100
        let rank = q * Double(sorted.count - 1)
        let lo = Int(rank)
        let hi = min(sorted.count - 1, lo + 1)
        let fraction = rank - Double(lo)
        return sorted[lo] * (1 - fraction) + sorted[hi] * fraction
    }

    static func mean(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    static func rms(_ values: ArraySlice<Double>) -> Double {
        guard !values.isEmpty else { return 0 }
        var sum = 0.0
        for v in values { sum += v * v }
        return (sum / Double(values.count)).squareRoot()
    }

    static func rms(_ values: [Double]) -> Double {
        rms(values[...])
    }

    static func db(_ power: Double) -> Double {
        10 * log10(power + 1e-20)
    }

    static func fromDB(_ db: Double) -> Double {
        pow(10, db / 20)
    }

    static func median(_ values: [Double]) -> Double {
        percentile(values, 50)
    }

    /// Reflect index the way `scipy.ndimage` `mode="reflect"` does
    /// (`d c b a | a b c d | d c b a` — the edge sample is repeated).
    static func reflectIndex(_ index: Int, count: Int) -> Int {
        if count <= 1 { return 0 }
        let period = 2 * count
        var m = index % period
        if m < 0 { m += period }
        if m < count { return m }
        return period - m - 1
    }

    static func medianFilter(_ values: [Double], kernel: Int) -> [Double] {
        let n = values.count
        if n == 0 { return [] }
        let k = max(1, kernel | 1)
        if k == 1 || n == 1 { return values }
        let half = k / 2
        var window = [Double](repeating: 0, count: k)
        for j in 0..<k {
            let v = values[reflectIndex(j - half, count: n)]
            if v.isNaN { return medianFilterReference(values, kernel: k) }
            window[j] = v
        }
        window.sort()
        var out = [Double](repeating: 0, count: n)
        out[0] = window[half]
        let interiorStart = half + 1
        let interiorEnd = n - half
        window.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            for i in 1..<n {
                let outgoing: Double
                let incoming: Double
                if i >= interiorStart && i < interiorEnd {
                    outgoing = values[i - 1 - half]
                    incoming = values[i + half]
                } else {
                    outgoing = values[reflectIndex(i - 1 - half, count: n)]
                    incoming = values[reflectIndex(i + half, count: n)]
                }
                if incoming.isNaN {
                    out = medianFilterReference(values, kernel: k)
                    return
                }
                if outgoing.bitPattern != incoming.bitPattern || outgoing == 0 {
                    var lo = 0
                    var hi = k
                    while lo < hi {
                        let mid = (lo + hi) >> 1
                        if ptr[mid] < outgoing { lo = mid + 1 } else { hi = mid }
                    }
                    var rem = lo
                    if outgoing == 0 {
                        let bits = outgoing.bitPattern
                        while rem < k && ptr[rem] == 0 && ptr[rem].bitPattern != bits {
                            rem += 1
                        }
                    }
                    lo = 0
                    hi = k
                    if incoming == 0 {
                        while lo < hi {
                            let mid = (lo + hi) >> 1
                            if ptr[mid] <= incoming { lo = mid + 1 } else { hi = mid }
                        }
                    } else {
                        while lo < hi {
                            let mid = (lo + hi) >> 1
                            if ptr[mid] < incoming { lo = mid + 1 } else { hi = mid }
                        }
                    }
                    var ins = lo
                    if rem < ins {
                        ins -= 1
                        var p = rem
                        while p < ins {
                            ptr[p] = ptr[p + 1]
                            p += 1
                        }
                        ptr[ins] = incoming
                    } else if ins < rem {
                        var p = rem
                        while p > ins {
                            ptr[p] = ptr[p - 1]
                            p -= 1
                        }
                        ptr[ins] = incoming
                    } else {
                        ptr[ins] = incoming
                    }
                }
                out[i] = ptr[half]
            }
        }
        return out
    }

    static func medianFilterReference(_ values: [Double], kernel: Int) -> [Double] {
        let n = values.count
        if n == 0 { return [] }
        let k = max(1, kernel | 1)
        let half = k / 2
        var window = [Double](repeating: 0, count: k)
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            for j in 0..<k {
                window[j] = values[reflectIndex(i + j - half, count: n)]
            }
            window.sort()
            out[i] = window[half]
        }
        return out
    }
}

/// Deterministic TPDF source. Not NumPy's PCG stream; the distribution is what matters.
struct TPDFNoise: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed == 0 ? 0x4D595DF4D0F33173 : seed
    }

    mutating func unit() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let bits = (state >> 11) & ((1 << 53) - 1)
        return Double(bits) / Double(1 << 53)
    }

    /// Triangular noise in [-1, 1).
    mutating func sample() -> Double {
        unit() + unit() - 1
    }
}

enum Dither {
    /// `floor(sample * 32768 + dither * weight + 0.5)`, clipped to int16.
    /// Weight 0 is ordinary round-to-nearest, which is identity for exact int16/32768 values.
    static func quantize(sample: Double, dither: Double, weight: Double) -> Int16 {
        let x = sample * 32768.0 + dither * weight
        var y = (x + 0.5).rounded(.down)
        if y > 32767 { y = 32767 }
        if y < -32768 { y = -32768 }
        return Int16(y)
    }

    static func weight(frame: Int, rampInEnd: Int, rampOutStart: Int, ramp: Int, extraFadeStart: Int?) -> Double {
        let t = Double(frame)
        let up = rampUnit(t, Double(rampInEnd - ramp), Double(rampInEnd))
        let down = 1 - rampUnit(t, Double(rampOutStart), Double(rampOutStart + ramp))
        var w = up * down
        if let fade = extraFadeStart {
            w = max(w, rampUnit(t, Double(fade), Double(fade + ramp)))
        }
        if w < 0 { return 0 }
        if w > 1 { return 1 }
        return w
    }

    private static func rampUnit(_ t: Double, _ a: Double, _ b: Double) -> Double {
        if b <= a { return t >= b ? 1 : 0 }
        if t <= a { return 0 }
        if t >= b { return 1 }
        return (t - a) / (b - a)
    }
}
