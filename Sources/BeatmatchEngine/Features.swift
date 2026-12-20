import Foundation

/// Per-beat band energies in dB, the raw measurements behind v7's tonality test.
/// Bands match loop_detect.py: harmonic vs percussive 200-1500 Hz, harmonic 300-4000 Hz,
/// harmonic 1.5-4 kHz, harmonic 4-12 kHz, percussive 200-4000 Hz, and harmonic 20-150 Hz.
public struct BeatMeasurement: Sendable, Equatable {
    public var index: Int
    public var harmonic200to1500: Double
    public var percussive200to1500: Double
    public var melodic300to4000: Double
    public var harmonic1500to4000: Double
    public var harmonic4000to12000: Double
    public var percussive200to4000: Double
    public var low20to150: Double

    public init(
        index: Int,
        harmonic200to1500: Double,
        percussive200to1500: Double,
        melodic300to4000: Double,
        harmonic1500to4000: Double,
        harmonic4000to12000: Double,
        percussive200to4000: Double,
        low20to150: Double
    ) {
        self.index = index
        self.harmonic200to1500 = harmonic200to1500
        self.percussive200to1500 = percussive200to1500
        self.melodic300to4000 = melodic300to4000
        self.harmonic1500to4000 = harmonic1500to4000
        self.harmonic4000to12000 = harmonic4000to12000
        self.percussive200to4000 = percussive200to4000
        self.low20to150 = low20to150
    }
}

public struct ClassifiedBeat: Sendable, Equatable {
    public var index: Int
    public var tonality: Double
    public var melodic: Double
    public var low: Double
    public var tonal: Bool
    public var rhythmPresent: Bool

    public init(index: Int, tonality: Double, melodic: Double, low: Double, tonal: Bool, rhythmPresent: Bool) {
        self.index = index
        self.tonality = tonality
        self.melodic = melodic
        self.low = low
        self.tonal = tonal
        self.rhythmPresent = rhythmPresent
    }
}

public struct ClassificationThresholds: Sendable, Equatable {
    /// A beat is tonal when harmonic-percussive energy in 200-1500 Hz exceeds this. v7 uses +6 dB.
    public var tonalityDB: Double
    /// Upper-mid harmonic energy within this many dB of the song's 75th percentile counts as melody.
    public var melodicMarginDB: Double
    /// Energy above 4 kHz within this many dB of the song's 75th percentile counts as melody.
    public var highMarginDB: Double

    public init(tonalityDB: Double = 6, melodicMarginDB: Double = 8, highMarginDB: Double = 12) {
        self.tonalityDB = tonalityDB
        self.melodicMarginDB = melodicMarginDB
        self.highMarginDB = highMarginDB
    }

    public static let v7 = ClassificationThresholds()
}

private final class ParallelResults<T>: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<T>
    let count: Int
    init(count: Int) {
        self.count = count
        self.pointer = .allocate(capacity: max(1, count))
    }
    deinit {
        pointer.deallocate()
    }
    func store(_ value: T, at index: Int) {
        pointer.advanced(by: index).initialize(to: value)
    }
    func collectAndDeinitialize() -> [T] {
        let arr = Array(UnsafeBufferPointer(start: pointer, count: count))
        pointer.deinitialize(count: count)
        return arr
    }
}

private final class ProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = 0
    private let total: Int
    private let callback: ((Int, Int) -> Void)?

    init(total: Int, callback: ((Int, Int) -> Void)?) {
        self.total = total
        self.callback = callback
    }

    func tick() {
        guard let callback else { return }
        lock.lock()
        completed += 1
        let done = completed
        if done % 4 == 0 {
            callback(done, total)
        }
        lock.unlock()
    }

    func finish() {
        guard let callback else { return }
        lock.lock()
        callback(total, total)
        lock.unlock()
    }
}

enum FeatureExtractor {
    /// Per-beat HPSS, same framing as loop_detect.py: each beat is cut with 0.5 s of context,
    /// separated with margin 2, then band energy is read from an 8192-point power STFT (hop 240)
    /// of the separated signals. Only frames falling inside the beat are transformed.
    static func measure(mono: [Double], sampleRate: Double, grid: BeatGrid, progress: ((Int, Int) -> Void)? = nil) -> [BeatMeasurement] {
        let indices = grid.indices
        let count = indices.count
        if count == 0 {
            progress?(0, 0)
            return []
        }
        let hpssSTFT = STFT(nFFT: 2048, hop: 512)
        let measureSTFT = STFT(nFFT: 8192, hop: 240)
        let frequencies = measureSTFT.frequencies(sampleRate: sampleRate)
        let bins20_150 = binRange(frequencies, 20, 150)
        let bins200_1500 = binRange(frequencies, 200, 1500)
        let bins300_4000 = binRange(frequencies, 300, 4000)
        let bins1500_4000 = binRange(frequencies, 1500, 4000)
        let bins4000_12000 = binRange(frequencies, 4000, 12000)
        let bins200_4000 = binRange(frequencies, 200, 4000)

        let results = ParallelResults<BeatMeasurement>(count: count)
        let tracker = ProgressTracker(total: count, callback: progress)
        DispatchQueue.concurrentPerform(iterations: count) { nth in
            let index = indices[nth]
            let start = grid.time(index)
            let end = grid.time(index + 1)
            let m = measureBeat(
                mono: mono,
                sampleRate: sampleRate,
                index: index,
                start: start,
                end: end,
                hpssSTFT: hpssSTFT,
                measureSTFT: measureSTFT,
                bins20_150: bins20_150,
                bins200_1500: bins200_1500,
                bins300_4000: bins300_4000,
                bins1500_4000: bins1500_4000,
                bins4000_12000: bins4000_12000,
                bins200_4000: bins200_4000
            )
            results.store(m, at: nth)
            tracker.tick()
        }
        tracker.finish()
        return results.collectAndDeinitialize()
    }

    private static func binRange(_ frequencies: [Double], _ lo: Double, _ hi: Double) -> Range<Int> {
        var start = 0
        while start < frequencies.count && frequencies[start] < lo { start += 1 }
        var end = start
        while end < frequencies.count && frequencies[end] < hi { end += 1 }
        return start..<end
    }

    private static func bandEnergy(_ spectrum: ComplexSpectrum, _ range: Range<Int>) -> Double {
        let frames = spectrum.frames
        guard frames > 0 else { return -200 }
        var sum = 0.0
        for frame in 0..<frames {
            for bin in range {
                sum += spectrum.power(frame, bin)
            }
        }
        return Math.db(sum / Double(frames))
    }

    static func measureBeat(
        mono: [Double],
        sampleRate: Double,
        index: Int,
        start: Double,
        end: Double,
        hpssSTFT: STFT = STFT(nFFT: 2048, hop: 512),
        measureSTFT: STFT = STFT(nFFT: 8192, hop: 240),
        bins20_150: Range<Int>? = nil,
        bins200_1500: Range<Int>? = nil,
        bins300_4000: Range<Int>? = nil,
        bins1500_4000: Range<Int>? = nil,
        bins4000_12000: Range<Int>? = nil,
        bins200_4000: Range<Int>? = nil
    ) -> BeatMeasurement {
        let s0 = max(0, Int(((start - 0.5) * sampleRate).rounded(.down)))
        let s1 = min(mono.count, max(s0 + 8, Int(((end + 0.5) * sampleRate).rounded(.down))))
        let segment = Array(mono[s0..<s1])
        let spec = hpssSTFT.analyze(segment)
        let separated = HPSS.separate(spec, margin: 2, power: 2, kernel: 31)
        let harmonic = hpssSTFT.synthesize(separated.harmonic, length: segment.count)
        let percussive = hpssSTFT.synthesize(separated.percussive, length: segment.count)
        let totalFrames = measureSTFT.frameCount(forInputLength: harmonic.count)
        let origin = Double(s0) / sampleRate
        var frames: [Int] = []
        for frame in 0..<totalFrames {
            let time = origin + Double(frame) * 240 / sampleRate
            if time >= start && time < end { frames.append(frame) }
        }
        if frames.isEmpty, totalFrames > 0 {
            frames = [min(totalFrames - 1, max(0, Int((start - origin) * sampleRate / 240)))]
        }
        let harmSpec = measureSTFT.analyzeSelectedFrames(harmonic, frames: frames)
        let percSpec = measureSTFT.analyzeSelectedFrames(percussive, frames: frames)
        let b20_150: Range<Int>
        let b200_1500: Range<Int>
        let b300_4000: Range<Int>
        let b1500_4000: Range<Int>
        let b4000_12000: Range<Int>
        let b200_4000: Range<Int>
        if let r0 = bins20_150, let r1 = bins200_1500, let r2 = bins300_4000,
           let r3 = bins1500_4000, let r4 = bins4000_12000, let r5 = bins200_4000 {
            b20_150 = r0; b200_1500 = r1; b300_4000 = r2
            b1500_4000 = r3; b4000_12000 = r4; b200_4000 = r5
        } else {
            let frequencies = measureSTFT.frequencies(sampleRate: sampleRate)
            b20_150 = binRange(frequencies, 20, 150)
            b200_1500 = binRange(frequencies, 200, 1500)
            b300_4000 = binRange(frequencies, 300, 4000)
            b1500_4000 = binRange(frequencies, 1500, 4000)
            b4000_12000 = binRange(frequencies, 4000, 12000)
            b200_4000 = binRange(frequencies, 200, 4000)
        }
        return BeatMeasurement(
            index: index,
            harmonic200to1500: bandEnergy(harmSpec, b200_1500),
            percussive200to1500: bandEnergy(percSpec, b200_1500),
            melodic300to4000: bandEnergy(harmSpec, b300_4000),
            harmonic1500to4000: bandEnergy(harmSpec, b1500_4000),
            harmonic4000to12000: bandEnergy(harmSpec, b4000_12000),
            percussive200to4000: bandEnergy(percSpec, b200_4000),
            low20to150: bandEnergy(harmSpec, b20_150)
        )
    }

}

public enum BeatClassifier {
    public static func classify(_ beats: [BeatMeasurement], thresholds: ClassificationThresholds) -> [ClassifiedBeat] {
        let melodicRef = Math.percentile(beats.map(\.harmonic1500to4000), 75)
        let highRef = Math.percentile(beats.map(\.harmonic4000to12000), 75)
        let rhythmRef = Math.percentile(beats.map { max($0.percussive200to4000, $0.low20to150) }, 50)
        return beats.map { beat in
            let tonality = beat.harmonic200to1500 - beat.percussive200to1500
            let tonal = tonality > thresholds.tonalityDB
                || beat.harmonic1500to4000 > melodicRef - thresholds.melodicMarginDB
                || beat.harmonic4000to12000 > highRef - thresholds.highMarginDB
            let rhythm = max(beat.percussive200to4000, beat.low20to150) > rhythmRef - 12
            return ClassifiedBeat(
                index: beat.index,
                tonality: tonality,
                melodic: beat.melodic300to4000,
                low: beat.low20to150,
                tonal: tonal,
                rhythmPresent: rhythm
            )
        }
    }
}
