#if os(macOS)
import SwiftUI
import BeatmatchEngine

final class TimelineViewState: ObservableObject {
    enum Drag {
        case pan(Double)
        case marker(String)
        case loopBox(startBeat: Int, dragStartTime: Double)
        case loopStartEdge(origBeat: Int)
        case loopEndEdge(origLengthBeats: Int)
        case label(UUID, Double)
        case playhead
    }

    @Published var zoom: Double = 1
    @Published var origin: Double?
    @Published var drag: Drag?
    @Published var previewLoopBeat: Int?
    @Published var previewLoopLengthBeats: Int?
    @Published var labelSong: UUID?
    @Published var labelLo: Double?
    @Published var labelHi: Double?
    @Published var labelChoice = "kun trommer"
}

private struct LaneSpan {
    var start: Double
    var end: Double
    var timeline: TransitionTimeline?
    var entry: Int
}

private struct LaneLayout {
    var aRect: CGRect
    var bRect: CGRect
    var bandRect: CGRect
    var widthRect: CGRect
    var vocalRect: CGRect
    var drumRect: CGRect
    var personalRect: CGRect
    var mixRect: CGRect?

    init(size: CGSize, hasMix: Bool) {
        let padY: CGFloat = 2
        let gap: CGFloat = 2
        let count = hasMix ? 8 : 7
        let avail = max(CGFloat(count) * 4, size.height - padY * 2 - gap * CGFloat(count - 1))
        let w = size.width
        var y = padY
        func next(_ fraction: CGFloat) -> CGRect {
            let h = avail * fraction
            let r = CGRect(x: 0, y: y, width: w, height: h)
            y += h + gap
            return r
        }
        if hasMix {
            aRect = next(0.23)
            bRect = next(0.23)
            bandRect = next(0.17)
            widthRect = next(0.07)
            vocalRect = next(0.055)
            drumRect = next(0.055)
            personalRect = next(0.055)
            mixRect = next(0.135)
        } else {
            aRect = next(0.27)
            bRect = next(0.27)
            bandRect = next(0.20)
            widthRect = next(0.08)
            vocalRect = next(0.06)
            drumRect = next(0.06)
            personalRect = next(0.06)
            mixRect = nil
        }
    }
}

@MainActor
struct TimelinePane: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var from: SongItem
    var to: SongItem
    @ObservedObject var viewState: TimelineViewState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            canvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topTrailing) { WaveBusyOverlay(model: model) }
                .overlay(alignment: .topLeading) {
                    TimelineCountdownPill(
                        playheadState: model.playheadState,
                        playing: model.playing,
                        timeline: model.timeline(from: from, to: to),
                        barSeconds: barSeconds ?? 0
                    )
                }
            loopFineTuneBar
            legend
            labelEditor
        }
    }

    @ViewBuilder
    private var loopFineTuneBar: some View {
        let settings = model.settings(from: from, to: to)
        let planned = model.plan(from: from, to: to)
        let tl = model.timeline(from: from, to: to)
        let grid = from.analysis?.grid
        let isLoopOff = planned?.effectiveLoopDisabled(for: settings) ?? (settings.loopDisabled == true)
        let startBeat = settings.loopStartBeat ?? planned?.loop?.startBeat
        let lengthBeats = settings.loopLengthBeats ?? planned?.loop?.lengthBeats ?? ((settings.loopBars ?? 2) * 4)
        let startTrim = settings.loopStartTrimMs ?? 0
        let endTrim = isLoopOff ? 0 : (settings.loopEndTrimMs ?? 0)
        let startClock: String = {
            let secs = tl?.loopStart ?? (startBeat.flatMap { b in grid?.time(b) } ?? 0)
            let whole = max(0, Int(secs.rounded()))
            return String(format: "%d:%02d", whole / 60, whole % 60)
        }()
        let lengthLabel: String = {
            if isLoopOff {
                return lang.t("Sløyfe av", "Loop Off")
            }
            if lengthBeats % 4 == 0 {
                let b = lengthBeats / 4
                let unit = b == 1 ? lang.t("takt", "bar") : lang.t("takter", "bars")
                return "\(b) \(unit) (\(lengthBeats)b)"
            }
            return lang.t("\(lengthBeats) slag", "\(lengthBeats) beats")
        }()
        let hasOverride = settings.hasLoopOverride
        let canEdit = from.analysis != nil
        let canEditLength = canEdit && !isLoopOff

        HStack(spacing: 8) {
            // Start group
            HStack(spacing: 3) {
                Text(isLoopOff ? lang.t("Overgangsstart", "Blend Start") : lang.t("Sløyfestart", "Loop Start"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                fineNudgeButton("«", help: lang.t("Flytt sløyfestart -1 takt (-4 slag)", "Nudge loop start -1 bar (-4 beats)"), disabled: !canEdit) {
                    model.stepLoopStart(from: from, to: to, byBeats: -4)
                }
                fineNudgeButton("‹", help: lang.t("Flytt sløyfestart -1 slag (⌥-klikk: -10 ms)", "Nudge loop start -1 beat (⌥-click: -10 ms)"), disabled: !canEdit) {
                    if NSEvent.modifierFlags.contains(.option) {
                        model.stepLoopStartTrim(from: from, to: to, byMs: -10)
                    } else {
                        model.stepLoopStart(from: from, to: to, byBeats: -1)
                    }
                }

                HStack(spacing: 4) {
                    Text(startBeat.map { "\($0) · \(startClock)" } ?? "—")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(settings.loopStartBeat != nil ? Color.orange : Color.primary)
                    if abs(startTrim) >= 0.05 {
                        Text(String(format: "%+.0fms", startTrim))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.22), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))

                fineNudgeButton("›", help: lang.t("Flytt sløyfestart +1 slag (⌥-klikk: +10 ms)", "Nudge loop start +1 beat (⌥-click: +10 ms)"), disabled: !canEdit) {
                    if NSEvent.modifierFlags.contains(.option) {
                        model.stepLoopStartTrim(from: from, to: to, byMs: 10)
                    } else {
                        model.stepLoopStart(from: from, to: to, byBeats: 1)
                    }
                }
                fineNudgeButton("»", help: lang.t("Flytt sløyfestart +1 takt (+4 slag)", "Nudge loop start +1 bar (+4 beats)"), disabled: !canEdit) {
                    model.stepLoopStart(from: from, to: to, byBeats: 4)
                }

                HStack(spacing: 2) {
                    fineMicroButton("-10ms", help: lang.t("Finjuster start -10 ms", "Micro-trim start -10 ms"), disabled: !canEdit) {
                        model.stepLoopStartTrim(from: from, to: to, byMs: -10)
                    }
                    fineMicroButton("+10ms", help: lang.t("Finjuster start +10 ms", "Micro-trim start +10 ms"), disabled: !canEdit) {
                        model.stepLoopStartTrim(from: from, to: to, byMs: 10)
                    }
                }
                .padding(.leading, 2)
            }

            Divider().frame(height: 16)

            // End / Length group
            HStack(spacing: 3) {
                Text(lang.t("Lengde", "Length"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                fineNudgeButton("‹", help: lang.t("Forkort sløyfe -1 slag (⌥-klikk: slutt -10 ms)", "Shorten loop -1 beat (⌥-click: end -10 ms)"), disabled: !canEditLength) {
                    if NSEvent.modifierFlags.contains(.option) {
                        model.stepLoopEndTrim(from: from, to: to, byMs: -10)
                    } else {
                        model.stepLoopLength(from: from, to: to, byBeats: -1)
                    }
                }

                HStack(spacing: 4) {
                    Text(lengthLabel)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle((isLoopOff || settings.loopLengthBeats != nil || settings.loopBars != nil) ? Color.orange : Color.primary)
                    if abs(endTrim) >= 0.05 {
                        Text(String(format: "%+.0fms", endTrim))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.22), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))

                fineNudgeButton("›", help: lang.t("Forleng sløyfe +1 slag (⌥-klikk: slutt +10 ms)", "Extend loop +1 beat (⌥-click: end +10 ms)"), disabled: !canEditLength) {
                    if NSEvent.modifierFlags.contains(.option) {
                        model.stepLoopEndTrim(from: from, to: to, byMs: 10)
                    } else {
                        model.stepLoopLength(from: from, to: to, byBeats: 1)
                    }
                }

                HStack(spacing: 2) {
                    fineMicroButton("-10ms", help: lang.t("Finjuster slutt -10 ms", "Micro-trim end -10 ms"), disabled: !canEditLength) {
                        model.stepLoopEndTrim(from: from, to: to, byMs: -10)
                    }
                    fineMicroButton("+10ms", help: lang.t("Finjuster slutt +10 ms", "Micro-trim end +10 ms"), disabled: !canEditLength) {
                        model.stepLoopEndTrim(from: from, to: to, byMs: 10)
                    }
                }
                .padding(.leading, 2)
            }

            Spacer(minLength: 4)

            Button {
                model.resetLoop(from: from, to: to)
            } label: {
                Label(lang.t("Nullstill sløyfe", "Reset Loop"), systemImage: "arrow.counterclockwise")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(hasOverride ? .orange : .secondary)
            .disabled(!hasOverride)
            .opacity(hasOverride ? 1.0 : 0.45)
            .help(hasOverride
                ? lang.t("Nullstill sløyfestart, lengde og ms-trim til Auto", "Reset loop start, length, and ms trim back to Auto")
                : lang.t("Sløyfe bruker allerede Auto", "Loop is already set to Auto"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(hasOverride ? Color.orange.opacity(0.35) : Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func fineNudgeButton(_ symbol: String, help: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(symbol)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .frame(minWidth: 20, minHeight: 18)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(disabled)
        .help(help)
    }

    private func fineMicroButton(_ label: String, help: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .padding(.horizontal, 2)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(disabled)
        .help(help)
    }

    private var legend: some View {
        Text(lang.t("Rull for å zoome ved pekeren. Dobbeltklikk viser hele. Dra et merke for å ta det i bruk. Dra i analysefeltet for å merke en region. Mellomrom spiller eller pauser.", "Scroll to zoom at pointer. Double-click fits all. Drag a marker to adjust. Drag in the analysis strip to label a region. Space plays or pauses."))
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var barSeconds: Double? {
        from.analysis.map { $0.grid.period * 4 }
    }

    @ViewBuilder
    private var canvas: some View {
        if model.waveforms[from.id] == nil || model.waveforms[to.id] == nil {
            HStack(spacing: 8) {
                ProgressView()
                Text(model.waveformBusy.isEmpty ? lang.t("Bølgeformen vises når begge filene er lest inn.", "Waveform appears once both files are loaded.") : lang.t("Regner ut bølgeformen…", "Computing waveform…"))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let window = lane {
            GeometryReader { geo in
                let span = visibleSpan(window)
                let start = WaveNavigation.clampedOrigin(viewState.origin, start: window.start, end: window.end, span: span)
                Canvas { context, size in
                    drawLanes(context: context, size: size, start: start, span: span, window: window)
                }
                .drawingGroup()
                .overlay(LinearPlayheadOverlay(playheadState: model.playheadState, start: start, span: span))
                .overlay(WaveMonitor(
                    onScroll: { event in
                        WaveNavigation.scroll(event, state: viewState, start: window.start, end: window.end, bar: barSeconds)
                    },
                    onMagnify: { magnification, fraction in
                        WaveNavigation.magnify(magnification, fraction: fraction, state: viewState, start: window.start, end: window.end, bar: barSeconds)
                    },
                    onClick: { point, width, _ in
                        let time = start + span * Double(point.x) / Double(max(width, 1))
                        model.seekShown(from: from, to: to, time: time)
                    },
                    onDoubleClick: { WaveNavigation.fit(viewState) },
                    onDoubleClickAt: { point, width, height in
                        handleDoubleClickAt(point, width: width, height: height, window: window)
                    },
                    onDragBegan: { beginDrag($0, window: window) },
                    onDragChanged: { updateDrag($0, window: window) },
                    onDragEnded: { endDrag($0, window: window) },
                    toolTipAt: { point, width, height in
                        loopToolTip(at: point, width: width, height: height, window: window)
                    },
                    cursorAt: { point, width, height in
                        loopCursor(at: point, width: width, height: height, window: window)
                    }
                ))
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    private var lane: LaneSpan? {
        guard model.waveforms[from.id] != nil, model.waveforms[to.id] != nil else { return nil }
        let bounds = model.contentBounds(from: from, to: to)
        return LaneSpan(
            start: bounds.start,
            end: bounds.end,
            timeline: model.timeline(from: from, to: to),
            entry: model.plan(from: from, to: to)?.entryBeat ?? 0
        )
    }

    private func visibleSpan(_ window: LaneSpan) -> Double {
        let content = max(0.001, window.end - window.start)
        return WaveZoom.visibleSpan(
            content: content,
            zoom: viewState.zoom,
            minimumSpan: WaveZoom.minimumSpan(content: content, barSeconds: barSeconds)
        )
    }

    private func shownOrigin(_ window: LaneSpan, span: Double) -> Double {
        WaveNavigation.clampedOrigin(viewState.origin, start: window.start, end: window.end, span: span)
    }

    private func beginDrag(_ pointer: WavePointer, window: LaneSpan) {
        let span = visibleSpan(window)
        let start = shownOrigin(window, span: span)
        let hasMix = model.previewWave != nil && model.previewClip != nil
        let layout = LaneLayout(size: CGSize(width: pointer.width, height: pointer.height), hasMix: hasMix)
        let bandTop = layout.bandRect.minY
        let bandBottom = layout.bandRect.maxY
        if pointer.start.y >= bandTop && pointer.start.y <= bandBottom {
            let time = start + span * Double(pointer.start.x) / Double(max(pointer.width, 1))
            let song = pointer.start.y < (bandTop + bandBottom) / 2 ? from.id : to.id
            viewState.drag = .label(song, time)
            viewState.labelSong = song
            viewState.labelLo = time
            viewState.labelHi = time
        } else if let timeline = window.timeline,
                  pointer.start.y >= layout.aRect.minY && pointer.start.y <= layout.aRect.maxY,
                  let plan = model.plan(from: from, to: to),
                  let loop = plan.loop {
            let x0 = CGFloat((timeline.loopStart - start) / span) * pointer.width
            let x1 = CGFloat((timeline.loopStart + timeline.loopLength - start) / span) * pointer.width
            let time = start + span * Double(pointer.start.x) / Double(max(pointer.width, 1))
            let handleHalf: CGFloat = 10
            if !timeline.loopDisabled && abs(pointer.start.x - x1) <= handleHalf {
                viewState.drag = .loopEndEdge(origLengthBeats: loop.lengthBeats)
                viewState.previewLoopLengthBeats = loop.lengthBeats
            } else if abs(pointer.start.x - x0) <= handleHalf {
                viewState.drag = .loopStartEdge(origBeat: loop.startBeat)
                viewState.previewLoopBeat = loop.startBeat
            } else if !timeline.loopDisabled && pointer.start.x > x0 + handleHalf && pointer.start.x < x1 - handleHalf {
                viewState.drag = .loopBox(startBeat: loop.startBeat, dragStartTime: time)
                viewState.previewLoopBeat = loop.startBeat
            } else if let field = markerField(at: pointer.start.x, width: pointer.width, start: start, span: span, timeline: timeline) {
                viewState.drag = .marker(field)
            } else {
                viewState.drag = .pan(start)
            }
        } else if let timeline = window.timeline,
                  let field = markerField(at: pointer.start.x, width: pointer.width, start: start, span: span, timeline: timeline) {
            viewState.drag = .marker(field)
        } else {
            viewState.drag = .pan(start)
        }
    }

    private func updateDrag(_ pointer: WavePointer, window: LaneSpan) {
        let span = visibleSpan(window)
        let start = shownOrigin(window, span: span)
        if case .label(_, let origin) = viewState.drag {
            let time = start + span * Double(pointer.point.x) / Double(max(pointer.width, 1))
            viewState.labelLo = min(origin, time)
            viewState.labelHi = max(origin, time)
        }
        if case .loopBox(let startBeat, let dragStartTime) = viewState.drag, let a = from.analysis {
            let curTime = start + span * Double(pointer.point.x) / Double(max(pointer.width, 1))
            let barSec = max(0.1, 4.0 * a.grid.period)
            let deltaBars = Int(((curTime - dragStartTime) / barSec).rounded())
            let loopBeats = model.plan(from: from, to: to)?.loop?.lengthBeats ?? 8
            let durBeats = Int(floor((Double(from.audio.frameCount) / max(1, from.audio.sampleRate) - a.grid.c0) / max(1e-6, a.grid.period)))
            let maxBeat = max(0, max(a.grid.indices.max() ?? 0, durBeats) - loopBeats)
            var snapped = max(0, min(maxBeat, startBeat + deltaBars * 4))
            // Keep aligned to downbeatMod4
            let down = ((a.grid.downbeatMod4 % 4) + 4) % 4
            let rem = ((snapped - down) % 4 + 4) % 4
            if rem != 0 { snapped = max(0, snapped - rem) }
            viewState.previewLoopBeat = snapped
        }
        if case .loopStartEdge = viewState.drag, let a = from.analysis {
            let curTime = start + span * Double(pointer.point.x) / Double(max(pointer.width, 1))
            let loopBeats = model.plan(from: from, to: to)?.loop?.lengthBeats ?? 8
            let durBeats = Int(floor((Double(from.audio.frameCount) / max(1, from.audio.sampleRate) - a.grid.c0) / max(1e-6, a.grid.period)))
            let maxBeat = max(0, max(a.grid.indices.max() ?? 0, durBeats) - loopBeats)
            let beat = max(0, min(maxBeat, nearest(curTime, grid: a.grid)))
            viewState.previewLoopBeat = beat
        }
        if case .loopEndEdge = viewState.drag, let a = from.analysis, let loop = model.plan(from: from, to: to)?.loop {
            let curTime = start + span * Double(pointer.point.x) / Double(max(pointer.width, 1))
            let startSec = a.grid.time(loop.startBeat)
            let rawBeats = Int(((curTime - startSec) / max(1e-6, a.grid.period)).rounded())
            var clamped = min(32, max(2, rawBeats))
            while clamped > 2 && Int(((startSec + Double(clamped) * a.grid.period) * from.audio.sampleRate).rounded()) > from.audio.frameCount {
                clamped -= 1
            }
            viewState.previewLoopLengthBeats = clamped
        }
        if case .pan(let originAtStart) = viewState.drag {
            let delta = -Double(pointer.translation.width) / Double(max(pointer.width, 1)) * span
            viewState.origin = WaveNavigation.clampedOrigin(
                originAtStart + delta,
                start: window.start,
                end: window.end,
                span: span
            )
        }
    }

    private func endDrag(_ pointer: WavePointer, window: LaneSpan) {
        let activeDrag = viewState.drag
        let previewBeat = viewState.previewLoopBeat
        let previewLen = viewState.previewLoopLengthBeats
        defer {
            viewState.drag = nil
            viewState.previewLoopBeat = nil
            viewState.previewLoopLengthBeats = nil
        }
        let span = visibleSpan(window)
        let start = shownOrigin(window, span: span)
        if case .label = activeDrag { return }
        if case .loopStartEdge(let origBeat) = activeDrag, let targetBeat = previewBeat, targetBeat != origBeat {
            model.setLoopStartBeat(from: from, to: to, beat: targetBeat)
            return
        }
        if case .loopEndEdge(let origLen) = activeDrag, let targetLen = previewLen, targetLen != origLen {
            model.setLoopLengthBeats(from: from, to: to, beats: targetLen)
            return
        }
        if case .loopBox(let origBeat, _) = activeDrag, let targetBeat = previewBeat, targetBeat != origBeat {
            model.setLoopStartBeat(from: from, to: to, beat: targetBeat)
            return
        }
        if case .marker(let field) = activeDrag, let timeline = window.timeline {
            let time = start + span * Double(pointer.point.x) / Double(max(pointer.width, 1))
            commit(field: field, time: time, timeline: timeline)
        }
    }

    private func commit(field: String, time: Double, timeline: TransitionTimeline) {
        guard let a = from.analysis, let b = to.analysis else { return }
        let plan = model.plan(from: from, to: to)
        switch field {
        case "loop":
            let beat = nearest(time, grid: a.grid)
            model.setLoopStartBeat(from: from, to: to, beat: beat)
        case "ramp":
            let bars = max(1, Int(((time - timeline.loopStart) / max(0.05, 4 * a.grid.period)).rounded()))
            model.nudge(field: "ramp", beat: plan?.loop?.startBeat ?? 0, rampBars: bars, from: from, to: to)
        case "cut":
            let beat = bBeat(time, timeline: timeline, grid: b.grid, entry: plan?.entryBeat ?? 0)
            model.nudge(field: "cut", beat: beat, rampBars: nil, from: from, to: to)
        case "swap":
            let beat = bBeat(time, timeline: timeline, grid: b.grid, entry: plan?.entryBeat ?? 0)
            model.nudge(field: "swap", beat: beat, rampBars: nil, from: from, to: to)
        default:
            break
        }
    }

    private func nearest(_ time: Double, grid: BeatGrid) -> Int {
        max(0, Int(((time - grid.c0) / grid.period).rounded()))
    }

    private func bBeat(_ time: Double, timeline: TransitionTimeline, grid: BeatGrid, entry: Int) -> Int {
        let beat = Double(entry) + (time - timeline.bEntry) / grid.period
        return max(0, Int(beat.rounded()))
    }

    private func handleDoubleClickAt(_ point: CGPoint, width: CGFloat, height: CGFloat, window: LaneSpan) -> Bool {
        guard let timeline = window.timeline else { return false }
        let span = visibleSpan(window)
        let start = shownOrigin(window, span: span)
        let hasMix = model.previewWave != nil && model.previewClip != nil
        let layout = LaneLayout(size: CGSize(width: width, height: height), hasMix: hasMix)
        let x0 = CGFloat((timeline.loopStart - start) / span) * width
        let x1 = CGFloat((timeline.loopStart + timeline.loopLength - start) / span) * width
        let headerBottom = min(layout.aRect.maxY, layout.aRect.minY + 18)
        if !timeline.loopDisabled && point.y >= layout.aRect.minY && point.y <= headerBottom && point.x >= x0 - 6 && point.x <= x1 + 6 {
            model.resetLoop(from: from, to: to)
            return true
        }
        return false
    }

    private func loopCursor(at point: CGPoint, width: CGFloat, height: CGFloat, window: LaneSpan) -> NSCursor? {
        guard let timeline = window.timeline else { return nil }
        let span = visibleSpan(window)
        let start = shownOrigin(window, span: span)
        let hasMix = model.previewWave != nil && model.previewClip != nil
        let layout = LaneLayout(size: CGSize(width: width, height: height), hasMix: hasMix)
        guard point.y >= layout.aRect.minY && point.y <= layout.aRect.maxY else { return nil }
        let x0 = CGFloat((timeline.loopStart - start) / span) * width
        let x1 = CGFloat((timeline.loopStart + timeline.loopLength - start) / span) * width
        if abs(point.x - x0) <= 10 || (!timeline.loopDisabled && abs(point.x - x1) <= 10) {
            return .resizeLeftRight
        }
        return nil
    }

    private func loopToolTip(at point: CGPoint, width: CGFloat, height: CGFloat, window: LaneSpan) -> String? {
        guard let timeline = window.timeline else { return nil }
        let span = visibleSpan(window)
        let start = shownOrigin(window, span: span)
        let hasMix = model.previewWave != nil && model.previewClip != nil
        let layout = LaneLayout(size: CGSize(width: width, height: height), hasMix: hasMix)
        guard point.y >= layout.aRect.minY && point.y <= layout.aRect.maxY else { return nil }
        let x0 = CGFloat((timeline.loopStart - start) / span) * width
        let x1 = CGFloat((timeline.loopStart + timeline.loopLength - start) / span) * width
        if abs(point.x - x0) <= 10 {
            return timeline.loopDisabled
                ? lang.t("Dra for å flytte overgangsstart slag for slag", "Drag to adjust blend start beat-by-beat")
                : lang.t("Dra for å flytte sløyfestart slag for slag", "Drag to adjust loop start beat-by-beat")
        }
        if !timeline.loopDisabled && abs(point.x - x1) <= 10 {
            return lang.t("Dra for å endre sløyfelengde slag for slag", "Drag to adjust loop length beat-by-beat")
        }
        if !timeline.loopDisabled && point.y <= min(layout.aRect.maxY, layout.aRect.minY + 18) && point.x >= x0 && point.x <= x1 {
            return lang.t("Dobbeltklikk sløyfetoppen for å nullstille til Auto", "Double-click loop header to reset to Auto")
        }
        return nil
    }

    private func markerField(at x: CGFloat, width: CGFloat, start: Double, span: Double, timeline: TransitionTimeline) -> String? {
        let marks: [(String, Double)] = [
            ("loop", timeline.loopStart),
            ("ramp", timeline.rampEnd),
            ("cut", timeline.cutEnd),
            ("swap", timeline.swap)
        ]
        var best: (String, CGFloat)?
        for mark in marks {
            let px = CGFloat((mark.1 - start) / span) * width
            let distance = abs(px - x)
            if distance < 12, best == nil || distance < best!.1 {
                best = (mark.0, distance)
            }
        }
        return best?.0
    }

    private func drawLanes(
        context: GraphicsContext,
        size: CGSize,
        start: Double,
        span: Double,
        window: LaneSpan
    ) {
        let timeline = window.timeline
        let entry = window.entry
        let gridB = to.analysis?.grid
        func x(_ time: Double) -> CGFloat { CGFloat((time - start) / span) * size.width }
        let hasMix = model.previewWave != nil && model.previewClip != nil
        let layout = LaneLayout(size: size, hasMix: hasMix)
        let aRect = layout.aRect
        let bRect = layout.bRect
        let bandRect = layout.bandRect
        let widthRect = layout.widthRect
        let vocalRect = layout.vocalRect
        let drumRect = layout.drumRect
        let personalRect = layout.personalRect
        context.fill(Path(aRect), with: .color(.green.opacity(0.08)))
        context.fill(Path(bRect), with: .color(.cyan.opacity(0.08)))
        if let wave = model.waveforms[from.id] {
            stroke(context, aRect, wave, rgb: model.useRGBWaveforms ? model.rgbWaveforms[from.id] : nil, start: start, span: span, color: .green) { time in
                sourceA(time, timeline: timeline)
            }
        }
        if let wave = model.waveforms[to.id] {
            stroke(context, bRect, wave, rgb: model.useRGBWaveforms ? model.rgbWaveforms[to.id] : nil, start: start, span: span, color: .cyan) { time in
                sourceB(time, timeline: timeline, grid: gridB, entry: entry)
            }
        }
        let mixRect = layout.mixRect
        if let mix = model.previewWave, let clip = model.previewClip, let rect = mixRect {
            context.fill(Path(rect), with: .color(.orange.opacity(0.10)))
            stroke(context, rect, mix, start: start, span: span, color: .orange) { time in
                let local = time - clip.startSeconds
                guard local >= 0, local * clip.sampleRate < Double(clip.left.count) else { return nil }
                return local
            }
        }
        heat(context, bandRect, start: start, span: span, timeline: timeline, gridB: gridB, entry: entry)
        widthLane(context, widthRect, start: start, span: span, timeline: timeline, gridB: gridB, entry: entry)
        vocalLane(context, vocalRect, start: start, span: span, timeline: timeline, gridB: gridB, entry: entry)
        meter(context, drumRect, start: start, span: span, timeline: timeline, gridB: gridB, entry: entry, color: .yellow) { $0.drumScore }
        meter(context, personalRect, start: start, span: span, timeline: timeline, gridB: gridB, entry: entry, color: .mint) { $0.personalDrum ?? 0 }
        if let lo = viewState.labelLo, let hi = viewState.labelHi {
            let box = CGRect(x: x(lo), y: bandRect.minY, width: max(2, x(hi) - x(lo)), height: bandRect.height)
            context.fill(Path(box), with: .color(.white.opacity(0.18)))
        }
        if let timeline {
        let plan = model.plan(from: from, to: to)
        let settings = model.settings(from: from, to: to)
        let loopX0 = x(timeline.loopStart)
        let loopX1 = x(timeline.loopStart + timeline.loopLength)
        let isLoopOff = timeline.loopDisabled
        let aLoopBox = CGRect(x: loopX0, y: aRect.minY + 1, width: max(4, loopX1 - loopX0), height: aRect.height - 2)
        let handleH = min(28, max(14, aLoopBox.height * 0.48))
        let handleY = aLoopBox.midY - handleH / 2
        let startHandle = CGRect(x: loopX0 - 3.5, y: handleY, width: 7, height: handleH)
        if !isLoopOff {
            let loop = CGRect(x: loopX0, y: aRect.minY, width: max(2, loopX1 - loopX0), height: bRect.maxY - aRect.minY)
            context.fill(Path(loop), with: .color(.orange.opacity(0.15)))
            // Distinct draggable loop handle border on A's lane
            context.stroke(Path(roundedRect: aLoopBox, cornerRadius: 3), with: .color(.orange.opacity(0.85)), lineWidth: 1.5)
            // Top loop header strip (double-click to reset)
            let headerRect = CGRect(x: aLoopBox.minX, y: aLoopBox.minY, width: aLoopBox.width, height: min(14, aLoopBox.height * 0.28))
            context.fill(Path(roundedRect: headerRect, cornerRadius: 2), with: .color(.orange.opacity(0.24)))
        }
        let endHandle = CGRect(x: loopX1 - 3.5, y: handleY, width: 7, height: handleH)
        let handles = isLoopOff ? [startHandle] : [startHandle, endHandle]
        for hRect in handles {
            context.fill(Path(roundedRect: hRect, cornerRadius: 3), with: .color(.orange.opacity(0.92)))
            context.stroke(Path(roundedRect: hRect, cornerRadius: 3), with: .color(.black.opacity(0.45)), lineWidth: 0.8)
            var grip = Path()
            grip.move(to: CGPoint(x: hRect.midX, y: hRect.minY + 4))
            grip.addLine(to: CGPoint(x: hRect.midX, y: hRect.maxY - 4))
            context.stroke(grip, with: .color(.white.opacity(0.85)), lineWidth: 1.0)
        }

        // Live color feedback when dragging the A-loop box or Start edge handle
        if let dragBeat = viewState.previewLoopBeat, let a = from.analysis {
            let loopBeats = plan?.loop?.lengthBeats ?? 8
            let origBeat = plan?.loop?.startBeat ?? dragBeat
            let delta = dragBeat - origBeat
            let deltaStr = delta == 0 ? "" : String(format: " (%+db)", delta)
            let dragStart = a.grid.time(dragBeat)
            let dragEnd = dragStart + Double(loopBeats) * a.grid.period
            let dx0 = x(dragStart)
            let dx1 = x(dragEnd)
            let whole = max(0, Int(dragStart.rounded()))
            let clk = String(format: "%d:%02d", whole / 60, whole % 60)
            if isLoopOff {
                var dragLine = Path()
                dragLine.move(to: CGPoint(x: dx0, y: aRect.minY))
                dragLine.addLine(to: CGPoint(x: dx0, y: bRect.maxY))
                context.stroke(dragLine, with: .color(.orange), lineWidth: 2.0)
                pill(context, rect: CGRect(x: dx0 + 4, y: aRect.midY - 10, width: 130, height: 20), text: lang.t("Slag \(dragBeat)\(deltaStr) · \(clk)", "Beat \(dragBeat)\(deltaStr) · \(clk)"), tint: .orange, strength: 0.92)
            } else {
                let dragRect = CGRect(x: dx0, y: aRect.minY + 1, width: max(6, dx1 - dx0), height: aRect.height - 2)
                let quality = loopPocketQuality(analysis: a, startBeat: dragBeat, lengthBeats: loopBeats)
                context.fill(Path(roundedRect: dragRect, cornerRadius: 3), with: .color(quality.color.opacity(0.32)))
                context.stroke(Path(roundedRect: dragRect, cornerRadius: 3), with: .color(quality.color), lineWidth: 2.0)
                pill(context, rect: CGRect(x: dx0, y: aRect.midY - 10, width: max(150, dx1 - dx0), height: 20), text: lang.t("Slag \(dragBeat)\(deltaStr) · \(clk) · \(quality.label)", "Beat \(dragBeat)\(deltaStr) · \(clk) · \(quality.label)"), tint: quality.color, strength: 0.92)
            }
        }

        // Live ghost & delta badge when dragging the End edge handle
        if let dragLen = viewState.previewLoopLengthBeats, let a = from.analysis, let loop = plan?.loop {
            let origLen = loop.lengthBeats
            let delta = dragLen - origLen
            let deltaStr = delta == 0 ? "" : String(format: " (%+db)", delta)
            let dragStart = a.grid.time(loop.startBeat)
            let dragEnd = dragStart + Double(dragLen) * a.grid.period
            let dx0 = x(dragStart)
            let dx1 = x(dragEnd)
            let dragRect = CGRect(x: dx0, y: aRect.minY + 1, width: max(6, dx1 - dx0), height: aRect.height - 2)
            let lenText = dragLen % 4 == 0
                ? (dragLen / 4 == 1 ? lang.t("1 takt (4b)", "1 bar (4b)") : lang.t("\(dragLen / 4) takter (\(dragLen)b)", "\(dragLen / 4) bars (\(dragLen)b)"))
                : lang.t("\(dragLen) slag", "\(dragLen) beats")
            context.fill(Path(roundedRect: dragRect, cornerRadius: 3), with: .color(.orange.opacity(0.28)))
            context.stroke(Path(roundedRect: dragRect, cornerRadius: 3), with: .color(.orange), lineWidth: 2.0)
            pill(context, rect: CGRect(x: dx0, y: aRect.midY - 10, width: max(130, dx1 - dx0), height: 20), text: "\(lenText)\(deltaStr)", tint: .orange, strength: 0.92)
        }

        // Visual mix automation curves (A high/mid cut, A low-pass tint, B entry + bass swap, Teaser envelope)
        drawAutomationCurves(context: context, aRect: aRect, bRect: bRect, timeline: timeline, settings: settings, plan: plan, x: x)

        mark(context, x: loopX0, height: size.height, color: .orange, label: isLoopOff ? lang.t("Start", "Blend") : lang.t("Sløyfe", "Loop"))
        mark(context, x: x(timeline.rampEnd), height: size.height, color: .blue, label: lang.t("Rampe", "Ramp"))
        mark(context, x: x(timeline.bEntry), height: size.height, color: .cyan, label: lang.t("B inn", "B in"))
        mark(context, x: x(timeline.cutEnd), height: size.height, color: .red, label: lang.t("Kutt", "Cut"))
        mark(context, x: x(timeline.swap), height: size.height, color: .primary, label: "Bass")
        if let gridB, let first = firstMelody(timeline: timeline, grid: gridB, entry: entry) {
            mark(context, x: x(first), height: size.height, color: .purple, label: lang.t("Melodi", "Melody"))
        }
        if let ghost = model.ghostTimeline(from: from, to: to) {
            mark(context, x: x(ghost.loopStart), height: size.height, color: .orange.opacity(0.45), label: "")
            mark(context, x: x(ghost.rampEnd), height: size.height, color: .blue.opacity(0.45), label: "")
            mark(context, x: x(ghost.cutEnd), height: size.height, color: .red.opacity(0.45), label: "")
            mark(context, x: x(ghost.swap), height: size.height, color: .primary.opacity(0.35), label: "")
        }
        if let report = model.reports[model.pairKey(from, to)] {
            for flag in report.flags where flag.code != "bit-exact" {
                let time = flag.seconds ?? timeline.swap
                mark(context, x: x(time), height: 12, color: .yellow, label: "")
            }
        }
        }
        // Playhead is drawn by LinearPlayheadOverlay so 20 Hz ticks never redraw the lanes.
        let aName = from.url.deletingPathExtension().lastPathComponent
        let bName = to.url.deletingPathExtension().lastPathComponent
        pill(context, rect: aRect, text: "A · \(aName)", tint: .green, strength: 0.72)
        pill(context, rect: bRect, text: "B · \(bName)", tint: .cyan, strength: 0.72)
        laneTitle(context, rect: bandRect, text: lang.t("Frekvens", "Frequency"), tint: .white)
        laneTitle(context, rect: widthRect, text: lang.t("Bredde", "Width"), tint: .orange)
        laneTitle(context, rect: vocalRect, text: lang.t("Vokal", "Vocals"), tint: .orange)
        laneTitle(context, rect: drumRect, text: lang.t("Kun trommer", "Drums only"), tint: .yellow)
        laneTitle(context, rect: personalRect, text: lang.t("Egen modell", "Custom model"), tint: .mint)
        if let mixRect {
            pill(context, rect: mixRect, text: lang.t("Miks", "Mix"), tint: .orange, strength: 0.72)
        }
    }

    private func pill(_ context: GraphicsContext, rect: CGRect, text: String, tint: Color, strength: Double) {
        let maxWidth = min(rect.width - 8, max(72, rect.width * 0.62))
        let shown = fitted(text, width: maxWidth - 16)
        let width = min(maxWidth, CGFloat(shown.count) * 6.3 + 16)
        let height: CGFloat = 15
        guard rect.height >= height + 4, width > 20 else { return }
        let box = CGRect(x: rect.minX + 4, y: rect.minY + 3, width: width, height: height)
        context.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(.black.opacity(strength)))
        let tick = CGRect(x: box.minX, y: box.minY, width: 3, height: box.height)
        context.fill(Path(tick), with: .color(tint))
        context.draw(
            Text(shown).font(.caption2).foregroundStyle(Color.white),
            at: CGPoint(x: box.minX + 7, y: box.minY + 1),
            anchor: .topLeading
        )
    }

    private func laneTitle(_ context: GraphicsContext, rect: CGRect, text: String, tint: Color) {
        let height: CGFloat = 13
        guard rect.height >= height - 1 else { return }
        let y = rect.minY + max(0, (rect.height - height) / 2)
        let maxWidth = min(132, rect.width * 0.46)
        let shown = fitted(text, width: maxWidth - 14)
        let width = min(maxWidth, CGFloat(shown.count) * 6.1 + 14)
        let box = CGRect(x: rect.minX + 4, y: y, width: width, height: height)
        context.fill(Path(roundedRect: box, cornerRadius: 3), with: .color(.black.opacity(0.48)))
        let tick = CGRect(x: box.minX, y: box.minY, width: 2, height: box.height)
        context.fill(Path(tick), with: .color(tint.opacity(0.9)))
        context.draw(
            Text(shown).font(.caption2).foregroundStyle(Color.white),
            at: CGPoint(x: box.minX + 6, y: box.minY),
            anchor: .topLeading
        )
    }

    private func fitted(_ text: String, width: CGFloat) -> String {
        let budget = max(4, Int(width / 6.2))
        if text.count <= budget { return text }
        return String(text.prefix(budget - 1)) + "…"
    }

    private func sourceA(_ time: Double, timeline: TransitionTimeline?) -> Double? {
        guard let timeline else { return time }
        if timeline.loopDisabled || time < timeline.loopStart { return time }
        let length = max(0.05, timeline.loopLength)
        var phase = (time - timeline.loopStart).truncatingRemainder(dividingBy: length)
        if phase < 0 { phase += length }
        return timeline.loopStart + phase
    }

    private func sourceB(_ time: Double, timeline: TransitionTimeline?, grid: BeatGrid?, entry: Int) -> Double? {
        guard let timeline, let grid else { return nil }
        guard time >= timeline.bEntry else { return nil }
        return grid.time(entry) + (time - timeline.bEntry)
    }

    private func firstMelody(timeline: TransitionTimeline, grid: BeatGrid, entry: Int) -> Double? {
        guard let analysis = to.analysis else { return nil }
        let settings = model.settings(from: from, to: to)
        guard let beat = analysis.classified(settings.thresholds).filter({ $0.index >= entry && $0.tonal }).map(\.index).min() else { return nil }
        return timeline.bEntry + Double(beat - entry) * grid.period
    }

    private func stroke(
        _ context: GraphicsContext,
        _ rect: CGRect,
        _ pyramid: WaveformPyramid,
        rgb: RGBWaveformPyramid? = nil,
        start: Double,
        span: Double,
        color: Color,
        sourceAt: (Double) -> Double?
    ) {
        let pixels = max(1, Int(rect.width))
        let spanFrames = max(1, Int(span * pyramid.sampleRate))
        guard let level = pyramid.level(pixels: pixels, spanFrames: spanFrames) else { return }
        let mid = rect.midY
        let scale = rect.height * 0.47

        // Fast 6-bucket Metal-batched 3-band RGB rendering (Low=blue, Mid=green/amber, High=cyan/white)
        if let rgb, let rgbLevel = rgb.level(pixels: pixels, spanFrames: spanFrames) {
            var paths = Array(repeating: Path(), count: 6)
            let palette: [Color] = [
                Color(red: 0.22, green: 0.46, blue: 1.00).opacity(0.95), // 0: sub/kick blue
                Color(red: 0.16, green: 0.72, blue: 0.88).opacity(0.92), // 1: low+mid teal
                Color(red: 0.26, green: 0.86, blue: 0.46).opacity(0.92), // 2: mid green
                Color(red: 0.96, green: 0.72, blue: 0.22).opacity(0.94), // 3: dense mid/melody amber
                Color(red: 0.62, green: 0.94, blue: 1.00).opacity(0.95), // 4: high cyan
                Color(red: 0.92, green: 0.98, blue: 1.00).opacity(0.96)  // 5: bright transient white-cyan
            ]
            for pixel in stride(from: 0, to: pixels, by: 2) {
                let time = start + span * Double(pixel) / Double(pixels)
                guard let source = sourceAt(time) else { continue }
                let frame = Int((source * pyramid.sampleRate).rounded())
                let bin = frame / level.bucket
                guard bin >= 0, bin < level.maxL.count else { continue }
                let hi = CGFloat(max(level.maxL[bin], level.maxR[bin]))
                let lo = CGFloat(min(level.minL[bin], level.minR[bin]))
                let x = rect.minX + CGFloat(pixel)

                let rBin = frame / rgbLevel.bucket
                let bucketIdx: Int
                if rBin >= 0 && rBin < rgbLevel.count {
                    let bL = Int(rgbLevel.low[rBin])
                    let bM = Int(rgbLevel.mid[rBin])
                    let bH = Int(rgbLevel.high[rBin])
                    if bH >= 115 && bL >= 75 {
                        bucketIdx = 5 // punchy kick + crisp hat transient
                    } else if bH >= bL && bH >= bM && bH >= 95 {
                        bucketIdx = 4 // crisp high
                    } else if bL >= bM + 20 && bL >= bH {
                        bucketIdx = 0 // pure bass / kick
                    } else if bM >= bL + 20 && bH >= 55 {
                        bucketIdx = 3 // bright melody / vocal mid
                    } else if bM >= bL {
                        bucketIdx = 2 // warm mid
                    } else {
                        bucketIdx = 1 // low-mid groove
                    }
                } else {
                    bucketIdx = 1
                }
                paths[bucketIdx].move(to: CGPoint(x: x, y: mid - hi * scale))
                paths[bucketIdx].addLine(to: CGPoint(x: x, y: mid - lo * scale))
            }
            for i in 0..<6 {
                if !paths[i].isEmpty {
                    context.stroke(paths[i], with: .color(palette[i]), lineWidth: 1.15)
                }
            }
            return
        }

        var path = Path()
        for pixel in stride(from: 0, to: pixels, by: 2) {
            let time = start + span * Double(pixel) / Double(pixels)
            guard let source = sourceAt(time) else { continue }
            let frame = Int((source * pyramid.sampleRate).rounded())
            let bin = frame / level.bucket
            guard bin >= 0, bin < level.maxL.count else { continue }
            let hi = CGFloat(max(level.maxL[bin], level.maxR[bin]))
            let lo = CGFloat(min(level.minL[bin], level.minR[bin]))
            let x = rect.minX + CGFloat(pixel)
            path.move(to: CGPoint(x: x, y: mid - hi * scale))
            path.addLine(to: CGPoint(x: x, y: mid - lo * scale))
        }
        context.stroke(path, with: .color(color.opacity(0.92)), lineWidth: 1)
    }

    private func loopPocketQuality(analysis: SongAnalysis, startBeat: Int, lengthBeats: Int) -> (color: Color, label: String) {
        var vMax = 0.0, mSum = 0.0, n = 0
        for k in startBeat..<(startBeat + lengthBeats) {
            if let sc = analysis.soundScores[k] {
                vMax = max(vMax, sc.vocal)
                mSum += sc.melodic
                n += 1
            }
        }
        if n == 0 { return (.orange, L("Sløyfe", "Loop")) }
        let mMean = mSum / Double(n)
        if vMax >= 0.20 { return (.red, L("Vokal", "Vocals")) }
        if mMean <= 0.20 { return (.green, L("Ren rytme", "Clean rhythm")) }
        return (.orange, L("Melodi", "Melody"))
    }

    private func drawAutomationCurves(
        context: GraphicsContext,
        aRect: CGRect,
        bRect: CGRect,
        timeline: TransitionTimeline,
        settings: TransitionParameters,
        plan: TransitionPlan?,
        x: (Double) -> CGFloat
    ) {
        // 1. A-track low-pass tint when aLoopLowpass == true
        if settings.aLoopLowpass == true {
            let lx0 = x(timeline.loopStart)
            let lx1 = x(max(timeline.swap, timeline.cutEnd))
            let lpRect = CGRect(x: lx0, y: aRect.minY, width: max(2, lx1 - lx0), height: aRect.height)
            context.fill(Path(lpRect), with: .color(.blue.opacity(0.16)))
        }

        // 2. A-track high/mid exit curve (staggered High -> Mid when staggeredEQExit == true)
        let aTop = aRect.minY + 6
        let aBot = aRect.maxY - 6
        if let tHighEnd = timeline.staggerHighEnd, let tEnd = timeline.staggerEnd {
            var highCurve = Path()
            highCurve.move(to: CGPoint(x: aRect.minX, y: aTop))
            highCurve.addLine(to: CGPoint(x: x(timeline.swap), y: aTop))
            highCurve.addLine(to: CGPoint(x: x(tHighEnd), y: aBot))
            highCurve.addLine(to: CGPoint(x: aRect.maxX, y: aBot))
            context.stroke(highCurve, with: .color(.orange.opacity(0.85)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))

            var midCurve = Path()
            midCurve.move(to: CGPoint(x: aRect.minX, y: aTop))
            midCurve.addLine(to: CGPoint(x: x(tHighEnd), y: aTop))
            midCurve.addLine(to: CGPoint(x: x(tEnd), y: aBot))
            midCurve.addLine(to: CGPoint(x: aRect.maxX, y: aBot))
            context.stroke(midCurve, with: .color(.teal.opacity(0.88)), style: StrokeStyle(lineWidth: 1.7, dash: [6, 3]))
        } else {
            var aCurve = Path()
            aCurve.move(to: CGPoint(x: aRect.minX, y: aTop))
            aCurve.addLine(to: CGPoint(x: x(timeline.cutStart), y: aTop))
            aCurve.addLine(to: CGPoint(x: x(timeline.cutEnd), y: aBot))
            aCurve.addLine(to: CGPoint(x: aRect.maxX, y: aBot))
            context.stroke(aCurve, with: .color(.red.opacity(0.75)), style: StrokeStyle(lineWidth: 1.6, dash: [5, 3]))
        }

        // 3. B-track entry + bass-swap curve
        let bTop = bRect.minY + 6
        let bMid = bRect.midY
        let bBot = bRect.maxY - 6
        var bCurve = Path()
        bCurve.move(to: CGPoint(x: bRect.minX, y: bBot))
        bCurve.addLine(to: CGPoint(x: x(timeline.bEntry), y: bBot))
        bCurve.addLine(to: CGPoint(x: x(timeline.bEntry) + 6, y: bMid))
        bCurve.addLine(to: CGPoint(x: x(timeline.swap), y: bMid))
        bCurve.addLine(to: CGPoint(x: x(timeline.swap) + 4, y: bTop))
        bCurve.addLine(to: CGPoint(x: bRect.maxX, y: bTop))
        context.stroke(bCurve, with: .color(.cyan.opacity(0.82)), lineWidth: 1.6)

        // 4. Teaser fade-in envelope when active
        let teaserState = TeaserStateCache.shared.state(from: from, to: to, settings: settings, plan: plan)
        if teaserState == .synth || teaserState == .melody || teaserState == .drums {
            let barSec = (to.analysis?.grid.period ?? from.analysis?.grid.period ?? 0.5) * 4.0
            let tEnd = timeline.bEntry
            let tStart = max(timeline.loopStart, tEnd - 4.0 * barSec)
            var tCurve = Path()
            tCurve.move(to: CGPoint(x: x(tStart), y: bBot))
            tCurve.addLine(to: CGPoint(x: x(tEnd), y: bMid))
            context.stroke(tCurve, with: .color(.yellow.opacity(0.88)), style: StrokeStyle(lineWidth: 1.8, dash: [3, 3]))
        }
    }

    private func heat(_ context: GraphicsContext, _ rect: CGRect, start: Double, span: Double, timeline: TransitionTimeline?, gridB: BeatGrid?, entry: Int) {
        let half = rect.height / 2
        paintBands(context, CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: half), bars: model.portraits[from.id]?.bars ?? [], start: start, span: span) { $0 }
        if let timeline, let gridB {
            paintBands(context, CGRect(x: rect.minX, y: rect.minY + half, width: rect.width, height: half), bars: model.portraits[to.id]?.bars ?? [], start: start, span: span) { bar in
                mapped(bar, timeline: timeline, gridB: gridB, entry: entry)
            }
        }
    }

    private func paintBands(_ context: GraphicsContext, _ rect: CGRect, bars: [BarPortrait], start: Double, span: Double, map: (Double) -> Double) {
        guard !bars.isEmpty else { return }
        let row = rect.height / 7
        for bar in bars {
            let t0 = map(bar.start)
            let t1 = map(bar.start + 1.9)
            let x0 = CGFloat((t0 - start) / span) * rect.width
            let x1 = CGFloat((t1 - start) / span) * rect.width
            guard x1 > 0, x0 < rect.width else { continue }
            for (index, level) in bar.bands.enumerated() {
                let hue = 0.62 - Double(level) * 0.1
                let cell = CGRect(x: max(0, x0), y: rect.minY + CGFloat(index) * row, width: max(1, x1 - x0), height: row - 1)
                context.fill(Path(cell), with: .color(Color(hue: hue, saturation: Double(level) / 5, brightness: 0.55 + Double(level) * 0.06)))
            }
        }
    }

    private func widthLane(_ context: GraphicsContext, _ rect: CGRect, start: Double, span: Double, timeline: TransitionTimeline?, gridB: BeatGrid?, entry: Int) {
        line(context, rect, bars: model.portraits[from.id]?.bars ?? [], start: start, span: span, value: \.width) { $0 }
        if let timeline, let gridB {
            line(context, rect, bars: model.portraits[to.id]?.bars ?? [], start: start, span: span, value: \.width) { bar in
                mapped(bar, timeline: timeline, gridB: gridB, entry: entry)
            }
        }
    }

    private func vocalLane(_ context: GraphicsContext, _ rect: CGRect, start: Double, span: Double, timeline: TransitionTimeline?, gridB: BeatGrid?, entry: Int) {
        line(context, rect, bars: model.portraits[from.id]?.bars ?? [], start: start, span: span, value: \.vocal) { $0 }
        if let timeline, let gridB {
            line(context, rect, bars: model.portraits[to.id]?.bars ?? [], start: start, span: span, value: \.vocal) { bar in
                mapped(bar, timeline: timeline, gridB: gridB, entry: entry)
            }
        }
    }

    private func meter(
        _ context: GraphicsContext,
        _ rect: CGRect,
        start: Double,
        span: Double,
        timeline: TransitionTimeline?,
        gridB: BeatGrid?,
        entry: Int,
        color: Color,
        value: @escaping (BarPortrait) -> Double
    ) {
        trace(context, rect, bars: model.portraits[from.id]?.bars ?? [], start: start, span: span, color: color, value: value) { $0 }
        if let timeline, let gridB {
            trace(context, rect, bars: model.portraits[to.id]?.bars ?? [], start: start, span: span, color: color, value: value) { bar in
                mapped(bar, timeline: timeline, gridB: gridB, entry: entry)
            }
        }
    }

    private func mapped(_ source: Double, timeline: TransitionTimeline?, gridB: BeatGrid?, entry: Int) -> Double {
        guard let timeline, let gridB else { return source }
        return timeline.bEntry + (source - gridB.time(entry))
    }

    private func line(
        _ context: GraphicsContext,
        _ rect: CGRect,
        bars: [BarPortrait],
        start: Double,
        span: Double,
        value: KeyPath<BarPortrait, Double>,
        map: (Double) -> Double
    ) {
        var path = Path()
        var moved = false
        for bar in bars {
            let time = map(bar.start)
            let x = CGFloat((time - start) / span) * rect.width
            let y = rect.maxY - CGFloat(min(1, max(0, bar[keyPath: value]))) * rect.height
            if moved { path.addLine(to: CGPoint(x: x, y: y)) }
            else { path.move(to: CGPoint(x: x, y: y)); moved = true }
        }
        context.stroke(path, with: .color(.orange), lineWidth: 1)
    }

    private func trace(
        _ context: GraphicsContext,
        _ rect: CGRect,
        bars: [BarPortrait],
        start: Double,
        span: Double,
        color: Color,
        value: (BarPortrait) -> Double,
        map: (Double) -> Double
    ) {
        var path = Path()
        var moved = false
        for bar in bars {
            let time = map(bar.start)
            let x = CGFloat((time - start) / span) * rect.width
            let y = rect.maxY - CGFloat(min(1, max(0, value(bar)))) * rect.height
            if moved { path.addLine(to: CGPoint(x: x, y: y)) }
            else { path.move(to: CGPoint(x: x, y: y)); moved = true }
        }
        context.stroke(path, with: .color(color), lineWidth: 1)
    }

    @ViewBuilder
    private var labelEditor: some View {
        if let songID = viewState.labelSong, let song = model.song(songID), let lo = viewState.labelLo, let hi = viewState.labelHi, hi > lo {
            HStack {
                Text(song.url.deletingPathExtension().lastPathComponent)
                    .lineLimit(1)
                Text(String(format: "%.1f–%.1f s", sourceTime(lo, song: song), sourceTime(hi, song: song)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker(lang.t("Etikett", "Label"), selection: $viewState.labelChoice) {
                    ForEach(model.trainingCatalog.labels, id: \.self) { label in
                        Text(label).tag(label)
                    }
                }
                .frame(maxWidth: 180)
                Button(lang.t("Bekreft", "Confirm")) {
                    model.confirmLabel(
                        song: song,
                        start: sourceTime(lo, song: song),
                        end: sourceTime(hi, song: song),
                        label: viewState.labelChoice
                    )
                }
            }
        }
    }

    private func sourceTime(_ axis: Double, song: SongItem) -> Double {
        if song.id == from.id { return fileTimeA(axis) }
        return fileTimeB(axis)
    }

    /// File seconds for a label. Before the loop the mix clock matches the file.
    /// Inside the loop the phase maps back onto the looped source, not the output time.
    private func fileTimeA(_ axis: Double) -> Double {
        guard let timeline = lane?.timeline,
              let analysis = from.analysis,
              let loop = model.plan(from: from, to: to)?.loop else { return max(0, axis) }
        if timeline.loopDisabled || axis < timeline.loopStart { return max(0, axis) }
        let length = max(0.05, timeline.loopLength)
        var phase = (axis - timeline.loopStart).truncatingRemainder(dividingBy: length)
        if phase < 0 { phase += length }
        return analysis.grid.time(loop.startBeat) + phase
    }

    private func fileTimeB(_ axis: Double) -> Double {
        guard let timeline = lane?.timeline, let grid = to.analysis?.grid else { return max(0, axis) }
        let entry = lane?.entry ?? 0
        guard axis >= timeline.bEntry else { return grid.time(entry) }
        return grid.time(entry) + (axis - timeline.bEntry)
    }

    private func mark(_ context: GraphicsContext, x: CGFloat, height: CGFloat, color: Color, label: String) {
        var path = Path()
        path.move(to: CGPoint(x: x, y: 0))
        path.addLine(to: CGPoint(x: x, y: height))
        context.stroke(path, with: .color(color), lineWidth: 1.2)
        if !label.isEmpty {
            context.draw(Text(label).font(.caption2), at: CGPoint(x: x + 2, y: 3), anchor: .topLeading)
        }
    }
}

@MainActor
struct PlaylistOverview: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    @StateObject private var viewState = TimelineViewState()

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(lang.t("Spilleliste", "Playlist"))
                    .font(.subheadline.weight(.semibold))
                Text(lang.t("Klikk velger låten som går ut · Rull for å zoome · Dobbeltklikk viser hele", "Click selects outgoing song · Scroll to zoom · Double-click fits all"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            GeometryReader { geo in
                Canvas { context, size in
                    draw(context: context, size: size)
                }
                .drawingGroup()
                .overlay(WaveMonitor(
                    onScroll: { event in
                        WaveNavigation.scroll(event, state: viewState, start: 0, end: total, bar: barSeconds)
                    },
                    onMagnify: { magnification, fraction in
                        WaveNavigation.magnify(magnification, fraction: fraction, state: viewState, start: 0, end: total, bar: barSeconds)
                    },
                    onClick: { point, width, _ in
                        select(x: point.x, width: width)
                    },
                    onDoubleClick: { WaveNavigation.fit(viewState) },
                    onDragBegan: { pointer in
                        let span = visible
                        let origin = WaveNavigation.clampedOrigin(viewState.origin, start: 0, end: total, span: span)
                        viewState.drag = .pan(origin)
                        _ = pointer
                    },
                    onDragChanged: { pointer in
                        guard case .pan(let origin) = viewState.drag else { return }
                        let span = visible
                        let delta = -Double(pointer.translation.width) / Double(max(pointer.width, 1)) * span
                        viewState.origin = WaveZoom.pan(origin: origin, delta: delta, contentStart: 0, contentEnd: total, span: span)
                    },
                    onDragEnded: { _ in
                        viewState.drag = nil
                    },
                    toolTipAt: { point, width, _ in
                        hit(point.x, width: width)?.song.url.deletingPathExtension().lastPathComponent
                    }
                ))
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            if !model.waveformBusy.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(lang.t("Regner ut bølgeformen…", "Computing waveform…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.top, 4)
    }

    private var items: [PlacedSong] {
        var out: [PlacedSong] = []
        for (index, song) in model.songs.enumerated() {
            let duration = Double(song.audio.frameCount) / max(1, song.audio.sampleRate)
            let start: Double
            if let previous = out.last, let timeline = model.timeline(from: model.songs[index - 1], to: song) {
                start = previous.start + timeline.bEntry
            } else if let previous = out.last {
                start = previous.start + previous.duration
            } else {
                start = 0
            }
            out.append(PlacedSong(song: song, start: start, duration: duration))
        }
        return out
    }

    private func totalDuration(of laid: [PlacedSong]) -> Double {
        max(1, laid.map { $0.start + $0.duration }.max() ?? 1)
    }

    private var total: Double {
        totalDuration(of: items)
    }

    private var barSeconds: Double? {
        model.songs.compactMap { $0.analysis?.grid.period }.first.map { $0 * 4 }
    }

    private func visibleSpan(for contentTotal: Double) -> Double {
        WaveZoom.visibleSpan(
            content: contentTotal,
            zoom: viewState.zoom,
            minimumSpan: WaveZoom.minimumSpan(content: contentTotal, barSeconds: barSeconds)
        )
    }

    private var visible: Double {
        visibleSpan(for: total)
    }

    private func draw(context: GraphicsContext, size: CGSize) {
        let laid = items
        let contentTotal = totalDuration(of: laid)
        let span = visibleSpan(for: contentTotal)
        let origin = WaveNavigation.clampedOrigin(viewState.origin, start: 0, end: contentTotal, span: span)
        let row = size.height / 2
        var laneEdge = [CGFloat](repeating: -10_000, count: 2)
        for (index, item) in laid.enumerated() {
            let rect = CGRect(
                x: CGFloat((item.start - origin) / span) * size.width,
                y: index.isMultiple(of: 2) ? 2 : row + 1,
                width: max(2, CGFloat(item.duration / span) * size.width),
                height: max(8, row - 3)
            )
            let selected = model.selection == item.song.id
            let hovered = model.hoveredSongID == item.song.id
            let fill = selected ? Color.orange.opacity(0.25) : (hovered ? Color.cyan.opacity(0.22) : Color.white.opacity(0.04))
            context.fill(Path(rect), with: .color(fill))
            if let wave = model.waveforms[item.song.id] {
                stroke(context, rect, wave, duration: item.duration)
            }
            if hovered {
                let glow = rect.insetBy(dx: -2, dy: -2)
                context.stroke(Path(roundedRect: glow, cornerRadius: 5), with: .color(Color.cyan.opacity(0.45)), lineWidth: 5)
                context.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(Color.cyan), lineWidth: 2)
            }
            let lane = index % 2
            let name = item.song.url.deletingPathExtension().lastPathComponent
            let caption = waveCaption(name, width: rect.width)
            if rect.width >= 12, !caption.isEmpty {
                var labelY = rect.minY + 2
                if rect.minX < laneEdge[lane] + 8 {
                    labelY = min(rect.maxY - 11, rect.minY + max(11, rect.height * 0.42))
                }
                var clipped = context
                clipped.clip(to: Path(rect.insetBy(dx: 1, dy: 1)))
                clipped.draw(
                    Text(caption).font(.caption2),
                    at: CGPoint(x: rect.minX + 4, y: labelY),
                    anchor: .topLeading
                )
            }
            laneEdge[lane] = max(laneEdge[lane], rect.maxX)
        }
    }

    private func stroke(_ context: GraphicsContext, _ rect: CGRect, _ pyramid: WaveformPyramid, duration: Double) {
        let pixels = max(1, Int(rect.width))
        guard let level = pyramid.level(pixels: pixels, spanFrames: max(1, Int(duration * pyramid.sampleRate))) else { return }
        let mid = rect.midY
        let scale = rect.height * 0.46
        var path = Path()
        for pixel in stride(from: 0, to: pixels, by: 2) {
            let source = duration * Double(pixel) / Double(pixels)
            let frame = Int((source * pyramid.sampleRate).rounded())
            let bin = frame / level.bucket
            guard bin >= 0, bin < level.maxL.count else { continue }
            let hi = CGFloat(max(level.maxL[bin], level.maxR[bin]))
            let lo = CGFloat(min(level.minL[bin], level.minR[bin]))
            let x = rect.minX + CGFloat(pixel)
            path.move(to: CGPoint(x: x, y: mid - hi * scale))
            path.addLine(to: CGPoint(x: x, y: mid - lo * scale))
        }
        context.stroke(path, with: .color(.green.opacity(0.9)), lineWidth: 1)
    }

    private func select(x: CGFloat, width: CGFloat) {
        if let song = hit(x, width: width) {
            model.selection = song.song.id
        }
    }

    private func hit(_ x: CGFloat, width: CGFloat) -> PlacedSong? {
        let laid = items
        let contentTotal = totalDuration(of: laid)
        let span = visibleSpan(for: contentTotal)
        let origin = WaveNavigation.clampedOrigin(viewState.origin, start: 0, end: contentTotal, span: span)
        let time = origin + span * Double(x) / Double(max(width, 1))
        for index in 1..<laid.count {
            let previous = laid[index - 1]
            let current = laid[index]
            let overlapEnd = previous.start + previous.duration
            if time >= current.start && time <= overlapEnd && overlapEnd > current.start {
                return previous
            }
        }
        return laid.last(where: { time >= $0.start && time <= $0.start + $0.duration })
    }
}

private struct PlacedSong {
    var song: SongItem
    var start: Double
    var duration: Double
}

final class TrainingDraft: ObservableObject {
    @Published var name = ""
}

@MainActor
struct TrainingPane: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    @StateObject private var draft = TrainingDraft()

    var body: some View {
        let counts = TrainingGate.confirmedCounts(model.trainingCatalog)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(lang.t("Egen lydmodell", "Personal Audio Model"))
                    .font(.headline)
                Spacer()
                Toggle(lang.t("Bruk egen modell i kun trommer", "Use personal model for drums-only"), isOn: Binding(
                    get: { model.drumThresholds.usePersonalModel },
                    set: { model.setUsePersonalModel($0) }
                ))
            }
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(model.trainingCatalog.labels, id: \.self) { label in
                        let count = counts[label] ?? 0
                        Text("\(label) \(count)/\(TrainingGate.confirmedPerLabel)")
                            .font(.caption)
                            .foregroundStyle(count >= TrainingGate.confirmedPerLabel ? Color.green : Color.secondary)
                    }
                }
            }
            HStack {
                TextField("Ny etikett", text: $draft.name)
                    .frame(maxWidth: 180)
                Button(lang.t("Legg til etikett", "Add Label")) {
                    model.addTrainingLabel(draft.name)
                    draft.name = ""
                }
                .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(lang.t("Tren på mine låter", "Train on My Songs")) { model.trainPersonalModel() }
                    .disabled(!TrainingGate.ready(model.trainingCatalog) || model.trainingBusy)
                if model.trainingBusy {
                    ProgressView(value: model.trainingProgress).frame(width: 120)
                    Button(lang.t("Avbryt", "Cancel"), action: model.cancelTraining)
                }
            }
            if !model.trainingNote.isEmpty {
                Text(model.trainingNote)
                    .font(.caption)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 6)
    }
}

@MainActor
struct SongWavePane: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var song: SongItem
    @ObservedObject var viewState: TimelineViewState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            canvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            Text(lang.t("Rull for å zoome ved pekeren. Dobbeltklikk viser hele. Mellomrom spiller eller pauser.", "Scroll to zoom at pointer. Double-click fits all. Space plays or pauses."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var bounds: (start: Double, end: Double) {
        model.contentBounds(from: song, to: nil)
    }

    private var barSeconds: Double? {
        song.analysis.map { $0.grid.period * 4 }
    }

    private var span: Double {
        let content = max(0.001, bounds.end - bounds.start)
        return WaveZoom.visibleSpan(
            content: content,
            zoom: viewState.zoom,
            minimumSpan: WaveZoom.minimumSpan(content: content, barSeconds: barSeconds)
        )
    }

    @ViewBuilder
    private var canvas: some View {
        if model.waveforms[song.id] == nil {
            HStack(spacing: 8) {
                ProgressView()
                Text(model.waveformBusy.isEmpty ? lang.t("Bølgeformen vises når filen er lest inn.", "Waveform appears once the file is loaded.") : lang.t("Regner ut bølgeformen…", "Computing waveform…"))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geo in
                let origin = WaveNavigation.clampedOrigin(viewState.origin, start: bounds.start, end: bounds.end, span: span)
                Canvas { context, size in
                    draw(context: context, size: size, origin: origin)
                }
                .drawingGroup()
                .overlay(LinearPlayheadOverlay(playheadState: model.playheadState, start: origin, span: span))
                .overlay(WaveMonitor(
                    onScroll: { event in
                        WaveNavigation.scroll(event, state: viewState, start: bounds.start, end: bounds.end, bar: barSeconds)
                    },
                    onMagnify: { magnification, fraction in
                        WaveNavigation.magnify(magnification, fraction: fraction, state: viewState, start: bounds.start, end: bounds.end, bar: barSeconds)
                    },
                    onClick: { point, width, _ in
                        let time = origin + span * Double(point.x) / Double(max(width, 1))
                        model.seekShown(from: song, to: nil, time: time)
                    },
                    onDoubleClick: { WaveNavigation.fit(viewState) },
                    onDragBegan: { pointer in
                        let headX = CGFloat((model.playhead - origin) / span) * pointer.width
                        if viewState.zoom <= 1.001 || abs(headX - pointer.start.x) <= 14 {
                            viewState.drag = .playhead
                            model.scrubbing = true
                            let time = origin + span * Double(pointer.point.x) / Double(max(pointer.width, 1))
                            model.previewScrub(soloSong: nil, time: min(max(bounds.start, time), bounds.end))
                        } else {
                            viewState.drag = .pan(origin)
                        }
                    },
                    onDragChanged: { pointer in
                        if case .playhead = viewState.drag {
                            let time = origin + span * Double(pointer.point.x) / Double(max(pointer.width, 1))
                            model.previewScrub(soloSong: nil, time: min(max(bounds.start, time), bounds.end))
                            return
                        }
                        guard case .pan(let start) = viewState.drag else { return }
                        let delta = -Double(pointer.translation.width) / Double(max(pointer.width, 1)) * span
                        viewState.origin = WaveZoom.pan(
                            origin: start,
                            delta: delta,
                            contentStart: bounds.start,
                            contentEnd: bounds.end,
                            span: span
                        )
                    },
                    onDragEnded: { pointer in
                        if case .playhead = viewState.drag {
                            model.scrubbing = false
                            let time = origin + span * Double(pointer.point.x) / Double(max(pointer.width, 1))
                            model.seekShown(from: song, to: nil, time: time)
                        }
                        viewState.drag = nil
                    },
                    toolTipAt: { _, _, _ in song.url.deletingPathExtension().lastPathComponent }
                ))
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    private func draw(context: GraphicsContext, size: CGSize, origin: Double) {
        let rect = CGRect(x: 0, y: 2, width: size.width, height: max(20, size.height - 4))
        if let wave = model.waveforms[song.id] {
            let pixels = max(1, Int(rect.width))
            if let level = wave.level(pixels: pixels, spanFrames: max(1, Int(span * wave.sampleRate))) {
                let mid = rect.midY
                let scale = rect.height * 0.47
                var path = Path()
                for pixel in stride(from: 0, to: pixels, by: 2) {
                    let time = origin + span * Double(pixel) / Double(pixels)
                    let frame = Int((time * wave.sampleRate).rounded())
                    let bin = frame / level.bucket
                    guard bin >= 0, bin < level.maxL.count else { continue }
                    let hi = CGFloat(max(level.maxL[bin], level.maxR[bin]))
                    let lo = CGFloat(min(level.minL[bin], level.minR[bin]))
                    let x = rect.minX + CGFloat(pixel)
                    path.move(to: CGPoint(x: x, y: mid - hi * scale))
                    path.addLine(to: CGPoint(x: x, y: mid - lo * scale))
                }
                context.stroke(path, with: .color(.green.opacity(0.9)), lineWidth: 1)
            }
        }
    }
}
/// Bryter mellom overgangsvisningen og avspillingsvisningen i den øverste bølgeformen.
@MainActor
struct TopWaveViewSwitch: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var from: SongItem
    var to: SongItem

    var body: some View {
        HStack(spacing: 8) {
            Picker(lang.t("Visning", "View"), selection: $model.wholeSongView) {
                Text(lang.t("Overgang", "Transition")).tag(false)
                Text(lang.t("Avspilling", "Playback")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
            .help(lang.t("Overgang viser overgangsvinduet. Avspilling viser hele låten som går ut og hele neste låt.", "Transition shows the transition window. Playback shows the entire outgoing and incoming songs."))
            Text(model.wholeSongView ? lang.t("Hele låten", "Full Song") : lang.t("Overgangsvinduet", "Transition Window"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Button(action: { model.useRGBWaveforms.toggle() }) {
                Text(model.useRGBWaveforms ? "RGB •" : "RGB")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(model.useRGBWaveforms ? Color.cyan.opacity(0.28) : Color.secondary.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .help(lang.t("3-bånds frekvensfarget bølgeform (blå = bass, grønn/gul = melodi, hvit/cyan = diskant)", "3-band frequency-colored waveform (blue = bass, green/yellow = melody, white/cyan = highs)"))
            Spacer(minLength: 0)
            Button(lang.t("Bruk markøren som sløyfestart", "Use Playhead as Loop Start")) {
                model.setLoopStartFromPlayhead(from: from, to: to)
            }
            .controlSize(.small)
            .disabled(from.analysis == nil)
            .help(lang.t("Setter sløyfestart til nærmeste slag ved den hvite markøren i låten som går ut (A).", "Sets loop start to the nearest beat at the white playhead in outgoing song (A)."))
        }
    }
}

/// Avspillingsvisning: hele låten som går ut (A) og hele neste låt (B), hver i sin egen filtid.
/// Klikk eller dra flytter markøren og avspillingen over hele låten: innenfor overgangslyden spilles
/// overgangen, og utenfor spilles kildelåten direkte i sin egen filtid.
@MainActor
struct SongPlaybackPane: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var from: SongItem
    var to: SongItem
    @ObservedObject var viewState: TimelineViewState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            canvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            Text(lang.t("Hele låten som går ut og hele neste låt. Farget felt er delen som er med i overgangen. Klikk eller dra markøren for å flytte avspillingen. Rull for å zoome · Dobbeltklikk viser hele.", "Full outgoing song and full next song. Shaded area is the part included in the transition. Click or drag the playhead to move playback. Scroll to zoom · Double-click fits all."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func duration(_ song: SongItem) -> Double {
        Double(song.audio.frameCount) / max(1, song.audio.sampleRate)
    }

    private var total: Double {
        max(1, duration(from), duration(to))
    }

    private var barSeconds: Double? {
        from.analysis.map { $0.grid.period * 4 }
    }

    private var span: Double {
        WaveZoom.visibleSpan(
            content: total,
            zoom: viewState.zoom,
            minimumSpan: WaveZoom.minimumSpan(content: total, barSeconds: barSeconds)
        )
    }

    private var timeline: TransitionTimeline? {
        model.timeline(from: from, to: to)
    }

    /// Hvor B starter i sin egen fil.
    private var bFile: Double {
        let entry = model.plan(from: from, to: to)?.entryBeat ?? 0
        return to.analysis?.grid.time(entry) ?? 0
    }

    private var bounds: (start: Double, end: Double) {
        model.contentBounds(from: from, to: to)
    }

    /// Filtid i A for en posisjon på overgangsklokken, eller nil når B høres.
    private func fileA(_ axis: Double) -> Double? {
        guard let timeline else { return axis }
        if axis >= timeline.bEntry { return nil }
        if axis < timeline.loopStart { return max(0, axis) }
        let length = max(0.05, timeline.loopLength)
        var phase = (axis - timeline.loopStart).truncatingRemainder(dividingBy: length)
        if phase < 0 { phase += length }
        return timeline.loopStart + phase
    }

    /// Filtid i B for en posisjon på overgangsklokken, eller nil før B kommer inn.
    private func fileB(_ axis: Double) -> Double? {
        guard let timeline else { return nil }
        guard axis >= timeline.bEntry else { return nil }
        return bFile + (axis - timeline.bEntry)
    }

    /// Overgangsklokken for en filtid i A, eller nil hvis stedet ikke spilles.
    private func axisA(_ file: Double) -> Double? {
        let b = bounds
        guard file >= b.start - 0.001 else { return nil }
        guard let timeline else {
            return file <= min(b.end, duration(from)) ? file : nil
        }
        let loopEnd = timeline.loopStart + max(0.05, timeline.loopLength)
        if file < timeline.loopStart {
            return file < timeline.bEntry ? file : nil
        }
        guard file <= loopEnd, file >= timeline.loopStart else { return nil }
        // Sløyfen gjentas: bruk første gjennomgang som ligger før B kommer inn.
        return file < timeline.bEntry ? file : nil
    }

    /// Overgangsklokken for en filtid i B, eller nil hvis stedet ikke spilles.
    private func axisB(_ file: Double) -> Double? {
        guard let timeline else { return nil }
        guard file >= bFile - 0.001 else { return nil }
        let axis = timeline.bEntry + (file - bFile)
        guard axis <= bounds.end else { return nil }
        return axis
    }

    private func laneIsB(_ y: CGFloat, height: CGFloat) -> Bool {
        y >= height / 2
    }

    private func seekTarget(
        at point: CGPoint,
        width: CGFloat,
        height: CGFloat,
        origin: Double
    ) -> (soloSong: SongItem?, time: Double) {
        let isB = laneIsB(point.y, height: height)
        let song = isB ? to : from
        let raw = origin + span * Double(point.x) / Double(max(width, 1))
        let file = min(max(0, raw), duration(song))
        if let axis = isB ? axisB(file) : axisA(file) {
            return (nil, axis)
        }
        return (song, file)
    }

    private func commitSeek(_ target: (soloSong: SongItem?, time: Double)) {
        if let solo = target.soloSong {
            model.seekSongFile(song: solo, time: target.time)
        } else {
            model.seekShown(from: from, to: to, time: target.time)
        }
    }

    private func isNearPlayhead(_ point: CGPoint, width: CGFloat, height: CGFloat, origin: Double) -> Bool {
        let isB = laneIsB(point.y, height: height)
        let fileTime: Double?
        if model.soloSongID == from.id {
            fileTime = isB ? nil : model.playhead
        } else if model.soloSongID == to.id {
            fileTime = isB ? model.playhead : nil
        } else {
            fileTime = isB ? fileB(model.playhead) : fileA(model.playhead)
        }
        guard let t = fileTime else { return false }
        let px = CGFloat((t - origin) / span) * width
        return abs(px - point.x) <= 14
    }

    @ViewBuilder
    private var canvas: some View {
        if model.waveforms[from.id] == nil || model.waveforms[to.id] == nil {
            HStack(spacing: 8) {
                ProgressView()
                Text(model.waveformBusy.isEmpty ? lang.t("Bølgeformen vises når begge filene er lest inn.", "Waveform appears once both files are loaded.") : lang.t("Regner ut bølgeformen…", "Computing waveform…"))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geo in
                let origin = WaveNavigation.clampedOrigin(viewState.origin, start: 0, end: total, span: span)
                Canvas { context, size in
                    draw(context: context, size: size, origin: origin)
                }
                .drawingGroup()
                .overlay(DualLanePlayheadOverlay(
                    playheadState: model.playheadState,
                    fromID: from.id,
                    toID: to.id,
                    fromDuration: duration(from),
                    toDuration: duration(to),
                    timeline: timeline,
                    bFile: bFile,
                    origin: origin,
                    span: span
                ))
                .overlay(WaveMonitor(
                    onScroll: { event in
                        WaveNavigation.scroll(event, state: viewState, start: 0, end: total, bar: barSeconds)
                    },
                    onMagnify: { magnification, fraction in
                        WaveNavigation.magnify(magnification, fraction: fraction, state: viewState, start: 0, end: total, bar: barSeconds)
                    },
                    onClick: { point, width, height in
                        commitSeek(seekTarget(at: point, width: width, height: height, origin: origin))
                    },
                    onDoubleClick: { WaveNavigation.fit(viewState) },
                    onDragBegan: { pointer in
                        if viewState.zoom <= 1.001 || isNearPlayhead(pointer.start, width: pointer.width, height: pointer.height, origin: origin) {
                            viewState.drag = .playhead
                            model.scrubbing = true
                            let target = seekTarget(at: pointer.point, width: pointer.width, height: pointer.height, origin: origin)
                            model.previewScrub(soloSong: target.soloSong?.id, time: target.time)
                        } else {
                            viewState.drag = .pan(origin)
                        }
                    },
                    onDragChanged: { pointer in
                        if case .playhead = viewState.drag {
                            let target = seekTarget(at: pointer.point, width: pointer.width, height: pointer.height, origin: origin)
                            model.previewScrub(soloSong: target.soloSong?.id, time: target.time)
                            return
                        }
                        guard case .pan(let start) = viewState.drag else { return }
                        let delta = -Double(pointer.translation.width) / Double(max(pointer.width, 1)) * span
                        viewState.origin = WaveZoom.pan(
                            origin: start,
                            delta: delta,
                            contentStart: 0,
                            contentEnd: total,
                            span: span
                        )
                    },
                    onDragEnded: { pointer in
                        if case .playhead = viewState.drag {
                            model.scrubbing = false
                            commitSeek(seekTarget(at: pointer.point, width: pointer.width, height: pointer.height, origin: origin))
                        }
                        viewState.drag = nil
                    },
                    toolTipAt: { point, _, height in
                        laneIsB(point.y, height: height)
                            ? to.url.deletingPathExtension().lastPathComponent
                            : from.url.deletingPathExtension().lastPathComponent
                    }
                ))
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    private func draw(context: GraphicsContext, size: CGSize, origin: Double) {
        let gap: CGFloat = 4
        let laneHeight = max(20, (size.height - gap) / 2)
        let aRect = CGRect(x: 0, y: 0, width: size.width, height: laneHeight)
        let bRect = CGRect(x: 0, y: laneHeight + gap, width: size.width, height: laneHeight)
        func x(_ time: Double) -> CGFloat { CGFloat((time - origin) / span) * size.width }

        context.fill(Path(aRect), with: .color(.green.opacity(0.08)))
        context.fill(Path(bRect), with: .color(.cyan.opacity(0.08)))

        // Delen av hver fil som er med i overgangslyden.
        let b = bounds
        if let timeline {
            let aFrom = max(0, b.start)
            let aTo = min(duration(from), timeline.loopStart + max(0.05, timeline.loopLength), timeline.bEntry)
            shade(context, aRect, x: x, from: aFrom, to: aTo, color: .orange)
            let bFrom = bFile
            let bTo = min(duration(to), bFile + (b.end - timeline.bEntry))
            shade(context, bRect, x: x, from: bFrom, to: bTo, color: .orange)
            marker(context, aRect, x: x(timeline.loopStart), color: .orange, label: lang.t("Sløyfe", "Loop"))
            marker(context, bRect, x: x(bFile), color: .cyan, label: "B inn")
            marker(context, bRect, x: x(bFile + (timeline.swap - timeline.bEntry)), color: .primary, label: "Bass")
        } else {
            shade(context, aRect, x: x, from: max(0, b.start), to: min(duration(from), b.end), color: .orange)
        }

        if let wave = model.waveforms[from.id] {
            stroke(context, aRect, wave, origin: origin)
        }
        if let wave = model.waveforms[to.id] {
            stroke(context, bRect, wave, origin: origin, color: .cyan)
        }

        pill(context, rect: aRect, text: "A · \(from.url.deletingPathExtension().lastPathComponent)", tint: .green)
        pill(context, rect: bRect, text: "B · \(to.url.deletingPathExtension().lastPathComponent)", tint: .cyan)

        // Playhead is drawn by DualLanePlayheadOverlay so 20 Hz ticks never redraw the waveforms.
    }

    private func shade(_ context: GraphicsContext, _ rect: CGRect, x: (Double) -> CGFloat, from: Double, to: Double, color: Color) {
        guard to > from else { return }
        let x0 = max(0, x(from))
        let x1 = min(rect.width, x(to))
        guard x1 > x0 else { return }
        let box = CGRect(x: x0, y: rect.minY, width: x1 - x0, height: rect.height)
        context.fill(Path(box), with: .color(color.opacity(0.16)))
    }

    private func marker(_ context: GraphicsContext, _ rect: CGRect, x: CGFloat, color: Color, label: String) {
        guard x >= 0, x <= rect.width else { return }
        var path = Path()
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addLine(to: CGPoint(x: x, y: rect.maxY))
        context.stroke(path, with: .color(color.opacity(0.8)), lineWidth: 1)
        context.draw(Text(label).font(.caption2), at: CGPoint(x: x + 3, y: rect.maxY - 3), anchor: .bottomLeading)
    }

    // Playhead helper moved to DualLanePlayheadOverlay.

    private func pill(_ context: GraphicsContext, rect: CGRect, text: String, tint: Color) {
        context.draw(
            Text(text).font(.caption).foregroundStyle(tint),
            at: CGPoint(x: rect.minX + 6, y: rect.minY + 4),
            anchor: .topLeading
        )
    }

    private func stroke(_ context: GraphicsContext, _ rect: CGRect, _ pyramid: WaveformPyramid, origin: Double, color: Color = .green) {
        let pixels = max(1, Int(rect.width))
        guard let level = pyramid.level(pixels: pixels, spanFrames: max(1, Int(span * pyramid.sampleRate))) else { return }
        let mid = rect.midY
        let scale = rect.height * 0.47
        var path = Path()
        for pixel in stride(from: 0, to: pixels, by: 2) {
            let time = origin + span * Double(pixel) / Double(pixels)
            let frame = Int((time * pyramid.sampleRate).rounded())
            let bin = frame / level.bucket
            guard bin >= 0, bin < level.maxL.count else { continue }
            let hi = CGFloat(max(level.maxL[bin], level.maxR[bin]))
            let lo = CGFloat(min(level.minL[bin], level.minR[bin]))
            let px = rect.minX + CGFloat(pixel)
            path.move(to: CGPoint(x: px, y: mid - hi * scale))
            path.addLine(to: CGPoint(x: px, y: mid - lo * scale))
        }
        context.stroke(path, with: .color(color.opacity(0.9)), lineWidth: 1)
    }
}

@MainActor
private struct LinearPlayheadOverlay: View {
    @ObservedObject var playheadState: PlayheadState
    var start: Double
    var span: Double

    var body: some View {
        Canvas { context, size in
            guard span > 0 else { return }
            let x = CGFloat((playheadState.position - start) / span) * size.width
            guard x >= -2, x <= size.width + 2 else { return }
            var head = Path()
            head.move(to: CGPoint(x: x, y: 0))
            head.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(head, with: .color(.white), lineWidth: 1.5)
        }
        .allowsHitTesting(false)
    }
}

@MainActor
private struct DualLanePlayheadOverlay: View {
    @ObservedObject var playheadState: PlayheadState
    var fromID: UUID
    var toID: UUID
    var fromDuration: Double
    var toDuration: Double
    var timeline: TransitionTimeline?
    var bFile: Double
    var origin: Double
    var span: Double

    var body: some View {
        Canvas { context, size in
            guard span > 0 else { return }
            let gap: CGFloat = 4
            let laneHeight = max(20, (size.height - gap) / 2)
            let aRect = CGRect(x: 0, y: 0, width: size.width, height: laneHeight)
            let bRect = CGRect(x: 0, y: laneHeight + gap, width: size.width, height: laneHeight)
            func x(_ time: Double) -> CGFloat { CGFloat((time - origin) / span) * size.width }

            let head = playheadState.position
            if playheadState.soloSongID == fromID {
                drawHead(context, aRect, x: x(min(max(0, head), fromDuration)))
            } else if playheadState.soloSongID == toID {
                drawHead(context, bRect, x: x(min(max(0, head), toDuration)))
            } else {
                if let file = fileA(head) {
                    drawHead(context, aRect, x: x(file))
                }
                if let file = fileB(head) {
                    drawHead(context, bRect, x: x(file))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func fileA(_ axis: Double) -> Double? {
        guard let timeline else { return axis }
        if axis >= timeline.bEntry { return nil }
        if axis < timeline.loopStart { return max(0, axis) }
        let length = max(0.05, timeline.loopLength)
        var phase = (axis - timeline.loopStart).truncatingRemainder(dividingBy: length)
        if phase < 0 { phase += length }
        return timeline.loopStart + phase
    }

    private func fileB(_ axis: Double) -> Double? {
        guard let timeline else { return nil }
        guard axis >= timeline.bEntry else { return nil }
        return bFile + (axis - timeline.bEntry)
    }

    private func drawHead(_ context: GraphicsContext, _ rect: CGRect, x: CGFloat) {
        guard x >= -1, x <= rect.width + 1 else { return }
        var path = Path()
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addLine(to: CGPoint(x: x, y: rect.maxY))
        context.stroke(path, with: .color(.white), lineWidth: 1.5)
        var handle = Path()
        handle.move(to: CGPoint(x: x - 5, y: rect.minY))
        handle.addLine(to: CGPoint(x: x + 5, y: rect.minY))
        handle.addLine(to: CGPoint(x: x, y: rect.minY + 7))
        handle.closeSubpath()
        context.fill(handle, with: .color(.white))
    }
}


/// Permanent thin mini-overview strip showing the full Song A and Song B RGB waveforms,
/// the current transition/loop region, and the zoomed viewport frame. Click or drag to pan/jump.
@MainActor
struct MiniOverviewStrip: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var from: SongItem
    var to: SongItem
    @ObservedObject var viewState: TimelineViewState

    var body: some View {
        let bounds = model.contentBounds(from: from, to: to)
        let totalSpan = max(0.001, bounds.end - bounds.start)
        let visSpan = totalSpan / max(1, viewState.zoom)
        let visStart = WaveNavigation.clampedOrigin(viewState.origin, start: bounds.start, end: bounds.end, span: visSpan)
        let timeline = model.timeline(from: from, to: to)
        let durA = Double(from.audio.frameCount) / max(1, from.audio.sampleRate)
        let durB = Double(to.audio.frameCount) / max(1, to.audio.sampleRate)

        GeometryReader { geo in
            Canvas { context, size in
                let half = size.height / 2
                let rectA = CGRect(x: 0, y: 1, width: size.width, height: half - 2)
                let rectB = CGRect(x: 0, y: half + 1, width: size.width, height: half - 2)
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color.black.opacity(0.22)))

                if let waveA = model.waveforms[from.id] {
                    drawMiniWave(context: context, rect: rectA, wave: waveA, rgb: model.useRGBWaveforms ? model.rgbWaveforms[from.id] : nil, duration: durA, fallback: .green)
                }
                if let waveB = model.waveforms[to.id] {
                    drawMiniWave(context: context, rect: rectB, wave: waveB, rgb: model.useRGBWaveforms ? model.rgbWaveforms[to.id] : nil, duration: durB, fallback: .cyan)
                }

                // Highlight current loop region on Song A
                if let tl = timeline, durA > 0 {
                    let lx0 = CGFloat(max(0, min(1, tl.loopStart / durA))) * size.width
                    let lx1 = CGFloat(max(0, min(1, (tl.loopStart + tl.loopLength) / durA))) * size.width
                    let loopRect = CGRect(x: lx0, y: 1, width: max(3, lx1 - lx0), height: half - 2)
                    context.fill(Path(loopRect), with: .color(.orange.opacity(0.42)))
                }

                // Bright translucent viewport frame mapped across contentBounds
                let vx0 = CGFloat((visStart - bounds.start) / totalSpan) * size.width
                let vw = max(8, CGFloat(visSpan / totalSpan) * size.width)
                let vpRect = CGRect(x: vx0, y: 1, width: min(size.width - vx0, vw), height: size.height - 2)
                context.fill(Path(vpRect), with: .color(.white.opacity(0.14)))
                context.stroke(Path(roundedRect: vpRect, cornerRadius: 2), with: .color(.white.opacity(0.85)), lineWidth: 1.3)
            }
            .drawingGroup()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let frac = max(0, min(1, Double(value.location.x / max(1, geo.size.width))))
                        let center = bounds.start + frac * totalSpan
                        viewState.origin = WaveNavigation.clampedOrigin(center - visSpan / 2, start: bounds.start, end: bounds.end, span: visSpan)
                    }
            )
        }
        .frame(height: 38)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .help(lang.t("Mini-oversikt: klikk eller dra for å hoppe eller panorere i bølgeformen", "Mini overview: click or drag to jump or pan in the waveform"))
    }

    private func drawMiniWave(
        context: GraphicsContext,
        rect: CGRect,
        wave: WaveformPyramid,
        rgb: RGBWaveformPyramid?,
        duration: Double,
        fallback: Color
    ) {
        let pixels = max(1, Int(rect.width))
        let totalFrames = max(1, Int((duration * wave.sampleRate).rounded()))
        guard duration > 0,
              let level = wave.level(pixels: pixels, spanFrames: totalFrames) else { return }
        let rgbLevel = rgb?.level(pixels: pixels, spanFrames: totalFrames)
        let mid = rect.midY
        let scale = rect.height * 0.46
        if let rgbLevel {
            var paths = Array(repeating: Path(), count: 3)
            let cols: [Color] = [
                Color(red: 0.24, green: 0.50, blue: 1.00).opacity(0.85),
                Color(red: 0.30, green: 0.85, blue: 0.48).opacity(0.85),
                Color(red: 0.78, green: 0.96, blue: 1.00).opacity(0.88)
            ]
            for px in stride(from: 0, to: pixels, by: 2) {
                let frame = Int((Double(px) / Double(pixels) * Double(totalFrames)).rounded())
                let bin = frame / level.bucket
                guard bin >= 0, bin < level.maxL.count else { continue }
                let hi = CGFloat(max(level.maxL[bin], level.maxR[bin]))
                let lo = CGFloat(min(level.minL[bin], level.minR[bin]))
                let x = rect.minX + CGFloat(px)
                let rBin = frame / rgbLevel.bucket
                let idx: Int
                if rBin >= 0 && rBin < rgbLevel.count {
                    let bL = rgbLevel.low[rBin], bM = rgbLevel.mid[rBin], bH = rgbLevel.high[rBin]
                    idx = (bH >= bL && bH >= bM) ? 2 : (bL >= bM ? 0 : 1)
                } else { idx = 1 }
                paths[idx].move(to: CGPoint(x: x, y: mid - hi * scale))
                paths[idx].addLine(to: CGPoint(x: x, y: mid - lo * scale))
            }
            for i in 0..<3 where !paths[i].isEmpty {
                context.stroke(paths[i], with: .color(cols[i]), lineWidth: 1)
            }
            return
        }
        var p = Path()
        for px in stride(from: 0, to: pixels, by: 2) {
            let frame = Int((Double(px) / Double(pixels) * Double(totalFrames)).rounded())
            let bin = frame / level.bucket
            guard bin >= 0, bin < level.maxL.count else { continue }
            let hi = CGFloat(max(level.maxL[bin], level.maxR[bin]))
            let lo = CGFloat(min(level.minL[bin], level.minR[bin]))
            let x = rect.minX + CGFloat(px)
            p.move(to: CGPoint(x: x, y: mid - hi * scale))
            p.addLine(to: CGPoint(x: x, y: mid - lo * scale))
        }
        context.stroke(p, with: .color(fallback.opacity(0.75)), lineWidth: 1)
    }
}

@MainActor
private struct TimelineCountdownPill: View {
    @ObservedObject private var lang = LanguageStore.shared
    @ObservedObject var playheadState: PlayheadState
    var playing: Bool
    var timeline: TransitionTimeline?
    var barSeconds: Double

    var body: some View {
        if playing, let tl = timeline, barSeconds > 0.1, let text = countdownText(tl) {
            HStack(spacing: 5) {
                Image(systemName: "metronome.fill")
                    .font(.caption2)
                Text(text)
                    .font(.caption2.weight(.semibold).monospacedDigit())
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 1))
            .padding(8)
        }
    }

    private func countdownText(_ tl: TransitionTimeline) -> String? {
        let pos = playheadState.position
        if pos < tl.loopStart {
            let bars = max(1, Int(ceil((tl.loopStart - pos) / barSeconds)))
            return bars == 1 ? lang.t("1 takt til sløyfe", "1 bar to loop") : lang.t("\(bars) takter til sløyfe", "\(bars) bars to loop")
        }
        if pos < tl.cutEnd {
            let bars = max(1, Int(ceil((tl.cutEnd - pos) / barSeconds)))
            return bars == 1 ? lang.t("1 takt til kutt", "1 bar to cut") : lang.t("\(bars) takter til kutt", "\(bars) bars to cut")
        }
        return nil
    }
}

#endif
