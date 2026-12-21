#if os(macOS)
import Accelerate
import AVFoundation
import Darwin
import Combine
import Foundation
import BeatmatchEngine
import BeatmatchRubberBand

enum SetPlayerLayoutMode: String, CaseIterable, Identifiable, Sendable {
    case vuScope
    case spectrumPhase
    case fullRack

    var id: String { rawValue }

    var label: String {
        switch self {
        case .vuScope: return L("VU + Oscilloskop", "VU + Scope")
        case .spectrumPhase: return L("Spektrum + Fase", "Spectrum + Phase")
        case .fullRack: return L("Full rack", "Full Rack")
        }
    }
}

enum NextTransitionState: Equatable, Sendable {
    case idle
    case preparing(from: Int, to: Int)
    case ready(from: Int, to: Int)
    case failed(String)
}

@MainActor
final class FullSetPlayer: ObservableObject {
    private struct ScheduledItem {
        let segmentIndex: Int
        let globalStartFrame: Int
        let frameCount: Int
        let nodeStartFrame: Int64
        let buffer: AVAudioPCMBuffer
    }

    private struct CachedTransition {
        let key: String
        let span: RenderedSpan
        let buffer: AVAudioPCMBuffer
    }

    private weak var model: PlaylistModel?

    // Audio engine — identical glitch-free graph to PreviewPlayer:
    // playerNode -> mainMixerNode -> outputNode, purely in-memory AVAudioPCMBuffer scheduling,
    // no disk streaming on the audio thread and no AVAudioNode.installTap.
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var engineConfiguredRate: Double = 0

    // Featherweight metering read directly from scheduled in-memory buffers at the exact audible sample clock
    private let meterEngine = AudioMeterEngine(sampleRate: 48_000)
    /// Non-published live meter snapshot read by the isolated display-synced 60 fps VisualizerRackView.
    private(set) var lastMeterSnapshot: AudioMeterSnapshot = .silent

    // Published state for UI (low-frequency only — never mutated at 60 fps)
    @Published var schedule: SetSchedule = .empty
    @Published var songTitles: [String] = []
    @Published var isPlaying: Bool = false
    @Published var isPaused: Bool = false
    @Published var isLoadingTransition: Bool = false
    @Published var currentGlobalTime: Double = 0
    @Published var currentSegmentIndex: Int = 0
    @Published var currentSongIndex: Int = 0
    @Published var nextTransitionState: NextTransitionState = .idle
    @Published var errorMessage: String = ""
    @Published var isMeterActive: Bool = false
    @Published var layoutMode: SetPlayerLayoutMode = .vuScope

    // Chunked in-memory scheduling state (4 s chunks, >= 12 s queued ahead on playerNode)
    private let chunkDurationSeconds: Double = 4.0
    private let minQueuedAheadSeconds: Double = 12.0
    private var playbackGeneration: Int = 0
    private var scheduledItems: [ScheduledItem] = []
    private var nextNodeFrame: Int64 = 0
    private var lastKnownNodeFrame: Int64 = 0
    private var cachedOutputLatency: Double = 0
    private var nextScheduleSegIndex: Int = 0
    private var nextScheduleLocalFrame: Int = 0
    private var activePrerenderSegIndex: Int? = nil
    private var prerenderTask: Task<Void, Never>? = nil
    private var immediateRenderTask: Task<Void, Never>? = nil

    // LRU cache (up to 4 rendered transitions)
    private var transitionCache: [CachedTransition] = []
    private let maxCachedTransitions = 4

    // Low-rate (5 Hz) housekeeping timer for playhead timecode, segment tracking & idle cutoff.
    // Visualizers run independently on display-synced TimelineView(.animation) at 60 fps.
    private var windowIsOpen = false
    private var uiTimer: Timer? = nil
    private var lastMeterTimestamp: CFTimeInterval = 0

    // Snapshot of songs & plans for the current schedule
    private var songsSnapshot: [SongItem] = []
    private var plansSnapshot: [TransitionPlan?] = []
    private var paramsSnapshot: [TransitionParameters] = []

    init() {
        engine.attach(playerNode)
    }

    func setWindowOpen(_ open: Bool) {
        windowIsOpen = open
        if open {
            if isPlaying && !isPaused {
                startTimerIfNeeded()
            }
        } else {
            stop()
            stopTimer()
            if engine.isRunning {
                engine.stop()
            }
        }
    }

    /// Rebuilds the full-set schedule from the current PlaylistModel.
    func sync(from model: PlaylistModel, startAtSelected: Bool = false) {
        self.model = model
        let songs = model.songs
        songsSnapshot = songs
        songTitles = songs.map { Self.cleanTitle(for: $0.url) }

        guard !songs.isEmpty else {
            stop()
            schedule = .empty
            plansSnapshot = []
            paramsSnapshot = []
            currentGlobalTime = 0
            currentSegmentIndex = 0
            currentSongIndex = 0
            nextTransitionState = .idle
            errorMessage = ""
            return
        }

        let rate = songs[0].audio.sampleRate
        let mismatched = songs.contains { abs($0.audio.sampleRate - rate) > 0.5 }
        if mismatched {
            errorMessage = L(
                "Alle låter må ha samme samplingsfrekvens. Phadio sampler ikke om.",
                "Every song must share the same sample rate. Phadio does not resample."
            )
        } else {
            errorMessage = ""
        }

        var plans: [TransitionPlan?] = []
        var params: [TransitionParameters] = []
        if songs.count >= 2 {
            plans.reserveCapacity(songs.count - 1)
            params.reserveCapacity(songs.count - 1)
            for i in 0..<(songs.count - 1) {
                let a = songs[i]
                let b = songs[i + 1]
                plans.append(model.plan(from: a, to: b))
                params.append(model.savedSettings(from: a, to: b))
            }
        }
        plansSnapshot = plans
        paramsSnapshot = params

        let newSchedule = SetScheduleBuilder.build(
            songFrameCounts: songs.map { $0.audio.frameCount },
            sampleRate: rate,
            analyses: songs.map { $0.analysis },
            plans: plans,
            parameters: params
        )
        schedule = newSchedule
        meterEngine.updateSampleRate(rate)

        // Position playhead at selected track if requested or if out of bounds
        if startAtSelected,
           let selID = model.selection,
           let selIdx = songs.firstIndex(where: { $0.id == selID }),
           let startFrame = newSchedule.globalStartFrame(forSong: selIdx)
        {
            if !isPlaying {
                setPlayheadToGlobalFrame(startFrame)
            }
        } else if currentGlobalTime > newSchedule.totalDuration {
            setPlayheadToGlobalFrame(0)
        } else {
            updateIndicesForCurrentTime()
        }
    }

    func refreshSchedule() {
        guard let model else { return }
        let wasPlaying = isPlaying && !isPaused
        let savedTime = currentGlobalTime
        stop()
        transitionCache.removeAll()
        sync(from: model, startAtSelected: false)
        let clamped = min(savedTime, max(0, schedule.totalDuration - 0.1))
        setPlayheadToGlobalFrame(Int(clamped * schedule.sampleRate))
        if wasPlaying {
            play(fromGlobalSeconds: clamped)
        }
    }

    // MARK: - Transport Controls

    func togglePlayPause() {
        guard !schedule.segments.isEmpty else { return }
        if isPlaying && !isPaused {
            pause()
        } else if isPlaying && isPaused {
            resume()
        } else {
            play(fromGlobalSeconds: currentGlobalTime)
        }
    }

    func pause() {
        guard isPlaying, !isPaused else { return }
        playerNode.pause()
        isPaused = true
        // Keep timer running briefly so meters gently decay to rest, then stopTimer() auto-fires.
        startTimerIfNeeded()
    }

    func resume() {
        guard isPlaying, isPaused else { return }
        model?.haltPlayback()
        do {
            if !engine.isRunning {
                try engine.start()
            }
            playerNode.play()
            isPaused = false
            startTimerIfNeeded()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stop() {
        playbackGeneration += 1
        prerenderTask?.cancel()
        prerenderTask = nil
        immediateRenderTask?.cancel()
        immediateRenderTask = nil
        activePrerenderSegIndex = nil

        playerNode.stop()
        scheduledItems.removeAll()
        nextNodeFrame = 0
        lastKnownNodeFrame = 0
        nextScheduleSegIndex = 0
        nextScheduleLocalFrame = 0

        isPlaying = false
        isPaused = false
        isLoadingTransition = false
        nextTransitionState = .idle

        if windowIsOpen && !lastMeterSnapshot.isAtRest {
            startTimerIfNeeded()
        } else {
            meterEngine.reset()
            lastMeterSnapshot = .silent
            isMeterActive = false
            stopTimer()
        }
    }

    func seek(toGlobalSeconds seconds: Double) {
        guard !schedule.segments.isEmpty else { return }
        let clamped = max(0, min(seconds, max(0, schedule.totalDuration - 0.05)))
        let wasActive = isPlaying && !isPaused
        if wasActive {
            play(fromGlobalSeconds: clamped)
        } else {
            if isPlaying { stop() }
            setPlayheadToGlobalFrame(Int(clamped * schedule.sampleRate))
        }
    }

    func jumpToTrack(index: Int) {
        guard index >= 0 && index < songsSnapshot.count else { return }
        guard let startFrame = schedule.globalStartFrame(forSong: index) else { return }
        let sec = Double(startFrame) / schedule.sampleRate
        if isPlaying && !isPaused {
            play(fromGlobalSeconds: sec)
        } else {
            if isPlaying { stop() }
            setPlayheadToGlobalFrame(startFrame)
        }
    }

    func previousTrack() {
        guard !songsSnapshot.isEmpty else { return }
        let curStart = schedule.globalStartFrame(forSong: currentSongIndex) ?? 0
        let curStartSec = Double(curStart) / schedule.sampleRate
        if currentGlobalTime - curStartSec > 3.0 {
            jumpToTrack(index: currentSongIndex)
        } else {
            jumpToTrack(index: max(0, currentSongIndex - 1))
        }
    }

    func nextTrack() {
        guard !songsSnapshot.isEmpty else { return }
        jumpToTrack(index: min(songsSnapshot.count - 1, currentSongIndex + 1))
    }

    /// Jumps 8 seconds before the next upcoming transition so transitions can be audited back-to-back.
    func jumpToNextTransition() {
        guard !schedule.segments.isEmpty else { return }
        let curFrame = Int(currentGlobalTime * schedule.sampleRate)
        guard let nextTrans = schedule.nextTransition(after: curFrame) else { return }
        let leadFrames = Int(8.0 * schedule.sampleRate)
        let targetFrame = max(0, nextTrans.globalStartFrame - leadFrames)
        let targetSec = Double(targetFrame) / schedule.sampleRate
        play(fromGlobalSeconds: targetSec)
    }

    /// Current segment description & countdown to next transition.
    var isInTransition: Bool {
        guard currentSegmentIndex >= 0 && currentSegmentIndex < schedule.segments.count else { return false }
        return schedule.segments[currentSegmentIndex].isTransition
    }

    var currentTransitionPair: (from: Int, to: Int)? {
        guard currentSegmentIndex >= 0 && currentSegmentIndex < schedule.segments.count else { return nil }
        if case .transition(let fromIdx, let toIdx, _, _, _, _) = schedule.segments[currentSegmentIndex].kind {
            return (fromIdx, toIdx)
        }
        return nil
    }

    var secondsUntilNextTransition: Double? {
        guard !isInTransition else { return nil }
        let curFrame = Int(currentGlobalTime * schedule.sampleRate)
        guard let nextTrans = schedule.nextTransition(after: curFrame) else { return nil }
        return max(0, Double(nextTrans.globalStartFrame - curFrame) / schedule.sampleRate)
    }

    // MARK: - Playback Core

    func play(fromGlobalSeconds seconds: Double) {
        guard !schedule.segments.isEmpty else { return }
        model?.haltPlayback()
        errorMessage = ""

        playbackGeneration += 1
        let gen = playbackGeneration
        prerenderTask?.cancel()
        prerenderTask = nil
        immediateRenderTask?.cancel()
        immediateRenderTask = nil
        activePrerenderSegIndex = nil

        playerNode.stop()
        scheduledItems.removeAll()
        nextNodeFrame = 0
        lastKnownNodeFrame = 0

        let clampedSec = max(0, min(seconds, max(0, schedule.totalDuration - 0.05)))
        let targetFrame = Int(clampedSec * schedule.sampleRate)
        guard let loc = schedule.locate(globalFrame: targetFrame) else { return }

        setPlayheadToGlobalFrame(targetFrame)
        nextScheduleSegIndex = loc.segmentIndex
        nextScheduleLocalFrame = loc.localFrame

        do {
            try ensureEngineRunning(sampleRate: schedule.sampleRate)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        let seg = schedule.segments[loc.segmentIndex]
        switch seg.kind {
        case .songBody:
            ensureAheadScheduled(currentNodeFrame: 0, generation: gen)
            guard !scheduledItems.isEmpty else { return }
            playerNode.play()
            isPlaying = true
            isPaused = false
            isLoadingTransition = false
            startTimerIfNeeded()
            triggerNextTransitionPrerenderIfNeeded(generation: gen)

        case .transition(let fromIdx, let toIdx, _, _, _, _):
            if let cached = cachedTransition(forSegmentIndex: loc.segmentIndex) {
                schedule.applyRenderedSpan(cached.span, transitionSegmentIndex: loc.segmentIndex)
                nextTransitionState = .ready(from: fromIdx, to: toIdx)
                ensureAheadScheduled(currentNodeFrame: 0, generation: gen)
                guard !scheduledItems.isEmpty else { return }
                playerNode.play()
                isPlaying = true
                isPaused = false
                isLoadingTransition = false
                startTimerIfNeeded()
                triggerNextTransitionPrerenderIfNeeded(generation: gen)
            } else {
                // Render this transition immediately on background thread, then start playing.
                isPlaying = true
                isPaused = false
                isLoadingTransition = true
                nextTransitionState = .preparing(from: fromIdx, to: toIdx)
                let segIdx = loc.segmentIndex
                let localFrame = loc.localFrame
                immediateRenderTask = Task { [weak self] in
                    guard let self else { return }
                    let rendered = await self.renderTransition(segmentIndex: segIdx, priority: .userInitiated)
                    guard self.playbackGeneration == gen else { return }
                    self.isLoadingTransition = false
                    guard let entry = rendered else {
                        self.isPlaying = false
                        return
                    }
                    self.schedule.applyRenderedSpan(entry.span, transitionSegmentIndex: segIdx)
                    let clampedLocal = min(localFrame, max(0, Int(entry.buffer.frameLength) - 1))
                    self.nextScheduleSegIndex = segIdx
                    self.nextScheduleLocalFrame = clampedLocal
                    self.nextTransitionState = .ready(from: fromIdx, to: toIdx)
                    self.ensureAheadScheduled(currentNodeFrame: 0, generation: gen)
                    guard !self.scheduledItems.isEmpty else {
                        self.isPlaying = false
                        return
                    }
                    self.playerNode.play()
                    self.startTimerIfNeeded()
                    self.triggerNextTransitionPrerenderIfNeeded(generation: gen)
                }
            }
        }
    }

    private func ensureEngineRunning(sampleRate: Double) throws {
        if abs(engineConfiguredRate - sampleRate) > 0.5 {
            if engine.isRunning {
                engine.stop()
            }
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false
            ) else {
                throw PlanError("Could not create stereo float audio format at \(sampleRate) Hz.")
            }
            engine.disconnectNodeOutput(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: format)
            engineConfiguredRate = sampleRate
            engine.prepare()
        }
        if !engine.isRunning {
            try engine.start()
        }
        cachedOutputLatency = max(0.0, min(0.35, engine.outputNode.presentationLatency))
    }

    /// Schedules one in-memory chunk of a song body directly from SongAudio (no disk I/O, no resampling).
    @discardableResult
    private func scheduleNextSongBodyChunk(generation: Int) -> Bool {
        let segIdx = nextScheduleSegIndex
        guard segIdx >= 0 && segIdx < schedule.segments.count else { return false }
        let seg = schedule.segments[segIdx]
        guard case .songBody(let songIdx, let startFrame, let frameCount) = seg.kind else { return false }
        guard songIdx >= 0 && songIdx < songsSnapshot.count else { return false }

        let localStart = nextScheduleLocalFrame
        let remaining = frameCount - localStart
        if remaining <= 0 {
            nextScheduleSegIndex = segIdx + 1
            nextScheduleLocalFrame = 0
            return true
        }

        let audio = songsSnapshot[songIdx].audio
        let audioFrames = min(audio.left.count, audio.right.count)
        let absStart = max(0, min(startFrame + localStart, max(0, audioFrames - 1)))
        let maxAvail = max(0, audioFrames - absStart)
        let chunkCap = max(4096, Int(schedule.sampleRate * chunkDurationSeconds))
        let chunkFrames = min(chunkCap, min(remaining, maxAvail))
        if chunkFrames <= 0 {
            nextScheduleSegIndex = segIdx + 1
            nextScheduleLocalFrame = 0
            return true
        }

        guard let buffer = Self.makePCMBuffer(
            left: audio.left,
            right: audio.right,
            startFrame: absStart,
            frameCount: chunkFrames,
            sampleRate: audio.sampleRate
        ) else {
            errorMessage = L("Kunne ikke opprette lydbuffer.", "Could not create audio buffer.")
            return false
        }

        let nodeStart = nextNodeFrame
        let nodeEnd = nodeStart + Int64(chunkFrames)
        let item = ScheduledItem(
            segmentIndex: segIdx,
            globalStartFrame: seg.globalStartFrame + localStart,
            frameCount: chunkFrames,
            nodeStartFrame: nodeStart,
            buffer: buffer
        )
        scheduledItems.append(item)
        nextNodeFrame = nodeEnd

        let nextLocal = localStart + chunkFrames
        let isSegmentEnd = nextLocal >= frameCount || (absStart + chunkFrames) >= audioFrames
        if isSegmentEnd {
            nextScheduleSegIndex = segIdx + 1
            nextScheduleLocalFrame = 0
        } else {
            nextScheduleLocalFrame = nextLocal
        }

        playerNode.scheduleBuffer(
            buffer,
            at: nil,
            options: [],
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onChunkPlayedBack(
                    nodeEndFrame: nodeEnd,
                    segmentIndex: segIdx,
                    isSegmentEnd: isSegmentEnd,
                    generation: generation
                )
            }
        }
        return true
    }

    /// Schedules a rendered transition PCM buffer (or slice from nextScheduleLocalFrame).
    @discardableResult
    private func scheduleTransitionBuffer(
        segmentIndex: Int,
        buffer: AVAudioPCMBuffer,
        localStartFrame: Int,
        generation: Int
    ) -> Bool {
        guard segmentIndex >= 0 && segmentIndex < schedule.segments.count else { return false }
        let seg = schedule.segments[segmentIndex]
        let totalLen = Int(buffer.frameLength)
        let start = max(0, min(localStartFrame, max(0, totalLen - 1)))
        let remaining = totalLen - start
        if remaining <= 0 {
            nextScheduleSegIndex = segmentIndex + 1
            nextScheduleLocalFrame = 0
            return true
        }

        let playBuf: AVAudioPCMBuffer
        if start == 0 {
            playBuf = buffer
        } else {
            guard let sliced = sliceBuffer(buffer, from: start, count: remaining) else { return false }
            playBuf = sliced
        }

        let nodeStart = nextNodeFrame
        let nodeEnd = nodeStart + Int64(remaining)
        let item = ScheduledItem(
            segmentIndex: segmentIndex,
            globalStartFrame: seg.globalStartFrame + start,
            frameCount: remaining,
            nodeStartFrame: nodeStart,
            buffer: playBuf
        )
        scheduledItems.append(item)
        nextNodeFrame = nodeEnd
        nextScheduleSegIndex = segmentIndex + 1
        nextScheduleLocalFrame = 0

        playerNode.scheduleBuffer(
            playBuf,
            at: nil,
            options: [],
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onChunkPlayedBack(
                    nodeEndFrame: nodeEnd,
                    segmentIndex: segmentIndex,
                    isSegmentEnd: true,
                    generation: generation
                )
            }
        }
        return true
    }

    private func onChunkPlayedBack(
        nodeEndFrame: Int64,
        segmentIndex: Int,
        isSegmentEnd: Bool,
        generation: Int
    ) {
        guard playbackGeneration == generation else { return }

        // Keep ~0.5 s of finished tail behind nodeEndFrame so latency-compensated scope reads never miss across boundaries.
        let keepAfter = nodeEndFrame - Int64(max(8192, Int(schedule.sampleRate * 0.5)))
        if scheduledItems.count > 2 {
            scheduledItems.removeAll { item in
                let end = item.nodeStartFrame + Int64(item.frameCount)
                return end < keepAfter
            }
        }

        if isSegmentEnd && segmentIndex >= schedule.segments.count - 1 {
            // Reached the end of the entire set!
            stop()
            currentGlobalTime = schedule.totalDuration
            return
        }

        ensureAheadScheduled(currentNodeFrame: nodeEndFrame, generation: generation)
        triggerNextTransitionPrerenderIfNeeded(generation: generation)
    }

    /// Keeps at least minQueuedAheadSeconds (12 s) of in-memory PCM buffers queued on playerNode
    /// so playback across chunks, song bodies, and Rubber Band R3 transitions is 100% gapless and glitch-free.
    private func ensureAheadScheduled(currentNodeFrame: Int64, generation: Int) {
        guard playbackGeneration == generation else { return }
        let minAheadFrames = Int64(schedule.sampleRate * minQueuedAheadSeconds)

        while nextScheduleSegIndex < schedule.segments.count {
            let queuedAhead = nextNodeFrame - currentNodeFrame
            if queuedAhead >= minAheadFrames && !scheduledItems.isEmpty {
                break
            }

            let segIdx = nextScheduleSegIndex
            let seg = schedule.segments[segIdx]
            switch seg.kind {
            case .songBody:
                if !scheduleNextSongBodyChunk(generation: generation) {
                    return
                }
            case .transition(let fromIdx, let toIdx, _, _, _, _):
                if let cached = cachedTransition(forSegmentIndex: segIdx) {
                    schedule.applyRenderedSpan(cached.span, transitionSegmentIndex: segIdx)
                    nextTransitionState = .ready(from: fromIdx, to: toIdx)
                    if !scheduleTransitionBuffer(
                        segmentIndex: segIdx,
                        buffer: cached.buffer,
                        localStartFrame: nextScheduleLocalFrame,
                        generation: generation
                    ) {
                        return
                    }
                } else {
                    startPrerender(segmentIndex: segIdx, fromIndex: fromIdx, toIndex: toIdx, generation: generation)
                    return
                }
            }
        }
    }

    /// Starts low-priority (.utility) background pre-rendering of the next upcoming transition
    /// so it is ready in cache well before the playhead reaches it, without competing with audio playback.
    private func triggerNextTransitionPrerenderIfNeeded(generation: Int) {
        guard playbackGeneration == generation else { return }
        let startSearch = max(currentSegmentIndex, nextScheduleSegIndex)
        guard startSearch < schedule.segments.count else { return }

        for idx in startSearch..<schedule.segments.count {
            if case .transition(let fromIdx, let toIdx, _, _, _, _) = schedule.segments[idx].kind {
                if cachedTransition(forSegmentIndex: idx) != nil {
                    nextTransitionState = .ready(from: fromIdx, to: toIdx)
                } else {
                    startPrerender(segmentIndex: idx, fromIndex: fromIdx, toIndex: toIdx, generation: generation)
                }
                return
            }
        }
    }

    private func startPrerender(segmentIndex: Int, fromIndex: Int, toIndex: Int, generation: Int) {
        if activePrerenderSegIndex == segmentIndex { return }
        prerenderTask?.cancel()
        activePrerenderSegIndex = segmentIndex
        nextTransitionState = .preparing(from: fromIndex, to: toIndex)

        prerenderTask = Task { [weak self] in
            // Brief yield so initial playback buffers settle before Rubber Band starts on efficiency cores.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, !Task.isCancelled, self.playbackGeneration == generation else { return }

            let entry = await self.renderTransition(segmentIndex: segmentIndex, priority: .utility)
            guard self.playbackGeneration == generation else { return }
            self.activePrerenderSegIndex = nil
            if let entry {
                self.schedule.applyRenderedSpan(entry.span, transitionSegmentIndex: segmentIndex)
                self.nextTransitionState = .ready(from: fromIndex, to: toIndex)
                let curNodeFrame = self.currentAudibleNodeFrame() ?? self.lastKnownNodeFrame
                self.ensureAheadScheduled(currentNodeFrame: curNodeFrame, generation: generation)
            }
        }
    }

    // MARK: - Transition Rendering & LRU Cache

    private func cacheKey(forSegmentIndex segIdx: Int) -> String? {
        guard segIdx >= 0 && segIdx < schedule.segments.count else { return nil }
        guard case .transition(let fromIdx, let toIdx, let aStart, _, _, _) = schedule.segments[segIdx].kind else {
            return nil
        }
        guard fromIdx < songsSnapshot.count, toIdx < songsSnapshot.count, fromIdx < paramsSnapshot.count else {
            return nil
        }
        let a = songsSnapshot[fromIdx]
        let b = songsSnapshot[toIdx]
        let paramsDesc = String(describing: paramsSnapshot[fromIdx])
        return "\(a.id.uuidString)->\(b.id.uuidString)|\(aStart)|\(paramsDesc)"
    }

    private func cachedTransition(forSegmentIndex segIdx: Int) -> CachedTransition? {
        guard let key = cacheKey(forSegmentIndex: segIdx) else { return nil }
        guard let idx = transitionCache.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = transitionCache.remove(at: idx)
        transitionCache.append(entry)
        return entry
    }

    private func storeInCache(_ entry: CachedTransition) {
        transitionCache.removeAll { $0.key == entry.key }
        transitionCache.append(entry)
        if transitionCache.count > maxCachedTransitions {
            transitionCache.removeFirst(transitionCache.count - maxCachedTransitions)
        }
    }

    private func renderTransition(segmentIndex: Int, priority: TaskPriority) async -> CachedTransition? {
        if let existing = cachedTransition(forSegmentIndex: segmentIndex) {
            return existing
        }
        guard segmentIndex >= 0 && segmentIndex < schedule.segments.count else { return nil }
        guard case .transition(let fromIdx, let toIdx, let aStart, _, _, _) = schedule.segments[segmentIndex].kind else {
            return nil
        }
        guard fromIdx < songsSnapshot.count,
              toIdx < songsSnapshot.count,
              fromIdx < plansSnapshot.count,
              fromIdx < paramsSnapshot.count,
              let key = cacheKey(forSegmentIndex: segmentIndex)
        else { return nil }

        let songA = songsSnapshot[fromIdx]
        let songB = songsSnapshot[toIdx]
        guard let aAnalysis = songA.analysis,
              let bAnalysis = songB.analysis,
              let plan = plansSnapshot[fromIdx]
        else { return nil }
        let params = paramsSnapshot[fromIdx]

        let renderTask = Task.detached(priority: priority) { () -> Result<RenderedSpan, Error> in
            do {
                var aStems: StemSeparationResult? = nil
                var bStems: StemSeparationResult? = nil
                #if canImport(CoreML)
                if params.aTransitionStems?.anyMuted == true {
                    aStems = StemSeparator.loadCached(for: songA.url)
                }
                if params.bTransitionStems?.anyMuted == true {
                    bStems = StemSeparator.loadCached(for: songB.url)
                }
                #endif
                let span = try MixRenderer.render(
                    a: songA.audio,
                    b: songB.audio,
                    aGrid: aAnalysis.grid,
                    bGrid: bAnalysis.grid,
                    plan: plan,
                    parameters: params,
                    aStart: aStart,
                    stretcher: RubberBandTimeStretcher(),
                    aAnalysis: aAnalysis,
                    bAnalysis: bAnalysis,
                    aStems: aStems,
                    bStems: bStems
                )
                return .success(span)
            } catch {
                return .failure(error)
            }
        }
        let result = await renderTask.value

        switch result {
        case .success(let span):
            let count = min(span.left.count, span.right.count)
            guard let buffer = Self.makePCMBuffer(
                left: span.left,
                right: span.right,
                startFrame: 0,
                frameCount: count,
                sampleRate: span.sampleRate
            ) else {
                nextTransitionState = .failed(L("Kunne ikke opprette lydbuffer.", "Could not create audio buffer."))
                return nil
            }
            let entry = CachedTransition(key: key, span: span, buffer: buffer)
            storeInCache(entry)
            return entry
        case .failure(let error):
            errorMessage = error.localizedDescription
            nextTransitionState = .failed(error.localizedDescription)
            return nil
        }
    }

    /// Vectorized Int16 -> Float32 stereo buffer conversion via Accelerate/vDSP (< 0.1 ms per 4 s chunk).
    static func makePCMBuffer(
        left: [Int16],
        right: [Int16],
        startFrame: Int,
        frameCount: Int,
        sampleRate: Double
    ) -> AVAudioPCMBuffer? {
        let total = min(left.count, right.count)
        guard startFrame >= 0, frameCount > 0, startFrame + frameCount <= total,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channels = buffer.floatChannelData
        else { return nil }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        let dstL = channels[0]
        let dstR = channels[1]
        var scale: Float = 1.0 / 32768.0
        let vLen = vDSP_Length(frameCount)
        left.withUnsafeBufferPointer { srcL in
            right.withUnsafeBufferPointer { srcR in
                guard let pL = srcL.baseAddress, let pR = srcR.baseAddress else { return }
                vDSP_vflt16(pL.advanced(by: startFrame), 1, dstL, 1, vLen)
                vDSP_vsmul(dstL, 1, &scale, dstL, 1, vLen)
                vDSP_vflt16(pR.advanced(by: startFrame), 1, dstR, 1, vLen)
                vDSP_vsmul(dstR, 1, &scale, dstR, 1, vLen)
            }
        }
        return buffer
    }

    private func sliceBuffer(_ source: AVAudioPCMBuffer, from start: Int, count: Int) -> AVAudioPCMBuffer? {
        guard count > 0,
              start >= 0,
              start + count <= Int(source.frameLength),
              let srcCh = source.floatChannelData,
              let dst = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: AVAudioFrameCount(count)),
              let dstCh = dst.floatChannelData
        else { return nil }
        dst.frameLength = AVAudioFrameCount(count)
        dstCh[0].update(from: srcCh[0].advanced(by: start), count: count)
        dstCh[1].update(from: srcCh[1].advanced(by: start), count: count)
        return dst
    }

    // MARK: - 5 Hz Housekeeping Timer & Display-Synced 60 fps Sample-Clock Metering

    private func startTimerIfNeeded() {
        guard windowIsOpen else { return }
        if !isMeterActive {
            lastMeterTimestamp = CFAbsoluteTimeGetCurrent()
            isMeterActive = true
        }
        guard uiTimer == nil else { return }
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickHousekeeping()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        uiTimer = timer
    }

    private func stopTimer() {
        uiTimer?.invalidate()
        uiTimer = nil
        if isMeterActive {
            isMeterActive = false
        }
    }

    /// Computes the continuous audible sample frame on playerNode by interpolating
    /// between CoreAudio render quanta with Mach host time and compensating for
    /// hardware/driver output presentation latency.
    private func currentAudibleNodeFrame() -> Int64? {
        guard let nodeTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleTime >= 0
        else { return nil }

        let sr = playerTime.sampleRate > 0 ? playerTime.sampleRate : schedule.sampleRate
        var frame = playerTime.sampleTime

        if nodeTime.isHostTimeValid {
            let nowSec = AVAudioTime.seconds(forHostTime: mach_absolute_time())
            let renderSec = AVAudioTime.seconds(forHostTime: nodeTime.hostTime)
            let deltaSec = max(-0.08, min(0.08, nowSec - renderSec))
            frame += Int64((deltaSec * sr).rounded())
        }

        frame -= Int64((cachedOutputLatency * sr).rounded())
        return max(0, frame)
    }

    /// Copies exactly count stereo frames ending at endFrame directly from scheduled
    /// in-memory PCM buffers into caller-owned scratch pointers (zero extra ring buffering).
    private func readScheduledWindow(
        endingAtNodeFrame endFrame: Int64,
        intoLeft dstL: UnsafeMutablePointer<Float>,
        intoRight dstR: UnsafeMutablePointer<Float>,
        count: Int
    ) -> Int {
        guard count > 0, endFrame > 0 else { return 0 }
        let winStart = endFrame - Int64(count)
        let validStart = max(Int64(0), winStart)
        let leadingZeros = Int(validStart - winStart)

        if leadingZeros > 0 {
            dstL.update(repeating: 0, count: leadingZeros)
            dstR.update(repeating: 0, count: leadingZeros)
        }

        var cursor = validStart
        var dstPos = leadingZeros

        for item in scheduledItems {
            let itemStart = item.nodeStartFrame
            let itemEnd = itemStart + Int64(item.frameCount)
            if itemEnd <= cursor { continue }
            if itemStart >= endFrame { break }

            // Zero-fill any tiny gap before this item
            if itemStart > cursor {
                let gap = Int(min(itemStart, endFrame) - cursor)
                if gap > 0 {
                    dstL.advanced(by: dstPos).update(repeating: 0, count: gap)
                    dstR.advanced(by: dstPos).update(repeating: 0, count: gap)
                    dstPos += gap
                    cursor += Int64(gap)
                }
            }

            let segStart = max(cursor, itemStart)
            let segEnd = min(endFrame, itemEnd)
            let n = Int(segEnd - segStart)
            let srcOffset = Int(segStart - itemStart)
            if n > 0, let channels = item.buffer.floatChannelData {
                dstL.advanced(by: dstPos).update(from: channels[0].advanced(by: srcOffset), count: n)
                dstR.advanced(by: dstPos).update(from: channels[1].advanced(by: srcOffset), count: n)
                dstPos += n
                cursor = segEnd
            }
            if cursor >= endFrame { break }
        }

        if dstPos < count {
            let rem = count - dstPos
            dstL.advanced(by: dstPos).update(repeating: 0, count: rem)
            dstR.advanced(by: dstPos).update(repeating: 0, count: rem)
        }
        return count
    }

    /// Called on every display vsync frame by the isolated VisualizerRackView's TimelineView.
    /// Does NOT publish any @Published state, so the rest of the window never re-layouts at 60 fps.
    func sampleLiveMeters() -> AudioMeterSnapshot {
        let now = CFAbsoluteTimeGetCurrent()
        let dt = Float(max(0.004, min(0.1, now - lastMeterTimestamp)))
        lastMeterTimestamp = now

        let activelyPlaying = isPlaying && !isPaused && !isLoadingTransition
        if activelyPlaying {
            guard let nodeFrame = currentAudibleNodeFrame() else {
                return lastMeterSnapshot
            }
            lastKnownNodeFrame = nodeFrame
            let snap = meterEngine.processDirect(dt: dt, isPlaying: true) { dstL, dstR, count in
                self.readScheduledWindow(endingAtNodeFrame: nodeFrame, intoLeft: dstL, intoRight: dstR, count: count)
            }
            lastMeterSnapshot = snap
            return snap
        } else {
            let snap = meterEngine.processDirect(dt: dt, isPlaying: false) { _, _, _ in 0 }
            lastMeterSnapshot = snap
            return snap
        }
    }

    /// Low-rate (5 Hz) housekeeping for timecode, track/segment labels, queue top-up & idle cutoff.
    private func tickHousekeeping() {
        guard windowIsOpen else {
            stopTimer()
            return
        }

        let activelyPlaying = isPlaying && !isPaused && !isLoadingTransition

        if activelyPlaying {
            if engine.isRunning {
                cachedOutputLatency = max(0.0, min(0.35, engine.outputNode.presentationLatency))
            }
            if let nodeFrame = currentAudibleNodeFrame() {
                lastKnownNodeFrame = nodeFrame

                if let item = scheduledItems.last(where: { nodeFrame >= $0.nodeStartFrame }) {
                    let offset = min(Int64(item.frameCount), max(0, nodeFrame - item.nodeStartFrame))
                    let globalFrame = item.globalStartFrame + Int(offset)
                    let newTime = Double(globalFrame) / max(1, schedule.sampleRate)
                    let clampedTime = min(schedule.totalDuration, max(0, newTime))
                    if abs(clampedTime - currentGlobalTime) >= 0.05 {
                        currentGlobalTime = clampedTime
                    }
                    if item.segmentIndex != currentSegmentIndex {
                        currentSegmentIndex = item.segmentIndex
                        updateIndicesForCurrentTime()
                        triggerNextTransitionPrerenderIfNeeded(generation: playbackGeneration)
                    }
                }

                // Belt-and-suspenders queue top-up
                let minAheadFrames = Int64(schedule.sampleRate * minQueuedAheadSeconds)
                if nextNodeFrame - nodeFrame < minAheadFrames {
                    ensureAheadScheduled(currentNodeFrame: nodeFrame, generation: playbackGeneration)
                }
            }
        } else if lastMeterSnapshot.isAtRest {
            // Meters finished decaying to rest — pause TimelineView & stop timer completely (0% CPU at rest).
            stopTimer()
        }
    }

    private func setPlayheadToGlobalFrame(_ globalFrame: Int) {
        let clamped = max(0, min(globalFrame, schedule.totalFrames))
        currentGlobalTime = Double(clamped) / max(1, schedule.sampleRate)
        updateIndicesForCurrentTime()
    }

    private func updateIndicesForCurrentTime() {
        let frame = Int(currentGlobalTime * schedule.sampleRate)
        guard let loc = schedule.locate(globalFrame: frame) else {
            currentSegmentIndex = 0
            currentSongIndex = 0
            return
        }
        currentSegmentIndex = loc.segmentIndex
        let seg = schedule.segments[loc.segmentIndex]
        currentSongIndex = seg.primarySongIndex
    }

    static func cleanTitle(for url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }
}
#endif
