import Foundation

public struct PlanError: Error, CustomStringConvertible, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// 16-bit stereo samples at the file's native rate. Mono sources are duplicated.
/// These integers are what "bit-exact" compares against.
public struct SongAudio: Sendable {
    public var sampleRate: Double
    public var left: [Int16]
    public var right: [Int16]

    public var frameCount: Int { left.count }

    public init(sampleRate: Double, left: [Int16], right: [Int16]) {
        self.sampleRate = sampleRate
        self.left = left
        self.right = right
    }

    public func mono() -> [Double] {
        var out = [Double](repeating: 0, count: left.count)
        for i in 0..<left.count {
            let l = Double(left[i]) / 32768.0
            let r = i < right.count ? Double(right[i]) / 32768.0 : l
            out[i] = 0.5 * (l + r)
        }
        return out
    }
}

/// Per-beat Apple SoundAnalysis confidence scores (0...1).
public struct BeatSoundScore: Sendable, Equatable {
    public var vocal: Double
    public var melodic: Double

    public init(vocal: Double = 0, melodic: Double = 0) {
        self.vocal = vocal
        self.melodic = melodic
    }

    public var presence: Double { max(vocal, melodic) }
}

public struct SongAnalysis: Sendable {
    public var grid: BeatGrid
    public var measurements: [BeatMeasurement]
    /// Optional per-beat Apple SoundAnalysis scores (persisted in BMA2 cache; empty for BMA1).
    public var soundScores: [Int: BeatSoundScore]

    public init(
        grid: BeatGrid,
        measurements: [BeatMeasurement],
        soundScores: [Int: BeatSoundScore] = [:]
    ) {
        self.grid = grid
        self.measurements = measurements
        self.soundScores = soundScores
    }

    public func classified(_ thresholds: ClassificationThresholds) -> [ClassifiedBeat] {
        BeatClassifier.classify(measurements, thresholds: thresholds)
    }
}

/// Per-stem fade-out and fade-in durations in beats (0 = 50 ms fast click-free edge).
public struct StemFade: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    /// Allowed beat presets: 0 (50 ms), 0.5 (½b), 1, 2, 4, 8 beats.
    public static let presets: [Double] = [0, 0.5, 1, 2, 4, 8]
    public static let defaultFast = StemFade(fadeOutBeats: 0, fadeInBeats: 0)

    /// Fade-out duration in beats when entering mute (0 = 50 ms).
    public var fadeOutBeats: Double
    /// Fade-in duration in beats when leaving mute (0 = 50 ms).
    public var fadeInBeats: Double

    public init(fadeOutBeats: Double = 0, fadeInBeats: Double = 0) {
        self.fadeOutBeats = max(0, fadeOutBeats)
        self.fadeInBeats = max(0, fadeInBeats)
    }

    public var isDefault: Bool {
        abs(fadeOutBeats) < 1e-6 && abs(fadeInBeats) < 1e-6
    }

    public var description: String {
        "\(Self.compactLabel(fadeOutBeats))/\(Self.compactLabel(fadeInBeats))"
    }

    public static func compactLabel(_ beats: Double, english: Bool = true) -> String {
        if beats <= 1e-6 { return "50 ms" }
        let unit = english ? "b" : "s"
        if abs(beats - 0.5) < 1e-6 { return "½\(unit)" }
        if abs(beats - beats.rounded()) < 1e-6 {
            return "\(Int(beats.rounded()))\(unit)"
        }
        return String(format: "%.1f%@", beats, unit)
    }
}

/// Per-stem fade settings for all four Demucs stems.
public struct StemFadeSettings: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public var vocals: StemFade
    public var drums: StemFade
    public var bass: StemFade
    public var other: StemFade

    public static let defaultFast = StemFadeSettings()

    public init(
        vocals: StemFade = .defaultFast,
        drums: StemFade = .defaultFast,
        bass: StemFade = .defaultFast,
        other: StemFade = .defaultFast
    ) {
        self.vocals = vocals
        self.drums = drums
        self.bass = bass
        self.other = other
    }

    public var isDefault: Bool {
        vocals.isDefault && drums.isDefault && bass.isDefault && other.isDefault
    }

    public subscript(_ kind: StemKind) -> StemFade {
        get {
            switch kind {
            case .vocals: return vocals
            case .drums:  return drums
            case .bass:   return bass
            case .other:  return other
            }
        }
        set {
            switch kind {
            case .vocals: vocals = newValue
            case .drums:  drums = newValue
            case .bass:   bass = newValue
            case .other:  other = newValue
            }
        }
    }

    public var description: String {
        "v:\(vocals),d:\(drums),b:\(bass),o:\(other)"
    }
}

/// Manual per-transition loop reverse mode (never auto-selected by the planner).
public enum LoopReverseMode: String, Codable, Sendable, Equatable, CaseIterable {
    case off
    case reverse
    case forwardThenReverse
}

public struct TransitionParameters: Sendable, Equatable, Codable {
    /// When true, Track A plays straight through without repeating any loop slice (straight blend). Nil or false = normal looping.
    public var loopDisabled: Bool?
    /// 1, 2 or 4. Nil keeps the automatic choice (4 bars, else 2).
    public var loopBars: Int?
    /// Beat index where the loop starts. Nil keeps the automatic pick.
    public var loopStartBeat: Int?
    /// Beat-level loop length override (clamped 2...32). Takes precedence over loopBars when non-nil.
    public var loopLengthBeats: Int?
    /// Sub-beat micro-trim applied to loop start, in milliseconds (clamped -500...500). Nil = 0.
    public var loopStartTrimMs: Double?
    /// Sub-beat micro-trim applied to loop end, in milliseconds (clamped -500...500). Nil = 0.
    public var loopEndTrimMs: Double?
    public var tonalityDB: Double
    public var melodicMarginDB: Double
    public var highMarginDB: Double
    public var rampBars: Int
    public var bEntryBeat: Int
    /// Beat of B where A's mids and highs have finished fading. Nil uses the beat before B's first melody.
    public var aCutFinishBeat: Int?
    /// Downbeat of B where the bass swaps. Nil picks an early downbeat whose bass beats align with A's loop.
    public var bassSwapBeat: Int?
    public var lowHz: Double
    public var highHz: Double
    public var aFaderDB: Double
    public var bGainDB: Double
    public var ceilingDBTP: Double
    /// Fine-tuning offset (in beats, -8...+16) for melodic-clash Echo-Out release point relative to tB0.
    public var echoCutOffsetBeats: Double
    /// Per-transition teaser override. nil = Auto, true = Av (no DrumTease / SynthTease / BrightTeaser).
    public var teaserDisabled: Bool?
    /// Optional 64-bit native-rate LR24 low-pass (~300 Hz) applied only to A's looped portion.
    public var aLoopLowpass: Bool?
    /// Optional staggered 3-band Track A exit (Bass -> Highs -> Mids) after the bass swap.
    public var staggeredEQExit: Bool?
    /// Optional 4-stem mute mask applied to outgoing song A during the transition zone (nil = all stems on).
    public var aTransitionStems: StemMask?
    /// Optional 4-stem mute mask applied to incoming song B during the transition zone (nil = all stems on).
    public var bTransitionStems: StemMask?
    /// Optional per-stem fade-out/fade-in durations (in beats) for outgoing song A (nil = 50 ms fast edge).
    public var aStemFades: StemFadeSettings?
    /// Optional per-stem fade-out/fade-in durations (in beats) for incoming song B (nil = 50 ms fast edge).
    public var bStemFades: StemFadeSettings?
    /// Manual loop reverse mode (.off, .reverse, or .forwardThenReverse which extends by +1 loop).
    public var loopReverseMode: LoopReverseMode
    /// When true (with loopReverseMode != .off), fades Track A's reversed loop smoothly to silence ending at Cut (tCut1).
    public var reverseLoopFadeToCut: Bool
    /// Earliest point (0-100 % of the outgoing song) where automatic loop selection may start.
    /// Manual loopStartBeat ignores it. Falls back to the latest valid window when nothing fits.
    public var minLoopPositionPercent: Int

    /// Convenience compatibility flag (true when loopReverseMode != .off).
    public var reverseLoop: Bool {
        get { loopReverseMode != .off }
        set { loopReverseMode = newValue ? .reverse : .off }
    }

    /// True when any manual loop start, length, off, or micro-trim override is active.
    public var hasLoopOverride: Bool {
        loopDisabled == true
            || loopStartBeat != nil
            || loopBars != nil
            || loopLengthBeats != nil
            || abs(loopStartTrimMs ?? 0) > 1e-6
            || abs(loopEndTrimMs ?? 0) > 1e-6
    }

    /// Clears all manual loop start, length, off, and micro-trim overrides back to Auto.
    public mutating func resetLoopOverrides() {
        loopDisabled = nil
        loopStartBeat = nil
        loopBars = nil
        loopLengthBeats = nil
        loopStartTrimMs = nil
        loopEndTrimMs = nil
    }

    public init(
        loopDisabled: Bool? = nil,
        loopBars: Int? = nil,
        loopStartBeat: Int? = nil,
        loopLengthBeats: Int? = nil,
        loopStartTrimMs: Double? = nil,
        loopEndTrimMs: Double? = nil,
        tonalityDB: Double = 6,
        melodicMarginDB: Double = 8,
        highMarginDB: Double = 12,
        rampBars: Int = 8,
        bEntryBeat: Int = 0,
        aCutFinishBeat: Int? = nil,
        bassSwapBeat: Int? = nil,
        lowHz: Double = 200,
        highHz: Double = 4000,
        aFaderDB: Double = 0.0,
        bGainDB: Double = 0,
        ceilingDBTP: Double = -1,
        echoCutOffsetBeats: Double = 0.0,
        teaserDisabled: Bool? = nil,
        aLoopLowpass: Bool? = nil,
        staggeredEQExit: Bool? = nil,
        aTransitionStems: StemMask? = nil,
        bTransitionStems: StemMask? = nil,
        aStemFades: StemFadeSettings? = nil,
        bStemFades: StemFadeSettings? = nil,
        loopReverseMode: LoopReverseMode = .off,
        reverseLoop: Bool? = nil,
        reverseLoopFadeToCut: Bool = false,
        minLoopPositionPercent: Int = 70
    ) {
        self.minLoopPositionPercent = minLoopPositionPercent
        self.loopDisabled = loopDisabled
        self.loopBars = loopBars
        self.loopStartBeat = loopStartBeat
        self.loopLengthBeats = loopLengthBeats
        self.loopStartTrimMs = loopStartTrimMs
        self.loopEndTrimMs = loopEndTrimMs
        self.tonalityDB = tonalityDB
        self.melodicMarginDB = melodicMarginDB
        self.highMarginDB = highMarginDB
        self.rampBars = rampBars
        self.bEntryBeat = bEntryBeat
        self.aCutFinishBeat = aCutFinishBeat
        self.bassSwapBeat = bassSwapBeat
        self.lowHz = lowHz
        self.highHz = highHz
        self.aFaderDB = aFaderDB
        self.bGainDB = bGainDB
        self.ceilingDBTP = ceilingDBTP
        self.echoCutOffsetBeats = echoCutOffsetBeats
        self.teaserDisabled = teaserDisabled
        self.aLoopLowpass = aLoopLowpass
        self.staggeredEQExit = staggeredEQExit
        self.aTransitionStems = aTransitionStems
        self.bTransitionStems = bTransitionStems
        self.aStemFades = aStemFades
        self.bStemFades = bStemFades
        if loopReverseMode != .off {
            self.loopReverseMode = loopReverseMode
        } else if let legacy = reverseLoop {
            self.loopReverseMode = legacy ? .reverse : .off
        } else {
            self.loopReverseMode = .off
        }
        self.reverseLoopFadeToCut = reverseLoopFadeToCut
    }

    private enum CodingKeys: String, CodingKey {
        case loopDisabled, loopBars, loopStartBeat, loopLengthBeats, loopStartTrimMs, loopEndTrimMs
        case tonalityDB, melodicMarginDB, highMarginDB
        case rampBars, bEntryBeat, aCutFinishBeat, bassSwapBeat
        case lowHz, highHz, aFaderDB, bGainDB, ceilingDBTP, echoCutOffsetBeats, teaserDisabled, aLoopLowpass, staggeredEQExit
        case aTransitionStems, bTransitionStems, aStemFades, bStemFades
        case loopReverseMode, reverseLoop, reverseLoopFadeToCut
        case minLoopPositionPercent
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(loopDisabled, forKey: .loopDisabled)
        try c.encodeIfPresent(loopBars, forKey: .loopBars)
        try c.encodeIfPresent(loopStartBeat, forKey: .loopStartBeat)
        try c.encodeIfPresent(loopLengthBeats, forKey: .loopLengthBeats)
        try c.encodeIfPresent(loopStartTrimMs, forKey: .loopStartTrimMs)
        try c.encodeIfPresent(loopEndTrimMs, forKey: .loopEndTrimMs)
        try c.encode(tonalityDB, forKey: .tonalityDB)
        try c.encode(melodicMarginDB, forKey: .melodicMarginDB)
        try c.encode(highMarginDB, forKey: .highMarginDB)
        try c.encode(rampBars, forKey: .rampBars)
        try c.encode(bEntryBeat, forKey: .bEntryBeat)
        try c.encodeIfPresent(aCutFinishBeat, forKey: .aCutFinishBeat)
        try c.encodeIfPresent(bassSwapBeat, forKey: .bassSwapBeat)
        try c.encode(lowHz, forKey: .lowHz)
        try c.encode(highHz, forKey: .highHz)
        try c.encode(aFaderDB, forKey: .aFaderDB)
        try c.encode(bGainDB, forKey: .bGainDB)
        try c.encode(ceilingDBTP, forKey: .ceilingDBTP)
        try c.encode(echoCutOffsetBeats, forKey: .echoCutOffsetBeats)
        try c.encodeIfPresent(teaserDisabled, forKey: .teaserDisabled)
        try c.encodeIfPresent(aLoopLowpass, forKey: .aLoopLowpass)
        try c.encodeIfPresent(staggeredEQExit, forKey: .staggeredEQExit)
        try c.encodeIfPresent(aTransitionStems, forKey: .aTransitionStems)
        try c.encodeIfPresent(bTransitionStems, forKey: .bTransitionStems)
        try c.encodeIfPresent(aStemFades, forKey: .aStemFades)
        try c.encodeIfPresent(bStemFades, forKey: .bStemFades)
        try c.encode(loopReverseMode, forKey: .loopReverseMode)
        try c.encode(reverseLoopFadeToCut, forKey: .reverseLoopFadeToCut)
        try c.encode(minLoopPositionPercent, forKey: .minLoopPositionPercent)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.loopDisabled = try c.decodeIfPresent(Bool.self, forKey: .loopDisabled)
        self.loopBars = try c.decodeIfPresent(Int.self, forKey: .loopBars)
        self.loopStartBeat = try c.decodeIfPresent(Int.self, forKey: .loopStartBeat)
        self.loopLengthBeats = try c.decodeIfPresent(Int.self, forKey: .loopLengthBeats)
        self.loopStartTrimMs = try c.decodeIfPresent(Double.self, forKey: .loopStartTrimMs)
        self.loopEndTrimMs = try c.decodeIfPresent(Double.self, forKey: .loopEndTrimMs)
        self.tonalityDB = try c.decodeIfPresent(Double.self, forKey: .tonalityDB) ?? 6
        self.melodicMarginDB = try c.decodeIfPresent(Double.self, forKey: .melodicMarginDB) ?? 8
        self.highMarginDB = try c.decodeIfPresent(Double.self, forKey: .highMarginDB) ?? 12
        self.rampBars = try c.decodeIfPresent(Int.self, forKey: .rampBars) ?? 8
        self.bEntryBeat = try c.decodeIfPresent(Int.self, forKey: .bEntryBeat) ?? 0
        self.aCutFinishBeat = try c.decodeIfPresent(Int.self, forKey: .aCutFinishBeat)
        self.bassSwapBeat = try c.decodeIfPresent(Int.self, forKey: .bassSwapBeat)
        self.lowHz = try c.decodeIfPresent(Double.self, forKey: .lowHz) ?? 200
        self.highHz = try c.decodeIfPresent(Double.self, forKey: .highHz) ?? 4000
        self.aFaderDB = try c.decodeIfPresent(Double.self, forKey: .aFaderDB) ?? 0.0
        self.bGainDB = try c.decodeIfPresent(Double.self, forKey: .bGainDB) ?? 0
        self.ceilingDBTP = try c.decodeIfPresent(Double.self, forKey: .ceilingDBTP) ?? -1
        self.echoCutOffsetBeats = try c.decodeIfPresent(Double.self, forKey: .echoCutOffsetBeats) ?? 0.0
        self.teaserDisabled = try c.decodeIfPresent(Bool.self, forKey: .teaserDisabled)
        self.aLoopLowpass = try c.decodeIfPresent(Bool.self, forKey: .aLoopLowpass)
        self.staggeredEQExit = try c.decodeIfPresent(Bool.self, forKey: .staggeredEQExit)
        self.aTransitionStems = try c.decodeIfPresent(StemMask.self, forKey: .aTransitionStems)
        self.bTransitionStems = try c.decodeIfPresent(StemMask.self, forKey: .bTransitionStems)
        self.aStemFades = try c.decodeIfPresent(StemFadeSettings.self, forKey: .aStemFades)
        self.bStemFades = try c.decodeIfPresent(StemFadeSettings.self, forKey: .bStemFades)
        if let mode = try c.decodeIfPresent(LoopReverseMode.self, forKey: .loopReverseMode) {
            self.loopReverseMode = mode
        } else if let legacy = try c.decodeIfPresent(Bool.self, forKey: .reverseLoop), legacy {
            self.loopReverseMode = .reverse
        } else {
            self.loopReverseMode = .off
        }
        self.reverseLoopFadeToCut = try c.decodeIfPresent(Bool.self, forKey: .reverseLoopFadeToCut) ?? false
        self.minLoopPositionPercent = try c.decodeIfPresent(Int.self, forKey: .minLoopPositionPercent) ?? 70
    }

    public static let v7 = TransitionParameters()

    public var thresholds: ClassificationThresholds {
        ClassificationThresholds(
            tonalityDB: tonalityDB,
            melodicMarginDB: melodicMarginDB,
            highMarginDB: highMarginDB
        )
    }
}

/// Adaptive vocal-clash guard: when both A's loop and B's intro have active vocals during
/// A's vocal fade-out window, holds B's mid/vocal band hidden until A's voice has faded down,
/// then reveals B's mid band smoothly while keeping B's highs, DrumTease, and A's bass steady.
public struct VocalGuard: Sendable, Equatable {
    public var bMidRevealStartBeat: Int
    public var bMidRevealEndBeat: Int
    public var bFirstVocalBeat: Int
    public var aLoopMaxVocal: Double
    public var bIntroMaxVocal: Double

    public init(
        bMidRevealStartBeat: Int,
        bMidRevealEndBeat: Int,
        bFirstVocalBeat: Int,
        aLoopMaxVocal: Double,
        bIntroMaxVocal: Double
    ) {
        self.bMidRevealStartBeat = bMidRevealStartBeat
        self.bMidRevealEndBeat = bMidRevealEndBeat
        self.bFirstVocalBeat = bFirstVocalBeat
        self.aLoopMaxVocal = aLoopMaxVocal
        self.bIntroMaxVocal = bIntroMaxVocal
    }
}

public struct TransitionPlan: Sendable {
    public var loop: LoopPick?
    public var rampBeats: Int
    public var entryBeat: Int
    public var cutStartBeat: Int
    public var cutEndBeat: Int
    public var swapBeat: Int
    public var swapCompromised: Bool
    /// Automatic phrase-end cutoff downbeat of B (nil when no phrase-end cutoff is active).
    public var phraseCutoffBeat: Int?
    /// Adaptive vocal-clash guard (nil when A and B do not have overlapping vocals).
    public var vocalGuard: VocalGuard?
    /// Adaptive on-beat melodic-clash cut: when both A's loop and B's opening carry strong
    /// non-vocal melodies, cut A's mids/highs crisply on tB0 and bring B's mids/highs in on tB0.
    public var melodicClashCut: Bool
    /// Automatic straight atmospheric handoff (Loop = Off) when Track A has a sparse/polyrhythmic
    /// outro and either tempo stretch > 8% or Track B has a beatless atmospheric intro.
    public var autoLoopDisabled: Bool
    /// Automatic staggered 3-band Track A exit (Bass -> Highs -> Mids) for straight handoffs
    /// or overlapping tonal transitions when the user has not explicitly overridden staggeredEQExit.
    public var autoStaggeredEQExit: Bool
    public var warnings: [String]
    public var refused: Bool
    public var refusal: String?

    public init(
        loop: LoopPick?,
        rampBeats: Int,
        entryBeat: Int,
        cutStartBeat: Int,
        cutEndBeat: Int,
        swapBeat: Int,
        swapCompromised: Bool,
        phraseCutoffBeat: Int? = nil,
        vocalGuard: VocalGuard? = nil,
        melodicClashCut: Bool = false,
        autoLoopDisabled: Bool = false,
        autoStaggeredEQExit: Bool = false,
        warnings: [String],
        refused: Bool,
        refusal: String?
    ) {
        self.loop = loop
        self.rampBeats = rampBeats
        self.entryBeat = entryBeat
        self.cutStartBeat = cutStartBeat
        self.cutEndBeat = cutEndBeat
        self.swapBeat = swapBeat
        self.swapCompromised = swapCompromised
        self.phraseCutoffBeat = phraseCutoffBeat
        self.vocalGuard = vocalGuard
        self.melodicClashCut = melodicClashCut
        self.autoLoopDisabled = autoLoopDisabled
        self.autoStaggeredEQExit = autoStaggeredEQExit
        self.warnings = warnings
        self.refused = refused
        self.refusal = refusal
    }

    /// Effective Loop Off state: explicit user setting wins over automatic straight handoff.
    public func effectiveLoopDisabled(for parameters: TransitionParameters) -> Bool {
        if let explicit = parameters.loopDisabled { return explicit }
        return autoLoopDisabled
    }

    /// Effective 3-Band Exit state: explicit user setting wins over automatic 3-band exit.
    public func effectiveStaggeredEQExit(for parameters: TransitionParameters) -> Bool {
        if let explicit = parameters.staggeredEQExit { return explicit }
        return autoStaggeredEQExit
    }
}

public struct TransitionTimeline: Sendable {
    public var loopDisabled: Bool
    public var loopStart: Double
    public var loopLength: Double
    public var bEntry: Double
    public var rampEnd: Double
    public var cutStart: Double
    public var cutEnd: Double
    public var swap: Double
    public var staggerHighEnd: Double?
    public var staggerEnd: Double?
    public var exactUntil: Double
    public var exactBFrom: Double
    public var windowStart: Double
    public var windowEnd: Double

    public init(
        loopDisabled: Bool = false,
        loopStart: Double,
        loopLength: Double,
        bEntry: Double,
        rampEnd: Double,
        cutStart: Double,
        cutEnd: Double,
        swap: Double,
        staggerHighEnd: Double? = nil,
        staggerEnd: Double? = nil,
        exactUntil: Double,
        exactBFrom: Double,
        windowStart: Double,
        windowEnd: Double
    ) {
        self.loopDisabled = loopDisabled
        self.loopStart = loopStart
        self.loopLength = loopLength
        self.bEntry = bEntry
        self.rampEnd = rampEnd
        self.cutStart = cutStart
        self.cutEnd = cutEnd
        self.swap = swap
        self.staggerHighEnd = staggerHighEnd
        self.staggerEnd = staggerEnd
        self.exactUntil = exactUntil
        self.exactBFrom = exactBFrom
        self.windowStart = windowStart
        self.windowEnd = windowEnd
    }
}

public struct RenderedSpan: Sendable {
    public var left: [Int16]
    public var right: [Int16]
    public var sampleRate: Double
    /// Source frame of A stored in `left[0]`. Earlier frames are a raw copy the caller writes itself.
    public var aSourceStart: Int
    /// Timeline length from the requested start through the B handoff, in frames.
    public var timelineFrames: Int
    /// Timeline index where the raw copy of A ends and dither begins.
    public var aExactUntil: Int
    /// Timeline index where B is raw again. Equal to `timelineFrames` for a span that stops at the handoff.
    public var bExactFrom: Int
    /// Frame of B that continues the mix after this span.
    public var bHandoffSource: Int
    public var bShiftSamples: Int
    public var measurements: MixMeasurements
    public var warnings: [String]

    public init(
        left: [Int16],
        right: [Int16],
        sampleRate: Double,
        aSourceStart: Int,
        timelineFrames: Int,
        aExactUntil: Int,
        bExactFrom: Int,
        bHandoffSource: Int,
        bShiftSamples: Int,
        measurements: MixMeasurements,
        warnings: [String]
    ) {
        self.left = left
        self.right = right
        self.sampleRate = sampleRate
        self.aSourceStart = aSourceStart
        self.timelineFrames = timelineFrames
        self.aExactUntil = aExactUntil
        self.bExactFrom = bExactFrom
        self.bHandoffSource = bHandoffSource
        self.bShiftSamples = bShiftSamples
        self.measurements = measurements
        self.warnings = warnings
    }
}
