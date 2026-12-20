import Foundation

/// Unnormalized DFT: X[k] = Σ x[n] exp(-2πi kn / N). Inverse divides by N.
enum PortableFFT {
    static func forward(real: [Double], imag: [Double]) -> (real: [Double], imag: [Double]) {
        var re = real
        var im = imag
        transform(&re, &im, inverse: false)
        return (re, im)
    }

    static func inverse(real: [Double], imag: [Double]) -> (real: [Double], imag: [Double]) {
        var re = real
        var im = imag
        transform(&re, &im, inverse: true)
        let scale = 1.0 / Double(re.count)
        for i in 0..<re.count {
            re[i] *= scale
            im[i] *= scale
        }
        return (re, im)
    }

    private static func transform(_ re: inout [Double], _ im: inout [Double], inverse: Bool) {
        let n = re.count
        guard n > 1, n.nonzeroBitCount == 1, im.count == n else { return }
        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 {
                j ^= bit
                bit >>= 1
            }
            j ^= bit
            if i < j {
                re.swapAt(i, j)
                im.swapAt(i, j)
            }
        }
        var length = 2
        while length <= n {
            let half = length >> 1
            let theta = (inverse ? 2.0 : -2.0) * Double.pi / Double(length)
            let wLenRe = cos(theta)
            let wLenIm = sin(theta)
            var start = 0
            while start < n {
                var wRe = 1.0
                var wIm = 0.0
                for k in 0..<half {
                    let a = start + k
                    let b = a + half
                    let vRe = re[b] * wRe - im[b] * wIm
                    let vIm = re[b] * wIm + im[b] * wRe
                    let uRe = re[a]
                    let uIm = im[a]
                    re[a] = uRe + vRe
                    im[a] = uIm + vIm
                    re[b] = uRe - vRe
                    im[b] = uIm - vIm
                    let nextRe = wRe * wLenRe - wIm * wLenIm
                    wIm = wRe * wLenIm + wIm * wLenRe
                    wRe = nextRe
                }
                start += length
            }
            length <<= 1
        }
    }
}

enum FFTEngine {
    static func forward(real: [Double], imag: [Double]) -> (real: [Double], imag: [Double]) {
        #if canImport(Accelerate)
        if let accelerated = AccelerateDFT.forward(real: real, imag: imag) {
            return accelerated
        }
        #endif
        return PortableFFT.forward(real: real, imag: imag)
    }

    static func inverse(real: [Double], imag: [Double]) -> (real: [Double], imag: [Double]) {
        #if canImport(Accelerate)
        if let accelerated = AccelerateDFT.inverse(real: real, imag: imag) {
            return accelerated
        }
        #endif
        return PortableFFT.inverse(real: real, imag: imag)
    }

    static var backendName: String {
        #if canImport(Accelerate)
        return AccelerateDFT.backendName
        #else
        return "portable"
        #endif
    }
}

#if canImport(Accelerate)
import Accelerate

/// vDSP complex FFT, calibrated against PortableFFT on first use of each size.
/// FFTSetupD is immutable after creation, so the lock is held only to look up or
/// calibrate the setup; transforms execute concurrently on per-call buffers.
enum AccelerateDFT {
    private struct Config: @unchecked Sendable {
        let setup: FFTSetupD
        let log2n: vDSP_Length
        let forwardScale: Double
        let forwardConjugate: Bool
        let inverseScale: Double
        let inverseConjugate: Bool
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var configs: [Int: Config] = [:]
        var rejected: Set<Int> = []
        var usedAccelerated = false
        var usedFallback = false
    }

    private static let state = State()

    static var backendName: String {
        state.lock.lock()
        defer { state.lock.unlock() }
        if state.usedAccelerated && !state.usedFallback { return "vDSP" }
        if state.usedAccelerated && state.usedFallback { return "vDSP+portable" }
        return "portable"
    }

    static func forward(real: [Double], imag: [Double]) -> (real: [Double], imag: [Double])? {
        let n = real.count
        guard n == imag.count, n >= 16, n.nonzeroBitCount == 1 else { return nil }
        guard let cfg = config(for: n) else { return nil }
        var re = real
        var im = imag
        apply(cfg.setup, log2n: cfg.log2n, direction: FFTDirection(FFT_FORWARD), real: &re, imag: &im)
        let s = cfg.forwardScale
        let flip = cfg.forwardConjugate
        if s != 1 || flip {
            let iscale = flip ? -s : s
            for i in 0..<n {
                re[i] *= s
                im[i] *= iscale
            }
        }
        return (re, im)
    }

    static func inverse(real: [Double], imag: [Double]) -> (real: [Double], imag: [Double])? {
        let n = real.count
        guard n == imag.count, n >= 16, n.nonzeroBitCount == 1 else { return nil }
        guard let cfg = config(for: n) else { return nil }
        var re = real
        var im = imag
        apply(cfg.setup, log2n: cfg.log2n, direction: FFTDirection(FFT_INVERSE), real: &re, imag: &im)
        let s = cfg.inverseScale
        let flip = cfg.inverseConjugate
        if s != 1 || flip {
            let iscale = flip ? -s : s
            for i in 0..<n {
                re[i] *= s
                im[i] *= iscale
            }
        }
        return (re, im)
    }

    private static func config(for n: Int) -> Config? {
        state.lock.lock()
        defer { state.lock.unlock() }
        if let existing = state.configs[n] {
            state.usedAccelerated = true
            return existing
        }
        if state.rejected.contains(n) {
            state.usedFallback = true
            return nil
        }
        let log2n = vDSP_Length(n.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)),
              let calibrated = calibrate(n: n, log2n: log2n, setup: setup) else {
            state.rejected.insert(n)
            state.usedFallback = true
            return nil
        }
        state.configs[n] = calibrated
        state.usedAccelerated = true
        return calibrated
    }

    private static func apply(
        _ setup: FFTSetupD,
        log2n: vDSP_Length,
        direction: FFTDirection,
        real: inout [Double],
        imag: inout [Double]
    ) {
        real.withUnsafeMutableBufferPointer { re in
            imag.withUnsafeMutableBufferPointer { im in
                var split = DSPDoubleSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zipD(setup, &split, 1, log2n, direction)
            }
        }
    }

    private static func calibrate(n: Int, log2n: vDSP_Length, setup: FFTSetupD) -> Config? {
        var impulseR = [Double](repeating: 0, count: n)
        var impulseI = [Double](repeating: 0, count: n)
        impulseR[0] = 1
        apply(setup, log2n: log2n, direction: FFTDirection(FFT_FORWARD), real: &impulseR, imag: &impulseI)
        let meanReal = impulseR.reduce(0, +) / Double(n)
        if abs(meanReal) < 1e-12 { return nil }
        let fwdScale = 1 / meanReal
        var maxImag = 0.0
        var maxRealError = 0.0
        for i in 0..<n {
            maxImag = max(maxImag, abs(impulseI[i] * fwdScale))
            maxRealError = max(maxRealError, abs(impulseR[i] * fwdScale - 1))
        }
        if maxImag > 1e-6 || maxRealError > 1e-6 { return nil }

        var re = [Double](repeating: 0, count: n)
        var im = [Double](repeating: 0, count: n)
        re[1] = 1
        apply(setup, log2n: log2n, direction: FFTDirection(FFT_FORWARD), real: &re, imag: &im)
        let expectedImag = -sin(2 * Double.pi / Double(n))
        let got = im[1] * fwdScale
        let fwdConj = abs(got - expectedImag) > abs(got + expectedImag)
        if abs((fwdConj ? -got : got) - expectedImag) > 1e-5 { return nil }

        var probeR = [Double](repeating: 0, count: n)
        let probeI = [Double](repeating: 0, count: n)
        for i in 0..<n {
            probeR[i] = sin(2 * Double.pi * 3 * Double(i) / Double(n))
        }
        let portableFwd = PortableFFT.forward(real: probeR, imag: probeI)
        var testFwdR = probeR
        var testFwdI = probeI
        apply(setup, log2n: log2n, direction: FFTDirection(FFT_FORWARD), real: &testFwdR, imag: &testFwdI)
        var maxError = 0.0
        for i in 0..<n {
            let ir = testFwdR[i] * fwdScale
            let ii = testFwdI[i] * fwdScale * (fwdConj ? -1 : 1)
            maxError = max(maxError, abs(ir - portableFwd.real[i]), abs(ii - portableFwd.imag[i]))
        }
        if maxError > 1e-6 { return nil }

        var invImpR = [Double](repeating: 0, count: n)
        var invImpI = [Double](repeating: 0, count: n)
        invImpR[0] = 1
        apply(setup, log2n: log2n, direction: FFTDirection(FFT_INVERSE), real: &invImpR, imag: &invImpI)
        let invMeanReal = invImpR.reduce(0, +) / Double(n)
        if abs(invMeanReal) < 1e-12 { return nil }
        let invScale = (1.0 / Double(n)) / invMeanReal

        var invRe = [Double](repeating: 0, count: n)
        var invIm = [Double](repeating: 0, count: n)
        invRe[1] = 1
        apply(setup, log2n: log2n, direction: FFTDirection(FFT_INVERSE), real: &invRe, imag: &invIm)
        let expectedInvImag = sin(2 * Double.pi / Double(n)) / Double(n)
        let gotInv = invIm[1] * invScale
        let invConj = abs(gotInv - expectedInvImag) > abs(gotInv + expectedInvImag)
        if abs((invConj ? -gotInv : gotInv) - expectedInvImag) > 1e-5 { return nil }

        let portableInv = PortableFFT.inverse(real: portableFwd.real, imag: portableFwd.imag)
        var testInvR = portableFwd.real
        var testInvI = portableFwd.imag
        apply(setup, log2n: log2n, direction: FFTDirection(FFT_INVERSE), real: &testInvR, imag: &testInvI)
        var maxInvError = 0.0
        for i in 0..<n {
            let ir = testInvR[i] * invScale
            let ii = testInvI[i] * invScale * (invConj ? -1 : 1)
            maxInvError = max(maxInvError, abs(ir - portableInv.real[i]), abs(ii - portableInv.imag[i]))
        }
        if maxInvError > 1e-6 { return nil }

        return Config(
            setup: setup,
            log2n: log2n,
            forwardScale: fwdScale,
            forwardConjugate: fwdConj,
            inverseScale: invScale,
            inverseConjugate: invConj
        )
    }
}
#endif
