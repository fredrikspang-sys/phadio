import XCTest
import BeatmatchRB
@testable import BeatmatchEngine

final class RampTests: XCTestCase {
    func testRampMatchesApprovedV7Times() {
        let start = 62.611979166666664
        let periodA = 0.8696107893295427
        let periodB = 0.8569254090327119
        let expected: [Int: Double] = [
            0: 62.611979166666664,
            8: 69.56331562727449,
            16: 76.48769565425602,
            24: 83.37560521298326,
            32: 90.23655834046274,
            40: 97.09196161272443,
            48: 103.94736488498613,
        ]
        for (beat, time) in expected {
            let got = RampClock.outputTime(
                beat: beat,
                loopStart: start,
                periodA: periodA,
                periodB: periodB,
                rampBeats: 32
            )
            XCTAssertEqual(got, time, accuracy: 1e-6, "beat \(beat)")
        }
        let ramp = RampClock.outputTime(beat: 32, loopStart: start, periodA: periodA, periodB: periodB, rampBeats: 32) - start
        XCTAssertEqual(ramp, 32 * (periodA + periodB) / 2, accuracy: 1e-5)
        let after = RampClock.outputTime(beat: 48, loopStart: start, periodA: periodA, periodB: periodB, rampBeats: 32)
        let before = RampClock.outputTime(beat: 47, loopStart: start, periodA: periodA, periodB: periodB, rampBeats: 32)
        XCTAssertEqual(after - before, periodB, accuracy: 1e-9)
    }

    func testTimeMapIsStrictAndMatchesV7Handoff() throws {
        let periodA = 0.8696107893295427
        let periodB = 0.8569254090327119
        let start = 62.611979166666664
        let c0 = start - 188 * periodA
        let sr = 48_000.0
        let aGrid = BeatGrid(
            sampleRate: sr, bpm: 60 / periodA, period: periodA, c0: c0,
            indices: Array(0..<220), times: (0..<220).map { c0 + Double($0) * periodA },
            downbeatMod4: 0, phraseOffset: 4, residualMilliseconds: 0
        )
        let bGrid = BeatGrid(
            sampleRate: sr, bpm: 60 / periodB, period: periodB, c0: 0,
            indices: Array(0..<80), times: (0..<80).map { Double($0) * periodB },
            downbeatMod4: 0, phraseOffset: 0, residualMilliseconds: 0
        )
        let geometry = try GeometryBuilder.build(
            sampleRate: sr,
            aGrid: aGrid,
            bGrid: bGrid,
            aFrames: 4_000_000,
            bFrames: 2_000_000,
            aStart: 0,
            loopStartBeat: 188,
            loopBeats: 8,
            rampBeats: 32,
            entryBeat: 0,
            cutStartBeat: 3,
            cutEndBeat: 4,
            swapBeat: 16,
            bShiftSamples: 0,
            lowHz: 200,
            highHz: 4000,
            aFaderDB: -2.5,
            bGainDB: 0,
            ceilingDBTP: -1
        )
        XCTAssertEqual(geometry.nBExact, 4_994_664)
        XCTAssertEqual(geometry.tB0, 90.23655834046274, accuracy: 1e-6)
        XCTAssertEqual(geometry.tSwap, 103.94736488498613, accuracy: 1e-6)
        XCTAssertGreaterThanOrEqual(geometry.map.count, 60)
        XCTAssertEqual(geometry.map.first?.inputFrame, 0)
        XCTAssertEqual(geometry.map.first?.outputFrame, 0)
        for pair in zip(geometry.map, geometry.map.dropFirst()) {
            XCTAssertGreaterThan(pair.1.inputFrame, pair.0.inputFrame)
            XCTAssertGreaterThan(pair.1.outputFrame, pair.0.outputFrame)
        }
        let ratio = Double(geometry.map.last!.outputFrame) / Double(geometry.map.last!.inputFrame)
        XCTAssertEqual(geometry.overallRatio, ratio, accuracy: 1e-12)
    }
}

final class LoopTests: XCTestCase {
    func testApprovedLogPicksA188AndRefusesB() throws {
        let url = Bundle.module.url(forResource: "loop_detect", withExtension: "log", subdirectory: "Fixtures")
            ?? Bundle.module.url(forResource: "loop_detect", withExtension: "log")
        let text = try String(contentsOf: try XCTUnwrap(url), encoding: .utf8)
        let sections = text.components(separatedBy: "== ").filter { !$0.isEmpty }
        let a = try XCTUnwrap(sections.first { $0.hasPrefix("A ") })
        let b = try XCTUnwrap(sections.first { $0.hasPrefix("B ") })
        let aBeats = classified(a)
        let bBeats = classified(b)
        let preferred = LoopDetector.pick(beats: aBeats, downbeatMod4: 0, phraseOffset: 4)
        XCTAssertEqual(preferred?.startBeat, 188)
        XCTAssertEqual(preferred?.lengthBeats, 8)
        XCTAssertEqual(preferred?.clean, true)
        XCTAssertEqual(preferred?.onPreferredPhrase, true)
        let otherPhase = LoopDetector.pick(beats: aBeats, downbeatMod4: 0, phraseOffset: 0)
        XCTAssertEqual(otherPhase?.startBeat, 188)
        XCTAssertEqual(otherPhase?.lengthBeats, 8)
        XCTAssertEqual(otherPhase?.onPreferredPhrase, false)
        XCTAssertNil(LoopDetector.pick(beats: bBeats, downbeatMod4: 0, phraseOffset: 0))
    }

    func testLongerCleanLoopWinsAndMelodicTieBreaks() {
        var beats: [ClassifiedBeat] = []
        for index in 0..<32 {
            let clean = (index >= 4 && index < 20) || (index >= 24 && index < 32)
            let melodic = index >= 24 ? 10.0 : 30.0
            beats.append(ClassifiedBeat(
                index: index,
                tonality: clean ? -4 : 12,
                melodic: melodic,
                low: -10,
                tonal: !clean,
                rhythmPresent: true
            ))
        }
        let pick = LoopDetector.pick(beats: beats, downbeatMod4: 0, phraseOffset: 0)
        XCTAssertEqual(pick?.startBeat, 4)
        XCTAssertEqual(pick?.lengthBeats, 16)
        let onlyShort = LoopDetector.pick(beats: beats, downbeatMod4: 0, phraseOffset: 0, allowedLengths: [8])
        XCTAssertEqual(onlyShort?.startBeat, 24)
        XCTAssertEqual(onlyShort?.lengthBeats, 8)
    }

    func testNoCleanLoopIsARefusal() {
        let beats = (0..<24).map {
            ClassifiedBeat(index: $0, tonality: 10, melodic: 40, low: -8, tonal: true, rhythmPresent: true)
        }
        let grid = regularGrid(beats: 24, period: 0.5, rate: 48_000)
        let plan = TransitionPlanner.plan(
            outgoing: beats,
            incoming: beats,
            outgoingGrid: grid,
            incomingGrid: grid,
            parameters: .v7
        )
        XCTAssertTrue(plan.refused)
        XCTAssertTrue(plan.refusal?.contains("No clean rhythm-only") == true)
    }

    func testBassSwapPrefersEarlyAlignedDownbeatOverLoudnessMatch() {
        // Loop A has bass beats on positions 0 and 2 of each bar (at -10 dB).
        // B has a bass hole at beat 8..11, an early aligned bar at beat 12..15 (quieter at -18 dB,
        // same positions 0 and 2), and a late bar at beat 64..67 matching A's loudness (-10 dB).
        // Automatic swap must pick the early aligned bar (12), not the late loudness match (64).
        var beats: [ClassifiedBeat] = []
        for index in 0..<80 {
            let pos = index % 4
            let low: Double
            if index >= 8 && index < 12 {
                low = -40.0
            } else if index >= 64 && index < 68 {
                low = (pos == 0 || pos == 2) ? -10.0 : -24.0
            } else {
                low = (pos == 0 || pos == 2) ? -18.0 : -32.0
            }
            beats.append(ClassifiedBeat(index: index, tonality: 0, melodic: 0, low: low, tonal: false, rhythmPresent: true))
        }
        let loop = (0..<8).map { index -> ClassifiedBeat in
            let pos = index % 4
            let low = (pos == 0 || pos == 2) ? -10.0 : -24.0
            return ClassifiedBeat(index: index, tonality: -4, melodic: 0, low: low, tonal: false, rhythmPresent: true)
        }
        let chosen = BassSwap.choose(
            beats: beats,
            loopBeats: loop,
            entryBeat: 0,
            earliestBeat: 8,
            downbeatMod4: 0,
            latestBeat: 76,
            loopStartBeat: 0,
            rampBeats: 32
        )
        XCTAssertEqual(chosen?.beat, 12)
        XCTAssertEqual(chosen?.compromised, false)
    }

    func testMelodicCutFinishesBeforeTheFirstTonalBeat() {
        XCTAssertEqual(MelodicCut.window(firstTonalBeat: 5).start, 3)
        XCTAssertEqual(MelodicCut.window(firstTonalBeat: 5).end, 4)
        XCTAssertFalse(MelodicCut.window(firstTonalBeat: 5).melodyStartsImmediately)
        XCTAssertTrue(MelodicCut.window(firstTonalBeat: 1).melodyStartsImmediately)
    }

    private func classified(_ section: String) -> [ClassifiedBeat] {
        var beats: [ClassifiedBeat] = []
        for token in section.split(whereSeparator: { $0 == " " || $0 == "\n" }) {
            guard let colon = token.firstIndex(of: ":") else { continue }
            let head = token[..<colon]
            guard let index = Int(head), head.allSatisfy(\.isNumber) else { continue }
            var tail = token[token.index(after: colon)...]
            let tonal = tail.last == "T"
            if tonal { tail.removeLast() }
            guard let tonality = Double(tail) else { continue }
            beats.append(ClassifiedBeat(
                index: index,
                tonality: tonality,
                melodic: 0,
                low: 0,
                tonal: tonal,
                rhythmPresent: true
            ))
        }
        return beats
    }
}

final class GridTests: XCTestCase {
    func testFFTImpulseAndRoundTrip() {
        let n = 32
        var re = [Double](repeating: 0, count: n)
        let im = [Double](repeating: 0, count: n)
        re[0] = 1
        let spec = PortableFFT.forward(real: re, imag: im)
        for i in 0..<n {
            XCTAssertEqual(spec.real[i], 1, accuracy: 1e-8, "bin \(i)")
            XCTAssertEqual(spec.imag[i], 0, accuracy: 1e-8, "bin \(i)")
        }
        var tone = [Double](repeating: 0, count: n)
        for i in 0..<n { tone[i] = sin(2 * Double.pi * 3 * Double(i) / Double(n)) }
        let forward = PortableFFT.forward(real: tone, imag: im)
        let back = PortableFFT.inverse(real: forward.real, imag: forward.imag)
        for i in 0..<n {
            XCTAssertEqual(back.real[i], tone[i], accuracy: 1e-8)
            XCTAssertEqual(back.imag[i], 0, accuracy: 1e-8)
        }
    }

    func testClicksLandOnAHalfSecondGrid() {
        let sr = 16_000.0
        let count = Int(8.4 * sr)
        var mono = [Double](repeating: 0, count: count)
        for beat in 0..<16 {
            let time = 0.2 + Double(beat) * 0.5
            let downbeat = beat % 4 == 0
            addClick(&mono, sampleRate: sr, time: time, frequency: downbeat ? 70 : 1800, amplitude: downbeat ? 0.9 : 0.4)
        }
        let grid = BeatTracker.track(mono: mono, sampleRate: sr)
        XCTAssertNotNil(grid)
        guard let grid else { return }
        XCTAssertEqual(grid.period, 0.5, accuracy: 0.02, "BPM came out \(grid.bpm)")
        for time in grid.times {
            let nearest = (time - 0.2) / 0.5
            let error = abs(nearest - nearest.rounded()) * 0.5
            XCTAssertLessThan(error, 0.02, "beat at \(time)")
        }
        var strongError = 0.0
        var strongCount = 0
        for i in grid.indices.indices where positiveMod(grid.indices[i], 4) == grid.downbeatMod4 {
            let phase = (grid.times[i] - 0.2).truncatingRemainder(dividingBy: 2)
            let wrapped = phase < 0 ? phase + 2 : phase
            let distance = min(wrapped, 2 - wrapped)
            strongError += distance
            strongCount += 1
        }
        XCTAssertGreaterThan(strongCount, 0)
        XCTAssertLessThan(strongError / Double(strongCount), 0.04)
    }

    func testRobustLineRejectsAnOutlier() {
        let x = (0..<10).map(Double.init)
        var y = x.map { 0.5 * $0 + 1 }
        y[7] += 5
        let fit = BeatTracker.robustLine(x: x, y: y, threshold: 0.2)
        XCTAssertEqual(fit.slope, 0.5, accuracy: 1e-9)
        XCTAssertEqual(fit.intercept, 1, accuracy: 1e-9)
        XCTAssertFalse(fit.inliers[7])
    }

    func testPercentileMatchesLinearRank() {
        XCTAssertEqual(Math.percentile([0, 10, 20, 30], 50), 15, accuracy: 1e-12)
        XCTAssertEqual(Math.percentile([4], 90), 4, accuracy: 1e-12)
    }

    private func addClick(_ mono: inout [Double], sampleRate: Double, time: Double, frequency: Double, amplitude: Double) {
        let start = Int(time * sampleRate)
        let length = Int(0.04 * sampleRate)
        for i in 0..<length where start + i < mono.count {
            let envelope = exp(-Double(i) / (0.005 * sampleRate))
            mono[start + i] += amplitude * sin(2 * Double.pi * frequency * Double(i) / sampleRate) * envelope
        }
    }
}

final class CrossoverTests: XCTestCase {
    func testLR24IsMinus6dBAtCutoffAndReconstructs() {
        let sr = 48_000.0
        let input = sine(frequency: 1000, sampleRate: sr, seconds: 1.2)
        let low = Crossover.lowpassLR24(input, fc: 1000, sampleRate: sr)
        let ratio = rms(low, sampleRate: sr) / rms(input, sampleRate: sr)
        XCTAssertEqual(20 * log10(ratio), -6, accuracy: 0.6)
        let split = Crossover.splitLowRest(input, fc: 1000, sampleRate: sr)
        for i in 0..<input.count {
            XCTAssertEqual(split.low[i] + split.rest[i], input[i], accuracy: 1e-8)
        }
    }

    func testCrossoverIsZeroPhaseAndFallsOff() {
        let sr = 48_000.0
        let input = sine(frequency: 200, sampleRate: sr, seconds: 1.0)
        let low = Crossover.lowpassLR24(input, fc: 1000, sampleRate: sr)
        var bestLag = 0
        var best = -Double.greatestFiniteMagnitude
        let margin = Int(0.2 * sr)
        for lag in -8...8 {
            var dot = 0.0
            var i = margin
            while i < input.count - margin {
                let j = i + lag
                if j >= margin && j < low.count - margin { dot += input[i] * low[j] }
                i += 8
            }
            if dot > best {
                best = dot
                bestLag = lag
            }
        }
        XCTAssertEqual(bestLag, 0)
        let high = sine(frequency: 4000, sampleRate: sr, seconds: 1.0)
        let attenuated = Crossover.lowpassLR24(high, fc: 1000, sampleRate: sr)
        let drop = 20 * log10(rms(attenuated, sampleRate: sr) / rms(high, sampleRate: sr))
        XCTAssertLessThan(drop, -36)
    }

    func testThreeBandSplitSumsToTheInput() {
        let sr = 48_000.0
        var input = [Double](repeating: 0, count: Int(sr))
        for i in 0..<input.count {
            let t = Double(i) / sr
            input[i] = 0.2 * sin(2 * Double.pi * 80 * t) + 0.2 * sin(2 * Double.pi * 1000 * t) + 0.2 * sin(2 * Double.pi * 6000 * t)
        }
        let bands = Crossover.splitThree(input, lowHz: 200, highHz: 4000, sampleRate: sr)
        for i in 0..<input.count {
            XCTAssertEqual(bands.low[i] + bands.mid[i] + bands.high[i], input[i], accuracy: 1e-8)
        }
    }

    func testHPSSSendsASineToTheHarmonicLayer() {
        let sr = 16_000.0
        let tone = sine(frequency: 440, sampleRate: sr, seconds: 1.0)
        var noise = [Double](repeating: 0, count: tone.count)
        var state: UInt64 = 99
        for i in 0..<noise.count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let unit = Double((state >> 11) & ((1 << 53) - 1)) / Double(1 << 53)
            noise[i] = unit * 2 - 1
        }
        var clicks = [Double](repeating: 0, count: tone.count)
        for i in stride(from: 0, to: clicks.count, by: 1600) { clicks[i] = 1 }
        let stft = STFT(nFFT: 2048, hop: 512)
        let toneSplit = HPSS.separate(stft.analyze(tone), margin: 2, power: 2, kernel: 31)
        let noiseSplit = HPSS.separate(stft.analyze(noise), margin: 2, power: 2, kernel: 31)
        let clickSplit = HPSS.separate(stft.analyze(clicks), margin: 2, power: 2, kernel: 31)
        XCTAssertGreaterThan(energy(toneSplit.harmonic), energy(toneSplit.percussive))
        XCTAssertGreaterThan(energy(noiseSplit.percussive), energy(noiseSplit.harmonic) * 0.5)
        XCTAssertGreaterThan(energy(clickSplit.percussive), energy(clickSplit.harmonic))
    }

    func testConstantTruePeakStaysNearTheSample() {
        let constant = [Double](repeating: 0.5, count: 2000)
        let peak = TruePeak.peak(constant)
        XCTAssertGreaterThanOrEqual(peak, 0.5)
        XCTAssertLessThan(peak, 0.53)
    }

    private func sine(frequency: Double, sampleRate: Double, seconds: Double) -> [Double] {
        let count = Int(seconds * sampleRate)
        return (0..<count).map { sin(2 * Double.pi * frequency * Double($0) / sampleRate) }
    }

    private func rms(_ x: [Double], sampleRate: Double) -> Double {
        let margin = Int(0.25 * sampleRate)
        return Math.rms(Array(x[margin..<(x.count - margin)]))
    }

    private func energy(_ spectrum: ComplexSpectrum) -> Double {
        var sum = 0.0
        for i in 0..<spectrum.real.count { sum += spectrum.power(i / spectrum.bins, i % spectrum.bins) }
        return sum
    }
}

final class DitherTests: XCTestCase {
    func testWeightZeroIsIdentityForInt16() {
        for value in stride(from: -32768, through: 32767, by: 64) {
            let sample = Double(value) / 32768.0
            XCTAssertEqual(Dither.quantize(sample: sample, dither: 0.9, weight: 0), Int16(value))
            XCTAssertEqual(Dither.quantize(sample: sample, dither: -0.9, weight: 0), Int16(value))
        }
        XCTAssertEqual(Dither.quantize(sample: -1, dither: 0.2, weight: 0), -32768)
        XCTAssertEqual(Dither.quantize(sample: Double(32767) / 32768, dither: -0.4, weight: 0), 32767)
    }

    func testWeightOneCanChangeASampleAndTheSeedRepeats() {
        let sample = Double(-12345) / 32768.0
        var noise = TPDFNoise(seed: 20261217)
        var changed = false
        for _ in 0..<32 {
            if Dither.quantize(sample: sample, dither: noise.sample(), weight: 1) != -12345 {
                changed = true
            }
        }
        XCTAssertTrue(changed)
        var again = TPDFNoise(seed: 20261217)
        noise = TPDFNoise(seed: 20261217)
        for _ in 0..<8 {
            XCTAssertEqual(noise.sample(), again.sample())
        }
    }

    func testDitherWeightIsOnlyOnTheProcessedRamps() {
        XCTAssertEqual(Dither.weight(frame: 0, rampInEnd: 1000, rampOutStart: 5000, ramp: 100, extraFadeStart: nil), 0)
        XCTAssertEqual(Dither.weight(frame: 2000, rampInEnd: 1000, rampOutStart: 5000, ramp: 100, extraFadeStart: nil), 1)
        XCTAssertEqual(Dither.weight(frame: 5300, rampInEnd: 1000, rampOutStart: 5000, ramp: 100, extraFadeStart: nil), 0)
    }
}

final class WAVTests: XCTestCase {
    func testRoundTripAndAJunkChunk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("beatmatch-roundtrip.wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let left: [Int16] = [0, -1, 32767, -32768, 1234]
        let right: [Int16] = [5, -6, 7, -8, 9]
        try WAV.write(url, left: left, right: right, sampleRate: 48_000)
        let read = try WAV.read(url)
        XCTAssertEqual(read.left, left)
        XCTAssertEqual(read.right, right)
        XCTAssertEqual(read.sampleRate, 48_000)

        var junk = Data()
        junk.append(contentsOf: [UInt8]("RIFF".utf8))
        append32(&junk, 4 + 8 + 16 + 8 + 4 + 8 + 8 + 4)
        junk.append(contentsOf: [UInt8]("WAVE".utf8))
        junk.append(contentsOf: [UInt8]("JUNK".utf8))
        append32(&junk, 4)
        junk.append(contentsOf: [0, 1, 2, 3])
        junk.append(contentsOf: [UInt8]("fmt ".utf8))
        append32(&junk, 16)
        append16(&junk, 1)
        append16(&junk, 1)
        append32(&junk, 48_000)
        append32(&junk, 96_000)
        append16(&junk, 2)
        append16(&junk, 16)
        junk.append(contentsOf: [UInt8]("data".utf8))
        append32(&junk, 4)
        append16(&junk, 111)
        append16(&junk, 222)
        let mono = try WAV.read(junk, name: "mono.wav")
        XCTAssertEqual(mono.left, [111, 222])
        XCTAssertEqual(mono.right, [111, 222])
    }

    func testFloatWAVIsRejected() {
        var data = Data([UInt8]("RIFF".utf8))
        append32(&data, 36)
        data.append(contentsOf: [UInt8]("WAVEfmt ".utf8))
        append32(&data, 16)
        append16(&data, 3)
        append16(&data, 2)
        append32(&data, 48_000)
        append32(&data, 384_000)
        append16(&data, 8)
        append16(&data, 32)
        data.append(contentsOf: [UInt8]("data".utf8))
        append32(&data, 0)
        XCTAssertThrowsError(try WAV.read(data, name: "float.wav")) { error in
            let text = (error as? WAVError)?.description ?? String(describing: error)
            XCTAssertTrue(text.contains("16-bit"), text)
        }
    }

    private func append16(_ data: inout Data, _ value: UInt16) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private func append32(_ data: inout Data, _ value: UInt32) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}

final class MixTests: XCTestCase {
    func testUntouchedRegionsStayBitExactAndDitherStaysInTheRamp() throws {
        let sr = 16_000.0
        let a = song(sampleRate: sr, seconds: 6.2, frequency: 80, amplitude: 0.22, phase: 0.1)
        let b = song(sampleRate: sr, seconds: 5.0, frequency: 90, amplitude: 0.22, phase: 0.4)
        let aGrid = regularGrid(beats: 40, period: 0.25, rate: sr)
        let bGrid = regularGrid(beats: 40, period: 0.25, rate: sr)
        let parameters = TransitionParameters(rampBars: 2, bassSwapBeat: 8, aFaderDB: -2.5, bGainDB: 0, ceilingDBTP: -1)
        let analyses = [
            SongAnalysis(grid: aGrid, measurements: measurements(clean: 16..<24, count: 32)),
            SongAnalysis(grid: bGrid, measurements: measurements(clean: 0..<5, count: 36)),
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("beatmatch-mix.wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try WAVWriter(url: url, sampleRate: sr)
        let reports = try PlaylistRenderer.write(
            songs: [a, b],
            analyses: analyses,
            parameters: [parameters],
            stretcher: SilentStretcher(),
            to: writer
        )
        try writer.finish()
        let mixed = try WAV.read(url)
        let report = try XCTUnwrap(reports.first)
        XCTAssertEqual(report.plan.loop?.startBeat, 16)
        XCTAssertEqual(report.plan.loop?.lengthBeats, 8)
        XCTAssertEqual(report.plan.cutStartBeat, 3)
        XCTAssertEqual(report.plan.cutEndBeat, 4)
        XCTAssertFalse(report.plan.refused)
        let exact = report.span.aExactUntil
        XCTAssertGreaterThan(exact, 8_000)
        for i in 0..<exact {
            XCTAssertEqual(mixed.left[i], a.left[i], "A left \(i)")
            XCTAssertEqual(mixed.right[i], a.right[i], "A right \(i)")
        }
        var flipped = 0
        let rampEnd = min(mixed.frameCount, exact + Int(0.05 * sr))
        for i in exact..<rampEnd where mixed.left[i] != a.left[i] || mixed.right[i] != a.right[i] {
            flipped += 1
        }
        XCTAssertGreaterThan(flipped, 10)
        let handoff = report.span.bHandoffSource
        let timeline = report.span.timelineFrames
        let fade = Int(0.05 * sr)
        XCTAssertLessThan(handoff, b.frameCount - fade)
        let tail = b.frameCount - fade - handoff
        for i in 0..<tail {
            XCTAssertEqual(mixed.left[timeline + i], b.left[handoff + i], "B left \(i)")
            XCTAssertEqual(mixed.right[timeline + i], b.right[handoff + i], "B right \(i)")
        }
        XCTAssertEqual(report.span.measurements.safetyGainDB, 0, accuracy: 0.05)
    }

    func testDifferentSampleRatesAreRefused() {
        let a = regularGrid(beats: 16, period: 0.5, rate: 48_000)
        let b = regularGrid(beats: 16, period: 0.5, rate: 44_100)
        let beats = (0..<16).map {
            ClassifiedBeat(index: $0, tonality: -8, melodic: 0, low: -10, tonal: false, rhythmPresent: true)
        }
        let plan = TransitionPlanner.plan(outgoing: beats, incoming: beats, outgoingGrid: a, incomingGrid: b, parameters: .v7)
        XCTAssertTrue(plan.refused)
        XCTAssertTrue(plan.refusal?.contains("sample rate") == true)
    }

    func testSeamUsesARaisedCosineMicroFade() throws {
        let sr = 16_000.0
        let grid = regularGrid(beats: 40, period: 0.25, rate: sr)
        let geometry = try GeometryBuilder.build(
            sampleRate: sr, aGrid: grid, bGrid: grid,
            aFrames: 200_000, bFrames: 200_000, aStart: 0,
            loopStartBeat: 16, loopBeats: 8, rampBeats: 8,
            entryBeat: 0, cutStartBeat: 3, cutEndBeat: 4, swapBeat: 8,
            bShiftSamples: 0, lowHz: 200, highHz: 4000,
            aFaderDB: 0, bGainDB: 0, ceilingDBTP: -1
        )
        var left = [Int16](repeating: 0, count: geometry.loopEndSample + 1000)
        var right = left
        for i in 0..<left.count {
            left[i] = Int16((i * 13) % 2000 - 1000)
            right[i] = Int16(clamping: 400 - (i % 50))
        }
        let assembled = LoopAssembler.assemble(aLeft: left, aRight: right, geometry: geometry)
        let h = LoopAssembler.crossfadeHalf(sampleRate: sr, loopLength: geometry.loopLength)
        XCTAssertGreaterThanOrEqual(h, Int((0.004 * sr).rounded()) - 1)
        let seam = geometry.loopEndSample - geometry.x0
        let i = h
        let u = (Double(i) + 0.5) / Double(2 * h)
        let wIn = 0.5 * (1 - cos(Double.pi * u))
        let wOut = 1 - wIn
        let natural = geometry.loopEndSample
        let looped = geometry.loopStartSample
        let expected = Double(left[natural]) / 32768 * wOut + Double(left[looped]) / 32768 * wIn
        XCTAssertEqual(assembled.left[seam - h + i], expected, accuracy: 1e-12)
        XCTAssertEqual(wIn + wOut, 1, accuracy: 1e-12)
        let outside = seam - h - 1
        let fileIndex = geometry.x0 + outside
        XCTAssertEqual(assembled.left[outside], Double(left[fileIndex]) / 32768, accuracy: 1e-12)
    }

    func testLoopSeamFadesWhenTheLoopEndsAtTheFile() throws {
        let sr = 16_000.0
        let grid = regularGrid(beats: 40, period: 0.25, rate: sr)
        let probe = try GeometryBuilder.build(
            sampleRate: sr, aGrid: grid, bGrid: grid,
            aFrames: 200_000, bFrames: 200_000, aStart: 0,
            loopStartBeat: 16, loopBeats: 8, rampBeats: 8,
            entryBeat: 0, cutStartBeat: 3, cutEndBeat: 4, swapBeat: 8,
            bShiftSamples: 0, lowHz: 200, highHz: 4000,
            aFaderDB: 0, bGainDB: 0, ceilingDBTP: -1
        )
        let geometry = try GeometryBuilder.build(
            sampleRate: sr, aGrid: grid, bGrid: grid,
            aFrames: probe.loopEndSample, bFrames: 200_000, aStart: 0,
            loopStartBeat: 16, loopBeats: 8, rampBeats: 8,
            entryBeat: 0, cutStartBeat: 3, cutEndBeat: 4, swapBeat: 8,
            bShiftSamples: 0, lowHz: 200, highHz: 4000,
            aFaderDB: 0, bGainDB: 0, ceilingDBTP: -1
        )
        XCTAssertEqual(geometry.loopEndSample, probe.loopEndSample)
        var left = [Int16](repeating: 0, count: geometry.loopEndSample)
        var right = left
        let h = LoopAssembler.crossfadeHalf(sampleRate: sr, loopLength: geometry.loopLength)
        left[geometry.loopStartSample] = 16_000
        right[geometry.loopStartSample] = 16_000
        let before = geometry.loopEndSample - h - 1
        left[before] = -12_000
        right[before] = -12_000
        let assembled = LoopAssembler.assemble(aLeft: left, aRight: right, geometry: geometry)
        let seam = geometry.loopEndSample - geometry.x0
        let u = (Double(h) + 0.5) / Double(2 * h)
        let wIn = 0.5 * (1 - cos(Double.pi * u))
        let expected = Double(16_000) / 32768 * wIn
        XCTAssertEqual(assembled.left[seam], expected, accuracy: 1e-12)
        XCTAssertNotEqual(assembled.left[seam], Double(16_000) / 32768, accuracy: 1e-6)
        let outside = seam - h - 1
        XCTAssertEqual(assembled.left[outside], Double(-12_000) / 32768, accuracy: 1e-12)
    }

    func testAlignmentShiftsByTheImpulseOffset() {
        let sr = 48_000.0
        let count = Int(3 * sr)
        var a = [Double](repeating: 0, count: count)
        var b = [Double](repeating: 0, count: count)
        let times = [0.5, 1.0, 1.5, 2.0, 2.5]
        for time in times {
            let aSample = Int(time * sr) + 10
            let bSample = Int(time * sr)
            a[aSample] = 0.8
            b[bSample] = 0.8
        }
        let shift = OnsetAlignment.sampleShift(
            aMono: a, aSampleRate: sr, aBeatTimes: times,
            bMono: b, bSampleRate: sr, bBeatTimes: times
        )
        XCTAssertLessThanOrEqual(abs(shift.samples - 10), 1)
        XCTAssertFalse(shift.clamped)
    }

    private func song(sampleRate: Double, seconds: Double, frequency: Double, amplitude: Double, phase: Double) -> SongAudio {
        let count = Int(seconds * sampleRate)
        var left = [Int16](repeating: 0, count: count)
        var right = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let sample = sin(2 * Double.pi * frequency * t + phase) * amplitude
            let other = sin(2 * Double.pi * frequency * 1.01 * t + phase) * amplitude * 0.5
            left[i] = Int16(max(-32767, min(32767, Int((sample * 32768).rounded()))))
            right[i] = Int16(max(-32767, min(32767, Int((other * 32768).rounded()))))
        }
        return SongAudio(sampleRate: sampleRate, left: left, right: right)
    }

    private func measurements(clean: Range<Int>, count: Int) -> [BeatMeasurement] {
        (0..<count).map { index in
            let quiet = clean.contains(index)
            return BeatMeasurement(
                index: index,
                harmonic200to1500: quiet ? -30 : 10,
                percussive200to1500: quiet ? -20 : -10,
                melodic300to4000: quiet ? -40 : 30,
                harmonic1500to4000: quiet ? -40 : 30,
                harmonic4000to12000: quiet ? -40 : 30,
                percussive200to4000: 10,
                low20to150: 10
            )
        }
    }
}

private struct SilentStretcher: TimeStretcher {
    func stretch(
        left: [Double],
        right: [Double],
        sampleRate: Double,
        map: [TimeMapPoint],
        overallRatio: Double
    ) throws -> StretchedBuffer {
        let count = max(1, Int((Double(left.count) * max(overallRatio, 0.05)).rounded()))
        return StretchedBuffer(
            left: [Double](repeating: 0, count: count),
            right: [Double](repeating: 0, count: count)
        )
    }
}

final class RubberBandTests: XCTestCase {
    func testVendoredLibraryRunsTheR3Engine() {
        XCTAssertEqual(bm_rubberband_available(), 1)
        XCTAssertEqual(String(cString: bm_rubberband_engine()), "R3")

        let sampleRate = 16_000.0
        let frames = 3200
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let sample = sin(2 * Float.pi * 220 * Float(i) / Float(sampleRate)) * 0.2
            left[i] = sample
            right[i] = sample
        }
        var outLeft: UnsafeMutablePointer<Float>?
        var outRight: UnsafeMutablePointer<Float>?
        var outFrames = 0
        var error = [CChar](repeating: 0, count: 512)
        let status = left.withUnsafeBufferPointer { leftBuf in
            right.withUnsafeBufferPointer { rightBuf in
                bm_rubberband_stretch(
                    leftBuf.baseAddress,
                    rightBuf.baseAddress,
                    frames,
                    sampleRate,
                    nil,
                    nil,
                    0,
                    1.25,
                    &outLeft,
                    &outRight,
                    &outFrames,
                    &error,
                    error.count
                )
            }
        }
        if status != 0 {
            XCTFail(String(cString: error))
        }
        XCTAssertGreaterThan(outFrames, frames)
        XCTAssertLessThan(outFrames, frames * 2)
        var peak: Float = 0
        if let outLeft {
            for i in 0..<outFrames {
                peak = max(peak, abs(outLeft[i]))
            }
            bm_rubberband_free(outLeft)
        }
        if let outRight {
            bm_rubberband_free(outRight)
        }
        XCTAssertGreaterThan(peak, 0.01)
        XCTAssertLessThan(peak, 1)
    }
}

private func regularGrid(beats: Int, period: Double, rate: Double) -> BeatGrid {
    BeatGrid(
        sampleRate: rate,
        bpm: 60 / period,
        period: period,
        c0: 0,
        indices: Array(0..<beats),
        times: (0..<beats).map { Double($0) * period },
        downbeatMod4: 0,
        phraseOffset: 0,
        residualMilliseconds: 0
    )
}

private func positiveMod(_ value: Int, _ modulus: Int) -> Int {
    let m = value % modulus
    return m >= 0 ? m : m + modulus
}
