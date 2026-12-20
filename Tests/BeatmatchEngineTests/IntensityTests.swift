import XCTest
@testable import BeatmatchEngine

final class IntensityTests: XCTestCase {
    func testAFlatBodyIgnoresBrightnessAndKeepsTempoSmall() {
        let song = analysis(bpm: 128, beats: Array(repeating: beat(low: -10, mid: -10, high: -10, perc: -10), count: 4))
        let features = IntensityScore.features(song)
        XCTAssertEqual(features.bpm, 128, accuracy: 0.0001)
        XCTAssertEqual(features.effectiveBPM, 128, accuracy: 0.0001)
        XCTAssertEqual(features.loudnessDB, -10, accuracy: 0.0001)
        XCTAssertEqual(features.peakDB, -10, accuracy: 0.0001)
        XCTAssertEqual(features.bassDB, -10, accuracy: 0.0001)
        XCTAssertEqual(features.loudness, 0.55, accuracy: 1e-6)
        XCTAssertEqual(features.bass, 0.6583333333, accuracy: 1e-6)
        XCTAssertEqual(features.drum, 0.4817799708, accuracy: 1e-6)
        XCTAssertEqual(features.tempo, 38.0 / 55.0, accuracy: 1e-9)
        XCTAssertEqual(features.pulse, 1, accuracy: 1e-9)
        XCTAssertEqual(features.absolute, 0.6188074827, accuracy: 1e-6)
        XCTAssertEqual(IntensityScore.tempoWeight, 0.12, accuracy: 1e-12)
        XCTAssertLessThanOrEqual(IntensityScore.tempoWeight, 0.15)
        XCTAssertGreaterThanOrEqual(IntensityScore.tempoWeight, 0.10)
        let bright = analysis(bpm: 128, beats: Array(repeating: beat(low: -10, mid: -10, high: -4, perc: -10, air: 8), count: 4))
        XCTAssertEqual(IntensityScore.features(bright).absolute, features.absolute, accuracy: 1e-9)
        XCTAssertEqual(IntensityScore.scores(analyses: [song]), [features.absolute])
    }

    func testDrivingTracksBeatBrightAndDoubleTimeAcoustics() {
        let driving = analysis(bpm: 118, beats: Array(repeating: beat(low: -8, mid: -12, high: -30, perc: -6), count: 8))
        let fiddle = analysis(bpm: 140, beats: Array(repeating: beat(low: -32, mid: -18, high: -8, perc: -30), count: 8))
        let doubled = analysis(bpm: 168, beats: Array(repeating: beat(low: -32, mid: -18, high: -8, perc: -30), count: 8))
        let scores = IntensityScore.scores(analyses: [fiddle, driving, doubled])
        XCTAssertGreaterThan(scores[1], scores[0] + 0.30)
        XCTAssertGreaterThan(scores[1], scores[2] + 0.35)
        XCTAssertEqual(IntensityScore.effectiveBPM(168), 84, accuracy: 1e-9)
        XCTAssertEqual(IntensityScore.effectiveBPM(155), 155, accuracy: 1e-9)
        XCTAssertEqual(IntensityScore.effectiveBPM(156), 78, accuracy: 1e-9)
        XCTAssertEqual(IntensityScore.features(doubled).effectiveBPM, 84, accuracy: 1e-9)
        XCTAssertEqual(IntensityScore.features(doubled).tempo, 0, accuracy: 1e-9)
    }

    func testACalmPlaylistIsNotStretchedToFullScale() {
        let first = analysis(bpm: 100, beats: Array(repeating: beat(low: -28, mid: -24, high: -10, perc: -30), count: 4))
        let second = analysis(bpm: 108, beats: Array(repeating: beat(low: -26, mid: -22, high: -8, perc: -28), count: 4))
        let scores = IntensityScore.scores(analyses: [first, nil, second])
        XCTAssertEqual(scores[1], 0.5, accuracy: 1e-12)
        XCTAssertGreaterThan(scores[0], 0.05)
        XCTAssertLessThan(scores[0], 0.4)
        XCTAssertGreaterThan(scores[2], 0.05)
        XCTAssertLessThan(scores[2], 0.4)
        XCTAssertLessThan(abs(scores[0] - scores[2]), 0.2)
        XCTAssertEqual(scores[0], IntensityScore.features(first).absolute, accuracy: 1e-9)
        XCTAssertEqual(scores[2], IntensityScore.features(second).absolute, accuracy: 1e-9)
    }

    func testAWideGapKeepsOrderWithoutPretendingTheQuietSongIsSilence() {
        let quiet = analysis(bpm: 92, beats: Array(repeating: beat(low: -40, mid: -34, high: -8, perc: -42), count: 6))
        let hot = analysis(bpm: 126, beats: Array(repeating: beat(low: 6, mid: 0, high: -20, perc: 8), count: 6))
        let quietAbsolute = IntensityScore.features(quiet).absolute
        let hotAbsolute = IntensityScore.features(hot).absolute
        let scores = IntensityScore.scores(analyses: [quiet, hot])
        let width = hotAbsolute - quietAbsolute
        XCTAssertGreaterThan(width, IntensityScore.similarSpread)
        XCTAssertEqual(scores[0], IntensityScore.absoluteBlend * quietAbsolute, accuracy: 1e-9)
        XCTAssertEqual(
            scores[1],
            IntensityScore.absoluteBlend * hotAbsolute + IntensityScore.relativeBlend,
            accuracy: 1e-9
        )
        XCTAssertLessThan(scores[0], 0.2)
        XCTAssertGreaterThan(scores[1], 0.75)
        XCTAssertGreaterThan(scores[1], scores[0])
    }

    func testIdenticalSongsShareTheirAbsoluteLevel() {
        let song = analysis(bpm: 118, beats: Array(repeating: beat(low: -14, mid: -14, high: -4, perc: -14), count: 3))
        let absolute = IntensityScore.features(song).absolute
        let scores = IntensityScore.scores(analyses: [song, song, song])
        XCTAssertEqual(scores[0], absolute, accuracy: 1e-9)
        XCTAssertEqual(scores[1], absolute, accuracy: 1e-9)
        XCTAssertEqual(scores[2], absolute, accuracy: 1e-9)
        XCTAssertEqual(IntensityScore.scores(analyses: [nil, nil]), [0.5, 0.5])
    }

    func testDrumPortraitsRaiseAHeavyTrackAndNameTheFiddle() {
        let song = analysis(bpm: 124, beats: Array(repeating: beat(low: -16, mid: -16, high: -12, perc: -14), count: 4))
        let plain = IntensityScore.features(song).absolute
        let heavy = SongPortrait(bars: [
            bar(energy: 5, drum: 0.9, crest: 16, percussion: 5),
            bar(energy: 5, drum: 0.85, crest: 18, percussion: 4),
            bar(energy: 5, drum: 0.92, crest: 15, percussion: 5),
            bar(energy: 4, drum: 0.8, crest: 17, percussion: 4)
        ], keyName: "Am")
        let raised = IntensityScore.features(song, portrait: heavy)
        XCTAssertGreaterThan(raised.absolute, plain + 0.12)
        XCTAssertEqual(raised.loudnessDB, -9.75, accuracy: 1e-6)
        XCTAssertEqual(raised.tags, ["trommer"])
        let airy = SongPortrait(bars: [
            bar(energy: 2, drum: 0.02, crest: 6, percussion: 1, fiddle: 0.7, vocal: 0.1, tag: "melodi"),
            bar(energy: 2, drum: 0.01, crest: 5, percussion: 1, fiddle: 0.8, vocal: 0.0, tag: "melodi")
        ], keyName: "D")
        let facts = IntensityScore.facts(name: "Luft", analysis: analysis(bpm: 180, beats: [beat(low: -32, mid: -18, high: -8, perc: -30)]), portrait: airy)
        XCTAssertTrue(facts.contains("eff_bpm=90.0"))
        XCTAssertTrue(facts.contains("raw_bpm=180.0"))
        XCTAssertTrue(facts.contains("tags=fele,melodi"))
        XCTAssertTrue(facts.contains("name=Luft"))
        XCTAssertEqual(IntensityScore.facts(name: "Tom", analysis: nil, portrait: nil), "name=Tom | not_analysed=1")
    }

    func testCurvePassesThroughTheSetpointsAndStaysInsideTheRange() {
        let curve = IntensityCurve.calmPeakCalm
        XCTAssertEqual(curve.labels, ["Start", "17%", "33%", "Midt", "67%", "83%", "Slutt"])
        XCTAssertEqual(curve.value(at: 0), 0.2, accuracy: 1e-12)
        XCTAssertEqual(curve.value(at: 1), 0.2, accuracy: 1e-12)
        XCTAssertEqual(curve.value(at: curve.position(of: 3)), 0.95, accuracy: 1e-12)
        XCTAssertEqual(curve.value(at: 1.0 / 12.0), 0.25625, accuracy: 1e-12)
        for preset in [IntensityCurve.calmPeakCalm, .steadyBuild, .twoPeaks, .flat] {
            for step in 0...64 {
                let sample = preset.value(at: Double(step) / 64)
                XCTAssertGreaterThanOrEqual(sample, 0)
                XCTAssertLessThanOrEqual(sample, 1)
            }
        }
        let wild = IntensityCurve(values: [0, 1, 0, 1, 0])
        for step in 0...48 {
            let sample = wild.value(at: Double(step) / 48)
            XCTAssertGreaterThanOrEqual(sample, 0)
            XCTAssertLessThanOrEqual(sample, 1)
        }
        XCTAssertEqual(IntensityCurve.flat.value(at: 0.37), 0.5, accuracy: 1e-12)
    }

    func testResampleKeepsTheKnotsAndRejectsABadCount() {
        let curve = IntensityCurve.steadyBuild
        XCTAssertEqual(curve.resampled(count: 7).values, curve.values)
        let wider = curve.resampled(count: 9)
        XCTAssertEqual(wider.values.count, 9)
        XCTAssertEqual(wider.value(at: 0), curve.value(at: 0), accuracy: 1e-12)
        XCTAssertEqual(wider.value(at: 1), curve.value(at: 1), accuracy: 1e-12)
        let repaired = IntensityCurve(values: [2, -1])
        XCTAssertEqual(repaired.values, IntensityCurve.calmPeakCalm.values)
    }

    func testCurveRoundTripsThroughJSON() throws {
        let data = try JSONEncoder().encode(IntensityCurve.twoPeaks)
        let decoded = try JSONDecoder().decode(IntensityCurve.self, from: data)
        XCTAssertEqual(decoded, IntensityCurve.twoPeaks)
    }

    func testOrderingFollowsARisingCurveAndKeepsABetterOrder() {
        let songs = [
            IntensitySong(bpm: 120, intensity: 0.9),
            IntensitySong(bpm: 120, intensity: 0.2),
            IntensitySong(bpm: 120, intensity: 0.2),
            IntensitySong(bpm: 120, intensity: 0.1)
        ]
        let plan = IntensityPlanner.plan(songs: songs, curve: .steadyBuild, lockEnds: false)
        XCTAssertEqual(plan.order, [3, 2, 1, 0])
        let before = IntensityPlanner.assess(order: [0, 1, 2, 3], songs: songs, curve: .steadyBuild)
        XCTAssertGreaterThan(plan.fit.combined, before.combined)
        let again = IntensityPlanner.plan(
            songs: plan.order.map { songs[$0] },
            curve: .steadyBuild,
            lockEnds: false
        )
        XCTAssertEqual(again.order, [0, 1, 2, 3])
    }

    func testLockedEndsStayPut() {
        let songs = [
            IntensitySong(bpm: 120, intensity: 0.9),
            IntensitySong(bpm: 120, intensity: 0.2),
            IntensitySong(bpm: 120, intensity: 0.2),
            IntensitySong(bpm: 120, intensity: 0.1)
        ]
        let plan = IntensityPlanner.plan(songs: songs, curve: .steadyBuild, lockEnds: true)
        XCTAssertEqual(plan.order.first, 0)
        XCTAssertEqual(plan.order.last, 3)
        XCTAssertEqual(Set(plan.order), Set(0..<4))
    }

    func testTempoKeepsNeighboursCloseWhenIntensityIsFlat() {
        let songs = [
            IntensitySong(bpm: 100, intensity: 0.5),
            IntensitySong(bpm: 170, intensity: 0.5),
            IntensitySong(bpm: 102, intensity: 0.5)
        ]
        let plan = IntensityPlanner.plan(songs: songs, curve: .flat, lockEnds: false)
        XCTAssertEqual(plan.order, [0, 2, 1])
        let matched = IntensityPlanner.assess(order: [0, 1], songs: [
            IntensitySong(bpm: 120, intensity: 0),
            IntensitySong(bpm: 120, intensity: 1)
        ], curve: .flat)
        XCTAssertEqual(matched.percent, 65)
    }

    func testALongPlaylistStaysAPermutationAndDoesNotGetWorse() {
        let songs = (0..<40).map { index in
            IntensitySong(bpm: 96 + Double(index % 9) * 2, intensity: Double((index * 17) % 100) / 100)
        }
        let plan = IntensityPlanner.plan(songs: songs, curve: .twoPeaks, lockEnds: true)
        XCTAssertEqual(plan.order.count, 40)
        XCTAssertEqual(Set(plan.order), Set(0..<40))
        XCTAssertEqual(plan.order.first, 0)
        XCTAssertEqual(plan.order.last, 39)
        let before = IntensityPlanner.assess(order: Array(0..<40), songs: songs, curve: .twoPeaks)
        XCTAssertGreaterThanOrEqual(plan.fit.combined + 1e-9, before.combined)
        XCTAssertGreaterThanOrEqual(plan.fit.percent, 0)
        XCTAssertLessThanOrEqual(plan.fit.percent, 100)
        let repeated = IntensityPlanner.plan(songs: songs, curve: .twoPeaks, lockEnds: true)
        XCTAssertEqual(repeated, plan)
    }

    private func beat(low: Double, mid: Double, high: Double, perc: Double, air: Double? = nil) -> BeatMeasurement {
        BeatMeasurement(
            index: 0,
            harmonic200to1500: mid,
            percussive200to1500: perc,
            melodic300to4000: mid,
            harmonic1500to4000: high,
            harmonic4000to12000: air ?? high,
            percussive200to4000: perc,
            low20to150: low
        )
    }

    private func bar(
        energy: Int,
        drum: Double,
        crest: Double,
        percussion: Int,
        fiddle: Double = 0,
        vocal: Double = 0,
        tag: String = ""
    ) -> BarPortrait {
        BarPortrait(
            index: 0,
            startBeat: 0,
            start: 0,
            energy: energy,
            bands: [Int](repeating: 0, count: 7),
            tonality: 0,
            centroidHz: 0,
            pitchClass: 0,
            keyName: "C",
            width: 0,
            correlation: 1,
            balance: 0,
            crestDB: crest,
            plrDB: 0,
            percussion: percussion,
            vocal: vocal,
            tag: tag,
            drumScore: drum,
            fiddleScore: fiddle
        )
    }

    private func analysis(bpm: Double, beats: [BeatMeasurement]) -> SongAnalysis {
        SongAnalysis(
            grid: BeatGrid(
                sampleRate: 48_000,
                bpm: bpm,
                period: 60 / bpm,
                c0: 0,
                indices: beats.indices.map { $0 },
                times: [],
                downbeatMod4: 0,
                phraseOffset: 0,
                residualMilliseconds: 0
            ),
            measurements: beats
        )
    }
}
