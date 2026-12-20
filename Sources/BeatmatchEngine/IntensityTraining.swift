import Foundation

/// Acoustic numbers stored with one listener rating.
/// Column order is fixed: a saved model from an older count is ignored.
public struct IntensityVector: Codable, Equatable, Sendable {
    public static let count = 13

    public var effectiveBPM: Double
    public var rawBPM: Double
    public var drumDrive: Double
    public var loudnessDB: Double
    public var bassDB: Double
    public var lowMidDB: Double
    public var pulse: Double
    public var centroidHz: Double
    public var crestDB: Double
    public var width: Double
    public var vocal: Double
    public var drumsOnly: Double
    public var acoustic: Double

    public init(
        effectiveBPM: Double,
        rawBPM: Double,
        drumDrive: Double,
        loudnessDB: Double,
        bassDB: Double,
        lowMidDB: Double,
        pulse: Double,
        centroidHz: Double,
        crestDB: Double,
        width: Double,
        vocal: Double,
        drumsOnly: Double,
        acoustic: Double
    ) {
        self.effectiveBPM = effectiveBPM
        self.rawBPM = rawBPM
        self.drumDrive = drumDrive
        self.loudnessDB = loudnessDB
        self.bassDB = bassDB
        self.lowMidDB = lowMidDB
        self.pulse = pulse
        self.centroidHz = centroidHz
        self.crestDB = crestDB
        self.width = width
        self.vocal = vocal
        self.drumsOnly = drumsOnly
        self.acoustic = acoustic
    }

    public var columns: [Double] {
        [
            effectiveBPM, rawBPM, drumDrive, loudnessDB, bassDB, lowMidDB,
            pulse, centroidHz, crestDB, width, vocal, drumsOnly, acoustic
        ]
    }
}

/// One song the listener has scored. The fingerprint is the identity across playlists.
public struct IntensityExample: Codable, Equatable, Sendable {
    public var fingerprint: String
    public var path: String
    public var title: String
    public var fileName: String
    public var duration: Double
    public var sampleRate: Double
    public var features: IntensityVector
    /// Listener rating, 0...1.
    public var rating: Double
    public var updatedAt: Date

    public init(
        fingerprint: String,
        path: String,
        title: String,
        fileName: String,
        duration: Double,
        sampleRate: Double,
        features: IntensityVector,
        rating: Double,
        updatedAt: Date
    ) {
        self.fingerprint = fingerprint
        self.path = path
        self.title = title
        self.fileName = fileName
        self.duration = duration
        self.sampleRate = sampleRate
        self.features = features
        self.rating = min(1, max(0, rating.isFinite ? rating : 0))
        self.updatedAt = updatedAt
    }
}

public struct IntensityExampleStore: Codable, Equatable, Sendable {
    public var examples: [IntensityExample]

    public init(examples: [IntensityExample] = []) {
        self.examples = examples
    }

    public static func fingerprint(fileName: String, duration: Double, sampleRate: Double) -> String {
        let name = URL(fileURLWithPath: fileName).lastPathComponent.lowercased()
        let seconds = (duration * 100).rounded() / 100
        let rate = sampleRate.rounded()
        return String(format: "%@|%.2f|%.0f", name, seconds, rate)
    }

    public func example(fingerprint: String) -> IntensityExample? {
        examples.first { $0.fingerprint == fingerprint }
    }

    public mutating func upsert(_ example: IntensityExample) {
        var stored = example
        stored.rating = min(1, max(0, example.rating.isFinite ? example.rating : 0))
        if let index = examples.firstIndex(where: { $0.fingerprint == stored.fingerprint }) {
            examples[index] = stored
        } else {
            examples.append(stored)
        }
        examples.sort { $0.fingerprint < $1.fingerprint }
    }

    public mutating func remove(fingerprint: String) {
        examples.removeAll { $0.fingerprint == fingerprint }
    }

    public func write(to url: URL) throws {
        try Self.prepare(url)
        try JSONEncoder.intensity.encode(self).write(to: url)
    }

    public static func read(from url: URL) throws -> IntensityExampleStore {
        try JSONDecoder().decode(IntensityExampleStore.self, from: Data(contentsOf: url))
    }

    static func prepare(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }
}

/// Standardized ridge regression. Weights apply to z-scored columns. Bias is not penalized.
public struct IntensityModel: Codable, Equatable, Sendable {
    public var weights: [Double]
    public var means: [Double]
    public var scales: [Double]
    public var bias: Double
    public var sampleCount: Int
    public var trainedAt: Date
    /// Leave-one-out mean absolute error, in percentage points.
    public var leaveOneOutMAE: Double
    /// In-sample mean absolute error, in percentage points.
    public var trainingMAE: Double

    public init(
        weights: [Double],
        means: [Double],
        scales: [Double],
        bias: Double,
        sampleCount: Int,
        trainedAt: Date,
        leaveOneOutMAE: Double,
        trainingMAE: Double
    ) {
        self.weights = weights
        self.means = means
        self.scales = scales
        self.bias = bias
        self.sampleCount = sampleCount
        self.trainedAt = trainedAt
        self.leaveOneOutMAE = leaveOneOutMAE
        self.trainingMAE = trainingMAE
    }

    public var isCompatible: Bool {
        weights.count == IntensityVector.count
            && means.count == IntensityVector.count
            && scales.count == IntensityVector.count
    }

    public func predict(_ vector: IntensityVector) -> Double {
        predict(vector.columns)
    }

    public func predict(_ columns: [Double]) -> Double {
        guard isCompatible, columns.count == weights.count else { return 0.5 }
        var sum = bias
        for index in columns.indices {
            let scale = scales[index]
            let centered = scale < 1e-8 ? 0 : (columns[index] - means[index]) / scale
            sum += weights[index] * centered
        }
        guard sum.isFinite else { return 0.5 }
        return min(1, max(0, sum))
    }

    public func write(to url: URL) throws {
        try IntensityExampleStore.prepare(url)
        try JSONEncoder.intensity.encode(self).write(to: url)
    }

    public static func read(from url: URL) throws -> IntensityModel {
        try JSONDecoder().decode(IntensityModel.self, from: Data(contentsOf: url))
    }
}

public enum IntensityRidge {
    public static let minimumSamples = 3
    /// Penalty on each standardized weight. Strong enough that three songs cannot memorize noise.
    public static let lambda = 4.0

    public static func train(_ examples: [IntensityExample], now: Date = Date()) -> IntensityModel? {
        let rows = examples.filter { $0.features.columns.count == IntensityVector.count && $0.rating.isFinite }
        guard rows.count >= minimumSamples else { return nil }
        let xs = rows.map { $0.features.columns }
        let ys = rows.map { min(1, max(0, $0.rating)) }
        guard let fitted = fit(xs: xs, ys: ys) else { return nil }
        let training = meanAbsolute(xs: xs, ys: ys, model: fitted) * 100
        let loo = leaveOneOut(xs: xs, ys: ys) * 100
        guard training.isFinite, loo.isFinite else { return nil }
        return IntensityModel(
            weights: fitted.weights,
            means: fitted.means,
            scales: fitted.scales,
            bias: fitted.bias,
            sampleCount: rows.count,
            trainedAt: now,
            leaveOneOutMAE: loo,
            trainingMAE: training
        )
    }

    private struct Fit {
        var weights: [Double]
        var means: [Double]
        var scales: [Double]
        var bias: Double

        func predict(_ columns: [Double]) -> Double {
            var sum = bias
            for index in columns.indices {
                let scale = scales[index]
                let centered = scale < 1e-8 ? 0 : (columns[index] - means[index]) / scale
                sum += weights[index] * centered
            }
            guard sum.isFinite else { return 0.5 }
            return min(1, max(0, sum))
        }
    }

    private static func fit(xs: [[Double]], ys: [Double]) -> Fit? {
        guard xs.count == ys.count, xs.count >= 2, let first = xs.first, first.count == IntensityVector.count else { return nil }
        let count = Double(xs.count)
        var means = Array(repeating: 0.0, count: IntensityVector.count)
        for row in xs {
            for index in row.indices { means[index] += row[index] }
        }
        for index in means.indices { means[index] /= count }
        var scales = Array(repeating: 0.0, count: IntensityVector.count)
        for row in xs {
            for index in row.indices {
                let delta = row[index] - means[index]
                scales[index] += delta * delta
            }
        }
        for index in scales.indices {
            let deviation = (scales[index] / count).squareRoot()
            scales[index] = deviation < 1e-8 ? 1 : deviation
        }
        let standardized: [[Double]] = xs.map { row in
            row.indices.map { index in
                scales[index] < 1e-8 || scales[index] == 1 && deviationIsFlat(xs, means, index)
                    ? 0
                    : (row[index] - means[index]) / scales[index]
            }
        }
        let width = IntensityVector.count + 1
        var matrix = Array(repeating: Array(repeating: 0.0, count: width), count: width)
        var right = Array(repeating: 0.0, count: width)
        for (row, target) in zip(standardized, ys) {
            matrix[0][0] += 1
            right[0] += target
            for i in 0..<IntensityVector.count {
                matrix[0][i + 1] += row[i]
                matrix[i + 1][0] += row[i]
                right[i + 1] += row[i] * target
                for j in 0..<IntensityVector.count {
                    matrix[i + 1][j + 1] += row[i] * row[j]
                }
            }
        }
        for index in 0..<IntensityVector.count {
            matrix[index + 1][index + 1] += lambda
        }
        guard let solved = solve(matrix, right), solved.count == width else { return nil }
        return Fit(weights: Array(solved.dropFirst()), means: means, scales: scales, bias: solved[0])
    }

    /// A column whose stored scale was forced to 1 because it did not vary.
    private static func deviationIsFlat(_ xs: [[Double]], _ means: [Double], _ index: Int) -> Bool {
        for row in xs where abs(row[index] - means[index]) > 1e-8 { return false }
        return true
    }

    private static func leaveOneOut(xs: [[Double]], ys: [Double]) -> Double {
        var total = 0.0
        var used = 0
        for held in xs.indices {
            var trainX: [[Double]] = []
            var trainY: [Double] = []
            for index in xs.indices where index != held {
                trainX.append(xs[index])
                trainY.append(ys[index])
            }
            guard let fitted = fit(xs: trainX, ys: trainY) else { continue }
            total += abs(fitted.predict(xs[held]) - ys[held])
            used += 1
        }
        guard used > 0 else { return 1 }
        return total / Double(used)
    }

    private static func meanAbsolute(xs: [[Double]], ys: [Double], model: Fit) -> Double {
        guard !xs.isEmpty else { return 1 }
        let total = zip(xs, ys).reduce(0.0) { $0 + abs(model.predict($1.0) - $1.1) }
        return total / Double(xs.count)
    }

    private static func solve(_ matrix: [[Double]], _ right: [Double]) -> [Double]? {
        let n = right.count
        guard matrix.count == n, matrix.allSatisfy({ $0.count == n }) else { return nil }
        var a = matrix
        var b = right
        for column in 0..<n {
            var pivot = column
            var best = abs(a[column][column])
            if column + 1 < n {
                for row in (column + 1)..<n where abs(a[row][column]) > best {
                    best = abs(a[row][column])
                    pivot = row
                }
            }
            if best < 1e-10 { return nil }
            if pivot != column {
                a.swapAt(column, pivot)
                b.swapAt(column, pivot)
            }
            let diagonal = a[column][column]
            if column + 1 < n {
                for row in (column + 1)..<n {
                    let factor = a[row][column] / diagonal
                    if factor == 0 { continue }
                    for index in column..<n {
                        a[row][index] -= factor * a[column][index]
                    }
                    b[row] -= factor * b[column]
                }
            }
        }
        var solution = Array(repeating: 0.0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            if row + 1 < n {
                for column in (row + 1)..<n { sum -= a[row][column] * solution[column] }
            }
            if abs(a[row][row]) < 1e-10 { return nil }
            solution[row] = sum / a[row][row]
        }
        return solution
    }
}

/// How a trained model and a saved rating combine. An explicit rating wins.
public enum IntensityPersonal {
    public static func score(
        vector: IntensityVector?,
        saved: Double?,
        model: IntensityModel?,
        fallback: Double
    ) -> (value: Double, userRated: Bool) {
        if let saved, saved.isFinite {
            return (min(1, max(0, saved)), true)
        }
        if let vector, let model, model.isCompatible {
            return (model.predict(vector), false)
        }
        let safe = fallback.isFinite ? fallback : 0.5
        return (min(1, max(0, safe)), false)
    }
}

public enum IntensityPrompt {
    public static let calibrationLimit = 10

    /// Lowest, highest, and an even spread of the ratings in between. At most `limit` rows.
    public static func calibrationExamples(_ examples: [IntensityExample], limit: Int = calibrationLimit) -> [IntensityExample] {
        let cap = min(calibrationLimit, max(0, limit))
        let sorted = examples.sorted { lhs, rhs in
            if lhs.rating != rhs.rating { return lhs.rating < rhs.rating }
            return lhs.fingerprint < rhs.fingerprint
        }
        guard !sorted.isEmpty, cap > 0 else { return [] }
        if sorted.count <= cap { return sorted }
        if cap == 1 { return [sorted[sorted.count / 2]] }
        var indexes: [Int] = []
        for step in 0..<cap {
            let position = Double(step) / Double(cap - 1) * Double(sorted.count - 1)
            let index = Int(position.rounded())
            if !indexes.contains(index) { indexes.append(index) }
        }
        var cursor = 0
        while indexes.count < cap && cursor < sorted.count {
            if !indexes.contains(cursor) { indexes.append(cursor) }
            cursor += 1
        }
        indexes.sort()
        return indexes.map { sorted[$0] }
    }

    public static func calibrationBlock(_ examples: [IntensityExample], limit: Int = calibrationLimit) -> String {
        let chosen = calibrationExamples(examples, limit: limit)
        guard !chosen.isEmpty else { return "" }
        var lines = ["Brukerens egne fasit-eksempler for intensitet:"]
        for example in chosen {
            let features = example.features
            let title = example.title.replacingOccurrences(of: "\n", with: " ")
            let percent = Int((example.rating * 100).rounded())
            lines.append(String(
                format: "- %@ | eff %.0f | trommer %.2f | lyd %.0f dB | bass %.0f dB | puls %.2f | fasit %d%%",
                title,
                features.effectiveBPM,
                features.drumDrive,
                features.loudnessDB,
                features.bassDB,
                features.pulse,
                percent
            ))
        }
        lines.append("Match this listener's scale. A fasit percentage is their exact rating.")
        return lines.joined(separator: "\n")
    }

    /// How many saved ratings go into one song's prompt. Small enough for the on-device window.
    public static let singleCalibrationLimit = 8
    /// Shorter list used when the first call fails.
    public static let compactCalibrationLimit = 3

    /// One song, no index list. `excludingFingerprint` drops that song's own saved rating
    /// so the model still has to judge it.
    public static func single(
        line: String,
        examples: [IntensityExample],
        excludingFingerprint: String? = nil,
        limit: Int = singleCalibrationLimit
    ) -> String {
        let pool = examples.filter { example in
            guard let excludingFingerprint else { return true }
            return example.fingerprint != excludingFingerprint
        }
        var lines = [
            "Rate perceived musical intensity for one song in a DJ mix. You never hear audio. You only see the numbers.",
            "Score high for heavy drums, strong bass, sustained loudness and a relentless pulse.",
            "Score low for bright fiddle or flute, airy dynamics, and a fast grid without drum drive.",
            "Trust eff_bpm, not raw_bpm. Do not reward high-frequency brightness.",
            "Return one score, an integer from 0 to 100, and one short Norwegian reason.",
            "No emoji and no artist names. Do not return a list.",
            "Tone examples: Tung, drivende puls og sterk bass. Rolig og luftig uten hard rytme."
        ]
        let block = calibrationBlock(pool, limit: limit)
        if !block.isEmpty {
            lines.append(block)
            lines.append("The song below is not a fasit row. Rate it on the same scale.")
        }
        lines.append("Song:")
        lines.append(line)
        return lines.joined(separator: "\n")
    }

    /// Norwegian status after a playlist pass. `attempted` is the songs that had analysis.
    public static func report(rated: Int, playlistCount: Int, attempted: Int, failed: Int) -> String {
        let unanalyzed = max(0, playlistCount - attempted)
        if failed > 0 && unanalyzed > 0 {
            return "AI-intensitet er klar for \(rated) av \(playlistCount) låter (\(failed) feilet, \(unanalyzed) venter på lydanalyse)."
        }
        if failed > 0 {
            return "AI-intensitet er klar for \(rated) av \(attempted) låter (\(failed) feilet)."
        }
        if unanalyzed > 0 {
            return "AI-intensitet er klar for \(rated) av \(playlistCount) låter (\(unanalyzed) venter på lydanalyse)."
        }
        return "AI-intensitet er klar for alle \(rated) låter."
    }

    public static func full(batch: [(index: Int, line: String)], examples: [IntensityExample]) -> String {
        var lines = [
            "Rate perceived musical intensity for a DJ mix. You never hear audio. You only see the numbers.",
            "Score high for heavy drums, strong bass, sustained loudness and a relentless pulse.",
            "Score low for bright fiddle or flute, airy dynamics, and a fast grid without drum drive.",
            "Trust eff_bpm, not raw_bpm. Do not reward high-frequency brightness.",
            "Return every index in this batch once. score is an integer from 0 to 100.",
            "reason is one short Norwegian line, with no emoji and no artist names.",
            "Tone examples: Tung, drivende puls og sterk bass. Rolig og luftig uten hard rytme."
        ]
        let block = calibrationBlock(examples)
        if !block.isEmpty {
            lines.append(block)
            lines.append("When a song below is also a fasit example, keep that fasit percentage.")
        }
        for item in batch {
            lines.append("\(item.index) \(item.line)")
        }
        return lines.joined(separator: "\n")
    }
}

/// One song the listener ranked 1...4 in the playlist on the left.
/// 1 is the calmest, 4 the most intense. Stored apart from the 0–100 % ratings,
/// so a precise slider rating is never overwritten by a ranking.
public struct IntensityRankEntry: Codable, Equatable, Sendable {
    public var fingerprint: String
    public var path: String
    public var title: String
    public var fileName: String
    public var duration: Double
    public var sampleRate: Double
    /// 1...4.
    public var rank: Int
    /// Acoustic numbers, filled in when the song has been analysed. Nil until then.
    public var features: IntensityVector?
    public var updatedAt: Date

    public init(
        fingerprint: String,
        path: String,
        title: String,
        fileName: String,
        duration: Double,
        sampleRate: Double,
        rank: Int,
        features: IntensityVector?,
        updatedAt: Date
    ) {
        self.fingerprint = fingerprint
        self.path = path
        self.title = title
        self.fileName = fileName
        self.duration = duration
        self.sampleRate = sampleRate
        self.rank = min(4, max(1, rank))
        self.features = features
        self.updatedAt = updatedAt
    }

    /// 1 → 0 %, 2 → 33 %, 3 → 67 %, 4 → 100 % on the 0...1 intensity scale.
    public var rating: Double {
        IntensityRankStore.rating(forRank: rank)
    }

    /// The ranking as a training example, or nil while the acoustic numbers are missing.
    public var trainingExample: IntensityExample? {
        guard let features else { return nil }
        return IntensityExample(
            fingerprint: fingerprint,
            path: path,
            title: title,
            fileName: fileName,
            duration: duration,
            sampleRate: sampleRate,
            features: features,
            rating: rating,
            updatedAt: updatedAt
        )
    }
}

public struct IntensityRankStore: Codable, Equatable, Sendable {
    public var rankings: [IntensityRankEntry]

    public init(rankings: [IntensityRankEntry] = []) {
        self.rankings = rankings
    }

    public static func rating(forRank rank: Int) -> Double {
        Double(min(4, max(1, rank)) - 1) / 3.0
    }

    public func entry(fingerprint: String) -> IntensityRankEntry? {
        rankings.first { $0.fingerprint == fingerprint }
    }

    public mutating func upsert(_ entry: IntensityRankEntry) {
        var stored = entry
        stored.rank = min(4, max(1, entry.rank))
        if let index = rankings.firstIndex(where: { $0.fingerprint == stored.fingerprint }) {
            rankings[index] = stored
        } else {
            rankings.append(stored)
        }
        rankings.sort { $0.fingerprint < $1.fingerprint }
    }

    public mutating func remove(fingerprint: String) {
        rankings.removeAll { $0.fingerprint == fingerprint }
    }

    /// Every training row for the intensity model and the AI calibration:
    /// the saved 0–100 % ratings plus the 1–4 rankings that have acoustic numbers.
    /// When a song has both, the one saved last is used.
    public func trainingExamples(merging examples: [IntensityExample]) -> [IntensityExample] {
        var byKey: [String: IntensityExample] = [:]
        for example in examples {
            byKey[example.fingerprint] = example
        }
        for entry in rankings {
            guard let ranked = entry.trainingExample else { continue }
            if let existing = byKey[entry.fingerprint], existing.updatedAt > entry.updatedAt {
                continue
            }
            byKey[entry.fingerprint] = ranked
        }
        return byKey.values.sorted { $0.fingerprint < $1.fingerprint }
    }

    /// The listener's own intensity for one song, 0...1, from the rating or ranking saved last.
    public func savedRating(fingerprint: String, example: IntensityExample?) -> Double? {
        let ranked = entry(fingerprint: fingerprint)
        switch (example, ranked) {
        case let (example?, ranked?):
            return ranked.updatedAt > example.updatedAt ? ranked.rating : example.rating
        case let (example?, nil):
            return example.rating
        case let (nil, ranked?):
            return ranked.rating
        case (nil, nil):
            return nil
        }
    }

    public func write(to url: URL) throws {
        try IntensityExampleStore.prepare(url)
        try JSONEncoder.intensity.encode(self).write(to: url, options: .atomic)
    }

    public static func read(from url: URL) throws -> IntensityRankStore {
        try JSONDecoder().decode(IntensityRankStore.self, from: Data(contentsOf: url))
    }
}

private extension JSONEncoder {
    static var intensity: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
