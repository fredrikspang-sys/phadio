#if os(macOS)
import SwiftUI
import BeatmatchEngine

final class RotaryDragState: ObservableObject {
    @Published var isDragging = false
    @Published var isHovering = false
    var startValue: Double? = nil
}

@MainActor
struct MixerRotaryKnob: View {
    var title: String
    var value: Binding<Double>
    var range: ClosedRange<Double>
    var step: Double? = nil
    var defaultValue: Double
    var format: String
    var accent: Color = .accentColor
    var diameter: CGFloat = 44
    var compactInline: Bool = false
    var isEnabled: Bool = true
    var isManualOverride: Bool = false
    var valueOverrideText: String? = nil
    var helpText: String? = nil
    var onReset: (() -> Void)? = nil
    var onEditingChanged: ((Bool) -> Void)? = nil

    @StateObject private var drag = RotaryDragState()
    @ObservedObject private var lang = LanguageStore.shared

    private static let startAngleDeg: Double = 135.0
    private static let sweepDeg: Double = 270.0
    private static let dragPixelsForFullSweep: Double = 150.0

    private var span: Double {
        max(1e-9, range.upperBound - range.lowerBound)
    }

    private var clampedValue: Double {
        min(range.upperBound, max(range.lowerBound, value.wrappedValue))
    }

    private var normalized: Double {
        (clampedValue - range.lowerBound) / span
    }

    private var isBipolar: Bool {
        range.lowerBound < 0 && range.upperBound > 0
    }

    private var zeroNormalized: Double {
        (0.0 - range.lowerBound) / span
    }

    private var formattedValue: String {
        valueOverrideText ?? String(format: format, clampedValue)
    }

    private var tooltip: String {
        let base = helpText ?? title
        if !isEnabled {
            return base
        }
        let resetHint = onReset != nil
            ? lang.t("Dobbeltklikk for auto.", "Double-click for auto.")
            : lang.t("Dobbeltklikk for standardverdi.", "Double-click for default.")
        return lang.t(
            "\(base) (\(formattedValue)). Dra opp/ned for å justere · \(resetHint)",
            "\(base) (\(formattedValue)). Drag up/down to adjust · \(resetHint)"
        )
    }

    var body: some View {
        Group {
            if compactInline {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    dial
                    Text(formattedValue)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 36, alignment: .leading)
                }
            } else {
                VStack(spacing: 3) {
                    HStack(spacing: 3) {
                        if isManualOverride && isEnabled {
                            Circle()
                                .fill(accent)
                                .frame(width: 4, height: 4)
                        }
                        Text(title)
                            .font(.caption2.weight(isManualOverride && isEnabled ? .semibold : .medium))
                            .foregroundStyle(drag.isDragging ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    dial
                    Text(formattedValue)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(
                            !isEnabled
                                ? Color.secondary.opacity(0.75)
                                : (drag.isDragging || isManualOverride ? accent : Color.primary.opacity(0.85))
                        )
                        .lineLimit(1)
                }
                .frame(minWidth: max(48, diameter + 14))
            }
        }
        .opacity(isEnabled ? 1.0 : 0.42)
        .help(tooltip)
        .accessibilityLabel(title)
        .accessibilityValue(formattedValue)
    }

    private var dial: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let outerRadius = min(size.width, size.height) * 0.5
            let trackRadius = outerRadius - 3.0
            let bodyRadius = max(6.0, outerRadius - 7.0)
            let lineWidth: CGFloat = compactInline ? 2.5 : 3.2

            // Background 270° track
            var track = Path()
            track.addArc(
                center: center,
                radius: trackRadius,
                startAngle: .degrees(Self.startAngleDeg),
                endAngle: .degrees(Self.startAngleDeg + Self.sweepDeg),
                clockwise: false
            )
            context.stroke(
                track,
                with: .color(Color.primary.opacity(0.16)),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
            )

            // Zero detent tick for bipolar knobs
            if isBipolar {
                let zDeg = Self.startAngleDeg + zeroNormalized * Self.sweepDeg
                let zRad = zDeg * .pi / 180.0
                let p1 = CGPoint(
                    x: center.x + CGFloat(cos(zRad)) * (trackRadius - 2.0),
                    y: center.y + CGFloat(sin(zRad)) * (trackRadius - 2.0)
                )
                let p2 = CGPoint(
                    x: center.x + CGFloat(cos(zRad)) * (trackRadius + 2.5),
                    y: center.y + CGFloat(sin(zRad)) * (trackRadius + 2.5)
                )
                var tick = Path()
                tick.move(to: p1)
                tick.addLine(to: p2)
                context.stroke(tick, with: .color(Color.primary.opacity(0.45)), lineWidth: 1.2)
            }

            // Active value arc
            let currentDeg = Self.startAngleDeg + normalized * Self.sweepDeg
            if isEnabled {
                let arcStart: Double
                let arcEnd: Double
                if isBipolar {
                    let zDeg = Self.startAngleDeg + zeroNormalized * Self.sweepDeg
                    arcStart = min(zDeg, currentDeg)
                    arcEnd = max(zDeg, currentDeg)
                } else {
                    arcStart = Self.startAngleDeg
                    arcEnd = currentDeg
                }
                if arcEnd - arcStart > 0.5 {
                    var active = Path()
                    active.addArc(
                        center: center,
                        radius: trackRadius,
                        startAngle: .degrees(arcStart),
                        endAngle: .degrees(arcEnd),
                        clockwise: false
                    )
                    context.stroke(
                        active,
                        with: .color(accent.opacity(drag.isDragging ? 1.0 : 0.88)),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                }
            }

            // Dark rotary knob body
            let bodyRect = CGRect(
                x: center.x - bodyRadius,
                y: center.y - bodyRadius,
                width: bodyRadius * 2,
                height: bodyRadius * 2
            )
            let bodyPath = Path(ellipseIn: bodyRect)
            context.fill(
                bodyPath,
                with: .linearGradient(
                    Gradient(colors: [Color(white: 0.28), Color(white: 0.14)]),
                    startPoint: CGPoint(x: center.x, y: bodyRect.minY),
                    endPoint: CGPoint(x: center.x, y: bodyRect.maxY)
                )
            )
            context.stroke(
                bodyPath,
                with: .color(
                    drag.isDragging && isEnabled
                        ? accent.opacity(0.95)
                        : (drag.isHovering && isEnabled ? Color.white.opacity(0.42) : Color.white.opacity(0.18))
                ),
                lineWidth: drag.isDragging && isEnabled ? 1.5 : 1.0
            )

            // Indicator line + dot
            let rad = currentDeg * .pi / 180.0
            let innerR = bodyRadius * 0.28
            let outerR = bodyRadius * 0.82
            let pStart = CGPoint(
                x: center.x + CGFloat(cos(rad)) * innerR,
                y: center.y + CGFloat(sin(rad)) * innerR
            )
            let pEnd = CGPoint(
                x: center.x + CGFloat(cos(rad)) * outerR,
                y: center.y + CGFloat(sin(rad)) * outerR
            )
            var needle = Path()
            needle.move(to: pStart)
            needle.addLine(to: pEnd)
            context.stroke(
                needle,
                with: .color(.white.opacity(isEnabled ? 0.95 : 0.45)),
                style: StrokeStyle(lineWidth: compactInline ? 1.8 : 2.2, lineCap: .round)
            )
            let dotR: CGFloat = compactInline ? 1.4 : 1.8
            let dotRect = CGRect(x: pEnd.x - dotR, y: pEnd.y - dotR, width: dotR * 2, height: dotR * 2)
            context.fill(Path(ellipseIn: dotRect), with: .color(isEnabled ? accent : Color.secondary))
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle())
        .onHover { hovering in
            drag.isHovering = hovering
        }
        .onTapGesture(count: 2) {
            guard isEnabled else { return }
            if let onReset {
                onReset()
            } else {
                let reset = min(range.upperBound, max(range.lowerBound, defaultValue))
                value.wrappedValue = reset
            }
            onEditingChanged?(false)
        }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { gesture in
                    guard isEnabled else { return }
                    if drag.startValue == nil {
                        drag.startValue = clampedValue
                        drag.isDragging = true
                        onEditingChanged?(true)
                    }
                    let base = drag.startValue ?? clampedValue
                    let deltaFraction = Double(-gesture.translation.height) / Self.dragPixelsForFullSweep
                    var next = base + deltaFraction * span
                    if let step, step > 0 {
                        next = (next / step).rounded() * step
                    }
                    next = min(range.upperBound, max(range.lowerBound, next))
                    if abs(next - value.wrappedValue) > 1e-9 {
                        value.wrappedValue = next
                    }
                }
                .onEnded { _ in
                    guard isEnabled else { return }
                    drag.startValue = nil
                    drag.isDragging = false
                    onEditingChanged?(false)
                }
        )
    }
}

/// Pure, read-only snapshot of the engine's actual effective values for a transition pair.
/// Never mutates stored parameters; lets every rotary knob start at the real automatic value.
private struct EffectiveTransitionKnobs {
    var settings: TransitionParameters
    var plan: TransitionPlan?
    var measured: MixMeasurements?

    var effectiveRampBars: Double
    var tempoNote: String

    var isEchoOutActive: Bool
    var echoMaxOffsetBeats: Double
    var effectiveEchoOffset: Double
    var modeDescription: String

    var minBeat: Int
    var autoCutBeat: Int
    var effectiveCutBeat: Int
    var cutRange: ClosedRange<Double>
    var cutDisplayOverride: String?
    var cutIsManual: Bool

    var autoSwapBeat: Int
    var effectiveSwapBeat: Int
    var swapRange: ClosedRange<Double>
    var swapIsManual: Bool

    var effectiveLowHz: Double
    var effectiveHighHz: Double

    @MainActor
    static func resolve(model: PlaylistModel, from: SongItem, to: SongItem) -> EffectiveTransitionKnobs {
        let settings = model.settings(from: from, to: to)
        let plan = model.plan(from: from, to: to)
        let measured = model.measurements[model.pairKey(from, to)]

        let effectiveRampBars = plan.map { Double($0.rampBeats) / 4.0 } ?? Double(settings.rampBars)
        let tempoNote: String
        if let a = from.analysis, let b = to.analysis {
            let bpmA = 60.0 / a.grid.period
            let bpmB = 60.0 / b.grid.period
            let tm = TempoMatch.plan(periodA: a.grid.period, periodB: b.grid.period)
            if tm.splitActive {
                let midBPM = 60.0 / tm.overlapPeriod
                tempoNote = String(format: L("%.1f → %.1f BPM (delt bro ved %.1f BPM)", "%.1f → %.1f BPM (split bridge at %.1f BPM)"), bpmA, bpmB, midBPM)
            } else {
                tempoNote = String(format: "%.1f → %.1f BPM", bpmA, bpmB)
            }
        } else {
            tempoNote = L("analyserer tempo", "analysing tempo")
        }

        let isEchoOutActive = (plan?.melodicClashCut == true) && settings.aCutFinishBeat == nil && plan?.vocalGuard == nil
        let entryBeat = plan?.entryBeat ?? settings.bEntryBeat
        let autoSwapBeat = plan?.swapBeat ?? 16
        let echoMaxOffsetBeats: Double = {
            if let plan {
                return min(16.0, max(0.0, Double(plan.swapBeat - plan.entryBeat) - 0.1))
            }
            return 16.0
        }()
        let effectiveEchoOffset = min(max(settings.echoCutOffsetBeats, -8.0), echoMaxOffsetBeats)

        let modeDescription: String
        if let manualCut = settings.aCutFinishBeat {
            modeDescription = L("Manuelt kutt (slag \(manualCut))", "Manual cut (beat \(manualCut))")
        } else if isEchoOutActive {
            modeDescription = L("Echo-Out (melodikollisjon)", "Echo-Out (melodic clash)")
        } else if plan?.vocalGuard != nil {
            modeDescription = L("Vokalbeskyttelse", "Vocal Guard")
        } else if let pc = plan?.phraseCutoffBeat {
            modeDescription = L("Frasekutt (slag \(pc))", "Phrase cut (beat \(pc))")
        } else {
            modeDescription = L("Standard glidning", "Standard glide")
        }

        let minBeat = max(1, entryBeat + 1)
        let autoCutBeat = plan?.phraseCutoffBeat ?? plan?.cutEndBeat ?? 4
        let effectiveCutBeat = settings.aCutFinishBeat ?? autoCutBeat
        let cutMax = max(32, max(autoCutBeat, effectiveCutBeat) + 16)
        let cutRange = Double(minBeat)...Double(cutMax)
        let cutDisplayOverride: String?
        if settings.aCutFinishBeat == nil {
            if isEchoOutActive {
                cutDisplayOverride = L("Ekko", "Echo")
            } else if plan?.vocalGuard != nil {
                cutDisplayOverride = L("Vokal", "Vocal")
            } else {
                cutDisplayOverride = nil
            }
        } else {
            cutDisplayOverride = nil
        }

        let effectiveSwapBeat = settings.bassSwapBeat ?? autoSwapBeat
        let swapMax = max(64, max(autoSwapBeat, effectiveSwapBeat) + 32)
        let swapRange = Double(minBeat)...Double(swapMax)

        let effectiveLowHz = min(settings.lowHz, settings.highHz)
        let effectiveHighHz = max(settings.lowHz, settings.highHz)

        return EffectiveTransitionKnobs(
            settings: settings,
            plan: plan,
            measured: measured,
            effectiveRampBars: effectiveRampBars,
            tempoNote: tempoNote,
            isEchoOutActive: isEchoOutActive,
            echoMaxOffsetBeats: echoMaxOffsetBeats,
            effectiveEchoOffset: effectiveEchoOffset,
            modeDescription: modeDescription,
            minBeat: minBeat,
            autoCutBeat: autoCutBeat,
            effectiveCutBeat: effectiveCutBeat,
            cutRange: cutRange,
            cutDisplayOverride: cutDisplayOverride,
            cutIsManual: settings.aCutFinishBeat != nil,
            autoSwapBeat: autoSwapBeat,
            effectiveSwapBeat: effectiveSwapBeat,
            swapRange: swapRange,
            swapIsManual: settings.bassSwapBeat != nil,
            effectiveLowHz: effectiveLowHz,
            effectiveHighHz: effectiveHighHz
        )
    }
}

@MainActor
struct TopMixerBar: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var from: SongItem
    var to: SongItem?
    @ObservedObject var viewState: TimelineViewState
    var zoomBounds: (start: Double, end: Double)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 10) {
                TransportBar(
                    model: model,
                    from: from,
                    to: to,
                    viewState: viewState,
                    zoomBounds: zoomBounds
                )
                .fixedSize(horizontal: true, vertical: false)

                BusyPill(model: model)
                    .fixedSize()

                Spacer(minLength: 8)

                ViewThatFits(in: .horizontal) {
                    rightControls
                    ScrollView(.horizontal, showsIndicators: false) {
                        rightControls
                    }
                }
            }
            if !model.playbackError.isEmpty {
                Text(model.playbackError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.035))
    }

    @ViewBuilder
    private var rightControls: some View {
        HStack(alignment: .center, spacing: 8) {
            if let to {
                let eff = EffectiveTransitionKnobs.resolve(model: model, from: from, to: to)
                let defaults = TransitionParameters.v7

                knobGroup(title: lang.t("Overgang", "Transition")) {
                    MixerRotaryKnob(
                        title: lang.t("Rampe", "Ramp"),
                        value: rampBarsBinding(from: from, to: to, effective: eff),
                        range: 1...16,
                        step: 1,
                        defaultValue: Double(defaults.rampBars),
                        format: lang.t("%.0f takter", "%.0f bars"),
                        accent: .orange,
                        diameter: 34,
                        isManualOverride: eff.settings.rampBars != defaults.rampBars,
                        helpText: lang.t("Temporampe · \(eff.tempoNote)", "Tempo ramp · \(eff.tempoNote)"),
                        onReset: {
                            model.binding(from: from, to: to).wrappedValue.rampBars = defaults.rampBars
                        },
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    MixerRotaryKnob(
                        title: lang.t("Tidligst", "Earliest"),
                        value: Binding<Double>(
                            get: { Double(model.binding(from: from, to: to).wrappedValue.minLoopPositionPercent) },
                            set: { model.binding(from: from, to: to).wrappedValue.minLoopPositionPercent = min(100, max(0, Int(($0 / 5).rounded()) * 5)) }
                        ),
                        range: 0...100,
                        step: 5,
                        defaultValue: Double(defaults.minLoopPositionPercent),
                        format: "%.0f%%",
                        accent: .orange,
                        diameter: 34,
                        isManualOverride: eff.settings.minLoopPositionPercent != defaults.minLoopPositionPercent,
                        helpText: eff.settings.loopStartBeat != nil
                            ? lang.t("Tidligst overgang: \(eff.settings.minLoopPositionPercent) % · ignoreres nå fordi sløyfestart er satt manuelt", "Earliest transition: \(eff.settings.minLoopPositionPercent)% · ignored now because loop start is set manually")
                            : lang.t("Automatisk sløyfevalg starter ikke før \(eff.settings.minLoopPositionPercent) % av den utgående låten (manuell sløyfestart overstyrer; dobbeltklikk = 70 %)", "Automatic loop selection starts no earlier than \(eff.settings.minLoopPositionPercent)% of the outgoing song (manual loop start overrides; double-click = 70%)"),
                        onReset: {
                            model.binding(from: from, to: to).wrappedValue.minLoopPositionPercent = defaults.minLoopPositionPercent
                        },
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    .opacity(eff.settings.loopStartBeat != nil ? 0.45 : 1.0)
                    MixerRotaryKnob(
                        title: lang.t("Sløyfe", "Loop"),
                        value: loopBarsIndexBinding(from: from, to: to, effective: eff),
                        range: 0...3,
                        step: 1,
                        defaultValue: Double(Self.loopIndex(forBars: eff.plan?.loop?.bars ?? 2)),
                        format: "%.0f",
                        accent: .orange,
                        diameter: 34,
                        isManualOverride: eff.settings.loopDisabled == true || eff.settings.loopBars != nil || eff.settings.loopLengthBeats != nil,
                        valueOverrideText: {
                            if eff.settings.loopDisabled == true {
                                return lang.t("Av", "Off")
                            }
                            if let beats = eff.settings.loopLengthBeats, beats % 4 != 0 || ![1, 2, 4].contains(beats / 4) {
                                return lang.t("\(beats) sl", "\(beats) bt")
                            }
                            return Self.loopBarsText(Self.loopBarsValues[Self.loopIndex(forBars: eff.settings.loopBars ?? eff.plan?.loop?.bars ?? 2)])
                        }(),
                        helpText: eff.settings.loopDisabled == true
                            ? lang.t("Sløyfe av · rett overgang uten repetisjon (dobbeltklikk for Auto)", "Loop off · straight blend without repeating (double-click for Auto)")
                            : ((eff.settings.loopBars != nil || eff.settings.loopLengthBeats != nil)
                                ? lang.t("Manuell sløyfelengde (dobbeltklikk for Auto)", "Manual loop length (double-click for Auto)")
                                : lang.t("Sløyfelengde · Auto: \(Self.loopBarsText(eff.plan?.loop?.bars ?? 2))", "Loop length · Auto: \(Self.loopBarsText(eff.plan?.loop?.bars ?? 2))")),
                        onReset: {
                            var updated = model.binding(from: from, to: to).wrappedValue
                            updated.loopDisabled = nil
                            updated.loopBars = nil
                            updated.loopLengthBeats = nil
                            model.binding(from: from, to: to).wrappedValue = updated
                            clearMeasurementsOnEnd(from: from, to: to)(false)
                        },
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    MixerRotaryKnob(
                        title: lang.t("Kutt", "Cut"),
                        value: cutBeatBinding(from: from, to: to, effective: eff),
                        range: eff.cutRange,
                        step: 1,
                        defaultValue: Double(eff.autoCutBeat),
                        format: lang.t("%.0f sl", "%.0f bt"),
                        accent: .orange,
                        diameter: 34,
                        isManualOverride: eff.cutIsManual,
                        valueOverrideText: eff.cutDisplayOverride,
                        helpText: eff.cutIsManual
                            ? lang.t("Manuelt melodi-kutt (auto: \(eff.autoCutBeat) sl)", "Manual melody cut (auto: \(eff.autoCutBeat) bt)")
                            : lang.t("Melodi-kutt · Auto: \(eff.modeDescription) (slag \(eff.autoCutBeat))", "Melody cut · Auto: \(eff.modeDescription) (beat \(eff.autoCutBeat))"),
                        onReset: {
                            model.binding(from: from, to: to).wrappedValue.aCutFinishBeat = nil
                        },
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    MixerRotaryKnob(
                        title: lang.t("Ekkokutt", "Echo Cut"),
                        value: echoCutBinding(from: from, to: to, effective: eff),
                        range: -8...16,
                        step: 0.25,
                        defaultValue: 0.0,
                        format: lang.t("%+.2f sl", "%+.2f bt"),
                        accent: .orange,
                        diameter: 34,
                        isEnabled: eff.isEchoOutActive,
                        isManualOverride: eff.isEchoOutActive && abs(eff.settings.echoCutOffsetBeats) > 1e-6,
                        valueOverrideText: eff.isEchoOutActive ? nil : lang.t("Av", "Off"),
                        helpText: eff.isEchoOutActive
                            ? String(format: lang.t("Aktiv Echo-Out: finjuster kuttpunkt (-8 til %+.1f sl før bassbytte)", "Active Echo-Out: fine-tune cut point (-8 to %+.1f bt before bass swap)"), eff.echoMaxOffsetBeats)
                            : lang.t("Ekkokutt er av — denne overgangen bruker \(eff.modeDescription)", "Echo cut is off — this transition uses \(eff.modeDescription)"),
                        onReset: {
                            model.binding(from: from, to: to).wrappedValue.echoCutOffsetBeats = 0.0
                        },
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    MixerRotaryKnob(
                        title: lang.t("Bassbytte", "Bass Swap"),
                        value: swapBeatBinding(from: from, to: to, effective: eff),
                        range: eff.swapRange,
                        step: 1,
                        defaultValue: Double(eff.autoSwapBeat),
                        format: lang.t("%.0f sl", "%.0f bt"),
                        accent: .orange,
                        diameter: 34,
                        isManualOverride: eff.swapIsManual,
                        helpText: eff.swapIsManual
                            ? lang.t("Manuelt bassbytte (auto: slag \(eff.autoSwapBeat))", "Manual bass swap (auto: beat \(eff.autoSwapBeat))")
                            : lang.t("Bassbytte · Auto: slag \(eff.autoSwapBeat)", "Bass swap · Auto: beat \(eff.autoSwapBeat)"),
                        onReset: {
                            model.binding(from: from, to: to).wrappedValue.bassSwapBeat = nil
                        },
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        teaserPill(from: from, to: to, settings: eff.settings, plan: eff.plan)
                        lowpassPill(from: from, to: to, settings: eff.settings)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        reverseLoopPill(from: from, to: to, settings: eff.settings)
                        reverseFadePill(from: from, to: to, settings: eff.settings)
                    }
                }

                Divider().frame(height: 46)

                knobGroup(title: lang.t("Nivå", "Level")) {
                    MixerRotaryKnob(
                        title: "A-fader",
                        value: paramBinding(from: from, to: to, keyPath: \.aFaderDB),
                        range: -18...6,
                        step: 0.1,
                        defaultValue: defaults.aFaderDB,
                        format: "%+.1f dB",
                        accent: .green,
                        diameter: 34,
                        isManualOverride: abs(eff.settings.aFaderDB - defaults.aFaderDB) > 1e-6,
                        helpText: eff.measured.map {
                            String(format: lang.t("A-fader (mellomtone/diskant). Auto bass-ride på A: %+.1f dB", "A-fader (mid/high). Auto bass ride on A: %+.1f dB"), $0.bassMatchDB)
                        } ?? lang.t("A-fader (mellomtone/diskant)", "A-fader (mid/high)"),
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    MixerRotaryKnob(
                        title: "B-gain",
                        value: paramBinding(from: from, to: to, keyPath: \.bGainDB),
                        range: -12...6,
                        step: 0.1,
                        defaultValue: defaults.bGainDB,
                        format: "%+.1f dB",
                        accent: .green,
                        diameter: 34,
                        isManualOverride: abs(eff.settings.bGainDB - defaults.bGainDB) > 1e-6,
                        helpText: lang.t("B-gain (nivåtrim under overgang)", "B-gain (level trim during transition)"),
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                }

                Divider().frame(height: 46)

                VStack(alignment: .leading, spacing: 4) {
                    eqPopoverButton(from: from, to: to, eff: eff, defaults: defaults)
                    HStack(spacing: 4) {
                        staggeredExitPill(from: from, to: to, settings: eff.settings)
                        abComparePill(from: from, to: to)
                    }
                }

            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func teaserPill(from: SongItem, to: SongItem, settings: TransitionParameters, plan: TransitionPlan?) -> some View {
        let manualOff = settings.teaserDisabled == true
        let state = TeaserStateCache.shared.state(from: from, to: to, settings: settings, plan: plan)
        let label: String
        let help: String
        let active: Bool
        switch state {
        case .disabled: label = lang.t("Teaser: Av •", "Teaser: Off •"); help = lang.t("Teaser er slått av manuelt. Klikk for Auto.", "Teaser manually disabled. Click for Auto."); active = true
        case .synth: label = lang.t("Teaser: Sag", "Teaser: Saw"); help = lang.t("Auto: rytmisk sag-chop før kuttet. Klikk for å slå av.", "Auto: rhythmic saw chop before cut. Click to disable."); active = true
        case .melody: label = lang.t("Teaser: Melodi", "Teaser: Melody"); help = lang.t("Auto: B-melodien looper inn over A. Klikk for å slå av.", "Auto: B melody loops over A. Click to disable."); active = true
        case .drums: label = lang.t("Teaser: Tromme", "Teaser: Drums"); help = lang.t("Auto: B-trommer teases inn over A. Klikk for å slå av.", "Auto: B drums tease over A. Click to disable."); active = true
        case .none: label = lang.t("Teaser: Auto (av)", "Teaser: Auto (off)"); help = lang.t("Auto: ingen teaser passer her. Klikk for å slå av.", "Auto: no teaser fits here. Click to disable."); active = false
        }
        return Button(action: {
            model.recordUndo(from: from, to: to)
            model.binding(from: from, to: to).wrappedValue.teaserDisabled = manualOff ? nil : true
            clearMeasurementsOnEnd(from: from, to: to)(false)
        }) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.orange.opacity(manualOff ? 0.35 : (active ? 0.18 : 0.06))))
                .foregroundColor(active ? .primary : .secondary)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func lowpassPill(from: SongItem, to: SongItem, settings: TransitionParameters) -> some View {
        let on = settings.aLoopLowpass == true
        return Button(action: {
            model.recordUndo(from: from, to: to)
            model.binding(from: from, to: to).wrappedValue.aLoopLowpass = on ? nil : true
            clearMeasurementsOnEnd(from: from, to: to)(false)
        }) {
            Text(on ? lang.t("Lavpass: På •", "Lowpass: On •") : lang.t("Lavpass: Av", "Lowpass: Off"))
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.orange.opacity(on ? 0.35 : 0.06)))
                .foregroundColor(on ? .primary : .secondary)
        }
        .buttonStyle(.plain)
        .help(lang.t("Lavpass på A-loopen (~300 Hz) for å fjerne melodi og beholde bare rytme/bass", "Lowpass on A-loop (~300 Hz) to remove melody and keep rhythm/bass only"))
    }

    private func staggeredExitPill(from: SongItem, to: SongItem, settings: TransitionParameters) -> some View {
        let plan = model.plan(from: from, to: to)
        let on = plan?.effectiveStaggeredEQExit(for: settings) ?? (settings.staggeredEQExit == true)
        let isAutoOn = settings.staggeredEQExit == nil && (plan?.autoStaggeredEQExit == true)
        return Button(action: {
            model.recordUndo(from: from, to: to)
            if on {
                model.binding(from: from, to: to).wrappedValue.staggeredEQExit = (plan?.autoStaggeredEQExit == true) ? false : nil
            } else {
                model.binding(from: from, to: to).wrappedValue.staggeredEQExit = true
            }
            clearMeasurementsOnEnd(from: from, to: to)(false)
        }) {
            Text(isAutoOn ? lang.t("3-bånds ut: Auto •", "3-Band Exit: Auto •") : (on ? lang.t("3-bånds ut: På •", "3-Band Exit: On •") : lang.t("3-bånds ut", "3-Band Exit")))
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.teal.opacity(on ? 0.35 : 0.08)))
                .foregroundColor(on ? .primary : .secondary)
        }
        .buttonStyle(.plain)
        .help(lang.t(
            "Trinnvis 3-bånds uttoning på låt A: bass → diskant → mellomtone (bassen byttes ved Bassbytte, diskant fader ut først, mellomtone henger igjen)",
            "Bass → Highs → Mids staggered exit on Track A (low swaps at Bass Swap, highs clear first, mids linger and fade out)"
        ))
    }

    private func reverseLoopPill(from: SongItem, to: SongItem, settings: TransitionParameters) -> some View {
        let loopOff = model.plan(from: from, to: to)?.effectiveLoopDisabled(for: settings) ?? (settings.loopDisabled == true)
        let mode: LoopReverseMode = loopOff ? .off : settings.loopReverseMode
        let active = mode != .off
        let label: String
        switch mode {
        case .off: label = lang.t("Revers: Av", "Rev: Off")
        case .reverse: label = lang.t("Revers •", "Rev •")
        case .forwardThenReverse: label = lang.t("Frem→Rev •", "Fwd→Rev •")
        }
        return Button(action: {
            guard !loopOff else { return }
            model.recordUndo(from: from, to: to)
            let next: LoopReverseMode
            switch mode {
            case .off: next = .reverse
            case .reverse: next = .forwardThenReverse
            case .forwardThenReverse: next = .off
            }
            model.binding(from: from, to: to).wrappedValue.loopReverseMode = next
            clearMeasurementsOnEnd(from: from, to: to)(false)
        }) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.purple.opacity(active ? 0.35 : 0.06)))
                .foregroundColor(active ? .primary : .secondary)
                .opacity(loopOff ? 0.45 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(loopOff)
        .help(lang.t(
            "Klikk for å bytte manuelt mellom Av, Revers (baklengs sløyfe) og Frem→Rev (første sløyfe fremover, forlenges med én reversert sløyfe).",
            "Click to cycle manually between Off, Rev (reversed loop), and Fwd→Rev (first loop forward, extends by one reversed loop)."
        ))
    }

    private func reverseFadePill(from: SongItem, to: SongItem, settings: TransitionParameters) -> some View {
        let enabled = (settings.loopDisabled != true) && (settings.loopReverseMode != .off)
        let on = enabled && settings.reverseLoopFadeToCut
        return Button(action: {
            guard enabled else { return }
            model.recordUndo(from: from, to: to)
            model.binding(from: from, to: to).wrappedValue.reverseLoopFadeToCut = !settings.reverseLoopFadeToCut
            clearMeasurementsOnEnd(from: from, to: to)(false)
        }) {
            Text(on ? lang.t("Fade til kutt: På •", "Fade to cut: On •") : lang.t("Fade til kutt", "Fade to cut"))
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.purple.opacity(on ? 0.35 : 0.06)))
                .foregroundColor(on ? .primary : .secondary)
                .opacity(enabled ? 1.0 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(lang.t(
            "Fader den reverserte sløyfen jevnt ned til stillhet frem mot Kutt (tCut).",
            "Fades the reversed loop smoothly to silence ending at Cut (tCut)."
        ))
    }

    private func eqPopoverButton(from: SongItem, to: SongItem, eff: EffectiveTransitionKnobs, defaults: TransitionParameters) -> some View {
        let eqModified =
            abs(eff.settings.tonalityDB - defaults.tonalityDB) > 1e-6 ||
            abs(eff.settings.melodicMarginDB - defaults.melodicMarginDB) > 1e-6 ||
            abs(eff.settings.highMarginDB - defaults.highMarginDB) > 1e-6 ||
            abs(eff.effectiveLowHz - defaults.lowHz) > 1e-6 ||
            abs(eff.effectiveHighHz - defaults.highHz) > 1e-6 ||
            abs(eff.settings.ceilingDBTP - defaults.ceilingDBTP) > 1e-6
        return Button(action: { model.showEQPopover.toggle() }) {
            HStack(spacing: 4) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10, weight: .semibold))
                Text(eqModified ? lang.t("EQ & terskler •", "EQ & Thresholds •") : lang.t("EQ & terskler", "EQ & Thresholds"))
                    .font(.system(size: 10, weight: .semibold))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(eqModified ? Color.cyan.opacity(0.28) : Color.secondary.opacity(0.12)))
            .foregroundColor(.primary)
        }
        .buttonStyle(.plain)
        .help(lang.t("Åpne EQ-delefrekvenser, analyse-terskler og true-peak tak", "Open EQ crossover frequencies, analysis thresholds, and true-peak ceiling"))
        .popover(isPresented: $model.showEQPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Text(lang.t("EQ, analyse & tak", "EQ, Analysis & Ceiling"))
                    .font(.headline)
                HStack(spacing: 12) {
                    MixerRotaryKnob(
                        title: "Bass",
                        value: lowHzBinding(from: from, to: to, effective: eff),
                        range: 40...400,
                        step: 5,
                        defaultValue: defaults.lowHz,
                        format: "%.0f Hz",
                        accent: .cyan,
                        diameter: 38,
                        isManualOverride: abs(eff.effectiveLowHz - defaults.lowHz) > 1e-6,
                        helpText: lang.t("Bassdeling (effektiv: \(Int(eff.effectiveLowHz.rounded())) Hz)", "Bass crossover (effective: \(Int(eff.effectiveLowHz.rounded())) Hz)"),
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    MixerRotaryKnob(
                        title: "4 kHz",
                        value: highHzBinding(from: from, to: to, effective: eff),
                        range: 1000...8000,
                        step: 50,
                        defaultValue: defaults.highHz,
                        format: "%.0f Hz",
                        accent: .cyan,
                        diameter: 38,
                        isManualOverride: abs(eff.effectiveHighHz - defaults.highHz) > 1e-6,
                        helpText: lang.t("Skille mellom melodi og diskant (effektiv: \(Int(eff.effectiveHighHz.rounded())) Hz)", "Melody/high crossover (effective: \(Int(eff.effectiveHighHz.rounded())) Hz)"),
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    MixerRotaryKnob(
                        title: lang.t("Tonalitet", "Tonality"),
                        value: paramBinding(from: from, to: to, keyPath: \.tonalityDB),
                        range: 0...18,
                        step: 1,
                        defaultValue: defaults.tonalityDB,
                        format: "%+.0f dB",
                        accent: .cyan,
                        diameter: 38,
                        isManualOverride: abs(eff.settings.tonalityDB - defaults.tonalityDB) > 1e-6,
                        helpText: lang.t("Tonalitetsgrense for melodi-analyse", "Tonality threshold for melody analysis"),
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                }
                HStack(spacing: 12) {
                    MixerRotaryKnob(
                        title: lang.t("Melodi", "Melody"),
                        value: paramBinding(from: from, to: to, keyPath: \.melodicMarginDB),
                        range: 0...18,
                        step: 1,
                        defaultValue: defaults.melodicMarginDB,
                        format: "%+.0f dB",
                        accent: .cyan,
                        diameter: 38,
                        isManualOverride: abs(eff.settings.melodicMarginDB - defaults.melodicMarginDB) > 1e-6,
                        helpText: lang.t("Melodi-margin i analysen", "Melody margin in analysis"),
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    MixerRotaryKnob(
                        title: lang.t("Diskant", "Highs"),
                        value: paramBinding(from: from, to: to, keyPath: \.highMarginDB),
                        range: 0...24,
                        step: 1,
                        defaultValue: defaults.highMarginDB,
                        format: "%+.0f dB",
                        accent: .cyan,
                        diameter: 38,
                        isManualOverride: abs(eff.settings.highMarginDB - defaults.highMarginDB) > 1e-6,
                        helpText: lang.t("Diskant-margin i analysen", "High-band margin in analysis"),
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                    MixerRotaryKnob(
                        title: lang.t("Tak", "Ceiling"),
                        value: paramBinding(from: from, to: to, keyPath: \.ceilingDBTP),
                        range: -6 ... -0.1,
                        step: 0.1,
                        defaultValue: defaults.ceilingDBTP,
                        format: "%.1f dBTP",
                        accent: .blue,
                        diameter: 38,
                        isManualOverride: abs(eff.settings.ceilingDBTP - defaults.ceilingDBTP) > 1e-6,
                        helpText: eff.measured.map {
                            String(format: lang.t("Tak (true peak). Målt: %.2f dBTP (sikkerhet %+.2f dB)", "Ceiling (true peak). Measured: %.2f dBTP (safety %+.2f dB)"), $0.truePeakDBTP, $0.safetyGainDB)
                        } ?? lang.t("Tak (true peak)", "Ceiling (true peak)"),
                        onEditingChanged: clearMeasurementsOnEnd(from: from, to: to)
                    )
                }
                HStack {
                    Spacer()
                    Button(lang.t("Nullstill EQ & tak", "Reset EQ & Ceiling")) {
                        model.recordUndo(from: from, to: to)
                        var s = model.binding(from: from, to: to).wrappedValue
                        s.lowHz = defaults.lowHz
                        s.highHz = defaults.highHz
                        s.tonalityDB = defaults.tonalityDB
                        s.melodicMarginDB = defaults.melodicMarginDB
                        s.highMarginDB = defaults.highMarginDB
                        s.ceilingDBTP = defaults.ceilingDBTP
                        model.binding(from: from, to: to).wrappedValue = s
                    }
                    .controlSize(.small)
                    .disabled(!eqModified)
                }
            }
            .padding(14)
        }
    }

    private func abComparePill(from: SongItem, to: SongItem) -> some View {
        let hasManual = model.hasManualOverrides(from: from, to: to)
        let comparingAuto = model.abAutoCompare && hasManual
        return Button(action: {
            model.abAutoCompare.toggle()
        }) {
            Text(comparingAuto ? "A/B: Auto" : lang.t("A/B: Manuell", "A/B: Manual"))
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(comparingAuto ? Color.blue.opacity(0.32) : Color.secondary.opacity(hasManual ? 0.14 : 0.06)))
                .foregroundColor(hasManual ? .primary : .secondary)
        }
        .buttonStyle(.plain)
        .disabled(!hasManual)
        .help(hasManual
              ? lang.t("Sammenlign manuelle innstillinger mot ren Auto uten å slette endringene dine", "Compare manual settings against pure Auto without losing your edits")
              : lang.t("Ingen manuelle endringer å sammenligne mot Auto", "No manual edits to compare against Auto"))
    }

    private func knobGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .center, spacing: 2) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.5)
            HStack(spacing: 5) {
                content()
            }
        }
    }

    private func paramBinding(from: SongItem, to: SongItem, keyPath: WritableKeyPath<TransitionParameters, Double>) -> Binding<Double> {
        let binding = model.binding(from: from, to: to)
        return Binding(
            get: { binding.wrappedValue[keyPath: keyPath] },
            set: { binding.wrappedValue[keyPath: keyPath] = $0 }
        )
    }

    private func rampBarsBinding(from: SongItem, to: SongItem, effective: EffectiveTransitionKnobs) -> Binding<Double> {
        let binding = model.binding(from: from, to: to)
        return Binding(
            get: { effective.effectiveRampBars },
            set: { binding.wrappedValue.rampBars = max(1, Int($0.rounded())) }
        )
    }

    static let loopBarsValues = [0, 1, 2, 4]

    static func loopIndex(forBars bars: Int) -> Int {
        if bars <= 0 { return 0 }
        if bars <= 1 { return 1 }
        if bars <= 2 { return 2 }
        return 3
    }

    static func loopBarsText(_ bars: Int) -> String {
        if bars <= 0 { return L("Av", "Off") }
        return bars == 1 ? L("1 takt", "1 bar") : L("\(bars) takter", "\(bars) bars")
    }

    /// Stepped 4-position selector: index 0/1/2/3 = Off / 1 / 2 / 4 bars. Never yields 3 bars.
    private func loopBarsIndexBinding(from: SongItem, to: SongItem, effective: EffectiveTransitionKnobs) -> Binding<Double> {
        let binding = model.binding(from: from, to: to)
        let shown = effective.settings.loopDisabled == true ? 0 : (effective.settings.loopBars ?? effective.plan?.loop?.bars ?? 2)
        return Binding(
            get: { Double(Self.loopIndex(forBars: shown)) },
            set: { raw in
                let i = min(3, max(0, Int(raw.rounded())))
                let bars = Self.loopBarsValues[i]
                if bars == 0 {
                    if binding.wrappedValue.loopDisabled != true || binding.wrappedValue.loopLengthBeats != nil {
                        var updated = binding.wrappedValue
                        updated.loopDisabled = true
                        updated.loopLengthBeats = nil
                        binding.wrappedValue = updated
                    }
                } else {
                    if binding.wrappedValue.loopDisabled == true || binding.wrappedValue.loopBars != bars || binding.wrappedValue.loopLengthBeats != nil {
                        var updated = binding.wrappedValue
                        updated.loopDisabled = nil
                        updated.loopBars = bars
                        updated.loopLengthBeats = nil
                        binding.wrappedValue = updated
                    }
                }
            }
        )
    }

    private func cutBeatBinding(from: SongItem, to: SongItem, effective: EffectiveTransitionKnobs) -> Binding<Double> {
        let binding = model.binding(from: from, to: to)
        let minBeat = effective.minBeat
        return Binding(
            get: { Double(effective.effectiveCutBeat) },
            set: { binding.wrappedValue.aCutFinishBeat = max(minBeat, Int($0.rounded())) }
        )
    }

    private func echoCutBinding(from: SongItem, to: SongItem, effective: EffectiveTransitionKnobs) -> Binding<Double> {
        let binding = model.binding(from: from, to: to)
        return Binding(
            get: { effective.effectiveEchoOffset },
            set: { binding.wrappedValue.echoCutOffsetBeats = $0 }
        )
    }

    private func swapBeatBinding(from: SongItem, to: SongItem, effective: EffectiveTransitionKnobs) -> Binding<Double> {
        let binding = model.binding(from: from, to: to)
        let minBeat = effective.minBeat
        return Binding(
            get: { Double(effective.effectiveSwapBeat) },
            set: { binding.wrappedValue.bassSwapBeat = max(minBeat, Int($0.rounded())) }
        )
    }

    private func lowHzBinding(from: SongItem, to: SongItem, effective: EffectiveTransitionKnobs) -> Binding<Double> {
        let binding = model.binding(from: from, to: to)
        return Binding(
            get: { effective.effectiveLowHz },
            set: { binding.wrappedValue.lowHz = $0 }
        )
    }

    private func highHzBinding(from: SongItem, to: SongItem, effective: EffectiveTransitionKnobs) -> Binding<Double> {
        let binding = model.binding(from: from, to: to)
        return Binding(
            get: { effective.effectiveHighHz },
            set: { binding.wrappedValue.highHz = $0 }
        )
    }

    private func clearMeasurementsOnEnd(from: SongItem, to: SongItem) -> (Bool) -> Void {
        let key = model.pairKey(from, to)
        return { editing in
            if editing {
                model.recordUndo(from: from, to: to)
            } else {
                model.measurements[key] = nil
                model.renderWarnings[key] = nil
            }
        }
    }
}
#endif



/// Caches the auto teaser state per transition so the top bar never re-runs analysis on redraw.
final class TeaserStateCache: @unchecked Sendable {
    static let shared = TeaserStateCache()
    private var cache: [String: TeaserProbe.State] = [:]
    private let lock = NSLock()

    func state(from: SongItem, to: SongItem, settings: TransitionParameters, plan: TransitionPlan?) -> TeaserProbe.State {
        if settings.teaserDisabled == true { return .disabled }
        guard let plan, let a = from.analysis, let b = to.analysis else { return .none }
        let key = "\(from.url.path)|\(to.url.path)|\(plan.entryBeat)|\(plan.rampBeats)|\(plan.loop?.startBeat ?? -1)|\(plan.loop?.lengthBeats ?? -1)|\(plan.swapBeat)|\(plan.melodicClashCut)|\(plan.vocalGuard != nil)|\(plan.effectiveLoopDisabled(for: settings))|\(plan.effectiveStaggeredEQExit(for: settings))|\(settings.aCutFinishBeat ?? -1)|\(settings.tonalityDB)|\(settings.melodicMarginDB)|\(settings.highMarginDB)"
        lock.lock()
        if let hit = cache[key] { lock.unlock(); return hit }
        lock.unlock()
        let st = TeaserProbe.state(aGrid: a.grid, aFrameCount: from.audio.frameCount, bAnalysis: b, bAudio: to.audio, plan: plan, parameters: settings)
        lock.lock()
        if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
        cache[key] = st
        lock.unlock()
        return st
    }

    func clear() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }
}
