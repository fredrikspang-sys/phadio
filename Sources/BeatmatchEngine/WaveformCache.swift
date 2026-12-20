import Foundation

/// One waveform file per song, in `beatCache-safetodelete` next to the WAV.
/// The header remembers the WAV's size and modification time, so a replaced
/// file is drawn again. A folder that cannot be written is ignored.
public enum WaveformCache {
    public static let folderName = "beatCache-safetodelete"

    /// `MySong.wav` is cached as `<same folder>/beatCache-safetodelete/MySong.wav.wfp`.
    public static func directory(for file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(folderName, isDirectory: true)
    }

    public static func load(for file: URL, in directory: URL? = nil) -> WaveformPyramid? {
        guard let identity = identity(of: file) else { return nil }
        let url = cacheURL(for: file, in: directory)
        guard let data = try? Data(contentsOf: url), data.count > 20 else { return nil }
        guard data.prefix(4) == Data("WFC1".utf8) else { return nil }
        let size = data.int64LE(at: 4)
        let mtime = data.int64LE(at: 12)
        guard size == identity.size, mtime == identity.mtimeMillis else { return nil }
        return WaveformPyramid.decodeBinary(Data(data.dropFirst(20)))
    }

    public static func save(_ pyramid: WaveformPyramid, for file: URL, in directory: URL? = nil) {
        guard let identity = identity(of: file) else { return }
        let folder = directory ?? self.directory(for: file)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var data = Data("WFC1".utf8)
            data.appendLE(identity.size)
            data.appendLE(identity.mtimeMillis)
            data.append(pyramid.encodeBinary())
            try data.write(to: cacheURL(for: file, in: folder), options: .atomic)
        } catch {
            return
        }
    }

    private static func cacheURL(for file: URL, in directory: URL?) -> URL {
        let folder = directory ?? self.directory(for: file)
        return folder.appendingPathComponent(file.lastPathComponent + ".wfp")
    }

    private static func identity(of file: URL) -> (size: Int64, mtimeMillis: Int64)? {
        guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize,
              let modified = values.contentModificationDate else { return nil }
        let millis = Int64((modified.timeIntervalSince1970 * 1000).rounded())
        return (Int64(size), millis)
    }
}

private extension Data {
    mutating func appendLE(_ value: Int64) {
        var le = UInt64(bitPattern: value).littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    func int64LE(at offset: Int) -> Int64 {
        guard offset >= 0, offset + 8 <= count else { return .min }
        var bits: UInt64 = 0
        for shift in 0..<8 {
            bits |= UInt64(self[offset + shift]) << (shift * 8)
        }
        return Int64(bitPattern: bits)
    }
}
