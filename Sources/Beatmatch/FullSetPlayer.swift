#if os(macOS)
import AVFoundation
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
    }

    private struct CachedTransition {
        let key: String
        let span: RenderedSpan
        let buffer: AVAudioPCMBuffer
    }

    private weak var model: PlaylistModel?

    // Audio engine
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var engineConfiguredRate: Double = 0
    private var tapInstalled = false

    // Featherweight metering
    let meterRing = AudioMeterRingBuffer()
    private let meterEngine = AudioMeterEngine(sampleRate: 48_000)

    // Published state for UI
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
    @Published var meterSnapshot: AudioMeterSnapshot = .silent
    @Published var layoutMode: SetPlayerLayoutMode = .vuScope

    // Internal scheduling state
    private var playbackGeneration: Int = 0
    private var scheduledItems: [ScheduledItem] = []
    private var nextNodeFrame: Int64 = 0
    private var lastScheduledSegmentIndex: Int = -1
    private var activePrerenderSegIndex: Int? = nil
    private var prerenderTask: Task<Void, Never>? = nil
    private var immediateRenderTask: Task<Void, Never>? = nil

    // LRU cache (up to 4 rendered transitions)
    private var transitionCache: [CachedTransition] = []
    private let maxCachedTransitions = 4

    // 30 fps UI timer (runs ONLY while window is open AND playing or decaying to rest)
    private var windowIsOpen = false
    private var uiTimer: Timer? = nil
    private var lastTickTimestamp: CFTimeInterval = 0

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
            removeTapIfInstalled()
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
        playerNode.reset()
        scheduledItems.removeAll()
        nextNodeFrame = 0
        lastScheduledSegmentIndex = -1

        isPlaying = false
        isPaused = false
        isLoadingTransition = false
        nextTransitionState = .idle
        meterRing.reset()

        if windowIsOpen && !meterSnapshot.isAtRest {
            startTimerIfNeeded()
        } else {
            meterEngine.reset()
            meterSnapshot = .silent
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
        let curFrame = Int((currentGlobalTime + 0.5) * schedule.sampleRate)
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
        playerNode.reset()
        scheduledItems.removeAll()
        nextNodeFrame = 0
        lastScheduledSegmentIndex = -1
        meterRing.reset()

        let clampedSec = max(0, min(seconds, max(0, schedule.totalDuration - 0.05)))
        let targetFrame = Int(clampedSec * schedule.sampleRate)
        guard let loc = schedule.locate(globalFrame: targetFrame) else { return }

        setPlayheadToGlobalFrame(targetFrame)

        do {
            try ensureEngineRunning(sampleRate: schedule.sampleRate)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        let seg = schedule.segments[loc.segmentIndex]
        switch seg.kind {
        case .songBody:
            if scheduleSongBody(segmentIndex: loc.segmentIndex, localStartFrame: loc.localFrame, generation: gen) {
                playerNode.play()
                isPlaying = true
                isPaused = false
                isLoadingTransition = false
                startTimerIfNeeded()
                ensureAheadScheduled(generation: gen)
            }
        case .transition(let fromIdx, let toIdx, _, _, _, _):
            if let cached = cachedTransition(forSegmentIndex: loc.segmentIndex) {
                if scheduleTransitionBuffer(
                    segmentIndex: loc.segmentIndex,
                    buffer: cached.buffer,
                    localStartFrame: loc.localFrame,
                    generation: gen
                ) {
                    playerNode.play()
                    isPlaying = true
                    isPaused = false
                    isLoadingTransition = false
                    nextTransitionState = .ready(from: fromIdx, to: toIdx)
                    startTimerIfNeeded()
                    ensureAheadScheduled(generation: gen)
                }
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
                    let rendered = await self.renderTransition(segmentIndex: segIdx)
                    guard self.playbackGeneration == gen else { return }
                    self.isLoadingTransition = false
                    guard let entry = rendered else {
                        self.isPlaying = false
                        return
                    }
                    self.schedule.applyRenderedSpan(entry.span, transitionSegmentIndex: segIdx)
                    let clampedLocal = min(localFrame, max(0, Int(entry.buffer.frameLength) - 1))
                    if self.scheduleTransitionBuffer(
                        segmentIndex: segIdx,
                        buffer: entry.buffer,
                        localStartFrame: clampedLocal,
                        generation: gen
                    ) {
                        self.playerNode.play()
                        self.nextTransitionState = .ready(from: fromIdx, to: toIdx)
                        self.startTimerIfNeeded()
                        self.ensureAheadScheduled(generation: gen)
                    }
                }
            }
        }
    }

    private func ensureEngineRunning(sampleRate: Double) throws {
        if abs(engineConfiguredRate - sampleRate) > 0.5 || !tapInstalled {
            if engine.isRunning {
                engine.stop()
            }
            removeTapIfInstalled()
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

            let ring = meterRing
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                let frames = Int(buffer.frameLength)
                guard frames > 0, let channels = buffer.floatChannelData else { return }
                let chCount = Int(buffer.format.channelCount)
                if chCount >= 2 {
                    ring.write(left: channels[0], right: channels[1], count: frames)
                } else if chCount == 1 {
                    ring.write(left: channels[0], right: channels[0], count: frames)
                }
            }
            tapInstalled = true
            engine.prepare()
        }
        if !engine.isRunning {
            try engine.start()
        }
    }

    private func removeTapIfInstalled() {
        if tapInstalled {
            engine.mainMixerNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    /// Schedules a raw WAV slice directly from disk (no resampling, bit-exact source).
    @discardableResult
    private func scheduleSongBody(segmentIndex: Int, localStartFrame: Int, generation: Int) -> Bool {
        guard segmentIndex >= 0 && segmentIndex < schedule.segments.count else { return false }
        let seg = schedule.segments[segmentIndex]
        guard case .songBody(let songIdx, let startFrame, let frameCount) = seg.kind else { return false }
        guard songIdx >= 0 && songIdx < songsSnapshot.count else { return false }

        let remaining = frameCount - localStartFrame
        guard remaining > 0 else {
            lastScheduledSegmentIndex = max(lastScheduledSegmentIndex, segmentIndex)
            return true
        }

        let url = songsSnapshot[songIdx].url
        do {
            let file = try AVAudioFile(forReading: url)
            let fileFrames = Int(file.length)
            let absStart = max(0, min(startFrame + localStartFrame, max(0, fileFrames - 1)))
            let clampedCount = min(remaining, max(0, fileFrames - absStart))
            guard clampedCount > 0 else {
                lastScheduledSegmentIndex = max(lastScheduledSegmentIndex, segmentIndex)
                return true
            }

            let item = ScheduledItem(
                segmentIndex: segmentIndex,
                globalStartFrame: seg.globalStartFrame + localStartFrame,
                frameCount: clampedCount,
                nodeStartFrame: nextNodeFrame
            )
            scheduledItems.append(item)
            nextNodeFrame += Int64(clampedCount)
            lastScheduledSegmentIndex = segmentIndex

            playerNode.scheduleSegment(
                file,
                startingFrame: AVAudioFramePosition(absStart),
                frameCount: AVAudioFrameCount(clampedCount),
                at: nil,
                completionCallbackType: .dataPlayedBack
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.onSegmentPlayedBack(segmentIndex: segmentIndex, generation: generation)
                }
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Schedules a rendered transition PCM buffer (or slice from localStartFrame).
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
        guard remaining > 0 else {
            lastScheduledSegmentIndex = max(lastScheduledSegmentIndex, segmentIndex)
            return true
        }

        let playBuf: AVAudioPCMBuffer
        if start == 0 {
            playBuf = buffer
        } else {
            guard let sliced = sliceBuffer(buffer, from: start, count: remaining) else { return false }
            playBuf = sliced
        }

        let item = ScheduledItem(
            segmentIndex: segmentIndex,
            globalStartFrame: seg.globalStartFrame + start,
            frameCount: remaining,
            nodeStartFrame: nextNodeFrame
        )
        scheduledItems.append(item)
        nextNodeFrame += Int64(remaining)
        lastScheduledSegmentIndex = segmentIndex

        playerNode.scheduleBuffer(
            playBuf,
            at: nil,
            options: [],
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onSegmentPlayedBack(segmentIndex: segmentIndex, generation: generation)
            }
        }
        return true
    }

    private func onSegmentPlayedBack(segmentIndex: Int, generation: Int) {
        guard playbackGeneration == generation else { return }
        // Prune finished items (keep last few for playhead lookup safety)
        if scheduledItems.count > 4 {
            scheduledItems.removeFirst(scheduledItems.count - 4)
        }
        if segmentIndex >= schedule.segments.count - 1 {
            // Reached the end of the entire set!
            stop()
            currentGlobalTime = schedule.totalDuration
            return
        }
        ensureAheadScheduled(generation: generation)
    }

    /// Keeps up to 2 segments queued ahead on playerNode (e.g. upcoming transition + next song body)
    /// so transitions between WAV bodies and rendered Rubber Band R3 spans are 100% gapless.
    private func ensureAheadScheduled(generation: Int) {
        guard playbackGeneration == generation else { return }

        while lastScheduledSegmentIndex + 1 < schedule.segments.count {
            // Don't queue more than 2 segments ahead of currentSegmentIndex
            if lastScheduledSegmentIndex - currentSegmentIndex >= 2 {
                break
            }
            let nextIdx = lastScheduledSegmentIndex + 1
            let seg = schedule.segments[nextIdx]
            switch seg.kind {
            case .songBody:
                if !scheduleSongBody(segmentIndex: nextIdx, localStartFrame: 0, generation: generation) {
                    return
                }
            case .transition(let fromIdx, let toIdx, _, _, _, _):
                if let cached = cachedTransition(forSegmentIndex: nextIdx) {
                    schedule.applyRenderedSpan(cached.span, transitionSegmentIndex: nextIdx)
                    nextTransitionState = .ready(from: fromIdx, to: toIdx)
                    if !scheduleTransitionBuffer(
                        segmentIndex: nextIdx,
                        buffer: cached.buffer,
                        localStartFrame: 0,
                        generation: generation
                    ) {
                        return
                    }
                } else {
                    // Pre-render in background; once done, re-enter ensureAheadScheduled
                    startPrerender(segmentIndex: nextIdx, fromIndex: fromIdx, toIndex: toIdx, generation: generation)
                    return
                }
            }
        }
    }

    private func startPrerender(segmentIndex: Int, fromIndex: Int, toIndex: Int, generation: Int) {
        if activePrerenderSegIndex == segmentIndex { return }
        prerenderTask?.cancel()
        activePrerenderSegIndex = segmentIndex
        nextTransitionState = .preparing(from: fromIndex, to: toIndex)

        prerenderTask = Task { [weak self] in
            guard let self else { return }
            let entry = await self.renderTransition(segmentIndex: segmentIndex)
            guard self.playbackGeneration == generation else { return }
            self.activePrerenderSegIndex = nil
            if let entry {
                self.schedule.applyRenderedSpan(entry.span, transitionSegmentIndex: segmentIndex)
                self.nextTransitionState = .ready(from: fromIndex, to: toIdxOrFrom(toIndex))
                self.ensureAheadScheduled(generation: generation)
            }
        }
    }

    private func toIdxOrFrom(_ value: Int) -> Int { value }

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

    private func renderTransition(segmentIndex: Int) async -> CachedTransition? {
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

        let renderTask = Task.detached(priority: .userInitiated) { () -> Result<RenderedSpan, Error> in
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
            guard let buffer = makePCMBuffer(left: span.left, right: span.right, sampleRate: span.sampleRate) else {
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

    private func makePCMBuffer(left: [Int16], right: [Int16], sampleRate: Double) -> AVAudioPCMBuffer? {
        let count = min(left.count, right.count)
        guard count > 0,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channels = buffer.floatChannelData
        else { return nil }

        buffer.frameLength = AVAudioFrameCount(count)
        let dstL = channels[0]
        let dstR = channels[1]
        let scale: Float = 1.0 / 32768.0
        left.withUnsafeBufferPointer { srcL in
            right.withUnsafeBufferPointer { srcR in
                guard let pL = srcL.baseAddress, let pR = srcR.baseAddress else { return }
                for i in 0..<count {
                    dstL[i] = Float(pL[i]) * scale
                    dstR[i] = Float(pR[i]) * scale
                }
            }
        }
        return buffer
    }

    private func sliceBuffer(_ source: AVAudioPCMBuffer, from start: Int, count: Int) -> AVAudioPCMBuffer? {
        guard count > 0,
              let srcCh = source.floatChannelData,
              let dst = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: AVAudioFrameCount(count)),
              let dstCh = dst.floatChannelData
        else { return nil }
        dst.frameLength = AVAudioFrameCount(count)
        dstCh[0].update(from: srcCh[0].advanced(by: start), count: count)
        dstCh[1].update(from: srcCh[1].advanced(by: start), count: count)
        return dst
    }

    // MARK: - 30 fps Timer & Playhead Sync

    private func startTimerIfNeeded() {
        guard windowIsOpen, uiTimer == nil else { return }
        lastTickTimestamp = CFAbsoluteTimeGetCurrent()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickUI()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        uiTimer = timer
    }

    private func stopTimer() {
        uiTimer?.invalidate()
        uiTimer = nil
    }

    private func tickUI() {
        guard windowIsOpen else {
            stopTimer()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        let dt = Float(max(0.004, min(0.1, now - lastTickTimestamp)))
        lastTickTimestamp = now

        let activelyPlaying = isPlaying && !isPaused && !isLoadingTransition

        // 1. Update global playhead from AVAudioPlayerNode sample clock
        if activelyPlaying,
           let nodeTime = playerNode.lastRenderTime,
           let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
           playerTime.sampleTime >= 0
        {
            let nodeFrame = playerTime.sampleTime
            if let item = scheduledItems.last(where: { nodeFrame >= $0.nodeStartFrame }) {
                let offset = min(Int64(item.frameCount), max(0, nodeFrame - item.nodeStartFrame))
                let globalFrame = item.globalStartFrame + Int(offset)
                let newTime = Double(globalFrame) / max(1, schedule.sampleRate)
                currentGlobalTime = min(schedule.totalDuration, max(0, newTime))
                if item.segmentIndex != currentSegmentIndex {
                    currentSegmentIndex = item.segmentIndex
                    updateIndicesForCurrentTime()
                    ensureAheadScheduled(generation: playbackGeneration)
                }
            }
        }

        // 2. Run featherweight vDSP metering
        let snap = meterEngine.process(from: meterRing, dt: dt, isPlaying: activelyPlaying)
        meterSnapshot = snap

        // 3. Stop timer completely once paused/stopped and meters have settled (0% CPU at rest)
        if !activelyPlaying && snap.isAtRest {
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

