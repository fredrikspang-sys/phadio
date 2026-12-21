#if os(macOS)
import SwiftUI
import BeatmatchEngine

@MainActor
struct AssistantPane: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var from: SongItem
    var to: SongItem

    var body: some View {
        let key = model.pairKey(from, to)
        VStack(alignment: .leading, spacing: 8) {
            Text(lang.t("Mixassistent", "Mix Assistant"))
                .font(.headline)
            Text(model.assistantNote.isEmpty ? PlaylistModel.availabilityText() : model.assistantNote)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack {
                Button(lang.t("Foreslå overgang", "Suggest Transition")) { model.suggest(from: from, to: to) }
                    .disabled(model.assistantBusy)
                Button(lang.t("Forklar", "Explain")) { model.explain(from: from, to: to) }
                    .disabled(model.assistantBusy)
                Button(lang.t("Foreslå rekkefølge", "Suggest Order")) { model.suggestOrder() }
                    .disabled(model.assistantBusy || model.songs.count < 2)
                if model.assistantBusy { ProgressView().controlSize(.small) }
            }
            if let decision = model.suggestions[key] {
                if let text = model.explanations[key], !text.isEmpty {
                    Text(text).font(.callout).textSelection(.enabled)
                }
                HStack {
                    Button(lang.t("Bruk forslag", "Apply Suggestion")) { model.applySuggestion(from: from, to: to) }
                        .disabled(!decision.accepted)
                    Button(lang.t("Godta alle", "Accept All")) { model.applySuggestion(from: from, to: to) }
                        .disabled(!decision.accepted)
                }
                ghostButtons(decision)
            }
            if let text = model.explanations[key], model.suggestions[key] == nil, !text.isEmpty {
                Text(text).font(.callout).textSelection(.enabled)
            }
            if !model.pendingOrder.isEmpty {
                Text(orderLine)
                    .font(.callout)
                Button(lang.t("Bruk rekkefølge", "Apply Order")) { model.applyOrder() }
            }
        }
    }

    private var orderLine: String {
        let names = model.pendingOrder.map { index in
            index < model.songs.count ? model.songs[index].url.deletingPathExtension().lastPathComponent : "?"
        }
        return lang.t("Forslag: ", "Suggestion: ") + names.joined(separator: " → ")
    }

    @ViewBuilder
    private func ghostButtons(_ decision: MixDecision) -> some View {
        let current = model.settings(from: from, to: to)
        VStack(alignment: .leading, spacing: 4) {
            if decision.parameters.loopDisabled == true || decision.parameters.staggeredEQExit == true {
                HStack(spacing: 6) {
                    if decision.parameters.loopDisabled == true {
                        Text(lang.t("Sløyfe: Av (rett overgang)", "Loop: Off (straight handoff)"))
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.18)))
                    }
                    if decision.parameters.staggeredEQExit == true {
                        Text(lang.t("3-bånds ut: På", "3-Band Exit: On"))
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.teal.opacity(0.22)))
                    }
                }
            }
            ghostRow(lang.t("Sløyfe", "Loop"), field: "loop", shown: decision.parameters.loopStartBeat != current.loopStartBeat || decision.parameters.loopBars != current.loopBars || decision.parameters.loopDisabled != current.loopDisabled)
            ghostRow(lang.t("3-bånds ut", "3-Band Exit"), field: "staggeredEQExit", shown: decision.parameters.staggeredEQExit != current.staggeredEQExit)
            ghostRow(lang.t("Temporampe", "Tempo Ramp"), field: "ramp", shown: decision.parameters.rampBars != current.rampBars)
            ghostRow(lang.t("Kutt over 200 Hz", "Cut above 200 Hz"), field: "cut", shown: decision.parameters.aCutFinishBeat != current.aCutFinishBeat)
            ghostRow(lang.t("Bassbytte", "Bass Swap"), field: "swap", shown: decision.parameters.bassSwapBeat != current.bassSwapBeat)
        }
    }

    @ViewBuilder
    private func ghostRow(_ title: String, field: String, shown: Bool) -> some View {
        if shown {
            HStack {
                Text(title).font(.caption)
                Button(lang.t("Godta", "Accept")) { model.acceptGhost(field, from: from, to: to) }
                Button(lang.t("Avvis", "Reject")) { model.rejectGhost(field, from: from, to: to) }
            }
        }
    }
}

@MainActor
struct DescriptionPane: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var from: SongItem
    var to: SongItem

    var body: some View {
        let key = model.pairKey(from, to)
        DisclosureGroup(lang.t("Tekstbeskrivelse", "Text Description")) {
            Text(BarText.legend)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(lang.t(
                "Spektrum: \(BarAnalysis.fftBackend), flyttall, kilderate, ingen resampling.",
                "Spectrum: \(BarAnalysis.fftBackend), float, native rate, no resampling."
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                Text(model.briefs[key] ?? lang.t("Venter på taktene.", "Waiting for bars."))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
        }
    }
}

@MainActor
struct ReportPane: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    var from: SongItem
    var to: SongItem

    var body: some View {
        let key = model.pairKey(from, to)
        VStack(alignment: .leading, spacing: 8) {
            if let report = model.reports[key] {
                DisclosureGroup(lang.t("Kvalitetsrapport", "Quality Report")) {
                    if let summary = model.reportSummaries[key], !summary.isEmpty {
                        Text(summary).font(.callout).textSelection(.enabled)
                    }
                    Text(report.norwegianText(
                        outgoing: from.url.deletingPathExtension().lastPathComponent,
                        incoming: to.url.deletingPathExtension().lastPathComponent
                    ))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    HStack {
                        Button(lang.t("Kopier", "Copy")) { model.copyToPasteboard(report.norwegianText(
                            outgoing: from.url.deletingPathExtension().lastPathComponent,
                            incoming: to.url.deletingPathExtension().lastPathComponent
                        )) }
                        Button(lang.t("Lagre", "Save")) { model.saveText(report.norwegianText(
                            outgoing: from.url.deletingPathExtension().lastPathComponent,
                            incoming: to.url.deletingPathExtension().lastPathComponent
                        ), name: lang.t("kvalitetsrapport.txt", "quality-report.txt")) }
                    }
                }
            }
            DisclosureGroup(lang.t("YouTube-beskrivelse", "YouTube Description")) {
                Picker(lang.t("Språk", "Language"), selection: $model.youtubeLanguage) {
                    Text("Norsk").tag("no")
                    Text("English").tag("en")
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 240)
                Text(model.youtubeText.isEmpty ? lang.t(
                    "Tidskoder regnes ut fra bassbyttet når miksen er rendret. Modellen skriver ikke tidene.",
                    "Timestamps are calculated from the bass swap once the mix is rendered. The model does not invent times."
                ) : model.youtubeText)
                    .font(.callout)
                    .textSelection(.enabled)
                HStack {
                    Button(lang.t("Lag tekst", "Generate Text")) { model.makeShowNotes() }
                        .disabled(model.songs.count < 2)
                    Button(lang.t("Kopier", "Copy")) { model.copyToPasteboard(model.youtubeText) }
                        .disabled(model.youtubeText.isEmpty)
                    Button(lang.t("Lagre", "Save")) { model.saveText(model.youtubeText, name: "youtube.txt") }
                        .disabled(model.youtubeText.isEmpty)
                }
            }
        }
        .onChange(of: model.youtubeLanguage) { _, _ in
            if !model.youtubeText.isEmpty { model.makeShowNotes() }
        }
    }
}
#endif
