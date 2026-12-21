#if os(macOS)
import Foundation

/// Turns engine messages into Norwegian at the point they are shown.
/// The engine strings stay in English because the tests lock them.
enum Norwegian {
    static func surface(_ text: String) -> String {
        if AppLanguage.current == .en { return text }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return text }
        if let exact = phrases[trimmed] { return exact }
        for (prefix, norwegian) in prefixes where trimmed.hasPrefix(prefix) {
            return norwegian
        }
        if let name = name(in: trimmed, suffix: " is not a WAV file.") {
            return "\(name) er ikke en WAV-fil."
        }
        if let name = name(in: trimmed, suffix: " is already in the playlist.") {
            return "\(name) ligger allerede i spillelisten."
        }
        if let name = name(in: trimmed, suffix: " has a truncated fmt chunk.") {
            return "\(name) har en avkuttet fmt-del."
        }
        if let name = name(in: trimmed, suffix: " has a truncated extensible fmt chunk.") {
            return "\(name) har en avkuttet utvidet fmt-del."
        }
        if trimmed.contains(" has a truncated ") && trimmed.hasSuffix(" chunk.") {
            return "Filen har en avkuttet WAV-del."
        }
        if let name = name(in: trimmed, suffix: " has no fmt chunk.") {
            return "\(name) mangler fmt-delen."
        }
        if let name = name(in: trimmed, suffix: " has no data chunk.") {
            return "\(name) mangler data-delen."
        }
        if let name = name(in: trimmed, suffix: " has a data chunk that is not a whole number of frames.") {
            return "\(name) har en data-del som ikke går opp i hele rammer."
        }
        if trimmed.contains(" channels. Phadio mixes mono or stereo.") {
            return "Filen er verken mono eller stereo. Phadio mikser bare de to."
        }
        if trimmed.contains(" has a sample rate Phadio cannot use") {
            return "Sampleraten kan ikke brukes."
        }
        if trimmed.contains(" is not 16-bit PCM.") {
            return "Filen er ikke 16-bit PCM. Phadio gjør ikke om flyttall eller komprimert lyd."
        }
        if trimmed.hasPrefix("Could not create ") {
            return "Kunne ikke opprette filen."
        }
        if trimmed.hasPrefix("AVFoundation reads ") {
            return "AVFoundation leser en annen samplerate enn WAV-hodet."
        }
        if trimmed.hasPrefix("Transition "), let range = trimmed.range(of: ": ") {
            return "Overgang \(trimmed[trimmed.index(trimmed.startIndex, offsetBy: "Transition ".count)..<range.lowerBound]): \(surface(String(trimmed[range.upperBound...])))"
        }
        if let beats = beats(trimmed) { return beats }
        if let reading = reading(trimmed) { return reading }
        if let analysing = analysing(trimmed) { return analysing }
        if let done = analysed(trimmed) { return done }
        if trimmed.hasPrefix("Saved ") { return "Lagret \(trimmed.dropFirst("Saved ".count))" }
        if trimmed.hasPrefix("Wrote ") { return "Skrev \(trimmed.dropFirst("Wrote ".count))" }
        return text
    }

    private static func name(in text: String, suffix: String) -> String? {
        guard text.hasSuffix(suffix) else { return nil }
        return String(text.dropLast(suffix.count))
    }

    private static func beats(_ text: String) -> String? {
        guard text.hasPrefix("Beats "), text.contains(" of ") else { return nil }
        let body = text.dropFirst("Beats ".count)
        let parts = body.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 3, parts[1] == "of" else { return nil }
        return "Slag \(parts[0]) av \(parts[2])"
    }

    private static func reading(_ text: String) -> String? {
        guard text.hasPrefix("Reading "), text.hasSuffix("…") else { return nil }
        return "Leser \(text.dropFirst("Reading ".count))"
    }

    private static func analysing(_ text: String) -> String? {
        guard text.hasPrefix("Analysing "), text.hasSuffix("…") else { return nil }
        return "Analyserer \(text.dropFirst("Analysing ".count))"
    }

    private static func analysed(_ text: String) -> String? {
        guard let colon = text.range(of: ": "), text.contains(" BPM, "), text.hasSuffix(" beats.") else { return nil }
        let name = text[..<colon.lowerBound]
        let rest = text[colon.upperBound...]
        let bits = rest.split(separator: " ")
        guard let bpm = bits.first, let count = bits.dropFirst(2).first else { return nil }
        return "\(name): \(bpm) slag/min, \(count) slag."
    }

    private static let phrases: [String: String] = [
        "Add 16-bit WAV files. Phadio does not resample them.": "Legg til 16-bit WAV. Phadio sampler ikke om.",
        "Finding the beat grid…": "Finner takten…",
        "Wait for both songs to finish analysing.": "Vent til begge låtene er analysert.",
        "This transition has no clean rhythm loop.": "Denne overgangen har ingen ren rytmesløyfe.",
        "Rendering a preview…": "Lager en forhåndsvisning…",
        "Rendering the transition…": "Rendrer overgangen…",
        "Every song needs a finished analysis before the mix can render.": "Hver låt må være ferdig analysert før miksen kan rendres.",
        "Rendering the playlist…": "Rendrer spillelisten…",
        "No clean rhythm-only segment in the outgoing song. A loop would carry melody or humming into the next track. Set a loop start to override this, or raise the tonality threshold if a borderline bar should count as rhythm.": "Ingen ren rytme-sløyfe i låten som går ut. En sløyfe ville tatt med melodi eller nynning. Sett et sløyfestart for å overstyre, eller hev tonalitetsgrensen hvis en takt på grensen skal telle som rytme.",
        "No rhythmic segment found in the outgoing song. Set a loop start manually to override.": "Ingen rytmisk del funnet i låten som går ut. Sett sløyfestart manuelt for å overstyre.",
        "Sparse or irregular beat grid in the outgoing song — using best-effort loop fallback. Check by ear or set a manual loop start.": "Glissent eller ujevnt taktrutenett i låten som går ut – bruker beste-mulig sløyfe. Hør over overgangen eller sett sløyfestart manuelt.",
        "Manual loop start was clamped to fit inside the outgoing song.": "Manuelt sløyfestart ble tilpasset for å få plass i låten som går ut.",
        "The loop is on a bar, but not on the phrase downbeat the grid preferred.": "Sløyfen ligger på en takt, men ikke på frase-nedslaget rutenettet foretrakk.",
        "These two songs are not the same sample rate.": "Disse to låtene har ikke samme samplerate. Phadio sampler ikke om.",
        "The bass crossover is too close to the Nyquist frequency.": "Bassdelingen ligger for nær Nyquist-frekvensen.",
        "This loop is not clean. Melody or humming inside it will be repeated under the next song.": "Denne sløyfen er ikke ren. Melodi eller nynning inni den blir gjentatt under neste låt.",
        "The clean loop is on a bar, but not on the phrase downbeat the grid preferred.": "Den rene sløyfen ligger på en takt, men ikke på frase-nedslaget rutenettet foretrakk.",
        "B's melody is already present on the entry beat, so A's mids are cut immediately. Check this transition by ear.": "Melodien i B er allerede der på inngangsslaget, så mellomtonene i A kuttes med en gang. Hør på overgangen.",
        "The low crossover is not below the high crossover. The render will swap them.": "Bassdelingen ligger ikke under diskant-delingen. Rendringen bytter dem.",
        "A 1-bar loop is an override. Automatic detection only considers 4 bars, then 2.": "En sløyfe på 1 takt er et unntak. Automatikken ser på 4 takter, deretter 2.",
        "The bass swap is not on a downbeat of B.": "Bassbyttet ligger ikke på et nedslag i B.",
        "The bass swap is very close to the melodic cut.": "Bassbyttet ligger tett på melodikuttet.",
        "No bar of B had bass close to A's loop.": "Ingen takt i B hadde bass nær sløyfen i A.",
        "No early bar of B had bass beats aligned with A's loop. The swap uses the best available early bar.": "Ingen tidlig takt i B hadde bass-slag på linje med sløyfen i A. Bassbyttet bruker den beste tilgjengelige tidlige takten.",
        "B has no downbeat with a bass measurement.": "B har ikke et nedslag med bassmåling.",
        "This mix would pass the 4 GB WAV limit. Split the playlist.": "Denne miksen passerer grensen på 4 GB for WAV. Del spillelisten.",
        "The WAV header is truncated.": "WAV-hodet er avkuttet.",
        "A tracklist needs at least two analysed songs.": "En sporliste trenger minst to analyserte låter.",
        "A mix needs at least two analysed songs.": "En miks trenger minst to analyserte låter.",
        "Each pair of songs needs its own transition settings.": "Hvert låtpar trenger sine egne overgangsinnstillinger.",
        "No clean rhythm loop.": "Ingen ren rytmesløyfe.",
        "This transition has no loop.": "Denne overgangen har ingen sløyfe.",
        "This transition was refused.": "Denne overgangen ble avvist.",
        "Both songs must share one sample rate. Phadio does not resample.": "Begge låtene må ha samme samplerate. Phadio sampler ikke om.",
        "The rendered window is empty.": "Vinduet som skulle rendres er tomt.",
        "Every song has to be the same sample rate. Phadio does not resample, so export them together at 48 kHz (or whichever rate they already share).": "Alle låtene må ha samme samplerate. Phadio sampler ikke om, så eksporter dem sammen på 48 kHz (eller den raten de allerede deler).",
        "The ramp and the loop each need at least one bar.": "Både rampen og sløyfen trenger minst én takt.",
        "The bass swap has to land on a later beat than B's entry.": "Bassbyttet må komme på et senere slag enn der B kommer inn.",
        "A's melodic cut needs a later end beat than its start.": "Melodikuttet i A må slutte på et senere slag enn det starter.",
        "The loop does not fit inside the outgoing song.": "Sløyfen får ikke plass i låten som går ut.",
        "Not enough of the outgoing song is left between the previous transition and this loop.": "Det er ikke nok igjen av låten som går ut mellom forrige overgang og denne sløyfen.",
        "The tempo map for this transition is empty.": "Tempokartet for denne overgangen er tomt.",
        "This transition is too short to finish the bass swap.": "Overgangen er for kort til å fullføre bassbyttet.",
        "B does not contain enough audio after the bass swap.": "B har ikke nok lyd etter bassbyttet.",
        "frames is too short to find a beat grid.": "Filen er for kort til å finne en takt.",
        "No steady beat grid was found. The tempo may be too free, or the file too quiet.": "Fant ikke et jevnt taktrutenett. Tempoet kan være for fritt, eller filen for svak.",
        "Could not open an audio format for preview.": "Kunne ikke åpne et lydformat for avspilling.",
        "Could not allocate the preview buffer.": "Kunne ikke lage lydbufferen.",
        "There is no audio to play.": "Ingen lyd å spille."
    ]

    private static let prefixes: [(String, String)] = [
        ("These two songs are not the same sample rate", "Disse to låtene har ikke samme samplerate. Phadio sampler ikke om."),
        ("A's melodic cut finishes after", "Melodikuttet i A slutter etter første melodiske slag i B. De to melodiene kan overlappe."),
        ("The output file is", "Utfilen og låtene har ikke samme samplerate.")
    ]
}
#endif
