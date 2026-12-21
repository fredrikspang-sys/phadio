#if os(macOS)
import Foundation

#if canImport(FoundationModels)
import FoundationModels

struct TransitionDraft {
    var loopStartBeat: Int
    var loopBars: Int
    var rampBars: Int
    var cutFinishBeat: Int
    var bassSwapBeat: Int
    var loopDisabled: Bool
    var staggeredEQExit: Bool
    var explanation: String
}

struct OrderDraft {
    var indexes: [Int]
    var reasons: [String]
}

struct ExplainDraft {
    var text: String
}

struct SummaryDraft {
    var text: String
}

struct NotesDraft {
    var mood: String
    var genre: String
    var history: String
}

struct IntensityScoreDraft {
    var score: Int
    var reason: String
}

enum MixAssistantError: LocalizedError {
    case timedOut
    case contextExceeded

    var errorDescription: String? {
        switch self {
        case .timedOut:
            return "Modellen brukte for lang tid og ble avbrutt. Prøv igjen."
        case .contextExceeded:
            return "Grunnlaget ble for stort for den lokale modellen. Prøv igjen."
        }
    }
}

@available(macOS 26, *)
@MainActor
enum OnDeviceMixAssistant {
    /// Hard prompt ceiling so instructions + prompt + schema + output always stay well
    /// inside Apple's 4096-token on-device context window even for numeric bar tables.
    private static let maxPromptChars = 2400
    private static let ultraCompactPromptChars = 1100
    private static let responseTimeoutSeconds: UInt64 = 30

    private static let role = """
    Mix assistant. Pick loop (or straight handoff), 3-band exit, ramp, cut and bass swap only from the prompt.
    Loops: 2 or 4 bars. Ramp finishes as B enters. B is never stretched.
    Set loopDisabled=true (straight handoff) + staggeredEQExit=true + short ramp (2-4 bars) + early bass swap (beat 8-12) when Track A has a sparse/polyrhythmic outro, tempo stretch >8%, or Track B has a beatless atmospheric intro.
    Set staggeredEQExit=true whenever tonal/melodic layers overlap during the blend.
    Otherwise cut A above 200 Hz before B's first melodic beat and place one bass swap on a B downbeat at or after cut.
    Follow any saved user style examples in the prompt. Short Norwegian explanations, no emoji, no artist names.
    """

    static func availabilityText() -> String {
        switch SystemLanguageModel.default.availability {
        case .available:
            return ""
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return "Denne Macen støtter ikke Apple Intelligence, så assistenten er av. Miksen virker som før."
            case .appleIntelligenceNotEnabled:
                return "Apple Intelligence er slått av. Slå det på i Systeminnstillinger hvis du vil ha forslag. Miksen virker som før."
            case .modelNotReady:
                return "Modellen er ikke klar ennå (den lastes ned eller er opptatt). Miksen virker som før."
            @unknown default:
                return "Assistenten krever macOS 26 med Apple Intelligence. Miksen virker som før."
            }
        }
    }

    static func transition(prompt: String) async throws -> TransitionDraft {
        let content = try await generated(prompt: prompt, schema: transitionSchema(), instructions: role)
        return TransitionDraft(
            loopStartBeat: try content.value(Int.self, forProperty: "loopStartBeat"),
            loopBars: try content.value(Int.self, forProperty: "loopBars"),
            rampBars: try content.value(Int.self, forProperty: "rampBars"),
            cutFinishBeat: try content.value(Int.self, forProperty: "cutFinishBeat"),
            bassSwapBeat: try content.value(Int.self, forProperty: "bassSwapBeat"),
            loopDisabled: (try? content.value(Bool.self, forProperty: "loopDisabled")) ?? false,
            staggeredEQExit: (try? content.value(Bool.self, forProperty: "staggeredEQExit")) ?? false,
            explanation: try content.value(String.self, forProperty: "explanation")
        )
    }

    static func explain(prompt: String) async throws -> String {
        let content = try await generated(prompt: prompt, schema: explainSchema(), instructions: role)
        return try content.value(String.self, forProperty: "text")
    }

    static func order(prompt: String) async throws -> OrderDraft {
        let content = try await generated(prompt: prompt, schema: orderSchema(), instructions: role)
        return OrderDraft(
            indexes: try content.value([Int].self, forProperty: "indexes"),
            reasons: try content.value([String].self, forProperty: "reasons")
        )
    }

    static func summarize(prompt: String) async throws -> String {
        let content = try await generated(prompt: prompt, schema: summarySchema(), instructions: role)
        return try content.value(String.self, forProperty: "text")
    }

    static func intensitySingle(prompt: String) async throws -> IntensityScoreDraft {
        let content = try await generated(
            prompt: prompt,
            schema: intensitySingleSchema(),
            instructions: """
            Rate perceived musical intensity for one song from numbers only.
            Heavy drums, bass, loudness and relentless pulse score high; bright fiddle/flute without drums score low.
            score 0-100. reason: one short Norwegian line, no emoji, no artist names.
            """
        )
        return IntensityScoreDraft(
            score: try content.value(Int.self, forProperty: "score"),
            reason: try content.value(String.self, forProperty: "reason")
        )
    }

    static func notes(prompt: String) async throws -> NotesDraft {
        let content = try await generated(
            prompt: prompt,
            schema: notesSchema(),
            instructions: "Write evocative description parts. No emoji. Never use the word Vardøger. Do not name artists, projects, or instruments."
        )
        return NotesDraft(
            mood: try content.value(String.self, forProperty: "mood"),
            genre: try content.value(String.self, forProperty: "genre"),
            history: try content.value(String.self, forProperty: "history")
        )
    }

    /// Always creates a fresh LanguageModelSession (no accumulated transcript history),
    /// clamps prompt length to stay well under the 4096-token context window, and bounds
    /// execution with a cancellable timeout so the UI can never stay stuck loading.
    /// includeSchemaInPrompt selects the macOS 26 respond(to:schema:) overload.
    private static func respondOnce(prompt: String, schema: GenerationSchema, instructions: String) async throws -> GeneratedContent {
        let timeoutNs = responseTimeoutSeconds * 1_000_000_000
        return try await withThrowingTaskGroup(of: GeneratedContent.self) { group in
            group.addTask {
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(to: prompt, schema: schema, includeSchemaInPrompt: true)
                return response.content
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNs)
                throw MixAssistantError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw MixAssistantError.timedOut
            }
            return first
        }
    }

    private static func generated(prompt: String, schema: GenerationSchema, instructions: String) async throws -> GeneratedContent {
        let boundedPrompt = prompt.count > maxPromptChars ? String(prompt.prefix(maxPromptChars)) : prompt
        do {
            return try await respondOnce(prompt: boundedPrompt, schema: schema, instructions: instructions)
        } catch let error as LanguageModelSession.GenerationError {
            if case .exceededContextWindowSize = error {
                let ultraCompact = String(boundedPrompt.prefix(ultraCompactPromptChars))
                do {
                    return try await respondOnce(prompt: ultraCompact, schema: schema, instructions: instructions)
                } catch let retryError as LanguageModelSession.GenerationError {
                    if case .exceededContextWindowSize = retryError {
                        throw MixAssistantError.contextExceeded
                    }
                    throw retryError
                }
            }
            throw error
        }
    }

    private static func transitionSchema() throws -> GenerationSchema {
        try GenerationSchema(root: DynamicGenerationSchema(
            name: "TransitionDraft",
            description: "One transition using listed beats and bars, or straight handoff with loopDisabled.",
            properties: [
                integer("loopStartBeat", "Listed clean loop start beat, or tail downbeat when loopDisabled=true"),
                integer("loopBars", "Loop length in bars, 2 or 4", range: 2...4),
                integer("rampBars", "Tempo ramp in bars finishing at B entry (2-4 for straight handoff)", range: 1...16),
                integer("cutFinishBeat", "B beat where A cut above 200 Hz finishes"),
                integer("bassSwapBeat", "B downbeat for single bass swap (8-12 for straight handoff/3-band exit)"),
                boolean("loopDisabled", "True for straight atmospheric handoff without loop (sparse outro, >8% stretch, or beatless B intro)"),
                boolean("staggeredEQExit", "True for staggered 3-band Track A exit (Bass->Highs->Mids) on straight handoffs or overlapping melodies"),
                text("explanation", "2-3 short Norwegian sentences, no emoji, no artist names")
            ]
        ), dependencies: [])
    }

    private static func orderSchema() throws -> GenerationSchema {
        try GenerationSchema(root: DynamicGenerationSchema(
            name: "OrderDraft",
            description: "Permutation of song indexes",
            properties: [
                DynamicGenerationSchema.Property(
                    name: "indexes",
                    description: "Every song index once",
                    schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: Int.self))
                ),
                DynamicGenerationSchema.Property(
                    name: "reasons",
                    description: "One short Norwegian reason per song, no emoji",
                    schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self))
                )
            ]
        ), dependencies: [])
    }

    private static func explainSchema() throws -> GenerationSchema {
        try GenerationSchema(root: DynamicGenerationSchema(
            name: "ExplainDraft",
            description: "Short Norwegian explanation of one transition",
            properties: [
                text("text", "3 short Norwegian sentences from the numbers, no emoji")
            ]
        ), dependencies: [])
    }

    private static func summarySchema() throws -> GenerationSchema {
        try GenerationSchema(root: DynamicGenerationSchema(
            name: "SummaryDraft",
            description: "Short Norwegian summary of mix flags",
            properties: [
                text("text", "3 short Norwegian sentences about the flags, no emoji")
            ]
        ), dependencies: [])
    }

    private static func intensitySingleSchema() throws -> GenerationSchema {
        try GenerationSchema(root: DynamicGenerationSchema(
            name: "IntensityScore",
            description: "Perceived intensity score and short Norwegian reason.",
            properties: [
                integer("score", "Perceived intensity 0-100", range: 0...100),
                text("reason", "One short Norwegian reason, no emoji, no artist names")
            ]
        ), dependencies: [])
    }

    private static func notesSchema() throws -> GenerationSchema {
        try GenerationSchema(root: DynamicGenerationSchema(
            name: "NotesDraft",
            description: "Video description parts with no names and no timestamps",
            properties: [
                text("mood", "One evocative sentence, no instruments, no emoji, no names"),
                text("genre", "Short genre line, no instruments"),
                text("history", "Two sentences of mood, no names, no emoji, no timestamps")
            ]
        ), dependencies: [])
    }

    private static func integer(_ name: String, _ description: String, range: ClosedRange<Int>? = nil) -> DynamicGenerationSchema.Property {
        let guides: [GenerationGuide<Int>] = range.map { [.range($0)] } ?? []
        return DynamicGenerationSchema.Property(
            name: name,
            description: description,
            schema: DynamicGenerationSchema(type: Int.self, guides: guides)
        )
    }

    private static func text(_ name: String, _ description: String) -> DynamicGenerationSchema.Property {
        DynamicGenerationSchema.Property(
            name: name,
            description: description,
            schema: DynamicGenerationSchema(type: String.self)
        )
    }

    private static func boolean(_ name: String, _ description: String) -> DynamicGenerationSchema.Property {
        DynamicGenerationSchema.Property(
            name: name,
            description: description,
            schema: DynamicGenerationSchema(type: Bool.self)
        )
    }
}
#endif
#endif

