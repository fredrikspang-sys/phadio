#if os(macOS)
import Combine
import SwiftUI
import UniformTypeIdentifiers
import BeatmatchEngine

@MainActor
struct PlaylistView: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    @StateObject private var split = SplitState()
    @StateObject private var timelineViewState = TimelineViewState()
    @StateObject private var playbackViewState = TimelineViewState()
    @StateObject private var liveController = LiveModeController()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $model.appMode) {
                    ForEach(AppMode.allCases) { m in
                        Text(m.localizedLabel).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.regular)
                .frame(width: 190)

                Text(model.appMode == .live
                     ? lang.t("Live DJ-modus · 64-bit DSP · Rubber Band R3", "Live DJ Mode · 64-bit DSP · Rubber Band R3")
                     : lang.t("Forberedelsesmodus", "Prepare Mode"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                Button {
                    model.saveSetFromPanel()
                } label: {
                    Label(lang.t("Lagre", "Save"), systemImage: "square.and.arrow.down")
                }
                .controlSize(.regular)
                .fixedSize()
                .help(lang.t("Lagre sett som .phadio-fil (⌘S)", "Save set as .phadio file (⌘S)"))

                Button {
                    model.loadSetFromPanel()
                } label: {
                    Label(lang.t("Åpne", "Load"), systemImage: "folder")
                }
                .controlSize(.regular)
                .fixedSize()
                .help(lang.t("Åpne et lagret .phadio-sett (⌘O)", "Load a saved .phadio set (⌘O)"))

                Button {
                    FullSetPlayerWindowController.shared.open(model: model)
                } label: {
                    Label(lang.t("Set-avspiller", "Set Player"), systemImage: "play.square.stack")
                }
                .controlSize(.regular)
                .fixedSize()
                .disabled(model.songs.isEmpty)
                .help(lang.t("Spill hele miksen i et eget vindu med VU og målere (⇧⌘P)", "Play the full set in a dedicated window with VU & meters (⇧⌘P)"))

                Button {
                    IntensityWindowController.shared.open(model: model)
                } label: {
                    Label(lang.t("Intensitetskurve", "Intensity Curve"), systemImage: "chart.xyaxis.line")
                }
                .controlSize(.regular)
                .fixedSize()
                .help(lang.t("Åpne intensitetskurven i et eget vindu (⌘I)", "Open the intensity curve in a separate window (⌘I)"))

                Picker("", selection: $lang.language) {
                    ForEach(AppLanguage.allCases) { option in
                        Text(option.shortCode).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 78)
                .fixedSize()
                .help(lang.t("Bytt språk (Norsk / English)", "Switch language (Norsk / English)"))
                .accessibilityLabel(lang.t("Språk", "Language"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            if model.appMode == .prepare {
                NavigationSplitView {
                    sidebar
                } detail: {
                    detail
                }
            } else {
                LiveModeView(model: model, live: liveController)
            }
        }
        .background(KeyMonitor {
            if model.appMode == .prepare {
                model.togglePlayback()
            }
        })
        .onChange(of: model.appMode) { _, newMode in
            if newMode == .live {
                model.stopShown(from: nil, to: nil)
                liveController.activate()
            } else {
                liveController.deactivate()
            }
        }
        .onAppear { model.loadSessionIfNeeded() }
        .onDisappear { liveController.deactivate() }
        .onChange(of: model.selection) { old, new in
            if old != new && model.abAutoCompare {
                model.abAutoCompare = false
            }
            model.prioritizeAnalysis()
            guard old != new, model.playing || model.playbackPaused else { return }
            if let id = new, let song = model.song(id) {
                model.stopShown(from: song, to: model.next(after: song))
            } else {
                model.stopShown(from: nil, to: nil)
            }
        }
        .onReceive(Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()) { _ in
            model.tickPlayhead()
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $model.dropTargeted) { providers in
            acceptDrop(providers)
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Picker("", selection: $model.sidebarFilter) {
                    ForEach(PlaylistModel.SidebarFilter.allCases) { f in
                        Text(f.localizedLabel).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                HStack {
                    Text(lang.t("\(model.approvedTransitionCount) / \(model.totalTransitionCount) godkjent", "\(model.approvedTransitionCount) / \(model.totalTransitionCount) approved"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if model.sidebarFilter != .all {
                        Button(lang.t("Vis alle", "Show All")) { model.sidebarFilter = .all }
                            .buttonStyle(.link)
                            .font(.caption2)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            Divider()
            HStack(spacing: 6) {
                Text(lang.t("Låter", "Tracks"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(lang.t("Intensitet: 1 Rolig – 4 Intens", "Intensity: 1 Calm – 4 Intense"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .help(lang.t(
                "Intensitetsnivå per låt: 1 = Rolig, 2 = Moderat, 3 = Drivende, 4 = Intens",
                "Intensity rating per track: 1 = Calm, 2 = Moderate, 3 = Driving, 4 = Intense"
            ))
            Divider()
            List(selection: $model.selection) {
                ForEach(model.songs.filter { model.matchesSidebarFilter($0) }) { song in
                    songRow(song)
                }
                .onMove { src, dst in if model.sidebarFilter == .all { model.move(from: src, to: dst) } }
            }
            .listStyle(.sidebar)
            HStack(spacing: 4) {
                IconButton(systemName: "plus", help: lang.t("Legg til låter", "Add Songs")) { model.addFromPanel() }
                IconButton(systemName: "arrow.up", help: lang.t("Flytt opp", "Move Up"), enabled: model.selection != nil) {
                    model.moveSelection(by: -1)
                }
                IconButton(systemName: "arrow.down", help: lang.t("Flytt ned", "Move Down"), enabled: model.selection != nil) {
                    model.moveSelection(by: 1)
                }
                IconButton(systemName: "minus", help: lang.t("Fjern", "Remove"), enabled: model.selection != nil) {
                    model.removeSelection()
                }
                Spacer()
                IconButton(
                    systemName: "arrow.triangle.swap",
                    help: lang.t("Rematch intensitet", "Rematch Intensity"),
                    enabled: model.analyzedSongCount >= 3
                ) {
                    model.prepareIntensityRematch()
                }
                IconButton(systemName: "wand.and.stars", help: lang.t("Auto-miks på nytt", "Re-Auto Mix"), enabled: model.songs.count >= 2) {
                    model.confirmReAutoMix = true
                }
            }
            .padding(8)
            .confirmationDialog(
                lang.t("Auto-miks hele køen på nytt?", "Re-Auto Mix entire queue?"),
                isPresented: $model.confirmReAutoMix,
                titleVisibility: .visible
            ) {
                Button(lang.t("Auto-miks på nytt", "Re-Auto Mix"), role: .destructive) { model.reAutoMixQueue() }
                Button(lang.t("Avbryt", "Cancel"), role: .cancel) {}
            } message: {
                Text(lang.t(
                    "Dette nullstiller alle manuelle overgangsinnstillinger for de \(model.queueTransitionCount) overgangene og beregner dem automatisk på nytt. Rekkefølge, analyse og stems beholdes.",
                    "This resets all manual transition overrides across the \(model.queueTransitionCount) transitions and recalculates them automatically. Your track order, analysis, and stems are kept."
                ))
            }
            .sheet(isPresented: Binding(
                get: { model.rematchPreview != nil },
                set: { if !$0 { model.rematchPreview = nil } }
            )) {
                if let preview = model.rematchPreview {
                    RematchPreviewSheet(
                        model: model,
                        preview: preview,
                        onDismiss: { model.rematchPreview = nil },
                        onApply: { model.applyIntensityRematch(preview) }
                    )
                }
            }
        }
        .navigationSplitViewColumnWidth(min: 240, ideal: 300)
    }

    private func songRow(_ song: SongItem) -> some View {
        let hovered = model.hoveredSongID == song.id
        return HStack(alignment: .center, spacing: 6) {
            transitionStatusDot(for: song)
            VStack(alignment: .leading, spacing: 2) {
                Text(song.url.lastPathComponent)
                    .lineLimit(1)
                Text(song.analysis.map { String(format: lang.t("%.2f slag/min · %d slag", "%.2f BPM · %d beats"), $0.grid.bpm, $0.grid.indices.count) } ?? song.progress)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let next = model.next(after: song) {
                    transitionCompactBadge(from: song, to: next)
                }
            }
            Spacer(minLength: 4)
            if let next = model.next(after: song), model.isApproved(from: song, to: next) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .help(lang.t("Overgang godkjent", "Transition approved"))
            }
            IntensityRankControl(model: model, song: song)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(hovered ? Color.cyan.opacity(0.28) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            HStack(spacing: 0) {
                Color.cyan.opacity(hovered ? 1 : 0).frame(width: 3)
                Spacer(minLength: 0)
            }
        )
        .tag(song.id)
        .help(hovered ? lang.t("Valgt fra intensitetskurven", "Selected from intensity curve") : song.url.deletingPathExtension().lastPathComponent)
    }

    @ViewBuilder
    private func transitionStatusDot(for song: SongItem) -> some View {
        if let next = model.next(after: song) {
            let key = model.pairKey(song, next)
            let plan = model.plan(from: song, to: next)
            let measured = model.measurements[key]
            let manual = model.hasManualOverrides(from: song, to: next)
            let hasWarnings = (plan?.warnings.isEmpty == false) || (model.renderWarnings[key]?.isEmpty == false)
            let info: (color: Color, text: String) = {
                if plan?.refused == true {
                    return (.red, lang.t("Overgang avvist", "Transition refused"))
                }
                if plan?.loop?.sparseFallback == true {
                    return (.red, lang.t("Glissent taktrutenett (beste-mulig sløyfe)", "Sparse beat grid (best-effort loop)"))
                }
                if hasWarnings || (measured.map { $0.safetyGainDB < -0.05 } ?? false) {
                    return (.orange, lang.t("Advarsler eller sikkerhetsdemping", "Warnings or safety attenuation"))
                }
                if measured != nil {
                    return (.green, lang.t("Målt ren overgang", "Measured clean transition"))
                }
                return (manual ? .blue : .secondary.opacity(0.45), manual ? lang.t("Manuelle innstillinger (ikke målt ennå)", "Manual settings (not measured yet)") : lang.t("Klar (ikke målt ennå)", "Ready (not measured yet)"))
            }()
            Circle()
                .fill(info.color)
                .frame(width: 8, height: 8)
                .overlay(
                    Circle()
                        .strokeBorder(manual && info.color != .blue ? Color.blue : Color.clear, lineWidth: 1.5)
                        .frame(width: 11, height: 11)
                )
                .frame(width: 12, height: 12)
                .help(manual && info.color != .blue ? lang.t("\(info.text) · Manuelle innstillinger", "\(info.text) · Manual settings") : info.text)
        } else {
            Color.clear.frame(width: 12, height: 12)
        }
    }

    @ViewBuilder
    private func transitionCompactBadge(from: SongItem, to: SongItem) -> some View {
        if let a = from.analysis, let b = to.analysis {
            let plan = model.plan(from: from, to: to)
            let s = model.settings(from: from, to: to)
            let bpmA = Int((60.0 / a.grid.period).rounded())
            let bpmB = Int((60.0 / b.grid.period).rounded())
            let loopOff = plan?.effectiveLoopDisabled(for: s) ?? (s.loopDisabled == true)
            let eq3On = plan?.effectiveStaggeredEQExit(for: s) ?? (s.staggeredEQExit == true)
            let barsText = loopOff
                ? lang.t("Av", "Off")
                : (plan?.loop.map { lang.t("\($0.bars)t", "\($0.bars)b") } ?? "–")
            let teaserState = TeaserStateCache.shared.state(from: from, to: to, settings: s, plan: plan)
            let teaserTag: String? = {
                switch teaserState {
                case .synth: return lang.t("Sag", "Saw")
                case .melody: return lang.t("Melodi", "Melody")
                case .drums: return lang.t("Tromme", "Drums")
                case .disabled, .none: return nil
                }
            }()
            HStack(spacing: 4) {
                Text("\(bpmA) → \(bpmB) BPM · \(barsText)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if let tag = teaserTag {
                    Text(tag)
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.22)))
                }
                if s.aLoopLowpass == true {
                    Text("LP")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.blue.opacity(0.22)))
                }
                if eq3On {
                    Text("EQ3")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.teal.opacity(0.24)))
                }
                if !loopOff && s.loopReverseMode != .off {
                    let revTag: String = {
                        switch s.loopReverseMode {
                        case .off: return ""
                        case .reverse: return s.reverseLoopFadeToCut ? "REV↘" : "REV"
                        case .forwardThenReverse: return s.reverseLoopFadeToCut ? "F→R↘" : "F→R"
                        }
                    }()
                    Text(revTag)
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.purple.opacity(0.22)))
                }
            }
            .lineLimit(1)
        }
    }

    private func songDuration(_ song: SongItem) -> Double {
        Double(song.audio.frameCount) / max(1, song.audio.sampleRate)
    }

    @ViewBuilder
    private var detail: some View {
        if let id = model.selection, let song = model.song(id) {
            let next = model.next(after: song)
            let showingWholeSong = model.wholeSongView && next != nil
            let activeViewState = showingWholeSong ? playbackViewState : timelineViewState
            let zoomBounds: (start: Double, end: Double)? = showingWholeSong
                ? (0, max(1, max(songDuration(song), next.map(songDuration) ?? 0)))
                : nil
            VStack(spacing: 0) {
                TopMixerBar(
                    model: model,
                    from: song,
                    to: next,
                    viewState: activeViewState,
                    zoomBounds: zoomBounds
                )
                Divider()
                GeometryReader { geo in
                    let height = split.clamped(total: geo.size.height)
                    VStack(spacing: 0) {
                        pinned(song, height: height)
                            .frame(height: height)
                            .clipped()
                        SplitDivider(split: split, total: geo.size.height)
                        ScrollView {
                            inspector(song)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
        } else {
            empty
        }
    }

    private func pinned(_ song: SongItem, height: CGFloat) -> some View {
        let overview = min(132, max(76, height * 0.25))
        return VStack(spacing: 0) {
            if let next = model.next(after: song) {
                VStack(alignment: .leading, spacing: 3) {
                    TopWaveViewSwitch(model: model, from: song, to: next)
                    MiniOverviewStrip(model: model, from: song, to: next, viewState: model.wholeSongView ? playbackViewState : timelineViewState)
                    // Bare én visning er montert om gangen, ellers ville begge fanget rulling.
                    if model.wholeSongView {
                        SongPlaybackPane(model: model, from: song, to: next, viewState: playbackViewState)
                    } else {
                        TimelinePane(model: model, from: song, to: next, viewState: timelineViewState)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                SongWavePane(model: model, song: song, viewState: timelineViewState)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            PlaylistOverview(model: model)
                .frame(height: overview)
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
    }

    private func inspector(_ song: SongItem) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            songHeader(song)
            if let next = model.next(after: song) {
                TransitionPane(model: model, from: song, to: next)
            } else if model.songs.count == 1 {
                Text(lang.t("Legg til neste låt. Hver overgang planlegges fra rytmesløyfen i låten som går ut, inn i neste låt, som aldri strekkes i tid.", "Add the next song. Each transition is planned from the rhythm loop in the outgoing song into the next song, which is never time-stretched."))
                    .foregroundStyle(.secondary)
            } else {
                Text(lang.t("Dette er siste låt. Den spilles bit-eksakt etter siste bassbytte, med en 50 ms fade helt til slutt.", "This is the last song. It plays bit-exact after the final bass swap, with a 50 ms fade at the very end."))
                    .foregroundStyle(.secondary)
            }
            TrainingPane(model: model)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func songHeader(_ song: SongItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(song.url.deletingPathExtension().lastPathComponent)
                .font(.title2)
            if let analysis = song.analysis {
                let grid = analysis.grid
                Text(String(
                    format: lang.t("%.2f slag/min · nedslag %d · frase %d · %.0f Hz · %@", "%.2f BPM · downbeat %d · phrase %d · %.0f Hz · %@"),
                    grid.bpm,
                    grid.downbeatMod4,
                    grid.phraseOffset,
                    grid.sampleRate,
                    song.url.lastPathComponent
                ))
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            } else {
                Text(song.progress)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Text("Phadio")
                .font(.largeTitle)
            Text(lang.t("Slipp 16-bit WAV her, eller trykk Legg til. Låtene blir liggende på sin egen samplerate. Bare en rytmesløyfe i låten som går ut strekkes i tid, og bare til neste låt er på sitt eget tempo.", "Drop 16-bit WAV files here, or click Add Songs. Tracks stay at their native sample rate. Only a rhythm loop in the outgoing song is time-stretched, and only until the next song runs at its own tempo."))
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
            HStack(spacing: 10) {
                Button(lang.t("Legg til låter…", "Add Songs…"), action: model.addFromPanel)
                    .keyboardShortcut("o")
                Button {
                    IntensityWindowController.shared.open(model: model)
                } label: {
                    Label(lang.t("Intensitetskurve", "Intensity Curve"), systemImage: "chart.xyaxis.line")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let found = item as? URL {
                    url = found
                } else if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else {
                    url = nil
                }
                guard let url else { return }
                Task { @MainActor in
                    model.add(url)
                }
            }
        }
        return true
    }
}

@MainActor
private struct TransitionPane: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var from: SongItem
    var to: SongItem

    private var settings: Binding<TransitionParameters> {
        model.binding(from: from, to: to)
    }

    var body: some View {
        let plan = model.plan(from: from, to: to)
        VStack(alignment: .leading, spacing: 16) {
            Text(lang.t("Overgang til \(to.url.lastPathComponent)", "Transition to \(to.url.lastPathComponent)"))
                .font(.headline)
            if let plan, plan.refused {
                banner(Norwegian.surface(plan.refusal ?? "No rhythmic segment found in the outgoing song. Set a loop start manually to override."), color: .red)
            }
            if let plan, !plan.warnings.isEmpty {
                ForEach(plan.warnings, id: \.self) { warning in
                    let isFallback = warning.hasPrefix("Sparse or irregular beat grid")
                    banner(Norwegian.surface(warning), color: isFallback ? .red : .orange)
                }
            }
            if let key = Optional(model.pairKey(from, to)), let warnings = model.renderWarnings[key] {
                ForEach(warnings, id: \.self) { warning in
                    banner(Norwegian.surface(warning), color: .orange)
                }
            }
            if from.analysis != nil && to.analysis != nil {
                if let timeline = model.timeline(from: from, to: to), let loop = plan?.loop {
                    loopSummary(loop, timeline)
                    TimelineBar(timeline: timeline)
                }
            } else {
                Text(lang.t("Analyserer… sløyfen, rampen og bassbyttet vises når begge rutenettene er klare.", "Analysing… the loop, ramp, and bass swap appear once both beat grids are ready."))
                    .foregroundStyle(.secondary)
            }
            controls(plan: plan)
            quickStepStrip(plan: plan)
            stemsTransitionSection
            DisclosureGroup(lang.t("Eksakte slag og manuelle tall", "Exact Beats & Manual Numbers"), isExpanded: $model.showManualNumbers) {
                parameterForm(plan: plan)
                    .padding(.top, 6)
            }
            if from.analysis != nil && to.analysis != nil {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("", selection: $model.inspectorTab) {
                        ForEach(PlaylistModel.InspectorTab.allCases) { tab in
                            Text(tab.localizedLabel).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 440)
                    switch model.inspectorTab {
                    case .measurements:
                        measurementBlock
                    case .assistant:
                        AssistantPane(model: model, from: from, to: to)
                    case .report:
                        ReportPane(model: model, from: from, to: to)
                    case .description:
                        DescriptionPane(model: model, from: from, to: to)
                    }
                }
            }
            Text(model.status)
                .font(.callout)
                .textSelection(.enabled)
        }
    }

    private func loopSummary(_ loop: LoopPick, _ timeline: TransitionTimeline) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(
                format: lang.t("Sløyfe ved %@, slag %d, %d takter (%d slag). %@", "Loop at %@, beat %d, %d bars (%d beats). %@"),
                clock(timeline.loopStart),
                loop.startBeat,
                loop.bars,
                loop.lengthBeats,
                loop.sparseFallback
                    ? lang.t("Beste-mulig sløyfe (glissent rutenett).", "Best-effort loop (sparse grid).")
                    : (loop.clean ? lang.t("Ren rytme.", "Clean rhythm.") : lang.t("Rytme med vokal/melodi.", "Rhythm with vocals/melody."))
            ))
            Text(String(
                format: lang.t("B inn %@ · kutt %@–%@ · bassbytte %@", "B in %@ · cut %@–%@ · bass swap %@"),
                clock(timeline.bEntry),
                clock(timeline.cutStart),
                clock(timeline.cutEnd),
                clock(timeline.swap)
            ))
            .foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
    }

    private var measurementBlock: some View {
        let key = model.pairKey(from, to)
        return Group {
            if let measured = model.measurements[key] {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 4) {
                    GridRow {
                        Text(lang.t("Melodisk overlapp", "Melodic overlap"))
                        Text(String(format: lang.t("%.2f s innen 6 dB (%.2f s på melodisk nivå)", "%.2f s within 6 dB (%.2f s at melodic level)"), measured.melodicOverlapSeconds, measured.melodicLevelOverlapSeconds))
                    }
                    GridRow {
                        Text(lang.t("Nynnebånd", "Hum band"))
                        Text(String(format: lang.t("%.2f s innen 6 dB", "%.2f s within 6 dB"), measured.hummingWithin6dBSeconds))
                    }
                    GridRow {
                        Text(lang.t("Bass-steg", "Bass step"))
                        Text(String(format: "%+.2f dB (A-ride %+.1f dB)", measured.bassStepDB, measured.bassMatchDB))
                    }
                    GridRow {
                        Text("True peak")
                        Text(String(format: lang.t("%.2f dBTP · sample %.2f dBFS · sikkerhet %+.2f dB", "%.2f dBTP · sample %.2f dBFS · safety %+.2f dB"), measured.truePeakDBTP, measured.samplePeakDBFS, measured.safetyGainDB))
                    }
                    GridRow {
                        Text(lang.t("Bit-eksakt", "Bit-exact"))
                        Text(String(format: lang.t("A i %.2f s, deretter B fra %.2f s · justering %+.2f ms", "A for %.2f s, then B from %.2f s · alignment %+.2f ms"), measured.aExactSeconds, measured.bExactFromSeconds, measured.bShiftMilliseconds))
                    }
                }
                .font(.callout)
            } else {
                Text(lang.t("Render overgangen for å måle overlapp, bass-steg og true peak.", "Render the transition to measure overlap, bass step, and true peak."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func controls(plan: TransitionPlan?) -> some View {
        HStack(spacing: 8) {
            Button(lang.t("Forhåndsvis", "Preview")) { model.renderTransition(from: from, to: to, play: true, save: false) }
                .buttonStyle(.borderedProminent)
                .disabled(blocked(plan))
            Button(lang.t("Lagre overgang…", "Save Transition…")) { model.renderTransition(from: from, to: to, play: false, save: true) }
                .disabled(blocked(plan))
            Button(lang.t("Nullstill overgang", "Reset Transition")) { model.resetTransition(from: from, to: to) }
                .disabled(model.busy)
                .help(lang.t("Fjerner lagrede innstillinger for denne overgangen og bruker de automatiske igjen.", "Clears saved overrides for this transition and restores automatic settings."))
            Button(lang.t("Render spilleliste…", "Render Playlist…")) { model.renderPlaylistFromPanel() }
                .disabled(model.busy || model.songs.count < 2)
            let approved = model.isApproved(from: from, to: to)
            Button {
                model.toggleApproved(from: from, to: to)
            } label: {
                Label(approved ? lang.t("Godkjent", "Approved") : lang.t("Godkjenn", "Approve"), systemImage: approved ? "checkmark.circle.fill" : "checkmark.circle")
            }
            .tint(approved ? .green : .secondary)
            .help(approved ? lang.t("Overgangen er merket som godkjent. Klikk for å fjerne.", "Transition is marked approved. Click to unmark.") : lang.t("Merk denne overgangen som godkjent.", "Mark this transition as approved."))
            if model.busy { ProgressView().controlSize(.small) }
        }
    }

    private func quickStepStrip(plan: TransitionPlan?) -> some View {
        HStack(spacing: 14) {
            HStack(spacing: 4) {
                Text(lang.t("Sløyfestart:", "Loop start:"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(lang.t("−1 takt", "−1 bar")) { model.stepLoopStart(from: from, to: to, byBeats: -4) }
                    .controlSize(.small)
                    .disabled(from.analysis == nil)
                Button(lang.t("+1 takt", "+1 bar")) { model.stepLoopStart(from: from, to: to, byBeats: 4) }
                    .controlSize(.small)
                    .disabled(from.analysis == nil)
                Button(lang.t("Bruk markør", "Use Playhead")) { model.setLoopStartFromPlayhead(from: from, to: to) }
                    .controlSize(.small)
                    .disabled(from.analysis == nil)
                    .help(lang.t("Setter sløyfestart til nærmeste slag ved den hvite markøren i låten som går ut (A).", "Sets loop start to the nearest beat at the white playhead in outgoing song (A)."))
            }
            Divider().frame(height: 16)
            HStack(spacing: 4) {
                Text(lang.t("B inn:", "B in:"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(lang.t("−4 takter", "−4 bars")) { model.stepBEntry(from: from, to: to, byBeats: -16) }
                    .controlSize(.small)
                    .disabled(to.analysis == nil)
                Button(lang.t("+4 takter", "+4 bars")) { model.stepBEntry(from: from, to: to, byBeats: 16) }
                    .controlSize(.small)
                    .disabled(to.analysis == nil)
            }
        }
    }

    private var stemsTransitionSection: some View {
        let _ = model.stemCacheVersion
        let hasCustomFades = !(settings.wrappedValue.aStemFades?.isDefault ?? true)
            || !(settings.wrappedValue.bStemFades?.isDefault ?? true)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label(lang.t("Stems i overgangen (CoreML)", "Transition Stems (CoreML)"), systemImage: "slider.horizontal.3")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if hasCustomFades {
                    Button(lang.t("Nullstill fade", "Reset Fades")) {
                        settings.wrappedValue.aStemFades = nil
                        settings.wrappedValue.bStemFades = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
                    .help(lang.t("Sett alle stem-fades tilbake til 50 ms.", "Reset all stem fades back to 50 ms."))
                }
                Text(lang.t("Valgfritt · Alt+klikk = Solo", "Optional · Option+click = Solo"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            transitionStemRow(
                label: lang.t("Utgående A", "Outgoing A"),
                buttonTitle: lang.t("Del stems A", "Split Stems A"),
                song: from,
                mask: Binding(
                    get: { settings.wrappedValue.aTransitionStems ?? .allOn },
                    set: { next in
                        settings.wrappedValue.aTransitionStems = next.isAllOn ? nil : next
                    }
                ),
                fades: Binding(
                    get: { settings.wrappedValue.aStemFades ?? .defaultFast },
                    set: { next in
                        settings.wrappedValue.aStemFades = next.isDefault ? nil : next
                    }
                ),
                showFadeIn: false
            )

            transitionStemRow(
                label: lang.t("Innkommende B", "Incoming B"),
                buttonTitle: lang.t("Del stems B", "Split Stems B"),
                song: to,
                mask: Binding(
                    get: { settings.wrappedValue.bTransitionStems ?? .allOn },
                    set: { next in
                        settings.wrappedValue.bTransitionStems = next.isAllOn ? nil : next
                    }
                ),
                fades: Binding(
                    get: { settings.wrappedValue.bStemFades ?? .defaultFast },
                    set: { next in
                        settings.wrappedValue.bStemFades = next.isDefault ? nil : next
                    }
                ),
                showFadeIn: true
            )

            if let err = model.stemSeparationError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func transitionStemRow(
        label: String,
        buttonTitle: String,
        song: SongItem,
        mask: Binding<StemMask>,
        fades: Binding<StemFadeSettings>,
        showFadeIn: Bool
    ) -> some View {
        let path = song.url.path
        let progress = model.stemSeparationProgress[path]
        let hasCached = model.hasCachedStems(for: song)
        let mutedKinds = StemKind.displayOrder.filter { !mask.wrappedValue[$0] }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .leading)

                if let progress {
                    ProgressView(value: progress, total: 1.0)
                        .controlSize(.small)
                        .frame(width: 120)
                    Text("\(Int((progress * 100).rounded())) %")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                } else if hasCached {
                    ForEach(StemKind.displayOrder, id: \.self) { kind in
                        let active = mask.wrappedValue[kind]
                        let tint = transitionStemColor(for: kind)
                        Button {
                            var next = mask.wrappedValue
                            if NSEvent.modifierFlags.contains(.option) {
                                next.solo(kind)
                            } else {
                                next[kind] = !active
                            }
                            mask.wrappedValue = next
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(active ? Color.white : tint.opacity(0.45))
                                    .frame(width: 5, height: 5)
                                Text(kind.label(english: lang.isEnglish))
                                    .font(.caption2.weight(.semibold))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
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
                        .help(lang.t("Demp/aktiver \(kind.norwegianLabel.lowercased()) for \(label.lowercased()) i overgangen. Alt+klikk = Solo.", "Mute/unmute \(kind.englishLabel.lowercased()) for \(label.lowercased()) in the transition. Option+click = Solo."))
                    }
                    if mask.wrappedValue.anyMuted {
                        Button(lang.t("Alle på", "All On")) {
                            mask.wrappedValue = .allOn
                        }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                } else {
                    Button {
                        model.separateStems(for: song)
                    } label: {
                        Label(buttonTitle, systemImage: "waveform.path.ecg")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(lang.t("Deler \(song.url.lastPathComponent) lokalt i 4 stems med CoreML og lagrer i cache.", "Splits \(song.url.lastPathComponent) locally into 4 stems with CoreML and caches the result."))
                    Spacer()
                }
            }

            if hasCached && progress == nil && !mutedKinds.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Text(lang.t("Toning", "Fade"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: 96, alignment: .leading)
                        .padding(.top, 3)

                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: showFadeIn ? 186 : 124), spacing: 6, alignment: .leading)],
                        alignment: .leading,
                        spacing: 5
                    ) {
                        ForEach(mutedKinds, id: \.self) { kind in
                            stemFadeChip(
                                kind: kind,
                                fade: Binding(
                                    get: { fades.wrappedValue[kind] },
                                    set: { next in
                                        var updated = fades.wrappedValue
                                        updated[kind] = next
                                        fades.wrappedValue = updated
                                    }
                                ),
                                showFadeIn: showFadeIn
                            )
                        }
                    }
                }
            }
        }
    }

    private func stemFadeChip(
        kind: StemKind,
        fade: Binding<StemFade>,
        showFadeIn: Bool
    ) -> some View {
        let tint = transitionStemColor(for: kind)
        return HStack(spacing: 5) {
            Circle()
                .fill(tint.opacity(0.85))
                .frame(width: 5, height: 5)
            Text(kind.label(english: lang.isEnglish))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            stemFadeBeatMenu(
                prefix: lang.t("Ut", "Out"),
                beats: Binding(
                    get: { fade.wrappedValue.fadeOutBeats },
                    set: { fade.wrappedValue.fadeOutBeats = $0 }
                ),
                helpText: lang.t(
                    "Uttoningstid når \(kind.norwegianLabel.lowercased()) dempes (50 ms eller slag).",
                    "Fade-out duration when \(kind.englishLabel.lowercased()) is muted (50 ms or beats)."
                )
            )

            if showFadeIn {
                stemFadeBeatMenu(
                    prefix: lang.t("Inn", "In"),
                    beats: Binding(
                        get: { fade.wrappedValue.fadeInBeats },
                        set: { fade.wrappedValue.fadeInBeats = $0 }
                    ),
                    helpText: lang.t(
                        "Inntoningstid når \(kind.norwegianLabel.lowercased()) glir tilbake ved overtakelse.",
                        "Fade-in duration as \(kind.englishLabel.lowercased()) swells back in toward handoff."
                    )
                )
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(tint.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(tint.opacity(0.24), lineWidth: 1)
        )
    }

    private func stemFadeBeatMenu(
        prefix: String,
        beats: Binding<Double>,
        helpText: String
    ) -> some View {
        let isCustom = beats.wrappedValue > 1e-6
        return Menu {
            ForEach(StemFade.presets, id: \.self) { preset in
                Button {
                    beats.wrappedValue = preset
                } label: {
                    let label = StemFade.compactLabel(preset, english: lang.isEnglish)
                    if abs(beats.wrappedValue - preset) < 1e-6 {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }
            }
        } label: {
            HStack(spacing: 2) {
                Text(prefix)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(StemFade.compactLabel(beats.wrappedValue, english: lang.isEnglish))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(isCustom ? Color.orange : Color.primary)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.primary.opacity(isCustom ? 0.10 : 0.05))
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(helpText)
    }

    private func transitionStemColor(for kind: StemKind) -> Color {
        switch kind {
        case .drums:  return .orange
        case .bass:   return .blue
        case .vocals: return .pink
        case .other:  return .purple
        }
    }

    private func parameterForm(plan: TransitionPlan?) -> some View {
        let settings = settings
        let autoLoopBarsLabel: String = {
            if plan?.autoLoopDisabled == true { return lang.t("Auto (Av)", "Auto (Off)") }
            return plan?.loop.map { lang.t("Auto (\($0.bars)t)", "Auto (\($0.bars)b)") } ?? "Auto"
        }()
        let autoLoopStartLabel = plan?.loop.map { "Auto (\($0.startBeat))" } ?? "Auto"
        let autoCutLabel: String = {
            guard let plan else { return "Auto" }
            if plan.melodicClashCut && plan.vocalGuard == nil { return lang.t("Auto (Ekko)", "Auto (Echo)") }
            if plan.vocalGuard != nil { return lang.t("Auto (Vokal)", "Auto (Vocal)") }
            if let pc = plan.phraseCutoffBeat { return "Auto (\(pc))" }
            return "Auto (\(plan.cutEndBeat))"
        }()
        let autoSwapLabel = plan.map { "Auto (\($0.swapBeat))" } ?? "Auto"
        return VStack(alignment: .leading, spacing: 12) {
            Picker(lang.t("Sløyfelengde", "Loop Length"), selection: Binding(
                get: { settings.wrappedValue.loopDisabled == true ? -1 : (settings.wrappedValue.loopBars ?? 0) },
                set: { val in
                    if val == -1 {
                        settings.wrappedValue.loopDisabled = true
                        settings.wrappedValue.loopLengthBeats = nil
                    } else {
                        settings.wrappedValue.loopDisabled = val == 0 ? nil : false
                        settings.wrappedValue.loopBars = val == 0 ? nil : val
                    }
                }
            )) {
                Text(autoLoopBarsLabel).tag(0)
                Text(lang.t("Av", "Off")).tag(-1)
                Text(lang.t("1 takt", "1 bar")).tag(1)
                Text(lang.t("2 takter", "2 bars")).tag(2)
                Text(lang.t("4 takter", "4 bars")).tag(4)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 500)
            HStack(spacing: 16) {
                Picker(lang.t("Sløyferevers", "Loop reverse"), selection: settings.loopReverseMode) {
                    Text(lang.t("Av", "Off")).tag(LoopReverseMode.off)
                    Text(lang.t("Revers", "Reverse")).tag(LoopReverseMode.reverse)
                    Text(lang.t("Frem→Rev", "Fwd → Rev")).tag(LoopReverseMode.forwardThenReverse)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
                .disabled(settings.wrappedValue.loopDisabled == true)
                .help(lang.t(
                    "Manuelt valg: Av, Revers (baklengs sløyfe) eller Frem→Rev (fremoversløyfe + forlengelse med én baklengs sløyfe).",
                    "Manual option: Off, Reverse (backwards loop), or Fwd → Rev (forward loop extended by one reversed loop)."
                ))
                Toggle(lang.t("Fade til kutt", "Fade to cut"), isOn: settings.reverseLoopFadeToCut)
                    .toggleStyle(.checkbox)
                    .disabled(settings.wrappedValue.loopDisabled == true || settings.wrappedValue.loopReverseMode == .off)
                    .help(lang.t(
                        "Fader den reverserte sløyfen jevnt ned til stillhet frem mot Kutt.",
                        "Fades the reversed loop smoothly to silence ending at Cut."
                    ))
            }
            HStack(alignment: .bottom, spacing: 16) {
                numberField(lang.t("Sløyfestart, slag", "Loop start, beat"), placeholder: autoLoopStartLabel, value: settings.loopStartBeat)
                Button(lang.t("Bruk markøren som sløyfestart", "Use Playhead as Loop Start")) {
                    model.setLoopStartFromPlayhead(from: from, to: to)
                }
                .disabled(from.analysis == nil)
                .help(lang.t("Setter sløyfestart til nærmeste slag ved den hvite markøren i låten som går ut (A).", "Sets loop start to the nearest beat at the white playhead in outgoing song (A)."))
                numberField(lang.t("B inn, slag", "B in, beat"), placeholder: "0", value: nonOptional(\.bEntryBeat))
                numberField(lang.t("Kutt ferdig på slag", "Cut finish beat"), placeholder: autoCutLabel, value: settings.aCutFinishBeat)
                numberField(lang.t("Bassbytte, slag", "Bass swap, beat"), placeholder: autoSwapLabel, value: settings.bassSwapBeat)
            }
            Text(lang.t("Et tomt slagfelt bruker motorens automatiske valg (vist i feltet). Sløyfestart med Auto-lengde bruker 2 takter.", "An empty beat field uses the engine's automatic choice (shown as placeholder). Manual loop start with Auto length uses 2 bars."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func nonOptional(_ keyPath: WritableKeyPath<TransitionParameters, Int>) -> Binding<Int?> {
        Binding(
            get: { settings.wrappedValue[keyPath: keyPath] },
            set: { settings.wrappedValue[keyPath: keyPath] = $0 ?? 0 }
        )
    }

    private func numberField(_ title: String, placeholder: String = "Auto", value: Binding<Int?>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(placeholder, text: Binding(
                get: { value.wrappedValue.map(String.init) ?? "" },
                set: { text in
                    let trimmed = text.trimmingCharacters(in: .whitespaces)
                    value.wrappedValue = trimmed.isEmpty ? nil : Int(trimmed)
                }
            ))
            .frame(width: 120)
        }
    }

    private func blocked(_ plan: TransitionPlan?) -> Bool {
        model.busy || plan == nil || plan?.refused == true || from.analysis == nil || to.analysis == nil
    }

    private func banner(_ text: String, color: Color) -> some View {
        Text(text)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(color)
            .textSelection(.enabled)
    }

    private func clock(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let minutes = Int(clamped) / 60
        let remain = clamped - Double(minutes * 60)
        return String(format: "%d:%05.2f", minutes, remain)
    }
}

@MainActor
private struct TimelineBar: View {
    @ObservedObject private var lang = LanguageStore.shared
    var timeline: TransitionTimeline

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Canvas { context, size in
                let span = max(0.001, timeline.windowEnd - timeline.windowStart)
                func x(_ time: Double) -> CGFloat {
                    CGFloat((time - timeline.windowStart) / span) * size.width
                }
                let full = CGRect(x: 0, y: 8, width: size.width, height: 28)
                context.fill(Path(full), with: .color(.secondary.opacity(0.15)))
                let loop = CGRect(x: x(timeline.loopStart), y: 8, width: max(2, x(timeline.loopStart + timeline.loopLength) - x(timeline.loopStart)), height: 28)
                context.fill(Path(loop), with: .color(.orange.opacity(0.85)))
                let overlap = CGRect(x: x(timeline.bEntry), y: 8, width: max(2, x(timeline.swap) - x(timeline.bEntry)), height: 28)
                context.fill(Path(overlap), with: .color(.blue.opacity(0.45)))
                var cut = Path()
                cut.move(to: CGPoint(x: x(timeline.cutEnd), y: 4))
                cut.addLine(to: CGPoint(x: x(timeline.cutEnd), y: 40))
                context.stroke(cut, with: .color(.red), lineWidth: 1.5)
                var swap = Path()
                swap.move(to: CGPoint(x: x(timeline.swap), y: 4))
                swap.addLine(to: CGPoint(x: x(timeline.swap), y: 40))
                context.stroke(swap, with: .color(.primary), lineWidth: 1.5)
            }
            .frame(height: 44)
            HStack {
                Text(lang.t("Oransje: rytmesløyfe og rampe", "Orange: rhythm loop & ramp"))
                Text(lang.t("Blå: begge låtene", "Blue: both songs"))
                Text(lang.t("Rød: melodien i A er borte", "Red: A melody cut"))
                Text(lang.t("Svart: bassbytte", "Black: bass swap"))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// Manual intensity ranking 1–4 on the right side of each song in the left list.
/// 1 is the calmest, 4 the most intense. Click the chosen number again to clear it.
@MainActor
private struct IntensityRankControl: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var song: SongItem

    private static let names = [1: "rolig", 2: "moderat", 3: "drivende", 4: "intens"]
    private static let englishNames = [1: "calm", 2: "moderate", 3: "driving", 4: "intense"]

    var body: some View {
        let current = model.intensityRank(for: song)
        HStack(spacing: 2) {
            ForEach(1...4, id: \.self) { rank in
                let chosen = current == rank
                Button {
                    if chosen {
                        model.clearIntensityRank(for: song)
                    } else {
                        model.setIntensityRank(rank, for: song)
                    }
                } label: {
                    Text("\(rank)")
                        .font(.caption.weight(chosen ? .bold : .regular))
                        .monospacedDigit()
                        .frame(width: 18, height: 18)
                        .foregroundStyle(chosen ? Color.white : (current == nil ? Color.secondary : Color.primary))
                        .background(
                            chosen ? Color.accentColor : Color.secondary.opacity(current == nil ? 0.10 : 0.18),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(current == nil ? Color.secondary.opacity(0.35) : Color.clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(chosen
                    ? lang.t("Rangering \(rank) av 4 (\(Self.names[rank] ?? "")). Klikk igjen for å fjerne rangeringen.", "Rating \(rank) of 4 (\(Self.englishNames[rank] ?? "")). Click again to clear.")
                    : lang.t("Sett intensitet \(rank) av 4 (\(Self.names[rank] ?? "")). 1 er roligst, 4 er mest intens.", "Set intensity \(rank) of 4 (\(Self.englishNames[rank] ?? "")). 1 is calmest, 4 is most intense."))
                .accessibilityLabel(lang.t("Intensitet \(rank) av 4", "Intensity \(rank) of 4"))
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .help(current == nil ? lang.t("Ikke rangert. Velg intensitet 1–4.", "Not rated. Choose intensity 1–4.") : lang.t("Rangering \(current ?? 0) av 4.", "Rating \(current ?? 0) of 4."))
        .fixedSize()
    }
}
#endif
