import Foundation

public struct LoopOffer: Sendable, Equatable, Identifiable {
    public var startBeat: Int
    public var bars: Int
    public var startSeconds: Double
    public var meanTonality: Double
    public var meanMelodic: Double
    public var vocal: Double

    public var id: String { "\(startBeat)x\(bars)" }

    public init(startBeat: Int, bars: Int, startSeconds: Double, meanTonality: Double, meanMelodic: Double, vocal: Double) {
        self.startBeat = startBeat
        self.bars = bars
        self.startSeconds = startSeconds
        self.meanTonality = meanTonality
        self.meanMelodic = meanMelodic
        self.vocal = vocal
    }
}

public struct MixRequest: Sendable, Equatable {
    public var loopStartBeat: Int
    public var loopBars: Int
    public var rampBars: Int
    public var cutFinishBeat: Int
    public var bassSwapBeat: Int
    public var loopDisabled: Bool?
    public var staggeredEQExit: Bool?
    public var order: [Int]

    public init(
        loopStartBeat: Int,
        loopBars: Int,
        rampBars: Int,
        cutFinishBeat: Int,
        bassSwapBeat: Int,
        loopDisabled: Bool? = nil,
        staggeredEQExit: Bool? = nil,
        order: [Int] = []
    ) {
        self.loopStartBeat = loopStartBeat
        self.loopBars = loopBars
        self.rampBars = rampBars
        self.cutFinishBeat = cutFinishBeat
        self.bassSwapBeat = bassSwapBeat
        self.loopDisabled = loopDisabled
        self.staggeredEQExit = staggeredEQExit
        self.order = order
    }
}

public struct MixAdjustment: Sendable, Equatable, Identifiable {
    public var field: String
    public var requested: Int
    public var used: Int
    public var reason: String

    public var id: String { "\(field)-\(requested)-\(used)-\(reason)" }

    public init(field: String, requested: Int, used: Int, reason: String) {
        self.field = field
        self.requested = requested
        self.used = used
        self.reason = reason
    }
}

public struct MixDecision: Sendable, Equatable {
    public var parameters: TransitionParameters
    public var adjustments: [MixAdjustment]
    public var accepted: Bool
    public var offers: [LoopOffer]
    public var order: [Int]
    public var orderAccepted: Bool

    public init(
        parameters: TransitionParameters,
        adjustments: [MixAdjustment],
        accepted: Bool,
        offers: [LoopOffer],
        order: [Int],
        orderAccepted: Bool
    ) {
        self.parameters = parameters
        self.adjustments = adjustments
        self.accepted = accepted
        self.offers = offers
        self.order = order
        self.orderAccepted = orderAccepted
    }
}

public enum SuggestionGate {
    public static let vocalLimit = 0.35

    /// Rhythmic 2- and 4-bar loops, including segments with voices or melody.
    /// Vocal probability is recorded for context and never drops or rejects a loop.
    public static func offers(
        beats: [ClassifiedBeat],
        grid: BeatGrid,
        vocalByBeat: [Int: Double] = [:],
        vocalLimit: Double = SuggestionGate.vocalLimit,
        bars: [BarPortrait] = []
    ) -> [LoopOffer] {
        _ = vocalLimit
        let listed = LoopDetector.list(
            beats: beats,
            downbeatMod4: grid.downbeatMod4,
            phraseOffset: grid.phraseOffset
        ).map { pick -> LoopOffer in
            let vocals = (pick.startBeat..<(pick.startBeat + pick.lengthBeats)).map { vocalByBeat[$0] ?? 0 }
            let mean = vocals.isEmpty ? 0 : vocals.reduce(0, +) / Double(vocals.count)
            return LoopOffer(
                startBeat: pick.startBeat,
                bars: pick.bars,
                startSeconds: grid.time(pick.startBeat),
                meanTonality: pick.meanTonality,
                meanMelodic: pick.meanMelodic,
                vocal: mean
            )
        }
        guard !bars.isEmpty else { return listed }
        return listed.sorted { lhs, rhs in
            if lhs.bars != rhs.bars { return lhs.bars > rhs.bars }
            let lhsDrums = DrumAlone.covers(startBeat: lhs.startBeat, lengthBeats: lhs.bars * 4, bars: bars)
            let rhsDrums = DrumAlone.covers(startBeat: rhs.startBeat, lengthBeats: rhs.bars * 4, bars: bars)
            if lhsDrums != rhsDrums { return lhsDrums }
            return lhs.startBeat < rhs.startBeat
        }
    }

    /// Clamps a model suggestion onto the v7 rules. B has no stretch parameter.
    /// The ramp ends when B enters, because that is how the geometry is built.
    /// The cut lands at least one bar after B enters and before B's first melodic beat; if B is melodic
    /// from (or within the first bar of) its entry, the cut gives a 1-4 bar overlap. One bass swap, on a downbeat at or after the cut.
    public static func decide(
        request: MixRequest,
        current: TransitionParameters,
        outgoingBeats: [ClassifiedBeat],
        incomingBeats: [ClassifiedBeat],
        outgoingGrid: BeatGrid,
        incomingGrid: BeatGrid,
        outgoingFrames: Int,
        incomingFrames: Int,
        vocalByBeat: [Int: Double] = [:],
        songCount: Int = 0
    ) -> MixDecision {
        let listed = offers(beats: outgoingBeats, grid: outgoingGrid, vocalByBeat: vocalByBeat)
        if outgoingGrid.sampleRate != incomingGrid.sampleRate {
            let (order, ok) = sanitizeOrder(request.order, count: songCount)
            return MixDecision(
                parameters: current,
                adjustments: [MixAdjustment(field: "rate", requested: 0, used: 0, reason: "rate")],
                accepted: false,
                offers: listed,
                order: order,
                orderAccepted: ok
            )
        }
        var parameters = current
        var adjustments: [MixAdjustment] = []
        if abs(parameters.lowHz - 200) > 0.5 {
            adjustments.append(MixAdjustment(field: "low", requested: Int(parameters.lowHz.rounded()), used: 200, reason: "crossover"))
            parameters.lowHz = 200
        }
        if abs(parameters.highHz - 4000) > 0.5 {
            adjustments.append(MixAdjustment(field: "high", requested: Int(parameters.highHz.rounded()), used: 4000, reason: "crossover"))
            parameters.highHz = 4000
        }
        let straightHandoff = request.loopDisabled == true
        let chosen: LoopOffer?
        if straightHandoff {
            parameters.loopDisabled = true
            parameters.loopBars = nil
            parameters.loopLengthBeats = nil
            let anchor = straightHandoffAnchorBeat(
                requested: request.loopStartBeat,
                grid: outgoingGrid,
                frames: outgoingFrames
            )
            parameters.loopStartBeat = anchor
            chosen = nil
        } else {
            if let explicitLoopOff = request.loopDisabled {
                parameters.loopDisabled = explicitLoopOff
            }
            let bars = snapBars(request.loopBars)
            if bars != request.loopBars {
                adjustments.append(MixAdjustment(field: "loopBars", requested: request.loopBars, used: bars, reason: "not-2-or-4"))
            }
            let sameLength = listed.filter { $0.bars == bars && fits($0, grid: outgoingGrid, frames: outgoingFrames) }
            if let exact = sameLength.first(where: { $0.startBeat == request.loopStartBeat }) {
                chosen = exact
            } else if let nearest = sameLength.min(by: { abs($0.startBeat - request.loopStartBeat) < abs($1.startBeat - request.loopStartBeat) }) {
                chosen = nearest
                adjustments.append(MixAdjustment(field: "loop", requested: request.loopStartBeat, used: nearest.startBeat, reason: "not-clean"))
            } else if let fallback = listed.filter({ fits($0, grid: outgoingGrid, frames: outgoingFrames) }).min(by: { lhs, rhs in
                if lhs.bars != rhs.bars { return lhs.bars > rhs.bars }
                return abs(lhs.startBeat - request.loopStartBeat) < abs(rhs.startBeat - request.loopStartBeat)
            }) {
                chosen = fallback
                adjustments.append(MixAdjustment(field: "loop", requested: request.loopStartBeat, used: fallback.startBeat, reason: "not-clean"))
                if fallback.bars != bars {
                    adjustments.append(MixAdjustment(field: "loopBars", requested: bars, used: fallback.bars, reason: "not-2-or-4"))
                }
            } else {
                chosen = nil
            }
            if let chosen {
                parameters.loopStartBeat = chosen.startBeat
                parameters.loopBars = chosen.bars
            } else {
                parameters.loopStartBeat = nil
                parameters.loopBars = nil
                adjustments.append(MixAdjustment(field: "loop", requested: request.loopStartBeat, used: -1, reason: "none"))
            }
        }
        if let staggered = request.staggeredEQExit {
            parameters.staggeredEQExit = staggered
        }

        let ramp = min(16, max(1, request.rampBars))
        if ramp != request.rampBars {
            adjustments.append(MixAdjustment(field: "ramp", requested: request.rampBars, used: ramp, reason: "range"))
        }
        parameters.rampBars = ramp

        let entry = max(0, parameters.bEntryBeat)
        let firstMelody = incomingBeats.filter { $0.index >= entry && $0.tonal }.map(\.index).min()
        let cut = clampedCut(requested: request.cutFinishBeat, entry: entry, firstMelody: firstMelody)
        if cut != request.cutFinishBeat {
            let reason = (firstMelody ?? Int.max) <= entry + 4 ? "melody-at-entry" : "after-melody"
            adjustments.append(MixAdjustment(field: "cut", requested: request.cutFinishBeat, used: cut, reason: reason))
        }
        parameters.aCutFinishBeat = cut

        let measuredLast = incomingBeats.map(\.index).max() ?? (cut + 8)
        let frameLast = Int(Double(incomingFrames) / incomingGrid.sampleRate / max(incomingGrid.period, 0.001)) - 1
        let lastBeat = max(cut + 4, min(measuredLast, max(cut + 4, frameLast)))
        let swapEarliest = (parameters.staggeredEQExit == true || straightHandoff) ? (entry + 4) : max(entry + 4, cut)
        let swap = snappedSwap(
            requested: request.bassSwapBeat,
            earliest: swapEarliest,
            downbeat: incomingGrid.downbeatMod4,
            lastBeat: lastBeat
        )
        if swap != request.bassSwapBeat {
            let down = positiveMod(incomingGrid.downbeatMod4, 4)
            let onDownbeat = positiveMod(request.bassSwapBeat - down, 4) == 0
            adjustments.append(MixAdjustment(
                field: "swap",
                requested: request.bassSwapBeat,
                used: swap,
                reason: onDownbeat ? "before-cut" : "not-downbeat"
            ))
        }
        parameters.bassSwapBeat = swap

        let (order, orderOK) = sanitizeOrder(request.order, count: songCount)
        if songCount > 1 && !orderOK {
            adjustments.append(MixAdjustment(field: "order", requested: 0, used: 0, reason: "not-permutation"))
        }
        return MixDecision(
            parameters: parameters,
            adjustments: adjustments,
            accepted: straightHandoff || chosen != nil,
            offers: listed,
            order: order,
            orderAccepted: orderOK || songCount <= 1
        )
    }

    public static func sanitizeOrder(_ indexes: [Int], count: Int) -> (indexes: [Int], accepted: Bool) {
        guard count > 0 else { return ([], true) }
        let identity = Array(0..<count)
        guard indexes.count == count, Set(indexes) == Set(identity) else { return (identity, false) }
        return (indexes, true)
    }

    public static func blocksLoop(meanTonality: Double, vocalProbability: Double?, tonalityLimit: Double = 6, vocalLimit: Double = 0.35) -> Bool {
        _ = (meanTonality, vocalProbability, tonalityLimit, vocalLimit)
        return false
    }

    private static func snapBars(_ bars: Int) -> Int {
        bars >= 3 ? 4 : 2
    }

    private static func fits(_ offer: LoopOffer, grid: BeatGrid, frames: Int) -> Bool {
        let start = Math.iround(grid.time(offer.startBeat) * grid.sampleRate)
        let length = Math.iround(Double(offer.bars * 4) * grid.period * grid.sampleRate)
        return start >= 0 && length > 32 && start + length <= frames
    }

    private static func clampedCut(requested: Int, entry: Int, firstMelody: Int?) -> Int {
        // Never force a cut shorter than one bar (4 beats) after B enters.
        // When B is melodic at (or within the first bar of) its entry, allow a
        // musical 1-4 bar overlap instead of a brutal 1-beat cut.
        let minCut = max(1, entry + 4)
        if let first = firstMelody {
            if first <= minCut { return min(max(minCut, requested), entry + 16) }
            return min(max(minCut, requested), first - 1)
        }
        return max(minCut, requested)
    }

    private static func snappedSwap(requested: Int, earliest: Int, downbeat: Int, lastBeat: Int) -> Int {
        let down = positiveMod(downbeat, 4)
        var first = earliest
        let remainder = positiveMod(first - down, 4)
        if remainder != 0 { first += 4 - remainder }
        if positiveMod(requested - down, 4) == 0 && requested >= first && requested <= max(lastBeat, first) {
            return requested
        }
        var best = first
        var cursor = first
        let limit = max(lastBeat, requested, first)
        while cursor <= limit {
            if abs(cursor - requested) < abs(best - requested) { best = cursor }
            cursor += 4
        }
        return best
    }

    private static func straightHandoffAnchorBeat(requested: Int, grid: BeatGrid, frames: Int) -> Int {
        guard grid.period > 0, grid.sampleRate > 0 else { return max(0, requested) }
        let duration = Double(frames) / grid.sampleRate
        let minBeat = max(0, Int(ceil(-grid.c0 / grid.period)))
        let maxBeat = max(minBeat, Int(floor((duration - grid.c0) / grid.period)) - 4)
        let down = positiveMod(grid.downbeatMod4, 4)
        let base: Int
        if requested >= minBeat && requested <= maxBeat {
            base = requested
        } else {
            let targetSec = max(grid.c0, duration - 12.0)
            base = min(maxBeat, max(minBeat, Int(((targetSec - grid.c0) / grid.period).rounded())))
        }
        var snapped = base - positiveMod(base - down, 4)
        if snapped < minBeat { snapped += 4 }
        if snapped > maxBeat { snapped -= 4 }
        return min(maxBeat, max(minBeat, snapped))
    }

    private static func positiveMod(_ value: Int, _ modulus: Int) -> Int {
        let m = value % modulus
        return m >= 0 ? m : m + modulus
    }
}

public enum MixBrief {
    /// Numbers and the compact bar text. No samples. Shrunk to the character budget.
    public static func transition(
        outgoingName: String,
        incomingName: String,
        outgoing: SongAnalysis,
        incoming: SongAnalysis,
        outgoingBars: [BarPortrait],
        incomingBars: [BarPortrait],
        outgoingKey: String,
        incomingKey: String,
        parameters: TransitionParameters,
        characterBudget: Int = 2200
    ) -> String {
        let beatsA = outgoing.classified(parameters.thresholds)
        let beatsB = incoming.classified(parameters.thresholds)
        let offers = SuggestionGate.offers(beats: beatsA, grid: outgoing.grid)
        let offerText = offers.prefix(6).map { offer in
            "beat \(offer.startBeat) \(offer.bars)bars \(BarText.clock(offer.startSeconds)) ton\(String(format: "%.1f", offer.meanTonality))"
        }.joined(separator: "; ")
        let first = beatsB.filter(\.tonal).map(\.index).min()
        let firstText = first.map { "beat \($0) \(BarText.clock(incoming.grid.time($0)))" } ?? "none"
        let rhythm = rhythmRanges(outgoingBars)
        let durationA = Double(outgoing.grid.indices.count) * outgoing.grid.period
        let durationB = Double(incoming.grid.indices.count) * incoming.grid.period
        let bandsA = bandLine(SongPortrait(bars: outgoingBars, keyName: outgoingKey).meanBands)
        let bandsB = bandLine(SongPortrait(bars: incomingBars, keyName: incomingKey).meanBands)
        let stretchPct = TransitionPlanner.octaveFoldedStretch(periodA: outgoing.grid.period, periodB: incoming.grid.period) * 100.0
        let bAtmospheric = TransitionPlanner.isBeatlessAtmosphericIntro(incomingMeasurements: incoming.measurements, entry: max(0, parameters.bEntryBeat))
        let header = """
        Pair \(outgoingName) -> \(incomingName)
        A bpm \(format(outgoing.grid.bpm)) dur \(BarText.clock(durationA)) key \(outgoingKey) bands \(bandsA)
        B bpm \(format(incoming.grid.bpm)) dur \(BarText.clock(durationB)) key \(incomingKey) bands \(bandsB)
        Tempo stretch: \(String(format: "%.1f", stretchPct))% | B atmospheric intro: \(bAtmospheric ? "yes" : "no")
        Loops (2 or 4 bars only, or loopDisabled=true for straight handoff): \(offerText.isEmpty ? "none" : offerText)
        B first melodic beat: \(firstText)
        A rhythm-only bars: \(rhythm)
        Rules: choose a listed loop OR set loopDisabled=true with staggeredEQExit=true, 2-4 bar ramp, early bass swap (8-12) when A has no clean loop/sparse outro, stretch >8%, or B has an atmospheric beatless intro. Use staggeredEQExit=true whenever tonal/melodic layers overlap. B is never stretched.
        Bands that are high in both songs during the overlap will mask. Bass in both is double bass. Distant keys clash. w and c describe width and phase.
        """
        var budget = characterBudget - header.count - 8
        if budget < 200 { budget = 200 }
        let bars = BarText.window(outgoing: outgoingBars, incoming: incomingBars, budget: budget, bars: 8)
        var text = header + "\n" + bars
        if text.count > characterBudget {
            text = String(text.prefix(characterBudget))
        }
        return text
    }

    public static func estimatedTokens(_ text: String) -> Int {
        max(1, text.count / 4)
    }

    private static func format(_ bpm: Double) -> String {
        String(format: "%.2f", bpm)
    }

    private static func bandLine(_ levels: [Int]) -> String {
        zip(BarText.bandNames, levels).map { "\($0)\($1)" }.joined(separator: " ")
    }

    private static func rhythmRanges(_ bars: [BarPortrait]) -> String {
        var ranges: [String] = []
        var start: Int?
        var previous: Int?
        for bar in bars where bar.tag == "rytme" {
            if start == nil {
                start = bar.index
            } else if let previous, bar.index != previous + 1 {
                ranges.append("\(start!)-\(previous)")
                start = bar.index
            }
            previous = bar.index
        }
        if let start, let previous { ranges.append("\(start)-\(previous)") }
        return ranges.isEmpty ? "none" : ranges.joined(separator: ", ")
    }
}

public enum MixClock {
    /// mm:ss, or h:mm:ss at an hour and beyond. The model must not invent these.
    public static func stamp(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds.rounded(.down)))
        let hours = whole / 3600
        let minutes = (whole % 3600) / 60
        let secs = whole % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// When each song becomes the bass, on the mix clock. Song 0 at 0.
    /// Later songs take over at the bass swap. The onset shift is 0 here;
    /// the render may nudge B by at most 40 ms.
    public static func dominantSeconds(
        frameCounts: [Int],
        analyses: [SongAnalysis],
        parameters: [TransitionParameters]
    ) throws -> [Double] {
        guard frameCounts.count == analyses.count, analyses.count >= 2 else {
            throw PlanError("A tracklist needs at least two analysed songs.")
        }
        guard parameters.count == analyses.count - 1 else {
            throw PlanError("Each pair of songs needs its own transition settings.")
        }
        let rate = analyses[0].grid.sampleRate
        var times = [0.0]
        var cursor = 0
        var mixSeconds = 0.0
        for index in 0..<parameters.count {
            let settings = parameters[index]
            let outgoing = analyses[index].classified(settings.thresholds)
            let incoming = analyses[index + 1].classified(settings.thresholds)
            let plan = TransitionPlanner.plan(
                outgoing: outgoing,
                incoming: incoming,
                outgoingGrid: analyses[index].grid,
                incomingGrid: analyses[index + 1].grid,
                parameters: settings,
                outgoingMeasurements: analyses[index].measurements,
                incomingMeasurements: analyses[index + 1].measurements,
                outgoingSoundScores: analyses[index].soundScores,
                incomingSoundScores: analyses[index + 1].soundScores,
                outgoingFrames: frameCounts[index]
            )
            if plan.refused {
                throw PlanError(plan.refusal ?? "No clean rhythm loop.")
            }
            guard let loop = plan.loop else {
                throw PlanError("This transition has no loop.")
            }
            let geometry = try GeometryBuilder.build(
                sampleRate: rate,
                aGrid: analyses[index].grid,
                bGrid: analyses[index + 1].grid,
                aFrames: frameCounts[index],
                bFrames: frameCounts[index + 1],
                aStart: cursor,
                loopStartBeat: loop.startBeat,
                loopBeats: loop.lengthBeats,
                loopDisabled: plan.effectiveLoopDisabled(for: settings),
                loopStartTrimMs: settings.loopStartTrimMs ?? 0,
                loopEndTrimMs: settings.loopEndTrimMs ?? 0,
                rampBeats: plan.rampBeats,
                entryBeat: plan.entryBeat,
                cutStartBeat: plan.cutStartBeat,
                cutEndBeat: plan.cutEndBeat,
                swapBeat: plan.swapBeat,
                phraseCutoffBeat: plan.phraseCutoffBeat,
                vocalGuard: plan.vocalGuard,
                manualCutActive: settings.aCutFinishBeat != nil,
                extendCutByOneLoop: (!plan.effectiveLoopDisabled(for: settings)) && (settings.loopReverseMode == .forwardThenReverse),
                staggeredEQExit: plan.effectiveStaggeredEQExit(for: settings),
                bShiftSamples: 0,
                lowHz: settings.lowHz,
                highHz: settings.highHz,
                aFaderDB: settings.aFaderDB,
                bGainDB: settings.bGainDB,
                ceilingDBTP: settings.ceilingDBTP
            )
            times.append(mixSeconds + geometry.tSwap)
            mixSeconds += Double(geometry.outputFrames) / rate
            cursor = geometry.bHandoffSource
        }
        return times
    }
}

public enum ShowNotes {
    public static func fallback(names: [String], times: [Double], language: String) -> String {
        let tracklist = tracklist(names: names, times: times)
        if language == "en" {
            return sanitize("A continuous mix.\n\nElectronic music, one long shape.\n\n\(tracklist)")
        }
        return sanitize("En sammenhengende miks.\n\nElektronisk musikk, én lang bue.\n\n\(tracklist)")
    }

    public static func assemble(mood: String, genre: String, history: String, names: [String], times: [Double]) -> String {
        let body = [mood, "", genre, "", history, "", tracklist(names: names, times: times)].joined(separator: "\n")
        return sanitize(body)
    }

    public static func tracklist(names: [String], times: [Double]) -> String {
        var lines: [String] = []
        for index in 0..<names.count {
            let time = index < times.count ? times[index] : 0
            lines.append("\(MixClock.stamp(time)) \(names[index])")
        }
        return lines.joined(separator: "\n")
    }

    public static func sanitize(_ text: String) -> String {
        var cleaned = text
        for word in ["Vardøger", "Vardoger", "Vardöger", "Vardoeger"] {
            cleaned = cleaned.replacingOccurrences(of: word, with: "", options: [.caseInsensitive])
        }
        let scalars = cleaned.unicodeScalars.filter { !isEmoji($0) }
        return String(String.UnicodeScalarView(scalars))
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isEmoji(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isEmojiPresentation { return true }
        let value = scalar.value
        if value == 0xFE0F || value == 0x200D { return true }
        if (0x1F000...0x1FAFF).contains(value) { return true }
        if (0x2600...0x27BF).contains(value) { return true }
        return false
    }
}
