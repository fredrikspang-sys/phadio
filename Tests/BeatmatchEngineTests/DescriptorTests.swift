import XCTest
@testable import BeatmatchEngine

final class DescriptorTests: XCTestCase {
    func testSineLandsInItsBandAndCentroid() {
        let cases: [(Double, Int)] = [
            (40, 0),
            (110, 1),
            (320, 2),
            (1000, 3),
            (2500, 4),
            (6000, 5),
            (11000, 6)
        ]
        for (frequency, band) in cases {
            let tone = tone(frequency: frequency)
            let bar = BarAnalysis.analyze(left: tone.left, right: tone.right, sampleRate: 48_000)
            let winner = bar.bands.enumerated().max { $0.element < $1.element }?.offset
            XCTAssertEqual(winner, band, "\(frequency) Hz bands \(bar.bands)")
            XCTAssertGreaterThanOrEqual(bar.bands[band], 3, "\(frequency) Hz level \(bar.bands)")
            XCTAssertEqual(bar.centroidHz, frequency, accuracy: 40, "centroid \(bar.centroidHz)")
        }
    }

    func testChromaOfConcertA() {
        let tone = tone(frequency: 440)
        let bar = BarAnalysis.analyze(left: tone.left, right: tone.right, sampleRate: 48_000)
        XCTAssertEqual(bar.pitchClass, 9, "chroma \(bar.chroma)")
        XCTAssertEqual(KeyEstimate.pitchName(bar.pitchClass), "A")
    }

    func testKrumhanslProfiles() {
        var major = [Double](repeating: 0, count: 12)
        major[0] = 1
        major[4] = 1
        major[7] = 1
        let cMajor = KeyEstimate.estimate(major)
        XCTAssertEqual(cMajor.name, "C")
        XCTAssertFalse(cMajor.minor)

        var minor = [Double](repeating: 0, count: 12)
        minor[9] = 1
        minor[0] = 1
        minor[4] = 1
        let aMinor = KeyEstimate.estimate(minor)
        XCTAssertEqual(aMinor.name, "Am")
        XCTAssertTrue(aMinor.minor)

        XCTAssertTrue(KeyEstimate.compatible("C", "Am"))
        XCTAssertTrue(KeyEstimate.compatible("C", "G"))
        XCTAssertFalse(KeyEstimate.compatible("C", "F#"))
    }

    func testOutOfPhaseStereoIsNegativeAndWide() {
        let inverted = tone(frequency: 440, invertRight: true)
        let bar = BarAnalysis.analyze(left: inverted.left, right: inverted.right, sampleRate: 48_000)
        XCTAssertLessThan(bar.correlation, 0)
        XCTAssertGreaterThan(bar.width, 0.8)
        XCTAssertEqual(bar.balance, 0, accuracy: 0.05)

        let mono = tone(frequency: 440)
        let same = BarAnalysis.analyze(left: mono.left, right: mono.right, sampleRate: 48_000)
        XCTAssertGreaterThan(same.correlation, 0.9)
        XCTAssertLessThan(same.width, 0.2)
    }

    func testSineCrestIsAboutThreeDecibels() {
        let tone = tone(frequency: 1000, amplitude: 0.5)
        let bar = BarAnalysis.analyze(left: tone.left, right: tone.right, sampleRate: 48_000)
        XCTAssertEqual(bar.crestDB, 3.01, accuracy: 0.6)
        XCTAssertGreaterThanOrEqual(bar.energy, 4)
    }

    func testLineFormatAndRunLength() {
        let bar = sampleBar(index: 47, start: 83.4)
        let text = BarText.line(bar)
        XCTAssertEqual(
            text,
            "47|1:23.4|E3|S1 B4 Lm2 M1 Hm0 P0 A0|ton0.1|cen180|C|C|w0.30|c0.90|bal0.00|cr12|plr8|perc3|voc0.00|rytme"
        )
        var next = bar
        next.index = 48
        next.start = 85.4
        let merged = BarText.serialize([bar, next])
        XCTAssertTrue(merged.hasPrefix("47x2|1:23.4|"), merged)
        XCTAssertFalse(merged.contains("\n"))
        XCTAssertTrue(BarText.legend.contains("fasefeil"))
        XCTAssertTrue(BarText.legend.contains("Krumhansl"))
    }

    func testWindowShrinksToTheBudget() {
        let outgoing = (0..<40).map { sampleBar(index: $0, start: Double($0) * 2, energy: $0 % 6) }
        let incoming = (0..<40).map { sampleBar(index: $0, start: Double($0) * 2, energy: ($0 + 1) % 6) }
        let text = BarText.window(outgoing: outgoing, incoming: incoming, budget: 500, bars: 16)
        XCTAssertLessThanOrEqual(text.count, 500, text)
        let aLines = sectionLines(text, header: "A")
        XCTAssertLessThan(aLines, 16)
        XCTAssertGreaterThan(aLines, 0)
    }

    func testSuggestionIsClampedToTheRules() {
        let beats = (0..<40).map { classified($0, tonal: $0 >= 24) }
        let grid = beatGrid()
        var current = TransitionParameters.v7
        current.lowHz = 80
        current.bEntryBeat = 0
        let request = MixRequest(loopStartBeat: 3, loopBars: 1, rampBars: 0, cutFinishBeat: 40, bassSwapBeat: 25, order: [1, 0])
        let decision = SuggestionGate.decide(
            request: request,
            current: current,
            outgoingBeats: beats,
            incomingBeats: beats,
            outgoingGrid: grid,
            incomingGrid: grid,
            outgoingFrames: 2_000_000,
            incomingFrames: 2_000_000,
            songCount: 2
        )
        XCTAssertTrue(decision.accepted)
        XCTAssertEqual(decision.parameters.loopBars, 2)
        XCTAssertEqual(decision.parameters.loopStartBeat, 4)
        XCTAssertEqual(decision.parameters.rampBars, 1)
        XCTAssertEqual(decision.parameters.bEntryBeat, 0)
        XCTAssertEqual(decision.parameters.aCutFinishBeat, 23)
        XCTAssertEqual(decision.parameters.bassSwapBeat, 28)
        XCTAssertEqual(decision.parameters.lowHz, 200)
        XCTAssertTrue(decision.adjustments.contains { $0.reason == "not-2-or-4" })
        XCTAssertTrue(decision.adjustments.contains { $0.field == "cut" && $0.reason == "after-melody" })
        XCTAssertTrue(decision.adjustments.contains { $0.field == "swap" })
        XCTAssertEqual(decision.order, [1, 0])
        XCTAssertTrue(decision.orderAccepted)
        XCTAssertFalse(SuggestionGate.sanitizeOrder([0, 0], count: 2).accepted)
    }

    func testVocalAndTonalLoopsAreAcceptedInSuggestions() {
        let beats = (0..<40).map { classified($0, tonal: $0 >= 24) }
        let grid = beatGrid()
        var vocal: [Int: Double] = [:]
        for beat in 0..<16 { vocal[beat] = 0.8 }
        let vocalDecision = SuggestionGate.decide(
            request: MixRequest(loopStartBeat: 0, loopBars: 4, rampBars: 8, cutFinishBeat: 20, bassSwapBeat: 32),
            current: .v7,
            outgoingBeats: beats,
            incomingBeats: beats,
            outgoingGrid: grid,
            incomingGrid: grid,
            outgoingFrames: 2_000_000,
            incomingFrames: 2_000_000,
            vocalByBeat: vocal
        )
        XCTAssertTrue(vocalDecision.accepted)
        XCTAssertEqual(vocalDecision.parameters.loopStartBeat, 0)
        XCTAssertEqual(vocalDecision.parameters.loopBars, 4)
        XCTAssertFalse(vocalDecision.adjustments.contains { $0.field == "loop" })

        let tonalDecision = SuggestionGate.decide(
            request: MixRequest(loopStartBeat: 24, loopBars: 2, rampBars: 8, cutFinishBeat: 20, bassSwapBeat: 32),
            current: .v7,
            outgoingBeats: beats,
            incomingBeats: beats,
            outgoingGrid: grid,
            incomingGrid: grid,
            outgoingFrames: 2_000_000,
            incomingFrames: 2_000_000,
            vocalByBeat: vocal
        )
        XCTAssertTrue(tonalDecision.accepted)
        XCTAssertEqual(tonalDecision.parameters.loopStartBeat, 24)
        XCTAssertEqual(tonalDecision.parameters.loopBars, 2)
        XCTAssertFalse(tonalDecision.adjustments.contains { $0.field == "loop" })

        XCTAssertFalse(SuggestionGate.blocksLoop(meanTonality: 8, vocalProbability: nil))
        XCTAssertFalse(SuggestionGate.blocksLoop(meanTonality: 0, vocalProbability: 0.5))
        XCTAssertFalse(SuggestionGate.blocksLoop(meanTonality: 1, vocalProbability: 0.1))
    }

    func testTracklistStampsAndNotesStayUnbranded() {
        XCTAssertEqual(MixClock.stamp(0), "0:00")
        XCTAssertEqual(MixClock.stamp(65), "1:05")
        XCTAssertEqual(MixClock.stamp(3725), "1:02:05")
        let notes = ShowNotes.assemble(
            mood: "Et rom som holder pusten. 🔥",
            genre: "Sen elektronisk bue",
            history: "Vardøger laget dette. En natt uten hastverk.",
            names: ["First", "Second"],
            times: [0, 65]
        )
        XCTAssertFalse(notes.lowercased().contains("vard"))
        XCTAssertFalse(notes.contains("🔥"))
        XCTAssertTrue(notes.contains("0:00 First"))
        XCTAssertTrue(notes.contains("1:05 Second"))
        XCTAssertTrue(ShowNotes.fallback(names: ["A"], times: [0], language: "en").contains("0:00 A"))
    }

    func testQualityFlagsNameTheClash() {
        let loud = sampleBar(index: 0, start: 0, energy: 5, bands: [0, 5, 1, 0, 0, 0, 0], key: "C", correlation: -0.4, width: 0.05)
        let other = sampleBar(index: 0, start: 0, energy: 5, bands: [0, 5, 0, 0, 0, 0, 0], key: "F#", correlation: 0.2, width: 0.9)
        let plan = TransitionPlan(
            loop: nil, rampBeats: 32, entryBeat: 0, cutStartBeat: 8, cutEndBeat: 10,
            swapBeat: 16, swapCompromised: false, warnings: [], refused: false, refusal: nil
        )
        let report = QualityAudit.assess(
            outgoing: [loud],
            incoming: [other],
            outgoingKey: "C",
            incomingKey: "F#",
            plan: plan,
            outgoingGrid: beatGrid(bpm: 100),
            incomingGrid: beatGrid(bpm: 128),
            integratedOutgoing: -14,
            integratedIncoming: -8,
            truePeakDBTP: -0.2,
            firstTonalBeat: 4
        )
        let codes = Set(report.flags.map(\.code))
        XCTAssertTrue(codes.contains("band-clash"))
        XCTAssertTrue(report.flags.contains { $0.code == "band-clash" && $0.band == "B" })
        XCTAssertTrue(codes.contains("key-clash"))
        XCTAssertTrue(codes.contains("phase"))
        XCTAssertTrue(codes.contains("width-jump"))
        XCTAssertTrue(codes.contains("loudness-jump"))
        XCTAssertTrue(codes.contains("tempo"))
        XCTAssertTrue(codes.contains("melodic-overlap"))
        XCTAssertTrue(codes.contains("true-peak"))
        let norwegian = report.norwegianText(outgoing: "A", incoming: "B")
        XCTAssertTrue(norwegian.contains("Dobbel bass"))
        XCTAssertTrue(norwegian.contains("Faseproblem"))
        XCTAssertTrue(norwegian.contains("Ingen limiter"))
    }

    func testLoudnessRisesWithAmplitude() {
        let quiet = sine(frequency: 997, seconds: 2, amplitude: 0.01)
        let loud = sine(frequency: 997, seconds: 2, amplitude: 0.2)
        let quietLU = Loudness.integrated(left: quiet, right: quiet, sampleRate: 48_000)
        let loudLU = Loudness.integrated(left: loud, right: loud, sampleRate: 48_000)
        XCTAssertGreaterThan(loudLU, quietLU + 10)
        let silence = [Double](repeating: 0, count: 48_000)
        XCTAssertLessThan(Loudness.integrated(left: silence, right: silence, sampleRate: 48_000), -60)
        let reference = pow(10, -23.0 / 20.0)
        let nominal = sine(frequency: 997, seconds: 3, amplitude: reference)
        let lufs = Loudness.integrated(left: nominal, right: nominal, sampleRate: 48_000)
        XCTAssertEqual(lufs, -23, accuracy: 0.5, "measured \(lufs)")
    }

    func testWaveformPyramid() {
        let constant = [Int16](repeating: 16384, count: 2000)
        let pyramid = WaveformPyramid.build(left: constant, right: constant, sampleRate: 48_000)
        let level = pyramid.levels[0]
        XCTAssertEqual(level.maxL[0], 0.5, accuracy: 0.02)
        XCTAssertEqual(level.minL[0], 0.5, accuracy: 0.02)
        XCTAssertEqual(level.rms[0], 0.5, accuracy: 0.02)
        let silence = WaveformPyramid.build(left: [Int16](repeating: 0, count: 400), right: [Int16](repeating: 0, count: 400), sampleRate: 48_000)
        XCTAssertEqual(silence.levels[0].maxL[0], 0, accuracy: 0.001)
        var click = [Int16](repeating: 0, count: 400)
        click[10] = 32767
        let impulse = WaveformPyramid.build(left: click, right: click, sampleRate: 48_000)
        XCTAssertGreaterThan(impulse.levels[0].maxL.max() ?? 0, 0.9)
    }

    func testBriefStaysInsideTheBudgetAndOmitsSamples() {
        let bars = (0..<30).map { sampleBar(index: $0, start: Double($0), energy: $0 % 5) }
        let analysis = SongAnalysis(grid: beatGrid(beats: 16), measurements: [])
        let text = MixBrief.transition(
            outgoingName: "Alpha",
            incomingName: "Beta",
            outgoing: analysis,
            incoming: analysis,
            outgoingBars: bars,
            incomingBars: bars,
            outgoingKey: "Am",
            incomingKey: "C",
            parameters: .v7,
            characterBudget: 1800
        )
        XCTAssertLessThanOrEqual(text.count, 1800)
        XCTAssertTrue(text.contains("bpm"))
        XCTAssertTrue(text.contains("mask"))
        XCTAssertTrue(text.contains("Am"))
        XCTAssertFalse(text.contains("32767"))
        XCTAssertGreaterThan(MixBrief.estimatedTokens(text), 10)
    }

    func testDominantTimesUseTheBassSwap() throws {
        let cold = (0..<28).map { measurement($0, hot: false) }
        let hot = (28..<48).map { measurement($0, hot: true) }
        let analysis = SongAnalysis(grid: beatGrid(beats: 48, bpm: 120), measurements: cold + hot)
        let frames = [3_000_000, 3_000_000]
        let times = try MixClock.dominantSeconds(frameCounts: frames, analyses: [analysis, analysis], parameters: [.v7])
        XCTAssertEqual(times.count, 2)
        XCTAssertEqual(times[0], 0, accuracy: 0.001)
        XCTAssertGreaterThan(times[1], 5)
        XCTAssertEqual(MixClock.stamp(times[1]), MixClock.stamp(times[1]))
    }

    private func tone(frequency: Double, n: Int = 8192, amplitude: Double = 0.5, invertRight: Bool = false) -> (left: [Int16], right: [Int16]) {
        var left: [Int16] = []
        var right: [Int16] = []
        left.reserveCapacity(n)
        right.reserveCapacity(n)
        for i in 0..<n {
            let sample = sin(2 * Double.pi * frequency * Double(i) / 48_000) * amplitude
            let value = Int16(max(-32767, min(32767, (sample * 32767).rounded())))
            left.append(value)
            right.append(invertRight ? -value : value)
        }
        return (left, right)
    }

    private func sine(frequency: Double, seconds: Double, amplitude: Double) -> [Double] {
        let n = Int(seconds * 48_000)
        return (0..<n).map { i in
            sin(2 * Double.pi * frequency * Double(i) / 48_000) * amplitude
        }
    }

    private func sampleBar(
        index: Int,
        start: Double,
        energy: Int = 3,
        bands: [Int] = [1, 4, 2, 1, 0, 0, 0],
        key: String = "C",
        correlation: Double = 0.9,
        width: Double = 0.3,
        tonality: Double = 0.1,
        centroidHz: Double = 180
    ) -> BarPortrait {
        BarPortrait(
            index: index,
            startBeat: index * 4,
            start: start,
            energy: energy,
            bands: bands,
            tonality: tonality,
            centroidHz: centroidHz,
            pitchClass: 0,
            keyName: key,
            width: width,
            correlation: correlation,
            balance: 0,
            crestDB: 12,
            plrDB: 8,
            percussion: 3,
            vocal: 0,
            tag: energy <= 1 ? "stille" : "rytme"
        )
    }

    private func classified(_ index: Int, tonal: Bool) -> ClassifiedBeat {
        ClassifiedBeat(
            index: index,
            tonality: tonal ? 12 : -8,
            melodic: tonal ? 0 : -30,
            low: -12,
            tonal: tonal,
            rhythmPresent: true
        )
    }

    private func measurement(_ index: Int, hot: Bool) -> BeatMeasurement {
        BeatMeasurement(
            index: index,
            harmonic200to1500: -20,
            percussive200to1500: -8,
            melodic300to4000: hot ? 0 : -40,
            harmonic1500to4000: hot ? 0 : -40,
            harmonic4000to12000: hot ? 0 : -40,
            percussive200to4000: -6,
            low20to150: -8
        )
    }

    private func beatGrid(beats: Int = 40, bpm: Double = 120) -> BeatGrid {
        let period = 60 / bpm
        let indices = Array(0..<beats)
        return BeatGrid(
            sampleRate: 48_000,
            bpm: bpm,
            period: period,
            c0: 0,
            indices: indices,
            times: indices.map { Double($0) * period },
            downbeatMod4: 0,
            phraseOffset: 0,
            residualMilliseconds: 0
        )
    }

    private func sectionLines(_ text: String, header: String) -> Int {
        let rows = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = rows.firstIndex(of: header) else { return 0 }
        var count = 0
        for row in rows.dropFirst(start + 1) {
            if row == "A" || row == "B" { break }
            if !row.isEmpty { count += 1 }
        }
        return count
    }
}
