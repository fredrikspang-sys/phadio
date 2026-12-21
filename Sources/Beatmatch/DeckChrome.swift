#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import BeatmatchEngine

final class HoverState: ObservableObject {
    @Published var hovering = false
}

@MainActor
struct IconButton: View {
    var systemName: String
    var help: String
    var active = false
    var enabled = true
    var size: CGFloat = 28
    var action: () -> Void
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size <= 26 ? 12 : 13, weight: .semibold))
                .frame(width: size, height: size)
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(enabled ? 0.92 : 0.35))
                .background(
                    Color.white.opacity(active ? 0.16 : (hover.hovering && enabled ? 0.12 : 0.05)),
                    in: RoundedRectangle(cornerRadius: 6)
                )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(help)
        .onHover { hover.hovering = $0 }
    }
}

@MainActor
struct TransportBar: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var from: SongItem
    var to: SongItem?
    @ObservedObject var viewState: TimelineViewState
    /// Zoom-området når visningen ikke følger contentBounds (avspillingsvisningen).
    var zoomBounds: (start: Double, end: Double)? = nil

    var body: some View {
        let bounds = zoomBounds ?? model.contentBounds(from: from, to: to)
        let bar = from.analysis.map { $0.grid.period * 4 }
        let upper = WaveNavigation.upper(start: bounds.start, end: bounds.end, bar: bar)
        VStack(alignment: .leading, spacing: 3) {
            Text(lang.t("AVSPILLING", "PLAYBACK"))
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.5)
            HStack(spacing: 3) {
                IconButton(systemName: "backward.end.fill", help: lang.t("Til starten", "To Start"), size: 26) {
                    model.jumpShown(from: from, to: to, toEnd: false)
                }
                IconButton(systemName: "gobackward.10", help: lang.t("10 sekunder tilbake", "Back 10 seconds"), size: 26) {
                    model.skipShown(from: from, to: to, by: -10)
                }
                IconButton(systemName: "backward.fill", help: lang.t("Forrige overgang", "Previous transition"), enabled: canStep(-1), size: 26) {
                    model.selectRelative(-1)
                }
                let isPlaying = model.playing && !model.playbackPaused
                let waiting = !isPlaying && (model.busyActivity?.blocksPlayback ?? false)
                IconButton(
                    systemName: isPlaying ? "pause.fill" : "play.fill",
                    help: isPlaying ? lang.t("Pause", "Pause") : (waiting ? lang.t("Venter på beregning…", "Waiting for calculation…") : lang.t("Spill", "Play")),
                    active: isPlaying,
                    enabled: !waiting,
                    size: 26
                ) {
                    model.togglePlayback(from: from, to: to)
                }
                .overlay {
                    if waiting { ProgressView().controlSize(.mini).allowsHitTesting(false) }
                }
                IconButton(systemName: "stop.fill", help: lang.t("Stopp", "Stop"), size: 26) {
                    model.stopShown(from: from, to: to)
                }
                IconButton(systemName: "forward.fill", help: lang.t("Neste overgang", "Next transition"), enabled: canStep(1), size: 26) {
                    model.selectRelative(1)
                }
                IconButton(systemName: "goforward.10", help: lang.t("10 sekunder frem", "Forward 10 seconds"), size: 26) {
                    model.skipShown(from: from, to: to, by: 10)
                }
                IconButton(systemName: "forward.end.fill", help: lang.t("Til slutten", "To End"), size: 26) {
                    model.jumpShown(from: from, to: to, toEnd: true)
                }
                IconButton(systemName: "repeat", help: lang.t("Gjenta", "Loop"), active: model.loopPlayback, size: 26) {
                    model.loopPlayback.toggle()
                }
                IconButton(systemName: "arrow.down.right.and.arrow.up.left", help: lang.t("Vis hele", "Fit all"), size: 26) {
                    WaveNavigation.fit(viewState)
                }
                if let to {
                    IconButton(systemName: "scissors", help: lang.t("Hopp til 2 takter før kuttet", "Jump to 2 bars before cut"), enabled: model.timeline(from: from, to: to) != nil, size: 26) {
                        model.jumpToCut(from: from, to: to)
                    }
                    Picker("", selection: $model.monitorSolo) {
                        ForEach(PlaylistModel.MonitorSolo.allCases) { mode in
                            Text(mode.localizedLabel).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 112)
                    .padding(.leading, 4)
                    .help(lang.t("Lytt til full miks, bare A-låten eller bare B-låten gjennom samme overgangsklokke", "Monitor full mix, outgoing A only, or incoming B only through the same transition clock"))
                }
                MixerRotaryKnob(
                    title: "Zoom",
                    value: Binding(
                        get: { min(upper, max(1, viewState.zoom)) },
                        set: { WaveNavigation.setZoom($0, state: viewState, start: bounds.start, end: bounds.end, bar: bar) }
                    ),
                    range: 1...upper,
                    defaultValue: 1,
                    format: "%.1f×",
                    accent: .accentColor,
                    diameter: 26,
                    compactInline: true,
                    helpText: lang.t("Tidslinje-zoom", "Timeline zoom")
                )
                .padding(.leading, 4)
            }
        }
    }

    private func canStep(_ delta: Int) -> Bool {
        guard let index = model.songs.firstIndex(where: { $0.id == from.id }) else { return false }
        return model.songs.indices.contains(index + delta)
    }
}

struct ScrollEvent {
    var deltaX: CGFloat
    var deltaY: CGFloat
    var precise: Bool
    var shift: Bool
    var fraction: CGFloat
    var width: CGFloat
}

struct WavePointer {
    var point: CGPoint
    var start: CGPoint
    var translation: CGSize
    var width: CGFloat
    var height: CGFloat
}

enum WaveNavigation {
    static func upper(start: Double, end: Double, bar: Double?) -> Double {
        let content = max(0.001, end - start)
        let floor = max(0.001, WaveZoom.minimumSpan(content: content, barSeconds: bar))
        return max(1.01, content / floor)
    }

    static func clampedOrigin(_ origin: Double?, start: Double, end: Double, span: Double) -> Double {
        WaveZoom.pan(origin: origin ?? start, delta: 0, contentStart: start, contentEnd: end, span: span)
    }

    static func fit(_ state: TimelineViewState) {
        state.zoom = 1
        state.origin = nil
    }

    static func scroll(_ event: ScrollEvent, state: TimelineViewState, start: Double, end: Double, bar: Double?) {
        if abs(event.deltaX) < 0.01 && abs(event.deltaY) < 0.01 { return }
        let content = max(0.001, end - start)
        let floor = WaveZoom.minimumSpan(content: content, barSeconds: bar)
        let span = WaveZoom.visibleSpan(content: content, zoom: state.zoom, minimumSpan: floor)
        let origin = clampedOrigin(state.origin, start: start, end: end, span: span)
        if let axis = panAxis(event) {
            let pixels = event.precise ? axis : axis * 48
            let delta = -Double(pixels) / Double(max(event.width, 1)) * span
            state.origin = WaveZoom.pan(origin: origin, delta: delta, contentStart: start, contentEnd: end, span: span)
            return
        }
        let factor: Double
        if event.precise {
            factor = exp(Double(event.deltaY) * 0.012)
        } else if event.deltaY == 0 {
            factor = 1
        } else {
            factor = exp((event.deltaY > 0 ? 1 : -1) * 0.12)
        }
        let next = WaveZoom.zoomAnchored(
            zoom: state.zoom,
            origin: origin,
            contentStart: start,
            contentEnd: end,
            minimumSpan: floor,
            factor: factor,
            anchorFraction: Double(event.fraction)
        )
        state.zoom = next.zoom
        state.origin = next.origin
    }

    static func magnify(_ magnification: CGFloat, fraction: CGFloat, state: TimelineViewState, start: Double, end: Double, bar: Double?) {
        let delta = Double(magnification)
        if abs(delta) < 0.0001 { return }
        let content = max(0.001, end - start)
        let floor = WaveZoom.minimumSpan(content: content, barSeconds: bar)
        let span = WaveZoom.visibleSpan(content: content, zoom: state.zoom, minimumSpan: floor)
        let origin = clampedOrigin(state.origin, start: start, end: end, span: span)
        let next = WaveZoom.zoomAnchored(
            zoom: state.zoom,
            origin: origin,
            contentStart: start,
            contentEnd: end,
            minimumSpan: floor,
            factor: min(4, max(0.25, 1 + delta)),
            anchorFraction: Double(min(1, max(0, fraction)))
        )
        state.zoom = next.zoom
        state.origin = next.origin
    }

    static func setZoom(_ zoom: Double, state: TimelineViewState, start: Double, end: Double, bar: Double?) {
        let content = max(0.001, end - start)
        let floor = WaveZoom.minimumSpan(content: content, barSeconds: bar)
        let span = WaveZoom.visibleSpan(content: content, zoom: state.zoom, minimumSpan: floor)
        let origin = clampedOrigin(state.origin, start: start, end: end, span: span)
        let current = max(state.zoom, 0.001)
        let next = WaveZoom.zoomAnchored(
            zoom: current,
            origin: origin,
            contentStart: start,
            contentEnd: end,
            minimumSpan: floor,
            factor: zoom / current,
            anchorFraction: 0.5
        )
        state.zoom = next.zoom
        state.origin = next.origin
    }

    private static func panAxis(_ event: ScrollEvent) -> CGFloat? {
        let dx = event.deltaX
        let dy = event.deltaY
        if event.shift {
            return abs(dx) >= abs(dy) ? dx : dy
        }
        if abs(dx) > abs(dy) * 1.15 && abs(dx) > 0.01 { return dx }
        if abs(dy) < 0.01 && abs(dx) > 0.01 { return dx }
        return nil
    }
}

func waveCaption(_ name: String, width: CGFloat) -> String {
    let maxChars = max(0, Int((width - 8) / 6.4))
    if maxChars <= 0 { return "" }
    if name.count <= maxChars { return name }
    if maxChars == 1 { return "…" }
    return String(name.prefix(maxChars - 1)) + "…"
}

final class SplitState: ObservableObject {
    @Published var waveformHeight: Double
    @Published var dragging = false
    private var dragOrigin: Double = 0

    init() {
        let saved = UserDefaults.standard.double(forKey: "Beatmatch.waveformHeight")
        waveformHeight = saved >= 200 ? saved : 480
    }

    func clamped(total: CGFloat) -> CGFloat {
        let room = Double(max(total - 6, 1))
        let lower = min(280, room * 0.45)
        let upper = max(lower, room - 120)
        return CGFloat(min(max(lower, waveformHeight), upper))
    }

    func begin(total: CGFloat) {
        guard !dragging else { return }
        dragging = true
        dragOrigin = Double(clamped(total: total))
    }

    func drag(by delta: CGFloat, total: CGFloat) {
        waveformHeight = dragOrigin + Double(delta)
        waveformHeight = Double(clamped(total: total))
    }

    func end() {
        dragging = false
        UserDefaults.standard.set(waveformHeight, forKey: "Beatmatch.waveformHeight")
    }
}

@MainActor
struct SplitDivider: View {
    @ObservedObject var split: SplitState
    @ObservedObject private var lang = LanguageStore.shared
    var total: CGFloat

    var body: some View {
        Color.white.opacity(split.dragging ? 0.34 : 0.16)
            .frame(height: 6)
            .frame(maxWidth: .infinity)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        split.begin(total: total)
                        split.drag(by: value.translation.height, total: total)
                    }
                    .onEnded { _ in
                        split.end()
                    }
            )
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
            }
            .help(L("Dra for å endre høyden på bølgeformene", "Drag to resize waveform height"))
            .accessibilityLabel(L("Høyde på bølgeformene", "Waveform height"))
    }
}

@MainActor
struct WaveMonitor: NSViewRepresentable {
    var onScroll: (ScrollEvent) -> Void
    var onMagnify: (CGFloat, CGFloat) -> Void
    var onClick: (CGPoint, CGFloat, CGFloat) -> Void
    var onDoubleClick: () -> Void
    var onDoubleClickAt: ((CGPoint, CGFloat, CGFloat) -> Bool)? = nil
    var onDragBegan: (WavePointer) -> Void
    var onDragChanged: (WavePointer) -> Void
    var onDragEnded: (WavePointer) -> Void
    var toolTipAt: (CGPoint, CGFloat, CGFloat) -> String?
    var cursorAt: ((CGPoint, CGFloat, CGFloat) -> NSCursor?)? = nil

    func makeNSView(context: Context) -> WaveView {
        let view = WaveView()
        apply(view)
        view.installMonitor()
        return view
    }

    func updateNSView(_ nsView: WaveView, context: Context) {
        apply(nsView)
        nsView.installMonitor()
    }

    private func apply(_ view: WaveView) {
        view.onScroll = onScroll
        view.onMagnify = onMagnify
        view.onClick = onClick
        view.onDoubleClick = onDoubleClick
        view.onDoubleClickAt = onDoubleClickAt
        view.onDragBegan = onDragBegan
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
        view.toolTipAt = toolTipAt
        view.cursorAt = cursorAt
    }
}

final class WaveView: NSView {
    var onScroll: ((ScrollEvent) -> Void)?
    var onMagnify: ((CGFloat, CGFloat) -> Void)?
    var onClick: ((CGPoint, CGFloat, CGFloat) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onDoubleClickAt: ((CGPoint, CGFloat, CGFloat) -> Bool)?
    var onDragBegan: ((WavePointer) -> Void)?
    var onDragChanged: ((WavePointer) -> Void)?
    var onDragEnded: ((WavePointer) -> Void)?
    var toolTipAt: ((CGPoint, CGFloat, CGFloat) -> String?)?
    var cursorAt: ((CGPoint, CGFloat, CGFloat) -> NSCursor?)?
    private var monitor: Any?
    private var tracking: NSTrackingArea?
    private var down: CGPoint?
    private var dragged = false
    private var suppress = false
    private let clicks = ClickGate()
    private let relay = WaveRelay()

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installMonitor()
        ensureTracking()
    }

    override func layout() {
        super.layout()
        ensureTracking()
    }

    func installMonitor() {
        relay.view = self
        guard monitor == nil else { return }
        let relay = relay
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { event in
            relay.handle(event)
        }
    }

    deinit {
        clicks.cancel()
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func handleMonitor(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window else { return event }
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else { return event }
        let fraction = bounds.width > 1 ? local.x / bounds.width : 0.5
        if event.type == .magnify {
            guard abs(event.magnification) > 0.0001 else { return event }
            onMagnify?(event.magnification, fraction)
            return nil
        }
        let scroll = ScrollEvent(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas,
            shift: event.modifierFlags.contains(.shift),
            fraction: fraction,
            width: bounds.width
        )
        if abs(scroll.deltaX) < 0.01 && abs(scroll.deltaY) < 0.01 { return event }
        onScroll?(scroll)
        return nil
    }

    override func mouseMoved(with event: NSEvent) {
        let point = location(of: event)
        toolTip = toolTipAt?(point, bounds.width, bounds.height)
        if let custom = cursorAt?(point, bounds.width, bounds.height) {
            custom.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        let point = location(of: event)
        if event.clickCount >= 2 {
            clicks.cancel()
            suppress = true
            dragged = false
            down = nil
            if onDoubleClickAt?(point, bounds.width, bounds.height) != true {
                onDoubleClick?()
            }
            return
        }
        suppress = false
        down = point
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !suppress, let down else { return }
        let point = location(of: event)
        let translation = CGSize(width: point.x - down.x, height: point.y - down.y)
        let moved = (translation.width * translation.width + translation.height * translation.height).squareRoot()
        if !dragged {
            if moved < 4 { return }
            dragged = true
            clicks.cancel()
            onDragBegan?(pointer(point, start: down, translation: translation))
        }
        onDragChanged?(pointer(point, start: down, translation: translation))
    }

    override func mouseUp(with event: NSEvent) {
        if suppress {
            suppress = false
            return
        }
        let point = location(of: event)
        let start = down ?? point
        let translation = CGSize(width: point.x - start.x, height: point.y - start.y)
        let wasDrag = dragged
        dragged = false
        down = nil
        if wasDrag {
            onDragEnded?(pointer(point, start: start, translation: translation))
            return
        }
        let fire = onClick
        let width = bounds.width
        let height = bounds.height
        clicks.schedule(point: point, width: width, height: height, fire: fire)
    }

    private func pointer(_ point: CGPoint, start: CGPoint, translation: CGSize) -> WavePointer {
        WavePointer(point: point, start: start, translation: translation, width: bounds.width, height: bounds.height)
    }

    private func location(of event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func ensureTracking() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }
}

final class ClickGate: @unchecked Sendable {
    private var serial = 0
    private var pending: ((CGPoint, CGFloat, CGFloat) -> Void)?

    func cancel() { serial += 1 }

    func schedule(point: CGPoint, width: CGFloat, height: CGFloat, fire: ((CGPoint, CGFloat, CGFloat) -> Void)?) {
        pending = fire
        serial += 1
        let serial = serial
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval) {
            guard serial == self.serial else { return }
            self.pending?(point, width, height)
        }
    }
}

final class WaveRelay: @unchecked Sendable {
    weak var view: WaveView?
    func handle(_ event: NSEvent) -> NSEvent? {
        view?.handleMonitor(event) ?? event
    }
}

@MainActor
struct KeyMonitor: NSViewRepresentable {
    var onSpace: () -> Void

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        view.onSpace = onSpace
        view.installMonitor()
        return view
    }

    func updateNSView(_ nsView: KeyView, context: Context) {
        nsView.onSpace = onSpace
        nsView.installMonitor()
    }
}

final class KeyView: NSView {
    var onSpace: (() -> Void)?
    private var monitor: Any?
    private let relay = KeyRelay()

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func installMonitor() {
        relay.view = self
        guard monitor == nil else { return }
        let relay = relay
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            relay.handle(event)
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func handleKey(_ event: NSEvent) -> NSEvent? {
        let space = event.keyCode == 49 || event.charactersIgnoringModifiers == " "
        guard space else { return event }
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) || event.modifierFlags.contains(.control) {
            return event
        }
        if let responder = event.window?.firstResponder {
            let name = NSStringFromClass(type(of: responder))
            if name.contains("Text") || name.contains("Button") { return event }
        }
        onSpace?()
        return nil
    }
}

final class KeyRelay: @unchecked Sendable {
    weak var view: KeyView?
    func handle(_ event: NSEvent) -> NSEvent? {
        view?.handleKey(event) ?? event
    }
}
#endif
