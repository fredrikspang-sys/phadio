#if os(macOS)
import AVFoundation
import Foundation

struct SoundScores: Sendable {
    var vocal: Double = 0
    var drum: Double = 0
    var melodic: Double = 0
    var humming: Double = 0
    var fiddle: Double = 0
    var personal: [String: Double] = [:]
}

enum VocalScan {
    /// Built-in classifier scores for one slice. Nil when Sound Analysis is unavailable.
    static func scores(left: [Int16], right: [Int16], sampleRate: Double) -> SoundScores? {
        #if canImport(SoundAnalysis)
        SoundClassifier.scores(left: left, right: right, sampleRate: sampleRate, personal: nil)
        #else
        nil
        #endif
    }

    static func scores(left: [Int16], right: [Int16], sampleRate: Double, personalURL: URL?) -> SoundScores? {
        #if canImport(SoundAnalysis)
        SoundClassifier.scores(left: left, right: right, sampleRate: sampleRate, personal: personalURL)
        #else
        nil
        #endif
    }
}

#if canImport(SoundAnalysis)
import CoreMedia
import SoundAnalysis
#if canImport(CoreML)
import CoreML
#endif

enum SoundClassifier {
    private static let vocalNames = [
        "singing", "choir", "choir_singing", "humming", "speech", "child_speech",
        "child_speech_kid_speaking", "conversation", "narration", "narration_monologue",
        "rapping", "rap", "yodeling", "chant", "mantra", "whisper", "whispering",
        "vocal", "vocals", "a_capella", "acapella"
    ]
    private static let vocalFragments = ["sing", "speech", "choir", "humming", "vocal", "rap", "yodel", "whisper"]
    private static let drumNames = [
        "drum", "drums", "drum_kit", "drumkit", "drum_machine", "percussion",
        "snare", "snare_drum", "bass_drum", "kick_drum", "cymbal", "hi_hat", "hihat",
        "tom_tom", "tambourine"
    ]
    private static let drumFragments = ["drum", "snare", "cymbal", "hi_hat", "hihat", "tambourine", "percussion"]
    private static let melodicNames = [
        "violin", "fiddle", "flute", "guitar", "acoustic_guitar", "electric_guitar",
        "plucked_string", "plucked_string_instrument", "harp", "ukulele", "banjo", "mandolin",
        "keyboard", "piano", "electric_piano", "organ", "synthesizer", "synth",
        "singing", "humming", "choir", "choir_singing"
    ]
    private static let fiddleNames = ["violin", "fiddle"]
    private static let hummingNames = ["humming"]

    static func scores(left: [Int16], right: [Int16], sampleRate: Double, personal: URL?) -> SoundScores? {
        let builtIn = confidenceMap(left: left, right: right, sampleRate: sampleRate, request: builtInRequest())
        var personalMap: [String: Double] = [:]
        #if canImport(CoreML)
        if let personal, let request = personalRequest(personal) {
            personalMap = confidenceMap(left: left, right: right, sampleRate: sampleRate, request: request) ?? [:]
        }
        #endif
        guard builtIn != nil || !personalMap.isEmpty else { return nil }
        let known = builtIn ?? [:]
        return SoundScores(
            vocal: best(known, names: vocalNames, fragments: vocalFragments),
            drum: best(known, names: drumNames, fragments: drumFragments),
            melodic: best(known, names: melodicNames, fragments: []),
            humming: best(known, names: hummingNames, fragments: []),
            fiddle: best(known, names: fiddleNames, fragments: []),
            personal: personalMap
        )
    }

    private static func builtInRequest() -> SNClassifySoundRequest? {
        try? SNClassifySoundRequest(classifierIdentifier: .version1)
    }

    #if canImport(CoreML)
    private static func personalRequest(_ url: URL) -> SNClassifySoundRequest? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let model = try? MLModel(contentsOf: url) else { return nil }
        return try? SNClassifySoundRequest(mlModel: model)
    }
    #endif

    private static func best(_ map: [String: Double], names: [String], fragments: [String]) -> Double {
        let known = Set(map.keys)
        var labels = Set(names).intersection(known)
        if labels.isEmpty && !fragments.isEmpty {
            labels = Set(known.filter { name in
                let lower = name.lowercased()
                return fragments.contains { lower.contains($0) }
            })
        }
        return labels.map { map[$0] ?? 0 }.max() ?? 0
    }

    private static func confidenceMap(
        left: [Int16],
        right: [Int16],
        sampleRate: Double,
        request: SNClassifySoundRequest?
    ) -> [String: Double]? {
        let count = min(left.count, right.count)
        guard count > Int(sampleRate * 0.5), sampleRate > 0, let request else { return nil }
        let window = min(1.5, Double(count) / sampleRate)
        if window >= 0.5 {
            request.windowDuration = CMTime(seconds: min(1.0, window), preferredTimescale: 48_000)
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(count)
        for i in 0..<count {
            channels[0][i] = Float(left[i]) / 32768
            channels[1][i] = Float(right[i]) / 32768
        }
        let analyzer = SNAudioStreamAnalyzer(format: format)
        let observer = ScoreObserver()
        do {
            try analyzer.add(request, withObserver: observer)
        } catch {
            return nil
        }
        analyzer.analyze(buffer, atAudioFramePosition: 0)
        analyzer.completeAnalysis()
        return observer.values
    }
}

private final class ScoreObserver: NSObject, SNResultsObserving {
    private let lock = NSLock()
    private var map: [String: Double] = [:]

    var values: [String: Double] {
        lock.lock()
        defer { lock.unlock() }
        return map
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        lock.lock()
        for item in result.classifications {
            map[item.identifier] = max(map[item.identifier] ?? 0, item.confidence)
        }
        lock.unlock()
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {}
}
#endif
#endif
