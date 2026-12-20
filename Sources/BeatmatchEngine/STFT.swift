import Foundation

/// Real STFT with a periodic Hann window and center padding, matching librosa's defaults
/// (`center=True`, constant pad, `window="hann"` periodic).
struct STFT {
    let nFFT: Int
    let hop: Int
    let window: [Double]

    init(nFFT: Int, hop: Int) {
        self.nFFT = nFFT
        self.hop = hop
        var w = [Double](repeating: 0, count: nFFT)
        let denom = Double(nFFT)
        for i in 0..<nFFT {
            w[i] = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / denom)
        }
        window = w
    }

    var binCount: Int { nFFT / 2 + 1 }

    func frequencies(sampleRate: Double) -> [Double] {
        (0..<binCount).map { Double($0) * sampleRate / Double(nFFT) }
    }

    /// Magnitude and phase of each positive-frequency bin, frame-major.
    func analyze(_ x: [Double]) -> ComplexSpectrum {
        let padded = centerPad(x)
        let frames = frameCount(paddedCount: padded.count)
        let bins = binCount
        var real = [Double](repeating: 0, count: frames * bins)
        var imag = [Double](repeating: 0, count: frames * bins)
        var frameReal = [Double](repeating: 0, count: nFFT)
        var frameImag = [Double](repeating: 0, count: nFFT)
        for frame in 0..<frames {
            let start = frame * hop
            for i in 0..<nFFT {
                frameReal[i] = padded[start + i] * window[i]
                frameImag[i] = 0
            }
            let spec = FFTEngine.forward(real: frameReal, imag: frameImag)
            let base = frame * bins
            for k in 0..<bins {
                real[base + k] = spec.real[k]
                imag[base + k] = spec.imag[k]
            }
        }
        return ComplexSpectrum(frames: frames, bins: bins, real: real, imag: imag)
    }

    func frameCount(forInputLength length: Int) -> Int {
        frameCount(paddedCount: length + nFFT)
    }

    /// Analyze only the requested frame indices, bit-identical to indexing into analyze(x).
    func analyzeSelectedFrames(_ x: [Double], frames selectedFrames: [Int]) -> ComplexSpectrum {
        let padded = centerPad(x)
        let bins = binCount
        let count = selectedFrames.count
        var real = [Double](repeating: 0, count: count * bins)
        var imag = [Double](repeating: 0, count: count * bins)
        var frameReal = [Double](repeating: 0, count: nFFT)
        var frameImag = [Double](repeating: 0, count: nFFT)
        for (outIdx, frame) in selectedFrames.enumerated() {
            let start = frame * hop
            for i in 0..<nFFT {
                frameReal[i] = padded[start + i] * window[i]
                frameImag[i] = 0
            }
            let spec = FFTEngine.forward(real: frameReal, imag: frameImag)
            let base = outIdx * bins
            for k in 0..<bins {
                real[base + k] = spec.real[k]
                imag[base + k] = spec.imag[k]
            }
        }
        return ComplexSpectrum(frames: count, bins: bins, real: real, imag: imag)
    }

    func synthesize(_ spectrum: ComplexSpectrum, length: Int) -> [Double] {
        let frames = spectrum.frames
        let bins = spectrum.bins
        let paddedLength = max(nFFT, (frames - 1) * hop + nFFT)
        var y = [Double](repeating: 0, count: paddedLength)
        var weight = [Double](repeating: 0, count: paddedLength)
        var frameReal = [Double](repeating: 0, count: nFFT)
        var frameImag = [Double](repeating: 0, count: nFFT)
        for frame in 0..<frames {
            for i in 0..<nFFT {
                frameReal[i] = 0
                frameImag[i] = 0
            }
            let base = frame * bins
            let limit = min(bins, nFFT / 2 + 1)
            for k in 0..<limit {
                frameReal[k] = spectrum.real[base + k]
                frameImag[k] = spectrum.imag[base + k]
            }
            for k in 1..<(nFFT / 2) {
                frameReal[nFFT - k] = frameReal[k]
                frameImag[nFFT - k] = -frameImag[k]
            }
            let time = FFTEngine.inverse(real: frameReal, imag: frameImag)
            let start = frame * hop
            for i in 0..<nFFT where start + i < y.count {
                let w = window[i]
                y[start + i] += time.real[i] * w
                weight[start + i] += w * w
            }
        }
        for i in 0..<y.count where weight[i] > 1e-12 {
            y[i] /= weight[i]
        }
        let pad = nFFT / 2
        var out = [Double](repeating: 0, count: length)
        for i in 0..<length {
            let source = pad + i
            if source >= 0 && source < y.count { out[i] = y[source] }
        }
        return out
    }

    private func centerPad(_ x: [Double]) -> [Double] {
        let pad = nFFT / 2
        var padded = [Double](repeating: 0, count: x.count + 2 * pad)
        for i in 0..<x.count { padded[pad + i] = x[i] }
        return padded
    }

    private func frameCount(paddedCount: Int) -> Int {
        if paddedCount < nFFT { return 0 }
        return 1 + (paddedCount - nFFT) / hop
    }
}

struct ComplexSpectrum {
    var frames: Int
    var bins: Int
    var real: [Double]
    var imag: [Double]

    func magnitude(_ frame: Int, _ bin: Int) -> Double {
        let i = frame * bins + bin
        return (real[i] * real[i] + imag[i] * imag[i]).squareRoot()
    }

    func power(_ frame: Int, _ bin: Int) -> Double {
        let i = frame * bins + bin
        return real[i] * real[i] + imag[i] * imag[i]
    }

    mutating func scale(frame: Int, bin: Int, by gain: Double) {
        let i = frame * bins + bin
        real[i] *= gain
        imag[i] *= gain
    }
}

enum HPSS {
    /// Librosa `decompose.hpss` with the default kernel 31 and power 2.
    /// `margin` > 1 opens a residual gap (soft masks no longer sum to 1), which is how
    /// `loop_detect.py` calls `hpss(..., margin=2)`.
    static func separate(_ spectrum: ComplexSpectrum, margin: Double = 2, power: Double = 2, kernel: Int = 31) -> (harmonic: ComplexSpectrum, percussive: ComplexSpectrum) {
        let frames = spectrum.frames
        let bins = spectrum.bins
        var magnitude = [Double](repeating: 0, count: frames * bins)
        for i in 0..<magnitude.count {
            magnitude[i] = (spectrum.real[i] * spectrum.real[i] + spectrum.imag[i] * spectrum.imag[i]).squareRoot()
        }
        let harmMed = medianTime(magnitude, frames: frames, bins: bins, kernel: kernel)
        let percMed = medianFrequency(magnitude, frames: frames, bins: bins, kernel: kernel)
        var harm = spectrum
        var perc = spectrum
        for i in 0..<magnitude.count {
            let maskH = softmask(harmMed[i], percMed[i] * margin, power: power)
            let maskP = softmask(percMed[i], harmMed[i] * margin, power: power)
            harm.real[i] *= maskH
            harm.imag[i] *= maskH
            perc.real[i] *= maskP
            perc.imag[i] *= maskP
        }
        return (harm, perc)
    }

    static func softmask(_ primary: Double, _ reference: Double, power: Double) -> Double {
        let a = pow(max(primary, 0), power)
        let b = pow(max(reference, 0), power)
        let den = a + b
        if den < 1e-30 { return 0 }
        return a / den
    }

    private static func medianTime(_ magnitude: [Double], frames: Int, bins: Int, kernel: Int) -> [Double] {
        var out = [Double](repeating: 0, count: magnitude.count)
        var column = [Double](repeating: 0, count: frames)
        for bin in 0..<bins {
            for frame in 0..<frames { column[frame] = magnitude[frame * bins + bin] }
            let filtered = Math.medianFilter(column, kernel: kernel)
            for frame in 0..<frames { out[frame * bins + bin] = filtered[frame] }
        }
        return out
    }

    private static func medianFrequency(_ magnitude: [Double], frames: Int, bins: Int, kernel: Int) -> [Double] {
        var out = [Double](repeating: 0, count: magnitude.count)
        var row = [Double](repeating: 0, count: bins)
        for frame in 0..<frames {
            let base = frame * bins
            for bin in 0..<bins { row[bin] = magnitude[base + bin] }
            let filtered = Math.medianFilter(row, kernel: kernel)
            for bin in 0..<bins { out[base + bin] = filtered[bin] }
        }
        return out
    }
}
