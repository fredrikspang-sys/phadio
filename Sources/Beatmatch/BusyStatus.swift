import SwiftUI

/// Samlet oversikt over alt Beatmatch regner på. Avledes kun fra publisert tilstand som
/// allerede ryddes av hver jobb (defer/ferdig/feil), så indikatoren kan aldri bli hengende.
struct BusyActivity {
    var label: String
    /// True når det som beregnes gjelder lyden som spilles av (overgang/forhåndsvisning).
    var blocksPlayback: Bool
}

@MainActor
extension PlaylistModel {
    var busyActivity: BusyActivity? {
        if preparingToken != 0 { return BusyActivity(label: L("Beregner overgang…", "Calculating transition…"), blocksPlayback: true) }
        if busyCount > 0 {
            let kind = busyKind.isEmpty ? L("Beregner overgang…", "Calculating transition…") : busyKind
            let isMixRender = kind == "Rendrer miks…" || kind == "Rendering mix…"
            return BusyActivity(label: kind, blocksPlayback: !isMixRender)
        }
        let pending = songs.filter { $0.analysis == nil }.count + importingPaths.count
        if pending > 0 {
            let total = songs.count + importingPaths.count
            let done = max(0, total - pending)
            return BusyActivity(
                label: total > 1
                    ? L("Analyserer låter… \(done)/\(total)", "Analysing songs… \(done)/\(total)")
                    : L("Analyserer låt…", "Analysing song…"),
                blocksPlayback: false
            )
        }
        if !waveformBusy.isEmpty { return BusyActivity(label: L("Regner ut bølgeform…", "Computing waveform…"), blocksPlayback: false) }
        if assistantBusy { return BusyActivity(label: L("Foreslår overgang…", "Suggesting transition…"), blocksPlayback: false) }
        if intensityAIBusy { return BusyActivity(label: L("Vurderer intensitet…", "Rating intensity…"), blocksPlayback: false) }
        if trainingBusy { return BusyActivity(label: L("Trener modell…", "Training model…"), blocksPlayback: false) }
        return nil
    }
}

/// Oransje statuspille ved avspillingsknappene; liten grønn «Klar»-prikk når alt er ferdig.
struct BusyPill: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared

    var body: some View {
        if let activity = model.busyActivity {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(activity.label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.orange.opacity(0.18), in: Capsule())
            .overlay(Capsule().stroke(Color.orange, lineWidth: 1))
            .help(lang.t("Vent med avspilling til beregningen er ferdig.", "Wait for the calculation to finish before playing."))
            .accessibilityLabel(activity.label)
        } else {
            HStack(spacing: 4) {
                Circle().fill(Color.green).frame(width: 7, height: 7)
                Text(lang.t("Klar", "Ready"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .help(lang.t("Klar til avspilling.", "Ready to play."))
            .accessibilityLabel(lang.t("Klar til avspilling", "Ready to play"))
        }
    }
}

/// Liten flytende pille øverst til høyre i bølgeformen når den valgte overgangen beregnes.
struct WaveBusyOverlay: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared

    var body: some View {
        let _ = lang.language
        if let activity = model.busyActivity, activity.blocksPlayback {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(activity.label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .fixedSize()
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.orange.opacity(0.8), lineWidth: 1))
            .padding(8)
            .allowsHitTesting(false)
        }
    }
}
