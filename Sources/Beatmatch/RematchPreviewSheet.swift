#if os(macOS)
import Foundation
import SwiftUI
import BeatmatchEngine

struct RematchPreviewSheet: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    let preview: RematchPreview
    let onDismiss: () -> Void
    let onApply: () -> Void

    private var songByID: [UUID: SongItem] {
        Dictionary(uniqueKeysWithValues: model.songs.map { ($0.id, $0) })
    }

    private var intensityByID: [UUID: Int] {
        let scores = model.displayedIntensity()
        var out: [UUID: Int] = [:]
        for (idx, song) in model.songs.enumerated() {
            let score = idx < scores.count ? scores[idx] : 0.5
            out[song.id] = model.effectiveIntensityLevel(for: song, displayedScore: score)
        }
        return out
    }

    private var beforeScoreByPair: [String: Double] {
        var map: [String: Double] = [:]
        for pair in preview.beforePairScores {
            map["\(pair.fromID.uuidString)->\(pair.toID.uuidString)"] = pair.overall
        }
        return map
    }

    var body: some View {
        let songs = songByID
        let levels = intensityByID
        let scoreDelta = preview.afterAvgScore - preview.beforeAvgScore
        let weakDelta = preview.afterWeakCount - preview.beforeWeakCount

        VStack(spacing: 0) {
            // Header
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(lang.t("Rematch innen intensitet", "Rematch within intensity"))
                        .font(.title3.weight(.semibold))
                    Text(lang.t(
                        "Optimaliserer overganger innenfor hver intensitetsgruppe og broene mellom dem.",
                        "Optimizes transitions inside each intensity group and the bridges between them."
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Text(String(format: "%.1f ms", preview.elapsedMs))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            // Summary metrics
            HStack(spacing: 14) {
                metricCard(
                    title: lang.t("Snittscore", "Average Score"),
                    before: String(format: "%.1f", preview.beforeAvgScore),
                    after: String(format: "%.1f", preview.afterAvgScore),
                    deltaText: String(format: "%+.1f", scoreDelta),
                    deltaColor: scoreDelta > 0.05 ? .green : (scoreDelta < -0.05 ? .orange : .secondary)
                )
                metricCard(
                    title: lang.t("Svake overganger", "Weak Transitions"),
                    before: "\(preview.beforeWeakCount)",
                    after: "\(preview.afterWeakCount)",
                    deltaText: weakDelta == 0 ? "0" : "\(weakDelta > 0 ? "+" : "")\(weakDelta)",
                    deltaColor: weakDelta < 0 ? .green : (weakDelta > 0 ? .red : .secondary)
                )
                metricCard(
                    title: lang.t("Intensitetsgrupper", "Intensity Groups"),
                    before: "\(preview.groupSummaries.count)",
                    after: "\(preview.proposedOrder.count) " + lang.t("låter", "tracks"),
                    deltaText: nil,
                    deltaColor: .secondary
                )
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            if !preview.hasChanges {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    Text(lang.t(
                        "Nåværende rekkefølge er allerede optimal innenfor hver intensitetsgruppe.",
                        "The current order is already optimal within each intensity group."
                    ))
                    .font(.callout)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.bottom, 10)
            }

            // Per-group breakdown
            if !preview.groupSummaries.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(lang.t("Per intensitetsgruppe", "By Intensity Group"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 18)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(preview.groupSummaries) { group in
                                groupChip(group)
                            }
                        }
                        .padding(.horizontal, 18)
                    }
                }
                .padding(.bottom, 10)
            }

            Divider()

            // Proposed order list
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(lang.t("Foreslått rekkefølge", "Proposed Order"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(lang.t("Overgang til neste låt", "Transition to next track"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(preview.proposedOrder.enumerated()), id: \.element) { idx, songID in
                            let song = songs[songID]
                            let level = levels[songID] ?? 2
                            let pair = idx < preview.afterPairScores.count ? preview.afterPairScores[idx] : nil
                            let nextLevel = (idx + 1 < preview.proposedOrder.count) ? levels[preview.proposedOrder[idx + 1]] : nil
                            let isBridge = nextLevel != nil && nextLevel != level
                            let moved = idx < preview.originalOrder.count && preview.originalOrder[idx] != songID
                            let beforePairScore = idx < preview.beforePairScores.count ? preview.beforePairScores[idx].overall : nil

                            trackRow(
                                index: idx,
                                song: song,
                                level: level,
                                moved: moved,
                                pair: pair,
                                isBridge: isBridge,
                                previousSlotScore: beforePairScore
                            )
                            if idx < preview.proposedOrder.count - 1 {
                                Divider().padding(.leading, 44)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Divider()

            // Footer actions
            HStack {
                Text(lang.t(
                    "Lyd, analyse, stems og hot cues beholdes i minne.",
                    "Audio, analysis, stems, and hot cues stay in memory."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button(lang.t("Avbryt", "Cancel")) {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(lang.t("Bruk ny rekkefølge", "Apply New Order")) {
                    onApply()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!preview.hasChanges)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 680, idealWidth: 740, minHeight: 520, idealHeight: 620)
    }

    private func metricCard(
        title: String,
        before: String,
        after: String,
        deltaText: String?,
        deltaColor: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if deltaText != nil {
                    Text(before)
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(after)
                        .font(.title3.weight(.semibold).monospacedDigit())
                } else {
                    Text(before)
                        .font(.title3.weight(.semibold).monospacedDigit())
                    Text("· \(after)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if let deltaText {
                    Text(deltaText)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(deltaColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(deltaColor.opacity(0.14), in: Capsule())
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 1)
        )
    }

    private func groupChip(_ group: RematchGroupSummary) -> some View {
        let delta = group.afterAvgScore - group.beforeAvgScore
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                intensityBadge(group.intensityLevel)
                Text(intensityLabel(group.intensityLevel))
                    .font(.caption.weight(.medium))
                Text("(\(group.trackCount))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if group.trackCount >= 2 {
                HStack(spacing: 4) {
                    Text(String(format: "%.0f → %.0f", group.beforeAvgScore, group.afterAvgScore))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(delta > 0.5 ? .green : .secondary)
                    if group.beforeWeakCount > 0 || group.afterWeakCount > 0 {
                        Text(lang.t(
                            "· svak \(group.beforeWeakCount)→\(group.afterWeakCount)",
                            "· weak \(group.beforeWeakCount)→\(group.afterWeakCount)"
                        ))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(group.afterWeakCount < group.beforeWeakCount ? .green : (group.afterWeakCount > 0 ? .orange : .secondary))
                    }
                }
            } else {
                Text(lang.t("Bro-låt", "Bridge track"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 1)
        )
    }

    private func trackRow(
        index: Int,
        song: SongItem?,
        level: Int,
        moved: Bool,
        pair: TransitionCompatibility?,
        isBridge: Bool,
        previousSlotScore: Double?
    ) -> some View {
        let title = song?.url.deletingPathExtension().lastPathComponent ?? "?"
        let bpmText = song?.analysis.map { String(format: "%.1f BPM", $0.grid.bpm) } ?? "—"
        let keyText = song.flatMap { model.portraits[$0.id]?.keyName }
        let displayKey = (keyText != nil && keyText != "?") ? keyText! : nil

        return HStack(spacing: 8) {
            Text("\(index + 1)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .trailing)

            intensityBadge(level)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.callout)
                        .lineLimit(1)
                    if moved {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 5, height: 5)
                            .help(lang.t("Flyttet i køen", "Moved in queue"))
                    }
                }
                HStack(spacing: 6) {
                    Text(bpmText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if let displayKey {
                        Text("· \(displayKey)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer(minLength: 8)

            if let pair {
                HStack(spacing: 6) {
                    if isBridge {
                        Text(lang.t("BRO", "BRIDGE"))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                    if pair.bpmStretchPercent >= 4.0 {
                        Text(String(format: "%.1f%% BPM", pair.bpmStretchPercent))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(pair.bpmStretchPercent > 12.0 ? .red : .secondary)
                    }
                    if let prev = previousSlotScore, pair.overall - prev >= 5.0 {
                        Image(systemName: "arrow.up.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                    transitionScoreBadge(pair)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
    }

    private func intensityBadge(_ level: Int) -> some View {
        let color: Color = {
            switch level {
            case 1: return .teal
            case 2: return .blue
            case 3: return .orange
            default: return .red
            }
        }()
        return Text("\(level)")
            .font(.caption2.weight(.bold).monospacedDigit())
            .frame(width: 18, height: 18)
            .foregroundStyle(.white)
            .background(color.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
    }

    private func intensityLabel(_ level: Int) -> String {
        switch level {
        case 1: return lang.t("Rolig", "Calm")
        case 2: return lang.t("Moderat", "Moderate")
        case 3: return lang.t("Drivende", "Driving")
        default: return lang.t("Intens", "Intense")
        }
    }

    private func transitionScoreBadge(_ pair: TransitionCompatibility) -> some View {
        let color: Color = pair.isWeak ? .red : (pair.overall >= 75 ? .green : .orange)
        let label = pair.isWeak
            ? String(format: "%.0f · %@", pair.overall, lang.t("Svak", "Weak"))
            : String(format: "%.0f", pair.overall)
        return Text(label)
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .help(String(format: lang.t(
                "Tempo %.0f · Harmoni %.0f · Renhet %.0f · Energi %.0f",
                "Tempo %.0f · Harmony %.0f · Clean %.0f · Energy %.0f"
            ), pair.tempoScore, pair.harmonyScore, pair.clashScore, pair.energyScore))
    }
}
#endif
