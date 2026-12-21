#if os(macOS)
import Foundation
import Network
import Security
import SwiftUI
import BeatmatchEngine

/// Persisted configuration at ~/Library/Application Support/Phadio/api.json (0600).
private struct LocalAPIConfig: Codable {
    var host: String
    var port: UInt16
    var token: String
}

/// Manages the lifecycle and settings of Phadio's localhost-only HTTP/JSON control API.
@MainActor
final class LocalAPIController: ObservableObject {
    static let shared = LocalAPIController()
    static let defaultsKey = "phadio.localAPIEnabled"
    static let defaultPort: UInt16 = 47821

    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            UserDefaults.standard.set(enabled, forKey: Self.defaultsKey)
            if enabled {
                startIfNeeded()
            } else {
                stop()
            }
        }
    }

    @Published private(set) var activePort: UInt16?
    @Published private(set) var isRunning = false

    private weak var model: PlaylistModel?
    private var server: LocalAPIServer?

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.defaultsKey) == nil {
            self.enabled = true
        } else {
            self.enabled = defaults.bool(forKey: Self.defaultsKey)
        }
    }

    func attach(model: PlaylistModel) {
        self.model = model
        if enabled {
            startIfNeeded()
        }
    }

    func startIfNeeded() {
        guard enabled, server == nil, let model else { return }
        let srv = LocalAPIServer(
            preferredPort: Self.defaultPort,
            configURL: Self.configURL(),
            handler: { [weak model] request in
                guard let model else {
                    return LocalAPIResponse.error(503, "Model unavailable")
                }
                return await Self.handle(request: request, model: model)
            },
            onStateChange: { [weak self] running, port in
                Task { @MainActor [weak self] in
                    self?.isRunning = running
                    self?.activePort = port
                }
            }
        )
        self.server = srv
        srv.start()
    }

    func stop() {
        server?.stop()
        server = nil
        isRunning = false
        activePort = nil
    }

    func rotateToken() {
        if let server {
            server.rotateToken()
        } else {
            let port = activePort ?? Self.defaultPort
            let token = LocalAPIServer.generateToken()
            LocalAPIServer.writeConfig(
                LocalAPIConfig(host: "127.0.0.1", port: port, token: token),
                to: Self.configURL()
            )
        }
    }

    static func configURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Phadio", isDirectory: true)
            .appendingPathComponent("api.json")
    }

    // MARK: - Request Routing (@MainActor)

    private static func handle(request: LocalAPIRequest, model: PlaylistModel) async -> LocalAPIResponse {
        let pathOnly = request.target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? request.target
        let parts = pathOnly.split(separator: "/").map(String.init)

        guard parts.first == "v1" else {
            return LocalAPIResponse.error(404, "Not found")
        }

        if request.method == "GET" && parts.count == 2 && parts[1] == "health" {
            let port = Int(LocalAPIController.shared.activePort ?? defaultPort)
            return LocalAPIResponse.json(200, HealthPayload(
                ok: true,
                app: "Phadio",
                pid: Int(ProcessInfo.processInfo.processIdentifier),
                port: port
            ))
        }

        if request.method == "GET" && parts.count == 2 && parts[1] == "state" {
            return LocalAPIResponse.json(200, buildState(model: model))
        }

        if parts.count >= 3 && parts[1] == "transition" {
            guard let index = Int(parts[2]) else {
                return LocalAPIResponse.error(400, "Invalid transition index")
            }
            guard index >= 0 && index + 1 < model.songs.count else {
                return LocalAPIResponse.error(404, "Transition index out of range")
            }

            if parts.count == 3 && request.method == "GET" {
                return LocalAPIResponse.json(200, buildTransitionDetail(index: index, model: model))
            }
            if parts.count == 3 && request.method == "PATCH" {
                return applyTransitionPatch(index: index, body: request.body, model: model)
            }
            if parts.count == 4 && request.method == "POST" && parts[3] == "select" {
                model.selection = model.songs[index].id
                return LocalAPIResponse.json(200, SelectPayload(ok: true, selectedIndex: index))
            }
            if parts.count == 4 && request.method == "POST" && parts[3] == "audition" {
                let from = model.songs[index]
                let to = model.songs[index + 1]
                model.renderTransition(from: from, to: to, play: true, save: false)
                return LocalAPIResponse.json(200, AuditionPayload(ok: true, index: index))
            }
        }

        return LocalAPIResponse.error(404, "Not found")
    }

    // MARK: - Payload Builders

    private static func round1(_ v: Double) -> Double {
        v.isFinite ? (v * 10.0).rounded() / 10.0 : 0
    }

    private static func round2(_ v: Double) -> Double {
        v.isFinite ? (v * 100.0).rounded() / 100.0 : 0
    }

    private static func round3(_ v: Double) -> Double {
        v.isFinite ? (v * 1000.0).rounded() / 1000.0 : 0
    }

    private static func title(for song: SongItem) -> String {
        song.url.deletingPathExtension().lastPathComponent
    }

    private static func rematchTrack(for song: SongItem, intensityLevel: Int, model: PlaylistModel) -> RematchTrack {
        RematchTrack(
            id: song.id,
            title: title(for: song),
            intensityLevel: intensityLevel,
            analysis: song.analysis,
            portrait: model.portraits[song.id],
            frameCount: song.audio.frameCount,
            sampleRate: song.audio.sampleRate
        )
    }

    private static func pairCompatibility(
        from: SongItem,
        to: SongItem,
        fromIntensity: Int,
        toIntensity: Int,
        model: PlaylistModel
    ) -> TransitionCompatibility {
        IntensityRematcher.score(
            from: rematchTrack(for: from, intensityLevel: fromIntensity, model: model),
            to: rematchTrack(for: to, intensityLevel: toIntensity, model: model),
            thresholds: .v7
        )
    }

    private static func buildState(model: PlaylistModel) -> StatePayload {
        let scores = model.displayedIntensity()
        var intensityLevels: [Int] = []
        intensityLevels.reserveCapacity(model.songs.count)

        let tracks: [TrackSummary] = model.songs.enumerated().map { idx, song in
            let disp = idx < scores.count ? scores[idx] : 0.5
            let level = model.effectiveIntensityLevel(for: song, displayedScore: disp)
            intensityLevels.append(level)
            let durationSec = Double(song.audio.frameCount) / max(1.0, song.audio.sampleRate)
            return TrackSummary(
                index: idx,
                filename: song.url.lastPathComponent,
                title: title(for: song),
                bpm: song.analysis.map { round2($0.grid.bpm) },
                durationSec: round2(durationSec),
                hasAnalysis: song.analysis != nil,
                hasStems: model.hasCachedStems(for: song),
                intensity: level
            )
        }

        let selectedIndex = model.selection.flatMap { selID in
            model.songs.firstIndex(where: { $0.id == selID })
        }

        var transitions: [TransitionSummary] = []
        if model.songs.count >= 2 {
            transitions.reserveCapacity(model.songs.count - 1)
            for i in 0..<(model.songs.count - 1) {
                transitions.append(buildTransitionSummary(
                    index: i,
                    fromIntensity: intensityLevels[i],
                    toIntensity: intensityLevels[i + 1],
                    model: model
                ))
            }
        }

        return StatePayload(
            tracks: tracks,
            selectedIndex: selectedIndex,
            transitions: transitions
        )
    }

    private static func buildTransitionSummary(
        index: Int,
        fromIntensity: Int? = nil,
        toIntensity: Int? = nil,
        model: PlaylistModel
    ) -> TransitionSummary {
        let from = model.songs[index]
        let to = model.songs[index + 1]
        let fInt: Int
        let tInt: Int
        if let fromIntensity, let toIntensity {
            fInt = fromIntensity
            tInt = toIntensity
        } else {
            let scores = model.displayedIntensity()
            fInt = model.effectiveIntensityLevel(for: from, displayedScore: index < scores.count ? scores[index] : 0.5)
            tInt = model.effectiveIntensityLevel(for: to, displayedScore: (index + 1) < scores.count ? scores[index + 1] : 0.5)
        }
        let compat = pairCompatibility(from: from, to: to, fromIntensity: fInt, toIntensity: tInt, model: model)
        let key = model.pairKey(from, to)
        let settings = model.parameters[key] ?? .v7
        let p = model.plan(from: from, to: to)

        let effectiveLoopDisabled = p?.effectiveLoopDisabled(for: settings) ?? (settings.loopDisabled == true)
        let effectiveStaggeredEQExit = p?.effectiveStaggeredEQExit(for: settings) ?? (settings.staggeredEQExit == true)

        return TransitionSummary(
            index: index,
            from: title(for: from),
            to: title(for: to),
            score: round1(compat.overall),
            weak: compat.isWeak,
            effectiveLoopDisabled: effectiveLoopDisabled,
            effectiveStaggeredEQExit: effectiveStaggeredEQExit,
            loopStartBeat: settings.loopStartBeat ?? p?.loop?.startBeat,
            loopBars: settings.loopBars ?? p?.loop?.bars,
            bEntryBeat: settings.bEntryBeat,
            rampBars: settings.rampBars,
            bassSwapBeat: settings.bassSwapBeat ?? p?.swapBeat,
            aCutFinishBeat: settings.aCutFinishBeat ?? p?.cutEndBeat,
            hasManualOverrides: model.hasManualOverrides(from: from, to: to)
        )
    }

    private static func buildTransitionDetail(index: Int, model: PlaylistModel) -> TransitionDetailPayload {
        let from = model.songs[index]
        let to = model.songs[index + 1]
        let scores = model.displayedIntensity()
        let fInt = model.effectiveIntensityLevel(for: from, displayedScore: index < scores.count ? scores[index] : 0.5)
        let tInt = model.effectiveIntensityLevel(for: to, displayedScore: (index + 1) < scores.count ? scores[index + 1] : 0.5)
        let compat = pairCompatibility(from: from, to: to, fromIntensity: fInt, toIntensity: tInt, model: model)
        let key = model.pairKey(from, to)
        let settings = model.parameters[key] ?? .v7
        let p = model.plan(from: from, to: to)

        let planSummary: PlanDetail? = p.map { plan in
            PlanDetail(
                score: round1(compat.overall),
                weak: compat.isWeak,
                effectiveLoopDisabled: plan.effectiveLoopDisabled(for: settings),
                effectiveStaggeredEQExit: plan.effectiveStaggeredEQExit(for: settings),
                autoLoopDisabled: plan.autoLoopDisabled,
                autoStaggeredEQExit: plan.autoStaggeredEQExit,
                loopStartBeat: plan.loop?.startBeat,
                loopBars: plan.loop?.bars,
                sparseFallback: plan.loop?.sparseFallback ?? false,
                entryBeat: plan.entryBeat,
                rampBeats: plan.rampBeats,
                swapBeat: plan.swapBeat,
                cutStartBeat: plan.cutStartBeat,
                cutEndBeat: plan.cutEndBeat,
                melodicClashCut: plan.melodicClashCut,
                warnings: plan.warnings
            )
        }

        let stretchPct: Double?
        let bAtmosphericIntro: Bool
        if let a = from.analysis, let b = to.analysis {
            stretchPct = round1(TransitionPlanner.octaveFoldedStretch(periodA: a.grid.period, periodB: b.grid.period) * 100.0)
            bAtmosphericIntro = TransitionPlanner.isBeatlessAtmosphericIntro(
                incomingMeasurements: b.measurements,
                entry: max(0, settings.bEntryBeat)
            )
        } else {
            stretchPct = nil
            bAtmosphericIntro = false
        }

        let context = TransitionContextPayload(
            bpmA: from.analysis.map { round2($0.grid.bpm) },
            bpmB: to.analysis.map { round2($0.grid.bpm) },
            stretchPct: stretchPct,
            bAtmosphericIntro: bAtmosphericIntro,
            aHasStems: model.hasCachedStems(for: from),
            bHasStems: model.hasCachedStems(for: to),
            aMaxBeat: from.analysis?.grid.indices.max(),
            bMaxBeat: to.analysis?.grid.indices.max(),
            aDownbeatMod4: from.analysis?.grid.downbeatMod4,
            bDownbeatMod4: to.analysis?.grid.downbeatMod4
        )

        let aOutroBars = buildBars(for: from, model: model, outro: true, count: 16)
        let bIntroBars = buildBars(for: to, model: model, outro: false, count: 16)

        return TransitionDetailPayload(
            index: index,
            from: title(for: from),
            to: title(for: to),
            parameters: settings,
            plan: planSummary,
            context: context,
            aOutroBars: aOutroBars,
            bIntroBars: bIntroBars
        )
    }

    private static func buildBars(for song: SongItem, model: PlaylistModel, outro: Bool, count: Int) -> [CompactBar] {
        guard let analysis = song.analysis else { return [] }
        let byBeat = Dictionary(uniqueKeysWithValues: analysis.measurements.map { ($0.index, $0) })

        func meanDB(_ startBeat: Int) -> (low: Double, perc: Double, mel: Double) {
            var lowSum = 0.0, percSum = 0.0, melSum = 0.0
            var n = 0
            for b in startBeat..<(startBeat + 4) {
                if let m = byBeat[b] {
                    lowSum += m.low20to150
                    percSum += m.percussive200to4000
                    melSum += m.melodic300to4000
                    n += 1
                }
            }
            guard n > 0 else { return (-60, -60, -60) }
            let d = Double(n)
            return (round1(lowSum / d), round1(percSum / d), round1(melSum / d))
        }

        if let portrait = model.portraits[song.id], !portrait.bars.isEmpty {
            let slice = outro ? Array(portrait.bars.suffix(count)) : Array(portrait.bars.prefix(count))
            return slice.map { bar in
                let db = meanDB(bar.startBeat)
                let soundVocal = (bar.startBeat..<(bar.startBeat + 4)).compactMap { analysis.soundScores[$0]?.vocal }.max() ?? 0
                let vocal = round3(max(bar.vocal, soundVocal))
                return CompactBar(
                    barIndex: bar.index,
                    startBeat: bar.startBeat,
                    timeSec: round2(bar.start),
                    lowDB: db.low,
                    percDB: db.perc,
                    melDB: db.mel,
                    vocal: vocal,
                    tag: bar.tag
                )
            }
        }

        // Fallback when SongPortrait hasn't been computed yet: synthesize 4-beat downbeat-aligned bars.
        guard let minBeat = analysis.measurements.map(\.index).min(),
              let maxBeat = analysis.measurements.map(\.index).max() else {
            return []
        }
        let mod = ((analysis.grid.downbeatMod4 % 4) + 4) % 4
        var first = minBeat
        while ((first % 4) + 4) % 4 != mod { first += 1 }
        var starts: [Int] = []
        var b = first
        while b <= maxBeat {
            starts.append(b)
            b += 4
        }
        let picked = outro ? Array(starts.suffix(count)) : Array(starts.prefix(count))
        let baseIndex = outro ? max(0, starts.count - picked.count) : 0
        return picked.enumerated().map { offset, startBeat in
            let db = meanDB(startBeat)
            let soundVocal = (startBeat..<(startBeat + 4)).compactMap { analysis.soundScores[$0]?.vocal }.max() ?? 0
            let tag: String
            if soundVocal >= 0.35 {
                tag = "vocal"
            } else if db.perc > -18 && db.mel < -24 {
                tag = "rhythm"
            } else if db.mel >= -22 {
                tag = "melodic"
            } else {
                tag = "sparse"
            }
            return CompactBar(
                barIndex: baseIndex + offset,
                startBeat: startBeat,
                timeSec: round2(analysis.grid.time(startBeat)),
                lowDB: db.low,
                percDB: db.perc,
                melDB: db.mel,
                vocal: round3(soundVocal),
                tag: tag
            )
        }
    }

    // MARK: - PATCH Application

    private static func isJSONBool(_ value: Any) -> Bool {
        guard let num = value as? NSNumber else { return false }
        return CFGetTypeID(num as CFTypeRef) == CFBooleanGetTypeID()
    }

    private static func parseBool(_ value: Any) -> Bool? {
        guard isJSONBool(value), let num = value as? NSNumber else { return nil }
        return num.boolValue
    }

    private static func parseInt(_ value: Any) -> Int? {
        guard !isJSONBool(value), let num = value as? NSNumber else { return nil }
        let d = num.doubleValue
        guard d.isFinite, d == d.rounded() else { return nil }
        return Int(d)
    }

    private static func parseDouble(_ value: Any) -> Double? {
        guard !isJSONBool(value), let num = value as? NSNumber else { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    private static func parseStemMask(_ value: Any, existing: StemMask?) -> StemMask? {
        guard let dict = value as? [String: Any] else { return nil }
        var mask = existing ?? .allOn
        for (k, v) in dict {
            guard let b = parseBool(v) else { return nil }
            switch k {
            case "drums":  mask.drums = b
            case "bass":   mask.bass = b
            case "vocals": mask.vocals = b
            case "other":  mask.other = b
            default: return nil
            }
        }
        return mask
    }

    private static func applyTransitionPatch(index: Int, body: Data, model: PlaylistModel) -> LocalAPIResponse {
        guard !body.isEmpty else {
            return LocalAPIResponse.error(400, "Empty request body")
        }
        guard let raw = try? JSONSerialization.jsonObject(with: body, options: []),
              let obj = raw as? [String: Any] else {
            return LocalAPIResponse.error(400, "Invalid JSON object")
        }

        let from = model.songs[index]
        let to = model.songs[index + 1]
        let key = model.pairKey(from, to)

        var current = model.parameters[key] ?? .v7
        var didReset = false

        if let resetRaw = obj["reset"] {
            guard let reset = parseBool(resetRaw) else {
                return LocalAPIResponse.error(400, "'reset' must be boolean")
            }
            if reset {
                current = .v7
                didReset = true
            }
        }

        if let clearRaw = obj["clear"] {
            guard let fields = clearRaw as? [String] else {
                return LocalAPIResponse.error(400, "'clear' must be an array of field names")
            }
            for f in fields {
                switch f {
                case "loopDisabled":     current.loopDisabled = nil
                case "loopStartBeat":    current.loopStartBeat = nil
                case "loopBars":         current.loopBars = nil
                case "loopLengthBeats":  current.loopLengthBeats = nil
                case "loopStartTrimMs":  current.loopStartTrimMs = nil
                case "loopEndTrimMs":    current.loopEndTrimMs = nil
                case "loopReverseMode":  current.loopReverseMode = .off
                case "bassSwapBeat":     current.bassSwapBeat = nil
                case "aCutFinishBeat":   current.aCutFinishBeat = nil
                case "staggeredEQExit":  current.staggeredEQExit = nil
                case "aTransitionStems": current.aTransitionStems = nil
                case "bTransitionStems": current.bTransitionStems = nil
                case "teaserDisabled":   current.teaserDisabled = nil
                case "aLoopLowpass":     current.aLoopLowpass = nil
                default:
                    return LocalAPIResponse.error(400, "Unsupported clear field: \(f)")
                }
            }
        }

        var shouldSelect = false
        var shouldAudition = false

        for (field, val) in obj {
            switch field {
            case "reset", "clear":
                continue

            case "select":
                guard let b = parseBool(val) else { return LocalAPIResponse.error(400, "'select' must be boolean") }
                shouldSelect = b

            case "audition":
                guard let b = parseBool(val) else { return LocalAPIResponse.error(400, "'audition' must be boolean") }
                shouldAudition = b

            case "loopDisabled":
                if val is NSNull { current.loopDisabled = nil }
                else if let b = parseBool(val) { current.loopDisabled = b }
                else { return LocalAPIResponse.error(400, "'loopDisabled' must be boolean or null") }

            case "loopStartBeat":
                if val is NSNull { current.loopStartBeat = nil }
                else if let i = parseInt(val), i >= 0 { current.loopStartBeat = i }
                else { return LocalAPIResponse.error(400, "'loopStartBeat' must be non-negative integer or null") }

            case "loopBars":
                if val is NSNull { current.loopBars = nil }
                else if let i = parseInt(val), [1, 2, 4].contains(i) { current.loopBars = i }
                else { return LocalAPIResponse.error(400, "'loopBars' must be 1, 2, 4, or null") }

            case "loopReverseMode":
                guard let s = val as? String, let mode = LoopReverseMode(rawValue: s) else {
                    return LocalAPIResponse.error(400, "'loopReverseMode' must be off, reverse, or forwardThenReverse")
                }
                current.loopReverseMode = mode

            case "loopStartTrimMs":
                if val is NSNull { current.loopStartTrimMs = nil }
                else if let d = parseDouble(val) {
                    let clamped = min(500.0, max(-500.0, d))
                    current.loopStartTrimMs = abs(clamped) < 0.05 ? nil : (clamped * 10.0).rounded() / 10.0
                } else { return LocalAPIResponse.error(400, "'loopStartTrimMs' must be number or null") }

            case "loopEndTrimMs":
                if val is NSNull { current.loopEndTrimMs = nil }
                else if let d = parseDouble(val) {
                    let clamped = min(500.0, max(-500.0, d))
                    current.loopEndTrimMs = abs(clamped) < 0.05 ? nil : (clamped * 10.0).rounded() / 10.0
                } else { return LocalAPIResponse.error(400, "'loopEndTrimMs' must be number or null") }

            case "bEntryBeat":
                guard let i = parseInt(val), i >= 0 else {
                    return LocalAPIResponse.error(400, "'bEntryBeat' must be non-negative integer")
                }
                current.bEntryBeat = i

            case "rampBars":
                guard let i = parseInt(val), i >= 0 && i <= 16 else {
                    return LocalAPIResponse.error(400, "'rampBars' must be integer in 0...16")
                }
                current.rampBars = i

            case "bassSwapBeat":
                if val is NSNull { current.bassSwapBeat = nil }
                else if let i = parseInt(val), i >= 0 { current.bassSwapBeat = i }
                else { return LocalAPIResponse.error(400, "'bassSwapBeat' must be non-negative integer or null") }

            case "aCutFinishBeat":
                if val is NSNull { current.aCutFinishBeat = nil }
                else if let i = parseInt(val), i >= 0 { current.aCutFinishBeat = i }
                else { return LocalAPIResponse.error(400, "'aCutFinishBeat' must be non-negative integer or null") }

            case "staggeredEQExit":
                if val is NSNull { current.staggeredEQExit = nil }
                else if let b = parseBool(val) { current.staggeredEQExit = b }
                else { return LocalAPIResponse.error(400, "'staggeredEQExit' must be boolean or null") }

            case "teaserDisabled":
                if val is NSNull { current.teaserDisabled = nil }
                else if let b = parseBool(val) { current.teaserDisabled = b }
                else { return LocalAPIResponse.error(400, "'teaserDisabled' must be boolean or null") }

            case "aLoopLowpass":
                if val is NSNull { current.aLoopLowpass = nil }
                else if let b = parseBool(val) { current.aLoopLowpass = b }
                else { return LocalAPIResponse.error(400, "'aLoopLowpass' must be boolean or null") }

            case "aTransitionStems":
                if val is NSNull { current.aTransitionStems = nil }
                else if let mask = parseStemMask(val, existing: current.aTransitionStems) {
                    current.aTransitionStems = mask.isAllOn ? nil : mask
                } else { return LocalAPIResponse.error(400, "'aTransitionStems' must be {drums,bass,vocals,other} booleans or null") }

            case "bTransitionStems":
                if val is NSNull { current.bTransitionStems = nil }
                else if let mask = parseStemMask(val, existing: current.bTransitionStems) {
                    current.bTransitionStems = mask.isAllOn ? nil : mask
                } else { return LocalAPIResponse.error(400, "'bTransitionStems' must be {drums,bass,vocals,other} booleans or null") }

            case "aFaderDB":
                guard let d = parseDouble(val) else { return LocalAPIResponse.error(400, "'aFaderDB' must be number") }
                current.aFaderDB = min(12.0, max(-24.0, d))

            case "bGainDB":
                guard let d = parseDouble(val) else { return LocalAPIResponse.error(400, "'bGainDB' must be number") }
                current.bGainDB = min(12.0, max(-24.0, d))

            default:
                return LocalAPIResponse.error(400, "Unknown field: \(field)")
            }
        }

        let previous = model.parameters[key] ?? .v7
        let changed = (current != previous) || (didReset && model.parameters[key] != nil)
        if changed {
            model.recordUndo(from: from, to: to)
            model.abAutoCompare = false
            if current == .v7 {
                model.parameters[key] = nil
            } else {
                model.parameters[key] = current
            }
            model.measurements[key] = nil
            model.renderWarnings[key] = nil
            model.suggestions[key] = nil
            if model.auditionKey.contains("|" + from.url.path + "|" + to.url.path + "|") {
                model.auditionClip = nil
                model.auditionKey = ""
            }
            if model.previewKey == key {
                model.previewClip = nil
                model.previewWave = nil
                model.previewKey = ""
            }
            model.refreshBrief(from: from, to: to)
            model.saveSession()
            model.syncAndFlushTransitionMemory()
        }

        if shouldSelect {
            model.selection = from.id
        }
        if shouldAudition {
            model.renderTransition(from: from, to: to, play: true, save: false)
        }

        let summary = buildTransitionSummary(index: index, model: model)
        return LocalAPIResponse.json(200, PatchPayload(ok: true, changed: changed, transition: summary))
    }
}

// MARK: - Response DTOs

private struct HealthPayload: Encodable {
    let ok: Bool
    let app: String
    let pid: Int
    let port: Int
}

private struct SelectPayload: Encodable {
    let ok: Bool
    let selectedIndex: Int
}

private struct AuditionPayload: Encodable {
    let ok: Bool
    let index: Int
}

private struct PatchPayload: Encodable {
    let ok: Bool
    let changed: Bool
    let transition: TransitionSummary
}

private struct TrackSummary: Encodable {
    let index: Int
    let filename: String
    let title: String
    let bpm: Double?
    let durationSec: Double
    let hasAnalysis: Bool
    let hasStems: Bool
    let intensity: Int
}

private struct TransitionSummary: Encodable {
    let index: Int
    let from: String
    let to: String
    let score: Double
    let weak: Bool
    let effectiveLoopDisabled: Bool
    let effectiveStaggeredEQExit: Bool
    let loopStartBeat: Int?
    let loopBars: Int?
    let bEntryBeat: Int
    let rampBars: Int
    let bassSwapBeat: Int?
    let aCutFinishBeat: Int?
    let hasManualOverrides: Bool
}

private struct StatePayload: Encodable {
    let tracks: [TrackSummary]
    let selectedIndex: Int?
    let transitions: [TransitionSummary]
}

private struct PlanDetail: Encodable {
    let score: Double
    let weak: Bool
    let effectiveLoopDisabled: Bool
    let effectiveStaggeredEQExit: Bool
    let autoLoopDisabled: Bool
    let autoStaggeredEQExit: Bool
    let loopStartBeat: Int?
    let loopBars: Int?
    let sparseFallback: Bool
    let entryBeat: Int
    let rampBeats: Int
    let swapBeat: Int
    let cutStartBeat: Int
    let cutEndBeat: Int
    let melodicClashCut: Bool
    let warnings: [String]
}

private struct TransitionContextPayload: Encodable {
    let bpmA: Double?
    let bpmB: Double?
    let stretchPct: Double?
    let bAtmosphericIntro: Bool
    let aHasStems: Bool
    let bHasStems: Bool
    let aMaxBeat: Int?
    let bMaxBeat: Int?
    let aDownbeatMod4: Int?
    let bDownbeatMod4: Int?
}

private struct CompactBar: Encodable {
    let barIndex: Int
    let startBeat: Int
    let timeSec: Double
    let lowDB: Double
    let percDB: Double
    let melDB: Double
    let vocal: Double
    let tag: String
}

private struct TransitionDetailPayload: Encodable {
    let index: Int
    let from: String
    let to: String
    let parameters: TransitionParameters
    let plan: PlanDetail?
    let context: TransitionContextPayload
    let aOutroBars: [CompactBar]
    let bIntroBars: [CompactBar]
}

private struct ErrorPayload: Encodable {
    let ok: Bool
    let error: String
}

// MARK: - HTTP Wire Types

private struct LocalAPIRequest: Sendable {
    let method: String
    let target: String
    let headers: [String: String]
    let body: Data
}

private struct LocalAPIResponse: Sendable {
    let status: Int
    let reason: String
    let body: Data

    static func json<T: Encodable>(_ status: Int, _ value: T) -> LocalAPIResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(value)) ?? Data("{\"ok\":false,\"error\":\"Encoding failed\"}".utf8)
        return LocalAPIResponse(status: status, reason: reasonPhrase(for: status), body: data)
    }

    static func error(_ status: Int, _ message: String) -> LocalAPIResponse {
        json(status, ErrorPayload(ok: false, error: message))
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default:  return "Status"
        }
    }
}

// MARK: - Event-Driven Network.framework Server

private final class LocalAPIServer: @unchecked Sendable {
    private static let maxHeaderBytes = 16 * 1024
    private static let maxBodyBytes = 256 * 1024
    private static let allowedMethods: Set<String> = ["GET", "POST", "PATCH"]

    private let preferredPort: UInt16
    private let configURL: URL
    private let handler: @MainActor (LocalAPIRequest) async -> LocalAPIResponse
    private let onStateChange: @Sendable (Bool, UInt16?) -> Void
    private let queue = DispatchQueue(label: "no.phadio.local-api", qos: .utility)

    private var listener: NWListener?
    private var tokenBytes: [UInt8] = []
    private var tokenString: String = ""
    private var boundPort: UInt16?
    private var triedFallback = false
    private var stopped = false

    init(
        preferredPort: UInt16,
        configURL: URL,
        handler: @escaping @MainActor (LocalAPIRequest) async -> LocalAPIResponse,
        onStateChange: @escaping @Sendable (Bool, UInt16?) -> Void
    ) {
        self.preferredPort = preferredPort
        self.configURL = configURL
        self.handler = handler
        self.onStateChange = onStateChange
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let existing = Self.loadValidToken(from: self.configURL)
            let token = existing ?? Self.generateToken()
            self.tokenString = token
            self.tokenBytes = Array(token.utf8)
            self.triedFallback = false
            self.startListener(port: NWEndpoint.Port(rawValue: self.preferredPort) ?? .any)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            self.listener?.cancel()
            self.listener = nil
            self.boundPort = nil
            self.onStateChange(false, nil)
        }
    }

    func rotateToken() {
        queue.async { [weak self] in
            guard let self else { return }
            let token = Self.generateToken()
            self.tokenString = token
            self.tokenBytes = Array(token.utf8)
            let port = self.boundPort ?? self.preferredPort
            Self.writeConfig(LocalAPIConfig(host: "127.0.0.1", port: port, token: token), to: self.configURL)
        }
    }

    private func startListener(port: NWEndpoint.Port) {
        guard !stopped else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)

        do {
            let newListener = try NWListener(using: params)
            self.listener = newListener

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self, !self.stopped else { return }
                switch state {
                case .ready:
                    if let assigned = newListener.port?.rawValue, assigned > 0 {
                        self.boundPort = assigned
                        Self.writeConfig(
                            LocalAPIConfig(host: "127.0.0.1", port: assigned, token: self.tokenString),
                            to: self.configURL
                        )
                        self.onStateChange(true, assigned)
                    }
                case .failed:
                    newListener.cancel()
                    self.listener = nil
                    if !self.triedFallback && port != .any {
                        self.triedFallback = true
                        self.startListener(port: .any)
                    } else {
                        self.boundPort = nil
                        self.onStateChange(false, nil)
                    }
                case .cancelled:
                    if self.listener === newListener {
                        self.listener = nil
                        self.boundPort = nil
                        self.onStateChange(false, nil)
                    }
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            newListener.start(queue: queue)
        } catch {
            if !triedFallback && port != .any {
                triedFallback = true
                startListener(port: .any)
            } else {
                onStateChange(false, nil)
            }
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveLoop(connection: connection, buffer: Data())
    }

    private func receiveLoop(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let content, !content.isEmpty {
                accumulated.append(content)
            }

            let delimiter = Data([13, 10, 13, 10]) // \r\n\r\n
            if let headerRange = accumulated.range(of: delimiter) {
                let headerEnd = headerRange.lowerBound
                if headerEnd > Self.maxHeaderBytes {
                    self.sendResponse(.error(413, "Headers too large"), on: connection)
                    return
                }
                let headerData = accumulated[..<headerEnd]
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    self.sendResponse(.error(400, "Malformed headers"), on: connection)
                    return
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else {
                    self.sendResponse(.error(400, "Empty request"), on: connection)
                    return
                }
                let reqParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
                guard reqParts.count >= 2 else {
                    self.sendResponse(.error(400, "Malformed request line"), on: connection)
                    return
                }
                let method = String(reqParts[0]).uppercased()
                let target = String(reqParts[1])

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[name] = value
                }

                let contentLength: Int
                if let clStr = headers["content-length"] {
                    guard let cl = Int(clStr), cl >= 0 else {
                        self.sendResponse(.error(400, "Invalid Content-Length"), on: connection)
                        return
                    }
                    if cl > Self.maxBodyBytes {
                        self.sendResponse(.error(413, "Payload too large"), on: connection)
                        return
                    }
                    contentLength = cl
                } else {
                    contentLength = 0
                }

                let bodyStart = headerRange.upperBound
                let bodyBytesAvailable = accumulated.count - bodyStart
                if bodyBytesAvailable > Self.maxBodyBytes {
                    self.sendResponse(.error(413, "Payload too large"), on: connection)
                    return
                }
                if bodyBytesAvailable < contentLength {
                    if isComplete {
                        self.sendResponse(.error(400, "Incomplete request body"), on: connection)
                    } else {
                        self.receiveLoop(connection: connection, buffer: accumulated)
                    }
                    return
                }

                let body = contentLength > 0
                    ? Data(accumulated[bodyStart..<(bodyStart + contentLength)])
                    : Data()

                self.dispatchRequest(
                    LocalAPIRequest(method: method, target: target, headers: headers, body: body),
                    on: connection
                )
                return
            }

            if accumulated.count > Self.maxHeaderBytes {
                self.sendResponse(.error(413, "Headers too large"), on: connection)
                return
            }
            if isComplete {
                connection.cancel()
                return
            }
            self.receiveLoop(connection: connection, buffer: accumulated)
        }
    }

    private func dispatchRequest(_ request: LocalAPIRequest, on connection: NWConnection) {
        if !Self.allowedMethods.contains(request.method) {
            sendResponse(.error(405, "Method not allowed"), on: connection)
            return
        }

        guard let auth = request.headers["authorization"], auth.hasPrefix("Bearer ") else {
            sendResponse(.error(401, "Unauthorized"), on: connection)
            return
        }
        let provided = Array(auth.dropFirst(7).utf8)
        guard Self.constantTimeEqual(provided, tokenBytes) else {
            sendResponse(.error(401, "Unauthorized"), on: connection)
            return
        }

        let handler = self.handler
        Task { @MainActor in
            let response = await handler(request)
            self.queue.async {
                self.sendResponse(response, on: connection)
            }
        }
    }

    private func sendResponse(_ response: LocalAPIResponse, on connection: NWConnection) {
        var header = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        header += "Content-Length: \(response.body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(response.body)
        connection.send(content: wire, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Token & Config File Helpers

    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func isValidHexToken(_ token: String) -> Bool {
        guard token.count == 64 else { return false }
        for b in token.utf8 {
            let isDigit = b >= 48 && b <= 57
            let isLowerHex = b >= 97 && b <= 102
            let isUpperHex = b >= 65 && b <= 70
            if !(isDigit || isLowerHex || isUpperHex) { return false }
        }
        return true
    }

    private static func loadValidToken(from url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let cfg = try? JSONDecoder().decode(LocalAPIConfig.self, from: data),
              isValidHexToken(cfg.token) else {
            return nil
        }
        return cfg.token
    }

    static func writeConfig(_ config: LocalAPIConfig, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(config) else { return }

        let tmpURL = dir.appendingPathComponent(".api.json.\(UUID().uuidString).tmp")
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return }
        _ = fchmod(fd, 0o600)
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, base.advanced(by: offset), remaining)
                if written <= 0 { break }
                offset += written
                remaining -= written
            }
        }
        close(fd)
        _ = rename(tmpURL.path, url.path)
        _ = chmod(url.path, 0o600)
    }

    private static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        var diff: UInt8 = UInt8(truncatingIfNeeded: a.count ^ b.count)
        let maxLen = max(a.count, b.count)
        for i in 0..<maxLen {
            let x: UInt8 = i < a.count ? a[i] : 0
            let y: UInt8 = i < b.count ? b[i] : 0
            diff |= (x ^ y)
        }
        return diff == 0 && a.count == b.count
    }
}
#endif
