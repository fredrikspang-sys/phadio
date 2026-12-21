#if os(macOS)
import AppKit
import AVFoundation
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import BeatmatchEngine
import BeatmatchRubberBand

struct SongItem: Identifiable, Sendable {
    var id: UUID
    var url: URL
    var audio: SongAudio
    var analysis: SongAnalysis?
    var progress: String
    let fingerprint: String

    init(id: UUID, url: URL, audio: SongAudio, analysis: SongAnalysis?, progress: String) {
        self.id = id
        self.url = url
        self.audio = audio
        self.analysis = analysis
        self.progress = progress
        let duration = Double(audio.frameCount) / max(audio.sampleRate, 1)
        self.fingerprint = IntensityExampleStore.fingerprint(
            fileName: url.lastPathComponent,
            duration: duration,
            sampleRate: audio.sampleRate
        )
    }
}

/// Isolated playhead state so 20 Hz playback ticks only redraw the thin playhead
/// overlay and never invalidate the sidebar, IntensityPane, PlaylistOverview, or
/// waveform canvases.
@MainActor
final class PlayheadState: ObservableObject {
    @Published var position: Double = 0
    @Published var soloSongID: UUID?
}

struct UIError: Error, Sendable {
    let message: String
}


enum AppMode: String, CaseIterable, Identifiable, Sendable {
    case prepare = "Forbered"
    case live = "Live"
    var id: String { rawValue }
    var localizedLabel: String {
        switch self {
        case .prepare: return L("Forbered", "Prepare")
        case .live: return "Live"
        }
    }
}

enum IntensitySource: String, Codable, CaseIterable, Sendable {
    case acoustic
    case personal
    case ai

    var title: String {
        switch self {
        case .acoustic: return L("Lydanalyse", "Audio Analysis")
        case .personal: return L("Egen modell", "Personal Model")
        case .ai: return L("AI-intensitet", "AI Intensity")
        }
    }
}

struct SavedAIIntensity: Codable, Sendable, Equatable {
    var score: Int
    var reason: String

    init(score: Int, reason: String) {
        self.score = min(100, max(0, score))
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let score = try container.decodeIfPresent(Int.self, forKey: .score) ?? 50
        let reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
        self.init(score: score, reason: reason)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(score, forKey: .score)
        try container.encode(reason, forKey: .reason)
    }

    private enum CodingKeys: String, CodingKey {
        case score, reason
    }
}

struct SavedSession: Codable, Sendable {
    var schemaVersion: Int?
    var paths: [String]
    var parameters: [String: TransitionParameters]
    var intensity: [Double]
    var lockEnds: Bool
    var aiIntensity: [String: SavedAIIntensity]
    var useAIIntensity: Bool
    var intensitySource: String
    var approved: [String: Bool]?
    var hotCues: [String: [Int: Int]]?

    init(
        schemaVersion: Int? = 1,
        paths: [String],
        parameters: [String: TransitionParameters],
        intensity: [Double],
        lockEnds: Bool,
        aiIntensity: [String: SavedAIIntensity],
        useAIIntensity: Bool,
        intensitySource: String,
        approved: [String: Bool]? = nil,
        hotCues: [String: [Int: Int]]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.paths = paths
        self.parameters = parameters
        self.intensity = intensity
        self.lockEnds = lockEnds
        self.aiIntensity = aiIntensity
        self.useAIIntensity = useAIIntensity
        self.intensitySource = intensitySource
        self.approved = approved
        self.hotCues = hotCues
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
        paths = try container.decode([String].self, forKey: .paths)
        parameters = try container.decode([String: TransitionParameters].self, forKey: .parameters)
        intensity = try container.decodeIfPresent([Double].self, forKey: .intensity) ?? IntensityCurve.calmPeakCalm.values
        lockEnds = try container.decodeIfPresent(Bool.self, forKey: .lockEnds) ?? false
        aiIntensity = try container.decodeIfPresent([String: SavedAIIntensity].self, forKey: .aiIntensity) ?? [:]
        useAIIntensity = try container.decodeIfPresent(Bool.self, forKey: .useAIIntensity) ?? false
        if let stored = try container.decodeIfPresent(String.self, forKey: .intensitySource) {
            intensitySource = stored
        } else {
            intensitySource = useAIIntensity ? IntensitySource.ai.rawValue : IntensitySource.acoustic.rawValue
        }
        approved = try container.decodeIfPresent([String: Bool].self, forKey: .approved)
        hotCues = try container.decodeIfPresent([String: [Int: Int]].self, forKey: .hotCues)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let schemaVersion {
            try container.encode(schemaVersion, forKey: .schemaVersion)
        }
        try container.encode(paths, forKey: .paths)
        try container.encode(parameters, forKey: .parameters)
        try container.encode(intensity, forKey: .intensity)
        try container.encode(lockEnds, forKey: .lockEnds)
        try container.encode(aiIntensity, forKey: .aiIntensity)
        try container.encode(useAIIntensity, forKey: .useAIIntensity)
        try container.encode(intensitySource, forKey: .intensitySource)
        if let approved, !approved.isEmpty {
            try container.encode(approved, forKey: .approved)
        }
        if let hotCues, !hotCues.isEmpty {
            try container.encode(hotCues, forKey: .hotCues)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, paths, parameters, intensity, lockEnds, aiIntensity, useAIIntensity, intensitySource, approved, hotCues
    }
}

@MainActor
final class PlaylistModel: ObservableObject {
    @Published var songs: [SongItem] = []
    @Published var selection: UUID? {
        didSet {
            if selection != oldValue {
                soloSongID = nil
                flushPendingSessionSaveInBackground()
            }
        }
    }
    @Published var parameters: [String: TransitionParameters] = [:]
    @Published var measurements: [String: MixMeasurements] = [:]
    @Published var renderWarnings: [String: [String]] = [:]
    @Published var status = L("Legg til 16-bit WAV. Phadio sampler ikke om.", "Add 16-bit WAV files. Phadio never resamples.")
    /// Antall pågående render-jobber (overgang/forhåndsvisning/miks). Telles ned i defer.
    @Published var busyCount = 0
    @Published var stemSeparationProgress: [String: Double] = [:]
    @Published var stemSeparationError: String? = nil
    @Published var stemCacheVersion: Int = 0
    private var stemCacheStatusMemo: [String: Bool] = [:]
    private var stemCacheMemoVersion: Int = -1
    private var loopEarCheckWorkItem: DispatchWorkItem?
    private var sessionSaveWorkItem: DispatchWorkItem?
    private var pendingSessionSave = false
    private var lastWrittenSessionData: Data?
    private var terminateObserver: NSObjectProtocol?
    private static let sessionIOQueue = DispatchQueue(label: "phadio.session.io", qos: .utility)
    @Published var busyKind = ""
    var busy: Bool { busyCount > 0 }
    enum InspectorTab: String, CaseIterable, Identifiable {
        case measurements = "Målinger"
        case assistant = "Assistent"
        case report = "Rapport"
        case description = "Beskrivelse"
        var id: String { rawValue }
        var localizedLabel: String {
            switch self {
            case .measurements: return L("Målinger", "Measurements")
            case .assistant: return L("Assistent", "Assistant")
            case .report: return L("Rapport", "Report")
            case .description: return L("Beskrivelse", "Description")
            }
        }
    }

    enum MonitorSolo: String, CaseIterable, Identifiable {
        case mix = "Miks"
        case a = "A"
        case b = "B"
        var id: String { rawValue }
        var localizedLabel: String {
            switch self {
            case .mix: return L("Miks", "Mix")
            case .a: return "A"
            case .b: return "B"
            }
        }
    }

    enum SidebarFilter: String, CaseIterable, Identifiable {
        case all = "Alle"
        case warnings = "Advarsler"
        case unapproved = "Ugodkjent"
        case manual = "Manuelle"
        var id: String { rawValue }
        var localizedLabel: String {
            switch self {
            case .all: return L("Alle", "All")
            case .warnings: return L("Advarsler", "Warnings")
            case .unapproved: return L("Ugodkjent", "Unapproved")
            case .manual: return L("Manuelle", "Manual")
            }
        }
    }

    @Published var inspectorTab: InspectorTab = .measurements
    @Published var showManualNumbers = false
    @Published var showEQPopover = false
    @Published var abAutoCompare = false
    @Published var monitorSolo: MonitorSolo = .mix
    @Published var sidebarFilter: SidebarFilter = .all
    @Published var approvedTransitions: [String: Bool] = [:]
    @Published var hotCues: [String: [Int: Int]] = [:]
    @Published var rgbWaveforms: [UUID: RGBWaveformPyramid] = [:]
    @Published var useRGBWaveforms = true
    @Published var dropTargeted = false
    @Published var confirmReAutoMix = false
    @Published var rematchPreview: RematchPreview?

    private var undoStacks: [String: [TransitionParameters]] = [:]
    private var redoStacks: [String: [TransitionParameters]] = [:]
    @Published var portraits: [UUID: SongPortrait] = [:] {
        didSet { portraitRevision += 1 }
    }
    @Published var waveforms: [UUID: WaveformPyramid] = [:]
    /// Øverste bølgeform: false = Overgang (overgangsvinduet), true = Avspilling (hele låten).
    @Published var wholeSongView = false {
        didSet {
            if !wholeSongView {
                soloSongID = nil
            }
        }
    }
    @Published var suggestions: [String: MixDecision] = [:]
    @Published var explanations: [String: String] = [:]
    @Published var reportSummaries: [String: String] = [:]
    @Published var reports: [String: QualityReport] = [:]
    @Published var briefs: [String: String] = [:]
    @Published var youtubeText = ""
    @Published var youtubeLanguage = "no"
    @Published var assistantNote = ""
    @Published var assistantBusy = false
    @Published var previewClip: PreviewClip?
    var previewKey = ""
    @Published var previewWave: WaveformPyramid?
    let playheadState = PlayheadState()
    var playhead: Double {
        get { playheadState.position }
        set {
            if playheadState.position != newValue {
                playheadState.position = newValue
            }
        }
    }
    @Published var appMode: AppMode = .prepare
    @Published var playing = false
    @Published var playbackPaused = false
    @Published var loopPlayback = false
    @Published var playbackError = ""
    var activeClip: PreviewClip?
    var auditionClip: PreviewClip?
    var auditionKey = ""
    var playToken = 0
    var bufferToken = 0
    /// True while the user is dragging the playhead so tickPlayhead does not fight the pointer.
    var scrubbing = false
    /// When playing a full source song directly outside the transition excerpt in Avspilling,
    /// holds that song's ID so playhead draws and controls operate in that song's file time.
    var soloSongID: UUID? {
        get { playheadState.soloSongID }
        set {
            if playheadState.soloSongID != newValue {
                playheadState.soloSongID = newValue
            }
        }
    }
    /// Token of the play that is allowed to show "Klargjør avspilling…".
    /// Pause, stop, and a newer play clear it so a late render cannot stick the banner.
    @Published var preparingToken = 0
    var resumeByReplay = false
    @Published var pendingOrder: [Int] = []
    @Published var orderReasons: [String] = []
    @Published var intensityCurve = IntensityCurve.calmPeakCalm
    @Published var lockSongEnds = false
    @Published var intensityDraft: IntensityDraft?
    /// Song under the pointer in the intensity diagram. Cleared when the pointer leaves.
    @Published var hoveredSongID: UUID?
    /// On-device intensity ratings keyed by the song file path.
    @Published var aiIntensity: [String: SavedAIIntensity] = [:] {
        didSet { intensityRevision += 1 }
    }
    @Published var intensitySource: IntensitySource = .acoustic
    /// Listener ratings and the trained model. These files outlive session.json.
    @Published var intensityExamples = IntensityExampleStore() {
        didSet {
            intensityRevision += 1
            rebuildIntensityIndexes()
        }
    }
    @Published var intensityModel: IntensityModel? {
        didSet { intensityRevision += 1 }
    }
    /// Manual intensity rankings 1–4 from the playlist on the left.
    @Published var intensityRankings = IntensityRankStore() {
        didSet {
            intensityRevision += 1
            rebuildIntensityIndexes()
        }
    }
    @Published var intensityRatingDraft: Double = 0.5
    @Published var intensityAIBusy = false
    @Published var intensityAIStatus = ""
    var intensityAIToken = 0
    @Published var waveformBusy: Set<UUID> = []
    @Published var trainingCatalog = TrainingCatalog.empty
    @Published var trainingNote = ""
    @Published var trainingProgress: Double = 0
    @Published var trainingBusy = false
    @Published var drumThresholds = DrumAlone.Thresholds.standard

    let player = PreviewPlayer()
    private var loadedSession = false
    /// Saved path -> index while restoring a session so concurrent WAV reads keep the saved order.
    private var restoringOrder: [String: Int] = [:]
    private var restoringCount = 0
    /// Paths whose WAV read is in flight. Checked again before the row is appended.
    @Published private(set) var importingPaths = Set<String>()

    private struct PlanCacheKey: Equatable {
        var fromID: UUID
        var toID: UUID
        var settings: TransitionParameters
        var fromHasAnalysis: Bool
        var toHasAnalysis: Bool
        var analysisRevision: Int
        var portraitRevision: Int
    }

    struct IntensityCacheKey: Equatable {
        var songIDs: [UUID]
        var analysisRevision: Int
        var portraitRevision: Int
        var intensityRevision: Int
        var source: IntensitySource
    }

    var analysisRevision = 0
    private var portraitRevision = 0
    private var intensityRevision = 0
    private var planCache: [String: (key: PlanCacheKey, plan: TransitionPlan?)] = [:]
    private var timelineCache: [String: (key: PlanCacheKey, timeline: TransitionTimeline?)] = [:]
    var intensityCache: (key: IntensityCacheKey, values: [Double])?
    var rankByFingerprint: [String: Int] = [:]
    var rankEntryByFingerprint: [String: IntensityRankEntry] = [:]
    var exampleByFingerprint: [String: IntensityExample] = [:]

    func rebuildIntensityIndexes() {
        rankByFingerprint = Dictionary(
            intensityRankings.rankings.map { ($0.fingerprint, $0.rank) },
            uniquingKeysWith: { _, latest in latest }
        )
        rankEntryByFingerprint = Dictionary(
            intensityRankings.rankings.map { ($0.fingerprint, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        exampleByFingerprint = Dictionary(
            intensityExamples.examples.map { ($0.fingerprint, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    func currentIntensityCacheKey() -> IntensityCacheKey {
        IntensityCacheKey(
            songIDs: songs.map(\.id),
            analysisRevision: analysisRevision,
            portraitRevision: portraitRevision,
            intensityRevision: intensityRevision,
            source: intensitySource
        )
    }

    private func planCacheKey(from: SongItem, to: SongItem) -> PlanCacheKey {
        PlanCacheKey(
            fromID: from.id,
            toID: to.id,
            settings: settings(from: from, to: to),
            fromHasAnalysis: from.analysis != nil,
            toHasAnalysis: to.analysis != nil,
            analysisRevision: analysisRevision,
            portraitRevision: portraitRevision
        )
    }

    func pairKey(_ a: SongItem, _ b: SongItem) -> String {
        a.url.path + "\n" + b.url.path
    }

    func settings(from: SongItem, to: SongItem) -> TransitionParameters {
        if abAutoCompare { return .v7 }
        return parameters[pairKey(from, to)] ?? .v7
    }

    /// Always returns the user's saved manual parameters (never overridden by A/B Auto compare).
    func savedSettings(from: SongItem, to: SongItem) -> TransitionParameters {
        parameters[pairKey(from, to)] ?? .v7
    }

    func monitorParameters(base: TransitionParameters, forSave: Bool) -> TransitionParameters {
        guard !forSave else { return base }
        var p = base
        switch monitorSolo {
        case .mix:
            return p
        case .a:
            p.bGainDB = -120.0
            return p
        case .b:
            p.aFaderDB = -120.0
            return p
        }
    }

    func binding(from: SongItem, to: SongItem) -> Binding<TransitionParameters> {
        let key = pairKey(from, to)
        return Binding(
            get: { self.abAutoCompare ? .v7 : (self.parameters[key] ?? .v7) },
            set: { newValue in
                if self.abAutoCompare { self.abAutoCompare = false }
                self.parameters[key] = newValue
                self.measurements[key] = nil
                self.renderWarnings[key] = nil
                self.saveSession()
            }
        )
    }

    func recordUndo(from: SongItem, to: SongItem) {
        let key = pairKey(from, to)
        let current = parameters[key] ?? .v7
        var stack = undoStacks[key] ?? []
        if stack.last != current {
            stack.append(current)
            if stack.count > 60 { stack.removeFirst(stack.count - 60) }
            undoStacks[key] = stack
            redoStacks[key] = []
        }
    }

    func canUndo(from: SongItem, to: SongItem) -> Bool {
        !(undoStacks[pairKey(from, to)] ?? []).isEmpty
    }

    func canRedo(from: SongItem, to: SongItem) -> Bool {
        !(redoStacks[pairKey(from, to)] ?? []).isEmpty
    }

    func undoTransition(from: SongItem, to: SongItem) {
        let key = pairKey(from, to)
        guard var stack = undoStacks[key], let prev = stack.popLast() else { return }
        undoStacks[key] = stack
        let current = parameters[key] ?? .v7
        var redo = redoStacks[key] ?? []
        redo.append(current)
        redoStacks[key] = redo
        abAutoCompare = false
        parameters[key] = (prev == .v7) ? nil : prev
        measurements[key] = nil
        renderWarnings[key] = nil
        saveSession()
        status = L("Angret overgangsendring.", "Undid transition edit.")
    }

    func redoTransition(from: SongItem, to: SongItem) {
        let key = pairKey(from, to)
        guard var redo = redoStacks[key], let nextVal = redo.popLast() else { return }
        redoStacks[key] = redo
        let current = parameters[key] ?? .v7
        var stack = undoStacks[key] ?? []
        stack.append(current)
        undoStacks[key] = stack
        abAutoCompare = false
        parameters[key] = (nextVal == .v7) ? nil : nextVal
        measurements[key] = nil
        renderWarnings[key] = nil
        saveSession()
        status = L("Gjorde om overgangsendring.", "Redid transition edit.")
    }

    func isApproved(from: SongItem, to: SongItem) -> Bool {
        approvedTransitions[pairKey(from, to)] == true
    }

    func toggleApproved(from: SongItem, to: SongItem) {
        let key = pairKey(from, to)
        if approvedTransitions[key] == true {
            approvedTransitions.removeValue(forKey: key)
        } else {
            approvedTransitions[key] = true
        }
        saveSession()
    }

    var totalTransitionCount: Int {
        max(0, songs.count - 1)
    }

    var approvedTransitionCount: Int {
        guard songs.count >= 2 else { return 0 }
        var count = 0
        for i in 0..<(songs.count - 1) {
            if isApproved(from: songs[i], to: songs[i + 1]) { count += 1 }
        }
        return count
    }

    func matchesSidebarFilter(_ song: SongItem) -> Bool {
        if sidebarFilter == .all { return true }
        guard let next = next(after: song) else { return false }
        let key = pairKey(song, next)
        switch sidebarFilter {
        case .all:
            return true
        case .warnings:
            let p = plan(from: song, to: next)
            let m = measurements[key]
            return p?.refused == true || (p?.warnings.isEmpty == false) || (renderWarnings[key]?.isEmpty == false) || (m.map { $0.safetyGainDB < -0.05 } ?? false)
        case .unapproved:
            return !isApproved(from: song, to: next)
        case .manual:
            return hasManualOverrides(from: song, to: next)
        }
    }

    func jumpToCut(from: SongItem, to: SongItem) {
        guard let tl = timeline(from: from, to: to) else { return }
        let bar = (to.analysis?.grid.period ?? from.analysis?.grid.period ?? 0.5) * 4.0
        let bounds = contentBounds(from: from, to: to)
        let target = max(bounds.start, min(bounds.end - 0.5, tl.cutStart - 2.0 * bar))
        seekShown(from: from, to: to, time: target)
        if !playing || playbackPaused {
            playShown(from: from, to: to, at: target)
        }
    }

    func song(_ id: UUID) -> SongItem? {
        songs.first { $0.id == id }
    }

    func next(after item: SongItem) -> SongItem? {
        guard let index = songs.firstIndex(where: { $0.id == item.id }), index + 1 < songs.count else { return nil }
        return songs[index + 1]
    }

    func selectedTransition() -> (from: SongItem, to: SongItem)? {
        guard let id = selection, let from = song(id), let to = next(after: from) else { return nil }
        return (from, to)
    }

    func selectAdjacentSong(by delta: Int) {
        guard !songs.isEmpty else { return }
        if let id = selection, let idx = songs.firstIndex(where: { $0.id == id }) {
            let nextIdx = max(0, min(songs.count - 1, idx + delta))
            selection = songs[nextIdx].id
        } else {
            selection = songs.first?.id
        }
    }

    func stepLoopStart(from: SongItem, to: SongItem, byBeats delta: Int) {
        let current = settings(from: from, to: to)
        let currentPlan = plan(from: from, to: to)
        let baseStart = current.loopStartBeat ?? currentPlan?.loop?.startBeat ?? 0
        setLoopStartBeat(from: from, to: to, beat: baseStart + delta)
    }

    func setLoopStartBeat(from: SongItem, to: SongItem, beat rawBeat: Int) {
        guard let aAnalysis = from.analysis else { return }
        recordUndo(from: from, to: to)
        abAutoCompare = false
        let key = pairKey(from, to)
        var current = parameters[key] ?? .v7
        let currentPlan = plan(from: from, to: to)
        let loopBeats = current.loopDisabled == true
            ? 2
            : (current.loopLengthBeats
                ?? currentPlan?.loop?.lengthBeats
                ?? ((current.loopBars ?? 2) * 4))
        let durBeats = Int(floor((Double(from.audio.frameCount) / max(1, from.audio.sampleRate) - aAnalysis.grid.c0) / max(1e-6, aAnalysis.grid.period)))
        let gridMax = max(aAnalysis.grid.indices.max() ?? 0, durBeats)
        let maxBeat = max(0, gridMax - loopBeats)
        var stepped = max(0, min(maxBeat, rawBeat))
        while stepped > 0 && Int(((aAnalysis.grid.time(stepped) + Double(loopBeats) * aAnalysis.grid.period) * from.audio.sampleRate).rounded()) > from.audio.frameCount {
            stepped -= 1
        }
        current.loopStartBeat = stepped
        parameters[key] = current
        measurements[key] = nil
        renderWarnings[key] = nil
        saveSession()
        refreshBrief(from: from, to: to)
        scheduleLoopEarCheck(from: from, to: to)
    }

    func stepLoopLength(from: SongItem, to: SongItem, byBeats delta: Int) {
        let current = settings(from: from, to: to)
        guard current.loopDisabled != true else { return }
        let currentPlan = plan(from: from, to: to)
        let baseLen = current.loopLengthBeats
            ?? currentPlan?.loop?.lengthBeats
            ?? ((current.loopBars ?? 2) * 4)
        setLoopLengthBeats(from: from, to: to, beats: baseLen + delta)
    }

    func setLoopLengthBeats(from: SongItem, to: SongItem, beats rawBeats: Int) {
        guard let aAnalysis = from.analysis else { return }
        recordUndo(from: from, to: to)
        abAutoCompare = false
        let key = pairKey(from, to)
        var current = parameters[key] ?? .v7
        let currentPlan = plan(from: from, to: to)
        let startBeat = current.loopStartBeat ?? currentPlan?.loop?.startBeat ?? 0
        var target = min(32, max(2, rawBeats))
        while target > 2 && Int(((aAnalysis.grid.time(startBeat) + Double(target) * aAnalysis.grid.period) * from.audio.sampleRate).rounded()) > from.audio.frameCount {
            target -= 1
        }
        current.loopLengthBeats = target
        if target % 4 == 0, [1, 2, 4].contains(target / 4) {
            current.loopBars = target / 4
        } else {
            current.loopBars = nil
        }
        parameters[key] = current
        measurements[key] = nil
        renderWarnings[key] = nil
        saveSession()
        refreshBrief(from: from, to: to)
        scheduleLoopEarCheck(from: from, to: to)
    }

    func stepLoopStartTrim(from: SongItem, to: SongItem, byMs deltaMs: Double) {
        recordUndo(from: from, to: to)
        abAutoCompare = false
        let key = pairKey(from, to)
        var current = parameters[key] ?? .v7
        let raw = (current.loopStartTrimMs ?? 0) + deltaMs
        let clamped = (min(500.0, max(-500.0, raw)) * 10).rounded() / 10
        current.loopStartTrimMs = abs(clamped) < 0.05 ? nil : clamped
        parameters[key] = current
        measurements[key] = nil
        renderWarnings[key] = nil
        saveSession()
        refreshBrief(from: from, to: to)
        scheduleLoopEarCheck(from: from, to: to)
    }

    func stepLoopEndTrim(from: SongItem, to: SongItem, byMs deltaMs: Double) {
        guard settings(from: from, to: to).loopDisabled != true else { return }
        recordUndo(from: from, to: to)
        abAutoCompare = false
        let key = pairKey(from, to)
        var current = parameters[key] ?? .v7
        let raw = (current.loopEndTrimMs ?? 0) + deltaMs
        let clamped = (min(500.0, max(-500.0, raw)) * 10).rounded() / 10
        current.loopEndTrimMs = abs(clamped) < 0.05 ? nil : clamped
        parameters[key] = current
        measurements[key] = nil
        renderWarnings[key] = nil
        saveSession()
        refreshBrief(from: from, to: to)
        scheduleLoopEarCheck(from: from, to: to)
    }

    func resetLoop(from: SongItem, to: SongItem) {
        let key = pairKey(from, to)
        var current = parameters[key] ?? .v7
        guard current.hasLoopOverride else { return }
        recordUndo(from: from, to: to)
        abAutoCompare = false
        current.resetLoopOverrides()
        parameters[key] = current
        measurements[key] = nil
        renderWarnings[key] = nil
        saveSession()
        refreshBrief(from: from, to: to)
        status = L("Sløyfe nullstilt til Auto.", "Loop reset to Auto.")
        scheduleLoopEarCheck(from: from, to: to)
    }

    /// When preview playback is actively running, re-audition starting 1 bar before the updated loop
    /// after a brief debounce so rapid nudges stay snappy without stacking renders.
    func scheduleLoopEarCheck(from: SongItem, to: SongItem) {
        loopEarCheckWorkItem?.cancel()
        loopEarCheckWorkItem = nil
        guard playing, !playbackPaused, soloSongID == nil else { return }
        let fromID = from.id
        let toID = to.id
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.playing, !self.playbackPaused, self.soloSongID == nil else { return }
                guard let f = self.songs.first(where: { $0.id == fromID }),
                      let t = self.songs.first(where: { $0.id == toID }) else { return }
                guard let tl = self.timeline(from: f, to: t),
                      let grid = f.analysis?.grid else { return }
                let barSec = max(0.25, 4.0 * grid.period)
                let startAt = max(0, tl.loopStart - barSec)
                self.playShown(from: f, to: t, at: startAt)
            }
        }
        loopEarCheckWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.40, execute: work)
    }

    func stepBEntry(from: SongItem, to: SongItem, byBeats delta: Int) {
        guard let bAnalysis = to.analysis else { return }
        recordUndo(from: from, to: to)
        abAutoCompare = false
        let key = pairKey(from, to)
        var current = parameters[key] ?? .v7
        let maxBeatB = max(0, (bAnalysis.grid.indices.max() ?? max(0, bAnalysis.grid.times.count - 1)) - 16)
        current.bEntryBeat = max(0, min(maxBeatB, current.bEntryBeat + delta))
        parameters[key] = current
        measurements[key] = nil
        renderWarnings[key] = nil
        saveSession()
    }

    func hasManualOverrides(from: SongItem, to: SongItem) -> Bool {
        let key = pairKey(from, to)
        guard let saved = parameters[key] else { return false }
        return saved != .v7
    }

    func addFromPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.wav, .audio]
        panel.prompt = L("Legg til", "Add")
        panel.message = L("Velg 16-bit WAV. De må dele én samplerate.", "Choose 16-bit WAV files. They must share one sample rate.")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where isWAV(url) {
            add(url)
        }
    }

    private var saveAfterRestore = false

    private func finishRestoringOne() {
        guard restoringCount > 0 else { return }
        restoringCount -= 1
        if restoringCount == 0 {
            restoringOrder.removeAll()
            if saveAfterRestore {
                saveAfterRestore = false
                saveSession()
            }
        }
    }

    func add(_ url: URL, restoringSession: Bool = false) {
        guard isWAV(url) else {
            if restoringSession { finishRestoringOne() }
            status = Norwegian.surface("\(url.lastPathComponent) is not a WAV file.")
            return
        }
        if songs.contains(where: { $0.url.path == url.path }) || importingPaths.contains(url.path) {
            if restoringSession { finishRestoringOne() }
            status = Norwegian.surface("\(url.lastPathComponent) is already in the playlist.")
            return
        }
        importingPaths.insert(url.path)
        status = Norwegian.surface("Reading \(url.lastPathComponent)…")
        let name = url.lastPathComponent
        Task { @MainActor in
            let read = await ImportQueue.read { @Sendable in
                try Self.validatedAudio(url)
            }
            self.importingPaths.remove(url.path)
            let audio: SongAudio
            switch read {
            case .success(let value):
                audio = value
            case .failure(let error):
                if restoringSession { self.finishRestoringOne() }
                self.status = error.message
                return
            }
            if self.songs.contains(where: { $0.url.path == url.path }) {
                if restoringSession { self.finishRestoringOne() }
                self.status = Norwegian.surface("\(name) is already in the playlist.")
                return
            }
            let id = UUID()
            let item = SongItem(id: id, url: url, audio: audio, analysis: nil, progress: Norwegian.surface("Finding the beat grid…"))
            if restoringSession, let targetRank = self.restoringOrder[url.path] {
                let insertAt = self.songs.firstIndex { existing in
                    guard let existingRank = self.restoringOrder[existing.url.path] else { return true }
                    return existingRank > targetRank
                } ?? self.songs.endIndex
                self.songs.insert(item, at: insertAt)
            } else {
                self.songs.append(item)
            }
            if restoringSession { self.finishRestoringOne() }
            self.intensityDraft = nil
            if self.selection == nil { self.selection = id }
            self.prioritizeAnalysis()
            self.scheduleWaveform(id: id, audio: audio)
            self.status = Norwegian.surface("Analysing \(name)…")
            if !restoringSession {
                self.saveSession()
            }
            let (stream, continuation) = AsyncStream.makeStream(of: String.self)
            let watch = Task { @MainActor in
                for await line in stream {
                    self.setProgress(id, line)
                }
            }
            let cachedAnalysis = await ImportQueue.read { @Sendable () -> SongAnalysis? in
                AnalysisCache.load(for: url, expectedSampleRate: audio.sampleRate)
            }
            let analyzed: Result<SongAnalysis, AnalysisJobError>
            if case .success(let hit?) = cachedAnalysis {
                analyzed = .success(hit)
            } else {
                analyzed = await AnalysisScheduler.shared.perform(song: id) { @Sendable in
                    let result = try SongAnalyzer.analyze(audio: audio) { done, total in
                        if done % 8 == 0 || done == total {
                            continuation.yield(Norwegian.surface("Beats \(done) of \(total)"))
                        }
                    }
                    AnalysisCache.save(result, for: url)
                    return result
                }
            }
            continuation.finish()
            await watch.value
            guard self.keepsSong(id) else { return }
            switch analyzed {
            case .success(let analysis):
                self.setAnalysis(id, analysis)
                self.status = Norwegian.surface("\(name): \(String(format: "%.2f", analysis.grid.bpm)) BPM, \(analysis.grid.indices.count) beats.")
            case .failure(let error):
                if error.isCancelled { return }
                self.status = Norwegian.surface(error.message)
            }
        }
    }

    func move(from offsets: IndexSet, to destination: Int) {
        songs.move(fromOffsets: offsets, toOffset: destination)
        intensityDraft = nil
        measurements.removeAll()
        refreshBriefs()
        saveSession()
        haltPlayback()
    }

    func moveSelection(by delta: Int) {
        guard let id = selection, let index = songs.firstIndex(where: { $0.id == id }) else { return }
        let target = index + delta
        guard songs.indices.contains(target) else { return }
        songs.swapAt(index, target)
        intensityDraft = nil
        measurements.removeAll()
        refreshBriefs()
        saveSession()
        haltPlayback()
    }

    func removeSelection() {
        guard let id = selection, let index = songs.firstIndex(where: { $0.id == id }) else { return }
        songs.remove(at: index)
        AnalysisScheduler.shared.cancel(song: id)
        AnalysisScheduler.shared.cancelAllExcept(Set(songs.map(\.id)))
        waveformBusy.remove(id)
        if hoveredSongID == id { hoveredSongID = nil }
        selection = songs.indices.contains(index) ? songs[index].id : songs.last?.id
        intensityDraft = nil
        measurements.removeAll()
        refreshBriefs()
        prioritizeAnalysis()
        saveSession()
    }

    var analyzedSongCount: Int {
        songs.reduce(0) { $0 + ($1.analysis != nil ? 1 : 0) }
    }

    func effectiveIntensityLevel(for song: SongItem, displayedScore: Double) -> Int {
        if let manual = intensityRank(for: song) {
            return min(4, max(1, manual))
        }
        return IntensityRematcher.bucket(for: displayedScore)
    }

    func prepareIntensityRematch() {
        guard analyzedSongCount >= 3 else {
            status = L("Minst 3 analyserte låter kreves for rematch.", "At least 3 analyzed tracks are required for rematch.")
            return
        }
        let scores = displayedIntensity()
        let tracks: [RematchTrack] = songs.enumerated().map { idx, song in
            let score = idx < scores.count ? scores[idx] : 0.5
            let level = effectiveIntensityLevel(for: song, displayedScore: score)
            return RematchTrack(
                id: song.id,
                title: song.url.deletingPathExtension().lastPathComponent,
                intensityLevel: level,
                analysis: song.analysis,
                portrait: portraits[song.id],
                frameCount: song.audio.frameCount,
                sampleRate: song.audio.sampleRate
            )
        }
        let preview = IntensityRematcher.rematch(tracks: tracks, thresholds: .v7)
        rematchPreview = preview
    }

    func applyIntensityRematch(_ preview: RematchPreview) {
        let byID = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0) })
        guard preview.proposedOrder.count == songs.count,
              Set(preview.proposedOrder) == Set(byID.keys) else {
            rematchPreview = nil
            return
        }
        guard preview.hasChanges else {
            rematchPreview = nil
            return
        }

        // Track existing adjacent pair keys so unchanged pairs keep their manual overrides
        var oldPairs = Set<String>()
        if songs.count >= 2 {
            for i in 0..<(songs.count - 1) {
                oldPairs.insert(pairKey(songs[i], songs[i + 1]))
            }
        }

        haltPlayback()
        abAutoCompare = false

        let previousSelection = selection
        songs = preview.proposedOrder.compactMap { byID[$0] }
        intensityDraft = nil
        rematchPreview = nil

        // Clear stale overrides/caches only for pairs that changed
        if songs.count >= 2 {
            for i in 0..<(songs.count - 1) {
                let from = songs[i]
                let to = songs[i + 1]
                let key = pairKey(from, to)
                if !oldPairs.contains(key) {
                    parameters[key] = nil
                    measurements[key] = nil
                    renderWarnings[key] = nil
                    suggestions[key] = nil
                    explanations[key] = nil
                    reports[key] = nil
                    reportSummaries[key] = nil
                    approvedTransitions[key] = nil
                    planCache[key] = nil
                    timelineCache[key] = nil
                }
            }
        }

        TeaserStateCache.shared.clear()
        auditionClip = nil
        auditionKey = ""
        previewClip = nil
        previewWave = nil
        previewKey = ""

        if let prev = previousSelection, byID[prev] != nil {
            selection = prev
        } else {
            selection = songs.first?.id
        }

        objectWillChange.send()
        refreshBriefs()
        saveSession()

        status = String(format: L(
            "Rematch brukt: snittscore %.1f → %.1f, svake overganger %d → %d (%.1f ms).",
            "Rematch applied: avg score %.1f → %.1f, weak transitions %d → %d (%.1f ms)."
        ), preview.beforeAvgScore, preview.afterAvgScore, preview.beforeWeakCount, preview.afterWeakCount, preview.elapsedMs)
    }

    /// The row is still in the playlist and its analysis was not cancelled.
    func keepsSong(_ id: UUID) -> Bool {
        songs.contains(where: { $0.id == id }) && !AnalysisScheduler.shared.isCancelled(id)
    }

    func plan(from: SongItem, to: SongItem) -> TransitionPlan? {
        guard let a = from.analysis, let b = to.analysis else { return nil }
        let pair = pairKey(from, to)
        let key = planCacheKey(from: from, to: to)
        if let cached = planCache[pair], cached.key == key {
            return cached.plan
        }
        let settings = key.settings
        let computed = TransitionPlanner.plan(
            outgoing: a.classified(settings.thresholds),
            incoming: b.classified(settings.thresholds),
            outgoingGrid: a.grid,
            incomingGrid: b.grid,
            parameters: settings,
            outgoingBars: portraits[from.id]?.bars ?? [],
            outgoingMeasurements: a.measurements,
            incomingMeasurements: b.measurements,
            outgoingSoundScores: a.soundScores,
            incomingSoundScores: b.soundScores,
            outgoingFrames: from.audio.frameCount
        )
        planCache[pair] = (key, computed)
        return computed
    }

    func timeline(from: SongItem, to: SongItem) -> TransitionTimeline? {
        guard let a = from.analysis, let b = to.analysis else { return nil }
        let pair = pairKey(from, to)
        let key = planCacheKey(from: from, to: to)
        if let cached = timelineCache[pair], cached.key == key {
            return cached.timeline
        }
        guard let planned = plan(from: from, to: to) else {
            timelineCache[pair] = (key, nil)
            return nil
        }
        let computed = TransitionPlanner.timeline(
            plan: planned,
            outgoingGrid: a.grid,
            incomingGrid: b.grid,
            outgoingFrames: from.audio.frameCount,
            incomingFrames: to.audio.frameCount,
            parameters: key.settings
        )
        timelineCache[pair] = (key, computed)
        return computed
    }

    func renderTransition(from: SongItem, to: SongItem, play: Bool, save: Bool) {
        guard let aAnalysis = from.analysis, let bAnalysis = to.analysis else {
            status = Norwegian.surface("Wait for both songs to finish analysing.")
            return
        }
        guard let planned = plan(from: from, to: to) else { return }
        if planned.refused {
            status = Norwegian.surface(planned.refusal ?? "This transition has no clean rhythm loop.")
            return
        }
        let baseSettings = save ? savedSettings(from: from, to: to) : settings(from: from, to: to)
        let settings = monitorParameters(base: baseSettings, forSave: save)
        let key = pairKey(from, to)
        let a = from.audio
        let b = to.audio
        let aURL = from.url
        let bURL = to.url
        let aGrid = aAnalysis.grid
        let bGrid = bAnalysis.grid
        let fromItem = from
        let toItem = to
        let rate = a.sampleRate
        busyCount += 1
        busyKind = play ? L("Rendrer forhåndsvisning…", "Rendering preview…") : L("Beregner overgang…", "Calculating transition…")
        status = Norwegian.surface(play ? "Rendering a preview…" : "Rendering the transition…")
        Task { @MainActor in
            defer { self.busyCount = max(0, self.busyCount - 1) }
            let rendered = await Self.performOffMain { @Sendable in
                let aStems = settings.aTransitionStems?.anyMuted == true ? StemSeparator.loadCached(for: aURL) : nil
                let bStems = settings.bTransitionStems?.anyMuted == true ? StemSeparator.loadCached(for: bURL) : nil
                return try MixRenderer.renderExcerpt(
                    a: a,
                    b: b,
                    aGrid: aGrid,
                    bGrid: bGrid,
                    plan: planned,
                    parameters: settings,
                    barsBefore: 16,
                    barsAfter: 16,
                    stretcher: RubberBandTimeStretcher(),
                    aAnalysis: aAnalysis,
                    bAnalysis: bAnalysis,
                    aStems: aStems,
                    bStems: bStems
                )
            }
            switch rendered {
            case .failure(let error):
                self.status = error.message
            case .success(let excerpt):
                if save || self.monitorSolo == .mix {
                    self.measurements[key] = excerpt.span.measurements
                    self.renderWarnings[key] = excerpt.span.warnings
                }
                self.status = self.summary(excerpt.span.measurements)
                if let loop = planned.loop {
                    let loopSample = Int((aGrid.time(loop.startBeat) * rate).rounded())
                    let lead = Int((Double(16 * 4) * aGrid.period * rate).rounded())
                    let start = Double(max(0, loopSample - lead)) / rate
                    let clip = PreviewClip(
                        left: excerpt.left,
                        right: excerpt.right,
                        sampleRate: rate,
                        startSeconds: start
                    )
                    self.previewKey = key
                    self.previewClip = clip
                    self.auditionKey = self.renderedAuditionCacheKey(
                        from: fromItem,
                        to: toItem,
                        plan: planned,
                        settings: settings,
                        barsBefore: 16,
                        barsAfter: 16
                    )
                    self.auditionClip = clip
                    self.previewWave = WaveformPyramid.build(left: excerpt.left, right: excerpt.right, sampleRate: rate)
                    self.playhead = start
                }
                self.refreshReport(from: fromItem, to: toItem, measurements: excerpt.span.measurements)
                if play {
                    self.playPreview(at: self.playhead)
                }
                if save {
                    self.saveExcerpt(excerpt.left, excerpt.right, excerpt.span, from: fromItem, to: toItem, rate: rate)
                }
            }
        }
    }

    func renderPlaylistFromPanel() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = "Phadio mix.wav"
        panel.prompt = "Render"
        panel.message = L("Én sammenhengende 16-bit WAV på låtenes samplerate.", "One continuous 16-bit WAV at the songs' native sample rate.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        renderPlaylist(to: url)
    }

    func renderPlaylist(to url: URL) {
        guard songs.count >= 2, songs.allSatisfy({ $0.analysis != nil }) else {
            status = Norwegian.surface("Every song needs a finished analysis before the mix can render.")
            return
        }
        let audios = songs.map(\.audio)
        let analyses = songs.compactMap(\.analysis)
        guard analyses.count == songs.count else { return }
        let transitionSettings = (0..<(songs.count - 1)).map { index in
            self.savedSettings(from: songs[index], to: songs[index + 1])
        }
        let names = songs.map { $0.url.lastPathComponent }
        let songURLs = songs.map(\.url)
        busyCount += 1
        busyKind = L("Rendrer miks…", "Rendering mix…")
        status = Norwegian.surface("Rendering the playlist…")
        Task { @MainActor in
            defer { self.busyCount = max(0, self.busyCount - 1) }
            let wrote = await Self.performOffMain { @Sendable () -> URL in
                let writer = try WAVWriter(url: url, sampleRate: audios[0].sampleRate)
                let reports = try PlaylistRenderer.write(
                    songs: audios,
                    analyses: analyses,
                    parameters: transitionSettings,
                    stretcher: RubberBandTimeStretcher(),
                    to: writer,
                    songURLs: songURLs
                )
                try writer.finish()
                let reportURL = url.deletingPathExtension().appendingPathExtension("txt")
                try PlaylistRenderer.reportText(reports, names: names).write(to: reportURL, atomically: true, encoding: .utf8)
                return reportURL
            }
            switch wrote {
            case .success(let reportURL):
                self.status = Norwegian.surface("Wrote \(url.lastPathComponent) and \(reportURL.lastPathComponent).")
                self.makeShowNotes()
            case .failure(let error):
                try? FileManager.default.removeItem(at: url)
                self.status = error.message
            }
        }
    }

    func loadSessionIfNeeded() {
        guard !loadedSession else { return }
        loadedSession = true
        if terminateObserver == nil {
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    LocalAPIController.shared.stop()
                    self?.flushSessionSave()
                }
            }
        }
        LocalAPIController.shared.attach(model: self)
        reloadTraining()
        reloadIntensityTraining()
        let readURL = FileManager.default.fileExists(atPath: sessionURL().path) ? sessionURL() : legacySessionURL()
        guard let data = try? Data(contentsOf: readURL),
              let saved = try? JSONDecoder().decode(SavedSession.self, from: data) else { return }
        parameters = saved.parameters
        seedTransitionMemory(from: saved.parameters)
        approvedTransitions = saved.approved ?? [:]
        hotCues = saved.hotCues ?? [:]
        intensityCurve = IntensityCurve(values: saved.intensity)
        lockSongEnds = saved.lockEnds
        aiIntensity = saved.aiIntensity
        if let source = IntensitySource(rawValue: saved.intensitySource) {
            intensitySource = source
        } else {
            intensitySource = saved.useAIIntensity ? .ai : .acoustic
        }
        if intensitySource == .personal && intensityModel == nil { intensitySource = .acoustic }
        if intensitySource == .ai && aiIntensity.isEmpty { intensitySource = .acoustic }
        let existing = saved.paths.filter { FileManager.default.fileExists(atPath: $0) }
        var order: [String: Int] = [:]
        var uniquePaths: [String] = []
        for path in existing where order[path] == nil {
            order[path] = uniquePaths.count
            uniquePaths.append(path)
        }
        restoringOrder = order
        restoringCount = uniquePaths.count
        for path in uniquePaths {
            add(URL(fileURLWithPath: path), restoringSession: true)
        }
    }


    func hotCues(for path: String) -> [Int: Int] {
        hotCues[path] ?? [:]
    }

    func setHotCue(for path: String, slot: Int, frame: Int?) {
        var map = hotCues[path] ?? [:]
        if let frame {
            map[slot] = frame
        } else {
            map.removeValue(forKey: slot)
        }
        if map.isEmpty {
            hotCues.removeValue(forKey: path)
        } else {
            hotCues[path] = map
        }
        saveSession()
    }

    private func makeSavedSession() -> SavedSession {
        SavedSession(
            schemaVersion: 1,
            paths: songs.map(\.url.path),
            parameters: parameters,
            intensity: intensityCurve.values,
            lockEnds: lockSongEnds,
            aiIntensity: aiIntensity,
            useAIIntensity: intensitySource == .ai,
            intensitySource: intensitySource.rawValue,
            approved: approvedTransitions.isEmpty ? nil : approvedTransitions,
            hotCues: hotCues.isEmpty ? nil : hotCues
        )
    }

    func saveSession() {
        guard restoringCount == 0 else { return }
        pendingSessionSave = true
        sessionSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.performDebouncedSessionWrite()
            }
        }
        sessionSaveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    private func encodeSessionData() -> Data? {
        let saved = makeSavedSession()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(saved)
    }

    private func performDebouncedSessionWrite() {
        sessionSaveWorkItem = nil
        guard pendingSessionSave, restoringCount == 0 else { return }
        pendingSessionSave = false
        guard let data = encodeSessionData() else { return }
        if data == lastWrittenSessionData { return }
        lastWrittenSessionData = data
        let url = sessionURL()
        Self.sessionIOQueue.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Track/transition change: write any pending debounced edit now, off the main thread.
    /// No pending save or unchanged bytes -> no disk write.
    func flushPendingSessionSaveInBackground() {
        syncAndFlushTransitionMemory()
        guard pendingSessionSave else { return }
        sessionSaveWorkItem?.cancel()
        performDebouncedSessionWrite()
    }

    func flushSessionSave() {
        syncAndFlushTransitionMemory(sync: true)
        sessionSaveWorkItem?.cancel()
        sessionSaveWorkItem = nil
        var dataToWrite: Data? = nil
        if pendingSessionSave, restoringCount == 0 {
            pendingSessionSave = false
            if let data = encodeSessionData(), data != lastWrittenSessionData {
                lastWrittenSessionData = data
                dataToWrite = data
            }
        }
        let url = sessionURL()
        // Always drain sessionIOQueue so any in-flight async write completes before termination.
        Self.sessionIOQueue.sync {
            guard let data = dataToWrite else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    func saveSet(to url: URL) throws {
        syncAndFlushTransitionMemory()
        let saved = makeSavedSession()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(saved)
        try data.write(to: url, options: .atomic)
    }

    @discardableResult
    func loadSet(from url: URL) throws -> [String] {
        let data = try Data(contentsOf: url)
        let saved = try JSONDecoder().decode(SavedSession.self, from: data)
        var seen = Set<String>()
        var existingPaths: [String] = []
        var missingPaths: [String] = []
        for path in saved.paths where seen.insert(path).inserted {
            if FileManager.default.fileExists(atPath: path) {
                existingPaths.append(path)
            } else {
                missingPaths.append(path)
            }
        }
        haltPlayback()
        AnalysisScheduler.shared.cancelAllExcept([])
        songs.removeAll()
        selection = nil
        hoveredSongID = nil
        waveformBusy.removeAll()
        measurements.removeAll()
        renderWarnings.removeAll()
        suggestions.removeAll()
        intensityDraft = nil

        parameters = saved.parameters
        approvedTransitions = saved.approved ?? [:]
        hotCues = saved.hotCues ?? [:]
        intensityCurve = IntensityCurve(values: saved.intensity)
        lockSongEnds = saved.lockEnds
        aiIntensity = saved.aiIntensity
        if let source = IntensitySource(rawValue: saved.intensitySource) {
            intensitySource = source
        } else {
            intensitySource = saved.useAIIntensity ? .ai : .acoustic
        }
        if intensitySource == .personal && intensityModel == nil { intensitySource = .acoustic }
        if intensitySource == .ai && aiIntensity.isEmpty { intensitySource = .acoustic }

        var order: [String: Int] = [:]
        for (idx, path) in existingPaths.enumerated() {
            order[path] = idx
        }
        restoringOrder = order
        restoringCount = existingPaths.count
        saveAfterRestore = !existingPaths.isEmpty
        if existingPaths.isEmpty {
            saveSession()
        } else {
            for path in existingPaths {
                add(URL(fileURLWithPath: path), restoringSession: true)
            }
        }
        return missingPaths
    }

    func saveSetFromPanel() {
        let panel = NSSavePanel()
        let phadioType = UTType(filenameExtension: "phadio") ?? .json
        panel.allowedContentTypes = [phadioType]
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = "Set.phadio"
        panel.title = L("Lagre sett", "Save Set")
        panel.prompt = L("Lagre", "Save")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try saveSet(to: url)
            status = L("Lagret sett: \(url.lastPathComponent)", "Saved set: \(url.lastPathComponent)")
        } catch {
            status = L("Kunne ikke lagre sett: \(error.localizedDescription)", "Could not save set: \(error.localizedDescription)")
        }
    }

    func loadSetFromPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        var types: [UTType] = []
        if let phadioType = UTType(filenameExtension: "phadio") {
            types.append(phadioType)
        }
        types.append(.json)
        panel.allowedContentTypes = types
        panel.title = L("Åpne sett", "Load Set")
        panel.prompt = L("Åpne", "Load")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let missing = try loadSet(from: url)
            if missing.isEmpty {
                status = L("Lastet sett: \(url.lastPathComponent)", "Loaded set: \(url.lastPathComponent)")
            } else {
                let count = missing.count
                status = L(
                    "Lastet \(url.lastPathComponent) — \(count) manglende lydfil(er) hoppet over.",
                    "Loaded \(url.lastPathComponent) — skipped \(count) missing audio file(s)."
                )
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L(
                    "\(count) låt(er) ble ikke funnet på disk",
                    "\(count) track(s) could not be found on disk"
                )
                let listed = missing.prefix(8).joined(separator: "\n")
                let suffix = missing.count > 8
                    ? L("\n… og \(missing.count - 8) til.", "\n… and \(missing.count - 8) more.")
                    : ""
                alert.informativeText = L(
                    "Resten av settet er lastet inn. Manglende filer:\n\(listed)\(suffix)",
                    "The rest of the set was loaded. Missing files:\n\(listed)\(suffix)"
                )
                alert.addButton(withTitle: L("OK", "OK"))
                alert.runModal()
            }
        } catch {
            status = L("Kunne ikke åpne sett: \(error.localizedDescription)", "Could not load set: \(error.localizedDescription)")
        }
    }

    private func saveExcerpt(_ left: [Int16], _ right: [Int16], _ span: RenderedSpan, from: SongItem, to: SongItem, rate: Double) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = "\(from.url.deletingPathExtension().lastPathComponent) to \(to.url.deletingPathExtension().lastPathComponent).wav"
        panel.prompt = L("Lagre", "Save")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try WAV.write(url, left: left, right: right, sampleRate: rate)
            let note = url.deletingPathExtension().appendingPathExtension("txt")
            var text = L("Phadio-utdrag", "Phadio Excerpt") + "\n\(from.url.lastPathComponent) → \(to.url.lastPathComponent)\n"
            text += String(format: L("Melodisk overlapp %.2f s, bass-steg %+.2f dB, true peak %.2f dBTP\n", "Melodic overlap %.2f s, bass step %+.2f dB, true peak %.2f dBTP\n"),
                           span.measurements.melodicOverlapSeconds,
                           span.measurements.bassStepDB,
                           span.measurements.truePeakDBTP)
            for warning in span.warnings { text += L("Advarsel", "Warning") + ": \(Norwegian.surface(warning))\n" }
            try text.write(to: note, atomically: true, encoding: .utf8)
            status = Norwegian.surface("Saved \(url.lastPathComponent).")
        } catch {
            status = Self.describe(error)
        }
    }

    private func setProgress(_ id: UUID, _ text: String) {
        guard keepsSong(id), let index = songs.firstIndex(where: { $0.id == id }) else { return }
        songs[index].progress = text
    }

    private func setAnalysis(_ id: UUID, _ analysis: SongAnalysis) {
        guard keepsSong(id), let index = songs.firstIndex(where: { $0.id == id }) else { return }
        songs[index].analysis = analysis
        analysisRevision += 1
        songs[index].progress = Self.bpmText(analysis.grid.bpm)
        schedulePortrait(id: id, audio: songs[index].audio, analysis: analysis)
        refreshIntensityRankFeatures()
    }

    private func summary(_ measurements: MixMeasurements) -> String {
        String(
            format: L("Melodisk overlapp %.2f s · bass-steg %+.1f dB · true peak %.1f dBTP · justering %+.1f ms", "Melodic overlap %.2f s · bass step %+.1f dB · true peak %.1f dBTP · shift %+.1f ms"),
            measurements.melodicOverlapSeconds,
            measurements.bassStepDB,
            measurements.truePeakDBTP,
            measurements.bShiftMilliseconds
        )
    }

    private func sessionURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Phadio", isDirectory: true)
            .appendingPathComponent("session.json")
    }

    private func legacySessionURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Beatmatch", isDirectory: true)
            .appendingPathComponent("session.json")
    }

    private func isWAV(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "wav" || ext == "wave"
    }

    /// One-off renders and exports. Playback and song analysis must not use this:
    /// `Task.detached` shares the Swift cooperative pool, and a playlist of
    /// analyses fills it so a later detached task never starts.
    nonisolated static func performOffMain<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async -> Result<T, UIError> {
        let task: Task<Result<T, UIError>, Never> = Task.detached {
            do {
                return .success(try work())
            } catch {
                return .failure(UIError(message: Norwegian.surface(Self.failureText(error))))
            }
        }
        return await task.value
    }

    nonisolated static func failureText(_ error: Error) -> String {
        if let plan = error as? PlanError { return plan.message }
        if let wav = error as? WAVError { return wav.description }
        let text = error.localizedDescription
        if text.isEmpty { return String(describing: error) }
        return text
    }

    /// File IO and the AVAudioFile rate check. Not main-actor isolated, so a
    /// detached task can read a song without hopping back to the UI.
    nonisolated private static func validatedAudio(_ url: URL) throws -> SongAudio {
        let audio = try WAV.read(url)
        if let file = try? AVAudioFile(forReading: url) {
            let opened = file.fileFormat.sampleRate
            if abs(opened - audio.sampleRate) > 1 {
                throw PlanError("AVFoundation reads \(url.lastPathComponent) as \(opened) Hz, but the WAV header says \(audio.sampleRate) Hz.")
            }
        }
        return audio
    }

    private static func bpmText(_ bpm: Double) -> String {
        String(format: L("%.2f slag/min", "%.2f BPM"), bpm)
    }

    static func describe(_ error: Error) -> String {
        Norwegian.surface(failureText(error))
    }
}

struct PreparedAudioBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    let format: AVAudioFormat
    let startFrame: Int
    let sampleRate: Double
}

@MainActor
final class PreviewPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var connectedSampleRate: Double?

    init() {
        engine.attach(node)
        if let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) {
            engine.connect(node, to: engine.mainMixerNode, format: format)
            connectedSampleRate = 48_000
        }
    }

    private var originFrame: AVAudioFramePosition = 0
    private var holding = false
    private var heldFrame = 0
    private(set) var isScheduled = false

    var isHolding: Bool { holding }

    nonisolated static func prepareBuffer(
        left: [Int16],
        right: [Int16],
        sampleRate: Double,
        fromFrame: Int = 0
    ) throws -> PreparedAudioBuffer {
        let count = min(left.count, right.count)
        let start = min(max(0, fromFrame), max(0, count - 1))
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false) else {
            throw PlanError("Could not open an audio format for preview.")
        }
        let frames = AVAudioFrameCount(count - start)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channels = buffer.floatChannelData else {
            throw PlanError("Could not allocate the preview buffer.")
        }
        buffer.frameLength = frames
        let leftOut = channels[0]
        let rightOut = channels[1]
        for i in 0..<Int(frames) {
            leftOut[i] = Float(left[start + i]) / 32768
            rightOut[i] = Float(right[start + i]) / 32768
        }
        return PreparedAudioBuffer(
            buffer: buffer,
            format: format,
            startFrame: start,
            sampleRate: sampleRate
        )
    }

    func stopNodeOnly() {
        holding = false
        isScheduled = false
        node.stop()
    }

    func playPrepared(_ prepared: PreparedAudioBuffer) throws {
        node.stop()
        holding = false
        isScheduled = false
        if connectedSampleRate == nil || abs((connectedSampleRate ?? 0) - prepared.sampleRate) > 0.5 {
            if engine.isRunning { engine.stop() }
            engine.disconnectNodeOutput(node)
            engine.connect(node, to: engine.mainMixerNode, format: prepared.format)
            connectedSampleRate = prepared.sampleRate
        }
        originFrame = AVAudioFramePosition(prepared.startFrame)
        heldFrame = prepared.startFrame
        if !engine.isRunning { try engine.start() }
        node.scheduleBuffer(prepared.buffer, at: nil, options: .interrupts, completionHandler: nil)
        node.play()
        isScheduled = true
    }

    func play(left: [Int16], right: [Int16], sampleRate: Double, fromFrame: Int = 0) throws {
        let prepared = try Self.prepareBuffer(left: left, right: right, sampleRate: sampleRate, fromFrame: fromFrame)
        try playPrepared(prepared)
    }

    func pause() {
        if let frame = renderedFrame() {
            heldFrame = frame
        } else {
            heldFrame = Int(originFrame)
        }
        node.pause()
        holding = true
    }

    func resume() throws {
        holding = false
        if !engine.isRunning { try engine.start() }
        node.play()
        isScheduled = true
    }

    func currentFrame() -> Int? {
        if holding { return heldFrame }
        return renderedFrame()
    }

    private func renderedFrame() -> Int? {
        guard let nodeTime = node.lastRenderTime,
              let playerTime = node.playerTime(forNodeTime: nodeTime),
              playerTime.sampleTime >= 0 else { return nil }
        return Int(originFrame + playerTime.sampleTime)
    }

    func stop() {
        holding = false
        isScheduled = false
        node.stop()
        engine.stop()
    }
}

struct PreviewClip: Sendable {
    var left: [Int16]
    var right: [Int16]
    var sampleRate: Double
    var startSeconds: Double
}
extension PlaylistModel {
    func hasCachedStems(for song: SongItem) -> Bool {
        if stemCacheMemoVersion != stemCacheVersion {
            stemCacheStatusMemo.removeAll()
            stemCacheMemoVersion = stemCacheVersion
        }
        let path = song.url.path
        if let cached = stemCacheStatusMemo[path] {
            return cached
        }
        let result = StemSeparator.hasCachedStems(for: song.url)
        stemCacheStatusMemo[path] = result
        return result
    }

    func separateStems(for song: SongItem) {
        let path = song.url.path
        if stemSeparationProgress[path] != nil { return }
        guard StemSeparator.isModelAvailable else {
            let msg = "CoreML stem-modell mangler (HTDemucs_CoreML.mlmodelc)."
            stemSeparationError = msg
            status = msg
            return
        }
        stemSeparationError = nil
        stemSeparationProgress[path] = 0.01
        busyCount += 1
        busyKind = L("Deler stems…", "Splitting stems…")
        status = L("Deler stems for \(song.url.lastPathComponent)…", "Splitting stems for \(song.url.lastPathComponent)…")
        let url = song.url
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let separator = try StemSeparator.shared()
                _ = try separator.separateFile(at: url) { frac in
                    Task { @MainActor [weak self] in
                        guard let self, self.stemSeparationProgress[path] != nil else { return }
                        self.stemSeparationProgress[path] = frac
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.stemSeparationProgress.removeValue(forKey: path)
                    self.busyCount = max(0, self.busyCount - 1)
                    self.stemCacheVersion += 1
                    self.status = L("Stems klar for \(url.lastPathComponent).", "Stems ready for \(url.lastPathComponent).")
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.stemSeparationProgress.removeValue(forKey: path)
                    self.busyCount = max(0, self.busyCount - 1)
                    self.stemSeparationError = error.localizedDescription
                    self.status = error.localizedDescription
                }
            }
        }
    }
}

#endif
