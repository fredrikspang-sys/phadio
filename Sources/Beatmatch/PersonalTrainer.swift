#if os(macOS)
import Foundation
import BeatmatchEngine
#if canImport(CreateML) && canImport(CoreML)
@preconcurrency import Combine
import CoreML
import CreateML
#endif

struct ModelVersionIndex: Codable, Equatable, Sendable {
    var current: Int
    var versions: [Int]
}

#if canImport(CreateML) && canImport(CoreML)
@available(macOS 14, *)
@MainActor
final class PersonalTrainer {
    static let shared = PersonalTrainer()
    private var job: MLJob<MLSoundClassifier>?
    private var bag = Set<AnyCancellable>()
    private var cancelled = false
    private var saved = false

    func cancel() {
        cancelled = true
        job?.cancel()
    }

    func start(model: PlaylistModel) {
        cancelled = false
        saved = false
        bag.removeAll()
        job = nil
        let catalog = model.trainingCatalog
        let songs = model.songs
        let hashes = Dictionary(uniqueKeysWithValues: songs.map { ($0.url.path, model.fileHash($0.url)) })
        let directory = model.trainingDirectory()
        Task { @MainActor in
            let exported = await PlaylistModel.performOffMain { @Sendable () -> URL in
                try Self.export(catalog: catalog, songs: songs, hashes: hashes)
            }
            guard !self.cancelled else {
                model.trainingBusy = false
                model.trainingNote = "Treningen er avbrutt. Eldre modeller ligger urørt."
                return
            }
            switch exported {
            case .failure(let error):
                model.trainingBusy = false
                model.trainingNote = error.message
            case .success(let root):
                self.begin(root: root, directory: directory, model: model)
            }
        }
    }

    private func begin(root: URL, directory: URL, model: PlaylistModel) {
        do {
            let session = FileManager.default.temporaryDirectory.appendingPathComponent("beatmatch-session-\(UUID().uuidString)", isDirectory: true)
            let parameters = MLSoundClassifier.ModelParameters()
            let sessionParameters = MLTrainingSessionParameters(
                sessionDirectory: session,
                reportInterval: 1,
                checkpointInterval: 5,
                iterations: 25
            )
            let job = try MLSoundClassifier.train(
                trainingData: .labeledDirectories(at: root),
                parameters: parameters,
                sessionParameters: sessionParameters
            )
            self.job = job
            model.trainingNote = "Trener på de bekreftede klippene…"
            job.progress.publisher(for: \.fractionCompleted)
                .receive(on: DispatchQueue.main)
                .sink { fraction in
                    model.trainingProgress = fraction
                    model.trainingNote = String(format: "Trener… %.0f %%", fraction * 100)
                }
                .store(in: &bag)
            job.result.sink { completion in
                if case .failure(let error) = completion {
                    Task { @MainActor in
                        self.cleanup(root)
                        guard !self.saved else { return }
                        model.trainingBusy = false
                        model.trainingNote = self.cancelled
                            ? "Treningen er avbrutt. Eldre modeller ligger urørt."
                            : "Treningen stoppet: \(error.localizedDescription)"
                    }
                }
            } receiveValue: { classifier in
                Task { @MainActor in
                    self.keep(classifier, directory: directory, root: root, model: model)
                }
            }
            .store(in: &bag)
        } catch {
            cleanup(root)
            model.trainingBusy = false
            model.trainingNote = "Treningen startet ikke: \(error.localizedDescription)"
        }
    }

    private func keep(_ classifier: MLSoundClassifier, directory: URL, root: URL, model: PlaylistModel) {
        defer { cleanup(root) }
        guard !cancelled, !saved else {
            model.trainingBusy = false
            model.trainingNote = "Treningen er avbrutt. Eldre modeller ligger urørt."
            return
        }
        saved = true
        do {
            let report = Self.report(classifier)
            var index = Self.loadIndex(directory)
            let version = (index.versions.max() ?? 0) + 1
            let written = directory.appendingPathComponent("model-v\(version).mlmodel")
            try classifier.write(
                to: written,
                metadata: MLModelMetadata(
                    author: "Beatmatch",
                    shortDescription: "Personlig lydmodell",
                    version: "\(version)"
                )
            )
            let compiled = try MLModel.compileModel(at: written)
            let dest = directory.appendingPathComponent("model-v\(version).mlmodelc")
            if !FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.copyItem(at: compiled, to: dest)
            }
            index.versions.append(version)
            index.current = version
            let data = try JSONEncoder().encode(index)
            try data.write(to: directory.appendingPathComponent("versions.json"))
            try report.write(to: directory.appendingPathComponent("model-v\(version).txt"), atomically: true, encoding: .utf8)
            model.trainingBusy = false
            model.trainingProgress = 1
            model.trainingNote = "Modell v\(version) er lagret.\n\(report)"
            model.rescanScores()
        } catch {
            model.trainingBusy = false
            model.trainingNote = "Modellen ble trent, men kunne ikke lagres: \(error.localizedDescription)"
        }
    }

    nonisolated private static func loadIndex(_ directory: URL) -> ModelVersionIndex {
        let url = directory.appendingPathComponent("versions.json")
        guard let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(ModelVersionIndex.self, from: data) else {
            return ModelVersionIndex(current: 0, versions: [])
        }
        return index
    }

    nonisolated private static func report(_ classifier: MLSoundClassifier) -> String {
        let accuracy = max(0, min(1, 1 - classifier.validationMetrics.classificationError)) * 100
        var lines = [String(format: "Validering totalt: %.0f %% riktig.", accuracy)]
        let csv = FileManager.default.temporaryDirectory.appendingPathComponent("beatmatch-metrics-\(UUID().uuidString).csv")
        if (try? classifier.validationMetrics.precisionRecall.writeCSV(to: csv)) != nil,
           let text = try? String(contentsOf: csv, encoding: .utf8) {
            lines.append(contentsOf: perLabel(text))
            try? FileManager.default.removeItem(at: csv)
        }
        return lines.joined(separator: "\n")
    }

    nonisolated private static func perLabel(_ csv: String) -> [String] {
        let rows = csv.split(whereSeparator: \.isNewline).map { line -> [String] in
            line.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
            }
        }
        guard let header = rows.first, header.count >= 2 else { return [] }
        let lower = header.map { $0.lowercased() }
        let labelColumn = lower.firstIndex { $0.contains("label") || $0.contains("class") || $0.contains("kategori") } ?? 0
        guard let precisionColumn = lower.firstIndex(where: { $0.contains("precision") || $0.contains("presisjon") }) else { return [] }
        let recallColumn = lower.firstIndex { $0.contains("recall") || $0.contains("dekn") }
        return rows.dropFirst().compactMap { row in
            guard row.count > max(labelColumn, precisionColumn) else { return nil }
            let label = row[labelColumn]
            guard !label.isEmpty else { return nil }
            let precision = percent(row[precisionColumn])
            if let recallColumn, row.count > recallColumn {
                return String(format: "%@: presisjon %.0f %%, dekning %.0f %%", label, precision, percent(row[recallColumn]))
            }
            return String(format: "%@: presisjon %.0f %%", label, precision)
        }
    }

    nonisolated private static func percent(_ text: String) -> Double {
        let value = Double(text.replacingOccurrences(of: "%", with: "")) ?? 0
        return value <= 1.5 ? value * 100 : value
    }

    nonisolated private static func export(catalog: TrainingCatalog, songs: [SongItem], hashes: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("beatmatch-train-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var written = 0
        var labels = Set<String>()
        for region in catalog.regions where region.source == "bekreftet" && region.end > region.start {
            guard hashes[region.path] == region.hash,
                  let song = songs.first(where: { $0.url.path == region.path }) else { continue }
            let count = min(song.audio.left.count, song.audio.right.count)
            var left = [Float](repeating: 0, count: count)
            var right = [Float](repeating: 0, count: count)
            for index in 0..<count {
                left[index] = Float(song.audio.left[index]) / 32768
                right[index] = Float(song.audio.right[index]) / 32768
            }
            let clip = TrainingClip.slice(
                left: left,
                right: right,
                sampleRate: song.audio.sampleRate,
                start: region.start,
                end: region.end
            )
            guard clip.left.count > Int(song.audio.sampleRate * 0.2) else { continue }
            let folderName = region.label.replacingOccurrences(of: "/", with: "-")
            let folder = root.appendingPathComponent(folderName, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FloatWAV.write(
                url: folder.appendingPathComponent("\(region.id.uuidString).wav"),
                sampleRate: clip.sampleRate,
                left: clip.left,
                right: clip.right
            )
            written += 1
            labels.insert(region.label)
        }
        guard written >= 2, labels.count >= 2 else {
            throw PlanError("For få klipp til å trene. Bekreft regioner i minst to etiketter, og ha låtene i spillelisten.")
        }
        return root
    }

    private func cleanup(_ root: URL) {
        try? FileManager.default.removeItem(at: root)
    }
}
#endif
#endif
