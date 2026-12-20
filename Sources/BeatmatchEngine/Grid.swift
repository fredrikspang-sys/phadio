import Foundation

public struct BeatGrid: Sendable, Equatable {
    public var sampleRate: Double
    public var bpm: Double
    public var period: Double
    public var c0: Double
    public var indices: [Int]
    public var times: [Double]
    /// Beat index modulo 4 that carries the kick.
    public var downbeatMod4: Int
    /// Preferred 16-beat phrase residue in `0..<16`, congruent with `downbeatMod4`.
    public var phraseOffset: Int
    public var residualMilliseconds: Double

    public func time(_ beat: Int) -> Double {
        c0 + Double(beat) * period
    }

    public init(
        sampleRate: Double,
        bpm: Double,
        period: Double,
        c0: Double,
        indices: [Int],
        times: [Double],
        downbeatMod4: Int,
        phraseOffset: Int,
        residualMilliseconds: Double
    ) {
        self.sampleRate = sampleRate
        self.bpm = bpm
        self.period = period
        self.c0 = c0
        self.indices = indices
        self.times = times
        self.downbeatMod4 = downbeatMod4
        self.phraseOffset = phraseOffset
        self.residualMilliseconds = residualMilliseconds
    }
}

enum Onset {
    struct Envelopes {
        var full: [Double]
        var low: [Double]
        var fps: Double
    }

    /// Spectral-flux onset at native rate. Hop 128 keeps the frame rate near the
    /// prototype's 22050/64 grid (~345 Hz) without resampling the file to 22050.
    /// Decibels use librosa's 80 dB floor (`amplitude_to_db(..., top_db=80)`), so a
    /// transient has to enter the loud part of the window before it counts. Without
    /// that floor the flux locks onto the first sample that leaks into the FFT.
    static func envelopes(mono: [Double], sampleRate: Double) -> Envelopes {
        let hop = 128
        let nFFT = 2048
        let bins = nFFT / 2 + 1
        let stft = STFT(nFFT: nFFT, hop: hop)
        let frequencies = stft.frequencies(sampleRate: sampleRate)
        var lowBin = 0
        while lowBin < frequencies.count && frequencies[lowBin] < 150 { lowBin += 1 }
        lowBin = max(lowBin, 1)
        let pad = nFFT / 2
        let frames = mono.count <= 0 ? 0 : 1 + mono.count / hop
        var full = [Double](repeating: 0, count: frames)
        var low = [Double](repeating: 0, count: frames)
        let fps = sampleRate / Double(hop)
        if frames == 0 { return Envelopes(full: full, low: low, fps: fps) }

        func power(frame: Int) -> [Double] {
            var real = [Double](repeating: 0, count: nFFT)
            let imag = [Double](repeating: 0, count: nFFT)
            let origin = frame * hop - pad
            for i in 0..<nFFT {
                let sample = origin + i
                if sample >= 0 && sample < mono.count {
                    real[i] = mono[sample] * stft.window[i]
                }
            }
            let spec = FFTEngine.forward(real: real, imag: imag)
            var values = [Double](repeating: 0, count: bins)
            for k in 0..<bins {
                values[k] = spec.real[k] * spec.real[k] + spec.imag[k] * spec.imag[k]
            }
            return values
        }

        var maxFull = 1e-20
        var maxLow = 1e-20
        for frame in 0..<frames {
            let values = power(frame: frame)
            for k in 0..<bins {
                maxFull = max(maxFull, values[k])
                if k < lowBin { maxLow = max(maxLow, values[k]) }
            }
        }
        let floorFull = max(1e-10, maxFull * 1e-8)
        let floorLow = max(1e-10, maxLow * 1e-8)
        var previousFull = [Double](repeating: 10 * log10(floorFull), count: bins)
        var previousLow = [Double](repeating: 10 * log10(floorLow), count: lowBin)
        for frame in 0..<frames {
            let values = power(frame: frame)
            var fullFlux = 0.0
            var lowFlux = 0.0
            for k in 0..<bins {
                let db = 10 * log10(max(values[k], floorFull))
                let delta = db - previousFull[k]
                if delta > 0 { fullFlux += delta }
                previousFull[k] = db
                if k < lowBin {
                    let lowDB = 10 * log10(max(values[k], floorLow))
                    let lowDelta = lowDB - previousLow[k]
                    if lowDelta > 0 { lowFlux += lowDelta }
                    previousLow[k] = lowDB
                }
            }
            full[frame] = fullFlux / Double(bins)
            low[frame] = lowFlux / Double(lowBin)
        }
        // librosa `onset_strength(..., center=True)` delays the envelope by
        // n_fft / (2 * hop) frames so the peak sits on the transient instead of
        // on the frame that first sees it in the look-ahead half of the window.
        let shift = nFFT / (2 * hop)
        if shift > 0 && frames > shift {
            for i in stride(from: frames - 1, through: shift, by: -1) {
                full[i] = full[i - shift]
                low[i] = low[i - shift]
            }
            for i in 0..<shift {
                full[i] = 0
                low[i] = 0
            }
        }
        return Envelopes(full: full, low: low, fps: fps)
    }

    static func combined(_ envelopes: Envelopes) -> [Double] {
        let fullZ = zscore(envelopes.full)
        let lowZ = zscore(envelopes.low)
        var mixed = [Double](repeating: 0, count: fullZ.count)
        var floor = Double.greatestFiniteMagnitude
        for i in 0..<mixed.count {
            mixed[i] = fullZ[i] + 0.7 * lowZ[i]
            floor = min(floor, mixed[i])
        }
        if floor.isFinite {
            for i in 0..<mixed.count { mixed[i] -= floor }
        }
        return mixed
    }

    private static func zscore(_ x: [Double]) -> [Double] {
        guard !x.isEmpty else { return [] }
        let mu = Math.mean(x)
        var variance = 0.0
        for v in x {
            let d = v - mu
            variance += d * d
        }
        let sd = (variance / Double(x.count)).squareRoot()
        let scale = sd + 1e-9
        return x.map { ($0 - mu) / scale }
    }
}

enum BeatTracker {
    /// Autocorrelation tempo, then the same local grid search `grid.py` uses:
    /// ±1.5 BPM at 0.01 steps, phase steps of 2 ms, peak snap inside ±90 ms,
    /// and a robust line fit (5 passes, 40 ms inlier gate).
    public static func track(mono: [Double], sampleRate: Double) -> BeatGrid? {
        let env = Onset.envelopes(mono: mono, sampleRate: sampleRate)
        let combined = Onset.combined(env)
        guard combined.count > 16 else { return nil }
        let duration = Double(mono.count) / sampleRate
        let margin = min(1.0, max(0.15, duration * 0.05))
        let t0 = margin
        let t1 = max(t0 + 0.5, duration - margin)
        let candidates = tempoCandidates(combined, fps: env.fps)
        var best: (score: Double, bpm: Double, phase: Double)?
        for candidate in candidates {
            let fit = gridFit(
                combined,
                fps: env.fps,
                t0: t0,
                t1: t1,
                bpmLo: candidate - 1.5,
                bpmHi: candidate + 1.5
            )
            if let fit, best == nil || fit.score > best!.score {
                best = fit
            }
        }
        guard let best else { return nil }
        return refine(
            envelope: combined,
            low: env.low,
            full: env.full,
            fps: env.fps,
            sampleRate: sampleRate,
            t0: t0,
            t1: t1,
            bpm: best.bpm,
            phase: best.phase,
            mono: mono
        )
    }

    static func tempoCandidates(_ envelope: [Double], fps: Double) -> [Double] {
        let mean = Math.mean(envelope)
        let centered = envelope.map { $0 - mean }
        let ac = autocorrelate(centered)
        let minBPM = 55.0
        let maxBPM = 180.0
        let minLag = max(1, Int(fps * 60 / maxBPM))
        let maxLag = min(ac.count - 1, Int(fps * 60 / minBPM))
        guard maxLag > minLag else { return [120] }
        var peaks: [(lag: Int, value: Double)] = []
        for lag in minLag...maxLag {
            if ac[lag] >= ac[lag - 1] && ac[lag] >= ac[min(ac.count - 1, lag + 1)] {
                peaks.append((lag, ac[lag]))
            }
        }
        peaks.sort { $0.value > $1.value }
        var bpms: [Double] = []
        for peak in peaks.prefix(4) {
            let bpm = fps * 60 / Double(peak.lag)
            bpms.append(bpm)
            if bpm * 0.5 >= minBPM { bpms.append(bpm * 0.5) }
            if bpm * 2 <= maxBPM { bpms.append(bpm * 2) }
        }
        if bpms.isEmpty { bpms = [120] }
        var unique: [Double] = []
        for bpm in bpms {
            if unique.allSatisfy({ abs($0 - bpm) > 0.4 }) { unique.append(bpm) }
        }
        return unique
    }

    static func gridFit(
        _ envelope: [Double],
        fps: Double,
        t0: Double,
        t1: Double,
        bpmLo: Double,
        bpmHi: Double
    ) -> (score: Double, bpm: Double, phase: Double)? {
        var best: (score: Double, bpm: Double, phase: Double)?
        var bpm = bpmLo
        while bpm < bpmHi - 1e-9 {
            let period = 60.0 / bpm
            var phase = 0.0
            while phase < period - 1e-12 {
                let k0 = Int(ceil((t0 - phase) / period - 1e-9))
                let k1 = Int(floor((t1 - phase) / period + 1e-9))
                if k1 >= k0 {
                    var sum = 0.0
                    var count = 0
                    var k = k0
                    while k <= k1 {
                        let t = phase + Double(k) * period
                        let idx = Int((t * fps).rounded())
                        if idx >= 2 && idx < envelope.count - 2 {
                            var peak = envelope[idx - 2]
                            peak = max(peak, envelope[idx - 1])
                            peak = max(peak, envelope[idx])
                            peak = max(peak, envelope[idx + 1])
                            peak = max(peak, envelope[idx + 2])
                            sum += peak
                            count += 1
                        }
                        k += 1
                    }
                    if count > 4 {
                        // Mean onset, with a mild preference for the tempo that
                        // lands on more beats. A pure mean lets half-tempo win
                        // when downbeats are only slightly louder than the
                        // off-beats; count^0.25 flips that tie without
                        // promoting a tempo whose beats fall in the gaps.
                        let score = sum / pow(Double(count), 0.75)
                        if best == nil || score > best!.score {
                            best = (score, bpm, phase)
                        }
                    }
                }
                phase += 0.002
            }
            bpm += 0.01
        }
        return best
    }

    private static func refine(
        envelope: [Double],
        low: [Double],
        full: [Double],
        fps: Double,
        sampleRate: Double,
        t0: Double,
        t1: Double,
        bpm: Double,
        phase: Double,
        mono: [Double]
    ) -> BeatGrid? {
        let period = 60.0 / bpm
        let k0 = Int(ceil((t0 - phase) / period - 1e-9))
        let k1 = Int(floor((t1 - phase) / period + 1e-9))
        guard k1 > k0 else { return nil }
        let window = max(2, Int((0.09 * fps).rounded()))
        var ks: [Double] = []
        var tb: [Double] = []
        for k in k0...k1 {
            let predicted = phase + Double(k) * period
            let center = Int((predicted * fps).rounded())
            let lo = center - window
            let hi = center + window
            if lo < 0 || hi >= envelope.count { continue }
            var bestIndex = center
            var bestValue = -Double.greatestFiniteMagnitude
            for i in lo...hi where envelope[i] > bestValue {
                bestValue = envelope[i]
                bestIndex = i
            }
            let fractional = parabolic(envelope, index: bestIndex)
            ks.append(Double(k))
            tb.append(fractional / fps)
        }
        guard ks.count >= 8 else { return nil }
        let fit = robustLine(x: ks, y: tb, threshold: 0.04)
        let fittedPeriod = fit.slope
        guard fittedPeriod > 0.2 && fittedPeriod < 1.5 else { return nil }
        var indices: [Int] = []
        var times: [Double] = []
        for i in ks.indices where fit.inliers[i] {
            let k = Int(ks[i])
            let time = fit.intercept + fit.slope * ks[i]
            if time < -0.05 || time > Double(mono.count) / sampleRate + 0.05 { continue }
            indices.append(k)
            times.append(time)
        }
        guard indices.count >= 8 else { return nil }
        let downbeat = downbeatMod(indices: indices, times: times, low: low, full: full, fps: fps)
        let phrase = phraseOffset(
            indices: indices,
            times: times,
            downbeatMod: downbeat,
            mono: mono,
            sampleRate: sampleRate
        )
        return BeatGrid(
            sampleRate: sampleRate,
            bpm: 60 / fittedPeriod,
            period: fittedPeriod,
            c0: fit.intercept,
            indices: indices,
            times: times,
            downbeatMod4: downbeat,
            phraseOffset: phrase,
            residualMilliseconds: fit.residualMs
        )
    }

    private static func parabolic(_ x: [Double], index: Int) -> Double {
        if index <= 0 || index >= x.count - 1 { return Double(index) }
        let y0 = x[index - 1]
        let y1 = x[index]
        let y2 = x[index + 1]
        let denom = y0 - 2 * y1 + y2
        if abs(denom) < 1e-12 { return Double(index) }
        let delta = 0.5 * (y0 - y2) / denom
        return Double(index) + Math.clamp(delta, -1, 1)
    }

    struct LineFit {
        var slope: Double
        var intercept: Double
        var inliers: [Bool]
        var residualMs: Double
    }

    static func robustLine(x: [Double], y: [Double], threshold: Double) -> LineFit {
        var inliers = [Bool](repeating: true, count: x.count)
        var slope = 0.0
        var intercept = 0.0
        for _ in 0..<5 {
            var sx = 0.0, sy = 0.0, n = 0.0
            for i in x.indices where inliers[i] {
                sx += x[i]
                sy += y[i]
                n += 1
            }
            if n < 2 { break }
            let mx = sx / n
            let my = sy / n
            var num = 0.0
            var den = 0.0
            for i in x.indices where inliers[i] {
                let dx = x[i] - mx
                num += dx * (y[i] - my)
                den += dx * dx
            }
            slope = den > 1e-12 ? num / den : 0
            intercept = my - slope * mx
            for i in x.indices {
                let residual = y[i] - (intercept + slope * x[i])
                inliers[i] = abs(residual) < threshold
            }
        }
        var residuals: [Double] = []
        for i in x.indices where inliers[i] {
            residuals.append(y[i] - (intercept + slope * x[i]))
        }
        let sd: Double
        if residuals.count >= 2 {
            let mu = Math.mean(residuals)
            var v = 0.0
            for r in residuals { v += (r - mu) * (r - mu) }
            sd = (v / Double(residuals.count)).squareRoot()
        } else {
            sd = 0
        }
        return LineFit(slope: slope, intercept: intercept, inliers: inliers, residualMs: sd * 1000)
    }

    private static func downbeatMod(indices: [Int], times: [Double], low: [Double], full: [Double], fps: Double) -> Int {
        var lowSum = [Double](repeating: 0, count: 4)
        var fullSum = [Double](repeating: 0, count: 4)
        var count = [Int](repeating: 0, count: 4)
        for i in indices.indices {
            let center = Int((times[i] * fps).rounded())
            let residue = positiveMod(indices[i], 4)
            lowSum[residue] += localMax(low, center, radius: 3)
            fullSum[residue] += localMax(full, center, radius: 3)
            count[residue] += 1
        }
        var best = 0
        var bestScore = -Double.greatestFiniteMagnitude
        for residue in 0..<4 where count[residue] > 0 {
            let score = lowSum[residue] / Double(count[residue]) + 0.25 * fullSum[residue] / Double(count[residue])
            if score > bestScore {
                bestScore = score
                best = residue
            }
        }
        return best
    }

    private static func phraseOffset(
        indices: [Int],
        times: [Double],
        downbeatMod: Int,
        mono: [Double],
        sampleRate: Double
    ) -> Int {
        let nFFT = 2048
        let hop = 128
        let stft = STFT(nFFT: nFFT, hop: hop)
        let spec = stft.analyze(mono)
        let frequencies = stft.frequencies(sampleRate: sampleRate)
        var chroma = [[Double]](repeating: [Double](repeating: 0, count: 12), count: indices.count)
        for i in indices.indices {
            let t0 = times[i]
            let t1 = i + 1 < times.count ? times[i + 1] : t0 + (times[i] - (i > 0 ? times[i - 1] : t0 - 0.5))
            let f0 = max(0, Int(t0 * sampleRate / Double(hop)))
            let f1 = min(spec.frames, max(f0 + 1, Int(t1 * sampleRate / Double(hop))))
            var sum = [Double](repeating: 0, count: 12)
            var framesUsed = 0
            for frame in f0..<f1 {
                framesUsed += 1
                for bin in 1..<spec.bins {
                    let hz = frequencies[bin]
                    if hz < 80 || hz > 4000 { continue }
                    let midi = 69.0 + 12.0 * log2(hz / 440.0)
                    var pc = Int(midi.rounded()) % 12
                    if pc < 0 { pc += 12 }
                    sum[pc] += spec.magnitude(frame, bin)
                }
            }
            if framesUsed > 0 {
                for pc in 0..<12 { sum[pc] /= Double(framesUsed) }
            }
            chroma[i] = sum
        }
        var novelty = [Double](repeating: 0, count: indices.count)
        for i in indices.indices {
            let prev = meanChroma(chroma, i - 2, i)
            let next = meanChroma(chroma, i, i + 2)
            novelty[i] = 1 - cosine(prev, next)
        }
        let residues = (0..<4).map { downbeatMod % 4 + 4 * $0 }
        var best = residues[0]
        var bestScore = -Double.greatestFiniteMagnitude
        for residue in residues {
            var sum = 0.0
            var count = 0
            for i in indices.indices where positiveMod(indices[i], 16) == residue {
                sum += novelty[i]
                count += 1
            }
            let score = count > 0 ? sum / Double(count) : -1
            if score > bestScore {
                bestScore = score
                best = residue
            }
        }
        return best
    }

    private static func meanChroma(_ chroma: [[Double]], _ lo: Int, _ hi: Int) -> [Double] {
        var sum = [Double](repeating: 0, count: 12)
        var count = 0
        for i in lo..<hi where i >= 0 && i < chroma.count {
            for pc in 0..<12 { sum[pc] += chroma[i][pc] }
            count += 1
        }
        if count == 0 { return sum }
        return sum.map { $0 / Double(count) }
    }

    private static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        var dot = 0.0, na = 0.0, nb = 0.0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let den = (na * nb).squareRoot()
        if den < 1e-12 { return 1 }
        return dot / den
    }

    private static func localMax(_ x: [Double], _ center: Int, radius: Int) -> Double {
        var best = 0.0
        let lo = max(0, center - radius)
        let hi = min(x.count - 1, center + radius)
        if lo > hi || x.isEmpty { return 0 }
        best = x[lo]
        for i in lo...hi { best = max(best, x[i]) }
        return best
    }

    private static func positiveMod(_ value: Int, _ modulus: Int) -> Int {
        let m = value % modulus
        return m >= 0 ? m : m + modulus
    }

    private static func autocorrelate(_ x: [Double]) -> [Double] {
        var n = 1
        while n < x.count * 2 { n <<= 1 }
        var real = [Double](repeating: 0, count: n)
        let imag = [Double](repeating: 0, count: n)
        for i in 0..<x.count { real[i] = x[i] }
        let spec = FFTEngine.forward(real: real, imag: imag)
        var powerR = [Double](repeating: 0, count: n)
        let powerI = [Double](repeating: 0, count: n)
        for i in 0..<n {
            powerR[i] = spec.real[i] * spec.real[i] + spec.imag[i] * spec.imag[i]
        }
        let time = FFTEngine.inverse(real: powerR, imag: powerI)
        return Array(time.real.prefix(x.count))
    }
}
