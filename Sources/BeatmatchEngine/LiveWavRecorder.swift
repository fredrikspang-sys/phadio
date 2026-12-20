import Darwin
import Foundation

/// Lossless 24-bit PCM stereo WAV recorder running at the Master bus's native sample rate.
/// Audio thread pushes stereo Float32 blocks into a pre-allocated lock-free SPSC ring buffer
/// (zero locks, zero allocations on audio thread). A dedicated background queue drains the
/// ring buffer and streams 24-bit little-endian PCM directly to disk.
public final class LiveWavRecorder: @unchecked Sendable {
    private let capacity: Int = 131072 // power of 2 (~2.73 s at 48 kHz)
    private let mask: Int = 131071
    private let bufL: UnsafeMutablePointer<Float>
    private let bufR: UnsafeMutablePointer<Float>
    private var writePos: Int64 = 0
    private var readPos: Int64 = 0

    private let writerQueue = DispatchQueue(label: "com.beatmatch.live.wavrecorder", qos: .utility)
    private var writerTimer: DispatchSourceTimer?
    private var fileHandle: FileHandle?
    private var activeURL: URL?
    private var sampleRate: Double = 48000.0
    private var framesWritten: Int64 = 0
    private var recordingFlag: Int32 = 0 // 0 = stopped, 1 = recording
    private var writeErrorDescription: String? = nil

    private var drainChunkL = [Float](repeating: 0, count: 8192)
    private var drainChunkR = [Float](repeating: 0, count: 8192)
    private var pcmBytes = [UInt8](repeating: 0, count: 8192 * 6) // 2 ch * 3 bytes (24-bit)

    public init() {
        bufL = .allocate(capacity: 131072)
        bufR = .allocate(capacity: 131072)
        bufL.initialize(repeating: 0, count: 131072)
        bufR.initialize(repeating: 0, count: 131072)
    }

    deinit {
        _ = stop()
        bufL.deallocate()
        bufR.deallocate()
    }

    public var isRecording: Bool {
        OSMemoryBarrier()
        return recordingFlag != 0
    }

    public var currentURL: URL? { activeURL }
    public var lastWriteError: String? { writeErrorDescription }

    public var recordedSeconds: Double {
        let sr = max(sampleRate, 1.0)
        return Double(framesWritten) / sr
    }

    public static func defaultOutputURL() -> URL {
        let music = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Music")
        let dir = music.appendingPathComponent("Beatmatch-opptak", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = fmt.string(from: Date())
        return dir.appendingPathComponent("Beatmatch-Live-\(stamp).wav")
    }

    public func start(sampleRate: Double, to url: URL? = nil) throws -> URL {
        if isRecording {
            _ = stop()
        }
        let targetURL = url ?? Self.defaultOutputURL()
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: targetURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: targetURL)

        self.sampleRate = max(8000.0, sampleRate)
        self.framesWritten = 0
        self.writePos = 0
        self.readPos = 0
        self.activeURL = targetURL
        self.fileHandle = fh
        self.writeErrorDescription = nil

        // Write placeholder 44-byte 24-bit stereo PCM WAV header
        let header = Self.makeWavHeader(sampleRate: UInt32(self.sampleRate.rounded()), dataBytes: 0)
        try fh.write(contentsOf: header)

        OSMemoryBarrier()
        recordingFlag = 1
        OSMemoryBarrier()

        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            self?.drainToDisk()
        }
        writerTimer = timer
        timer.resume()

        return targetURL
    }

    /// Real-time audio-thread safe push (zero locks, zero allocations).
    @inline(__always)
    public func enqueue(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        if recordingFlag == 0 || frameCount <= 0 { return }
        OSMemoryBarrier()
        let w = writePos
        let r = readPos
        let used = Int(w &- r)
        let free = capacity - used
        let toWrite = min(frameCount, max(0, free))
        if toWrite == 0 { return }

        var idx = w
        for i in 0..<toWrite {
            let slot = Int(idx) & mask
            bufL[slot] = left[i]
            bufR[slot] = right[i]
            idx = idx &+ 1
        }
        OSMemoryBarrier()
        writePos = idx
    }

    /// Stops recording, drains any remaining frames, patches RIFF/data sizes, and returns the saved URL.
    @discardableResult
    public func stop() -> URL? {
        if recordingFlag == 0 && fileHandle == nil { return activeURL }
        recordingFlag = 0
        OSMemoryBarrier()

        writerTimer?.cancel()
        writerTimer = nil

        let savedURL = activeURL
        writerQueue.sync {
            self.drainToDisk()
            if let fh = self.fileHandle {
                let maxAlignedDataBytes: UInt64 = ((UInt64(UInt32.max) - 36) / 6) * 6
                let dataBytes = UInt32(min(maxAlignedDataBytes, UInt64(max(0, self.framesWritten)) * 6))
                let header = Self.makeWavHeader(sampleRate: UInt32(self.sampleRate.rounded()), dataBytes: dataBytes)
                do {
                    try fh.seek(toOffset: 0)
                    try fh.write(contentsOf: header)
                    try fh.synchronize()
                    try fh.close()
                } catch {
                    self.writeErrorDescription = error.localizedDescription
                    try? fh.close()
                }
                self.fileHandle = nil
            }
        }
        return savedURL
    }

    private func drainToDisk() {
        guard let fh = fileHandle else { return }
        while true {
            OSMemoryBarrier()
            let r = readPos
            let w = writePos
            let avail = Int(w &- r)
            if avail <= 0 { break }
            let n = min(avail, 8192)
            var idx = r
            for i in 0..<n {
                let slot = Int(idx) & mask
                drainChunkL[i] = bufL[slot]
                drainChunkR[i] = bufR[slot]
                idx = idx &+ 1
            }
            OSMemoryBarrier()
            readPos = idx

            // Pack 24-bit signed little-endian stereo PCM
            let maxInt24: Double = 8388607.0
            var byteOff = 0
            for i in 0..<n {
                let fL = drainChunkL[i].isFinite ? Double(drainChunkL[i]) : 0.0
                let fR = drainChunkR[i].isFinite ? Double(drainChunkR[i]) : 0.0
                let cL = Int32(max(-maxInt24, min(maxInt24, (fL * maxInt24).rounded())))
                let cR = Int32(max(-maxInt24, min(maxInt24, (fR * maxInt24).rounded())))
                pcmBytes[byteOff]     = UInt8(truncatingIfNeeded: cL)
                pcmBytes[byteOff + 1] = UInt8(truncatingIfNeeded: cL >> 8)
                pcmBytes[byteOff + 2] = UInt8(truncatingIfNeeded: cL >> 16)
                pcmBytes[byteOff + 3] = UInt8(truncatingIfNeeded: cR)
                pcmBytes[byteOff + 4] = UInt8(truncatingIfNeeded: cR >> 8)
                pcmBytes[byteOff + 5] = UInt8(truncatingIfNeeded: cR >> 16)
                byteOff += 6
            }
            let data = pcmBytes.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: byteOff) }
            do {
                try fh.write(contentsOf: data)
                framesWritten += Int64(n)
            } catch {
                writeErrorDescription = error.localizedDescription
                recordingFlag = 0
                OSMemoryBarrier()
                break
            }
        }
    }

    private static func makeWavHeader(sampleRate: UInt32, dataBytes: UInt32) -> Data {
        var d = Data(capacity: 44)
        func u16(_ v: UInt16) { var le = v.littleEndian; Swift.withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { var le = v.littleEndian; Swift.withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }

        let channels: UInt16 = 2
        let bitsPerSample: UInt16 = 24
        let blockAlign: UInt16 = channels * (bitsPerSample / 8) // 6
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let riffSize: UInt32 = 36 &+ dataBytes

        d.append(contentsOf: "RIFF".utf8)
        u32(riffSize)
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8)
        u32(16)              // PCM fmt chunk size
        u16(1)               // PCM format
        u16(channels)
        u32(sampleRate)
        u32(byteRate)
        u16(blockAlign)
        u16(bitsPerSample)
        d.append(contentsOf: "data".utf8)
        u32(dataBytes)
        return d
    }
}
