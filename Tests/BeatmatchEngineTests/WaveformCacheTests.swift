import XCTest
@testable import BeatmatchEngine

final class WaveformCacheTests: XCTestCase {
    func testPyramidBinaryRoundTrip() throws {
        let left: [Int16] = (0..<2_000).map { Int16(($0 * 17) % 4000 - 2000) }
        let right: [Int16] = (0..<2_000).map { Int16(1000 - ($0 % 250)) }
        let pyramid = WaveformPyramid.build(left: left, right: right, sampleRate: 48_000)
        let data = pyramid.encodeBinary()
        XCTAssertEqual(data.prefix(4), Data("WFP1".utf8))
        let decoded = try XCTUnwrap(WaveformPyramid.decodeBinary(data))
        XCTAssertEqual(decoded, pyramid)
        XCTAssertNil(WaveformPyramid.decodeBinary(Data("nope".utf8)))
        XCTAssertNil(WaveformPyramid.decodeBinary(data.prefix(12)))
    }

    func testCacheHitsUntilTheFileChanges() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("beatmatch-wave-\(UUID().uuidString)", isDirectory: true)
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        let file = root.appendingPathComponent("song.wav")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1, 2, 3, 4]).write(to: file)
        let pyramid = WaveformPyramid.build(
            left: [1, 2, 3, 4, 5, 6, 7, 8],
            right: [8, 7, 6, 5, 4, 3, 2, 1],
            sampleRate: 8_000
        )
        XCTAssertNil(WaveformCache.load(for: file, in: cache))
        WaveformCache.save(pyramid, for: file, in: cache)
        let explicit = cache.appendingPathComponent("song.wav.wfp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: explicit.path))
        XCTAssertEqual(WaveformCache.load(for: file, in: cache), pyramid)
        let other = root.appendingPathComponent("other.wav")
        try Data([1, 2, 3, 4]).write(to: other)
        XCTAssertNil(WaveformCache.load(for: other, in: cache))
        try Data([1, 2, 3, 4, 5]).write(to: file)
        XCTAssertNil(WaveformCache.load(for: file, in: cache))
        WaveformCache.save(pyramid, for: file, in: cache)
        XCTAssertEqual(WaveformCache.load(for: file, in: cache), pyramid)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
            ofItemAtPath: file.path
        )
        XCTAssertNil(WaveformCache.load(for: file, in: cache))
    }

    func testCacheLivesBesideTheWavAndDropsWhenTheFileChanges() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("beatmatch-beside-\(UUID().uuidString)", isDirectory: true)
        let file = root.appendingPathComponent("MySong.wav")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([9, 8, 7]).write(to: file)
        let pyramid = WaveformPyramid.build(
            left: (0..<300).map { Int16($0 - 150) },
            right: (0..<300).map { Int16(40 - ($0 % 80)) },
            sampleRate: 8_000
        )
        XCTAssertNil(WaveformCache.load(for: file))
        WaveformCache.save(pyramid, for: file)
        let cached = root
            .appendingPathComponent("beatCache-safetodelete", isDirectory: true)
            .appendingPathComponent("MySong.wav.wfp")
        XCTAssertEqual(WaveformCache.directory(for: file).path, cached.deletingLastPathComponent().path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cached.path))
        XCTAssertEqual(WaveformCache.load(for: file), pyramid)
        try Data([9, 8, 7, 6]).write(to: file)
        XCTAssertNil(WaveformCache.load(for: file))
    }

    func testHierarchicalPyramidMatchesRawMinMaxAndRMS() {
        let count = 3_000
        let left = (0..<count).map { Int16(($0 * 13) % 20_001 - 10_000) }
        let right = (0..<count).map { Int16((($0 * 7) % 16_001) - 8_000) }
        let pyramid = WaveformPyramid.build(left: left, right: right, sampleRate: 48_000)
        XCTAssertEqual(pyramid.levels.map(\.bucket), [128, 512, 2048])
        XCTAssertEqual(pyramid.frames, count)
        for level in pyramid.levels {
            let bins = (count + level.bucket - 1) / level.bucket
            XCTAssertEqual(level.minL.count, bins)
            let raw = rawLevel(left: left, right: right, bucket: level.bucket)
            XCTAssertEqual(level.minL, raw.minL)
            XCTAssertEqual(level.maxL, raw.maxL)
            XCTAssertEqual(level.minR, raw.minR)
            XCTAssertEqual(level.maxR, raw.maxR)
            for index in 0..<bins {
                XCTAssertEqual(level.rms[index], raw.rms[index], accuracy: 1e-5)
            }
            let tail = count - (bins - 1) * level.bucket
            XCTAssertGreaterThan(tail, 0)
            XCTAssertLessThan(tail, level.bucket)
        }
    }
}

private func rawLevel(left: [Int16], right: [Int16], bucket: Int) -> (minL: [Float], maxL: [Float], minR: [Float], maxR: [Float], rms: [Float]) {
    let frames = min(left.count, right.count)
    let bins = max(1, (frames + bucket - 1) / bucket)
    var minL = [Float](repeating: 0, count: bins)
    var maxL = [Float](repeating: 0, count: bins)
    var minR = [Float](repeating: 0, count: bins)
    var maxR = [Float](repeating: 0, count: bins)
    var rms = [Float](repeating: 0, count: bins)
    for bin in 0..<bins {
        let start = bin * bucket
        let n = min(bucket, frames - start)
        guard n > 0 else { continue }
        var loL = Float.greatestFiniteMagnitude
        var hiL = -Float.greatestFiniteMagnitude
        var loR = Float.greatestFiniteMagnitude
        var hiR = -Float.greatestFiniteMagnitude
        var sumL = Float(0)
        var sumR = Float(0)
        for index in 0..<n {
            let l = Float(left[start + index]) / 32768
            let r = Float(right[start + index]) / 32768
            loL = min(loL, l)
            hiL = max(hiL, l)
            loR = min(loR, r)
            hiR = max(hiR, r)
            sumL += l * l
            sumR += r * r
        }
        minL[bin] = loL
        maxL[bin] = hiL
        minR[bin] = loR
        maxR[bin] = hiR
        rms[bin] = sqrt((sumL / Float(n) + sumR / Float(n)) * 0.5)
    }
    return (minL, maxL, minR, maxR, rms)
}
