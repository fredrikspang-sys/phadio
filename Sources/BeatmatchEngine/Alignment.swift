import Foundation

/// Sub-millisecond grid alignment.
///
/// v7 shifted B by a measured onset lag (the approved render used +19 ms) so kicks
/// and hi-hats landed on A's grid. Here that lag is the difference of each song's
/// acoustic-onset bias, estimated in the 150 Hz–4 kHz band and in a hi-hat band
/// above 6 kHz. The applied shift is an integer number of samples: at 48 kHz one
/// sample is 0.021 ms, and a fractional delay would filter B and break the bit-exact tail.
public enum OnsetAlignment {
    public static func sampleShift(
        aMono: [Double],
        aSampleRate: Double,
        aBeatTimes: [Double],
        bMono: [Double],
        bSampleRate: Double,
        bBeatTimes: [Double],
        maxMilliseconds: Double = 40
    ) -> (samples: Int, clamped: Bool) {
        guard aSampleRate == bSampleRate else { return (0, false) }
        // Primary: wide, sixteenth-note circular phase of the strong transients in each
        // window (sees groove offsets up to 1/8 beat, i.e. ~80 ms at 94 BPM, which the
        // +-20 ms per-beat peak search cannot). Fallback: the per-beat median biases.
        var seconds: Double
        let limit = maxMilliseconds / 1000
        if let phA = localPhase(mono: aMono, sampleRate: aSampleRate, beatTimes: aBeatTimes),
           let phB = localPhase(mono: bMono, sampleRate: bSampleRate, beatTimes: bBeatTimes),
           abs(phA - phB) <= limit {
            // Only trusted inside the existing limit: larger values are ambiguous on the
            // sixteenth circle, so those cases keep the per-beat median path below.
            seconds = phA - phB
        } else {
            let biasA = biases(mono: aMono, sampleRate: aSampleRate, beatTimes: aBeatTimes)
            let biasB = biases(mono: bMono, sampleRate: bSampleRate, beatTimes: bBeatTimes)
            guard biasA.count >= 4, biasB.count >= 4 else { return (0, false) }
            seconds = Math.median(biasA) - Math.median(biasB)
        }
        let clamped = abs(seconds) > limit
        let used = Math.clamp(seconds, -limit, limit)
        return (Math.iround(used * aSampleRate), clamped)
    }

    /// Local groove phase of a beat window, in seconds (positive = transients later than the
    /// grid). Strong onsets (body 150-4000 Hz plus hats above 6 kHz, 2.5 ms log-energy flux,
    /// minus a 200 ms local mean, top 7 %, 60 ms apart) are folded onto the sixteenth-note
    /// grid between their two surrounding beats and averaged on the circle, weighted by
    /// onset strength. Returns nil when the window has too few onsets or no consistent phase.
    static func localPhase(mono: [Double], sampleRate: Double, beatTimes: [Double]) -> Double? {
        guard let d = grooveDetail(mono: mono, sampleRate: sampleRate, beatTimes: beatTimes), d.resultant >= 0.2, d.onsets >= 8 else { return nil }
        return d.phase
    }

    /// Sixteenth-note groove phase (seconds) and its consistency (resultant 0...1, higher =
    /// transients sit tighter on the beat grid) for a window of beat times.
    public static func grooveDetail(mono: [Double], sampleRate: Double, beatTimes: [Double]) -> (phase: Double, resultant: Double, onsets: Int)? {
        guard beatTimes.count >= 4, mono.count > 64 else { return nil }
        let times = beatTimes.sorted()
        guard let first = times.first, let last = times.last, last > first else { return nil }
        let period = (last - first) / Double(times.count - 1)
        let pad = Int((0.25 * sampleRate).rounded())
        let s0 = max(0, Int((first * sampleRate).rounded()) - pad)
        let s1 = min(mono.count, Int(((last + period) * sampleRate).rounded()) + pad)
        guard s1 - s0 > Int(sampleRate) else { return nil }
        let slice = Array(mono[s0..<s1])
        let bands = [band(slice, sampleRate: sampleRate, highpass: 150, lowpass: 4000),
                     band(slice, sampleRate: sampleRate, highpass: 6000, lowpass: nil)]
        let hop = max(1, Int((0.0025 * sampleRate).rounded()))
        let frames = slice.count / hop
        guard frames > 100 else { return nil }
        var flux = [Double](repeating: 0, count: frames)
        for x in bands {
            var prev = 0.0
            for f in 0..<frames {
                var e = 0.0
                for i in (f * hop)..<((f + 1) * hop) { e += x[i] * x[i] }
                let l = 10 * log10(e / Double(hop) + 1e-12)
                if f > 0 { flux[f] += max(0, l - prev) }
                prev = l
            }
        }
        let w = max(1, Int((0.1 / 0.0025).rounded()))
        var prefix = [Double](repeating: 0, count: frames + 1)
        for f in 0..<frames { prefix[f + 1] = prefix[f] + flux[f] }
        var novelty = [Double](repeating: 0, count: frames)
        for f in 0..<frames {
            let a = max(0, f - w), b = min(frames, f + w)
            novelty[f] = max(0, flux[f] - (prefix[b] - prefix[a]) / Double(b - a))
        }
        let origin = Double(s0) / sampleRate
        let fStart = max(1, Int(((first - origin) / 0.0025).rounded()))
        let fEnd = min(frames - 1, Int(((last + period - origin) / 0.0025).rounded()))
        guard fEnd - fStart > 40 else { return nil }
        let window = Array(novelty[fStart..<fEnd]).sorted()
        let threshold = window[min(window.count - 1, Int(Double(window.count) * 0.93))]
        guard threshold > 0 else { return nil }
        var re = 0.0, im = 0.0, total = 0.0, count = 0
        let refractory = Int((0.06 / 0.0025).rounded())
        var f = fStart
        while f < fEnd {
            if novelty[f] >= threshold, novelty[f] >= novelty[f - 1], novelty[f] >= novelty[f + 1] {
                let t = origin + (Double(f) + 0.5) * Double(hop) / sampleRate
                var k = 0
                while k + 1 < times.count && times[k + 1] <= t { k += 1 }
                let t0 = times[k]
                let t1 = k + 1 < times.count ? times[k + 1] : t0 + period
                let frac = (t - t0) / max(1e-6, t1 - t0)
                let ph = 2 * Double.pi * 4 * frac
                re += novelty[f] * cos(ph)
                im += novelty[f] * sin(ph)
                total += novelty[f]
                count += 1
                f += refractory
            } else {
                f += 1
            }
        }
        guard count >= 4, total > 0 else { return nil }
        let resultant = (re * re + im * im).squareRoot() / total
        return (atan2(im, re) / (2 * Double.pi) / 4 * period, resultant, count)
    }

    /// Positive bias means the acoustic onset is later than the grid time.
    static func biases(mono: [Double], sampleRate: Double, beatTimes: [Double]) -> [Double] {
        guard !beatTimes.isEmpty, mono.count > 64 else { return [] }
        let first = beatTimes.min() ?? 0
        let last = beatTimes.max() ?? 0
        let pad = Int((0.08 * sampleRate).rounded())
        let s0 = max(0, Int((first * sampleRate).rounded()) - pad)
        let s1 = min(mono.count, Int((last * sampleRate).rounded()) + pad)
        guard s1 - s0 > 64 else { return [] }
        let slice = Array(mono[s0..<s1])
        let body = band(slice, sampleRate: sampleRate, highpass: 150, lowpass: 4000)
        let hats = band(slice, sampleRate: sampleRate, highpass: 6000, lowpass: nil)
        let origin = Double(s0) / sampleRate
        var offsets: [Double] = []
        offsets.append(contentsOf: peakOffsets(body, sampleRate: sampleRate, origin: origin, beatTimes: beatTimes))
        offsets.append(contentsOf: peakOffsets(hats, sampleRate: sampleRate, origin: origin, beatTimes: beatTimes))
        return offsets
    }

    private static func band(_ x: [Double], sampleRate: Double, highpass: Double?, lowpass: Double?) -> [Double] {
        var sections: [Biquad] = []
        if let highpass {
            sections.append(Butterworth.highpass(fc: highpass, sampleRate: sampleRate, q: 1 / 2.0.squareRoot()))
        }
        if let lowpass {
            sections.append(Butterworth.lowpass(fc: lowpass, sampleRate: sampleRate, q: 1 / 2.0.squareRoot()))
        }
        return ZeroPhase.filtfilt(sections, x, sampleRate: sampleRate)
    }

    private static func peakOffsets(
        _ x: [Double],
        sampleRate: Double,
        origin: Double,
        beatTimes: [Double]
    ) -> [Double] {
        let radius = max(2, Int((0.020 * sampleRate).rounded()))
        var offsets: [Double] = []
        for beat in beatTimes {
            let center = Int(((beat - origin) * sampleRate).rounded())
            let lo = center - radius
            let hi = center + radius
            if lo < 1 || hi >= x.count - 1 { continue }
            var best = lo
            var bestValue = -1.0
            for i in lo...hi {
                let value = abs(x[i])
                if value > bestValue {
                    bestValue = value
                    best = i
                }
            }
            if bestValue < 1e-5 { continue }
            let y0 = abs(x[best - 1])
            let y1 = abs(x[best])
            let y2 = abs(x[best + 1])
            let denom = y0 - 2 * y1 + y2
            var delta = 0.0
            if abs(denom) > 1e-12 {
                delta = Math.clamp(0.5 * (y0 - y2) / denom, -1, 1)
            }
            let peakTime = origin + (Double(best) + delta) / sampleRate
            offsets.append(peakTime - beat)
        }
        return offsets
    }
}

enum LatencyEstimator {
    /// Integer lag of `candidate` relative to `reference`. Positive means the candidate is late.
    static func lag(
        reference: [Double],
        candidate: [Double],
        segStart: Int,
        segEnd: Int,
        maxLag: Int
    ) -> Int {
        let length = segEnd - segStart
        guard length > 32, maxLag > 0 else { return 0 }
        var bestLag = 0
        var best = -Double.greatestFiniteMagnitude
        var found = false
        for offset in -maxLag...maxLag {
            let b0 = segStart + offset
            let b1 = segEnd + offset
            if segStart < 0 || b0 < 0 || segEnd > reference.count || b1 > candidate.count { continue }
            var dot = 0.0
            var e1 = 0.0
            var e2 = 0.0
            for i in 0..<length {
                let x = reference[segStart + i]
                let y = candidate[b0 + i]
                dot += x * y
                e1 += x * x
                e2 += y * y
            }
            if e1 < 1e-8 || e2 < 1e-8 { continue }
            let correlation = dot / (e1 * e2).squareRoot()
            if correlation > best {
                best = correlation
                bestLag = offset
                found = true
            }
        }
        if !found || best < 0.2 { return 0 }
        return bestLag
    }
}
