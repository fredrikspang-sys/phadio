import Accelerate
import Foundation

/// One mipmap level of 3-band frequency energy for RGB waveform rendering.
/// Each bucket stores 0...255 normalized relative energy for Low (<200 Hz),
/// Mid (200-2500 Hz), and High (>2500 Hz).
public struct RGBWaveformLevel: Sendable, Equatable {
    public var bucket: Int
    public var low: [UInt8]
    public var mid: [UInt8]
    public var high: [UInt8]

    public init(bucket: Int, low: [UInt8], mid: [UInt8], high: [UInt8]) {
        self.bucket = bucket
        self.low = low
        self.mid = mid
        self.high = high
    }

    public var count: Int { low.count }
}

/// Multi-resolution 3-band RGB waveform pyramid built in 64-bit Double at the file's
/// native sample rate using Apple Accelerate (vDSP_biquadD + vDSP_rmsqvD) and
/// parallel chunked execution via DispatchQueue.concurrentPerform.
public struct RGBWaveformPyramid: Sendable, Equatable {
    public static let buckets = [256, 1024, 4096, 16384]

    public var frameCount: Int
    public var sampleRate: Double
    public var levels: [RGBWaveformLevel]

    public init(frameCount: Int, sampleRate: Double, levels: [RGBWaveformLevel]) {
        self.frameCount = frameCount
        self.sampleRate = sampleRate
        self.levels = levels
    }

    public static func build(left: [Int16], right: [Int16], sampleRate: Double) -> RGBWaveformPyramid {
        let count = min(left.count, right.count)
        guard count > 0, sampleRate > 0 else {
            return RGBWaveformPyramid(frameCount: 0, sampleRate: sampleRate, levels: [])
        }

        // 1. Convert stereo Int16 to 64-bit Double mono using vDSP (native rate, zero resampling).
        var mono = [Double](repeating: 0, count: count)
        var rightD = [Double](repeating: 0, count: count)
        left.withUnsafeBufferPointer { lBuf in
            vDSP_vflt16D(lBuf.baseAddress!, 1, &mono, 1, vDSP_Length(count))
        }
        right.withUnsafeBufferPointer { rBuf in
            vDSP_vflt16D(rBuf.baseAddress!, 1, &rightD, 1, vDSP_Length(count))
        }
        vDSP_vaddD(mono, 1, rightD, 1, &mono, 1, vDSP_Length(count))
        var scale = 0.5 / 32768.0
        vDSP_vsmulD(mono, 1, &scale, &mono, 1, vDSP_Length(count))

        // 2. 64-bit vDSP_biquadD 2nd-order Butterworth Low (<200 Hz) and High (>2500 Hz),
        //    plus vectorized complementary Mid = mono - low - high.
        let lp = Butterworth.lowpass(fc: min(200.0, sampleRate * 0.45), sampleRate: sampleRate, q: 1.0 / 2.0.squareRoot())
        let hp = Butterworth.highpass(fc: min(2500.0, sampleRate * 0.45), sampleRate: sampleRate, q: 1.0 / 2.0.squareRoot())

        let low = applyBiquadD(lp, to: mono)
        let high = applyBiquadD(hp, to: mono)
        var mid = [Double](repeating: 0, count: count)
        vDSP_vsubD(low, 1, mono, 1, &mid, 1, vDSP_Length(count))
        vDSP_vsubD(high, 1, mid, 1, &mid, 1, vDSP_Length(count))

        // 3. Parallel per-bucket RMS via DispatchQueue.concurrentPerform + vDSP_rmsqvD.
        let baseBucket = buckets[0]
        let bins = (count + baseBucket - 1) / baseBucket
        var loU8 = [UInt8](repeating: 0, count: bins)
        var miU8 = [UInt8](repeating: 0, count: bins)
        var hiU8 = [UInt8](repeating: 0, count: bins)

        let chunkBins = 512
        let chunks = (bins + chunkBins - 1) / chunkBins
        loU8.withUnsafeMutableBufferPointer { loPtr in
            miU8.withUnsafeMutableBufferPointer { miPtr in
                hiU8.withUnsafeMutableBufferPointer { hiPtr in
                    low.withUnsafeBufferPointer { lSrc in
                        mid.withUnsafeBufferPointer { mSrc in
                            high.withUnsafeBufferPointer { hSrc in
                                let loBase = loPtr.baseAddress!
                                let miBase = miPtr.baseAddress!
                                let hiBase = hiPtr.baseAddress!
                                let lBase = lSrc.baseAddress!
                                let mBase = mSrc.baseAddress!
                                let hBase = hSrc.baseAddress!
                                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                                    let b0 = chunk * chunkBins
                                    let b1 = min(bins, b0 + chunkBins)
                                    for b in b0..<b1 {
                                        let s0 = b * baseBucket
                                        let n = vDSP_Length(min(baseBucket, count - s0))
                                        var rL = 0.0, rM = 0.0, rH = 0.0
                                        vDSP_rmsqvD(lBase + s0, 1, &rL, n)
                                        vDSP_rmsqvD(mBase + s0, 1, &rM, n)
                                        vDSP_rmsqvD(hBase + s0, 1, &rH, n)
                                        let wL = rL * 0.85
                                        let wM = rM * 1.35
                                        let wH = rH * 2.40
                                        let sum = wL + wM + wH
                                        if sum > 1e-9 {
                                            loBase[b] = UInt8(min(255, Int((wL / sum * 255.0).rounded())))
                                            miBase[b] = UInt8(min(255, Int((wM / sum * 255.0).rounded())))
                                            hiBase[b] = UInt8(min(255, Int((wH / sum * 255.0).rounded())))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        var levels = [RGBWaveformLevel(bucket: baseBucket, low: loU8, mid: miU8, high: hiU8)]
        for factorIdx in 1..<buckets.count {
            let prev = levels[factorIdx - 1]
            let targetBucket = buckets[factorIdx]
            let ratio = max(1, targetBucket / prev.bucket)
            let nextBins = (prev.count + ratio - 1) / ratio
            var nL = [UInt8](repeating: 0, count: nextBins)
            var nM = [UInt8](repeating: 0, count: nextBins)
            var nH = [UInt8](repeating: 0, count: nextBins)
            for b in 0..<nextBins {
                let s0 = b * ratio
                let s1 = min(prev.count, s0 + ratio)
                var sL = 0, sM = 0, sH = 0
                for j in s0..<s1 {
                    sL += Int(prev.low[j])
                    sM += Int(prev.mid[j])
                    sH += Int(prev.high[j])
                }
                let n = max(1, s1 - s0)
                nL[b] = UInt8(min(255, sL / n))
                nM[b] = UInt8(min(255, sM / n))
                nH[b] = UInt8(min(255, sH / n))
            }
            levels.append(RGBWaveformLevel(bucket: targetBucket, low: nL, mid: nM, high: nH))
        }

        return RGBWaveformPyramid(frameCount: count, sampleRate: sampleRate, levels: levels)
    }

    public func level(pixels: Int, spanFrames: Int) -> RGBWaveformLevel? {
        guard !levels.isEmpty else { return nil }
        let target = max(1, spanFrames / max(1, pixels))
        var chosen = levels[0]
        for lvl in levels where lvl.bucket <= target {
            chosen = lvl
        }
        return chosen
    }

    private static func applyBiquadD(_ bq: Biquad, to input: [Double]) -> [Double] {
        let count = input.count
        guard count > 0 else { return [] }
        var coeffs = [bq.b0, bq.b1, bq.b2, bq.a1, bq.a2]
        guard let setup = vDSP_biquad_CreateSetupD(&coeffs, 1) else {
            return bq.filtered(input)
        }
        defer { vDSP_biquad_DestroySetupD(setup) }
        var delay = [Double](repeating: 0, count: 4)
        var output = [Double](repeating: 0, count: count)
        vDSP_biquadD(setup, &delay, input, 1, &output, 1, vDSP_Length(count))
        return output
    }

    public func encodeBinary() -> Data {
        var data = Data("RGB1".utf8)
        appendLE(&data, Int64(frameCount))
        appendLE(&data, sampleRate.bitPattern)
        appendLE(&data, Int32(levels.count))
        for lvl in levels {
            appendLE(&data, Int32(lvl.bucket))
            appendLE(&data, Int32(lvl.count))
            data.append(contentsOf: lvl.low)
            data.append(contentsOf: lvl.mid)
            data.append(contentsOf: lvl.high)
        }
        return data
    }

    public static func decodeBinary(_ data: Data) -> RGBWaveformPyramid? {
        guard data.count >= 24, data.prefix(4) == Data("RGB1".utf8) else { return nil }
        var off = 4
        guard let fc = readInt64(data, &off),
              let srBits = readUInt64(data, &off),
              let lvlCount = readInt32(data, &off),
              fc >= 0, lvlCount >= 0, lvlCount <= 16 else { return nil }
        let sr = Double(bitPattern: srBits)
        var levels: [RGBWaveformLevel] = []
        levels.reserveCapacity(Int(lvlCount))
        for _ in 0..<lvlCount {
            guard let bucket = readInt32(data, &off),
                  let n = readInt32(data, &off),
                  bucket > 0, n >= 0,
                  off + Int(n) * 3 <= data.count else { return nil }
            let count = Int(n)
            let lo = Array(data[off..<(off + count)]); off += count
            let mi = Array(data[off..<(off + count)]); off += count
            let hi = Array(data[off..<(off + count)]); off += count
            levels.append(RGBWaveformLevel(bucket: Int(bucket), low: lo, mid: mi, high: hi))
        }
        return RGBWaveformPyramid(frameCount: Int(fc), sampleRate: sr, levels: levels)
    }

    private func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readInt64(_ data: Data, _ off: inout Int) -> Int64? {
        guard off + 8 <= data.count else { return nil }
        var bits: UInt64 = 0
        for s in 0..<8 { bits |= UInt64(data[off + s]) << (s * 8) }
        off += 8
        return Int64(bitPattern: bits)
    }

    private static func readUInt64(_ data: Data, _ off: inout Int) -> UInt64? {
        guard off + 8 <= data.count else { return nil }
        var bits: UInt64 = 0
        for s in 0..<8 { bits |= UInt64(data[off + s]) << (s * 8) }
        off += 8
        return bits
    }

    private static func readInt32(_ data: Data, _ off: inout Int) -> Int32? {
        guard off + 4 <= data.count else { return nil }
        var bits: UInt32 = 0
        for s in 0..<4 { bits |= UInt32(data[off + s]) << (s * 8) }
        off += 4
        return Int32(bitPattern: bits)
    }
}

/// Sidecar .rgb cache stored next to .wfp inside beatCache-safetodelete/.
/// Leaves existing .wfp files completely untouched.
public enum RGBWaveformCache {
    public static func load(for file: URL, in directory: URL? = nil) -> RGBWaveformPyramid? {
        guard let id = identity(of: file) else { return nil }
        let url = cacheURL(for: file, in: directory)
        guard let data = try? Data(contentsOf: url), data.count > 20 else { return nil }
        guard data.prefix(4) == Data("WFR1".utf8) else { return nil }
        let size = int64LE(data, at: 4)
        let mtime = int64LE(data, at: 12)
        guard size == id.size, mtime == id.mtimeMillis else { return nil }
        return RGBWaveformPyramid.decodeBinary(Data(data.dropFirst(20)))
    }

    public static func save(_ pyramid: RGBWaveformPyramid, for file: URL, in directory: URL? = nil) {
        guard let id = identity(of: file) else { return }
        let folder = directory ?? WaveformCache.directory(for: file)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var data = Data("WFR1".utf8)
            var s = UInt64(bitPattern: id.size).littleEndian
            var m = UInt64(bitPattern: id.mtimeMillis).littleEndian
            Swift.withUnsafeBytes(of: &s) { data.append(contentsOf: $0) }
            Swift.withUnsafeBytes(of: &m) { data.append(contentsOf: $0) }
            data.append(pyramid.encodeBinary())
            try data.write(to: cacheURL(for: file, in: folder), options: .atomic)
        } catch {
            return
        }
    }

    private static func cacheURL(for file: URL, in directory: URL?) -> URL {
        let folder = directory ?? WaveformCache.directory(for: file)
        return folder.appendingPathComponent(file.lastPathComponent + ".rgb")
    }

    private static func identity(of file: URL) -> (size: Int64, mtimeMillis: Int64)? {
        guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize,
              let modified = values.contentModificationDate else { return nil }
        return (Int64(size), Int64((modified.timeIntervalSince1970 * 1000).rounded()))
    }

    private static func int64LE(_ data: Data, at offset: Int) -> Int64 {
        guard offset >= 0, offset + 8 <= data.count else { return .min }
        var bits: UInt64 = 0
        for s in 0..<8 { bits |= UInt64(data[offset + s]) << (s * 8) }
        return Int64(bitPattern: bits)
    }
}

