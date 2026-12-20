import Foundation

public enum WAVError: Error, CustomStringConvertible, Sendable {
    case message(String)
    public var description: String {
        switch self {
        case .message(let text): return text
        }
    }
}

public enum WAV {
    public static func read(_ url: URL) throws -> SongAudio {
        let data = try Data(contentsOf: url)
        return try read(data, name: url.lastPathComponent)
    }

    public static func read(_ data: Data, name: String = "audio") throws -> SongAudio {
        var cursor = Cursor(data)
        let riff = try cursor.fourCC()
        guard riff == "RIFF" || riff == "RF64" else {
            throw WAVError.message("\(name) is not a WAV file.")
        }
        _ = try cursor.u32()
        let wave = try cursor.fourCC()
        guard wave == "WAVE" else {
            throw WAVError.message("\(name) is not a WAV file.")
        }
        var format: Format?
        var samples: Data?
        while cursor.remaining >= 8 {
            let id = try cursor.fourCC()
            let size = Int(try cursor.u32())
            let payload = cursor.index
            guard size >= 0, payload + size <= data.count else {
                throw WAVError.message("\(name) has a truncated \(id) chunk.")
            }
            if id == "fmt " {
                format = try parseFormat(data, at: payload, size: size, name: name)
            } else if id == "data" {
                samples = data.subdata(in: payload..<(payload + size))
            }
            cursor.index = payload + size + (size & 1)
        }
        guard let format else {
            throw WAVError.message("\(name) has no fmt chunk.")
        }
        guard let samples else {
            throw WAVError.message("\(name) has no data chunk.")
        }
        let frameBytes = format.channels * 2
        guard frameBytes > 0, samples.count % frameBytes == 0 else {
            throw WAVError.message("\(name) has a data chunk that is not a whole number of frames.")
        }
        let frames = samples.count / frameBytes
        var left = [Int16](repeating: 0, count: frames)
        var right = [Int16](repeating: 0, count: frames)
        samples.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            for i in 0..<frames {
                let offset = i * frameBytes
                left[i] = load16(base, offset)
                if format.channels == 1 {
                    right[i] = left[i]
                } else {
                    right[i] = load16(base, offset + 2)
                }
            }
        }
        return SongAudio(sampleRate: format.rate, left: left, right: right)
    }

    public static func write(_ url: URL, left: [Int16], right: [Int16], sampleRate: Double) throws {
        let writer = try WAVWriter(url: url, sampleRate: sampleRate)
        try writer.write(left: left, right: right)
        try writer.finish()
    }

    private struct Format {
        var channels: Int
        var rate: Double
    }

    private static func parseFormat(_ data: Data, at offset: Int, size: Int, name: String) throws -> Format {
        guard size >= 16 else {
            throw WAVError.message("\(name) has a truncated fmt chunk.")
        }
        let tag = Int(load16(data, offset))
        let channels = Int(load16(data, offset + 2))
        let rate = Double(load32(data, offset + 4))
        let bits = Int(load16(data, offset + 14))
        if channels != 1 && channels != 2 {
            throw WAVError.message("\(name) has \(channels) channels. Beatmatch mixes mono or stereo.")
        }
        if rate < 8000 || rate > 384000 {
            throw WAVError.message("\(name) has a sample rate Beatmatch cannot use (\(rate) Hz).")
        }
        if tag == 1 {
            guard bits == 16 else {
                throw WAVError.message(rejected(name, bits: bits))
            }
            return Format(channels: channels, rate: rate)
        }
        if tag == 0xFFFE {
            guard size >= 40 else {
                throw WAVError.message("\(name) has a truncated extensible fmt chunk.")
            }
            let validBits = Int(load16(data, offset + 18))
            guard bits == 16 || validBits == 16 else {
                throw WAVError.message(rejected(name, bits: bits))
            }
            let guid = offset + 24
            let pcm = guid + 0 < data.count && data[guid] == 0x01 && data[guid + 1] == 0x00
                && data[guid + 2] == 0x00 && data[guid + 3] == 0x00
            guard pcm else {
                throw WAVError.message("\(name) is not 16-bit PCM. Beatmatch does not convert float or compressed audio.")
            }
            return Format(channels: channels, rate: rate)
        }
        throw WAVError.message("\(name) is not 16-bit PCM. Beatmatch does not convert other WAV encodings.")
    }

    private static func rejected(_ name: String, bits: Int) -> String {
        "\(name) is \(bits)-bit. Beatmatch keeps 16-bit sources bit-exact and does not convert 24-bit or float WAV. Export 16-bit PCM at the song's own sample rate."
    }

    private static func load16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func load16(_ base: UnsafePointer<UInt8>, _ offset: Int) -> Int16 {
        let value = UInt16(base[offset]) | (UInt16(base[offset + 1]) << 8)
        return Int16(bitPattern: value)
    }

    private static func load32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private struct Cursor {
        var data: Data
        var index: Int = 0
        var remaining: Int { data.count - index }
        init(_ data: Data) { self.data = data }
        mutating func fourCC() throws -> String {
            guard remaining >= 4 else { throw WAVError.message("The WAV header is truncated.") }
            let bytes = [data[index], data[index + 1], data[index + 2], data[index + 3]]
            index += 4
            return String(bytes: bytes, encoding: .ascii) ?? "????"
        }
        mutating func u32() throws -> UInt32 {
            guard remaining >= 4 else { throw WAVError.message("The WAV header is truncated.") }
            let value = WAV.load32(data, index)
            index += 4
            return value
        }
    }
}

/// Streaming 16-bit stereo WAV. Call `finish` so the header sizes are real.
public final class WAVWriter {
    public let url: URL
    public let sampleRate: Double
    private let handle: FileHandle
    private var frames: UInt64 = 0
    private var closed = false

    public init(url: URL, sampleRate: Double) throws {
        self.url = url
        self.sampleRate = sampleRate
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw WAVError.message("Could not create \(url.lastPathComponent).")
        }
        self.handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: header(dataBytes: 0, sampleRate: sampleRate))
    }

    public func write(left: [Int16], right: [Int16]) throws {
        let n = min(left.count, right.count)
        guard n > 0 else { return }
        let limit = UInt64(UInt32.max) - 36
        if (frames + UInt64(n)) * 4 > limit {
            throw WAVError.message("This mix would pass the 4 GB WAV limit. Split the playlist.")
        }
        var data = Data(count: n * 4)
        data.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self).baseAddress!
            for i in 0..<n {
                store(left[i], bytes, i * 4)
                store(right[i], bytes, i * 4 + 2)
            }
        }
        try handle.write(contentsOf: data)
        frames += UInt64(n)
    }

    public func finish() throws {
        guard !closed else { return }
        closed = true
        let dataBytes = frames * 4
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header(dataBytes: dataBytes, sampleRate: sampleRate))
        try handle.close()
    }

    private func store(_ sample: Int16, _ bytes: UnsafeMutablePointer<UInt8>, _ offset: Int) {
        let bits = UInt16(bitPattern: sample)
        bytes[offset] = UInt8(bits & 0xFF)
        bytes[offset + 1] = UInt8(bits >> 8)
    }
}

/// Stereo IEEE-float WAV at the rate the samples already have. Training clips use this
/// so Create ML sees the original rate. The reader still accepts only 16-bit PCM.
public enum FloatWAV {
    public static func write(url: URL, sampleRate: Double, left: [Float], right: [Float]) throws {
        let n = min(left.count, right.count)
        var data = Data(count: n * 8)
        data.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self).baseAddress!
            for i in 0..<n {
                store(left[i], bytes, i * 8)
                store(right[i], bytes, i * 8 + 4)
            }
        }
        let body = header(dataBytes: UInt64(data.count), sampleRate: sampleRate) + data
        try body.write(to: url)
    }

    private static func store(_ sample: Float, _ bytes: UnsafeMutablePointer<UInt8>, _ offset: Int) {
        var bits = sample.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { raw in
            for i in 0..<4 { bytes[offset + i] = raw[i] }
        }
    }

    private static func header(dataBytes: UInt64, sampleRate: Double) -> Data {
        var data = Data()
        func ascii(_ text: String) { data.append(contentsOf: text.utf8) }
        func u16(_ value: UInt16) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        func u32(_ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        let rate = UInt32(sampleRate.rounded())
        ascii("RIFF")
        u32(UInt32(36) + UInt32(truncatingIfNeeded: dataBytes))
        ascii("WAVE")
        ascii("fmt ")
        u32(16)
        u16(3)
        u16(2)
        u32(rate)
        u32(rate * 8)
        u16(8)
        u16(32)
        ascii("data")
        u32(UInt32(dataBytes))
        return data
    }
}

private func header(dataBytes: UInt64, sampleRate: Double) -> Data {
    var data = Data()
    func ascii(_ text: String) { data.append(contentsOf: text.utf8) }
    func u16(_ value: UInt16) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
    func u32(_ value: UInt32) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
    let rate = UInt32(sampleRate.rounded())
    ascii("RIFF")
    u32(UInt32(36) + UInt32(truncatingIfNeeded: dataBytes))
    ascii("WAVE")
    ascii("fmt ")
    u32(16)
    u16(1)
    u16(2)
    u32(rate)
    u32(rate * 4)
    u16(4)
    u16(16)
    ascii("data")
    u32(UInt32(dataBytes))
    return data
}
