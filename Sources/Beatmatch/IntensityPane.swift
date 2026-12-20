#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import BeatmatchEngine

struct IntensityDraft: Equatable {
    var order: [Int]
    var before: IntensityFit
    var after: IntensityFit
}

struct IntensityMark {
    var songID: UUID
    var intensity: Double
    var tip: String
    var userRated: Bool
}

extension PlaylistModel {
    func intensityContext() -> String {
        let parts = zip(intensityCurve.labels, intensityCurve.values).map { label, value in
            "\(label) \(Int((value * 100).rounded()))%"
        }
        let lock = lockSongEnds ? " First and last songs stay in place." : ""
        let source: String
        switch intensitySource {
        case .personal:
            source = " Intensity numbers use the listener's trained model. A song they rated keeps that rating."
        case .ai:
            source = " Intensity numbers use the on-device ratings where a song has one. Saved listener ratings are calibration examples."
        case .acoustic:
            source = " Intensity numbers use acoustic analysis: drums, bass, loudness and pulse. Tempo is a small term, and brightness is not rewarded."
        }
        return "Target intensity curve: " + parts.joined(separator: ", ") + "." + lock + source
    }

    /// Scores the curve and the order solver are looking at.
    func displayedIntensity() -> [Double] {
        let key = currentIntensityCacheKey()
        if let cached = intensityCache, cached.key == key {
            return cached.values
        }
        let acoustic = IntensityScore.scores(
            analyses: songs.map(\.analysis),
            portraits: songs.map { portraits[$0.id] }
        )
        let values: [Double]
        switch intensitySource {
        case .acoustic:
            values = acoustic
        case .ai:
            values = songs.enumerated().map { index, song in
                guard let note = aiIntensity[song.url.path] else { return acoustic[index] }
                return Double(min(100, max(0, note.score))) / 100
            }
        case .personal:
            values = songs.enumerated().map { index, song in
                let saved = savedIntensityRating(for: song)
                let vector = song.analysis.map { IntensityScore.vector($0, portrait: portraits[song.id]) }
                return IntensityPersonal.score(
                    vector: vector,
                    saved: saved,
                    model: intensityModel,
                    fallback: acoustic[index]
                ).value
            }
        }
        intensityCache = (key, values)
        return values
    }

    func intensityFingerprint(_ song: SongItem) -> String {
        song.fingerprint
    }

    func savedIntensityExample(for song: SongItem) -> IntensityExample? {
        exampleByFingerprint[song.fingerprint]
    }

    /// Manual ranking 1–4 set in the playlist on the left, if any.
    func intensityRank(for song: SongItem) -> Int? {
        rankByFingerprint[song.fingerprint]
    }

    /// The listener's own intensity, 0...1: the 0–100 % rating or the 1–4 ranking, whichever was saved last.
    func savedIntensityRating(for song: SongItem) -> Double? {
        let rankEntry = rankEntryByFingerprint[song.fingerprint]
        let example = exampleByFingerprint[song.fingerprint]
        switch (rankEntry, example) {
        case (let r?, let e?):
            return r.updatedAt >= e.updatedAt ? r.rating : e.rating
        case (let r?, nil):
            return r.rating
        case (nil, let e?):
            return e.rating
        case (nil, nil):
            return nil
        }
    }

    /// Saved ratings plus usable rankings, the rows the training and the AI calibration use.
    /// Read-only, so it is safe to call while the views are drawn.
    func intensityTrainingExamples() -> [IntensityExample] {
        return intensityRankings.trainingExamples(merging: intensityExamples.examples)
    }

    /// Rankings whose song is not analysed yet and therefore cannot train yet.
    func intensityRankingsWaitingForAnalysis() -> Int {
        var analyzed = Set<String>()
        analyzed.reserveCapacity(songs.count)
        for song in songs where song.analysis != nil {
            analyzed.insert(song.fingerprint)
        }
        return intensityRankings.rankings.reduce(into: 0) { count, entry in
            if entry.features == nil && !analyzed.contains(entry.fingerprint) {
                count += 1
            }
        }
    }

    func intensityRankingsURL() -> URL {
        trainingDirectory().appendingPathComponent("intensity-rankings.json")
    }

    /// Fills in acoustic numbers for rankings whose song has since been analysed,
    /// and keeps stored numbers in step with the current analysis. Writes only when something changed.
    func refreshIntensityRankFeatures() {
        var store = intensityRankings
        var changed = false
        for song in songs {
            guard let analysis = song.analysis else { continue }
            let fingerprint = intensityFingerprint(song)
            guard var entry = store.entry(fingerprint: fingerprint) else { continue }
            let vector = IntensityScore.vector(analysis, portrait: portraits[song.id])
            if entry.features != vector {
                entry.features = vector
                store.upsert(entry)
                changed = true
            }
        }
        guard changed else { return }
        do {
            try store.write(to: intensityRankingsURL())
            intensityRankings = store
        } catch {
            status = L("Kunne ikke lagre rangeringene.", "Could not save the rankings.")
        }
    }

    /// Sets the manual intensity ranking 1–4 for a song in the left list.
    func setIntensityRank(_ rank: Int, for song: SongItem) {
        guard (1...4).contains(rank) else { return }
        let analysis = song.analysis
        let entry = IntensityRankEntry(
            fingerprint: intensityFingerprint(song),
            path: song.url.path,
            title: song.url.deletingPathExtension().lastPathComponent,
            fileName: song.url.lastPathComponent,
            duration: Double(song.audio.frameCount) / max(song.audio.sampleRate, 1),
            sampleRate: song.audio.sampleRate,
            rank: rank,
            features: analysis.map { IntensityScore.vector($0, portrait: portraits[song.id]) },
            updatedAt: Date()
        )
        var store = intensityRankings
        store.upsert(entry)
        do {
            try store.write(to: intensityRankingsURL())
        } catch {
            status = L("Kunne ikke lagre rangeringen.", "Could not save the ranking.")
            return
        }
        intensityRankings = store
        refreshIntensityRankFeatures()
        if intensitySource == .personal { intensityDraft = nil }
        if selection == song.id { syncIntensityRatingDraft() }
        let percent = Int((entry.rating * 100).rounded())
        status = analysis == nil
            ? L("Rangering \(rank) lagret for \(entry.title). Den brukes i treningen når analysen er ferdig.", "Ranking \(rank) saved for \(entry.title). It will be used for training once analysis finishes.")
            : L("Rangering \(rank) lagret for \(entry.title) (\(percent) %).", "Ranking \(rank) saved for \(entry.title) (\(percent)%).")
    }

    /// Removes the manual ranking for a song. A saved 0–100 % rating is kept.
    func clearIntensityRank(for song: SongItem) {
        var store = intensityRankings
        store.remove(fingerprint: intensityFingerprint(song))
        do {
            try store.write(to: intensityRankingsURL())
        } catch {
            status = L("Kunne ikke fjerne rangeringen.", "Could not remove the ranking.")
            return
        }
        intensityRankings = store
        if intensitySource == .personal { intensityDraft = nil }
        if selection == song.id { syncIntensityRatingDraft() }
        status = L("Rangeringen er fjernet for \(song.url.deletingPathExtension().lastPathComponent).", "Ranking removed for \(song.url.deletingPathExtension().lastPathComponent).")
    }

    func setIntensitySource(_ source: IntensitySource) {
        switch source {
        case .personal where intensityModel == nil:
            status = L("Tren intensitetsmodellen først. Den låses opp etter 3 vurderinger.", "Train the intensity model first. It unlocks after 3 ratings.")
            return
        case .ai where aiIntensity.isEmpty:
            status = L("Kjør Vurder intensitet med AI først.", "Run Rate Intensity with AI first.")
            return
        default:
            break
        }
        intensitySource = source
        intensityDraft = nil
        saveSession()
    }

    func syncIntensityRatingDraft() {
        guard let song = selectedIntensitySong else { return }
        if let saved = savedIntensityRating(for: song) {
            intensityRatingDraft = saved
            return
        }
        guard let index = songs.firstIndex(where: { $0.id == song.id }) else { return }
        let scores = displayedIntensity()
        if scores.indices.contains(index) {
            intensityRatingDraft = scores[index]
        }
    }

    var selectedIntensitySong: SongItem? {
        guard let id = selection else { return nil }
        return song(id)
    }

    /// `~/Library/Application Support/Phadio/training/intensity-examples.json` on the Mac (with fallback to `Beatmatch`).
    /// The file is shared by every playlist.
    func intensityExamplesURL() -> URL {
        trainingDirectory().appendingPathComponent("intensity-examples.json")
    }

    func intensityModelURL() -> URL {
        trainingDirectory().appendingPathComponent("intensity-model.json")
    }

    func reloadIntensityTraining() {
        if let store = try? IntensityExampleStore.read(from: readableTrainingFile("intensity-examples.json")) {
            intensityExamples = store
        }
        if let ranks = try? IntensityRankStore.read(from: readableTrainingFile("intensity-rankings.json")) {
            intensityRankings = ranks
        }
        if let trained = try? IntensityModel.read(from: readableTrainingFile("intensity-model.json")), trained.isCompatible {
            intensityModel = trained
        }
    }

    func saveIntensityRating() {
        guard let song = selectedIntensitySong else { return }
        guard let analysis = song.analysis else {
            status = L("Analysen er ikke ferdig ennå.", "Analysis is not finished yet.")
            return
        }
        let example = IntensityExample(
            fingerprint: intensityFingerprint(song),
            path: song.url.path,
            title: song.url.deletingPathExtension().lastPathComponent,
            fileName: song.url.lastPathComponent,
            duration: Double(song.audio.frameCount) / max(song.audio.sampleRate, 1),
            sampleRate: song.audio.sampleRate,
            features: IntensityScore.vector(analysis, portrait: portraits[song.id]),
            rating: min(1, max(0, intensityRatingDraft)),
            updatedAt: Date()
        )
        var store = intensityExamples
        store.upsert(example)
        do {
            try store.write(to: intensityExamplesURL())
        } catch {
            status = L("Kunne ikke lagre vurderingen.", "Could not save the rating.")
            return
        }
        intensityExamples = store
        intensityRatingDraft = example.rating
        if intensitySource == .personal { intensityDraft = nil }
        status = L("Lagret vurdering på \(Int((example.rating * 100).rounded())) %.", "Saved rating of \(Int((example.rating * 100).rounded()))%.")
    }

    func removeIntensityRating() {
        guard let song = selectedIntensitySong else { return }
        var store = intensityExamples
        store.remove(fingerprint: intensityFingerprint(song))
        do {
            try store.write(to: intensityExamplesURL())
        } catch {
            status = L("Kunne ikke fjerne vurderingen.", "Could not remove the rating.")
            return
        }
        intensityExamples = store
        let fingerprint = intensityFingerprint(song)
        if intensityRankings.entry(fingerprint: fingerprint) != nil {
            var ranks = intensityRankings
            ranks.remove(fingerprint: fingerprint)
            if (try? ranks.write(to: intensityRankingsURL())) != nil {
                intensityRankings = ranks
            }
        }
        if intensitySource == .personal { intensityDraft = nil }
        syncIntensityRatingDraft()
        status = L("Vurderingen er fjernet.", "Rating removed.")
    }

    func trainPersonalIntensity() {
        let training = intensityTrainingExamples()
        guard training.count >= IntensityRidge.minimumSamples else {
            status = L("Vurder eller ranger minst 3 låter først.", "Rate or rank at least 3 songs first.")
            return
        }
        guard let trained = IntensityRidge.train(training) else {
            status = L("Kunne ikke trene intensitetsmodellen.", "Could not train the intensity model.")
            return
        }
        do {
            try trained.write(to: intensityModelURL())
        } catch {
            status = L("Kunne ikke lagre intensitetsmodellen.", "Could not save the intensity model.")
            return
        }
        intensityModel = trained
        intensitySource = .personal
        intensityDraft = nil
        saveSession()
        let error = Int(trained.leaveOneOutMAE.rounded())
        status = L("Intensitetsmodellen er trent på \(trained.sampleCount) låter (snittfeil ±\(error) %).", "Intensity model trained on \(trained.sampleCount) songs (mean error ±\(error)%).")
    }

    func intensitySongs() -> [IntensitySong] {
        let scores = displayedIntensity()
        return zip(songs, scores).map { song, score in
            let bpm = song.analysis.map { IntensityScore.effectiveBPM($0.grid.bpm) }
            return IntensitySong(bpm: bpm, intensity: score)
        }
    }

    func clearAIIntensity() {
        intensityAIToken += 1
        aiIntensity = [:]
        if intensitySource == .ai { intensitySource = .acoustic }
        intensityAIBusy = false
        intensityDraft = nil
        intensityAIStatus = L("AI-vurderingen er fjernet.", "AI rating removed.")
        status = intensityAIStatus
        saveSession()
    }

    /// Asks the on-device model for one song at a time. A missing index in a batch
    /// used to leave most bars unchanged. Each call returns one score, a failure
    /// retries once with a shorter prompt, and the rest of the playlist still runs.
    /// The session is main-actor isolated. Playback keeps the main run loop.
    /// No audio is read here, and this does not use `Task.detached`.
    func rateIntensityWithAI() {
        let blocked = Self.availabilityText()
        if !blocked.isEmpty {
            intensityAIStatus = blocked
            status = blocked
            return
        }
        let pending = songs.filter { $0.analysis != nil }
        guard !pending.isEmpty else {
            intensityAIStatus = L("Analysen er ikke ferdig ennå.", "Analysis is not finished yet.")
            status = intensityAIStatus
            return
        }
        intensityAIToken += 1
        let token = intensityAIToken
        intensityAIBusy = true
        intensityDraft = nil
        let total = pending.count
        let playlistCount = songs.count
        intensityAIStatus = L("Vurderer intensitet med AI (1/\(total))…", "Rating intensity with AI (1/\(total))…")
        status = intensityAIStatus
        let packets: [(path: String, fingerprint: String, line: String)] = pending.map { song in
            let line = IntensityScore.facts(
                name: song.url.deletingPathExtension().lastPathComponent,
                analysis: song.analysis,
                portrait: portraits[song.id]
            )
            return (song.url.path, intensityFingerprint(song), line)
        }
        Task { @MainActor in
            var stored = self.aiIntensity
            for packet in packets {
                stored.removeValue(forKey: packet.path)
            }
            self.aiIntensity = stored
            self.saveSession()
            var rated = 0
            var failed = 0
            for (offset, packet) in packets.enumerated() {
                if token != self.intensityAIToken { return }
                self.intensityAIStatus = L("Vurderer intensitet med AI (\(offset + 1)/\(total))…", "Rating intensity with AI (\(offset + 1)/\(total))…")
                self.status = self.intensityAIStatus
                let examples = self.intensityTrainingExamples()
                let prompt = IntensityPrompt.single(
                    line: packet.line,
                    examples: examples,
                    excludingFingerprint: packet.fingerprint,
                    limit: IntensityPrompt.singleCalibrationLimit
                )
                var result = await Self.modelIntensitySingle(prompt: prompt)
                if token != self.intensityAIToken { return }
                if case .failure = result {
                    let compact = IntensityPrompt.single(
                        line: packet.line,
                        examples: examples,
                        excludingFingerprint: packet.fingerprint,
                        limit: IntensityPrompt.compactCalibrationLimit
                    )
                    result = await Self.modelIntensitySingle(prompt: compact)
                    if token != self.intensityAIToken { return }
                }
                switch result {
                case .failure:
                    failed += 1
                case .success(let note):
                    stored[packet.path] = SavedAIIntensity(score: note.score, reason: note.reason)
                    self.aiIntensity = stored
                    self.intensitySource = .ai
                    self.intensityDraft = nil
                    rated += 1
                    self.saveSession()
                }
            }
            if token != self.intensityAIToken { return }
            self.intensityAIBusy = false
            self.intensityDraft = nil
            self.saveSession()
            let message = IntensityPrompt.report(
                rated: rated,
                playlistCount: playlistCount,
                attempted: total,
                failed: failed
            )
            self.intensityAIStatus = message
            self.status = message
        }
    }

    func setIntensityPoint(_ index: Int, _ value: Double) {
        intensityCurve = intensityCurve.setting(index, to: value)
        intensityDraft = nil
    }

    func commitIntensityCurve() {
        saveSession()
    }

    func applyIntensityPreset(_ curve: IntensityCurve) {
        intensityCurve = curve
        intensityDraft = nil
        saveSession()
    }

    func resetIntensityCurve() {
        applyIntensityPreset(.calmPeakCalm)
    }

    func setIntensityCount(_ count: Int) {
        intensityCurve = intensityCurve.resampled(count: count)
        intensityDraft = nil
        saveSession()
    }

    func setLockSongEnds(_ locked: Bool) {
        lockSongEnds = locked
        intensityDraft = nil
        saveSession()
    }

    func suggestIntensityOrder() {
        guard songs.count >= 2 else {
            status = L("Trenger minst to låter for å foreslå en rekkefølge.", "Need at least two songs to suggest an order.")
            return
        }
        let rated = intensitySongs()
        let current = Array(rated.indices)
        let before = IntensityPlanner.assess(order: current, songs: rated, curve: intensityCurve)
        let plan = IntensityPlanner.plan(songs: rated, curve: intensityCurve, lockEnds: lockSongEnds)
        if plan.order == current {
            intensityDraft = nil
            status = L("Rekkefølgen treffer kurven allerede (\(plan.fit.percent) %).", "The order already matches the curve (\(plan.fit.percent)%).")
            return
        }
        intensityDraft = IntensityDraft(order: plan.order, before: before, after: plan.fit)
        status = L("Forslaget er \(plan.fit.percent) % treff. Spillelisten er ikke flyttet.", "Suggestion is a \(plan.fit.percent)% match. Playlist has not been changed.")
    }

    func applyIntensityOrder() {
        guard let draft = intensityDraft,
              draft.order.count == songs.count,
              Set(draft.order) == Set(songs.indices) else {
            intensityDraft = nil
            return
        }
        songs = draft.order.map { songs[$0] }
        intensityDraft = nil
        saveSession()
        refreshBriefs()
        haltPlayback()
        status = L("Rekkefølgen følger intensitetskurven.", "Order now follows the intensity curve.")
    }

    func discardIntensityOrder() {
        intensityDraft = nil
        status = L("Forslaget er forkastet.", "Suggestion discarded.")
    }
}

private struct IntensityPresetChoice: Identifiable {
    var title: String
    var help: String
    var curve: IntensityCurve
    var id: String { title }
}

private let intensityPresets = [
    IntensityPresetChoice(
        title: "Rolig – topp – rolig",
        help: "Rolige kanter og en topp i midten",
        curve: .calmPeakCalm
    ),
    IntensityPresetChoice(
        title: "Jevn oppbygging",
        help: "Stiger jevnt fra start til slutt",
        curve: .steadyBuild
    ),
    IntensityPresetChoice(
        title: "To topper",
        help: "To topper, med roligere partier mellom",
        curve: .twoPeaks
    ),
    IntensityPresetChoice(
        title: "Flat",
        help: "Samme intensitet hele veien",
        curve: .flat
    )
]

final class IntensityPointer: ObservableObject {
    @Published var text = ""
}

struct IntensityPlot {
    var size: CGSize

    var plot: CGRect {
        CGRect(x: 54, y: 16, width: max(1, size.width - 66), height: max(1, size.height - 40))
    }

    func column(index: Int, count: Int) -> CGRect {
        let center = x(IntensityCurve.slot(index, of: max(count, 1)))
        let width = max(14, plot.width / CGFloat(max(count, 1)) * 0.8)
        return CGRect(x: center - width / 2, y: plot.minY, width: min(width, plot.width), height: plot.height)
    }

    func bar(index: Int, count: Int, intensity: Double) -> CGRect {
        let column = column(index: index, count: count)
        let drawn = min(column.width, max(4, column.width * 0.72))
        let top = y(intensity)
        return CGRect(x: column.midX - drawn / 2, y: top, width: drawn, height: max(2, plot.maxY - top))
    }

    func knob(index: Int, count: Int, value: Double) -> CGPoint {
        let position = count > 1 ? Double(index) / Double(count - 1) : 0
        return CGPoint(x: x(position), y: y(value))
    }

    func x(_ position: Double) -> CGFloat {
        plot.minX + CGFloat(min(1, max(0, position))) * plot.width
    }

    func y(_ value: Double) -> CGFloat {
        plot.minY + CGFloat(1 - min(1, max(0, value))) * plot.height
    }

    func value(atY y: CGFloat) -> Double {
        guard plot.height > 1 else { return 0.5 }
        let fraction = (y - plot.minY) / plot.height
        return min(1, max(0, 1 - Double(fraction)))
    }
}

@MainActor
struct IntensityPane: View {
    @ObservedObject var model: PlaylistModel
    @ObservedObject private var lang = LanguageStore.shared
    @StateObject private var pointer = IntensityPointer()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading
            chart
            Text(pointer.text.isEmpty ? lang.t("Dra punktene opp eller ned. Høyere kurve er mer intensitet. Klikk en stolpe for å velge låten.", "Drag points up or down. Higher curve means more intensity. Click a bar to select the song.") : pointer.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
            ratingBar
            trainingStrip
            presets
            controls
            proposal
        }
        .onAppear { model.syncIntensityRatingDraft() }
        .onChange(of: model.selection) { _, _ in
            model.syncIntensityRatingDraft()
        }
    }

    private var scores: [Double] {
        model.displayedIntensity()
    }

    private var marks: [IntensityMark] {
        zip(model.songs, scores).map { song, score in
            IntensityMark(
                songID: song.id,
                intensity: score,
                tip: tip(song, score),
                userRated: model.savedIntensityRating(for: song) != nil
            )
        }
    }

    private func tip(_ song: SongItem, _ score: Double) -> String {
        let name = song.url.deletingPathExtension().lastPathComponent
        let percent = Int((score * 100).rounded())
        let bpm = song.analysis.map { String(format: "%.0f slag/min", $0.grid.bpm) } ?? "ikke analysert"
        var lines = ["\(name) · \(percent) % · \(bpm)"]
        if let saved = model.savedIntensityRating(for: song) {
            lines.append("Din vurdering \(Int((saved * 100).rounded())) %")
        }
        if let rank = model.intensityRank(for: song) {
            lines.append("Din rangering \(rank) av 4")
        } else if model.intensitySource == .personal, model.intensityModel != nil, song.analysis != nil {
            lines.append("Egen modell")
        }
        if model.intensitySource == .ai, let note = model.aiIntensity[song.url.path], !note.reason.isEmpty {
            lines.append(note.reason)
        }
        return lines.joined(separator: "\n")
    }

    private var fit: IntensityFit {
        let rated = model.intensitySongs()
        return IntensityPlanner.assess(order: Array(rated.indices), songs: rated, curve: model.intensityCurve)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 6) {
            titleRow
            sourceRow
            Text(lang.t("Nåværende rekkefølge treffer kurven \(fit.percent) %.", "Current order matches the curve \(fit.percent)%."))
                .font(.callout)
                .foregroundStyle(.secondary)
            if model.songs.contains(where: { $0.analysis == nil }) {
                Text(lang.t("Låter som ikke er ferdig analysert telles som middels.", "Songs not yet analysed count as medium."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var titleRow: some View {
        HStack(spacing: 8) {
            Text(lang.t("Intensitetskurve", "Intensity Curve"))
                .font(.headline)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Button(lang.t("Vurder intensitet med AI", "Rate Intensity with AI")) { model.rateIntensityWithAI() }
                    .disabled(model.intensityAIBusy || model.songs.isEmpty)
                    .help(aiButtonHelp)
                if model.intensityTrainingExamples().count > 0 {
                    Text(lang.t("bruker \(model.intensityTrainingExamples().count) lagrede eksempler", "using \(model.intensityTrainingExamples().count) saved examples"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Button(lang.t("Foreslå rekkefølge", "Suggest Order")) { model.suggestIntensityOrder() }
                .disabled(model.songs.count < 2)
                .help("Finn en rekkefølge som følger den valgte kilden, lydanalyse, egen modell eller AI-intensitet, og unngår store hopp i tempo. Spillelisten endres ikke før du trykker Bruk rekkefølge.")
        }
    }

    private var sourceRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.intensityAIBusy || !model.intensityAIStatus.isEmpty {
                Text(model.intensityAIStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack(spacing: 8) {
                Picker(lang.t("Kilde", "Source"), selection: Binding(
                    get: { model.intensitySource },
                    set: { model.setIntensitySource($0) }
                )) {
                    ForEach(IntensitySource.allCases, id: \.self) { source in
                        Text(source.title).tag(source)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                .disabled(model.intensityAIBusy)
                .help("Lydanalyse bruker målingen. Egen modell bruker vurderingene du har lagret. AI-intensitet bruker Apple Intelligence.")
                if !model.aiIntensity.isEmpty {
                    Button(lang.t("Fjern AI", "Clear AI")) { model.clearAIIntensity() }
                        .disabled(model.intensityAIBusy)
                        .help("Glem AI-vurderingene for denne spillelisten. Lagrede egne vurderinger blir stående.")
                }
            }
        }
    }

    private var aiButtonHelp: String {
        let count = model.intensityTrainingExamples().count
        if count > 0 {
            return "Ber Apple Intelligence vurdere opplevd intensitet. Bruker \(count) lagrede eksempler. Avspillingen fortsetter."
        }
        return "Ber Apple Intelligence vurdere opplevd intensitet ut fra tallene. Avspillingen fortsetter."
    }

    private var ratingBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let song = model.selectedIntensitySong {
                Text(song.url.deletingPathExtension().lastPathComponent)
                    .font(.callout)
                    .lineLimit(1)
                HStack(spacing: 12) {
                    MixerRotaryKnob(
                        title: "Vurdering",
                        value: Binding(
                            get: { (model.intensityRatingDraft * 100).rounded() },
                            set: { model.intensityRatingDraft = min(1, max(0, $0 / 100.0)) }
                        ),
                        range: 0...100,
                        step: 1,
                        defaultValue: 50,
                        format: "%.0f %%",
                        accent: .orange,
                        diameter: 44,
                        compactInline: true,
                        helpText: lang.t("Intensitetsvurdering for valgt låt", "Intensity rating for selected song")
                    )
                }
                ratingButtons(song)
            } else {
                Text(lang.t("Velg en låt for å lagre en intensitetsvurdering.", "Select a song to save an intensity rating."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func ratingButtons(_ song: SongItem) -> some View {
        HStack(spacing: 8) {
            Button(lang.t("Lagre vurdering", "Save Rating")) { model.saveIntensityRating() }
                .disabled(song.analysis == nil)
                .help(song.analysis == nil ? "Analysen er ikke ferdig ennå." : "Lagre intensiteten. Den huskes på tvers av spillelister.")
            if model.savedIntensityExample(for: song) != nil || model.intensityRank(for: song) != nil {
                Button(lang.t("Fjern vurdering", "Remove Rating")) { model.removeIntensityRating() }
                    .help("Slett den lagrede vurderingen for denne låten.")
            }
        }
    }

    private var trainingStrip: some View {
        let count = model.intensityTrainingExamples().count
        let ranked = model.intensityRankings.rankings.count
        let waiting = model.intensityRankingsWaitingForAnalysis()
        return VStack(alignment: .leading, spacing: 4) {
            Text(lang.t("Lagrede vurderinger: \(count)", "Saved ratings: \(count)"))
                .font(.callout)
            if ranked > 0 {
                Text(waiting > 0
                    ? "Rangeringer 1–4 i listen: \(ranked) (\(waiting) venter på analyse)"
                    : "Rangeringer 1–4 i listen: \(ranked)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            trainingStatus(count)
            Text(L("Lagret i ", "Saved in ") + model.trainingDirectory().path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .help("Vurderinger, rangeringer, modeller og treningsmerker lagres her og blir liggende.")
            Button(lang.t("Tren intensitetsmodell", "Train Intensity Model")) { model.trainPersonalIntensity() }
                .disabled(count < IntensityRidge.minimumSamples)
                .help(count < IntensityRidge.minimumSamples
                    ? "Vurder eller ranger minst 3 låter først"
                    : "Tren en lokal modell på de lagrede vurderingene og bruk den på spillelisten.")
        }
    }

    private func trainingStatus(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let trained = model.intensityModel {
                Text(lang.t("Modell trent (\(trained.sampleCount) låter, snittfeil ±\(Int(trained.leaveOneOutMAE.rounded())) %)", "Model trained (\(trained.sampleCount) songs, avg error ±\(Int(trained.leaveOneOutMAE.rounded()))%)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(lang.t("Modellen låses opp etter 3 vurderinger.", "Model unlocks after 3 ratings."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if count > 0 {
                Text(lang.t("AI-vurdering bruker \(count) lagrede eksempler.", "AI rating uses \(count) saved examples."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var chart: some View {
        let rated = marks
        return Canvas { context, size in
            draw(context: context, size: size, marks: rated, hovered: model.hoveredSongID)
        }
        .frame(height: 230)
        .background(Color.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
        .overlay(IntensityMonitor(
            values: model.intensityCurve.values,
            labels: model.intensityCurve.labels,
            marks: rated,
            onChange: { index, value in
                model.setIntensityPoint(index, value)
            },
            onCommit: { model.commitIntensityCurve() },
            onSong: { id in
                if model.hoveredSongID != id { model.hoveredSongID = id }
            },
            onSelect: { id in
                model.selection = id
                model.hoveredSongID = id
            },
            onCaption: { text in
                if pointer.text != text { pointer.text = text }
            }
        ))
        .accessibilityLabel(lang.t("Intensitetskurve", "Intensity Curve"))
        .help(lang.t("Dra punktene opp eller ned. Klikk en stolpe for å velge låten.", "Drag points up or down. Click a bar to select the song."))
    }

    private var presets: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(intensityPresets) { preset in
                    Button(preset.title) { model.applyIntensityPreset(preset.curve) }
                        .buttonStyle(.plain)
                        .font(.callout)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .foregroundStyle(model.intensityCurve == preset.curve ? Color.accentColor : Color.primary)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                        .help(preset.help)
                }
                Button(lang.t("Nullstill", "Reset")) { model.resetIntensityCurve() }
                    .buttonStyle(.plain)
                    .font(.callout)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .foregroundStyle(Color.secondary)
                    .help(lang.t("Sett kurven tilbake til rolig, topp, rolig", "Reset curve to calm, peak, calm"))
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Toggle(lang.t("Lås første og siste låt", "Lock first and last song"), isOn: Binding(
                    get: { model.lockSongEnds },
                    set: { model.setLockSongEnds($0) }
                ))
                .help(lang.t("Behold introen og outroen når rekkefølgen foreslås.", "Keep the intro and outro fixed when suggesting order."))
            }
            Picker(lang.t("Punkter", "Points"), selection: Binding(
                get: { model.intensityCurve.values.count },
                set: { model.setIntensityCount($0) }
            )) {
                ForEach(5...9, id: \.self) { count in
                    Text("\(count)").tag(count)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)
        }
    }

    @ViewBuilder
    private var proposal: some View {
        if let draft = model.intensityDraft {
            VStack(alignment: .leading, spacing: 6) {
                Text(lang.t("Nå \(draft.before.percent) % treff · forslag \(draft.after.percent) % treff", "Now \(draft.before.percent)% match · suggestion \(draft.after.percent)% match"))
                    .font(.callout)
                Text("Intensitet \(Int((draft.after.intensity * 100).rounded())) % · tempo \(Int((draft.after.tempo * 100).rounded())) %. Stiplet linje er forslaget.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(orderLine(draft))
                    .font(.caption)
                    .lineLimit(3)
                HStack {
                    Button(lang.t("Bruk rekkefølge", "Apply Order")) { model.applyIntensityOrder() }
                    Button(lang.t("Forkast", "Discard")) { model.discardIntensityOrder() }
                }
            }
        }
    }

    private func orderLine(_ draft: IntensityDraft) -> String {
        draft.order.enumerated().map { slot, index in
            let name = model.songs.indices.contains(index)
                ? model.songs[index].url.deletingPathExtension().lastPathComponent
                : "?"
            return "\(slot + 1). \(name)"
        }.joined(separator: "  ·  ")
    }

    private func draw(context: GraphicsContext, size: CGSize, marks: [IntensityMark], hovered: UUID?) {
        let plot = IntensityPlot(size: size)
        let curve = model.intensityCurve
        context.fill(Path(plot.plot), with: .color(.white.opacity(0.03)))
        for level in [0.0, 0.5, 1.0] {
            var line = Path()
            line.move(to: CGPoint(x: plot.plot.minX, y: plot.y(level)))
            line.addLine(to: CGPoint(x: plot.plot.maxX, y: plot.y(level)))
            context.stroke(line, with: .color(.white.opacity(0.12)), lineWidth: 1)
        }
        drawCaption(context, lang.t("Høy", "High"), at: CGPoint(x: 4, y: plot.y(1) - 2))
        drawCaption(context, "Middels", at: CGPoint(x: 4, y: plot.y(0.5) - 8))
        drawCaption(context, "Lav", at: CGPoint(x: 4, y: plot.y(0) - 14))
        drawCaption(context, "Start", at: CGPoint(x: plot.plot.minX, y: plot.plot.maxY + 4))
        drawCaption(context, "Slutt", at: CGPoint(x: plot.plot.maxX - 28, y: plot.plot.maxY + 4))
        drawSongs(context, plot: plot, marks: marks, hovered: hovered)
        if let draft = model.intensityDraft, draft.order.count == marks.count {
            var proposed: [CGPoint] = []
            for (slot, index) in draft.order.enumerated() where marks.indices.contains(index) {
                let position = IntensityCurve.slot(slot, of: draft.order.count)
                proposed.append(CGPoint(x: plot.x(position), y: plot.y(marks[index].intensity)))
            }
            context.stroke(dashed(proposed), with: .color(.white.opacity(0.8)), lineWidth: 1.4)
        }
        let samples = (0...72).map { step -> CGPoint in
            let position = Double(step) / 72
            return CGPoint(x: plot.x(position), y: plot.y(curve.value(at: position)))
        }
        context.stroke(polyline(samples), with: .color(Color.accentColor.opacity(0.35)), lineWidth: 7)
        context.stroke(polyline(samples), with: .color(Color.accentColor), lineWidth: 2.2)
        for index in curve.values.indices {
            let center = CGPoint(x: plot.x(curve.position(of: index)), y: plot.y(curve.values[index]))
            var track = Path()
            track.move(to: CGPoint(x: center.x, y: plot.plot.minY))
            track.addLine(to: CGPoint(x: center.x, y: plot.plot.maxY))
            context.stroke(track, with: .color(.white.opacity(0.16)), lineWidth: 1)
            context.fill(disk(center, radius: 7), with: .color(Color.accentColor))
            context.stroke(disk(center, radius: 7), with: .color(.white), lineWidth: 1.5)
        }
    }

    private func drawSongs(_ context: GraphicsContext, plot: IntensityPlot, marks: [IntensityMark], hovered: UUID?) {
        guard !marks.isEmpty else { return }
        let count = marks.count
        var dots: [CGPoint] = []
        for (index, mark) in marks.enumerated() {
            let rect = plot.bar(index: index, count: count, intensity: mark.intensity)
            let hot = mark.songID == hovered
            context.fill(Path(rect), with: .color(hot ? Color.cyan.opacity(0.85) : Color.white.opacity(0.16)))
            if hot {
                context.stroke(Path(rect.insetBy(dx: -1.5, dy: -1.5)), with: .color(Color.cyan), lineWidth: 2)
            }
            dots.append(CGPoint(x: rect.midX, y: rect.minY))
        }
        context.stroke(polyline(dots), with: .color(.white.opacity(0.28)), lineWidth: 1)
        for (index, dot) in dots.enumerated() {
            let hot = marks[index].songID == hovered
            context.fill(disk(dot, radius: hot ? 5.5 : 3), with: .color(hot ? Color.cyan : Color.white.opacity(0.85)))
            if marks[index].userRated {
                context.stroke(disk(dot, radius: hot ? 8 : 6.5), with: .color(Color.white), lineWidth: 1.4)
            }
        }
    }

    private func drawCaption(_ context: GraphicsContext, _ text: String, at point: CGPoint) {
        context.draw(Text(text).font(.caption2).foregroundStyle(Color.white.opacity(0.7)), at: point, anchor: .topLeading)
    }

    private func polyline(_ points: [CGPoint]) -> Path {
        var path = Path()
        for (index, point) in points.enumerated() {
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }

    private func dashed(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard points.count >= 2 else { return path }
        for index in 0..<(points.count - 1) {
            let start = points[index]
            let end = points[index + 1]
            let mid = CGPoint(x: start.x + (end.x - start.x) * 0.62, y: start.y + (end.y - start.y) * 0.62)
            path.move(to: start)
            path.addLine(to: mid)
        }
        return path
    }

    private func disk(_ center: CGPoint, radius: CGFloat) -> Path {
        var path = Path()
        let steps = 16
        for step in 0...steps {
            let angle = Double(step) / Double(steps) * 2 * Double.pi
            let point = CGPoint(
                x: center.x + CGFloat(cos(angle)) * radius,
                y: center.y + CGFloat(sin(angle)) * radius
            )
            if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}

@MainActor
private struct IntensityMonitor: NSViewRepresentable {
    var values: [Double]
    var labels: [String]
    var marks: [IntensityMark]
    var onChange: (Int, Double) -> Void
    var onCommit: () -> Void
    var onSong: (UUID?) -> Void
    var onSelect: (UUID) -> Void
    var onCaption: (String) -> Void

    func makeNSView(context: Context) -> IntensitySurface {
        let view = IntensitySurface()
        apply(view)
        return view
    }

    func updateNSView(_ nsView: IntensitySurface, context: Context) {
        apply(nsView)
    }

    private func apply(_ view: IntensitySurface) {
        view.values = values
        view.labels = labels
        view.marks = marks
        view.onChange = onChange
        view.onCommit = onCommit
        view.onSong = onSong
        view.onSelect = onSelect
        view.onCaption = onCaption
    }
}

final class IntensitySurface: NSView {
    var values: [Double] = []
    var labels: [String] = []
    var marks: [IntensityMark] = []
    var onChange: ((Int, Double) -> Void)?
    var onCommit: (() -> Void)?
    var onSong: ((UUID?) -> Void)?
    var onSelect: ((UUID) -> Void)?
    var onCaption: ((String) -> Void)?
    private var drag: Int?
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ensureTracking()
    }

    override func layout() {
        super.layout()
        ensureTracking()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let index = knob(at: point) {
            beginDrag(index, y: point.y)
            return
        }
        if let song = song(at: point) {
            onSelect?(song.id)
            onSong?(song.id)
            show(song.tip)
            return
        }
        if let index = track(at: point) {
            beginDrag(index, y: point.y)
        }
    }

    private func beginDrag(_ index: Int, y: CGFloat) {
        drag = index
        NSCursor.resizeUpDown.set()
        onSong?(nil)
        send(index, y: y)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let point = convert(event.locationInWindow, from: nil)
        send(drag, y: point.y)
    }

    override func mouseUp(with event: NSEvent) {
        guard drag != nil else { return }
        drag = nil
        NSCursor.arrow.set()
        onCommit?()
    }

    override func mouseMoved(with event: NSEvent) {
        if drag != nil { return }
        let point = convert(event.locationInWindow, from: nil)
        if let index = knob(at: point), index < values.count {
            NSCursor.resizeUpDown.set()
            let label = index < labels.count ? labels[index] : ""
            let text = "\(label) · \(Int((values[index] * 100).rounded())) %"
            onSong?(nil)
            show(text)
            return
        }
        NSCursor.arrow.set()
        if let found = song(at: point) {
            onSong?(found.id)
            show(found.tip)
        } else {
            onSong?(nil)
            show("")
        }
    }

    override func mouseExited(with event: NSEvent) {
        if drag != nil { return }
        NSCursor.arrow.set()
        onSong?(nil)
        show("")
    }

    private func show(_ text: String) {
        toolTip = text.isEmpty ? nil : text
        onCaption?(text)
    }

    private func send(_ index: Int, y: CGFloat) {
        let plot = IntensityPlot(size: bounds.size)
        let value = plot.value(atY: y)
        onChange?(index, value)
        let label = index < labels.count ? labels[index] : ""
        show("\(label) · \(Int((value * 100).rounded())) %")
    }

    private func knob(at point: CGPoint) -> Int? {
        let plot = IntensityPlot(size: bounds.size)
        var best: (Int, CGFloat)?
        for index in values.indices {
            let center = plot.knob(index: index, count: values.count, value: values[index])
            let dx = point.x - center.x
            let dy = point.y - center.y
            let distance = (dx * dx + dy * dy).squareRoot()
            if distance < 14, best == nil || distance < best!.1 {
                best = (index, distance)
            }
        }
        return best?.0
    }

    private func track(at point: CGPoint) -> Int? {
        let plot = IntensityPlot(size: bounds.size)
        guard point.y >= plot.plot.minY - 8, point.y <= plot.plot.maxY + 8 else { return nil }
        var best: (Int, CGFloat)?
        for index in values.indices {
            let center = plot.knob(index: index, count: values.count, value: values[index])
            let distance = abs(point.x - center.x)
            if distance < 12, best == nil || distance < best!.1 {
                best = (index, distance)
            }
        }
        return best?.0
    }

    private func song(at point: CGPoint) -> (id: UUID, tip: String)? {
        let plot = IntensityPlot(size: bounds.size)
        var best: (UUID, CGFloat, String)?
        for (index, mark) in marks.enumerated() {
            let column = plot.column(index: index, count: marks.count)
            guard column.contains(point) else { continue }
            let distance = abs(point.x - column.midX)
            if best == nil || distance < best!.1 {
                best = (mark.songID, distance, mark.tip)
            }
        }
        return best.map { ($0.0, $0.2) }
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
#endif
