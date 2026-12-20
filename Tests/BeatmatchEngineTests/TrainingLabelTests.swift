import XCTest
@testable import BeatmatchEngine

final class TrainingLabelTests: XCTestCase {
    func testDrumsAloneNeedsAllThreeSignals() {
        XCTAssertTrue(DrumAlone.agrees(drum: 0.50, melodic: 0.20, tonality: 6))
        XCTAssertFalse(DrumAlone.agrees(drum: 0.44, melodic: 0.20, tonality: 1))
        XCTAssertFalse(DrumAlone.agrees(drum: 0.90, melodic: 0.26, tonality: 1))
        XCTAssertFalse(DrumAlone.agrees(drum: 0.90, melodic: 0.10, tonality: 6.1))
    }

    func testPersonalModelJoinsOnlyWhenAskedAndPresent() {
        let on = DrumAlone.Thresholds(usePersonalModel: true, personalDrumMinimum: 0.50)
        XCTAssertTrue(DrumAlone.agrees(drum: 0.80, melodic: 0.10, tonality: 1, personal: nil, thresholds: on))
        XCTAssertFalse(DrumAlone.agrees(drum: 0.80, melodic: 0.10, tonality: 1, personal: 0.40, thresholds: on))
        XCTAssertTrue(DrumAlone.agrees(drum: 0.80, melodic: 0.10, tonality: 1, personal: 0.70, thresholds: on))
        let off = DrumAlone.Thresholds(usePersonalModel: false)
        XCTAssertTrue(DrumAlone.agrees(drum: 0.80, melodic: 0.10, tonality: 1, personal: 0.10, thresholds: off))
    }

    func testTagOrderPutsSilenceAndVocalsAheadOfDrums() {
        XCTAssertEqual(BarAnalysis.tag(energy: 1, tonality: 0, percussion: 0, vocal: 0, drum: 0.9, melodic: 0), "stille")
        XCTAssertEqual(BarAnalysis.tag(energy: 4, tonality: 1, percussion: 4, vocal: 0.40, drum: 0.9, melodic: 0.1), "vokal")
        XCTAssertEqual(BarAnalysis.tag(energy: 4, tonality: 1, percussion: 4, vocal: 0, drum: 0.8, melodic: 0.1), "kun trommer")
        XCTAssertEqual(BarAnalysis.tag(energy: 4, tonality: 1, percussion: 4, vocal: 0), "rytme")
        XCTAssertEqual(BarAnalysis.tag(energy: 4, tonality: 9, percussion: 1, vocal: 0, drum: 0.1, melodic: 0.8), "melodi")
    }

    func testSameLengthDrumsLoopWinsAndALongerLoopStillWins() {
        let beats = (0..<32).map { index in
            ClassifiedBeat(index: index, tonality: -8, melodic: index < 8 ? -40 : -10, low: -12, tonal: false, rhythmPresent: true)
        }
        let quiet = LoopDetector.pick(beats: beats, downbeatMod4: 0, phraseOffset: 0, allowedLengths: [8])
        XCTAssertEqual(quiet?.startBeat, 0)
        let drums = [
            portrait(startBeat: 8, tag: "kun trommer"),
            portrait(startBeat: 12, tag: "kun trommer")
        ]
        let preferred = LoopDetector.pick(beats: beats, downbeatMod4: 0, phraseOffset: 0, allowedLengths: [8], bars: drums)
        XCTAssertEqual(preferred?.startBeat, 8)
        let longer = LoopDetector.pick(
            beats: beats,
            downbeatMod4: 0,
            phraseOffset: 0,
            bars: [portrait(startBeat: 16, tag: "kun trommer"), portrait(startBeat: 20, tag: "kun trommer")]
        )
        XCTAssertEqual(longer?.startBeat, 0)
        XCTAssertEqual(longer?.lengthBeats, 16)
    }

    func testLabelRoundTripAndConfirmedThreshold() {
        let modified = Date(timeIntervalSince1970: 1_700_000_000.4)
        XCTAssertEqual(TrainingStore.contentHash(byteCount: 1200, modified: modified), "1200-1700000000")
        var catalog = TrainingCatalog()
        catalog = TrainingStore.replaceAuto(catalog, path: "/song.wav", hash: "1200-1700000000", regions: [
            (0, 2, "kun trommer"),
            (2, 4, "sang")
        ])
        catalog = TrainingStore.confirm(catalog, path: "/song.wav", hash: "1200-1700000000", start: 0, end: 2, label: "kun trommer")
        XCTAssertEqual(catalog.regions.filter { $0.source == "auto" }.map(\.label), ["sang"])
        XCTAssertEqual(catalog.regions.filter { $0.source == "bekreftet" }.count, 1)
        let other = TrainingStore.confirm(catalog, path: "/other.wav", hash: "9-1", start: 1, end: 2, label: "fele")
        XCTAssertEqual(other.regions.filter { $0.path == "/song.wav" }.count, catalog.regions.count)
        let data = try! TrainingStore.encode(other)
        let loaded = try! TrainingStore.decode(data)
        XCTAssertEqual(loaded, other)
        XCTAssertFalse(loaded.regions.contains { $0.path.contains("copy") })

        var training = TrainingCatalog()
        for label in ["kun trommer", "melodi", "humming"] {
            for index in 0..<19 {
                training = TrainingStore.confirm(training, path: "/s.wav", hash: "1-1", start: Double(index), end: Double(index) + 0.5, label: label)
            }
        }
        XCTAssertFalse(TrainingGate.ready(training))
        training = TrainingStore.confirm(training, path: "/s.wav", hash: "1-1", start: 30, end: 31, label: "kun trommer")
        XCTAssertFalse(TrainingGate.ready(training))
        training = TrainingStore.confirm(training, path: "/s.wav", hash: "1-1", start: 31, end: 32, label: "melodi")
        training = TrainingStore.confirm(training, path: "/s.wav", hash: "1-1", start: 32, end: 33, label: "humming")
        XCTAssertTrue(TrainingGate.ready(training))
        XCTAssertEqual(TrainingGate.confirmedCounts(training)["stille"] ?? 0, 0)
    }

    func testAutoRegionsDoNotCountAndStaleHashIsIgnored() {
        var catalog = TrainingCatalog()
        catalog = TrainingStore.replaceAuto(catalog, path: "/song.wav", hash: "1-1", regions: (0..<30).map { (Double($0), Double($0) + 1, "kun trommer") })
        XCTAssertFalse(TrainingGate.ready(catalog))
        XCTAssertEqual(TrainingStore.current(catalog, path: "/song.wav", hash: "1-2").count, 0)
        XCTAssertEqual(TrainingStore.current(catalog, path: "/song.wav", hash: "1-1").count, 30)
    }

    func testAutoLabelMapsTheAnalysis() {
        XCTAssertEqual(TrainingLabeler.autoLabel(portrait(startBeat: 0, tag: "stille", energy: 1)), "stille")
        XCTAssertEqual(TrainingLabeler.autoLabel(portrait(startBeat: 0, tag: "kun trommer")), "kun trommer")
        XCTAssertEqual(TrainingLabeler.autoLabel(portrait(startBeat: 0, tag: "vokal", vocal: 0.5)), "sang")
        XCTAssertEqual(TrainingLabeler.autoLabel(portrait(startBeat: 0, tag: "rytme", humming: 0.6)), "humming")
        XCTAssertEqual(TrainingLabeler.autoLabel(portrait(startBeat: 0, tag: "rytme", fiddle: 0.6)), "fele")
        XCTAssertEqual(TrainingLabeler.autoLabel(portrait(startBeat: 0, tag: "melodi", tonality: 8)), "melodi")
        XCTAssertNil(TrainingLabeler.autoLabel(portrait(startBeat: 0, tag: "rytme")))
    }

    func testClipSliceKeepsTheSourceRate() {
        let left = [Float](repeating: 0.25, count: 48_000)
        let right = [Float](repeating: -0.25, count: 48_000)
        let clip = TrainingClip.slice(left: left, right: right, sampleRate: 48_000, start: 0.5, end: 1.0)
        XCTAssertEqual(clip.sampleRate, 48_000)
        XCTAssertEqual(clip.left.count, 24_000)
        XCTAssertEqual(clip.right.count, 24_000)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("beatmatch-float-\(UUID().uuidString).wav")
        try! FloatWAV.write(url: url, sampleRate: clip.sampleRate, left: clip.left, right: clip.right)
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = try! Data(contentsOf: url)
        XCTAssertEqual(String(data: bytes.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(bytes[20], 3)
        let rate = UInt32(bytes[24]) | (UInt32(bytes[25]) << 8) | (UInt32(bytes[26]) << 16) | (UInt32(bytes[27]) << 24)
        XCTAssertEqual(rate, 48_000)
        XCTAssertThrowsError(try WAV.read(url))
    }

    private func portrait(
        startBeat: Int,
        tag: String,
        energy: Int = 3,
        vocal: Double = 0,
        humming: Double = 0,
        fiddle: Double = 0,
        tonality: Double = 1
    ) -> BarPortrait {
        BarPortrait(
            index: startBeat / 4,
            startBeat: startBeat,
            start: Double(startBeat) * 0.5,
            energy: energy,
            bands: [Int](repeating: 0, count: 7),
            tonality: tonality,
            centroidHz: 180,
            pitchClass: 0,
            keyName: "C",
            width: 0.3,
            correlation: 0.9,
            balance: 0,
            crestDB: 12,
            plrDB: 8,
            percussion: 3,
            vocal: vocal,
            tag: tag,
            hummingScore: humming,
            fiddleScore: fiddle
        )
    }
}
