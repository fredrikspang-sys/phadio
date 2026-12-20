import Foundation

/// When the built-in drum score, the melodic-instrument score and the 200–1500 Hz
/// tonality test all agree, a bar is drums alone. A personal model can join that
/// vote when the listener turns it on and the bar has a personal score.
public enum DrumAlone {
    public struct Thresholds: Sendable, Equatable {
        public var drumMinimum: Double
        public var melodicMaximum: Double
        public var tonalityMaximum: Double
        public var usePersonalModel: Bool
        public var personalDrumMinimum: Double

        public init(
            drumMinimum: Double = 0.45,
            melodicMaximum: Double = 0.25,
            tonalityMaximum: Double = 6,
            usePersonalModel: Bool = false,
            personalDrumMinimum: Double = 0.50
        ) {
            self.drumMinimum = drumMinimum
            self.melodicMaximum = melodicMaximum
            self.tonalityMaximum = tonalityMaximum
            self.usePersonalModel = usePersonalModel
            self.personalDrumMinimum = personalDrumMinimum
        }

        public static let standard = Thresholds()
    }

    /// All three built-in signals must agree. When `usePersonalModel` is on and a
    /// personal score is present, that score must agree too. A missing personal
    /// score does not block the tag: the model has not scored this bar yet.
    public static func agrees(
        drum: Double,
        melodic: Double,
        tonality: Double,
        personal: Double? = nil,
        thresholds: Thresholds = .standard
    ) -> Bool {
        guard drum >= thresholds.drumMinimum else { return false }
        guard melodic <= thresholds.melodicMaximum else { return false }
        guard tonality <= thresholds.tonalityMaximum else { return false }
        if thresholds.usePersonalModel, let personal {
            guard personal >= thresholds.personalDrumMinimum else { return false }
        }
        return true
    }

    /// True when every bar that sits inside the loop is tagged `kun trommer`.
    /// An empty portrait does not prefer anything, so older loop picks stay put.
    public static func covers(startBeat: Int, lengthBeats: Int, bars: [BarPortrait]) -> Bool {
        guard lengthBeats >= 4, !bars.isEmpty else { return false }
        let needed = lengthBeats / 4
        let inside = bars.filter { bar in
            bar.startBeat >= startBeat && bar.startBeat + 4 <= startBeat + lengthBeats
        }
        guard inside.count >= needed else { return false }
        return inside.allSatisfy { $0.tag == "kun trommer" }
    }
}

/// One labeled span of a song the listener already has on disk.
/// The audio itself stays in the original file.
public struct TrainingRegion: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var path: String
    public var hash: String
    public var start: Double
    public var end: Double
    public var label: String
    /// `auto` from the analysis, or `bekreftet` after the listener corrects it.
    public var source: String

    public init(
        id: UUID = UUID(),
        path: String,
        hash: String,
        start: Double,
        end: Double,
        label: String,
        source: String
    ) {
        self.id = id
        self.path = path
        self.hash = hash
        self.start = start
        self.end = end
        self.label = label
        self.source = source
    }
}

public struct TrainingCatalog: Codable, Equatable, Sendable {
    public static let builtIn = ["kun trommer", "melodi", "humming", "fele", "sang", "stille"]

    public var labels: [String]
    public var regions: [TrainingRegion]

    public init(labels: [String] = TrainingCatalog.builtIn, regions: [TrainingRegion] = []) {
        self.labels = labels
        self.regions = regions
    }

    public static let empty = TrainingCatalog()
}

public enum TrainingGate {
    public static let confirmedPerLabel = 20
    public static let minimumLabels = 3

    /// Confirmed regions only, counted per label name.
    public static func confirmedCounts(_ catalog: TrainingCatalog) -> [String: Int] {
        var counts: [String: Int] = [:]
        for region in catalog.regions where region.source == "bekreftet" {
            counts[region.label, default: 0] += 1
        }
        return counts
    }

    public static func ready(_ catalog: TrainingCatalog, minimum: Int = confirmedPerLabel, labelsNeeded: Int = minimumLabels) -> Bool {
        let counts = confirmedCounts(catalog)
        let ready = catalog.labels.filter { (counts[$0] ?? 0) >= minimum }
        return ready.count >= labelsNeeded
    }
}

public enum TrainingLabeler {
    /// Maps a bar onto the built-in training vocabulary. A plain rhythm bar that
    /// is not drums-alone stays unlabeled: it is not one of the training classes.
    public static func autoLabel(_ bar: BarPortrait) -> String? {
        if bar.energy <= 1 || bar.tag == "stille" { return "stille" }
        if bar.tag == "kun trommer" { return "kun trommer" }
        if bar.hummingScore >= 0.35 && bar.hummingScore >= bar.vocal && bar.hummingScore >= bar.fiddleScore {
            return "humming"
        }
        if bar.fiddleScore >= 0.35 && bar.fiddleScore >= bar.vocal {
            return "fele"
        }
        if bar.vocal >= 0.35 || bar.tag == "vokal" { return "sang" }
        if bar.tonality > 6 || bar.tag == "melodi" { return "melodi" }
        return nil
    }
}

public enum TrainingStore {
    /// Identity of a file without reading its samples. Size plus modification time.
    public static func contentHash(byteCount: Int64, modified: Date) -> String {
        let seconds = Int64(modified.timeIntervalSince1970.rounded())
        return "\(byteCount)-\(seconds)"
    }

    public static func encode(_ catalog: TrainingCatalog) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(catalog)
    }

    public static func decode(_ data: Data) throws -> TrainingCatalog {
        try JSONDecoder().decode(TrainingCatalog.self, from: data)
    }

    /// Replaces automatic regions for this file identity and appends one region per bar.
    /// Confirmed regions are left untouched.
    public static func replaceAuto(
        _ catalog: TrainingCatalog,
        path: String,
        hash: String,
        regions: [(start: Double, end: Double, label: String)]
    ) -> TrainingCatalog {
        var copy = catalog
        copy.regions.removeAll { $0.path == path && $0.hash == hash && $0.source == "auto" }
        for region in regions where region.end > region.start {
            copy.regions.append(TrainingRegion(
                path: path,
                hash: hash,
                start: region.start,
                end: region.end,
                label: region.label,
                source: "auto"
            ))
        }
        return copy
    }

    /// Stores a listener correction. Overlapping automatic regions for the same
    /// file identity are removed. Other confirmed regions stay.
    public static func confirm(
        _ catalog: TrainingCatalog,
        path: String,
        hash: String,
        start: Double,
        end: Double,
        label: String
    ) -> TrainingCatalog {
        var copy = catalog
        if !copy.labels.contains(label) {
            copy.labels.append(label)
        }
        let lo = min(start, end)
        let hi = max(start, end)
        copy.regions.removeAll { region in
            region.path == path && region.hash == hash && region.source == "auto" && region.start < hi && region.end > lo
        }
        copy.regions.append(TrainingRegion(
            path: path,
            hash: hash,
            start: lo,
            end: hi,
            label: label,
            source: "bekreftet"
        ))
        return copy
    }

    /// Regions whose hash still matches the file on disk.
    public static func current(_ catalog: TrainingCatalog, path: String, hash: String) -> [TrainingRegion] {
        catalog.regions.filter { $0.path == path && $0.hash == hash && $0.end > $0.start }
    }
}

/// Slices already-decoded samples. The caller writes them; nothing here opens a song file.
public enum TrainingClip {
    public static func slice(left: [Float], right: [Float], sampleRate: Double, start: Double, end: Double) -> (left: [Float], right: [Float], sampleRate: Double) {
        let rate = sampleRate
        let count = min(left.count, right.count)
        let begin = max(0, min(count, Int((min(start, end) * rate).rounded(.down))))
        let stop = max(begin, min(count, Int((max(start, end) * rate).rounded(.up))))
        return (Array(left[begin..<stop]), Array(right[begin..<stop]), rate)
    }
}
