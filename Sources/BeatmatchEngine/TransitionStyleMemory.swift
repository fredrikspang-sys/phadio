import Foundation

/// Compact musical context of a transition (all optional; filled when analysis/plan is loaded).
public struct TransitionStyleContext: Codable, Sendable, Equatable {
    public var stretchPct: Double?
    public var sparseOutro: Bool?
    public var bAtmosphericIntro: Bool?
    public var melodicClash: Bool?

    public init(stretchPct: Double? = nil, sparseOutro: Bool? = nil, bAtmosphericIntro: Bool? = nil, melodicClash: Bool? = nil) {
        self.stretchPct = stretchPct
        self.sparseOutro = sparseOutro
        self.bAtmosphericIntro = bAtmosphericIntro
        self.melodicClash = melodicClash
    }

    public var isEmpty: Bool { stretchPct == nil && sparseOutro == nil && bAtmosphericIntro == nil && melodicClash == nil }
    public var highStretch: Bool? { stretchPct.map { $0 > 8.0 } }
    /// True when the context calls for a straight atmospheric handoff.
    public var atmospheric: Bool? {
        guard sparseOutro != nil || bAtmosphericIntro != nil || stretchPct != nil else { return nil }
        return (sparseOutro == true) && ((highStretch == true) || (bAtmosphericIntro == true))
            || (bAtmosphericIntro == true && highStretch == true)
    }

    /// Fills missing fields from another context (self wins).
    public func merged(over older: TransitionStyleContext?) -> TransitionStyleContext {
        guard let older else { return self }
        return TransitionStyleContext(
            stretchPct: stretchPct ?? older.stretchPct,
            sparseOutro: sparseOutro ?? older.sparseOutro,
            bAtmosphericIntro: bAtmosphericIntro ?? older.bAtmosphericIntro,
            melodicClash: melodicClash ?? older.melodicClash
        )
    }
}

/// One remembered user transition ("fasit") stored across sessions/playlists.
public struct TransitionStyleExample: Codable, Sendable, Equatable {
    public var key: String
    public var updatedAt: Date
    public var context: TransitionStyleContext?
    public var loopDisabled: Bool?
    public var loopBars: Int?
    public var loopReverseMode: LoopReverseMode?
    public var bEntryBeat: Int
    public var rampBars: Int
    public var bassSwapBeat: Int?
    public var aCutFinishBeat: Int?
    public var staggeredEQExit: Bool?
    public var mutedAStems: [String]?
    public var mutedBStems: [String]?

    public init(key: String, updatedAt: Date, context: TransitionStyleContext?, parameters p: TransitionParameters) {
        self.key = key
        self.updatedAt = updatedAt
        self.context = (context?.isEmpty ?? true) ? nil : context
        self.loopDisabled = p.loopDisabled
        self.loopBars = p.loopBars
        self.loopReverseMode = p.loopReverseMode == .off ? nil : p.loopReverseMode
        self.bEntryBeat = p.bEntryBeat
        self.rampBars = p.rampBars
        self.bassSwapBeat = p.bassSwapBeat
        self.aCutFinishBeat = p.aCutFinishBeat
        self.staggeredEQExit = p.staggeredEQExit
        self.mutedAStems = Self.muted(p.aTransitionStems)
        self.mutedBStems = Self.muted(p.bTransitionStems)
    }

    static func muted(_ mask: StemMask?) -> [String]? {
        guard let mask, mask.anyMuted else { return nil }
        var out: [String] = []
        if !mask.drums { out.append("drums") }
        if !mask.bass { out.append("bass") }
        if !mask.vocals { out.append("vocals") }
        if !mask.other { out.append("other") }
        return out
    }

    /// True when the parameters carry a meaningful manual override worth learning from.
    public static func isMeaningful(_ p: TransitionParameters) -> Bool {
        p.loopDisabled != nil || p.staggeredEQExit != nil || p.bEntryBeat > 0 || p.loopStartBeat != nil
            || p.aCutFinishBeat != nil || p.bassSwapBeat != nil
            || p.aTransitionStems?.anyMuted == true || p.bTransitionStems?.anyMuted == true
    }

    public var loopOff: Bool { loopDisabled == true }
    public var eq3: Bool { staggeredEQExit == true }
    public var stems: Bool { !(mutedAStems ?? []).isEmpty || !(mutedBStems ?? []).isEmpty }
    public var technique: String { loopOff ? "loopOff" : (stems ? "stems" : (eq3 ? "eq3" : (bEntryBeat > 0 ? "entry" : "loop"))) }

    /// Same user choices (ignores timestamp/context).
    func sameChoices(_ o: TransitionStyleExample) -> Bool {
        loopDisabled == o.loopDisabled && loopBars == o.loopBars && loopReverseMode == o.loopReverseMode
            && bEntryBeat == o.bEntryBeat && rampBars == o.rampBars && bassSwapBeat == o.bassSwapBeat
            && aCutFinishBeat == o.aCutFinishBeat && staggeredEQExit == o.staggeredEQExit
            && mutedAStems == o.mutedAStems && mutedBStems == o.mutedBStems
    }

    /// One compact prompt line (~25 tokens).
    public var promptLine: String {
        var ctx: [String] = []
        if let c = context {
            if let s = c.stretchPct { ctx.append("stretch \(String(format: "%.0f", s))%") }
            if c.sparseOutro == true { ctx.append("sparseOutro") }
            if c.bAtmosphericIntro == true { ctx.append("atmIntro") }
            if c.melodicClash == true { ctx.append("melodicClash") }
        }
        var parts: [String] = []
        parts.append(loopOff ? "loopOff" : "loop\(loopBars ?? 2)b")
        if let r = loopReverseMode { parts.append("reverse=\(r.rawValue)") }
        if eq3 { parts.append("3bandEQ") }
        if bEntryBeat > 0 { parts.append("bEntry=\(bEntryBeat)") }
        parts.append("ramp=\(rampBars)")
        if let s = bassSwapBeat { parts.append("swap=\(s)") }
        if let c = aCutFinishBeat { parts.append("cut=\(c)") }
        if let a = mutedAStems, !a.isEmpty { parts.append("muteA(" + a.joined(separator: ",") + ")") }
        if let b = mutedBStems, !b.isEmpty { parts.append("muteB(" + b.joined(separator: ",") + ")") }
        let prefix = ctx.isEmpty ? "" : "[" + ctx.joined(separator: ", ") + "] "
        return "- " + prefix + parts.joined(separator: " ")
    }
}

/// Persistent, thread-safe AI transition memory. Lives in RAM; the file is written
/// only by an explicit flush() and only when something actually changed.
public final class TransitionStyleMemory: @unchecked Sendable {
    public static let fileName = "ai-transition-memory.json"
    public static let maxEntries = 10_000

    private struct FileFormat: Codable {
        var schemaVersion: Int
        var entries: [TransitionStyleExample]
    }

    public let url: URL
    private let lock = NSLock()
    private var entries: [String: TransitionStyleExample] = [:]
    private var dirty = false
    /// Number of physical writes performed (diagnostics / verification).
    public private(set) var writeCount = 0

    public init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let file = try? decoder.decode(FileFormat.self, from: data) {
                for e in file.entries { entries[e.key] = e }
            }
        }
    }

    /// Canonical cross-playlist key: "A.wav -> B.wav".
    public static func pairKey(fromPath: String, toPath: String) -> String {
        (fromPath as NSString).lastPathComponent + " -> " + (toPath as NSString).lastPathComponent
    }

    /// Converts a session key ("pathA\npathB") to the canonical key.
    public static func pairKey(sessionKey: String) -> String? {
        let parts = sessionKey.components(separatedBy: "\n")
        guard parts.count == 2 else { return nil }
        return pairKey(fromPath: parts[0], toPath: parts[1])
    }

    public var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
    public var isDirty: Bool { lock.lock(); defer { lock.unlock() }; return dirty }
    public var all: [TransitionStyleExample] { lock.lock(); defer { lock.unlock() }; return Array(entries.values) }
    public func entry(_ key: String) -> TransitionStyleExample? { lock.lock(); defer { lock.unlock() }; return entries[key] }

    /// True if the stored entry is missing or lacks context that is now available.
    public func needsUpdate(key: String, parameters: TransitionParameters) -> Bool {
        guard TransitionStyleExample.isMeaningful(parameters) else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let old = entries[key] else { return true }
        let probe = TransitionStyleExample(key: key, updatedAt: old.updatedAt, context: nil, parameters: parameters)
        return !probe.sameChoices(old) || old.context?.isEmpty ?? true
    }

    /// Records a user transition. No-op (stays clean) when nothing changed.
    public func upsert(key: String, parameters: TransitionParameters, context: TransitionStyleContext?, now: Date = Date()) {
        guard TransitionStyleExample.isMeaningful(parameters) else { return }
        lock.lock(); defer { lock.unlock() }
        let old = entries[key]
        let mergedContext = (context ?? TransitionStyleContext()).merged(over: old?.context)
        var fresh = TransitionStyleExample(key: key, updatedAt: now, context: mergedContext, parameters: parameters)
        if let old, old.sameChoices(fresh) {
            if old.context == fresh.context { return }
            fresh.updatedAt = old.updatedAt   // context enrichment only: keep recency
        }
        entries[key] = fresh
        dirty = true
        trimLocked()
    }

    private func trimLocked() {
        guard entries.count > Self.maxEntries else { return }
        let sorted = entries.values.sorted { $0.updatedAt > $1.updatedAt }
        entries = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.maxEntries).map { ($0.key, $0) })
    }

    /// Writes the file atomically only if dirty. Returns true if a write happened.
    @discardableResult
    public func flush() -> Bool {
        lock.lock()
        guard dirty else { lock.unlock(); return false }
        let file = FileFormat(schemaVersion: 1, entries: entries.values.sorted { $0.key < $1.key })
        dirty = false
        lock.unlock()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(file) else { return false }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try data.write(to: url, options: .atomic)
            lock.lock(); writeCount += 1; lock.unlock()
            return true
        } catch {
            lock.lock(); dirty = true; lock.unlock()
            return false
        }
    }

    // MARK: Retrieval

    /// Similarity score of a remembered example against the transition being advised on.
    public static func score(_ e: TransitionStyleExample, target: TransitionStyleContext?, now: Date = Date()) -> Double {
        var s = 0.0
        s += e.loopOff ? 2 : 0
        s += e.eq3 ? 1.5 : 0
        s += e.stems ? 1.5 : 0
        s += e.bEntryBeat > 0 ? 0.5 : 0
        if let t = target {
            let c = e.context
            func cmp(_ a: Bool?, _ b: Bool?, weight: Double) {
                guard let a, let b else { return }
                s += (a == b) ? weight : -weight * 0.5
            }
            cmp(t.sparseOutro, c?.sparseOutro, weight: 2)
            cmp(t.bAtmosphericIntro, c?.bAtmosphericIntro, weight: 2)
            cmp(t.highStretch, c?.highStretch, weight: 2)
            cmp(t.melodicClash, c?.melodicClash, weight: 2)
            // Technique affinity: atmospheric/high-stretch targets favour straight Loop Off handoffs;
            // rhythmic/tonal targets favour looped mixes with stem mutes and 3-band exits.
            if let atm = t.atmospheric {
                if atm {
                    s += e.loopOff ? 4 : (e.stems ? -1 : 0)
                } else {
                    s += e.loopOff ? -3 : 0
                    s += e.stems ? 2.5 : 0
                    s += (e.eq3 && t.melodicClash == true) ? 1 : 0
                }
            }
        }
        let ageDays = now.timeIntervalSince(e.updatedAt) / 86_400
        s += ageDays < 14 ? 1 : (ageDays < 60 ? 0.5 : 0)
        return s
    }

    /// Ranks session edits + persistent memory (session wins on key conflict), excludes the target key,
    /// applies a diversity penalty per technique, returns up to maxCount examples.
    public static func rank(
        session: [TransitionStyleExample],
        persistent: [TransitionStyleExample],
        excluding: String?,
        target: TransitionStyleContext?,
        maxCount: Int = 10,
        now: Date = Date()
    ) -> [TransitionStyleExample] {
        var merged: [String: TransitionStyleExample] = [:]
        for e in persistent { merged[e.key] = e }
        for e in session {
            var s = e
            if s.context == nil || s.context!.isEmpty { s.context = merged[e.key]?.context }
            merged[e.key] = s
        }
        if let excluding { merged.removeValue(forKey: excluding) }
        var pool = merged.values.map { ($0, score($0, target: target, now: now)) }
        var picked: [TransitionStyleExample] = []
        var used: [String: Int] = [:]
        while picked.count < maxCount, !pool.isEmpty {
            var bestIndex = 0
            var bestScore = -Double.infinity
            for (i, item) in pool.enumerated() {
                let adj = item.1 - 1.5 * Double(used[item.0.technique] ?? 0)
                if adj > bestScore || (adj == bestScore && item.0.key < pool[bestIndex].0.key) {
                    bestScore = adj; bestIndex = i
                }
            }
            let chosen = pool.remove(at: bestIndex).0
            picked.append(chosen)
            used[chosen.technique, default: 0] += 1
        }
        return picked
    }

    public static func promptBlock(_ examples: [TransitionStyleExample]) -> String {
        guard !examples.isEmpty else { return "" }
        return "User style examples (most similar first):\n" + examples.map(\.promptLine).joined(separator: "\n")
    }
}
