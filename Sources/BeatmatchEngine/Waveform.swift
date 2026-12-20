import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

public struct WaveformLevel: Sendable, Equatable {
    public var bucket: Int
    public var minL: [Float]
    public var maxL: [Float]
    public var minR: [Float]
    public var maxR: [Float]
    public var rms: [Float]

    public init(bucket: Int, minL: [Float], maxL: [Float], minR: [Float], maxR: [Float], rms: [Float]) {
        self.bucket = bucket
        self.minL = minL
        self.maxL = maxL
        self.minR = minR
        self.maxR = maxR
        self.rms = rms
    }
}

/// Min, max and RMS at several bucket sizes. Drawn by the timeline; the buckets are computed once.
public struct WaveformPyramid: Sendable, Equatable {
    public var sampleRate: Double
    public var frames: Int
    public var levels: [WaveformLevel]

    public init(sampleRate: Double, frames: Int, levels: [WaveformLevel]) {
        self.sampleRate = sampleRate
        self.frames = frames
        self.levels = levels
    }

    public static func build(left: [Int16], right: [Int16], sampleRate: Double) -> WaveformPyramid {
        let frames = min(left.count, right.count)
        let buckets = [128, 512, 2048, 8192, 32768].filter { $0 < frames }
        let used = buckets.isEmpty ? [max(1, frames)] : buckets
        var levels = [reduceFinest(left: left, right: right, frames: frames, bucket: used[0])]
        for bucket in used.dropFirst() where bucket.isMultiple(of: levels[levels.count - 1].bucket) {
            levels.append(coarsen(levels[levels.count - 1], frames: frames, bucket: bucket))
        }
        return WaveformPyramid(sampleRate: sampleRate, frames: frames, levels: levels)
    }

    /// Little-endian pyramid. Magic `WFP1`, then rate, frame count, and each level's buckets.
    public func encodeBinary() -> Data {
        var data = Data("WFP1".utf8)
        data.appendLE(sampleRate.bitPattern)
        data.appendLE(Int64(frames))
        data.appendLE(Int32(levels.count))
        for level in levels {
            let bins = level.minL.count
            data.appendLE(Int32(level.bucket))
            data.appendLE(Int32(bins))
            data.appendFloats(level.minL)
            data.appendFloats(level.maxL)
            data.appendFloats(level.minR)
            data.appendFloats(level.maxR)
            data.appendFloats(level.rms)
        }
        return data
    }

    public static func decodeBinary(_ data: Data) -> WaveformPyramid? {
        var cursor = BinaryCursor(data)
        guard cursor.ascii(4) == "WFP1" else { return nil }
        guard let rateBits = cursor.u64(), let frames = cursor.i64(), let levelCount = cursor.i32() else { return nil }
        guard levelCount >= 0, levelCount <= 64, frames >= 0, frames <= 50_000_000 else { return nil }
        var levels: [WaveformLevel] = []
        levels.reserveCapacity(Int(levelCount))
        for _ in 0..<levelCount {
            guard let bucket = cursor.i32(), let bins = cursor.i32() else { return nil }
            guard bucket > 0, bins >= 0, bins <= 10_000_000 else { return nil }
            guard let minL = cursor.floats(Int(bins)),
                  let maxL = cursor.floats(Int(bins)),
                  let minR = cursor.floats(Int(bins)),
                  let maxR = cursor.floats(Int(bins)),
                  let rms = cursor.floats(Int(bins)) else { return nil }
            levels.append(WaveformLevel(
                bucket: Int(bucket),
                minL: minL,
                maxL: maxL,
                minR: minR,
                maxR: maxR,
                rms: rms
            ))
        }
        guard cursor.finished else { return nil }
        return WaveformPyramid(sampleRate: Double(bitPattern: rateBits), frames: Int(frames), levels: levels)
    }

    /// The finest level that still has about one bucket per pixel across `spanFrames`.
    public func level(pixels: Int, spanFrames: Int) -> WaveformLevel? {
        guard !levels.isEmpty else { return nil }
        let width = max(1, pixels)
        let span = max(1, spanFrames)
        let wanted = max(1, span / width)
        return levels.min { lhs, rhs in
            abs(lhs.bucket - wanted) < abs(rhs.bucket - wanted)
        }
    }

    /// One pass over the samples. The scratch pair is reused for every bin.
    private static func reduceFinest(left: [Int16], right: [Int16], frames: Int, bucket: Int) -> WaveformLevel {
        let bins = max(1, (frames + bucket - 1) / bucket)
        var minL = [Float](repeating: 0, count: bins)
        var maxL = [Float](repeating: 0, count: bins)
        var minR = [Float](repeating: 0, count: bins)
        var maxR = [Float](repeating: 0, count: bins)
        var rms = [Float](repeating: 0, count: bins)
        var leftF = [Float](repeating: 0, count: max(1, bucket))
        var rightF = [Float](repeating: 0, count: max(1, bucket))
        for bin in 0..<bins {
            let start = bin * bucket
            let n = sampleCount(bin: bin, bucket: bucket, frames: frames)
            guard n > 0 else { continue }
            convert(left, start: start, count: n, into: &leftF)
            convert(right, start: start, count: n, into: &rightF)
            let l = stats(leftF, count: n)
            let r = stats(rightF, count: n)
            minL[bin] = l.min
            maxL[bin] = l.max
            minR[bin] = r.min
            maxR[bin] = r.max
            rms[bin] = sqrt((l.meanSquare + r.meanSquare) * 0.5)
        }
        return WaveformLevel(bucket: bucket, minL: minL, maxL: maxL, minR: minR, maxR: maxR, rms: rms)
    }

    /// Each coarser bucket is an exact multiple of the level under it.
    /// RMS weights each child by how many samples it actually holds, so a short last bin stays exact.
    private static func coarsen(_ fine: WaveformLevel, frames: Int, bucket: Int) -> WaveformLevel {
        let bins = max(1, (frames + bucket - 1) / bucket)
        var minL = [Float](repeating: 0, count: bins)
        var maxL = [Float](repeating: 0, count: bins)
        var minR = [Float](repeating: 0, count: bins)
        var maxR = [Float](repeating: 0, count: bins)
        var rms = [Float](repeating: 0, count: bins)
        let fineBucket = fine.bucket
        for bin in 0..<bins {
            let start = bin * bucket
            let count = sampleCount(bin: bin, bucket: bucket, frames: frames)
            guard count > 0, fineBucket > 0 else { continue }
            let first = start / fineBucket
            let last = min(fine.minL.count, (start + count + fineBucket - 1) / fineBucket)
            guard first < last else { continue }
            var loL = Float.greatestFiniteMagnitude
            var hiL = -Float.greatestFiniteMagnitude
            var loR = Float.greatestFiniteMagnitude
            var hiR = -Float.greatestFiniteMagnitude
            var energy = Float(0)
            var covered = 0
            for child in first..<last {
                let n = sampleCount(bin: child, bucket: fineBucket, frames: frames)
                loL = min(loL, fine.minL[child])
                hiL = max(hiL, fine.maxL[child])
                loR = min(loR, fine.minR[child])
                hiR = max(hiR, fine.maxR[child])
                let value = fine.rms[child]
                energy += value * value * Float(n)
                covered += n
            }
            minL[bin] = loL
            maxL[bin] = hiL
            minR[bin] = loR
            maxR[bin] = hiR
            rms[bin] = covered > 0 ? sqrt(energy / Float(covered)) : 0
        }
        return WaveformLevel(bucket: bucket, minL: minL, maxL: maxL, minR: minR, maxR: maxR, rms: rms)
    }

    private static func sampleCount(bin: Int, bucket: Int, frames: Int) -> Int {
        let start = bin * bucket
        guard start < frames else { return 0 }
        return min(bucket, frames - start)
    }

    private static func convert(_ samples: [Int16], start: Int, count: Int, into scratch: inout [Float]) {
        #if canImport(Accelerate)
        samples.withUnsafeBufferPointer { src in
            scratch.withUnsafeMutableBufferPointer { dst in
                guard let base = src.baseAddress, let out = dst.baseAddress else { return }
                let n = vDSP_Length(count)
                vDSP_vflt16(base + start, 1, out, 1, n)
                var divisor: Float = 32768
                vDSP_vsdiv(out, 1, &divisor, out, 1, n)
            }
        }
        #else
        for index in 0..<count {
            scratch[index] = Float(samples[start + index]) / 32768
        }
        #endif
    }

    private static func stats(_ samples: [Float], count: Int) -> (min: Float, max: Float, meanSquare: Float) {
        guard count > 0 else { return (0, 0, 0) }
        #if canImport(Accelerate)
        var minimum: Float = 0
        var maximum: Float = 0
        var meanSquare: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let n = vDSP_Length(count)
            vDSP_minv(base, 1, &minimum, n)
            vDSP_maxv(base, 1, &maximum, n)
            vDSP_measqv(base, 1, &meanSquare, n)
        }
        return (minimum, maximum, meanSquare)
        #else
        var minimum = samples[0]
        var maximum = samples[0]
        var sum = Float(0)
        for index in 0..<count {
            let sample = samples[index]
            minimum = min(minimum, sample)
            maximum = max(maximum, sample)
            sum += sample * sample
        }
        return (minimum, maximum, sum / Float(count))
        #endif
    }
}

private struct BinaryCursor {
    var data: Data
    var index = 0

    init(_ data: Data) { self.data = data }

    var finished: Bool { index == data.count }

    mutating func ascii(_ count: Int) -> String? {
        guard let bytes = take(count) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    mutating func u64() -> UInt64? {
        guard let bytes = take(8) else { return nil }
        return bytes.enumerated().reduce(UInt64(0)) { sum, item in
            sum | (UInt64(item.element) << (item.offset * 8))
        }
    }

    mutating func i64() -> Int64? {
        guard let bits = u64() else { return nil }
        return Int64(bitPattern: bits)
    }

    mutating func i32() -> Int32? {
        guard let bytes = take(4) else { return nil }
        let bits = bytes.enumerated().reduce(UInt32(0)) { sum, item in
            sum | (UInt32(item.element) << (item.offset * 8))
        }
        return Int32(bitPattern: bits)
    }

    mutating func floats(_ count: Int) -> [Float]? {
        var values = [Float]()
        values.reserveCapacity(count)
        for _ in 0..<count {
            guard let bytes = take(4) else { return nil }
            let bits = bytes.enumerated().reduce(UInt32(0)) { sum, item in
                sum | (UInt32(item.element) << (item.offset * 8))
            }
            values.append(Float(bitPattern: bits))
        }
        return values
    }

    private mutating func take(_ count: Int) -> [UInt8]? {
        guard count >= 0, index + count <= data.count else { return nil }
        let slice = data[index..<(index + count)]
        index += count
        return Array(slice)
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Int64) {
        appendLE(UInt64(bitPattern: value))
    }

    mutating func appendLE(_ value: Int32) {
        var le = UInt32(bitPattern: value).littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendFloats(_ values: [Float]) {
        for value in values {
            var le = value.bitPattern.littleEndian
            Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
        }
    }
}
