import Foundation
import BeatmatchEngine

/// Persistent cross-session AI transition memory (Application Support/Phadio/training/ai-transition-memory.json).
/// Lives in RAM; written only at existing flush points (track change, session save, suggestion apply, quit)
/// and only when something changed.
extension PlaylistModel {
    static let sharedTransitionMemory: TransitionStyleMemory = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Phadio/training", isDirectory: true)
        return TransitionStyleMemory(url: dir.appendingPathComponent(TransitionStyleMemory.fileName))
    }()

    var transitionMemory: TransitionStyleMemory { Self.sharedTransitionMemory }

    /// Compact musical context for a pair, when both analyses are loaded.
    func transitionMemoryContext(from: SongItem, to: SongItem) -> TransitionStyleContext? {
        guard let a = from.analysis, let b = to.analysis else { return nil }
        let settings = parameters[pairKey(from, to)] ?? .v7
        let stretch = TransitionPlanner.octaveFoldedStretch(periodA: a.grid.period, periodB: b.grid.period) * 100.0
        let atmospheric = TransitionPlanner.isBeatlessAtmosphericIntro(incomingMeasurements: b.measurements, entry: max(0, settings.bEntryBeat))
        let p = plan(from: from, to: to)
        return TransitionStyleContext(
            stretchPct: (stretch * 10).rounded() / 10,
            sparseOutro: p?.loop?.sparseFallback,
            bAtmosphericIntro: atmospheric,
            melodicClash: p?.melodicClashCut
        )
    }

    /// Startup seeding from the loaded session overrides (no context yet; enriched later).
    func seedTransitionMemory(from saved: [String: TransitionParameters]) {
        let memory = transitionMemory
        for (sessionKey, p) in saved {
            guard let key = TransitionStyleMemory.pairKey(sessionKey: sessionKey),
                  memory.entry(key) == nil else { continue }
            memory.upsert(key: key, parameters: p, context: nil)
        }
        flushTransitionMemory(sync: false)
    }

    /// Upserts edited transitions of the current playlist (with context when analysed). RAM only.
    func syncTransitionMemory() {
        let memory = transitionMemory
        var adjacent = Set<String>()
        if songs.count > 1 {
            for i in 0..<(songs.count - 1) {
                let from = songs[i], to = songs[i + 1]
                let sessionKey = pairKey(from, to)
                adjacent.insert(sessionKey)
                guard let p = parameters[sessionKey] else { continue }
                let key = TransitionStyleMemory.pairKey(fromPath: from.url.path, toPath: to.url.path)
                guard memory.needsUpdate(key: key, parameters: p) else { continue }
                memory.upsert(key: key, parameters: p, context: transitionMemoryContext(from: from, to: to))
            }
        }
        for (sessionKey, p) in parameters where !adjacent.contains(sessionKey) {
            guard let key = TransitionStyleMemory.pairKey(sessionKey: sessionKey),
                  memory.needsUpdate(key: key, parameters: p) else { continue }
            memory.upsert(key: key, parameters: p, context: nil)
        }
    }

    /// Syncs and writes the memory file only if dirty.
    func flushTransitionMemory(sync: Bool) {
        let memory = transitionMemory
        guard memory.isDirty else { return }
        if sync {
            memory.flush()
        } else {
            DispatchQueue.global(qos: .utility).async { memory.flush() }
        }
    }

    func syncAndFlushTransitionMemory(sync: Bool = false) {
        syncTransitionMemory()
        flushTransitionMemory(sync: sync)
    }

    /// Up to maxCount compact style examples: live session edits merged with persistent memory
    /// (session wins), ranked by musical similarity to the target pair, excluding the target.
    func styleExamples(from: SongItem, to: SongItem, maxCount: Int = 10) -> String {
        let targetKey = TransitionStyleMemory.pairKey(fromPath: from.url.path, toPath: to.url.path)
        var live: [TransitionStyleExample] = []
        let now = Date()
        for (sessionKey, p) in parameters where TransitionStyleExample.isMeaningful(p) {
            guard let key = TransitionStyleMemory.pairKey(sessionKey: sessionKey) else { continue }
            let stored = transitionMemory.entry(key)
            live.append(TransitionStyleExample(key: key, updatedAt: stored?.updatedAt ?? now, context: stored?.context, parameters: p))
        }
        let picked = TransitionStyleMemory.rank(
            session: live,
            persistent: transitionMemory.all,
            excluding: targetKey,
            target: transitionMemoryContext(from: from, to: to),
            maxCount: maxCount,
            now: now
        )
        return TransitionStyleMemory.promptBlock(picked)
    }
}
