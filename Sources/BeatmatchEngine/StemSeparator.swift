import Foundation
#if canImport(CoreML)
import CoreML
#endif
#if canImport(Accelerate)
import Accelerate
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif

/// Four musical stems produced by HTDemucs_CoreML.
/// Raw values match the model's output tensor channel order: [vocals, drums, bass, other].
public enum StemKind: Int, CaseIterable, Sendable, Hashable, Codable {
    case vocals = 0
    case drums  = 1
    case bass   = 2
    case other  = 3

    /// Display order in DJ UI: Trommer, Bass, Vokal, Annet.
    public static let displayOrder: [StemKind] = [.drums, .bass, .vocals, .other]

    public var name: String {
        switch self {
        case .vocals: return "vocals"
        case .drums:  return "drums"
        case .bass:   return "bass"
        case .other:  return "other"
        }
    }

    public var norwegianLabel: String {
        switch self {
        case .vocals: return "Vokal"
        case .drums:  return "Trommer"
        case .bass:   return "Bass"
        case .other:  return "Annet"
        }
    }

    public var englishLabel: String {
        switch self {
        case .vocals: return "Vocals"
        case .drums:  return "Drums"
        case .bass:   return "Bass"
        case .other:  return "Other"
        }
    }

    public func label(english: Bool) -> String {
        english ? englishLabel : norwegianLabel
    }
}

/// Per-stem mute/unmute mask (true = audible, false = muted).
public struct StemMask: Sendable, Equatable, Hashable, Codable {
    public var drums: Bool
    public var bass: Bool
    public var vocals: Bool
    public var other: Bool

    public static let allOn = StemMask(drums: true, bass: true, vocals: true, other: true)

    public init(drums: Bool = true, bass: Bool = true, vocals: Bool = true, other: Bool = true) {
        self.drums = drums
        self.bass = bass
        self.vocals = vocals
        self.other = other
    }

    public var isAllOn: Bool { drums && bass && vocals && other }
    public var anyMuted: Bool { !isAllOn }

    public subscript(_ kind: StemKind) -> Bool {
        get {
            switch kind {
            case .vocals: return vocals
            case .drums:  return drums
            case .bass:   return bass
            case .other:  return other
            }
        }
        set {
            switch kind {
            case .vocals: vocals = newValue
            case .drums:  drums = newValue
            case .bass:   bass = newValue
            case .other:  other = newValue
            }
        }
    }

    /// Solo one stem. If that stem is already the only audible stem, restores all four stems.
    public mutating func solo(_ kind: StemKind) {
        let alreadySolo = self[kind] && StemKind.allCases.allSatisfy { $0 == kind || !self[$0] }
        if alreadySolo {
            self = .allOn
        } else {
            drums = (kind == .drums)
            bass = (kind == .bass)
            vocals = (kind == .vocals)
            other = (kind == .other)
        }
    }

    /// Returns a compact Norwegian summary of muted stems, or nil if all stems are on.
    public func mutedSummaryNorwegian() -> String? {
        mutedSummary(english: false)
    }

    /// Returns a compact localized summary of muted stems, or nil if all stems are on.
    public func mutedSummary(english: Bool) -> String? {
        let muted = StemKind.displayOrder.filter { !self[$0] }.map { $0.label(english: english) }
        guard !muted.isEmpty else { return nil }
        return (english ? "Muted: " : "Dempet: ") + muted.joined(separator: ", ")
    }
}

/// Stereo Float32 planar audio buffer (left, right).
public struct StereoAudioBuffer: Sendable {
    public let sampleRate: Double
    public var left: [Float]
    public var right: [Float]

    public var frameCount: Int { left.count }
    public var duration: Double { Double(frameCount) / sampleRate }

    public init(sampleRate: Double, left: [Float], right: [Float]) {
        precondition(left.count == right.count, "Stereo channels must have equal length")
        self.sampleRate = sampleRate
        self.left = left
        self.right = right
    }
}

/// Separated 4-stem result at a specific sample rate.
public struct StemSeparationResult: Sendable {
    public let sampleRate: Double
    public let frameCount: Int
    public let stems: [StemKind: StereoAudioBuffer]

    public init(sampleRate: Double, frameCount: Int, stems: [StemKind: StereoAudioBuffer]) {
        self.sampleRate = sampleRate
        self.frameCount = frameCount
        self.stems = stems
    }

    public subscript(_ kind: StemKind) -> StereoAudioBuffer {
        stems[kind]!
    }

    /// Mixes enabled stems in 64-bit Double precision for a given frame.
    public func sumDouble(mask: StemMask, frame: Int) -> (left: Double, right: Double) {
        guard frame >= 0 && frame < frameCount else { return (0, 0) }
        var l = 0.0
        var r = 0.0
        if mask.vocals, let b = stems[.vocals] { l += Double(b.left[frame]); r += Double(b.right[frame]) }
        if mask.drums,  let b = stems[.drums]  { l += Double(b.left[frame]); r += Double(b.right[frame]) }
        if mask.bass,   let b = stems[.bass]   { l += Double(b.left[frame]); r += Double(b.right[frame]) }
        if mask.other,  let b = stems[.other]  { l += Double(b.left[frame]); r += Double(b.right[frame]) }
        return (l, r)
    }

    /// Builds a SongAudio where samples inside [zoneStart, zoneEnd) apply 64-bit subtractive
    /// raised-cosine masking for each muted stem: out = orig - sum(stem_k * muteDepth_k(t)).
    /// Unmuted stems stay 100% bit-exact original audio, and samples outside [zoneStart, zoneEnd)
    /// are copied untouched.
    public func applyingMask(
        _ mask: StemMask,
        to base: SongAudio,
        zoneStart: Int,
        zoneEnd: Int,
        fadeFrames: Int = 2400,
        fades: StemFadeSettings? = nil,
        beatDurationSeconds: Double = 0.5
    ) -> SongAudio {
        guard mask.anyMuted, frameCount == base.frameCount, abs(sampleRate - base.sampleRate) < 1.0 else {
            return base
        }
        let n = base.frameCount
        let z0 = max(0, min(n, zoneStart))
        let z1 = max(z0, min(n, zoneEnd))
        let zoneLen = z1 - z0
        guard zoneLen > 0 else { return base }

        let defaultFade = max(1, fadeFrames)
        let beatSec = max(0.05, beatDurationSeconds)

        var mutedEntries: [(buf: StereoAudioBuffer, fadeOut: Int, fadeIn: Int)] = []
        mutedEntries.reserveCapacity(4)
        for kind in StemKind.allCases where !mask[kind] {
            guard let buf = stems[kind] else { continue }
            let stemFade = fades?[kind] ?? .defaultFast
            let rawOut = stemFade.fadeOutBeats > 1e-6
                ? max(1, Math.iround(stemFade.fadeOutBeats * beatSec * sampleRate))
                : defaultFade
            let rawIn = stemFade.fadeInBeats > 1e-6
                ? max(1, Math.iround(stemFade.fadeInBeats * beatSec * sampleRate))
                : defaultFade

            let hasEntryFade = (z0 > 0) || (stemFade.fadeOutBeats > 1e-6)
            let hasExitFade = z1 < n

            var effOut = hasEntryFade ? rawOut : 0
            var effIn = hasExitFade ? rawIn : 0
            if effOut + effIn > zoneLen {
                if effOut > 0 && effIn > 0 {
                    if zoneLen == 1 {
                        effOut = 1
                        effIn = 0
                    } else {
                        let scale = Double(zoneLen) / Double(effOut + effIn)
                        effOut = max(1, min(zoneLen - 1, Int((Double(effOut) * scale).rounded(.down))))
                        effIn = max(1, zoneLen - effOut)
                    }
                } else if effOut > zoneLen {
                    effOut = zoneLen
                } else if effIn > zoneLen {
                    effIn = zoneLen
                }
            }
            mutedEntries.append((buf: buf, fadeOut: effOut, fadeIn: effIn))
        }

        guard !mutedEntries.isEmpty else { return base }

        var outL = base.left
        var outR = base.right

        for i in z0..<z1 {
            let fromStart = i - z0
            let toEnd = (z1 - 1) - i
            var mixedL = Double(base.left[i]) / 32768.0
            var mixedR = Double(base.right[i]) / 32768.0

            for entry in mutedEntries {
                let muteDepth: Double
                if entry.fadeOut > 0 && fromStart < entry.fadeOut {
                    let t = Double(fromStart) / Double(entry.fadeOut)
                    muteDepth = 0.5 - 0.5 * cos(Double.pi * t)
                } else if entry.fadeIn > 0 && toEnd < entry.fadeIn {
                    let t = Double(toEnd) / Double(entry.fadeIn)
                    muteDepth = 0.5 - 0.5 * cos(Double.pi * t)
                } else {
                    muteDepth = 1.0
                }
                mixedL -= Double(entry.buf.left[i]) * muteDepth
                mixedR -= Double(entry.buf.right[i]) * muteDepth
            }

            let clampedL = max(-1.0, min(1.0, mixedL))
            let clampedR = max(-1.0, min(1.0, mixedR))
            outL[i] = Int16(max(-32768.0, min(32767.0, (clampedL * 32768.0).rounded())))
            outR[i] = Int16(max(-32768.0, min(32767.0, (clampedR * 32768.0).rounded())))
        }
        return SongAudio(sampleRate: base.sampleRate, left: outL, right: outR)
    }
}

public enum StemSeparatorError: Error, LocalizedError, Sendable {
    case modelNotFound(String)
    case audioLoadFailed(String)
    case resampleFailed(String)
    case inferenceFailed(String)
    case cacheCorrupt(String)
    case unsupportedPlatform

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let p):   return "Fant ikke CoreML stem-modellen på \(p)"
        case .audioLoadFailed(let m): return "Kunne ikke lese lydfil: \(m)"
        case .resampleFailed(let m):  return "Kunne ikke resample lyd: \(m)"
        case .inferenceFailed(let m): return "CoreML stem-separering feilet: \(m)"
        case .cacheCorrupt(let m):    return "Skadet stem-cache: \(m)"
        case .unsupportedPlatform:    return "CoreML stem-separering krever macOS."
        }
    }
}

#if canImport(CoreML) && canImport(AVFoundation) && canImport(Accelerate)
/// Native macOS CoreML 4-stem separator (HTDemucs, FP32, 10 s segments @ 44.1 kHz).
/// Zero Python or external runtime dependencies; uses CoreML + Accelerate/vDSP + CoreAudio mastering SRC.
public final class StemSeparator: @unchecked Sendable {
    public static let modelSampleRate: Double = 44_100.0
    public static let segmentSamples: Int = 441_000        // 10.0 s @ 44.1 kHz
    public static let defaultOverlapSamples: Int = 44_100  // 1.0 s raised-cosine OLA

    public static var defaultModelURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let primary = appSupport
            .appendingPathComponent("Phadio", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("HTDemucs_CoreML.mlmodelc", isDirectory: true)
        if FileManager.default.fileExists(atPath: primary.path) {
            return primary
        }
        let legacy = appSupport
            .appendingPathComponent("Beatmatch", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("HTDemucs_CoreML.mlmodelc", isDirectory: true)
        if FileManager.default.fileExists(atPath: legacy.path) {
            return legacy
        }
        return primary
    }

    public static var isModelAvailable: Bool {
        FileManager.default.fileExists(atPath: defaultModelURL.path)
    }

    public static func defaultCacheDirectory(for sourceURL: URL) -> URL {
        AnalysisCache.directory(for: sourceURL)
    }

    private struct MemoryCacheKey: Hashable, Sendable {
        let cachePath: String
        let sourceSize: UInt64
        let sourceMtimeMs: Int64
    }

    private struct MemoryCacheEntry {
        let key: MemoryCacheKey
        let result: StemSeparationResult
    }

    private struct ExistenceCacheEntry {
        let sourceSize: UInt64
        let sourceMtimeMs: Int64
        let valid: Bool
    }

    private static let memoryCacheLock = NSLock()
    private static var memoryCache: [MemoryCacheEntry] = [] // MRU at end, LRU at index 0
    private static var existenceCache: [String: ExistenceCacheEntry] = [:]
    public static let maxMemoryCacheEntries = 6

    public static var memoryCacheCount: Int {
        memoryCacheLock.lock()
        defer { memoryCacheLock.unlock() }
        return memoryCache.count
    }

    /// Clear in-memory cached stem buffers and existence checks (does not touch files on disk).
    public static func clearMemoryCache() {
        memoryCacheLock.lock()
        memoryCache.removeAll()
        existenceCache.removeAll()
        memoryCacheLock.unlock()
    }

    private static func makeMemoryCacheKey(cacheURL: URL, sourceFingerprint fp: (size: UInt64, mtime: Double)) -> MemoryCacheKey {
        let mtimeMs = Int64((fp.mtime * 1000.0).rounded())
        return MemoryCacheKey(cachePath: cacheURL.path, sourceSize: fp.size, sourceMtimeMs: mtimeMs)
    }

    private static func storeInMemoryCache(key: MemoryCacheKey, result: StemSeparationResult) {
        memoryCacheLock.lock()
        defer { memoryCacheLock.unlock() }
        if let idx = memoryCache.firstIndex(where: { $0.key.cachePath == key.cachePath }) {
            memoryCache.remove(at: idx)
        }
        memoryCache.append(MemoryCacheEntry(key: key, result: result))
        while memoryCache.count > maxMemoryCacheEntries {
            memoryCache.removeFirst()
        }
        existenceCache[key.cachePath] = ExistenceCacheEntry(
            sourceSize: key.sourceSize,
            sourceMtimeMs: key.sourceMtimeMs,
            valid: true
        )
    }

    public static func hasCachedStems(for sourceURL: URL, in directory: URL? = nil) -> Bool {
        let dir = directory ?? defaultCacheDirectory(for: sourceURL)
        let url = cacheFileURL(for: sourceURL, in: dir)
        let fp = sourceFingerprint(sourceURL)
        let key = makeMemoryCacheKey(cacheURL: url, sourceFingerprint: fp)

        memoryCacheLock.lock()
        if memoryCache.contains(where: { $0.key == key }) {
            memoryCacheLock.unlock()
            return true
        }
        if let cached = existenceCache[key.cachePath],
           cached.sourceSize == key.sourceSize,
           cached.sourceMtimeMs == key.sourceMtimeMs {
            memoryCacheLock.unlock()
            return cached.valid
        }
        memoryCacheLock.unlock()

        let valid = FileManager.default.fileExists(atPath: url.path)
            && validateCacheHeader(at: url, expectedSource: sourceURL)

        memoryCacheLock.lock()
        existenceCache[key.cachePath] = ExistenceCacheEntry(
            sourceSize: key.sourceSize,
            sourceMtimeMs: key.sourceMtimeMs,
            valid: valid
        )
        memoryCacheLock.unlock()
        return valid
    }

    public static func loadCached(for sourceURL: URL, in directory: URL? = nil) -> StemSeparationResult? {
        let dir = directory ?? defaultCacheDirectory(for: sourceURL)
        let url = cacheFileURL(for: sourceURL, in: dir)
        return try? loadCache(from: url, expectedSource: sourceURL)
    }

    private static let sharedLock = NSLock()
    private static var _shared: StemSeparator?

    /// Shared lazily-loaded separator so the compiled CoreML model is only loaded once per process.
    public static func shared() throws -> StemSeparator {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        if let existing = _shared {
            return existing
        }
        let created = try StemSeparator()
        _shared = created
        return created
    }

    public let modelURL: URL
    public let computeUnits: MLComputeUnits
    public let overlapSamples: Int

    private let model: MLModel
    private let inferenceLock = NSLock()
    private let fadeInWindow: [Float]
    private let fadeOutWindow: [Float]

    /// Load a compiled .mlmodelc (or compile a .mlpackage automatically if passed).
    public init(
        modelURL: URL = StemSeparator.defaultModelURL,
        computeUnits: MLComputeUnits = .all,
        overlapSamples: Int = StemSeparator.defaultOverlapSamples
    ) throws {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw StemSeparatorError.modelNotFound(modelURL.path)
        }
        let loadURL: URL
        if modelURL.pathExtension == "mlpackage" {
            loadURL = try MLModel.compileModel(at: modelURL)
        } else {
            loadURL = modelURL
        }

        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        self.model = try MLModel(contentsOf: loadURL, configuration: config)
        self.modelURL = loadURL
        self.computeUnits = computeUnits
        self.overlapSamples = max(0, min(overlapSamples, Self.segmentSamples / 2))

        var fi = [Float](repeating: 0, count: self.overlapSamples)
        var fo = [Float](repeating: 0, count: self.overlapSamples)
        if self.overlapSamples > 0 {
            let denom = Double(self.overlapSamples)
            for i in 0..<self.overlapSamples {
                let t = (Double(i) + 0.5) / denom
                let w = Float(0.5 - 0.5 * cos(Double.pi * t))
                fi[i] = w
                fo[i] = 1.0 - w
            }
        }
        self.fadeInWindow = fi
        self.fadeOutWindow = fo
    }

    // MARK: - Public API

    /// Separate an audio file (or optional time slice) into 4 stems at the file's native sample rate.
    /// Defaults to caching in trackFolder/beatCache-safetodelete/name.stems for full-file runs.
    public func separateFile(
        at fileURL: URL,
        startSeconds: Double = 0,
        maxDurationSeconds: Double? = nil,
        cacheDirectory: URL? = nil,
        useDefaultCache: Bool = true,
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws -> StemSeparationResult {
        let isFullFile = (startSeconds == 0 && maxDurationSeconds == nil)
        let resolvedCacheDir = cacheDirectory ?? (useDefaultCache ? Self.defaultCacheDirectory(for: fileURL) : nil)
        if isFullFile, let cacheDir = resolvedCacheDir {
            let cacheURL = Self.cacheFileURL(for: fileURL, in: cacheDir)
            if let cached = try? Self.loadCache(from: cacheURL, expectedSource: fileURL) {
                progress?(1.0)
                return cached
            }
        }

        let nativeMix = try Self.loadStereoFloat32(
            from: fileURL,
            startSeconds: startSeconds,
            maxDurationSeconds: maxDurationSeconds
        )
        let result = try separateBuffer(nativeMix, progress: progress)

        if isFullFile, let cacheDir = resolvedCacheDir {
            let cacheURL = Self.cacheFileURL(for: fileURL, in: cacheDir)
            try? Self.saveCache(result, to: cacheURL, source: fileURL)
        }
        return result
    }

    /// Separate a stereo Float32 buffer into 4 stems, returning stems at input.sampleRate.
    public func separateBuffer(
        _ input: StereoAudioBuffer,
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws -> StemSeparationResult {
        guard input.frameCount > 0 else {
            throw StemSeparatorError.audioLoadFailed("Tom lydbuffer")
        }

        let needsResample = abs(input.sampleRate - Self.modelSampleRate) > 0.5
        let mix44: StereoAudioBuffer
        if needsResample {
            mix44 = try Self.resampleStereo(input, toSampleRate: Self.modelSampleRate)
        } else {
            mix44 = input
        }

        let stems44 = try runChunkedInference(mix44: mix44, progress: progress)

        if !needsResample {
            return StemSeparationResult(
                sampleRate: input.sampleRate,
                frameCount: input.frameCount,
                stems: stems44
            )
        }

        var nativeStems: [StemKind: StereoAudioBuffer] = [:]
        nativeStems.reserveCapacity(StemKind.allCases.count)
        for kind in StemKind.allCases {
            let s44 = stems44[kind]!
            let resampled = try Self.resampleStereo(
                s44,
                toSampleRate: input.sampleRate,
                targetFrameCount: input.frameCount
            )
            nativeStems[kind] = resampled
        }
        return StemSeparationResult(
            sampleRate: input.sampleRate,
            frameCount: input.frameCount,
            stems: nativeStems
        )
    }

    // MARK: - Chunked Inference

    private func runChunkedInference(
        mix44: StereoAudioBuffer,
        progress: (@Sendable (Double) -> Void)?
    ) throws -> [StemKind: StereoAudioBuffer] {
        let total = mix44.frameCount
        let segLen = Self.segmentSamples
        let ov = overlapSamples
        let hop = segLen - ov

        var outL = [[Float]](repeating: [Float](repeating: 0, count: total), count: 4)
        var outR = [[Float]](repeating: [Float](repeating: 0, count: total), count: 4)
        var weightSum = [Float](repeating: 0, count: total)

        var starts: [Int] = []
        var pos = 0
        while pos < total {
            starts.append(pos)
            if pos + segLen >= total { break }
            pos += hop
        }

        let inputArray = try MLMultiArray(shape: [1, 2, NSNumber(value: segLen)], dataType: .float32)
        let inPtr = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        let inL = inPtr
        let inR = inPtr.advanced(by: segLen)

        for (chunkIdx, start) in starts.enumerated() {
            let validLen = min(segLen, total - start)

            mix44.left.withUnsafeBufferPointer { srcL in
                inL.update(from: srcL.baseAddress!.advanced(by: start), count: validLen)
            }
            mix44.right.withUnsafeBufferPointer { srcR in
                inR.update(from: srcR.baseAddress!.advanced(by: start), count: validLen)
            }
            if validLen < segLen {
                inL.advanced(by: validLen).initialize(repeating: 0, count: segLen - validLen)
                inR.advanced(by: validLen).initialize(repeating: 0, count: segLen - validLen)
            }

            let provider = try MLDictionaryFeatureProvider(dictionary: ["audio": MLFeatureValue(multiArray: inputArray)])
            let prediction: MLFeatureProvider
            inferenceLock.lock()
            do {
                prediction = try model.prediction(from: provider)
                inferenceLock.unlock()
            } catch {
                inferenceLock.unlock()
                throw StemSeparatorError.inferenceFailed(error.localizedDescription)
            }

            guard let sources = prediction.featureValue(for: "sources")?.multiArrayValue else {
                throw StemSeparatorError.inferenceFailed("Mangler 'sources'-tensor fra CoreML-modellen")
            }

            let sStem = sources.strides[1].intValue
            let sChan = sources.strides[2].intValue
            let sSamp = sources.strides[3].intValue
            let srcBase = sources.dataPointer.assumingMemoryBound(to: Float.self)

            let isFirst = (chunkIdx == 0)
            let isLast  = (chunkIdx == starts.count - 1)
            let fadeInLen  = isFirst ? 0 : min(ov, validLen)
            let fadeOutStart = isLast ? validLen : max(fadeInLen, validLen - ov)

            var win = [Float](repeating: 1.0, count: validLen)
            if fadeInLen > 0 {
                for i in 0..<fadeInLen { win[i] *= fadeInWindow[i] }
            }
            if !isLast && fadeOutStart < validLen {
                let foCount = validLen - fadeOutStart
                for i in 0..<foCount {
                    let wIdx = min(ov - 1, i)
                    win[fadeOutStart + i] *= fadeOutWindow[wIdx]
                }
            }

            weightSum.withUnsafeMutableBufferPointer { wBuf in
                let dst = wBuf.baseAddress!.advanced(by: start)
                vDSP_vadd(dst, 1, win, 1, dst, 1, vDSP_Length(validLen))
            }

            for s in 0..<4 {
                let stemPtrL = srcBase.advanced(by: s * sStem)
                let stemPtrR = srcBase.advanced(by: s * sStem + sChan)

                if sSamp == 1 {
                    outL[s].withUnsafeMutableBufferPointer { dstBuf in
                        let dst = dstBuf.baseAddress!.advanced(by: start)
                        vDSP_vma(stemPtrL, 1, win, 1, dst, 1, dst, 1, vDSP_Length(validLen))
                    }
                    outR[s].withUnsafeMutableBufferPointer { dstBuf in
                        let dst = dstBuf.baseAddress!.advanced(by: start)
                        vDSP_vma(stemPtrR, 1, win, 1, dst, 1, dst, 1, vDSP_Length(validLen))
                    }
                } else {
                    for i in 0..<validLen {
                        let w = win[i]
                        outL[s][start + i] += stemPtrL[i * sSamp] * w
                        outR[s][start + i] += stemPtrR[i * sSamp] * w
                    }
                }
            }

            progress?(Double(chunkIdx + 1) / Double(starts.count))
        }

        var stems: [StemKind: StereoAudioBuffer] = [:]
        stems.reserveCapacity(4)
        for kind in StemKind.allCases {
            let s = kind.rawValue
            var l = outL[s]
            var r = outR[s]
            vDSP_vdiv(weightSum, 1, l, 1, &l, 1, vDSP_Length(total))
            vDSP_vdiv(weightSum, 1, r, 1, &r, 1, vDSP_Length(total))
            stems[kind] = StereoAudioBuffer(sampleRate: Self.modelSampleRate, left: l, right: r)
        }
        return stems
    }

    // MARK: - Audio I/O & Mastering-Quality Resampling

    public static func loadStereoFloat32(
        from fileURL: URL,
        startSeconds: Double = 0,
        maxDurationSeconds: Double? = nil
    ) throws -> StereoAudioBuffer {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: fileURL)
        } catch {
            throw StemSeparatorError.audioLoadFailed(error.localizedDescription)
        }

        let sr = file.processingFormat.sampleRate
        let totalFrames = AVAudioFramePosition(file.length)
        let startFrame = min(totalFrames, max(0, AVAudioFramePosition((startSeconds * sr).rounded())))
        let remaining = totalFrames - startFrame
        let requestedFrames: AVAudioFrameCount
        if let maxDur = maxDurationSeconds {
            requestedFrames = AVAudioFrameCount(min(remaining, max(0, AVAudioFramePosition((maxDur * sr).rounded()))))
        } else {
            requestedFrames = AVAudioFrameCount(remaining)
        }
        guard requestedFrames > 0 else {
            throw StemSeparatorError.audioLoadFailed("Valgt lydutsnitt har 0 rammer")
        }

        file.framePosition = startFrame
        guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: requestedFrames) else {
            throw StemSeparatorError.audioLoadFailed("Kunne ikke allokere PCM-buffer")
        }
        do {
            try file.read(into: pcm, frameCount: requestedFrames)
        } catch {
            throw StemSeparatorError.audioLoadFailed(error.localizedDescription)
        }

        let n = Int(pcm.frameLength)
        guard let floatData = pcm.floatChannelData else {
            throw StemSeparatorError.audioLoadFailed("Ustøttet lydformat")
        }
        let chCount = Int(pcm.format.channelCount)
        let left = Array(UnsafeBufferPointer(start: floatData[0], count: n))
        let right: [Float]
        if chCount >= 2 {
            right = Array(UnsafeBufferPointer(start: floatData[1], count: n))
        } else {
            right = left
        }
        return StereoAudioBuffer(sampleRate: sr, left: left, right: right)
    }

    public static func resampleStereo(
        _ input: StereoAudioBuffer,
        toSampleRate targetSR: Double,
        targetFrameCount: Int? = nil
    ) throws -> StereoAudioBuffer {
        guard let inFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: input.sampleRate,
            channels: 2,
            interleaved: false
        ), let outFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSR,
            channels: 2,
            interleaved: false
        ), let converter = AVAudioConverter(from: inFmt, to: outFmt) else {
            throw StemSeparatorError.resampleFailed("Kunne ikke opprette AVAudioConverter")
        }

        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering

        let inFrames = AVAudioFrameCount(input.frameCount)
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: inFrames) else {
            throw StemSeparatorError.resampleFailed("Kunne ikke allokere inngangsbuffer")
        }
        inBuf.frameLength = inFrames
        input.left.withUnsafeBufferPointer { src in
            inBuf.floatChannelData![0].update(from: src.baseAddress!, count: input.frameCount)
        }
        input.right.withUnsafeBufferPointer { src in
            inBuf.floatChannelData![1].update(from: src.baseAddress!, count: input.frameCount)
        }

        let estimatedOut = Int((Double(input.frameCount) * targetSR / input.sampleRate).rounded(.up)) + 1024
        let outCap = AVAudioFrameCount(max(estimatedOut, targetFrameCount ?? 0))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCap) else {
            throw StemSeparatorError.resampleFailed("Kunne ikke allokere utgangsbuffer")
        }

        var supplied = false
        var convError: NSError?
        let status = converter.convert(to: outBuf, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuf
        }
        if status == .error, let err = convError {
            throw StemSeparatorError.resampleFailed(err.localizedDescription)
        }

        let produced = Int(outBuf.frameLength)
        let finalCount = targetFrameCount ?? produced
        var outL = [Float](repeating: 0, count: finalCount)
        var outR = [Float](repeating: 0, count: finalCount)
        let copyCount = min(produced, finalCount)
        if copyCount > 0 {
            outL.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.update(from: outBuf.floatChannelData![0], count: copyCount)
            }
            outR.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.update(from: outBuf.floatChannelData![1], count: copyCount)
            }
        }
        return StereoAudioBuffer(sampleRate: targetSR, left: outL, right: outR)
    }

    // MARK: - Binary Disk Cache (*.stems)
    // Header layout (40 bytes, little-endian):
    //   [0..3]   magic "BMST"
    //   [4..7]   UInt32 version = 1
    //   [8..15]  Double sampleRate
    //   [16..23] UInt64 frameCount
    //   [24..31] UInt64 sourceFileSize
    //   [32..39] Double sourceMtimeEpoch
    // Payload: 4 stems * 2 channels * frameCount * Float32 (vocals, drums, bass, other)

    private static let cacheMagic: UInt32 = 0x54534D42 // "BMST" little-endian
    private static let cacheVersion: UInt32 = 1
    private static let headerBytes = 40

    public static func cacheFileURL(for sourceURL: URL, in directory: URL) -> URL {
        let base = sourceURL.deletingPathExtension().lastPathComponent
        return directory.appendingPathComponent("\(base).stems")
    }

    private static func sourceFingerprint(_ url: URL) -> (size: UInt64, mtime: Double) {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (size, mtime)
    }

    private static func expectedCacheByteCount(frameCountU64: UInt64) -> UInt64? {
        guard frameCountU64 > 0, frameCountU64 <= UInt64(Int.max / 32) else { return nil }
        let (payloadBytes, overflow1) = frameCountU64.multipliedReportingOverflow(by: UInt64(8 * MemoryLayout<Float>.size))
        guard !overflow1 else { return nil }
        let (totalBytes, overflow2) = payloadBytes.addingReportingOverflow(UInt64(headerBytes))
        guard !overflow2 else { return nil }
        return totalBytes
    }

    private static func validateCacheHeader(at cacheURL: URL, expectedSource: URL) -> Bool {
        guard let cacheAttrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
              let cacheFileSize = (cacheAttrs[.size] as? NSNumber)?.uint64Value,
              cacheFileSize >= UInt64(headerBytes) else { return false }
        guard let fh = try? FileHandle(forReadingFrom: cacheURL) else { return false }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: headerBytes), data.count == headerBytes else { return false }
        func readLE<T>(_ offset: Int, as type: T.Type) -> T {
            data.subdata(in: offset..<(offset + MemoryLayout<T>.size)).withUnsafeBytes { $0.load(as: T.self) }
        }
        let magic = readLE(0, as: UInt32.self)
        let version = readLE(4, as: UInt32.self)
        guard magic == cacheMagic, version == cacheVersion else { return false }
        let sr = Double(bitPattern: readLE(8, as: UInt64.self))
        let frameCountU64 = readLE(16, as: UInt64.self)
        guard sr.isFinite, sr >= 8000.0, sr <= 384_000.0,
              let expectedBytes = expectedCacheByteCount(frameCountU64: frameCountU64),
              cacheFileSize == expectedBytes else { return false }
        let cachedSize = readLE(24, as: UInt64.self)
        let cachedMtime = Double(bitPattern: readLE(32, as: UInt64.self))
        let fp = sourceFingerprint(expectedSource)
        return cachedSize == fp.size && abs(cachedMtime - fp.mtime) < 1e-3
    }

    public static func saveCache(_ result: StemSeparationResult, to cacheURL: URL, source: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fp = sourceFingerprint(source)

        let payloadFloats = 4 * 2 * result.frameCount
        var data = Data(capacity: headerBytes + payloadFloats * MemoryLayout<Float>.size)

        func appendLE<T>(_ value: T) {
            var v = value
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }

        appendLE(cacheMagic)
        appendLE(cacheVersion)
        appendLE(result.sampleRate.bitPattern)
        appendLE(UInt64(result.frameCount))
        appendLE(fp.size)
        appendLE(fp.mtime.bitPattern)

        for kind in StemKind.allCases {
            let buf = result[kind]
            buf.left.withUnsafeBytes { data.append(contentsOf: $0) }
            buf.right.withUnsafeBytes { data.append(contentsOf: $0) }
        }

        try data.write(to: cacheURL, options: .atomic)
        let memKey = makeMemoryCacheKey(cacheURL: cacheURL, sourceFingerprint: fp)
        storeInMemoryCache(key: memKey, result: result)
    }

    public static func loadCache(from cacheURL: URL, expectedSource: URL) throws -> StemSeparationResult {
        let fp = sourceFingerprint(expectedSource)
        let memKey = makeMemoryCacheKey(cacheURL: cacheURL, sourceFingerprint: fp)

        memoryCacheLock.lock()
        if let idx = memoryCache.firstIndex(where: { $0.key == memKey }) {
            let hit = memoryCache.remove(at: idx)
            memoryCache.append(hit)
            memoryCacheLock.unlock()
            return hit.result
        }
        memoryCacheLock.unlock()

        let data = try Data(contentsOf: cacheURL, options: .mappedIfSafe)
        guard data.count >= headerBytes else {
            throw StemSeparatorError.cacheCorrupt("Fil mindre enn header")
        }

        func readLE<T>(_ offset: Int, as type: T.Type) -> T {
            data.subdata(in: offset..<(offset + MemoryLayout<T>.size)).withUnsafeBytes {
                $0.load(as: T.self)
            }
        }

        let magic = readLE(0, as: UInt32.self)
        let version = readLE(4, as: UInt32.self)
        guard magic == cacheMagic, version == cacheVersion else {
            throw StemSeparatorError.cacheCorrupt("Ugyldig magic/versjon")
        }

        let sr = Double(bitPattern: readLE(8, as: UInt64.self))
        let frameCountU64 = readLE(16, as: UInt64.self)
        let cachedSize = readLE(24, as: UInt64.self)
        let cachedMtime = Double(bitPattern: readLE(32, as: UInt64.self))

        guard sr.isFinite, sr >= 8000.0, sr <= 384_000.0,
              let expectedBytesU64 = expectedCacheByteCount(frameCountU64: frameCountU64) else {
            throw StemSeparatorError.cacheCorrupt("Ugyldig header i stem-cache")
        }

        guard cachedSize == fp.size, abs(cachedMtime - fp.mtime) < 1e-3 else {
            throw StemSeparatorError.cacheCorrupt("Kildefilen er endret")
        }

        guard UInt64(data.count) == expectedBytesU64 else {
            throw StemSeparatorError.cacheCorrupt("Størrelsesavvik i stem-cache")
        }
        let frameCount = Int(frameCountU64)
        let chanBytes = frameCount * MemoryLayout<Float>.size

        var stems: [StemKind: StereoAudioBuffer] = [:]
        stems.reserveCapacity(4)
        var cursor = headerBytes
        data.withUnsafeBytes { raw in
            let base = raw.baseAddress!
            for kind in StemKind.allCases {
                var l = [Float](repeating: 0, count: frameCount)
                var r = [Float](repeating: 0, count: frameCount)
                l.withUnsafeMutableBytes { _ = memcpy($0.baseAddress!, base.advanced(by: cursor), chanBytes) }
                cursor += chanBytes
                r.withUnsafeMutableBytes { _ = memcpy($0.baseAddress!, base.advanced(by: cursor), chanBytes) }
                cursor += chanBytes
                stems[kind] = StereoAudioBuffer(sampleRate: sr, left: l, right: r)
            }
        }
        let result = StemSeparationResult(sampleRate: sr, frameCount: frameCount, stems: stems)
        storeInMemoryCache(key: memKey, result: result)
        return result
    }
}
#endif
