import Foundation

public enum SetSegmentKind: Sendable, Equatable {
    case songBody(songIndex: Int, startFrame: Int, frameCount: Int)
    case transition(
        fromIndex: Int,
        toIndex: Int,
        aStart: Int,
        aSourceStart: Int,
        bHandoffSource: Int,
        estimatedFrames: Int
    )
}

public struct SetSegment: Identifiable, Sendable, Equatable {
    public var id: Int
    public var kind: SetSegmentKind
    public var globalStartFrame: Int
    public var frameCount: Int
    public var sampleRate: Double

    public init(
        id: Int,
        kind: SetSegmentKind,
        globalStartFrame: Int,
        frameCount: Int,
        sampleRate: Double
    ) {
        self.id = id
        self.kind = kind
        self.globalStartFrame = globalStartFrame
        self.frameCount = frameCount
        self.sampleRate = sampleRate
    }

    public var globalStartSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(globalStartFrame) / sampleRate
    }

    public var durationSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(frameCount) / sampleRate
    }

    public var globalEndFrame: Int {
        globalStartFrame + frameCount
    }

    public var globalEndSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(globalStartFrame + frameCount) / sampleRate
    }

    public var isTransition: Bool {
        if case .transition = kind { return true }
        return false
    }

    public var primarySongIndex: Int {
        switch kind {
        case .songBody(let idx, _, _):
            return idx
        case .transition(let fromIdx, _, _, _, _, _):
            return fromIdx
        }
    }
}

public struct SetTransitionMarker: Identifiable, Sendable, Equatable {
    public var id: Int { segmentIndex }
    public var fromIndex: Int
    public var toIndex: Int
    public var segmentIndex: Int
    public var globalStartFrame: Int
    public var frameCount: Int
}

public struct SetSchedule: Sendable, Equatable {
    public static let empty = SetSchedule(
        sampleRate: 48_000,
        segments: [],
        songCount: 0
    )

    public var sampleRate: Double
    public var segments: [SetSegment]
    public var songCount: Int

    public init(sampleRate: Double, segments: [SetSegment], songCount: Int) {
        self.sampleRate = sampleRate
        self.segments = segments
        self.songCount = songCount
    }

    public var totalFrames: Int {
        guard let last = segments.last else { return 0 }
        return last.globalStartFrame + last.frameCount
    }

    public var totalDuration: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(totalFrames) / sampleRate
    }

    public var transitions: [SetTransitionMarker] {
        segments.compactMap { seg in
            guard case .transition(let fromIdx, let toIdx, _, _, _, _) = seg.kind else {
                return nil
            }
            return SetTransitionMarker(
                fromIndex: fromIdx,
                toIndex: toIdx,
                segmentIndex: seg.id,
                globalStartFrame: seg.globalStartFrame,
                frameCount: seg.frameCount
            )
        }
    }

    /// Global frame where a given song begins playing as the main body (or where its
    /// incoming transition hands off if its body is zero-length).
    public func globalStartFrame(forSong songIndex: Int) -> Int? {
        if let body = segments.first(where: {
            if case .songBody(let idx, _, _) = $0.kind { return idx == songIndex }
            return false
        }) {
            return body.globalStartFrame
        }
        if let trans = segments.first(where: {
            if case .transition(_, let toIdx, _, _, _, _) = $0.kind { return toIdx == songIndex }
            return false
        }) {
            return trans.globalStartFrame
        }
        return nil
    }

    /// Finds the segment and local frame offset corresponding to a global frame.
    public func locate(globalFrame: Int) -> (segmentIndex: Int, localFrame: Int)? {
        guard !segments.isEmpty else { return nil }
        let clamped = max(0, min(globalFrame, max(0, totalFrames - 1)))
        var lo = 0
        var hi = segments.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let seg = segments[mid]
            if clamped < seg.globalStartFrame {
                hi = mid - 1
            } else if clamped >= seg.globalEndFrame {
                lo = mid + 1
            } else {
                return (mid, clamped - seg.globalStartFrame)
            }
        }
        let lastIdx = segments.count - 1
        let last = segments[lastIdx]
        return (lastIdx, max(0, last.frameCount - 1))
    }

    /// Next transition starting strictly after globalFrame.
    public func nextTransition(after globalFrame: Int) -> SetTransitionMarker? {
        for seg in segments {
            guard case .transition(let fromIdx, let toIdx, _, _, _, _) = seg.kind else { continue }
            if seg.globalStartFrame > globalFrame {
                return SetTransitionMarker(
                    fromIndex: fromIdx,
                    toIndex: toIdx,
                    segmentIndex: seg.id,
                    globalStartFrame: seg.globalStartFrame,
                    frameCount: seg.frameCount
                )
            }
        }
        return nil
    }

    /// Updates a transition segment with the exact rendered span from MixRenderer.render
    /// and adjusts the immediately following song body's startFrame so the handoff is
    /// 100% sample-exact with PlaylistRenderer.
    public mutating func applyRenderedSpan(_ span: RenderedSpan, transitionSegmentIndex: Int) {
        guard transitionSegmentIndex >= 0 && transitionSegmentIndex < segments.count else { return }
        guard case .transition(let fromIdx, let toIdx, let aStart, _, _, _) = segments[transitionSegmentIndex].kind else {
            return
        }
        let exactCount = min(span.left.count, span.right.count)
        guard exactCount > 0 else { return }

        segments[transitionSegmentIndex].kind = .transition(
            fromIndex: fromIdx,
            toIndex: toIdx,
            aStart: aStart,
            aSourceStart: span.aSourceStart,
            bHandoffSource: span.bHandoffSource,
            estimatedFrames: exactCount
        )
        segments[transitionSegmentIndex].frameCount = exactCount

        // Adjust the preceding songBody if its end differs from span.aSourceStart.
        if transitionSegmentIndex > 0,
           case .songBody(let prevSongIdx, let prevStart, _) = segments[transitionSegmentIndex - 1].kind,
           prevSongIdx == fromIdx
        {
            let newCount = max(0, span.aSourceStart - prevStart)
            segments[transitionSegmentIndex - 1].kind = .songBody(
                songIndex: prevSongIdx,
                startFrame: prevStart,
                frameCount: newCount
            )
            segments[transitionSegmentIndex - 1].frameCount = newCount
        }

        // Adjust the following songBody so it begins at the exact span.bHandoffSource.
        let nextIdx = transitionSegmentIndex + 1
        if nextIdx < segments.count,
           case .songBody(let nextSongIdx, let oldStart, let oldCount) = segments[nextIdx].kind,
           nextSongIdx == toIdx
        {
            let songEnd = oldStart + oldCount
            let clampedStart = max(0, min(span.bHandoffSource, songEnd))
            let newCount = max(0, songEnd - clampedStart)
            segments[nextIdx].kind = .songBody(
                songIndex: nextSongIdx,
                startFrame: clampedStart,
                frameCount: newCount
            )
            segments[nextIdx].frameCount = newCount
        }

        // Recompute contiguous globalStartFrame values.
        var running = 0
        for i in 0..<segments.count {
            segments[i].id = i
            segments[i].globalStartFrame = running
            running += segments[i].frameCount
        }
    }
}

public enum SetScheduleBuilder {
    /// Builds a lightweight full-set segment schedule whose aSourceStart, bHandoffSource,
    /// and transition frame boundaries match PlaylistRenderer.write + GeometryBuilder.build
    /// + MixRenderer.mix without decoding or stretching audio.
    public static func build(
        songFrameCounts: [Int],
        sampleRate: Double,
        analyses: [SongAnalysis?],
        plans: [TransitionPlan?],
        parameters: [TransitionParameters]
    ) -> SetSchedule {
        let count = songFrameCounts.count
        guard count > 0, sampleRate > 0 else {
            return .empty
        }
        var segments: [SetSegment] = []
        segments.reserveCapacity(count * 2)

        var globalCursor = 0
        var songCursor = 0

        if count == 1 {
            let frames = max(0, songFrameCounts[0])
            if frames > 0 {
                segments.append(SetSegment(
                    id: 0,
                    kind: .songBody(songIndex: 0, startFrame: 0, frameCount: frames),
                    globalStartFrame: 0,
                    frameCount: frames,
                    sampleRate: sampleRate
                ))
            }
            return SetSchedule(sampleRate: sampleRate, segments: segments, songCount: 1)
        }

        for index in 0..<(count - 1) {
            let aFrames = max(0, songFrameCounts[index])
            let bFrames = max(0, songFrameCounts[index + 1])
            let params = index < parameters.count ? parameters[index] : TransitionParameters()

            var builtGeometry: TransitionGeometry? = nil
            if index < analyses.count,
               index + 1 < analyses.count,
               let aAnalysis = analyses[index],
               let bAnalysis = analyses[index + 1],
               index < plans.count,
               let plan = plans[index],
               !plan.refused,
               let loop = plan.loop
            {
                builtGeometry = try? GeometryBuilder.build(
                    sampleRate: sampleRate,
                    aGrid: aAnalysis.grid,
                    bGrid: bAnalysis.grid,
                    aFrames: aFrames,
                    bFrames: bFrames,
                    aStart: songCursor,
                    loopStartBeat: loop.startBeat,
                    loopBeats: loop.lengthBeats,
                    loopDisabled: plan.effectiveLoopDisabled(for: params),
                    loopStartTrimMs: params.loopStartTrimMs ?? 0,
                    loopEndTrimMs: params.loopEndTrimMs ?? 0,
                    rampBeats: plan.rampBeats,
                    entryBeat: plan.entryBeat,
                    cutStartBeat: plan.cutStartBeat,
                    cutEndBeat: plan.cutEndBeat,
                    swapBeat: plan.swapBeat,
                    phraseCutoffBeat: plan.phraseCutoffBeat,
                    vocalGuard: plan.vocalGuard,
                    manualCutActive: params.aCutFinishBeat != nil,
                    extendCutByOneLoop: (!plan.effectiveLoopDisabled(for: params)) && (params.loopReverseMode == .forwardThenReverse),
                    staggeredEQExit: plan.effectiveStaggeredEQExit(for: params),
                    bShiftSamples: 0,
                    lowHz: min(params.lowHz, params.highHz),
                    highHz: max(params.lowHz, params.highHz),
                    aFaderDB: params.aFaderDB,
                    bGainDB: params.bGainDB,
                    ceilingDBTP: params.ceilingDBTP
                )
            }

            if let geometry = builtGeometry {
                // Exact same origin & outputCount formula as MixRenderer.mix
                let context = max(geometry.ditherRamp + 64, Math.iround(sampleRate))
                let origin = max(0, geometry.nAExact - context)
                let aSourceStart = min(aFrames, songCursor + origin)
                let outputCount = max(32, geometry.outputFrames - origin)

                if aSourceStart > songCursor {
                    let bodyFrames = aSourceStart - songCursor
                    segments.append(SetSegment(
                        id: segments.count,
                        kind: .songBody(songIndex: index, startFrame: songCursor, frameCount: bodyFrames),
                        globalStartFrame: globalCursor,
                        frameCount: bodyFrames,
                        sampleRate: sampleRate
                    ))
                    globalCursor += bodyFrames
                }

                segments.append(SetSegment(
                    id: segments.count,
                    kind: .transition(
                        fromIndex: index,
                        toIndex: index + 1,
                        aStart: songCursor,
                        aSourceStart: aSourceStart,
                        bHandoffSource: geometry.bHandoffSource,
                        estimatedFrames: outputCount
                    ),
                    globalStartFrame: globalCursor,
                    frameCount: outputCount,
                    sampleRate: sampleRate
                ))
                globalCursor += outputCount
                songCursor = max(0, min(bFrames, geometry.bHandoffSource))
            } else {
                // Fallback when a track is unanalyzed or transition cannot be planned:
                // play the remainder of song A straight into song B from frame 0.
                let remaining = max(0, aFrames - songCursor)
                if remaining > 0 {
                    segments.append(SetSegment(
                        id: segments.count,
                        kind: .songBody(songIndex: index, startFrame: songCursor, frameCount: remaining),
                        globalStartFrame: globalCursor,
                        frameCount: remaining,
                        sampleRate: sampleRate
                    ))
                    globalCursor += remaining
                }
                songCursor = 0
            }
        }

        // Final song tail (matching PlaylistRenderer.writeTail)
        let lastIndex = count - 1
        let lastFrames = max(0, songFrameCounts[lastIndex])
        if songCursor < lastFrames {
            let tailFrames = lastFrames - songCursor
            segments.append(SetSegment(
                id: segments.count,
                kind: .songBody(songIndex: lastIndex, startFrame: songCursor, frameCount: tailFrames),
                globalStartFrame: globalCursor,
                frameCount: tailFrames,
                sampleRate: sampleRate
            ))
        }

        return SetSchedule(
            sampleRate: sampleRate,
            segments: segments,
            songCount: count
        )
    }
}

