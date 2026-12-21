#if os(macOS)
import AppKit
import Combine
import SwiftUI
import BeatmatchEngine

@MainActor
final class FullSetPlayerWindowController: NSObject, NSWindowDelegate {
    static let shared = FullSetPlayerWindowController()

    let player = FullSetPlayer()

    private var window: NSWindow?
    private var langCancellable: AnyCancellable?
    private var songsCancellable: AnyCancellable?

    func open(model: PlaylistModel) {
        player.sync(from: model, startAtSelected: window == nil)

        if let existing = window {
            existing.title = L("Set-avspiller", "Set Player")
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = FullSetPlayerView(player: player, model: model)
            .frame(minWidth: 780, minHeight: 540)

        let hosting = NSHostingView(rootView: rootView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 650),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("Set-avspiller", "Set Player")
        win.minSize = NSSize(width: 780, height: 540)
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(red: 0.08, green: 0.085, blue: 0.095, alpha: 1.0)
        win.contentView = hosting
        win.isReleasedWhenClosed = false
        win.delegate = self
        if !win.setFrameUsingName("PhadioFullSetPlayerWindow") {
            win.center()
        }
        win.setFrameAutosaveName("PhadioFullSetPlayerWindow")
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = win

        player.setWindowOpen(true)

        langCancellable = LanguageStore.shared.$language
            .receive(on: DispatchQueue.main)
            .sink { [weak win] lang in
                win?.title = lang == .en ? "Set Player" : "Set-avspiller"
            }

        songsCancellable = model.$songs
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak model] _ in
                guard let self, let model, self.window != nil else { return }
                if !self.player.isPlaying {
                    self.player.sync(from: model, startAtSelected: false)
                }
            }
    }

    func stopIfPlaying() {
        if player.isPlaying {
            player.stop()
        }
    }

    func windowWillClose(_ notification: Notification) {
        player.setWindowOpen(false)
        langCancellable?.cancel()
        langCancellable = nil
        songsCancellable?.cancel()
        songsCancellable = nil
        window = nil
    }
}

// MARK: - Main Window View

@MainActor
private struct FullSetPlayerView: View {
    @ObservedObject var player: FullSetPlayer
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared

    private let bgColor = Color(red: 0.075, green: 0.08, blue: 0.09)
    private let cardBg = Color(red: 0.11, green: 0.115, blue: 0.13)
    private let cardBorder = Color.white.opacity(0.08)

    var body: some View {
        VStack(spacing: 12) {
            headerBar
            if !player.errorMessage.isEmpty {
                errorBanner
            }
            if player.schedule.segments.isEmpty {
                emptyState
            } else {
                visualizerRack
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                timelineSection
                transportBar
            }
        }
        .padding(14)
        .background(bgColor)
        .preferredColorScheme(.dark)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    if !player.songTitles.isEmpty {
                        Text("\(player.currentSongIndex + 1) / \(player.songTitles.count)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.10), in: Capsule())
                            .foregroundStyle(.secondary)
                    }

                    Text(currentTrackTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                HStack(spacing: 10) {
                    statusPill

                    if let nextTitle = nextTrackTitle {
                        Text(lang.t("Neste: \(nextTitle)", "Next: \(nextTitle)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }

            Spacer(minLength: 8)

            Picker("", selection: $player.layoutMode) {
                ForEach(SetPlayerLayoutMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 310)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(cardBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)
            Text(statusText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(statusTextColor)
            if let prerenderLabel = prerenderBadgeText {
                Text("•")
                    .foregroundStyle(.secondary)
                Text(prerenderLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(prerenderBadgeColor)
            }
        }
    }

    private var statusDotColor: Color {
        if player.isLoadingTransition { return .orange }
        if player.isPlaying && !player.isPaused {
            return player.isInTransition ? .orange : .green
        }
        return .gray
    }

    private var statusTextColor: Color {
        if player.isInTransition && player.isPlaying && !player.isPaused { return .orange }
        return .primary.opacity(0.88)
    }

    private var statusText: String {
        if player.isLoadingTransition {
            return lang.t("Forbereder overgang…", "Preparing transition…")
        }
        if player.isPlaying && !player.isPaused {
            if let pair = player.currentTransitionPair {
                return lang.t(
                    "Overgang \(pair.from + 1) → \(pair.to + 1)",
                    "In Transition \(pair.from + 1) → \(pair.to + 1)"
                )
            }
            if let countdown = player.secondsUntilNextTransition {
                return lang.t(
                    "Spiller · Neste overgang om \(Self.formatShortTime(countdown))",
                    "Playing · Next transition in \(Self.formatShortTime(countdown))"
                )
            }
            return lang.t("Spiller siste låt", "Playing final track")
        }
        if player.isPaused {
            return lang.t("Pauset", "Paused")
        }
        return lang.t("Klar", "Ready")
    }

    private var prerenderBadgeText: String? {
        switch player.nextTransitionState {
        case .idle:
            return nil
        case .preparing(let from, let to):
            return lang.t("Rendrer \(from + 1)→\(to + 1)…", "Preparing \(from + 1)→\(to + 1)…")
        case .ready(let from, let to):
            return lang.t("Overgang \(from + 1)→\(to + 1) klar", "Transition \(from + 1)→\(to + 1) ready")
        case .failed:
            return lang.t("Overgang feilet", "Transition failed")
        }
    }

    private var prerenderBadgeColor: Color {
        switch player.nextTransitionState {
        case .preparing: return .orange
        case .ready: return .green.opacity(0.85)
        case .failed: return .red
        case .idle: return .secondary
        }
    }

    private var currentTrackTitle: String {
        guard player.currentSongIndex >= 0 && player.currentSongIndex < player.songTitles.count else {
            return lang.t("Ingen låter i spillelisten", "No songs in playlist")
        }
        return player.songTitles[player.currentSongIndex]
    }

    private var nextTrackTitle: String? {
        let nextIdx = player.currentSongIndex + 1
        guard nextIdx >= 0 && nextIdx < player.songTitles.count else { return nil }
        return "\(nextIdx + 1). \(player.songTitles[nextIdx])"
    }

    private var errorBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(player.errorMessage)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
            Text(lang.t("Legg til analyserte låter i spillelisten for å spille hele miksen.", "Add analyzed tracks to the playlist to preview the full set."))
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Visualizer Rack (isolated display-synced 60 fps canvas subtree)

    private var visualizerRack: some View {
        VisualizerRackView(
            player: player,
            layoutMode: player.layoutMode,
            isMeterActive: player.isMeterActive,
            cardBg: cardBg,
            cardBorder: cardBorder
        )
    }

    // MARK: - Full-Set Timeline Scrubber

    private var timelineSection: some View {
        VStack(spacing: 6) {
            FullSetTimelineScrubber(
                schedule: player.schedule,
                currentTime: player.currentGlobalTime,
                currentSongIndex: player.currentSongIndex,
                onSeek: { sec in player.seek(toGlobalSeconds: sec) }
            )
            .frame(height: 36)

            HStack {
                Text(Self.formatHMS(player.currentGlobalTime))
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.9))
                Spacer()
                Text(lang.t(
                    "\(player.schedule.songCount) låter · \(player.schedule.transitions.count) overganger",
                    "\(player.schedule.songCount) tracks · \(player.schedule.transitions.count) transitions"
                ))
                .font(.caption2)
                .foregroundStyle(.secondary)
                Spacer()
                let remaining = max(0, player.schedule.totalDuration - player.currentGlobalTime)
                Text("-\(Self.formatHMS(remaining))  /  \(Self.formatHMS(player.schedule.totalDuration))")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(cardBorder, lineWidth: 1)
        )
    }

    // MARK: - Transport Bar

    private var transportBar: some View {
        HStack(spacing: 10) {
            Button {
                player.jumpToTrack(index: 0)
            } label: {
                Label(lang.t("Fra start", "From Start"), systemImage: "backward.end.alt")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help(lang.t("Hopp til spor 1", "Jump to Track 1"))

            Menu {
                ForEach(Array(player.songTitles.enumerated()), id: \.offset) { idx, title in
                    Button {
                        player.jumpToTrack(index: idx)
                    } label: {
                        if idx == player.currentSongIndex {
                            Label("\(idx + 1). \(title)", systemImage: "speaker.wave.2.fill")
                        } else {
                            Text("\(idx + 1). \(title)")
                        }
                    }
                }
            } label: {
                Label(lang.t("Hopp til låt", "Jump to Track"), systemImage: "list.number")
            }
            .menuStyle(.borderedButton)
            .fixedSize()

            Spacer(minLength: 8)

            Button {
                player.previousTrack()
            } label: {
                Image(systemName: "backward.fill")
                    .frame(width: 24, height: 18)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .help(lang.t("Forrige låt", "Previous Track"))

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: (player.isPlaying && !player.isPaused) ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .bold))
                    .frame(width: 44, height: 22)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.space, modifiers: [])
            .help(lang.t("Spill / Pause (Mellomrom)", "Play / Pause (Space)"))

            Button {
                player.nextTrack()
            } label: {
                Image(systemName: "forward.fill")
                    .frame(width: 24, height: 18)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .help(lang.t("Neste låt", "Next Track"))

            Spacer(minLength: 8)

            Button {
                player.jumpToNextTransition()
            } label: {
                Label(lang.t("Neste overgang", "Next Transition"), systemImage: "forward.end.fill")
            }
            .buttonStyle(.bordered)
            .tint(.orange)
            .controlSize(.regular)
            .disabled(player.schedule.transitions.isEmpty)
            .help(lang.t("Hopp 8 sek før neste overgang", "Jump 8 s before the next transition"))

            Button {
                player.refreshSchedule()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help(lang.t("Oppdater settplan fra spillelisten", "Refresh set schedule from playlist"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(cardBorder, lineWidth: 1)
        )
    }

    static func formatHMS(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func formatShortTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Isolated Display-Synced Visualizer Rack (60 fps TimelineView, 0% CPU when paused)

@MainActor
private struct VisualizerRackView: View {
    let player: FullSetPlayer
    let layoutMode: SetPlayerLayoutMode
    let isMeterActive: Bool
    let cardBg: Color
    let cardBorder: Color

    var body: some View {
        TimelineView(.animation(paused: !isMeterActive)) { _ in
            let snap = isMeterActive ? player.sampleLiveMeters() : player.lastMeterSnapshot
            rackContent(for: snap)
        }
    }

    @ViewBuilder
    private func rackContent(for snap: AudioMeterSnapshot) -> some View {
        switch layoutMode {
        case .vuScope:
            VStack(spacing: 10) {
                AnalogVUMeterRack(snapshot: snap, cardBg: cardBg, cardBorder: cardBorder)
                    .frame(minHeight: 195, maxHeight: 250)
                OscilloscopeCard(snapshot: snap, cardBg: cardBg, cardBorder: cardBorder)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .spectrumPhase:
            HStack(spacing: 10) {
                SpectrumAnalyzerCard(snapshot: snap, cardBg: cardBg, cardBorder: cardBorder)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                GoniometerCard(snapshot: snap, cardBg: cardBg, cardBorder: cardBorder)
                    .frame(width: 280)
                    .frame(maxHeight: .infinity)
            }
        case .fullRack:
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    AnalogVUMeterRack(snapshot: snap, cardBg: cardBg, cardBorder: cardBorder)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    GoniometerCard(snapshot: snap, cardBg: cardBg, cardBorder: cardBorder)
                        .frame(width: 240)
                        .frame(maxHeight: .infinity)
                }
                .frame(maxHeight: .infinity)
                HStack(spacing: 10) {
                    OscilloscopeCard(snapshot: snap, cardBg: cardBg, cardBorder: cardBorder)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    SpectrumAnalyzerCard(snapshot: snap, cardBg: cardBg, cardBorder: cardBorder)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxHeight: .infinity)
            }
        }
    }
}

// MARK: - Analog Stereo VU Meters + Digital Readout + Phase Correlation

private struct AnalogVUMeterRack: View {
    let snapshot: AudioMeterSnapshot
    let cardBg: Color
    let cardBorder: Color

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                AnalogVUMeterFace(
                    channelLabel: "L",
                    needleNorm: snapshot.vuLeftNorm,
                    peakLED: snapshot.peakLEDLeft
                )
                AnalogVUMeterFace(
                    channelLabel: "R",
                    needleNorm: snapshot.vuRightNorm,
                    peakLED: snapshot.peakLEDRight
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 14) {
                readoutItem(
                    label: "PEAK L/R",
                    value: String(format: "%+.1f / %+.1f dBFS", snapshot.peakHoldLeftDB, snapshot.peakHoldRightDB)
                )
                readoutItem(
                    label: "LUFS (M)",
                    value: String(format: "%.1f", snapshot.momentaryLUFS)
                )
                Spacer(minLength: 6)
                PhaseCorrelationBar(correlation: snapshot.phaseCorrelation)
                    .frame(width: 170, height: 18)
            }
            .padding(.horizontal, 6)
        }
        .padding(10)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(cardBorder, lineWidth: 1)
        )
    }

    private func readoutItem(label: String, value: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.9))
        }
    }
}

private struct AnalogVUMeterFace: View {
    let channelLabel: String
    let needleNorm: Float
    let peakLED: Bool

    private static let tickMarks: [(db: Float, label: String, major: Bool)] = [
        (-20, "-20", true),
        (-10, "-10", true),
        (-7, "-7", true),
        (-5, "-5", true),
        (-3, "-3", true),
        (-2, "", false),
        (-1, "", false),
        (0, "0", true),
        (1, "+1", false),
        (2, "+2", false),
        (3, "+3", true),
    ]

    var body: some View {
        Canvas { ctx, size in
            let rect = CGRect(origin: .zero, size: size)
            let bgGrad = Gradient(colors: [
                Color(red: 0.145, green: 0.125, blue: 0.095),
                Color(red: 0.095, green: 0.082, blue: 0.065),
            ])
            ctx.fill(
                Path(roundedRect: rect, cornerRadius: 8),
                with: .radialGradient(
                    bgGrad,
                    center: CGPoint(x: size.width * 0.5, y: size.height * 0.38),
                    startRadius: 4,
                    endRadius: max(size.width, size.height) * 0.72
                )
            )
            ctx.stroke(
                Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 8),
                with: .color(Color.white.opacity(0.10)),
                lineWidth: 1
            )

            // Pivot sits below bottom center so arc sweeps cleanly across the face
            let pivot = CGPoint(x: size.width * 0.5, y: size.height * 1.18)
            let radius = min(size.width * 0.62, size.height * 0.94)
            let startAngle = -Double.pi * 0.5 - 0.68 // left (-20 VU)
            let endAngle = -Double.pi * 0.5 + 0.68   // right (+3 VU)

            func angleForDB(_ db: Float) -> Double {
                let lin = powf(10.0, db / 20.0)
                let minLin = powf(10.0, -20.0 / 20.0)
                let maxLin = powf(10.0, 3.0 / 20.0)
                let t = Double(max(0, min(1, (lin - minLin) / (maxLin - minLin))))
                return startAngle + (endAngle - startAngle) * t
            }

            let zeroAngle = angleForDB(0)

            // Main arc (-20 to 0 VU)
            var mainArc = Path()
            mainArc.addArc(
                center: pivot,
                radius: radius,
                startAngle: .radians(startAngle),
                endAngle: .radians(zeroAngle),
                clockwise: false
            )
            ctx.stroke(mainArc, with: .color(Color(red: 0.92, green: 0.84, blue: 0.66).opacity(0.75)), lineWidth: 2.0)

            // Red zone arc (0 to +3 VU)
            var redArc = Path()
            redArc.addArc(
                center: pivot,
                radius: radius,
                startAngle: .radians(zeroAngle),
                endAngle: .radians(endAngle),
                clockwise: false
            )
            ctx.stroke(redArc, with: .color(Color(red: 0.95, green: 0.28, blue: 0.22)), lineWidth: 3.2)

            // Ticks & labels
            for tick in Self.tickMarks {
                let a = angleForDB(tick.db)
                let isRed = tick.db > 0
                let tickColor = isRed
                    ? Color(red: 0.95, green: 0.30, blue: 0.24)
                    : Color(red: 0.92, green: 0.85, blue: 0.70).opacity(0.85)
                let innerR = radius - (tick.major ? 9.0 : 5.5)
                let outerR = radius + 2.0
                var p = Path()
                p.move(to: CGPoint(x: pivot.x + cos(a) * innerR, y: pivot.y + sin(a) * innerR))
                p.addLine(to: CGPoint(x: pivot.x + cos(a) * outerR, y: pivot.y + sin(a) * outerR))
                ctx.stroke(p, with: .color(tickColor), lineWidth: tick.major ? 1.5 : 1.0)

                if !tick.label.isEmpty {
                    let labelR = radius + 13.0
                    let pt = CGPoint(x: pivot.x + cos(a) * labelR, y: pivot.y + sin(a) * labelR)
                    let txt = Text(tick.label)
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(tickColor)
                    ctx.draw(txt, at: pt, anchor: .center)
                }
            }

            // Channel & VU legend
            ctx.draw(
                Text(channelLabel)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(red: 0.95, green: 0.85, blue: 0.65).opacity(0.85)),
                at: CGPoint(x: 16, y: 15),
                anchor: .center
            )
            ctx.draw(
                Text("VU")
                    .font(.system(size: 13, weight: .bold, design: .serif))
                    .foregroundColor(Color(red: 0.92, green: 0.84, blue: 0.66).opacity(0.65)),
                at: CGPoint(x: size.width * 0.5, y: size.height * 0.62),
                anchor: .center
            )
            ctx.draw(
                Text("0 VU = -14 dBFS")
                    .font(.system(size: 8, weight: .medium, design: .monospaced))
                    .foregroundColor(Color(red: 0.88, green: 0.80, blue: 0.64).opacity(0.45)),
                at: CGPoint(x: size.width * 0.5, y: size.height * 0.77),
                anchor: .center
            )

            // Peak LED in top-right corner
            let ledCenter = CGPoint(x: size.width - 18, y: 15)
            let ledRect = CGRect(x: ledCenter.x - 4.5, y: ledCenter.y - 4.5, width: 9, height: 9)
            if peakLED {
                let glowRect = CGRect(x: ledCenter.x - 9, y: ledCenter.y - 9, width: 18, height: 18)
                ctx.fill(Path(ellipseIn: glowRect), with: .color(Color.red.opacity(0.32)))
                ctx.fill(Path(ellipseIn: ledRect), with: .color(Color(red: 1.0, green: 0.22, blue: 0.18)))
            } else {
                ctx.fill(Path(ellipseIn: ledRect), with: .color(Color.red.opacity(0.18)))
            }
            ctx.draw(
                Text("PEAK")
                    .font(.system(size: 7.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(peakLED ? Color.red : Color.white.opacity(0.32)),
                at: CGPoint(x: size.width - 42, y: 15),
                anchor: .center
            )

            // Needle
            let clampedNorm = Double(max(0, min(1, needleNorm)))
            let needleAngle = startAngle + (endAngle - startAngle) * clampedNorm
            let needleLen = radius + 6.0
            let tip = CGPoint(
                x: pivot.x + cos(needleAngle) * needleLen,
                y: pivot.y + sin(needleAngle) * needleLen
            )
            // Subtle shadow
            var shadowPath = Path()
            shadowPath.move(to: CGPoint(x: pivot.x + 1.5, y: pivot.y + 1.5))
            shadowPath.addLine(to: CGPoint(x: tip.x + 1.5, y: tip.y + 1.5))
            ctx.stroke(shadowPath, with: .color(Color.black.opacity(0.45)), lineWidth: 2.2)

            var needlePath = Path()
            needlePath.move(to: pivot)
            needlePath.addLine(to: tip)
            ctx.stroke(
                needlePath,
                with: .color(Color(red: 0.98, green: 0.93, blue: 0.80)),
                style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
            )
        }
        .drawingGroup()
    }
}

private struct PhaseCorrelationBar: View {
    let correlation: Float

    var body: some View {
        HStack(spacing: 5) {
            Text("Φ")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            Canvas { ctx, size in
                let track = CGRect(x: 0, y: size.height * 0.3, width: size.width, height: size.height * 0.4)
                ctx.fill(Path(roundedRect: track, cornerRadius: 3), with: .color(Color.white.opacity(0.10)))
                let midX = size.width * 0.5
                var centerTick = Path()
                centerTick.move(to: CGPoint(x: midX, y: 1))
                centerTick.addLine(to: CGPoint(x: midX, y: size.height - 1))
                ctx.stroke(centerTick, with: .color(Color.white.opacity(0.35)), lineWidth: 1)

                let clamped = CGFloat(max(-1, min(1, correlation)))
                let barEnd = midX + clamped * (size.width * 0.5)
                let barRect = CGRect(
                    x: min(midX, barEnd),
                    y: track.minY,
                    width: max(2, abs(barEnd - midX)),
                    height: track.height
                )
                let color: Color = clamped >= 0.25 ? .green : (clamped >= -0.1 ? .orange : .red)
                ctx.fill(Path(roundedRect: barRect, cornerRadius: 2), with: .color(color))
            }
            .drawingGroup()
            Text(String(format: "%+.2f", correlation))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
    }
}

// MARK: - Triggered Stereo Oscilloscope

private struct OscilloscopeCard: View {
    let snapshot: AudioMeterSnapshot
    let cardBg: Color
    let cardBorder: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("OSCILLOSKOP (L / R)", "OSCILLOSCOPE (L / R)"))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 10) {
                    legendDot(color: Color(red: 0.28, green: 0.86, blue: 0.92), label: "L")
                    legendDot(color: Color(red: 0.96, green: 0.68, blue: 0.24), label: "R")
                }
            }

            Canvas { ctx, size in
                let rect = CGRect(origin: .zero, size: size)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 6), with: .color(Color(red: 0.055, green: 0.065, blue: 0.075)))

                // Graticule
                let midY = size.height * 0.5
                var grid = Path()
                for frac in [0.25, 0.5, 0.75] {
                    let y = size.height * frac
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                }
                for i in 1..<8 {
                    let x = size.width * CGFloat(i) / 8.0
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                }
                ctx.stroke(grid, with: .color(Color.white.opacity(0.06)), lineWidth: 1)

                var centerLine = Path()
                centerLine.move(to: CGPoint(x: 0, y: midY))
                centerLine.addLine(to: CGPoint(x: size.width, y: midY))
                ctx.stroke(centerLine, with: .color(Color.white.opacity(0.14)), lineWidth: 1)

                let n = min(snapshot.scopeLeft.count, snapshot.scopeRight.count)
                guard n > 1 else { return }
                let stepX = size.width / CGFloat(n - 1)
                let amp = size.height * 0.44

                var pathR = Path()
                var pathL = Path()
                for i in 0..<n {
                    let x = CGFloat(i) * stepX
                    let yL = midY - CGFloat(snapshot.scopeLeft[i]) * amp
                    let yR = midY - CGFloat(snapshot.scopeRight[i]) * amp
                    if i == 0 {
                        pathL.move(to: CGPoint(x: x, y: yL))
                        pathR.move(to: CGPoint(x: x, y: yR))
                    } else {
                        pathL.addLine(to: CGPoint(x: x, y: yL))
                        pathR.addLine(to: CGPoint(x: x, y: yR))
                    }
                }
                ctx.stroke(
                    pathR,
                    with: .color(Color(red: 0.96, green: 0.68, blue: 0.24).opacity(0.82)),
                    style: StrokeStyle(lineWidth: 1.5, lineJoin: .round)
                )
                ctx.stroke(
                    pathL,
                    with: .color(Color(red: 0.28, green: 0.86, blue: 0.92).opacity(0.92)),
                    style: StrokeStyle(lineWidth: 1.5, lineJoin: .round)
                )
            }
        }
        .padding(10)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(cardBorder, lineWidth: 1)
        )
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 32-Band Log FFT Spectrum Analyzer

private struct SpectrumAnalyzerCard: View {
    let snapshot: AudioMeterSnapshot
    let cardBg: Color
    let cardBorder: Color

    private static let freqLabels = ["50", "100", "250", "500", "1k", "2k", "5k", "10k", "20k"]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("SPEKTRUMANALYSATOR (20 Hz – 20 kHz)", "SPECTRUM ANALYZER (20 Hz – 20 kHz)"))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("1024-pt vDSP FFT")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary.opacity(0.75))
            }

            Canvas { ctx, size in
                let plotH = max(10, size.height - 16)
                let rect = CGRect(x: 0, y: 0, width: size.width, height: plotH)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 6), with: .color(Color(red: 0.055, green: 0.065, blue: 0.075)))

                // Horizontal dB lines
                var grid = Path()
                for frac in [0.25, 0.5, 0.75] {
                    let y = plotH * frac
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                }
                ctx.stroke(grid, with: .color(Color.white.opacity(0.06)), lineWidth: 1)

                let bands = snapshot.spectrum.count
                guard bands > 0 else { return }
                let padX: CGFloat = 6
                let usableW = max(10, size.width - padX * 2)
                let slotW = usableW / CGFloat(bands)
                let barW = max(2, slotW - 2.5)

                let barGrad = Gradient(colors: [
                    Color(red: 0.16, green: 0.78, blue: 0.72),
                    Color(red: 0.30, green: 0.85, blue: 0.52),
                    Color(red: 0.96, green: 0.72, blue: 0.22),
                    Color(red: 0.95, green: 0.28, blue: 0.24),
                ])

                for i in 0..<bands {
                    let val = CGFloat(max(0, min(1, snapshot.spectrum[i])))
                    let peak = CGFloat(max(0, min(1, i < snapshot.spectrumPeakHold.count ? snapshot.spectrumPeakHold[i] : 0)))
                    let x = padX + CGFloat(i) * slotW + (slotW - barW) * 0.5
                    let h = val * (plotH - 8)
                    if h > 0.5 {
                        let barRect = CGRect(x: x, y: plotH - 4 - h, width: barW, height: h)
                        ctx.fill(
                            Path(roundedRect: barRect, cornerRadius: 2),
                            with: .linearGradient(
                                barGrad,
                                startPoint: CGPoint(x: x, y: plotH - 4),
                                endPoint: CGPoint(x: x, y: 4)
                            )
                        )
                    }
                    if peak > 0.02 {
                        let py = plotH - 4 - peak * (plotH - 8)
                        let capRect = CGRect(x: x, y: py - 1.5, width: barW, height: 2.0)
                        ctx.fill(Path(capRect), with: .color(Color.white.opacity(0.72)))
                    }
                }

                // Frequency axis labels
                let count = Self.freqLabels.count
                for (idx, lbl) in Self.freqLabels.enumerated() {
                    let frac = CGFloat(idx) / CGFloat(max(1, count - 1))
                    let x = padX + 10 + frac * (usableW - 20)
                    ctx.draw(
                        Text(lbl)
                            .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                            .foregroundColor(Color.white.opacity(0.45)),
                        at: CGPoint(x: x, y: plotH + 8),
                        anchor: .center
                    )
                }
            }
            .drawingGroup()
        }
        .padding(10)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(cardBorder, lineWidth: 1)
        )
    }
}

// MARK: - Stereo Lissajous Goniometer

private struct GoniometerCard: View {
    let snapshot: AudioMeterSnapshot
    let cardBg: Color
    let cardBorder: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("STEREOFASE / GONIOMETER", "STEREO PHASE / GONIOMETER"))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            Canvas { ctx, size in
                let rect = CGRect(origin: .zero, size: size)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 6), with: .color(Color(red: 0.055, green: 0.065, blue: 0.075)))

                let cx = size.width * 0.5
                let cy = size.height * 0.5
                let r = min(size.width, size.height) * 0.42

                // Concentric circles
                for frac in [0.5, 1.0] {
                    let cr = r * frac
                    let cRect = CGRect(x: cx - cr, y: cy - cr, width: cr * 2, height: cr * 2)
                    ctx.stroke(Path(ellipseIn: cRect), with: .color(Color.white.opacity(0.08)), lineWidth: 1)
                }

                // M/S and L/R crosshairs
                var axes = Path()
                axes.move(to: CGPoint(x: cx, y: cy - r))
                axes.addLine(to: CGPoint(x: cx, y: cy + r))
                axes.move(to: CGPoint(x: cx - r, y: cy))
                axes.addLine(to: CGPoint(x: cx + r, y: cy))
                let diag = r * 0.7071
                axes.move(to: CGPoint(x: cx - diag, y: cy - diag))
                axes.addLine(to: CGPoint(x: cx + diag, y: cy + diag))
                axes.move(to: CGPoint(x: cx + diag, y: cy - diag))
                axes.addLine(to: CGPoint(x: cx - diag, y: cy + diag))
                ctx.stroke(axes, with: .color(Color.white.opacity(0.10)), lineWidth: 1)

                // Axis labels
                let lblColor = Color.white.opacity(0.42)
                ctx.draw(Text("M").font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundColor(lblColor), at: CGPoint(x: cx, y: cy - r - 8), anchor: .center)
                ctx.draw(Text("S").font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundColor(lblColor), at: CGPoint(x: cx + r + 8, y: cy), anchor: .center)
                ctx.draw(Text("L").font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundColor(lblColor), at: CGPoint(x: cx - diag - 7, y: cy - diag - 6), anchor: .center)
                ctx.draw(Text("R").font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundColor(lblColor), at: CGPoint(x: cx + diag + 7, y: cy - diag - 6), anchor: .center)

                // Lissajous trace
                let n = min(snapshot.goniometerX.count, snapshot.goniometerY.count)
                guard n > 1 else { return }
                var trace = Path()
                for i in 0..<n {
                    let px = cx + CGFloat(snapshot.goniometerX[i]) * r
                    let py = cy - CGFloat(snapshot.goniometerY[i]) * r
                    if i == 0 {
                        trace.move(to: CGPoint(x: px, y: py))
                    } else {
                        trace.addLine(to: CGPoint(x: px, y: py))
                    }
                }
                ctx.stroke(
                    trace,
                    with: .color(Color(red: 0.30, green: 0.90, blue: 0.68).opacity(0.75)),
                    style: StrokeStyle(lineWidth: 1.25, lineJoin: .round)
                )
            }
        }
        .padding(10)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(cardBorder, lineWidth: 1)
        )
    }
}

// MARK: - Full-Set Timeline Scrubber

private struct FullSetTimelineScrubber: View {
    let schedule: SetSchedule
    let currentTime: Double
    let currentSongIndex: Int
    let onSeek: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                let rect = CGRect(origin: .zero, size: size)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 6), with: .color(Color(red: 0.06, green: 0.065, blue: 0.075)))

                let total = max(1, schedule.totalFrames)
                let w = size.width
                let h = size.height

                // Draw alternating track blocks & orange transition bands
                for seg in schedule.segments {
                    let x0 = CGFloat(seg.globalStartFrame) / CGFloat(total) * w
                    let segW = max(1.5, CGFloat(seg.frameCount) / CGFloat(total) * w)
                    switch seg.kind {
                    case .songBody(let songIdx, _, _):
                        let isCurrent = songIdx == currentSongIndex
                        let baseColor: Color
                        if isCurrent {
                            baseColor = Color(red: 0.24, green: 0.44, blue: 0.64).opacity(0.65)
                        } else if songIdx % 2 == 0 {
                            baseColor = Color.white.opacity(0.11)
                        } else {
                            baseColor = Color.white.opacity(0.065)
                        }
                        let barRect = CGRect(x: x0, y: 5, width: max(1, segW - 0.5), height: h - 10)
                        ctx.fill(Path(roundedRect: barRect, cornerRadius: 2), with: .color(baseColor))
                    case .transition:
                        let transW = max(2.5, segW)
                        let transRect = CGRect(x: x0, y: 3, width: transW, height: h - 6)
                        ctx.fill(Path(roundedRect: transRect, cornerRadius: 1.5), with: .color(Color.orange.opacity(0.85)))
                    }
                }

                // Played progress tint
                let progress = schedule.totalDuration > 0 ? max(0, min(1, currentTime / schedule.totalDuration)) : 0
                let playheadX = CGFloat(progress) * w
                if playheadX > 1 {
                    ctx.fill(
                        Path(CGRect(x: 0, y: 0, width: playheadX, height: h)),
                        with: .color(Color.white.opacity(0.06))
                    )
                }

                // Crisp playhead line
                var ph = Path()
                ph.move(to: CGPoint(x: playheadX, y: 0))
                ph.addLine(to: CGPoint(x: playheadX, y: h))
                ctx.stroke(ph, with: .color(Color.white), lineWidth: 2.0)

                // Border
                ctx.stroke(
                    Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 6),
                    with: .color(Color.white.opacity(0.12)),
                    lineWidth: 1
                )
            }
            .drawingGroup()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let frac = max(0, min(1, value.location.x / max(1, geo.size.width)))
                        onSeek(Double(frac) * schedule.totalDuration)
                    }
                    .onEnded { value in
                        let frac = max(0, min(1, value.location.x / max(1, geo.size.width)))
                        onSeek(Double(frac) * schedule.totalDuration)
                    }
            )
        }
    }
}
#endif

