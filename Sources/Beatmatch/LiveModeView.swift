#if os(macOS)
import AppKit
import Combine
import CoreAudio
import SwiftUI
import BeatmatchEngine
import BeatmatchRubberBand

// MARK: - LiveModeController

@MainActor
final class LiveModeController: ObservableObject {
    let engine: LiveMixerEngine
    let router: LiveAudioRouter
    let recorder: LiveWavRecorder
    let midi: LiveMidiController

    @Published var devices: [CoreAudioOutputDevice] = []
    @Published var masterDeviceID: AudioDeviceID? = nil
    @Published var cueDeviceID: AudioDeviceID? = nil
    @Published var masterPair = StereoChannelPair(leftIndex: 0, rightIndex: 1)
    @Published var cuePair = StereoChannelPair(leftIndex: 2, rightIndex: 3)
    @Published var bufferSize: UInt32 = 256
    @Published var audioRunning: Bool = false
    @Published var audioError: String? = nil
    @Published var showAudioPopover: Bool = false

    @Published var telemetry = LiveTelemetry()
    let displayClockA = SmoothPlayheadClock()
    let displayClockB = SmoothPlayheadClock()
    @Published var deckASongID: UUID? = nil
    @Published var deckBSongID: UUID? = nil
    @Published var deckAPath: String? = nil
    @Published var deckBPath: String? = nil
    @Published var autoTransitionBars: Int = 8

    // Recording state
    @Published var isRecording: Bool = false
    @Published var recordedSeconds: Double = 0
    @Published var lastRecordedURL: URL? = nil
    @Published var recordingError: String? = nil

    // Jog platter rotation angles (degrees, 33 1/3 RPM = 200 deg/sec)
    @Published var platterAngleA: Double = 0
    @Published var platterAngleB: Double = 0

    // Momentary pitch-bend active indicators
    @Published var pitchBendA: Double = 0
    @Published var pitchBendB: Double = 0

    // CoreML 4-stem on-demand separation state per deck
    @Published var stemBusyA: Bool = false
    @Published var stemProgressA: Double = 0
    @Published var stemErrorA: String? = nil
    @Published var stemBusyB: Bool = false
    @Published var stemProgressB: Double = 0
    @Published var stemErrorB: String? = nil

    // Mixer UI bindings (guarded against feedback loops when syncing from engine telemetry)
    @Published var eqHighA: Double = 0 { didSet { if !suppressEngineWrite { engine.setEQ(highDB: eqHighA, on: .a) } } }
    @Published var eqMidA: Double = 0 { didSet { if !suppressEngineWrite { engine.setEQ(midDB: eqMidA, on: .a) } } }
    @Published var eqLowA: Double = 0 { didSet { if !suppressEngineWrite { engine.setEQ(lowDB: eqLowA, on: .a) } } }
    @Published var killHighA: Bool = false { didSet { if !suppressEngineWrite { engine.setEQKill(high: killHighA, on: .a) } } }
    @Published var killMidA: Bool = false { didSet { if !suppressEngineWrite { engine.setEQKill(mid: killMidA, on: .a) } } }
    @Published var killLowA: Bool = false { didSet { if !suppressEngineWrite { engine.setEQKill(low: killLowA, on: .a) } } }
    @Published var filterA: Double = 0 { didSet { if !suppressEngineWrite { engine.setFilter(filterA, on: .a) } } }
    @Published var faderA: Double = 1.0 { didSet { if !suppressEngineWrite { engine.setFader(faderA, on: .a) } } }
    @Published var cueA: Bool = false { didSet { if !suppressEngineWrite { engine.setCueEnabled(cueA, on: .a) } } }
    @Published var tempoA: Double = 1.0 {
        didSet {
            guard !suppressEngineWrite else { return }
            engine.setTempoRatio(tempoA, on: .a)
            let t = engine.telemetry()
            if t.deckB.syncLocked && abs(tempoB - t.deckB.tempoRatio) > 1e-4 {
                withSuppressedEngineWrite { tempoB = t.deckB.tempoRatio }
            }
        }
    }
    @Published var loopBarsA: Int = 4

    @Published var eqHighB: Double = 0 { didSet { if !suppressEngineWrite { engine.setEQ(highDB: eqHighB, on: .b) } } }
    @Published var eqMidB: Double = 0 { didSet { if !suppressEngineWrite { engine.setEQ(midDB: eqMidB, on: .b) } } }
    @Published var eqLowB: Double = 0 { didSet { if !suppressEngineWrite { engine.setEQ(lowDB: eqLowB, on: .b) } } }
    @Published var killHighB: Bool = false { didSet { if !suppressEngineWrite { engine.setEQKill(high: killHighB, on: .b) } } }
    @Published var killMidB: Bool = false { didSet { if !suppressEngineWrite { engine.setEQKill(mid: killMidB, on: .b) } } }
    @Published var killLowB: Bool = false { didSet { if !suppressEngineWrite { engine.setEQKill(low: killLowB, on: .b) } } }
    @Published var filterB: Double = 0 { didSet { if !suppressEngineWrite { engine.setFilter(filterB, on: .b) } } }
    @Published var faderB: Double = 1.0 { didSet { if !suppressEngineWrite { engine.setFader(faderB, on: .b) } } }
    @Published var cueB: Bool = false { didSet { if !suppressEngineWrite { engine.setCueEnabled(cueB, on: .b) } } }
    @Published var tempoB: Double = 1.0 {
        didSet {
            guard !suppressEngineWrite else { return }
            engine.setTempoRatio(tempoB, on: .b)
            let t = engine.telemetry()
            if t.deckA.syncLocked && abs(tempoA - t.deckA.tempoRatio) > 1e-4 {
                withSuppressedEngineWrite { tempoA = t.deckA.tempoRatio }
            }
        }
    }
    @Published var loopBarsB: Int = 4

    @Published var crossfader: Double = 0.0 { didSet { if !suppressEngineWrite { engine.setCrossfader(crossfader) } } }
    @Published var masterVolume: Double = 0.85 { didSet { if !suppressEngineWrite { engine.setMasterVolume(masterVolume) } } }
    @Published var cueVolume: Double = 0.80 { didSet { if !suppressEngineWrite { engine.setCueVolume(cueVolume) } } }
    @Published var cueMasterMix: Double = 0.0 { didSet { if !suppressEngineWrite { engine.setCueMasterMix(cueMasterMix) } } }

    private var suppressEngineWrite = false
    private var wasAutoTransitionActive = false
    private var timerCancellable: AnyCancellable?
    private var terminateCancellable: AnyCancellable?
    private var midiChangeCancellable: AnyCancellable?
    private var isActive = false
    private var lastPollDate = Date()

    private func withSuppressedEngineWrite(_ body: () -> Void) {
        let prev = suppressEngineWrite
        suppressEngineWrite = true
        body()
        suppressEngineWrite = prev
    }

    init() {
        let eng = LiveMixerEngine(sampleRate: 48000.0, stretcherFactory: RubberBandRealTimeStretcher.makeFactory())
        let rec = LiveWavRecorder()
        let rtr = LiveAudioRouter(engine: eng, recorder: rec)
        let midiCtrl = LiveMidiController()

        self.engine = eng
        self.recorder = rec
        self.router = rtr
        self.midi = midiCtrl

        self.router.onDevicesChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshDevices(restartIfRunning: true)
            }
        }
        self.midi.onControl = { [weak self] target, value in
            self?.handleMidiControl(target: target, normalized: value)
        }
        self.midiChangeCancellable = midiCtrl.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        self.terminateCancellable = NotificationCenter.default
            .publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.deactivate()
            }
        refreshDevices(restartIfRunning: false)
    }

    var masterDevice: CoreAudioOutputDevice? {
        devices.first(where: { $0.id == masterDeviceID }) ?? devices.first
    }

    var cueDevice: CoreAudioOutputDevice? {
        guard let id = cueDeviceID else { return nil }
        return devices.first(where: { $0.id == id })
    }

    var isMultiChannelSameDevice: Bool {
        guard let m = masterDevice, let c = cueDevice else { return false }
        return m.id == c.id && m.outputChannels >= 4
    }

    var audioSummaryText: String {
        let mName = masterDevice?.name ?? L("Ingen", "None")
        if isMultiChannelSameDevice {
            return "\(mName) (\(masterPair.label) / Cue \(cuePair.label))"
        }
        let cName = cueDevice?.name ?? L("Ingen", "None")
        return "\(mName) · Cue: \(cName)"
    }

    var activeDeckReferenceBPM: Double? {
        if telemetry.deckA.isPlaying && !telemetry.deckB.isPlaying {
            return telemetry.deckA.effectiveBPM
        }
        if telemetry.deckB.isPlaying && !telemetry.deckA.isPlaying {
            return telemetry.deckB.effectiveBPM
        }
        if telemetry.deckA.isPlaying && telemetry.deckB.isPlaying {
            return crossfader <= 0 ? telemetry.deckA.effectiveBPM : telemetry.deckB.effectiveBPM
        }
        if telemetry.deckA.hasTrack { return telemetry.deckA.effectiveBPM }
        if telemetry.deckB.hasTrack { return telemetry.deckB.effectiveBPM }
        return nil
    }

    func refreshDevices(restartIfRunning: Bool = false) {
        let found = LiveAudioRouter.enumerateOutputDevices()
        devices = found
        if masterDeviceID == nil || !found.contains(where: { $0.id == masterDeviceID }) {
            let defID = LiveAudioRouter.defaultOutputDeviceID()
            masterDeviceID = found.first(where: { $0.id == defID })?.id ?? found.first?.id
        }
        if let cid = cueDeviceID, !found.contains(where: { $0.id == cid }) {
            cueDeviceID = nil
        }
        if let m = masterDevice, m.outputChannels >= 4 {
            let pairs = m.stereoPairs
            if !pairs.contains(masterPair), let first = pairs.first { masterPair = first }
            if !pairs.contains(cuePair) || cuePair == masterPair {
                cuePair = pairs.dropFirst().first ?? masterPair
            }
        }
        if restartIfRunning && isActive {
            restartAudio()
        }
    }

    func activate() {
        guard !isActive else { return }
        isActive = true
        lastPollDate = Date()
        refreshDevices(restartIfRunning: false)
        midi.refreshSources()
        restartAudio()
        timerCancellable = Timer.publish(every: 1.0 / 30.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.pollTelemetry()
            }
    }

    func deactivate() {
        isActive = false
        if isRecording {
            stopRecording()
        }
        timerCancellable?.cancel()
        timerCancellable = nil
        engine.stopAll()
        router.stop()
        audioRunning = false
    }

    func restartAudio() {
        guard let m = masterDevice else {
            audioError = L("Fant ingen CoreAudio-utgangsenhet.", "No CoreAudio output device found.")
            audioRunning = false
            return
        }
        do {
            try router.start(
                masterDevice: m,
                cueDevice: cueDevice,
                masterPair: masterPair,
                cuePair: cuePair,
                bufferFrames: bufferSize
            )
            audioError = nil
            audioRunning = true
        } catch {
            audioError = error.localizedDescription
            audioRunning = false
        }
    }

    func load(song: SongItem, to deck: DeckID, savedHotCues: [Int: Int]) {
        let track = LiveTrackData(
            id: song.id,
            title: song.url.deletingPathExtension().lastPathComponent,
            audio: song.audio,
            analysis: song.analysis
        )
        engine.loadTrack(track, on: deck)
        engine.loadHotCues(savedHotCues, on: deck)
        if deck == .a {
            deckASongID = song.id
            deckAPath = song.url.path
            tempoA = 1.0
            stemBusyA = false
            stemProgressA = 0
            stemErrorA = nil
        } else {
            deckBSongID = song.id
            deckBPath = song.url.path
            tempoB = 1.0
            stemBusyB = false
            stemProgressB = 0
            stemErrorB = nil
        }
        // If stems are already cached on disk, attach them immediately (~5 ms) without running CoreML
        let songURL = song.url
        let songID = song.id
        if StemSeparator.hasCachedStems(for: songURL) {
            Task.detached(priority: .userInitiated) { [weak self] in
                if let cached = StemSeparator.loadCached(for: songURL) {
                    await MainActor.run {
                        guard let self else { return }
                        self.engine.attachStems(cached, forTrackID: songID, on: deck)
                        self.pollTelemetry()
                    }
                }
            }
        }
        if isActive && !audioRunning {
            restartAudio()
        }
        pollTelemetry()
    }

    func separateStems(on deck: DeckID) {
        let trackID = deck == .a ? deckASongID : deckBSongID
        let path = deck == .a ? deckAPath : deckBPath
        guard let trackID, let path else { return }
        if deck == .a ? stemBusyA : stemBusyB { return }

        guard StemSeparator.isModelAvailable else {
            let msg = "CoreML stem-modell mangler (HTDemucs_CoreML.mlmodelc)."
            if deck == .a { stemErrorA = msg } else { stemErrorB = msg }
            return
        }

        if deck == .a {
            stemBusyA = true
            stemProgressA = 0.01
            stemErrorA = nil
        } else {
            stemBusyB = true
            stemProgressB = 0.01
            stemErrorB = nil
        }

        let url = URL(fileURLWithPath: path)
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let separator = try StemSeparator.shared()
                let result = try separator.separateFile(at: url) { frac in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let currentID = (deck == .a ? self.deckASongID : self.deckBSongID)
                        let busy = (deck == .a ? self.stemBusyA : self.stemBusyB)
                        guard currentID == trackID, busy else { return }
                        if deck == .a {
                            self.stemProgressA = frac
                        } else {
                            self.stemProgressB = frac
                        }
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    let currentID = (deck == .a ? self.deckASongID : self.deckBSongID)
                    guard currentID == trackID else { return }
                    self.engine.attachStems(result, forTrackID: trackID, on: deck)
                    if deck == .a {
                        self.stemBusyA = false
                        self.stemProgressA = 1.0
                    } else {
                        self.stemBusyB = false
                        self.stemProgressB = 1.0
                    }
                    self.pollTelemetry()
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    let currentID = (deck == .a ? self.deckASongID : self.deckBSongID)
                    guard currentID == trackID else { return }
                    if deck == .a {
                        self.stemBusyA = false
                        self.stemProgressA = 0
                        self.stemErrorA = error.localizedDescription
                    } else {
                        self.stemBusyB = false
                        self.stemProgressB = 0
                        self.stemErrorB = error.localizedDescription
                    }
                }
            }
        }
    }

    func toggleStem(_ kind: StemKind, on deck: DeckID, solo: Bool) {
        if solo {
            engine.soloStem(kind, on: deck)
        } else {
            let mask = deck == .a ? telemetry.deckA.stemMask : telemetry.deckB.stemMask
            engine.setStemEnabled(kind, enabled: !mask[kind], on: deck)
        }
        pollTelemetry()
    }

    func togglePlay(_ deck: DeckID) {
        engine.togglePlay(on: deck)
    }

    func handleCueButton(_ deck: DeckID) {
        let t = deck == .a ? telemetry.deckA : telemetry.deckB
        if t.isPlaying {
            engine.jumpToCue(on: deck, play: false)
        } else {
            engine.setCuePoint(on: deck)
        }
    }

    func sync(_ deck: DeckID) {
        engine.syncDeck(deck, lock: true)
        let t = engine.telemetry()
        withSuppressedEngineWrite {
            if deck == .a {
                tempoA = t.deckA.tempoRatio
            } else {
                tempoB = t.deckB.tempoRatio
            }
        }
        telemetry = t
    }

    func setPitchBend(_ deck: DeckID, amount: Double) {
        if deck == .a { pitchBendA = amount } else { pitchBendB = amount }
        engine.setPitchBend(on: deck, amount: amount)
    }

    func beatJump(_ deck: DeckID, bars: Int) {
        engine.beatJump(bars: bars, on: deck)
    }

    func toggleLoop(_ deck: DeckID) {
        let t = deck == .a ? telemetry.deckA : telemetry.deckB
        let bars = deck == .a ? loopBarsA : loopBarsB
        engine.setLoop(enabled: !t.loopEnabled, bars: bars, on: deck)
    }

    func setLoopBars(_ deck: DeckID, bars: Int) {
        if deck == .a { loopBarsA = bars } else { loopBarsB = bars }
        let t = deck == .a ? telemetry.deckA : telemetry.deckB
        if t.loopEnabled {
            engine.setLoop(enabled: true, bars: bars, on: deck)
        }
    }

    func handleHotCue(slot: Int, deck: DeckID, model: PlaylistModel, clear: Bool) {
        let path = deck == .a ? deckAPath : deckBPath
        if clear {
            engine.clearHotCue(slot: slot, on: deck)
            if let path { model.setHotCue(for: path, slot: slot, frame: nil) }
        } else {
            let t = deck == .a ? telemetry.deckA : telemetry.deckB
            let existed = t.hotCues[slot] != nil
            engine.triggerHotCue(slot: slot, on: deck)
            if !existed, let path {
                let updated = engine.telemetry()
                let savedFrame = (deck == .a ? updated.deckA.hotCues[slot] : updated.deckB.hotCues[slot])
                model.setHotCue(for: path, slot: slot, frame: savedFrame)
            }
        }
        pollTelemetry()
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        do {
            let url = try recorder.start(sampleRate: router.activeSampleRate)
            isRecording = true
            recordedSeconds = 0
            lastRecordedURL = url
            recordingError = nil
        } catch {
            recordingError = error.localizedDescription
            isRecording = false
        }
    }

    private func stopRecording() {
        let saved = recorder.stop()
        isRecording = false
        lastRecordedURL = saved
    }

    func revealLastRecording() {
        guard let url = lastRecordedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func triggerAutoTransition() {
        if telemetry.autoTransitionActive {
            engine.cancelAutoTransition()
        } else {
            engine.startAutoTransition(bars: autoTransitionBars)
        }
    }

    private func handleMidiControl(target: MidiControlTarget, normalized v: Double) {
        switch target {
        case .crossfader: crossfader = v * 2.0 - 1.0
        case .faderA: faderA = v
        case .faderB: faderB = v
        case .eqHighA: eqHighA = -24.0 + v * 30.0
        case .eqMidA: eqMidA = -24.0 + v * 30.0
        case .eqLowA: eqLowA = -24.0 + v * 30.0
        case .filterA: filterA = v * 2.0 - 1.0
        case .eqHighB: eqHighB = -24.0 + v * 30.0
        case .eqMidB: eqMidB = -24.0 + v * 30.0
        case .eqLowB: eqLowB = -24.0 + v * 30.0
        case .filterB: filterB = v * 2.0 - 1.0
        case .playA: togglePlay(.a)
        case .cueA: handleCueButton(.a)
        case .playB: togglePlay(.b)
        case .cueB: handleCueButton(.b)
        }
    }

    private func pollTelemetry() {
        let now = Date()
        let dt = min(0.1, max(0.0, now.timeIntervalSince(lastPollDate)))
        lastPollDate = now

        let t = engine.telemetry()
        telemetry = t

        // 33 1/3 RPM = 200 degrees per second * tempoRatio
        if t.deckA.isPlaying {
            platterAngleA = (platterAngleA + dt * 200.0 * t.deckA.tempoRatio).truncatingRemainder(dividingBy: 360.0)
        }
        if t.deckB.isPlaying {
            platterAngleB = (platterAngleB + dt * 200.0 * t.deckB.tempoRatio).truncatingRemainder(dividingBy: 360.0)
        }

        if isRecording {
            recordedSeconds = recorder.recordedSeconds
            if let err = recorder.lastWriteError {
                recordingError = err
                stopRecording()
            }
        }

        if t.autoTransitionActive || wasAutoTransitionActive {
            withSuppressedEngineWrite {
                if abs(crossfader - t.crossfader) > 0.002 { crossfader = t.crossfader }
                if abs(eqLowA - t.deckA.eqLowDB) > 0.05 { eqLowA = t.deckA.eqLowDB }
                if abs(eqLowB - t.deckB.eqLowDB) > 0.05 { eqLowB = t.deckB.eqLowDB }
                if abs(tempoA - t.deckA.tempoRatio) > 1e-4 { tempoA = t.deckA.tempoRatio }
                if abs(tempoB - t.deckB.tempoRatio) > 1e-4 { tempoB = t.deckB.tempoRatio }
            }
        }
        wasAutoTransitionActive = t.autoTransitionActive
    }
}

// MARK: - LiveModeView (Native macOS Pro-Audio Aesthetic)

@MainActor
struct LiveModeView: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject var live: LiveModeController
    @ObservedObject private var lang = LanguageStore.shared

    var body: some View {
        VStack(spacing: 0) {
            topLiveBar
            Divider()
            phaseAlignmentStrip
            waveformSection
                .frame(height: 162)
            Divider()
            djConsole
                .frame(maxHeight: .infinity)
            Divider()
            bottomPlaylistStrip
                .frame(height: 146)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Top Live Bar

    private var topLiveBar: some View {
        HStack(spacing: 12) {
            // Master BPM readout
            HStack(spacing: 8) {
                Circle()
                    .fill(live.audioRunning ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 0) {
                    Text("MASTER BPM")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(String(format: "%.2f", live.telemetry.masterBPM))
                        .font(.system(size: 17, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.primary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08), lineWidth: 1))

            // Audio output & CoreMIDI selector popover
            Button {
                live.refreshDevices(restartIfRunning: false)
                live.midi.refreshSources()
                live.showAudioPopover.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(lang.t("Lydutganger", "Audio Outputs"))
                        .fontWeight(.medium)
                    Text("· \(live.audioSummaryText)")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !live.midi.deviceNames.isEmpty {
                        Image(systemName: "pianokeys")
                            .foregroundStyle(.indigo)
                            .help(lang.t("MIDI tilkoblet: \(live.midi.deviceNames.joined(separator: ", "))", "MIDI connected: \(live.midi.deviceNames.joined(separator: ", "))"))
                    }
                }
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .layoutPriority(-1)
            .popover(isPresented: $live.showAudioPopover, arrowEdge: .bottom) {
                audioAndMidiPopover
            }

            // Lossless 24-bit WAV Recorder
            HStack(spacing: 6) {
                Button {
                    live.toggleRecording()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(live.isRecording ? Color.red : Color.red.opacity(0.75))
                            .frame(width: 8, height: 8)
                        Text(live.isRecording ? formatTime(live.recordedSeconds) : lang.t("Ta opp", "Record"))
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(live.isRecording ? Color.red.opacity(0.20) : Color.primary.opacity(0.05))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(live.isRecording ? Color.red.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(lang.t("Ta opp Master-utgangen tapsfritt som 24-bit WAV i ~/Music/Phadio-recordings/", "Record Master output losslessly as 24-bit WAV in ~/Music/Phadio-recordings/"))

                if !live.isRecording, live.lastRecordedURL != nil {
                    Button {
                        live.revealLastRecording()
                    } label: {
                        Label(lang.t("Vis i Finder", "Show in Finder"), systemImage: "folder")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                if let recErr = live.recordingError {
                    Text(recErr)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                        .help(recErr)
                }
            }

            Spacer(minLength: 6)

            // Master Segmented Peak-Hold VU Meter + CLIP LED
            HStack(spacing: 6) {
                Text("MASTER")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                SegmentedHorizontalVUMeter(
                    levelL: live.telemetry.masterPeakL,
                    levelR: live.telemetry.masterPeakR,
                    holdL: live.telemetry.masterPeakHoldL,
                    holdR: live.telemetry.masterPeakHoldR,
                    clipped: live.telemetry.masterClipped,
                    onResetClip: { live.engine.resetMasterClip() }
                )
                .frame(width: 148, height: 18)
            }

            Divider().frame(height: 22)

            // Auto-overgang + remaining bars badge
            HStack(spacing: 6) {
                Picker("", selection: $live.autoTransitionBars) {
                    Text(lang.t("4 takter", "4 bars")).tag(4)
                    Text(lang.t("8 takter", "8 bars")).tag(8)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 122)

                Button {
                    live.triggerAutoTransition()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: live.telemetry.autoTransitionActive ? "stop.fill" : "wand.and.stars")
                        Text(live.telemetry.autoTransitionActive
                             ? lang.t("Overgang: \(live.telemetry.autoTransitionRemainingBars)t igjen", "Transition: \(live.telemetry.autoTransitionRemainingBars)b left")
                             : lang.t("Auto-overgang", "Auto-Transition"))
                            .fontWeight(.semibold)
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(live.telemetry.autoTransitionActive ? Color.orange : Color.accentColor)
                    )
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(!live.telemetry.deckA.hasTrack || !live.telemetry.deckB.hasTrack)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private var audioAndMidiPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(lang.t("Lydutganger & MIDI", "Audio Outputs & MIDI"))
                    .font(.headline)
                Spacer()
                Button {
                    live.refreshDevices(restartIfRunning: true)
                    live.midi.refreshSources()
                } label: {
                    Label(lang.t("Oppdater", "Refresh"), systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(lang.t("Master-utgang (Høyttalere / DAC)", "Master Output (Speakers / DAC)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding(
                    get: { live.masterDeviceID ?? 0 },
                    set: { newID in
                        live.masterDeviceID = newID
                        live.restartAudio()
                    }
                )) {
                    ForEach(live.devices) { dev in
                        Text(lang.t("\(dev.name) (\(dev.outputChannels) kan · \(Int(dev.sampleRate)) Hz)", "\(dev.name) (\(dev.outputChannels) ch · \(Int(dev.sampleRate)) Hz)"))
                            .tag(dev.id)
                    }
                }
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(lang.t("Cue-utgang (Hodetelefoner)", "Cue Output (Headphones)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding<AudioDeviceID>(
                    get: { live.cueDeviceID ?? 0 },
                    set: { newID in
                        live.cueDeviceID = newID == 0 ? nil : newID
                        live.restartAudio()
                    }
                )) {
                    Text(lang.t("Ingen (kun Master)", "None (Master only)")).tag(AudioDeviceID(0))
                    ForEach(live.devices) { dev in
                        Text(lang.t("\(dev.name) (\(dev.outputChannels) kan)", "\(dev.name) (\(dev.outputChannels) ch)"))
                            .tag(dev.id)
                    }
                }
                .labelsHidden()
            }

            if live.isMultiChannelSameDevice, let m = live.masterDevice {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(lang.t("Master-par", "Master pair")).font(.caption).foregroundStyle(.secondary)
                        Picker("", selection: Binding(
                            get: { live.masterPair },
                            set: { pair in live.masterPair = pair; live.restartAudio() }
                        )) {
                            ForEach(m.stereoPairs) { p in Text(lang.t("Kanal \(p.label)", "Ch \(p.label)")).tag(p) }
                        }
                        .labelsHidden()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(lang.t("Cue-par", "Cue pair")).font(.caption).foregroundStyle(.secondary)
                        Picker("", selection: Binding(
                            get: { live.cuePair },
                            set: { pair in live.cuePair = pair; live.restartAudio() }
                        )) {
                            ForEach(m.stereoPairs) { p in Text(lang.t("Kanal \(p.label)", "Ch \(p.label)")).tag(p) }
                        }
                        .labelsHidden()
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(lang.t("Bufferstørrelse", "Buffer Size"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding(
                    get: { live.bufferSize },
                    set: { sz in live.bufferSize = sz; live.restartAudio() }
                )) {
                    Text("128").tag(UInt32(128))
                    Text("256").tag(UInt32(256))
                    Text("512").tag(UInt32(512))
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Divider()

            // Native Apple CoreMIDI Section
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(lang.t("CoreMIDI-kontroller", "CoreMIDI Controller"), systemImage: "pianokeys")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Toggle(lang.t("MIDI-læring", "MIDI Learn"), isOn: Binding(get: { live.midi.isLearnMode }, set: { on in
                        live.midi.isLearnMode = on
                        if on && live.midi.learnTarget == nil {
                            live.midi.learnTarget = .crossfader
                        }
                    }))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                if live.midi.deviceNames.isEmpty {
                    Text(lang.t("Ingen MIDI-enheter tilkoblet (standard CC/Note klar).", "No MIDI devices connected (default CC/Note ready)."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text(lang.t("Tilkoblet: \(live.midi.deviceNames.joined(separator: ", "))", "Connected: \(live.midi.deviceNames.joined(separator: ", "))"))
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                if live.midi.isLearnMode {
                    Picker(lang.t("Mål for læring", "Learn target"), selection: Binding<MidiControlTarget>(
                        get: { live.midi.learnTarget ?? .crossfader },
                        set: { live.midi.learnTarget = $0 }
                    )) {
                        ForEach(MidiControlTarget.allCases) { target in
                            Text(target.localizedName).tag(target)
                        }
                    }
                    .controlSize(.small)
                    Text(lang.t("Vri på en knott eller trykk en knapp på MIDI-kontrolleren.", "Turn a knob or press a button on your MIDI controller."))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if !live.midi.lastEventDescription.isEmpty {
                    Text(lang.t("Siste MIDI: \(live.midi.lastEventDescription)", "Last MIDI: \(live.midi.lastEventDescription)"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if let err = live.audioError {
                Text(err).font(.caption).foregroundStyle(.red)
            } else {
                Text(lang.t("Ekte stereo-ruting aktiv (ingen split-mono).", "True stereo routing active (no split-mono)."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 356)
    }

    // MARK: - Beat-Phase Alignment Bar

    private var phaseAlignmentStrip: some View {
        let offset = live.telemetry.phaseOffsetBeats // -0.5 ... +0.5
        let locked = abs(offset) <= 0.03 && live.telemetry.deckA.hasTrack && live.telemetry.deckB.hasTrack
        return HStack(spacing: 10) {
            Text(lang.t("FASE", "PHASE"))
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)

            GeometryReader { geo in
                let w = geo.size.width
                let cx = w * 0.5
                let norm = max(-0.5, min(0.5, offset))
                let x = cx + CGFloat(norm) * w
                ZStack {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                        .frame(height: 6)
                    // Center lock target tick
                    Rectangle()
                        .fill(locked ? Color.green : Color.primary.opacity(0.35))
                        .frame(width: 2, height: 14)
                        .position(x: cx, y: geo.size.height * 0.5)
                    // Deck B phase indicator pill
                    if live.telemetry.deckA.hasTrack && live.telemetry.deckB.hasTrack {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(locked ? Color.green : Color.orange)
                            .frame(width: 10, height: 10)
                            .position(x: min(w - 5, max(5, x)), y: geo.size.height * 0.5)
                    }
                }
            }
            .frame(width: 220, height: 16)

            Text(locked ? lang.t("LÅST", "LOCKED") : String(format: lang.t("%+.2f slag", "%+.2f bt"), offset))
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(locked ? Color.green : Color.secondary)
                .frame(width: 68, alignment: .leading)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
    }

    // MARK: - Stacked Scrolling RGB Waveforms

    private var waveformSection: some View {
        VStack(spacing: 1) {
            ScrollingRGBWaveformLane(
                label: "DECK A",
                accent: .blue,
                telemetry: live.telemetry.deckA,
                displayClock: live.displayClockA,
                pyramid: live.deckASongID.flatMap { model.rgbWaveforms[$0] },
                grid: live.deckASongID.flatMap { model.song($0)?.analysis?.grid },
                sampleRate: live.deckASongID.flatMap { model.song($0)?.audio.sampleRate } ?? 48000,
                onScrub: { sec in live.engine.seek(seconds: sec, on: .a) }
            )
            ScrollingRGBWaveformLane(
                label: "DECK B",
                accent: .orange,
                telemetry: live.telemetry.deckB,
                displayClock: live.displayClockB,
                pyramid: live.deckBSongID.flatMap { model.rgbWaveforms[$0] },
                grid: live.deckBSongID.flatMap { model.song($0)?.analysis?.grid },
                sampleRate: live.deckBSongID.flatMap { model.song($0)?.audio.sampleRate } ?? 48000,
                onScrub: { sec in live.engine.seek(seconds: sec, on: .b) }
            )
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    // MARK: - 3-Column Native Pro-Audio DJ Console

    private var djConsole: some View {
        HStack(spacing: 12) {
            deckColumn(
                deck: .a,
                accent: .blue,
                telemetry: live.telemetry.deckA,
                tempo: $live.tempoA,
                loopBars: live.loopBarsA,
                platterAngle: live.platterAngleA,
                pitchBend: live.pitchBendA
            )
            .frame(maxWidth: .infinity)

            centerMixer
                .frame(width: 410)

            deckColumn(
                deck: .b,
                accent: .orange,
                telemetry: live.telemetry.deckB,
                tempo: $live.tempoB,
                loopBars: live.loopBarsB,
                platterAngle: live.platterAngleB,
                pitchBend: live.pitchBendB
            )
            .frame(maxWidth: .infinity)
        }
        .padding(12)
    }

    private func deckColumn(
        deck: DeckID,
        accent: Color,
        telemetry: DeckTelemetry,
        tempo: Binding<Double>,
        loopBars: Int,
        platterAngle: Double,
        pitchBend: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            // Header
            HStack(spacing: 8) {
                Text(deck.label.uppercased())
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(accent.opacity(0.18)))
                    .foregroundStyle(accent)
                Text(telemetry.hasTrack ? telemetry.title : lang.t("Ingen låt lastet", "No track loaded"))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(telemetry.hasTrack ? .primary : .secondary)
                Spacer()
                if telemetry.hasTrack {
                    Text(lang.t("Takt \(telemetry.currentBar) · \(telemetry.currentBeatInBar)/4", "Bar \(telemetry.currentBar) · \(telemetry.currentBeatInBar)/4"))
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .trailing, spacing: 0) {
                    Text(String(format: "%.2f BPM", telemetry.effectiveBPM))
                        .font(.callout.weight(.bold).monospacedDigit())
                    Text(String(format: "%+.1f%%", (telemetry.tempoRatio - 1.0) * 100.0))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            // Jog-Platter + Transport + Pitch-Bend row (mirrored on Deck A so both platters sit toward the center mixer)
            let platter = NativeJogPlatter(
                angle: platterAngle,
                accent: accent,
                isPlaying: telemetry.isPlaying,
                hasTrack: telemetry.hasTrack,
                onScrubDelta: { deltaSec in
                    let next = max(0, min(telemetry.durationSeconds, telemetry.playheadSeconds + deltaSec))
                    live.engine.seek(seconds: next, on: deck)
                }
            )
            .frame(width: 78, height: 78)

            HStack(spacing: 12) {
                if deck == .b {
                    platter
                }

                VStack(alignment: .leading, spacing: 6) {
                    // Elapsed / Remaining
                    HStack {
                        Text(formatTime(telemetry.playheadSeconds))
                            .font(.caption.monospacedDigit())
                        Spacer()
                        Text("-\(formatTime(max(0, telemetry.durationSeconds - telemetry.playheadSeconds)))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    // Play, Cue, Sync
                    HStack(spacing: 6) {
                        Button {
                            live.togglePlay(deck)
                        } label: {
                            Label(telemetry.isPlaying ? lang.t("Pause", "Pause") : lang.t("Spill", "Play"), systemImage: telemetry.isPlaying ? "pause.fill" : "play.fill")
                                .font(.caption.weight(.bold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 7).fill(telemetry.isPlaying ? Color.green : accent))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .disabled(!telemetry.hasTrack)

                        Button {
                            live.handleCueButton(deck)
                        } label: {
                            Text("CUE")
                                .font(.caption.weight(.bold))
                                .frame(width: 48)
                                .padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.opacity(0.85)))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .disabled(!telemetry.hasTrack)

                        Button {
                            live.sync(deck)
                        } label: {
                            Text(lang.t("SYNK", "SYNC"))
                                .font(.caption.weight(.bold))
                                .frame(width: 50)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 7)
                                        .fill(telemetry.syncLocked ? Color.cyan : Color.primary.opacity(0.09))
                                )
                                .foregroundStyle(telemetry.syncLocked ? Color.black : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!telemetry.hasTrack)
                    }

                    // Momentary Pitch-Bend (- / +)
                    HStack(spacing: 6) {
                        Text("Bend")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        MomentaryBendButton(label: "−", active: pitchBend < -0.001, accent: accent, disabled: !telemetry.hasTrack) { pressed in
                            live.setPitchBend(deck, amount: pressed ? -0.03 : 0.0)
                        }
                        MomentaryBendButton(label: "+", active: pitchBend > 0.001, accent: accent, disabled: !telemetry.hasTrack) { pressed in
                            live.setPitchBend(deck, amount: pressed ? 0.03 : 0.0)
                        }
                        Spacer()
                    }
                }

                if deck == .a {
                    platter
                }
            }

            // 4 Color-Coded Hot Cue Pads
            VStack(alignment: .leading, spacing: 4) {
                Text(lang.t("Hot Cues (Alt+klikk eller høyreklikk for å slette)", "Hot Cues (Option+click or right-click to clear)"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    let padColors: [Color] = [.blue, .green, .orange, .purple]
                    ForEach(0..<4, id: \.self) { slot in
                        let isSet = telemetry.hotCues[slot] != nil
                        let col = padColors[slot]
                        Button {
                            let clear = NSEvent.modifierFlags.contains(.option)
                            live.handleHotCue(slot: slot, deck: deck, model: model, clear: clear)
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(isSet ? Color.white : col.opacity(0.85))
                                    .frame(width: 5, height: 5)
                                Text("\(slot + 1)")
                                    .font(.caption.weight(.bold).monospacedDigit())
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(isSet ? col : col.opacity(0.14))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(col.opacity(isSet ? 0.9 : 0.35), lineWidth: 1)
                            )
                            .foregroundStyle(isSet ? .white : col)
                        }
                        .buttonStyle(.plain)
                        .disabled(!telemetry.hasTrack)
                        .contextMenu {
                            if isSet {
                                Button(lang.t("Slett Hot Cue \(slot + 1)", "Clear Hot Cue \(slot + 1)"), role: .destructive) {
                                    live.handleHotCue(slot: slot, deck: deck, model: model, clear: true)
                                }
                            }
                        }
                    }
                }
            }

            // CoreML 4-Stem real-time mute / solo controls (on-demand)
            deckStemsRow(deck: deck, telemetry: telemetry, accent: accent)

            // Beat-jump & Live Loop
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(lang.t("Takt-hopp", "Bar Jump")).font(.system(size: 10)).foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        ForEach([-4, -1, 1, 4], id: \.self) { bars in
                            Button(bars > 0 ? "+\(bars)" : "\(bars)") {
                                live.beatJump(deck, bars: bars)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(!telemetry.hasTrack)
                        }
                    }
                }

                Spacer(minLength: 4)

                VStack(alignment: .leading, spacing: 3) {
                    Text(lang.t("Sløyfe", "Loop")).font(.system(size: 10)).foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        ForEach([1, 2, 4, 8], id: \.self) { b in
                            Button(lang.t("\(b)t", "\(b)b")) {
                                live.setLoopBars(deck, bars: b)
                            }
                            .buttonStyle(.bordered)
                            .tint(loopBars == b ? accent : nil)
                            .controlSize(.mini)
                            .disabled(!telemetry.hasTrack)
                        }
                        Button {
                            live.toggleLoop(deck)
                        } label: {
                            Image(systemName: "repeat")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 5).fill(telemetry.loopEnabled ? accent : Color.primary.opacity(0.09)))
                                .foregroundStyle(telemetry.loopEnabled ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!telemetry.hasTrack)
                    }
                }
            }

            // Tempo / Pitch Slider
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Tempo / Pitch (±12%)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("0%") { tempo.wrappedValue = 1.0 }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(!telemetry.hasTrack)
                }
                Slider(value: tempo, in: 0.88...1.12)
                    .controlSize(.small)
                    .disabled(!telemetry.hasTrack)
            }

            Spacer(minLength: 0)
        }
        .padding(11)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    // MARK: - Center Mixer

    private var centerMixer: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                // Deck A EQ + Kill + Filter
                VStack(spacing: 5) {
                    Text("DECK A").font(.caption2.weight(.bold)).foregroundStyle(.blue)
                    eqRow(title: lang.t("Høy", "High"), value: $live.eqHighA, killed: $live.killHighA, accent: .cyan)
                    eqRow(title: lang.t("Midt", "Mid"), value: $live.eqMidA, killed: $live.killMidA, accent: .cyan)
                    eqRow(title: lang.t("Lav", "Low"), value: $live.eqLowA, killed: $live.killLowA, accent: .cyan)
                    MixerRotaryKnob(title: "Filter", value: $live.filterA, range: -1...1, defaultValue: 0, format: "%+.2f", accent: .blue, diameter: 34)
                }

                // Channel Faders + Segmented Peak-Hold VU + Cue + Master/Cue Knobs
                VStack(spacing: 8) {
                    HStack(spacing: 14) {
                        VStack(spacing: 4) {
                            VerticalChannelFader(
                                value: $live.faderA,
                                peakL: live.telemetry.deckA.peakL,
                                peakR: live.telemetry.deckA.peakR,
                                holdL: live.telemetry.deckA.peakHoldL,
                                holdR: live.telemetry.deckA.peakHoldR,
                                clipped: live.telemetry.deckA.clipped,
                                accent: .blue,
                                onResetClip: { live.engine.resetClip(on: .a) }
                            )
                            .frame(width: 54, height: 122)

                            Button { live.cueA.toggle() } label: {
                                Text("Cue A")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(live.cueA ? Color.orange : Color.primary.opacity(0.09)))
                                    .foregroundStyle(live.cueA ? .white : .primary)
                            }
                            .buttonStyle(.plain)
                        }

                        VStack(spacing: 4) {
                            VerticalChannelFader(
                                value: $live.faderB,
                                peakL: live.telemetry.deckB.peakL,
                                peakR: live.telemetry.deckB.peakR,
                                holdL: live.telemetry.deckB.peakHoldL,
                                holdR: live.telemetry.deckB.peakHoldR,
                                clipped: live.telemetry.deckB.clipped,
                                accent: .orange,
                                onResetClip: { live.engine.resetClip(on: .b) }
                            )
                            .frame(width: 54, height: 122)

                            Button { live.cueB.toggle() } label: {
                                Text("Cue B")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(live.cueB ? Color.orange : Color.primary.opacity(0.09)))
                                    .foregroundStyle(live.cueB ? .white : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    HStack(spacing: 6) {
                        MixerRotaryKnob(title: lang.t("Cue/Miks", "Cue/Mix"), value: $live.cueMasterMix, range: 0...1, defaultValue: 0, format: "%.0f%%", accent: .orange, diameter: 28, valueOverrideText: "\(Int(live.cueMasterMix * 100))%")
                        MixerRotaryKnob(title: lang.t("Hodetlf", "Phones"), value: $live.cueVolume, range: 0...1, defaultValue: 0.8, format: "%.0f%%", accent: .orange, diameter: 28, valueOverrideText: "\(Int(live.cueVolume * 100))%")
                        MixerRotaryKnob(title: "Master", value: $live.masterVolume, range: 0...1, defaultValue: 0.85, format: "%.0f%%", accent: .green, diameter: 28, valueOverrideText: "\(Int(live.masterVolume * 100))%")
                    }
                }

                // Deck B EQ + Kill + Filter
                VStack(spacing: 5) {
                    Text("DECK B").font(.caption2.weight(.bold)).foregroundStyle(.orange)
                    eqRow(title: lang.t("Høy", "High"), value: $live.eqHighB, killed: $live.killHighB, accent: .orange)
                    eqRow(title: lang.t("Midt", "Mid"), value: $live.eqMidB, killed: $live.killMidB, accent: .orange)
                    eqRow(title: lang.t("Lav", "Low"), value: $live.eqLowB, killed: $live.killLowB, accent: .orange)
                    MixerRotaryKnob(title: "Filter", value: $live.filterB, range: -1...1, defaultValue: 0, format: "%+.2f", accent: .indigo, diameter: 34)
                }
            }

            // Crossfader
            VStack(spacing: 2) {
                HStack {
                    Text("A").font(.caption2.weight(.bold)).foregroundStyle(.blue)
                    Spacer()
                    Text("CROSSFADER").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Text("B").font(.caption2.weight(.bold)).foregroundStyle(.orange)
                }
                Slider(value: $live.crossfader, in: -1.0...1.0)
                    .controlSize(.small)
            }
            .padding(.horizontal, 8)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private func deckStemsRow(deck: DeckID, telemetry: DeckTelemetry, accent: Color) -> some View {
        let isBusy = deck == .a ? live.stemBusyA : live.stemBusyB
        let progress = deck == .a ? live.stemProgressA : live.stemProgressB
        let errorMsg = deck == .a ? live.stemErrorA : live.stemErrorB

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Label("Stems", systemImage: "slider.horizontal.3")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                if telemetry.hasStems {
                    Label(lang.t("Stems klar", "Stems ready"), systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.green)
                    Spacer()
                    Text(lang.t("Alt+klikk = Solo", "Option+click = Solo"))
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                } else if isBusy {
                    ProgressView(value: progress, total: 1.0)
                        .controlSize(.mini)
                        .frame(maxWidth: 110)
                    Text("\(Int((progress * 100).rounded())) %")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    Spacer()
                    Button {
                        live.separateStems(on: deck)
                    } label: {
                        Label(lang.t("Del stems", "Split stems"), systemImage: "waveform.path.ecg")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!telemetry.hasTrack)
                    .help(lang.t("Deler låten lokalt i Trommer, Bass, Vokal og Annet med CoreML (lagres i cache).", "Splits the track locally into Drums, Bass, Vocals, and Other with CoreML (cached)."))
                }
            }

            if let errorMsg {
                Text(errorMsg)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }

            if telemetry.hasStems {
                HStack(spacing: 6) {
                    ForEach(StemKind.displayOrder, id: \.self) { kind in
                        let active = telemetry.stemMask[kind]
                        let tint = stemColor(for: kind)
                        Button {
                            let isSolo = NSEvent.modifierFlags.contains(.option)
                            live.toggleStem(kind, on: deck, solo: isSolo)
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(active ? Color.white : tint.opacity(0.45))
                                    .frame(width: 5, height: 5)
                                Text(kind.label(english: lang.isEnglish))
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(active ? tint : Color.primary.opacity(0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(tint.opacity(active ? 0.9 : 0.25), lineWidth: 1)
                            )
                            .foregroundStyle(active ? Color.white : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(lang.t("Klikk for å dempe/aktivere \(kind.norwegianLabel.lowercased()). Alt+klikk for Solo.", "Click to mute/unmute \(kind.englishLabel.lowercased()). Option+click for Solo."))
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func stemColor(for kind: StemKind) -> Color {
        switch kind {
        case .drums:  return .orange
        case .bass:   return .blue
        case .vocals: return .pink
        case .other:  return .purple
        }
    }

    private func eqRow(title: String, value: Binding<Double>, killed: Binding<Bool>, accent: Color) -> some View {
        HStack(spacing: 4) {
            MixerRotaryKnob(title: title, value: value, range: -24...6, defaultValue: 0, format: "%+.0f dB", accent: accent, diameter: 32)
            Button {
                killed.wrappedValue.toggle()
            } label: {
                Text("K")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 18, height: 18)
                    .background(
                        Capsule().fill(killed.wrappedValue ? Color.red : Color.primary.opacity(0.09))
                    )
                    .foregroundStyle(killed.wrappedValue ? .white : .secondary)
            }
            .buttonStyle(.plain)
            .help(lang.t("Drep \(title)-båndet uten å flytte knotten", "Kill \(title) band without moving the knob"))
        }
    }

    // MARK: - Bottom Playlist Strip with BPM % Compatibility Badges

    private var bottomPlaylistStrip: some View {
        let refBPM = live.activeDeckReferenceBPM
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(lang.t("SPILLELISTE (\(model.songs.count) låter)", "PLAYLIST (\(model.songs.count) tracks)"))
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                if let refBPM {
                    Text(lang.t(String(format: "· Referanse: %.1f BPM", refBPM), String(format: "· Reference: %.1f BPM", refBPM)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(lang.t("Klikk → A eller → B for å laste direkte i deck", "Click → A or → B to load directly into a deck"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial)

            Divider()

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.songs) { song in
                        HStack(spacing: 10) {
                            Text(song.url.deletingPathExtension().lastPathComponent)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            if let bpm = song.analysis?.grid.bpm {
                                if let refBPM, let badge = bpmCompatibility(trackBPM: bpm, refBPM: refBPM) {
                                    Text(badge.text)
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(badge.color.opacity(0.16)))
                                        .foregroundStyle(badge.color)
                                }
                                Text(String(format: "%.1f BPM", bpm))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 64, alignment: .trailing)
                            }
                            Button("→ A") {
                                live.load(song: song, to: .a, savedHotCues: model.hotCues(for: song.url.path))
                            }
                            .buttonStyle(.bordered)
                            .tint(.blue)
                            .controlSize(.mini)

                            Button("→ B") {
                                live.load(song: song, to: .b, savedHotCues: model.hotCues(for: song.url.path))
                            }
                            .buttonStyle(.bordered)
                            .tint(.orange)
                            .controlSize(.mini)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(
                            (live.deckASongID == song.id || live.deckBSongID == song.id)
                                ? Color.accentColor.opacity(0.08)
                                : Color.clear
                        )
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func bpmCompatibility(trackBPM: Double, refBPM: Double) -> (text: String, color: Color)? {
        guard trackBPM > 1, refBPM > 1 else { return nil }
        // Check 1x, 0.5x, and 2x for half/double-time compatibility
        let candidates: [(ratio: Double, suffix: String)] = [
            (trackBPM / refBPM, ""),
            ((trackBPM * 2.0) / refBPM, " (2×)"),
            ((trackBPM * 0.5) / refBPM, " (½×)"),
        ]
        var bestPct = (candidates[0].ratio - 1.0) * 100.0
        var bestSuffix = ""
        for c in candidates {
            let pct = (c.ratio - 1.0) * 100.0
            if abs(pct) < abs(bestPct) {
                bestPct = pct
                bestSuffix = c.suffix
            }
        }
        let absPct = abs(bestPct)
        let color: Color = absPct <= 3.0 ? .green : (absPct <= 6.0 ? .orange : .secondary)
        let formatted = String(format: "%+.1f%%%@", bestPct, bestSuffix).replacingOccurrences(of: ".", with: ",")
        return (formatted, color)
    }

    private func formatTime(_ sec: Double) -> String {
        let s = max(0, Int(sec.rounded(.down)))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

// MARK: - Native Spinning Jog-Platter

@MainActor
private struct NativeJogPlatter: View {
    @ObservedObject private var lang = LanguageStore.shared
    var angle: Double
    var accent: Color
    var isPlaying: Bool
    var hasTrack: Bool
    var onScrubDelta: (Double) -> Void

    @StateObject private var dragState = JogDragState()

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [Color.primary.opacity(0.14), Color.primary.opacity(0.05)],
                        center: .center,
                        startRadius: 6,
                        endRadius: 38
                    )
                )
            Circle()
                .stroke(isPlaying ? accent : Color.primary.opacity(0.16), lineWidth: 2.5)
            Circle()
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                .padding(10)
            // Radial position indicator
            Capsule()
                .fill(hasTrack ? accent : Color.secondary.opacity(0.4))
                .frame(width: 3, height: 24)
                .offset(y: -16)
                .rotationEffect(.degrees(angle))
            Circle()
                .fill(.regularMaterial)
                .frame(width: 18, height: 18)
                .overlay(Circle().stroke(Color.primary.opacity(0.18), lineWidth: 1))
        }
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    guard hasTrack else { return }
                    let dx = value.translation.width - dragState.lastX
                    dragState.lastX = value.translation.width
                    onScrubDelta(Double(dx) * 0.03)
                }
                .onEnded { _ in
                    dragState.lastX = 0
                }
        )
        .help(L("Dra sidelengs på tallerkenen for å skrubbe", "Drag horizontally on the platter to scrub"))
    }
}

private final class JogDragState: ObservableObject {
    var lastX: CGFloat = 0
}

// MARK: - Momentary Pitch-Bend Button

@MainActor
private struct MomentaryBendButton: View {
    @ObservedObject private var lang = LanguageStore.shared
    var label: String
    var active: Bool
    var accent: Color
    var disabled: Bool
    var onPressChange: (Bool) -> Void

    var body: some View {
        Text(label)
            .font(.caption.weight(.bold))
            .frame(width: 30, height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(active ? accent : Color.primary.opacity(0.08))
            )
            .foregroundStyle(active ? .white : .primary)
            .opacity(disabled ? 0.45 : 1.0)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !disabled, !active else { return }
                        onPressChange(true)
                    }
                    .onEnded { _ in
                        if active || !disabled {
                            onPressChange(false)
                        }
                    }
            )
            .help(L("Hold inne for midlertidig ±3% tempo-dytt", "Hold for momentary ±3% pitch bend"))
    }
}

// MARK: - Scrolling RGB Waveform Lane (Tiled CGImage Cache + Render-Timestamp PLL + Metal Canvas)

@MainActor
final class SmoothPlayheadClock {
    var displaySec: Double = 0
    private var lastFrameTime: Double = 0
    private var lastTrackID: UUID? = nil
    private var initialized: Bool = false

    func advance(now: Double, telemetry: DeckTelemetry) -> Double {
        let effectiveRate = max(0.0, telemetry.tempoRatio * (1.0 + telemetry.pitchBend))
        let hasLoop = telemetry.loopEnabled && telemetry.loopEndSeconds > telemetry.loopStartSeconds
        let loopLen = hasLoop ? (telemetry.loopEndSeconds - telemetry.loopStartSeconds) : 0.0

        let audioSec: Double
        if telemetry.isPlaying {
            let age = telemetry.renderTimestamp > 0 ? max(0.0, min(0.08, now - telemetry.renderTimestamp)) : 0.0
            var target = telemetry.playheadSeconds + age * effectiveRate
            if hasLoop && target >= telemetry.loopEndSeconds {
                target = telemetry.loopStartSeconds + (target - telemetry.loopStartSeconds).truncatingRemainder(dividingBy: loopLen)
            }
            audioSec = target
        } else {
            audioSec = telemetry.playheadSeconds
        }

        if !initialized || !telemetry.isPlaying || lastTrackID != telemetry.trackID || abs(audioSec - displaySec) > 0.08 {
            displaySec = audioSec
            lastFrameTime = now
            lastTrackID = telemetry.trackID
            initialized = true
            return displaySec
        }

        let dt = max(0.0, min(0.05, now - lastFrameTime))
        lastFrameTime = now
        let pull = (audioSec - displaySec) * min(1.0, dt * 8.0)
        let step = dt * effectiveRate + pull
        displaySec += max(0.0, step)
        if hasLoop && displaySec >= telemetry.loopEndSeconds {
            displaySec = telemetry.loopStartSeconds + (displaySec - telemetry.loopStartSeconds).truncatingRemainder(dividingBy: loopLen)
        }
        return displaySec
    }
}

private struct WaveformTile {
    let index: Int
    let startSec: Double
    let widthPt: CGFloat
    let image: CGImage
    let scale: CGFloat
}

private struct WaveformTileCacheKey: Hashable {
    let trackID: UUID
    let pxPerSecBucket: Int
    let heightPt: Int
}

@MainActor
private final class WaveformTileCache {
    static let shared = WaveformTileCache()
    static let tileLogicalWidth: CGFloat = 1024.0
    static let tileScale: CGFloat = 2.0
    private let maxCachedKeys = 4

    private var store: [WaveformTileCacheKey: [Int: WaveformTile]] = [:]
    private var lru: [WaveformTileCacheKey] = []

    func tile(
        trackID: UUID,
        index: Int,
        pyramid: RGBWaveformPyramid,
        pxPerSec: Double,
        heightPt: CGFloat,
        visibleWindowSeconds: Double
    ) -> WaveformTile? {
        guard pxPerSec > 1.0, heightPt >= 4.0, pyramid.sampleRate > 0 else { return nil }
        let bucketPx = Int((pxPerSec * 2.0).rounded())
        let hInt = Int(heightPt.rounded())
        let key = WaveformTileCacheKey(trackID: trackID, pxPerSecBucket: bucketPx, heightPt: hInt)

        if let existing = store[key]?[index] {
            touch(key)
            return existing
        }

        guard let rendered = renderTile(
            index: index,
            pyramid: pyramid,
            pxPerSec: Double(bucketPx) * 0.5,
            heightPt: CGFloat(hInt),
            visibleWindowSeconds: visibleWindowSeconds
        ) else {
            return nil
        }

        var map = store[key] ?? [:]
        map[index] = rendered
        store[key] = map
        touch(key)
        evictIfNeeded()
        return rendered
    }

    private func touch(_ key: WaveformTileCacheKey) {
        if let idx = lru.firstIndex(of: key) {
            lru.remove(at: idx)
        }
        lru.append(key)
    }

    private func evictIfNeeded() {
        while lru.count > maxCachedKeys {
            let oldest = lru.removeFirst()
            store.removeValue(forKey: oldest)
        }
    }

    private func renderTile(
        index: Int,
        pyramid: RGBWaveformPyramid,
        pxPerSec: Double,
        heightPt: CGFloat,
        visibleWindowSeconds: Double
    ) -> WaveformTile? {
        let sr = pyramid.sampleRate
        let spanFrames = Int(visibleWindowSeconds * sr)
        let windowWidthPt = visibleWindowSeconds * pxPerSec
        guard let level = pyramid.level(pixels: max(1, Int(windowWidthPt / 1.8)), spanFrames: spanFrames),
              level.count > 0 else {
            return nil
        }

        let scale = Self.tileScale
        let widthPt = Self.tileLogicalWidth
        let pixelW = max(1, Int((widthPt * scale).rounded()))
        let pixelH = max(1, Int((heightPt * scale).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.scaleBy(x: scale, y: scale)
        ctx.setShouldAntialias(true)

        let tileDurationSec = Double(widthPt) / pxPerSec
        let tileStartSec = Double(index) * tileDurationSec
        let tileEndSec = tileStartSec + tileDurationSec
        let bucket = Double(level.bucket)
        let binSec = bucket / sr
        let binW = max(1.0, binSec * pxPerSec) + 0.4
        let midY = heightPt * 0.5

        let startBin = max(0, Int(floor((max(0.0, tileStartSec) * sr) / bucket)) - 1)
        let endBin = min(level.count - 1, Int(ceil((max(0.0, tileEndSec) * sr) / bucket)) + 1)

        if startBin <= endBin {
            for bin in startBin...endBin {
                let x = (Double(bin) * binSec - tileStartSec) * pxPerSec
                let lo = Double(level.low[bin]) / 255.0
                let mi = Double(level.mid[bin]) / 255.0
                let hi = Double(level.high[bin]) / 255.0
                let amp = min(1.0, max(lo, max(mi, hi)) * 1.15)
                let barH = max(2.0, CGFloat(amp) * (heightPt * 0.84))
                let r = min(1.0, lo * 1.15 + mi * 0.25)
                let g = min(1.0, mi * 1.05 + hi * 0.45)
                let b = min(1.0, hi * 1.25 + lo * 0.15)
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
                ctx.fill(CGRect(x: x, y: midY - barH * 0.5, width: binW, height: barH))
            }
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        return WaveformTile(index: index, startSec: tileStartSec, widthPt: widthPt, image: cgImage, scale: scale)
    }
}

@MainActor
private struct ScrollingRGBWaveformLane: View {
    var label: String
    var accent: Color
    var telemetry: DeckTelemetry
    var displayClock: SmoothPlayheadClock
    var pyramid: RGBWaveformPyramid?
    var grid: BeatGrid?
    var sampleRate: Double
    var onScrub: (Double) -> Void

    private let visibleWindowSeconds: Double = 16.0

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                TimelineView(.animation(paused: !telemetry.isPlaying)) { timeline in
                    Canvas(opaque: true) { ctx, size in
                        let w = size.width
                        let h = size.height
                        let centerX = (w * 0.5).rounded()
                        let pxPerSec = w / visibleWindowSeconds
                        let playSec = displayClock.advance(now: ProcessInfo.processInfo.systemUptime, telemetry: telemetry)
                        let startSec = playSec - visibleWindowSeconds * 0.5
                        let endSec = playSec + visibleWindowSeconds * 0.5

                        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.08, green: 0.09, blue: 0.11)))

                        // Active loop highlight
                        if telemetry.loopEnabled && telemetry.loopEndSeconds > telemetry.loopStartSeconds {
                            let lx0 = centerX + (telemetry.loopStartSeconds - playSec) * pxPerSec
                            let lx1 = centerX + (telemetry.loopEndSeconds - playSec) * pxPerSec
                            let rect = CGRect(x: max(0, lx0), y: 0, width: max(0, min(w, lx1) - max(0, lx0)), height: h)
                            ctx.fill(Path(rect), with: .color(accent.opacity(0.18)))
                        }

                        // Beat & bar markers
                        if let grid, grid.period > 0.05 {
                            let b0 = Int(floor((startSec - grid.c0) / grid.period))
                            let b1 = Int(ceil((endSec - grid.c0) / grid.period))
                            for b in b0...b1 {
                                let bt = grid.time(b)
                                let x = (centerX + (bt - playSec) * pxPerSec).rounded() + 0.5
                                if x < 0 || x > w { continue }
                                let isDownbeat = ((b - grid.downbeatMod4) % 4 + 4) % 4 == 0
                                var p = Path()
                                p.move(to: CGPoint(x: x, y: 0))
                                p.addLine(to: CGPoint(x: x, y: h))
                                ctx.stroke(p, with: .color(Color.white.opacity(isDownbeat ? 0.28 : 0.09)), lineWidth: isDownbeat ? 1.5 : 1.0)
                            }
                        }

                        // Cached Retina CGImage waveform tiles (only 1-2 draws per frame)
                        if let pyramid, let trackID = telemetry.trackID, pyramid.sampleRate > 0, pxPerSec > 1.0, h >= 4.0 {
                            let bucketPxPerSec = Double(Int((pxPerSec * 2.0).rounded())) * 0.5
                            let tileDurationSec = Double(WaveformTileCache.tileLogicalWidth) / bucketPxPerSec
                            let trackDuration = Double(pyramid.frameCount) / pyramid.sampleRate
                            let firstTile = max(0, Int(floor(max(0.0, startSec) / tileDurationSec)))
                            let lastTile = max(firstTile, Int(floor(max(0.0, endSec) / tileDurationSec)))
                            for idx in firstTile...lastTile {
                                if Double(idx) * tileDurationSec > trackDuration + 1.0 { break }
                                if let tile = WaveformTileCache.shared.tile(
                                    trackID: trackID,
                                    index: idx,
                                    pyramid: pyramid,
                                    pxPerSec: pxPerSec,
                                    heightPt: h,
                                    visibleWindowSeconds: visibleWindowSeconds
                                ) {
                                    let tx = centerX + (tile.startSec - playSec) * pxPerSec
                                    let tileW = (tileDurationSec) * pxPerSec
                                    let tileRect = CGRect(x: tx, y: 0, width: tileW, height: h)
                                    ctx.draw(Image(decorative: tile.image, scale: tile.scale), in: tileRect)
                                }
                            }
                        }

                        // Hot Cue markers
                        let cueColors: [Color] = [.blue, .green, .orange, .purple]
                        for (slot, frame) in telemetry.hotCues where (0..<4).contains(slot) {
                            let sec = Double(frame) / max(sampleRate, 1.0)
                            let x = (centerX + (sec - playSec) * pxPerSec).rounded() + 0.5
                            if x < 0 || x > w { continue }
                            var p = Path()
                            p.move(to: CGPoint(x: x, y: 0))
                            p.addLine(to: CGPoint(x: x, y: h))
                            ctx.stroke(p, with: .color(cueColors[slot]), lineWidth: 1.5)
                        }

                        // Center fixed playhead
                        var ph = Path()
                        ph.move(to: CGPoint(x: centerX, y: 0))
                        ph.addLine(to: CGPoint(x: centerX, y: h))
                        ctx.stroke(ph, with: .color(Color.white), lineWidth: 2.0)
                        _ = timeline.date
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard telemetry.hasTrack, geo.size.width > 0 else { return }
                            let dx = value.location.x - geo.size.width * 0.5
                            let pxPerSec = geo.size.width / visibleWindowSeconds
                            let target = max(0, min(telemetry.durationSeconds, telemetry.playheadSeconds + dx / pxPerSec))
                            onScrub(target)
                        }
                )

                Text("\(label)  \(telemetry.title)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(accent.opacity(0.65)))
                    .padding(6)
            }
        }
    }
}

// MARK: - Vertical Channel Fader + 18-Segment Peak-Hold VU + CLIP LED

@MainActor
private struct VerticalChannelFader: View {
    @ObservedObject private var lang = LanguageStore.shared
    @Binding var value: Double
    var peakL: Float
    var peakR: Float
    var holdL: Float
    var holdR: Float
    var clipped: Bool
    var accent: Color
    var onResetClip: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            GeometryReader { geo in
                let h = max(1, geo.size.height)
                let thumbY = h * (1.0 - min(1.0, max(0.0, value)))
                ZStack(alignment: .top) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: 6)
                        .frame(maxHeight: .infinity)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(accent.opacity(0.75))
                        .frame(width: 6, height: max(0, h - thumbY))
                        .offset(y: thumbY)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color(nsColor: .controlColor))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.primary.opacity(0.35), lineWidth: 1))
                        .shadow(radius: 1)
                        .frame(width: 22, height: 10)
                        .offset(y: min(max(0, thumbY - 5), h - 10))
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            let norm = 1.0 - (g.location.y / h)
                            value = min(1.0, max(0.0, norm))
                        }
                )
            }
            .frame(width: 24)

            VStack(spacing: 3) {
                Button(action: onResetClip) {
                    Text("CLIP")
                        .font(.system(size: 7, weight: .bold))
                        .frame(width: 22, height: 10)
                        .background(RoundedRectangle(cornerRadius: 2).fill(clipped ? Color.red : Color.primary.opacity(0.08)))
                        .foregroundStyle(clipped ? .white : .secondary)
                }
                .buttonStyle(.plain)
                .help(L("Klikk for å nullstille clip-indikator", "Click to reset clip indicator"))

                HStack(spacing: 2) {
                    SegmentedVerticalVUBar(level: peakL, hold: holdL, segments: 18)
                    SegmentedVerticalVUBar(level: peakR, hold: holdR, segments: 18)
                }
                .frame(width: 16)
            }
        }
    }
}

@MainActor
private struct SegmentedVerticalVUBar: View {
    var level: Float
    var hold: Float
    var segments: Int

    var body: some View {
        VStack(spacing: 1.5) {
            ForEach((0..<segments).reversed(), id: \.self) { idx in
                let threshold = Float(idx + 1) / Float(segments)
                let lit = level >= threshold * 0.96
                let clampedHold = min(hold, 1.0)
                let isHold = clampedHold >= threshold * 0.96 && (idx == segments - 1 || clampedHold < (Float(idx + 2) / Float(segments)) * 0.96)
                let segColor: Color = idx >= segments - 2 ? .red : (idx >= segments - 6 ? .yellow : .green)
                RoundedRectangle(cornerRadius: 1)
                    .fill((lit || isHold) ? segColor : Color.primary.opacity(0.09))
            }
        }
    }
}

@MainActor
private struct SegmentedHorizontalVUMeter: View {
    @ObservedObject private var lang = LanguageStore.shared
    var levelL: Float
    var levelR: Float
    var holdL: Float
    var holdR: Float
    var clipped: Bool
    var onResetClip: () -> Void
    private let segments = 18

    var body: some View {
        HStack(spacing: 4) {
            VStack(spacing: 2) {
                row(level: levelL, hold: holdL)
                row(level: levelR, hold: holdR)
            }
            Button(action: onResetClip) {
                Text("CLIP")
                    .font(.system(size: 8, weight: .bold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 3).fill(clipped ? Color.red : Color.primary.opacity(0.08)))
                    .foregroundStyle(clipped ? .white : .secondary)
            }
            .buttonStyle(.plain)
            .help(L("Klikk for å nullstille Master clip-indikator", "Click to reset Master clip indicator"))
        }
    }

    private func row(level: Float, hold: Float) -> some View {
        HStack(spacing: 1.5) {
            ForEach(0..<segments, id: \.self) { idx in
                let threshold = Float(idx + 1) / Float(segments)
                let lit = level >= threshold * 0.96
                let clampedHold = min(hold, 1.0)
                let isHold = clampedHold >= threshold * 0.96 && (idx == segments - 1 || clampedHold < (Float(idx + 2) / Float(segments)) * 0.96)
                let segColor: Color = idx >= segments - 2 ? .red : (idx >= segments - 6 ? .yellow : .green)
                RoundedRectangle(cornerRadius: 1)
                    .fill((lit || isHold) ? segColor : Color.primary.opacity(0.09))
            }
        }
    }
}
#endif
