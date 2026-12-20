import XCTest
@testable import BeatmatchEngine

final class IntensityTrainingTests: XCTestCase {
    func testFingerprintUsesNameDurationAndRate() {
        let first = IntensityExampleStore.fingerprint(fileName: "/Music/Driv.WAV", duration: 182.337, sampleRate: 48_000)
        let second = IntensityExampleStore.fingerprint(fileName: "driv.wav", duration: 182.341, sampleRate: 48_000.4)
        XCTAssertEqual(first, second)
        let other = IntensityExampleStore.fingerprint(fileName: "driv.wav", duration: 190, sampleRate: 48_000)
        XCTAssertNotEqual(first, other)
    }

    func testStoreUpdatesAndDeletesAndRoundTrips() throws {
        var store = IntensityExampleStore()
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        store.upsert(example("a.wav", rating: 0.2, at: when))
        store.upsert(example("b.wav", rating: 0.8, at: when))
        XCTAssertEqual(store.examples.count, 2)
        store.upsert(example("a.wav", rating: 0.35, at: when.addingTimeInterval(50)))
        XCTAssertEqual(store.examples.count, 2)
        let updated = try XCTUnwrap(store.example(fingerprint: IntensityExampleStore.fingerprint(fileName: "a.wav", duration: 120, sampleRate: 48_000)))
        XCTAssertEqual(updated.rating, 0.35, accuracy: 1e-12)
        XCTAssertEqual(updated.updatedAt, when.addingTimeInterval(50))
        store.upsert(example("loud.wav", rating: 1.4, at: when))
        XCTAssertEqual(try XCTUnwrap(store.example(fingerprint: fingerprint("loud.wav"))).rating, 1, accuracy: 1e-12)
        store.remove(fingerprint: fingerprint("b.wav"))
        XCTAssertNil(store.example(fingerprint: fingerprint("b.wav")))
        store.remove(fingerprint: "missing")
        XCTAssertEqual(store.examples.count, 2)

        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("beatmatch-intensity-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("intensity-examples.json")
        try store.write(to: url)
        let loaded = try IntensityExampleStore.read(from: url)
        XCTAssertEqual(loaded, store)
        try? FileManager.default.removeItem(at: directory)
    }

    func testVectorKeepsCentroidOutOfTheAcousticScore() {
        let beat = BeatMeasurement(
            index: 0,
            harmonic200to1500: -10,
            percussive200to1500: -10,
            melodic300to4000: -10,
            harmonic1500to4000: -10,
            harmonic4000to12000: -10,
            percussive200to4000: -10,
            low20to150: -10
        )
        let analysis = SongAnalysis(
            grid: BeatGrid(
                sampleRate: 48_000,
                bpm: 128,
                period: 60 / 128,
                c0: 0,
                indices: [0, 1],
                times: [],
                downbeatMod4: 0,
                phraseOffset: 0,
                residualMilliseconds: 0
            ),
            measurements: [beat, beat]
        )
        let row = IntensityScore.vector(analysis)
        XCTAssertEqual(row.centroidHz, 2_921.25, accuracy: 0.01)
        XCTAssertEqual(row.acoustic, IntensityScore.features(analysis).absolute, accuracy: 1e-9)
        XCTAssertEqual(row.columns.count, IntensityVector.count)
    }

    func testRidgeOrdersLowMidAndHighAndRoundTrips() throws {
        XCTAssertNil(IntensityRidge.train([example("a.wav", rating: 0.2), example("b.wav", rating: 0.8)]))
        let when = Date(timeIntervalSince1970: 1_735_000_000)
        let trained = try XCTUnwrap(IntensityRidge.train(ladder(), now: when))
        XCTAssertEqual(trained.sampleCount, 6)
        XCTAssertEqual(trained.trainedAt, when)
        XCTAssertTrue(trained.isCompatible)
        XCTAssertGreaterThanOrEqual(trained.trainingMAE, 0)
        XCTAssertLessThanOrEqual(trained.trainingMAE, 100)
        XCTAssertGreaterThanOrEqual(trained.leaveOneOutMAE, 0)
        XCTAssertLessThanOrEqual(trained.leaveOneOutMAE, 100)
        let low = trained.predict(song(acoustic: 0.12, drum: 0.1))
        let mid = trained.predict(song(acoustic: 0.5, drum: 0.5))
        let high = trained.predict(song(acoustic: 0.95, drum: 0.95))
        XCTAssertLessThan(low, mid)
        XCTAssertLessThan(mid, high)
        XCTAssertGreaterThan(high - low, 0.2)
        XCTAssertGreaterThanOrEqual(low, 0)
        XCTAssertLessThanOrEqual(high, 1)
        let wild = trained.predict(song(acoustic: 40, drum: -20))
        XCTAssertGreaterThanOrEqual(wild, 0)
        XCTAssertLessThanOrEqual(wild, 1)

        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("beatmatch-model-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("intensity-model.json")
        try trained.write(to: url)
        let loaded = try IntensityModel.read(from: url)
        XCTAssertEqual(loaded, trained)
        XCTAssertEqual(loaded.predict(song(acoustic: 0.5, drum: 0.5)), mid, accuracy: 1e-12)
        try? FileManager.default.removeItem(at: directory)
    }

    func testASavedRatingBeatsTheModel() {
        let model = IntensityRidge.train(ladder())
        let vector = song(acoustic: 0.9, drum: 0.9)
        let kept = IntensityPersonal.score(vector: vector, saved: 0.15, model: model, fallback: 0.9)
        XCTAssertTrue(kept.userRated)
        XCTAssertEqual(kept.value, 0.15, accuracy: 1e-12)
        let predicted = IntensityPersonal.score(vector: vector, saved: nil, model: model, fallback: 0.1)
        XCTAssertFalse(predicted.userRated)
        XCTAssertGreaterThan(predicted.value, 0.4)
        let plain = IntensityPersonal.score(vector: nil, saved: nil, model: nil, fallback: 0.42)
        XCTAssertEqual(plain.value, 0.42, accuracy: 1e-12)
        XCTAssertFalse(plain.userRated)
    }

    func testFewShotPromptSpansTheRatingsAndStaysCompact() throws {
        XCTAssertEqual(IntensityPrompt.calibrationBlock([]), "")
        let handful = [
            example("low.wav", rating: 0.2, title: "Stille"),
            example("mid.wav", rating: 0.5, title: "Middels"),
            example("high.wav", rating: 0.9, title: "Tung")
        ]
        let block = IntensityPrompt.calibrationBlock(handful)
        XCTAssertTrue(block.contains("Brukerens egne fasit-eksempler for intensitet:"))
        XCTAssertTrue(block.contains("fasit 20%"))
        XCTAssertTrue(block.contains("fasit 50%"))
        XCTAssertTrue(block.contains("fasit 90%"))
        XCTAssertTrue(block.contains("Stille"))
        var many: [IntensityExample] = []
        for index in 0..<12 {
            many.append(example("song-\(index).wav", rating: Double(index) / 11))
        }
        let chosen = IntensityPrompt.calibrationExamples(many)
        XCTAssertEqual(chosen.count, 10)
        XCTAssertEqual(try XCTUnwrap(chosen.first).rating, 0, accuracy: 1e-12)
        XCTAssertEqual(chosen.last?.rating ?? 0, 1, accuracy: 1e-9)
        let prompt = IntensityPrompt.full(batch: [(index: 3, line: "name=Ny")], examples: many)
        XCTAssertTrue(prompt.contains("Brukerens egne fasit-eksempler for intensitet:"))
        XCTAssertTrue(prompt.contains("3 name=Ny"))
        XCTAssertEqual(prompt.components(separatedBy: "| fasit ").count - 1, 10)
        let bare = IntensityPrompt.full(batch: [(index: 0, line: "name=Tom")], examples: [])
        XCTAssertFalse(bare.contains("fasit-eksempler"))
        XCTAssertTrue(bare.contains("0 name=Tom"))
    }

    func testSingleSongPromptDropsThatSongsRatingAndStaysShort() throws {
        var many: [IntensityExample] = []
        for index in 0..<12 {
            many.append(example("song-\(index).wav", rating: Double(index) / 11, title: "Låt \(index)"))
        }
        let own = try XCTUnwrap(many.first)
        let prompt = IntensityPrompt.single(
            line: "name=Ny | eff_bpm=120.0",
            examples: many,
            excludingFingerprint: own.fingerprint,
            limit: IntensityPrompt.singleCalibrationLimit
        )
        XCTAssertTrue(prompt.contains("Song:"))
        XCTAssertTrue(prompt.contains("name=Ny | eff_bpm=120.0"))
        XCTAssertTrue(prompt.contains("Brukerens egne fasit-eksempler for intensitet:"))
        XCTAssertFalse(prompt.contains("Låt 0"))
        XCTAssertFalse(prompt.contains("fasit 0%"))
        XCTAssertEqual(prompt.components(separatedBy: "| fasit ").count - 1, 8)
        XCTAssertTrue(prompt.contains("fasit 100%"))
        XCTAssertFalse(prompt.contains("\n0 "))
        XCTAssertFalse(prompt.contains("Return every index"))

        let compact = IntensityPrompt.single(
            line: "name=Ny",
            examples: many,
            excludingFingerprint: own.fingerprint,
            limit: IntensityPrompt.compactCalibrationLimit
        )
        XCTAssertEqual(compact.components(separatedBy: "| fasit ").count - 1, 3)
        XCTAssertTrue(compact.contains("fasit 9%"))
        XCTAssertTrue(compact.contains("fasit 100%"))
        XCTAssertFalse(compact.contains("Låt 0"))

        let empty = IntensityPrompt.single(line: "name=Tom", examples: [])
        XCTAssertFalse(empty.contains("fasit-eksempler"))
        XCTAssertTrue(empty.contains("name=Tom"))

        let kept = IntensityPrompt.calibrationExamples(many, limit: 8)
        XCTAssertEqual(kept.count, 8)
        XCTAssertEqual(try XCTUnwrap(kept.first).rating, 0, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(kept.last).rating, 1, accuracy: 1e-9)
    }

    func testIntensityRunReportNamesEveryOutcome() {
        XCTAssertEqual(
            IntensityPrompt.report(rated: 12, playlistCount: 12, attempted: 12, failed: 0),
            "AI-intensitet er klar for alle 12 låter."
        )
        XCTAssertEqual(
            IntensityPrompt.report(rated: 8, playlistCount: 10, attempted: 8, failed: 0),
            "AI-intensitet er klar for 8 av 10 låter (2 venter på lydanalyse)."
        )
        XCTAssertEqual(
            IntensityPrompt.report(rated: 6, playlistCount: 8, attempted: 8, failed: 2),
            "AI-intensitet er klar for 6 av 8 låter (2 feilet)."
        )
        XCTAssertEqual(
            IntensityPrompt.report(rated: 5, playlistCount: 9, attempted: 7, failed: 2),
            "AI-intensitet er klar for 5 av 9 låter (2 feilet, 2 venter på lydanalyse)."
        )
    }

    private func fingerprint(_ name: String) -> String {
        IntensityExampleStore.fingerprint(fileName: name, duration: 120, sampleRate: 48_000)
    }

    private func example(_ name: String, rating: Double, at: Date = Date(timeIntervalSince1970: 1_700_000_000), title: String? = nil) -> IntensityExample {
        IntensityExample(
            fingerprint: fingerprint(name),
            path: "/music/\(name)",
            title: title ?? name,
            fileName: name,
            duration: 120,
            sampleRate: 48_000,
            features: song(acoustic: rating, drum: rating),
            rating: rating,
            updatedAt: at
        )
    }

    private func ladder() -> [IntensityExample] {
        [0.1, 0.3, 0.45, 0.6, 0.8, 0.95].map { level in
            example("level-\(level).wav", rating: level)
        }
    }

    private func song(acoustic: Double, drum: Double) -> IntensityVector {
        IntensityVector(
            effectiveBPM: 124,
            rawBPM: 124,
            drumDrive: drum,
            loudnessDB: -14,
            bassDB: -12,
            lowMidDB: -12,
            pulse: acoustic,
            centroidHz: 1_800,
            crestDB: 12,
            width: 0.3,
            vocal: 0.1,
            drumsOnly: drum,
            acoustic: acoustic
        )
    }
}
