import Foundation

public struct TransitionReport: Sendable {
    public var fromIndex: Int
    public var toIndex: Int
    public var plan: TransitionPlan
    public var span: RenderedSpan
    public var timeline: TransitionTimeline?

    public init(fromIndex: Int, toIndex: Int, plan: TransitionPlan, span: RenderedSpan, timeline: TransitionTimeline?) {
        self.fromIndex = fromIndex
        self.toIndex = toIndex
        self.plan = plan
        self.span = span
        self.timeline = timeline
    }

    public var text: String {
        var lines: [String] = []
        lines.append("Transition \(fromIndex + 1) → \(toIndex + 1)")
        if let loop = plan.loop {
            lines.append("Loop: beat \(loop.startBeat), \(loop.lengthBeats) beats (\(loop.bars) bars), \(loop.clean ? "clean" : "not clean")")
        }
        if let timeline {
            lines.append(String(format: "Loop position: %.3f s, length %.3f s", timeline.loopStart, timeline.loopLength))
            lines.append(String(format: "B enters %.3f s, melodic cut %.3f–%.3f s, bass swap %.3f s",
                                timeline.bEntry, timeline.cutStart, timeline.cutEnd, timeline.swap))
        }
        let m = span.measurements
        lines.append(String(format: "Melodic overlap (within 6 dB): %.2f s, at melodic level %.2f s",
                            m.melodicOverlapSeconds, m.melodicLevelOverlapSeconds))
        lines.append(String(format: "Humming band within 6 dB: %.2f s", m.hummingWithin6dBSeconds))
        lines.append(String(format: "Bass step: %+.2f dB, bass match ride %+.2f dB", m.bassStepDB, m.bassMatchDB))
        lines.append(String(format: "True peak: %.2f dBTP, sample peak %.2f dBFS, safety gain %+.2f dB",
                            m.truePeakDBTP, m.samplePeakDBFS, m.safetyGainDB))
        lines.append(String(format: "A bit-exact for %.3f s. B bit-exact from %.3f s. Alignment %+.2f ms (%d samples).",
                            m.aExactSeconds, m.bExactFromSeconds, m.bShiftMilliseconds, span.bShiftSamples))
        if plan.refused, let refusal = plan.refusal {
            lines.append("Refused: \(refusal)")
        }
        for warning in span.warnings {
            lines.append("Warning: \(warning)")
        }
        return lines.joined(separator: "\n")
    }
}

public enum PlaylistRenderer {
    /// Writes one continuous mix. Each song stays at its native rate. A transition that
    /// has no clean loop throws instead of rendering a melodic clash.
    public static func write(
        songs: [SongAudio],
        analyses: [SongAnalysis],
        parameters: [TransitionParameters],
        stretcher: any TimeStretcher,
        to writer: WAVWriter,
        songURLs: [URL]? = nil
    ) throws -> [TransitionReport] {
        guard songs.count == analyses.count, songs.count >= 2 else {
            throw PlanError("A mix needs at least two analysed songs.")
        }
        guard parameters.count == songs.count - 1 else {
            throw PlanError("Each pair of songs needs its own transition settings.")
        }
        let rate = songs[0].sampleRate
        guard songs.allSatisfy({ $0.sampleRate == rate }) else {
            throw PlanError("Every song has to be the same sample rate. Beatmatch does not resample, so export them together at 48 kHz (or whichever rate they already share).")
        }
        guard abs(writer.sampleRate - rate) < 0.5 else {
            throw PlanError("The output file is \(writer.sampleRate) Hz and the songs are \(rate) Hz.")
        }
        var plans: [TransitionPlan] = []
        for index in 0..<(songs.count - 1) {
            let outgoing = analyses[index].classified(parameters[index].thresholds)
            let incoming = analyses[index + 1].classified(parameters[index].thresholds)
            let plan = TransitionPlanner.plan(
                outgoing: outgoing,
                incoming: incoming,
                outgoingGrid: analyses[index].grid,
                incomingGrid: analyses[index + 1].grid,
                parameters: parameters[index],
                outgoingMeasurements: analyses[index].measurements,
                incomingMeasurements: analyses[index + 1].measurements,
                outgoingSoundScores: analyses[index].soundScores,
                incomingSoundScores: analyses[index + 1].soundScores,
                outgoingFrames: songs[index].frameCount
            )
            if plan.refused {
                throw PlanError("Transition \(index + 1) → \(index + 2): \(plan.refusal ?? "No clean rhythm loop.")")
            }
            plans.append(plan)
        }
        var reports: [TransitionReport] = []
        var cursor = 0
        for index in 0..<(songs.count - 1) {
            var aStems: StemSeparationResult? = nil
            var bStems: StemSeparationResult? = nil
            #if canImport(CoreML)
            if let urls = songURLs, urls.count == songs.count {
                if parameters[index].aTransitionStems?.anyMuted == true {
                    aStems = StemSeparator.loadCached(for: urls[index])
                }
                if parameters[index].bTransitionStems?.anyMuted == true {
                    bStems = StemSeparator.loadCached(for: urls[index + 1])
                }
            }
            #endif
            let span = try MixRenderer.render(
                a: songs[index],
                b: songs[index + 1],
                aGrid: analyses[index].grid,
                bGrid: analyses[index + 1].grid,
                plan: plans[index],
                parameters: parameters[index],
                aStart: cursor,
                stretcher: stretcher,
                aAnalysis: analyses[index],
                bAnalysis: analyses[index + 1],
                aStems: aStems,
                bStems: bStems
            )
            if span.aSourceStart > cursor {
                try writer.write(
                    left: Array(songs[index].left[cursor..<span.aSourceStart]),
                    right: Array(songs[index].right[cursor..<span.aSourceStart])
                )
            }
            try writer.write(left: span.left, right: span.right)
            let timeline = TransitionPlanner.timeline(
                plan: plans[index],
                outgoingGrid: analyses[index].grid,
                incomingGrid: analyses[index + 1].grid,
                outgoingFrames: songs[index].frameCount,
                incomingFrames: songs[index + 1].frameCount,
                parameters: parameters[index]
            )
            reports.append(TransitionReport(
                fromIndex: index,
                toIndex: index + 1,
                plan: plans[index],
                span: span,
                timeline: timeline
            ))
            cursor = span.bHandoffSource
        }
        try writeTail(of: songs[songs.count - 1], from: cursor, to: writer)
        return reports
    }

    public static func reportText(_ reports: [TransitionReport], names: [String]) -> String {
        var lines = ["Beatmatch mix", ""]
        for (index, name) in names.enumerated() {
            lines.append("\(index + 1). \(name)")
        }
        lines.append("")
        for report in reports {
            lines.append(report.text)
            lines.append("")
        }
        lines.append("Untouched audio is a raw copy of the 16-bit source. TPDF dither is applied only on the ramp into and out of the processed transition, and on the final 50 ms fade.")
        return lines.joined(separator: "\n")
    }

    private static func writeTail(of song: SongAudio, from cursor: Int, to writer: WAVWriter) throws {
        guard cursor < song.frameCount else { return }
        let fade = max(1, Math.iround(0.05 * song.sampleRate))
        let exactEnd = max(cursor, song.frameCount - fade)
        if cursor < exactEnd {
            try writer.write(
                left: Array(song.left[cursor..<exactEnd]),
                right: Array(song.right[cursor..<exactEnd])
            )
        }
        let fadeStart = min(song.frameCount, max(cursor, exactEnd))
        guard fadeStart < song.frameCount else { return }
        var noise = TPDFNoise(seed: 20261217 &+ 99)
        var left: [Int16] = []
        var right: [Int16] = []
        let length = song.frameCount - fadeStart
        left.reserveCapacity(length)
        right.reserveCapacity(length)
        for i in fadeStart..<song.frameCount {
            let u = Double(i - fadeStart) / Double(length)
            let gain = 0.5 + 0.5 * cos(Double.pi * u)
            left.append(Dither.quantize(
                sample: Double(song.left[i]) / 32768.0 * gain,
                dither: noise.sample(),
                weight: 1
            ))
            right.append(Dither.quantize(
                sample: Double(song.right[i]) / 32768.0 * gain,
                dither: noise.sample(),
                weight: 1
            ))
        }
        try writer.write(left: left, right: right)
    }
}
