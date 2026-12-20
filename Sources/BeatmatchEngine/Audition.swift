import Foundation

/// What to play for the waveform that is on screen. Times are seconds.
/// A loop uses the same approximation as the waveform: output time is treated
/// as a file position, and the loop tiles. B starts at `bEntry` on that clock.
public struct AuditionSpec: Sendable {
    public var sampleRate: Double
    public var start: Double
    public var end: Double
    public var loopStart: Double?
    public var loopLength: Double?
    public var bEntry: Double?
    public var bFileAtEntry: Double?

    public init(
        sampleRate: Double,
        start: Double,
        end: Double,
        loopStart: Double?,
        loopLength: Double?,
        bEntry: Double?,
        bFileAtEntry: Double?
    ) {
        self.sampleRate = sampleRate
        self.start = start
        self.end = end
        self.loopStart = loopStart
        self.loopLength = loopLength
        self.bEntry = bEntry
        self.bFileAtEntry = bFileAtEntry
    }

    /// No loop to tile and no handoff to B, so the outgoing file can play as stored.
    public var playsSourceDirectly: Bool {
        let loops = (loopLength ?? 0) > 0 && loopStart != nil
        return !loops && bEntry == nil
    }
}

public struct AuditionBuffer: Sendable {
    public var left: [Int16]
    public var right: [Int16]
    public var startSeconds: Double

    public init(left: [Int16], right: [Int16], startSeconds: Double) {
        self.left = left
        self.right = right
        self.startSeconds = startSeconds
    }
}

public enum AuditionBuilder {
    /// Source samples at `spec.sampleRate`. Nothing is resampled.
    /// With no loop and no B entry, the file is returned sample for sample.
    public static func render(
        aLeft: [Int16],
        aRight: [Int16],
        bLeft: [Int16],
        bRight: [Int16],
        spec: AuditionSpec
    ) -> AuditionBuffer {
        if spec.playsSourceDirectly {
            let count = min(aLeft.count, aRight.count)
            if aLeft.count == count && aRight.count == count {
                return AuditionBuffer(left: aLeft, right: aRight, startSeconds: 0)
            }
            return AuditionBuffer(
                left: Array(aLeft.prefix(count)),
                right: Array(aRight.prefix(count)),
                startSeconds: 0
            )
        }
        guard spec.sampleRate > 0, spec.end > spec.start else {
            return AuditionBuffer(left: [], right: [], startSeconds: spec.start)
        }
        let frames = max(0, Int(((spec.end - spec.start) * spec.sampleRate).rounded()))
        var left = [Int16](repeating: 0, count: frames)
        var right = [Int16](repeating: 0, count: frames)
        let rate = spec.sampleRate
        for index in 0..<frames {
            let time = spec.start + Double(index) / rate
            if let file = sourceB(time, spec: spec) {
                left[index] = sample(bLeft, time: file, rate: rate)
                right[index] = sample(bRight, time: file, rate: rate)
            } else {
                let file = sourceA(time, spec: spec)
                left[index] = sample(aLeft, time: file, rate: rate)
                right[index] = sample(aRight, time: file, rate: rate)
            }
        }
        smooth(
            left: &left,
            right: &right,
            aLeft: aLeft,
            aRight: aRight,
            bLeft: bLeft,
            bRight: bRight,
            spec: spec
        )
        return AuditionBuffer(left: left, right: right, startSeconds: spec.start)
    }

    /// Steep Hann splices at each loop wrap and at the handoff to B.
    /// Samples outside those windows, and outside the 2 ms edge fades, stay as read.
    private static func smooth(
        left: inout [Int16],
        right: inout [Int16],
        aLeft: [Int16],
        aRight: [Int16],
        bLeft: [Int16],
        bRight: [Int16],
        spec: AuditionSpec
    ) {
        let rate = spec.sampleRate
        let frames = left.count
        guard rate > 0, frames > 0 else { return }
        let loopFrames = Int(((spec.loopLength ?? 0) * rate).rounded())
        let half = seamHalf(rate: rate, loopFrames: loopFrames)
        if half >= 1, let loopStart = spec.loopStart, let length = spec.loopLength, length > 0 {
            let last = Int(((spec.end - loopStart) / length).rounded(.up)) + 1
            if last >= 1 {
                for k in 1...last {
                    let seam = loopStart + Double(k) * length
                    blend(
                        left: &left,
                        right: &right,
                        seam: seam,
                        half: half,
                        rate: rate,
                        start: spec.start,
                        outgoing: { rel in
                            unit(aLeft, aRight, time: loopStart + length + Double(rel) / rate, rate: rate)
                        },
                        incoming: { rel in
                            unit(aLeft, aRight, time: loopStart + Double(rel) / rate, rate: rate)
                        }
                    )
                }
            }
        }
        if half >= 1, let entry = spec.bEntry, let file = spec.bFileAtEntry {
            blend(
                left: &left,
                right: &right,
                seam: entry,
                half: half,
                rate: rate,
                start: spec.start,
                outgoing: { rel in
                    let time = entry + Double(rel) / rate
                    return unit(aLeft, aRight, time: sourceA(time, spec: spec), rate: rate)
                },
                incoming: { rel in
                    let time = file + Double(rel) / rate
                    return unit(bLeft, bRight, time: time, rate: rate)
                }
            )
        }
        fadeEdges(left: &left, right: &right, rate: rate)
    }

    private static func seamHalf(rate: Double, loopFrames: Int) -> Int {
        let ms = Int((0.004 * rate).rounded())
        guard ms >= 1 else { return 0 }
        guard loopFrames > 0 else { return ms }
        return min(ms, max(1, loopFrames / 4))
    }

    private static func blend(
        left: inout [Int16],
        right: inout [Int16],
        seam: Double,
        half: Int,
        rate: Double,
        start: Double,
        outgoing: (Int) -> (Double, Double),
        incoming: (Int) -> (Double, Double)
    ) {
        let seamIndex = Int(((seam - start) * rate).rounded())
        let span = 2 * half
        for i in 0..<span {
            let dest = seamIndex - half + i
            guard dest >= 0, dest < left.count else { continue }
            let rel = i - half
            let u = (Double(i) + 0.5) / Double(span)
            let wIn = 0.5 * (1 - cos(Double.pi * u))
            let wOut = 1 - wIn
            let from = outgoing(rel)
            let into = incoming(rel)
            left[dest] = quantize(from.0 * wOut + into.0 * wIn)
            right[dest] = quantize(from.1 * wOut + into.1 * wIn)
        }
    }

    /// About 2 ms, so a clip that starts or stops mid-waveform does not click.
    private static func fadeEdges(left: inout [Int16], right: inout [Int16], rate: Double) {
        let edge = min(left.count / 2, Int((0.002 * rate).rounded()))
        guard edge >= 1 else { return }
        for i in 0..<edge {
            let u = (Double(i) + 0.5) / Double(edge)
            let gain = 0.5 * (1 - cos(Double.pi * u))
            left[i] = quantize(Double(left[i]) * gain)
            right[i] = quantize(Double(right[i]) * gain)
            let j = left.count - 1 - i
            if j != i {
                left[j] = quantize(Double(left[j]) * gain)
                right[j] = quantize(Double(right[j]) * gain)
            }
        }
    }

    private static func unit(_ left: [Int16], _ right: [Int16], time: Double, rate: Double) -> (Double, Double) {
        (Double(sample(left, time: time, rate: rate)), Double(sample(right, time: time, rate: rate)))
    }

    private static func quantize(_ value: Double) -> Int16 {
        let rounded = value.rounded()
        if rounded >= 32767 { return 32767 }
        if rounded <= -32768 { return -32768 }
        return Int16(rounded)
    }

    private static func sourceA(_ time: Double, spec: AuditionSpec) -> Double {
        guard let loopStart = spec.loopStart, let length = spec.loopLength, length > 0 else { return time }
        if time < loopStart { return time }
        var phase = (time - loopStart).truncatingRemainder(dividingBy: length)
        if phase < 0 { phase += length }
        return loopStart + phase
    }

    private static func sourceB(_ time: Double, spec: AuditionSpec) -> Double? {
        guard let entry = spec.bEntry, let file = spec.bFileAtEntry, time >= entry else { return nil }
        return file + (time - entry)
    }

    private static func sample(_ data: [Int16], time: Double, rate: Double) -> Int16 {
        let index = Int((time * rate).rounded())
        guard index >= 0, index < data.count else { return 0 }
        return data[index]
    }
}
