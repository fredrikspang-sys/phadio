import Foundation

/// One beat-analysis cache file per song, in beatCache-safetodelete next to the WAV.
/// The header stores an algorithm fingerprint alongside the WAV's size and modification
/// time, so replacing the WAV or changing analysis parameters recomputes the analysis.
/// Write failures are ignored, matching WaveformCache.
public enum AnalysisCache {
    public static let folderName = WaveformCache.folderName

    /// Fingerprint of the analysis parameters and algorithm version.
    /// Change this string whenever beat-grid or feature-extraction output can change.
    public static let algorithmDescriptor = "v1|onset:nfft2048:hop128:topdb80|hpss:perbeat:ctx0.5:nfft2048:hop512:m2:p2:k31|measure:nfft8192:hop240:bands7"
    public static let algorithmFingerprint: UInt64 = fnv1a64(algorithmDescriptor)

    public static func directory(for file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(folderName, isDirectory: true)
    }

    public static func load(for file: URL, expectedSampleRate: Double? = nil, in directory: URL? = nil) -> SongAnalysis? {
        guard let identity = identity(of: file) else { return nil }
        let url = cacheURL(for: file, in: directory)
        guard let data = try? Data(contentsOf: url), data.count >= 28 else { return nil }
        let magic = data.prefix(4)
        let hasSoundScores: Bool
        if magic == Data("BMA1".utf8) {
            hasSoundScores = false
        } else if magic == Data("BMA2".utf8) {
            hasSoundScores = true
        } else {
            return nil
        }
        let fp = data.uint64LE(at: 4)
        let size = data.int64LE(at: 12)
        let mtime = data.int64LE(at: 20)
        guard fp == algorithmFingerprint, size == identity.size, mtime == identity.mtimeMillis else { return nil }
        guard let analysis = decodeBinary(data, startingAt: 28, hasSoundScores: hasSoundScores) else { return nil }
        if let expectedSampleRate, analysis.grid.sampleRate != expectedSampleRate { return nil }
        return analysis
    }

    public static func save(_ analysis: SongAnalysis, for file: URL, in directory: URL? = nil) {
        guard let identity = identity(of: file) else { return }
        let folder = directory ?? self.directory(for: file)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let hasSoundScores = !analysis.soundScores.isEmpty
            var data = Data((hasSoundScores ? "BMA2" : "BMA1").utf8)
            data.appendLE(algorithmFingerprint)
            data.appendLE(identity.size)
            data.appendLE(identity.mtimeMillis)
            encodeBinary(analysis, into: &data, includeSoundScores: hasSoundScores)
            try data.write(to: cacheURL(for: file, in: folder), options: .atomic)
        } catch {
            return
        }
    }

    private static func cacheURL(for file: URL, in directory: URL?) -> URL {
        let folder = directory ?? self.directory(for: file)
        return folder.appendingPathComponent(file.lastPathComponent + ".bma")
    }

    private static func identity(of file: URL) -> (size: Int64, mtimeMillis: Int64)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = attrs[.size] as? NSNumber,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        let millis = Int64((modified.timeIntervalSince1970 * 1000).rounded())
        return (size.int64Value, millis)
    }

    private static func fnv1a64(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    private static func encodeBinary(_ analysis: SongAnalysis, into data: inout Data, includeSoundScores: Bool) {
        let g = analysis.grid
        data.appendDoubleLE(g.sampleRate)
        data.appendDoubleLE(g.bpm)
        data.appendDoubleLE(g.period)
        data.appendDoubleLE(g.c0)
        data.appendLE(Int64(g.downbeatMod4))
        data.appendLE(Int64(g.phraseOffset))
        data.appendDoubleLE(g.residualMilliseconds)
        data.appendLE(Int64(g.indices.count))
        for idx in g.indices { data.appendLE(Int64(idx)) }
        data.appendLE(Int64(g.times.count))
        for t in g.times { data.appendDoubleLE(t) }
        data.appendLE(Int64(analysis.measurements.count))
        for m in analysis.measurements {
            data.appendLE(Int64(m.index))
            data.appendDoubleLE(m.harmonic200to1500)
            data.appendDoubleLE(m.percussive200to1500)
            data.appendDoubleLE(m.melodic300to4000)
            data.appendDoubleLE(m.harmonic1500to4000)
            data.appendDoubleLE(m.harmonic4000to12000)
            data.appendDoubleLE(m.percussive200to4000)
            data.appendDoubleLE(m.low20to150)
        }
        if includeSoundScores {
            let sorted = analysis.soundScores.sorted { $0.key < $1.key }
            data.appendLE(Int64(sorted.count))
            for (beat, score) in sorted {
                data.appendLE(Int64(beat))
                data.appendDoubleLE(score.vocal)
                data.appendDoubleLE(score.melodic)
            }
        }
    }

    private static func decodeBinary(_ data: Data, startingAt start: Int, hasSoundScores: Bool) -> SongAnalysis? {
        var pos = start
        func readDouble() -> Double? {
            guard pos + 8 <= data.count else { return nil }
            let bits = data.uint64LE(at: pos)
            pos += 8
            return Double(bitPattern: bits)
        }
        func readInt64() -> Int64? {
            guard pos + 8 <= data.count else { return nil }
            let val = data.int64LE(at: pos)
            pos += 8
            return val
        }
        guard let sampleRate = readDouble(),
              let bpm = readDouble(),
              let period = readDouble(),
              let c0 = readDouble(),
              let downbeatMod4 = readInt64(),
              let phraseOffset = readInt64(),
              let residualMilliseconds = readDouble(),
              let indicesCount64 = readInt64(),
              indicesCount64 >= 0, indicesCount64 <= 1_000_000 else { return nil }
        let indicesCount = Int(indicesCount64)
        var indices = [Int]()
        indices.reserveCapacity(indicesCount)
        for _ in 0..<indicesCount {
            guard let v = readInt64() else { return nil }
            indices.append(Int(v))
        }
        guard let timesCount64 = readInt64(),
              timesCount64 >= 0, timesCount64 <= 1_000_000 else { return nil }
        let timesCount = Int(timesCount64)
        var times = [Double]()
        times.reserveCapacity(timesCount)
        for _ in 0..<timesCount {
            guard let v = readDouble() else { return nil }
            times.append(v)
        }
        guard let measCount64 = readInt64(),
              measCount64 >= 0, measCount64 <= 1_000_000 else { return nil }
        let measCount = Int(measCount64)
        var measurements = [BeatMeasurement]()
        measurements.reserveCapacity(measCount)
        for _ in 0..<measCount {
            guard let idx = readInt64(),
                  let h200 = readDouble(),
                  let p200 = readDouble(),
                  let mel = readDouble(),
                  let h1500 = readDouble(),
                  let h4000 = readDouble(),
                  let p200_4000 = readDouble(),
                  let low = readDouble() else { return nil }
            measurements.append(BeatMeasurement(
                index: Int(idx),
                harmonic200to1500: h200,
                percussive200to1500: p200,
                melodic300to4000: mel,
                harmonic1500to4000: h1500,
                harmonic4000to12000: h4000,
                percussive200to4000: p200_4000,
                low20to150: low
            ))
        }
        var soundScores: [Int: BeatSoundScore] = [:]
        if hasSoundScores {
            guard let soundCount = readInt64(), soundCount >= 0, soundCount <= 1_000_000 else { return nil }
            soundScores.reserveCapacity(Int(soundCount))
            for _ in 0..<Int(soundCount) {
                guard let beat = readInt64(),
                      let vocal = readDouble(),
                      let melodic = readDouble() else { return nil }
                soundScores[Int(beat)] = BeatSoundScore(vocal: vocal, melodic: melodic)
            }
        }
        guard pos == data.count else { return nil }
        let grid = BeatGrid(
            sampleRate: sampleRate,
            bpm: bpm,
            period: period,
            c0: c0,
            indices: indices,
            times: times,
            downbeatMod4: Int(downbeatMod4),
            phraseOffset: Int(phraseOffset),
            residualMilliseconds: residualMilliseconds
        )
        return SongAnalysis(grid: grid, measurements: measurements, soundScores: soundScores)
    }
}

private extension Data {
    mutating func appendLE(_ value: Int64) {
        var le = UInt64(bitPattern: value).littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendDoubleLE(_ value: Double) {
        appendLE(value.bitPattern)
    }

    func uint64LE(at offset: Int) -> UInt64 {
        guard offset >= 0, offset + 8 <= count else { return 0 }
        var bits: UInt64 = 0
        for shift in 0..<8 {
            bits |= UInt64(self[offset + shift]) << (shift * 8)
        }
        return bits
    }

    func int64LE(at offset: Int) -> Int64 {
        Int64(bitPattern: uint64LE(at: offset))
    }
}
