import Foundation
#if os(macOS) && canImport(SoundAnalysis) && canImport(AVFoundation)
import AVFoundation
import CoreMedia
import SoundAnalysis
#endif

/// Per-beat Apple SoundAnalysis scanner (built-in .version1 classifier, no external models).
/// Produces vocal and melodic-instrument confidence scores aligned to the song's BeatGrid.
public enum PhraseSoundScan {
    #if os(macOS) && canImport(SoundAnalysis) && canImport(AVFoundation)
    private static let vocalNames: Set<String> = [
        "singing", "choir", "choir_singing", "humming", "speech", "child_speech",
        "child_speech_kid_speaking", "conversation", "narration", "narration_monologue",
        "rapping", "rap", "yodeling", "chant", "mantra", "whisper", "whispering",
        "vocal", "vocals", "a_capella", "acapella"
    ]
    private static let vocalFragments = ["sing", "speech", "choir", "humming", "vocal", "rap", "yodel", "whisper"]
    private static let melodicNames: Set<String> = [
        "violin", "fiddle", "flute", "guitar", "acoustic_guitar", "electric_guitar",
        "plucked_string", "plucked_string_instrument", "harp", "ukulele", "banjo", "mandolin",
        "keyboard", "piano", "electric_piano", "organ", "synthesizer", "synth",
        "brass_instrument", "trumpet", "trombone", "french_horn", "saxophone", "clarinet",
        "oboe", "accordion", "harmonica", "cello", "double_bass", "bowed_string_instrument",
        "singing", "humming", "choir", "choir_singing"
    ]
    #endif

    /// Scan audio with Apple's built-in SoundAnalysis classifier and map results to beat indices.
    /// If beatRange is nil, scans all beats in grid.indices.
    public static func scan(
        audio: SongAudio,
        grid: BeatGrid,
        beatRange: ClosedRange<Int>? = nil
    ) -> [Int: BeatSoundScore] {
        #if os(macOS) && canImport(SoundAnalysis) && canImport(AVFoundation)
        guard audio.sampleRate > 0, audio.frameCount > Int(audio.sampleRate * 0.5), !grid.indices.isEmpty else {
            return [:]
        }
        let targetBeats: [Int]
        if let range = beatRange {
            targetBeats = Array(range)
        } else {
            targetBeats = grid.indices
        }
        guard let firstBeat = targetBeats.first, let lastBeat = targetBeats.last else { return [:] }
        let sr = audio.sampleRate
        let startSec = max(0.0, grid.time(firstBeat) - 0.5)
        let endSec = min(Double(audio.frameCount) / sr, grid.time(lastBeat) + grid.period + 0.5)
        let startSample = max(0, Int((startSec * sr).rounded()))
        let endSample = min(audio.frameCount, Int((endSec * sr).rounded()))
        let totalFrames = endSample - startSample
        guard totalFrames > Int(sr * 0.5) else { return [:] }

        guard let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else {
            return [:]
        }
        request.windowDuration = CMTime(seconds: 0.975, preferredTimescale: 48_000)
        request.overlapFactor = 0.75

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sr,
            channels: 2,
            interleaved: false
        ) else { return [:] }

        let analyzer = SNAudioStreamAnalyzer(format: format)
        let observer = TimelineObserver(offsetSeconds: Double(startSample) / sr)
        do {
            try analyzer.add(request, withObserver: observer)
        } catch {
            return [:]
        }

        let chunkSize = 65_536
        var offset = 0
        while offset < totalFrames {
            let count = min(chunkSize, totalFrames - offset)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channels = buffer.floatChannelData else { break }
            buffer.frameLength = AVAudioFrameCount(count)
            let base = startSample + offset
            for i in 0..<count {
                let idx = base + i
                channels[0][i] = Float(audio.left[idx]) / 32768.0
                channels[1][i] = idx < audio.right.count ? Float(audio.right[idx]) / 32768.0 : channels[0][i]
            }
            analyzer.analyze(buffer, atAudioFramePosition: AVAudioFramePosition(offset))
            offset += count
        }
        analyzer.completeAnalysis()

        let windows = observer.windows
        guard !windows.isEmpty else { return [:] }

        let halfPeriod = 0.5 * grid.period
        var result: [Int: BeatSoundScore] = [:]
        result.reserveCapacity(targetBeats.count)
        var wStart = 0
        for beat in targetBeats {
            let t = grid.time(beat)
            let lo = t - halfPeriod
            let hi = t + halfPeriod
            while wStart < windows.count && windows[wStart].midSec < lo {
                wStart += 1
            }
            var maxVocal = 0.0
            var maxMelodic = 0.0
            var matched = false
            var j = wStart
            while j < windows.count && windows[j].midSec <= hi {
                if windows[j].vocal > maxVocal { maxVocal = windows[j].vocal }
                if windows[j].melodic > maxMelodic { maxMelodic = windows[j].melodic }
                matched = true
                j += 1
            }
            if !matched {
                var bestDist = grid.period
                var bestWin: TimelineObserver.Window? = nil
                if wStart < windows.count {
                    let d = abs(windows[wStart].midSec - t)
                    if d <= bestDist { bestDist = d; bestWin = windows[wStart] }
                }
                if wStart > 0 {
                    let d = abs(windows[wStart - 1].midSec - t)
                    if d <= bestDist { bestDist = d; bestWin = windows[wStart - 1] }
                }
                if let w = bestWin {
                    maxVocal = w.vocal
                    maxMelodic = w.melodic
                    matched = true
                }
            }
            if matched {
                result[beat] = BeatSoundScore(vocal: maxVocal, melodic: maxMelodic)
            }
        }
        return result
        #else
        return [:]
        #endif
    }

    #if os(macOS) && canImport(SoundAnalysis) && canImport(AVFoundation)
    private final class TimelineObserver: NSObject, SNResultsObserving {
        struct Window {
            var midSec: Double
            var vocal: Double
            var melodic: Double
        }

        private let offsetSeconds: Double
        private let lock = NSLock()
        private var items: [Window] = []

        init(offsetSeconds: Double) {
            self.offsetSeconds = offsetSeconds
        }

        var windows: [Window] {
            lock.lock()
            defer { lock.unlock() }
            return items.sorted { $0.midSec < $1.midSec }
        }

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let res = result as? SNClassificationResult else { return }
            let tr = res.timeRange
            let start = tr.start.seconds
            let dur = tr.duration.seconds
            guard start.isFinite, dur.isFinite else { return }
            let mid = offsetSeconds + start + 0.5 * dur
            var vocal = 0.0
            var melodic = 0.0
            for c in res.classifications {
                let id = c.identifier
                let conf = c.confidence
                if conf <= 0.01 { continue }
                if PhraseSoundScan.vocalNames.contains(id) {
                    if conf > vocal { vocal = conf }
                } else {
                    let lower = id.lowercased()
                    if PhraseSoundScan.vocalFragments.contains(where: { lower.contains($0) }) {
                        if conf > vocal { vocal = conf }
                    }
                }
                if PhraseSoundScan.melodicNames.contains(id) {
                    if conf > melodic { melodic = conf }
                }
            }
            lock.lock()
            items.append(Window(midSec: mid, vocal: vocal, melodic: melodic))
            lock.unlock()
        }

        func request(_ request: SNRequest, didFailWithError error: Error) {}
    }
    #endif
}

/// Automatic phrase-end detector for song A inside song B (Option A: loop-only).
/// Uses Apple SoundAnalysis vocal + melodic scores as the ONLY trigger (no tonal fallback when
/// scores are missing), with per-beat mid energy (melodic300to4000 / harmonic1500to4000) as a
/// secondary guard against clipping held note tails. Never cuts earlier than plannedSwapBeat.
public enum PhraseCutoff {
    public struct Detection: Sendable, Equatable {
        /// Target downbeat of B where A's fast fade-out finishes (>= plannedSwapBeat).
        public var cutoffBeat: Int
        /// Always true (requires real Apple SoundAnalysis scores).
        public var usedSoundAnalysis: Bool
    }

    /// Active threshold for SoundAnalysis vocal/melodic presence (matches BarAnalysis 0.35 vocal tag).
    public static let activePresenceThreshold = 0.35
    /// Confident-off threshold for SoundAnalysis (drops even if rhythmic mids remain).
    public static let clearOffPresenceThreshold = 0.12
    /// Guarded-off threshold for SoundAnalysis (requires mid-energy drop guard).
    public static let guardedOffPresenceThreshold = 0.24
    /// Mid-energy drop (dB below phrase 75th percentile) for secondary guard.
    public static let midEnergyDropDB = 5.0
    /// Maximum extra beats past plannedSwapBeat to wait for a phrase drop (4 bars = 16 beats).
    public static let maxExtraBeatsAfterSwap = 16

    public static func detect(
        outgoing: [ClassifiedBeat],
        outgoingMeasurements: [BeatMeasurement],
        outgoingSoundScores: [Int: BeatSoundScore],
        outgoingGrid: BeatGrid,
        outgoingFrames: Int?,
        loop: LoopPick,
        rampBeats: Int,
        entryBeat: Int,
        downbeatMod4: Int,
        plannedSwapBeat: Int
    ) -> Detection? {
        guard !outgoing.isEmpty, !outgoingSoundScores.isEmpty else { return nil }
        let loopLen = max(1, loop.lengthBeats)
        let loopIndices = (0..<loopLen).map { loop.startBeat + $0 }
        // Require real Apple SoundAnalysis scores covering the loop. No fallback to tonal flag.
        guard loopIndices.contains(where: { outgoingSoundScores[$0] != nil }) else { return nil }

        let classifiedByBeat = Dictionary(uniqueKeysWithValues: outgoing.map { ($0.index, $0) })
        let measByBeat = Dictionary(uniqueKeysWithValues: outgoingMeasurements.map { ($0.index, $0) })

        func aBeatFor(offset k: Int) -> Int {
            let pos = (rampBeats + k) % loopLen
            return loop.startBeat + (pos >= 0 ? pos : pos + loopLen)
        }

        func presence(of beat: Int) -> Double? {
            outgoingSoundScores[beat]?.presence
        }

        func midEnergy(of beat: Int) -> Double? {
            measByBeat[beat]?.melodic300to4000 ?? classifiedByBeat[beat]?.melodic
        }

        func highMidEnergy(of beat: Int) -> Double? {
            measByBeat[beat]?.harmonic1500to4000
        }

        // Require a real sustained vocal/melodic phrase inside the loop:
        // at least 2 consecutive beats with SoundAnalysis presence >= 0.35.
        // This prevents brief 1-beat spikes on clean rhythmic loops from triggering false cutoffs.
        var activeMidSamples: [Double] = []
        var activeHighMidSamples: [Double] = []
        var consecutiveActive = 0
        var hasActivePhrase = false
        for b in loopIndices {
            if let p = presence(of: b), p >= activePresenceThreshold {
                consecutiveActive += 1
                if consecutiveActive >= 2 { hasActivePhrase = true }
                if let m = midEnergy(of: b) { activeMidSamples.append(m) }
                if let h = highMidEnergy(of: b) { activeHighMidSamples.append(h) }
            } else {
                consecutiveActive = 0
            }
        }

        // Clean loop (no sustained vocal/melodic phrase): keep Beatmatch-bassalign behavior unchanged.
        guard hasActivePhrase else { return nil }

        let midRef = activeMidSamples.isEmpty ? -30.0 : Math.percentile(activeMidSamples, 75)
        let highMidRef = activeHighMidSamples.isEmpty ? -36.0 : Math.percentile(activeHighMidSamples, 75)

        func isDropped(offset k: Int) -> Bool {
            let ab = aBeatFor(offset: k)
            guard let p = presence(of: ab) else { return false }
            if p < clearOffPresenceThreshold {
                return true
            }
            if p < guardedOffPresenceThreshold {
                let m = midEnergy(of: ab)
                let h = highMidEnergy(of: ab)
                let tonal = classifiedByBeat[ab]?.tonal ?? false
                let energyDropped = (m.map { $0 <= midRef - midEnergyDropDB } ?? false)
                    || (h.map { $0 <= highMidRef - midEnergyDropDB } ?? false)
                    || !tonal
                return energyDropped
            }
            return false
        }

        let swapOffset = max(BassSwap.minimumOverlapBeats, plannedSwapBeat - entryBeat)
        let searchStart = max(0, swapOffset - 1)
        let searchEnd = swapOffset + maxExtraBeatsAfterSwap

        // Find the first 2 consecutive dropped beats at or after the bassalign swap window.
        var foundOffset: Int? = nil
        var consecutiveDropped = 0
        for k in searchStart...searchEnd {
            if isDropped(offset: k) {
                consecutiveDropped += 1
                if consecutiveDropped >= 2 {
                    foundOffset = k - 1
                    break
                }
            } else {
                consecutiveDropped = 0
            }
        }

        guard let dropOffset = foundOffset else {
            // Phrase never drops inside the loop; keep bassalign behavior (gradual fade to tSwap).
            return nil
        }

        // Snap cutoff UP to a bar boundary (downbeat of B), NEVER earlier than plannedSwapBeat.
        let down = ((downbeatMod4 % 4) + 4) % 4
        var cutoff = max(plannedSwapBeat, entryBeat + dropOffset + 1)
        let rem = (((cutoff - down) % 4) + 4) % 4
        if rem != 0 {
            cutoff += (4 - rem)
        }
        return Detection(cutoffBeat: cutoff, usedSoundAnalysis: true)
    }
}


/// General adaptive vocal-clash detector using cached Apple SoundAnalysis per-beat vocal scores.
/// Triggers only when BOTH A's loop has sustained vocals AND B's intro has active vocals inside
/// A's vocal fade-out window. Returns nil for non-clashing pairs so their mix is untouched.
public enum VocalClashGuard {
    /// Confident vocal threshold (matches BarAnalysis 0.35 vocal tag).
    public static let activeVocalThreshold = 0.35
    /// Supporting vocal threshold to distinguish sustained vocals from single-beat spikes.
    public static let supportingVocalThreshold = 0.25
    /// Minimum beats in A's loop at or above supportingVocalThreshold.
    public static let minOutgoingVocalBeats = 2
    /// Smooth reveal length (1 bar = 4 beats) for B's mid/vocal band after A's voice fades down.
    public static let revealFadeBeats = 4

    public static func detect(
        outgoingSoundScores: [Int: BeatSoundScore],
        incomingSoundScores: [Int: BeatSoundScore],
        loop: LoopPick,
        entryBeat: Int,
        cutEndBeat: Int,
        swapBeat: Int,
        phraseCutoffBeat: Int?,
        manualCutActive: Bool
    ) -> VocalGuard? {
        guard !outgoingSoundScores.isEmpty, !incomingSoundScores.isEmpty else { return nil }
        let loopLen = max(1, loop.lengthBeats)
        let loopBeats = loop.startBeat..<(loop.startBeat + loopLen)
        guard loopBeats.contains(where: { outgoingSoundScores[$0] != nil }) else { return nil }

        // Determine the beat of B where A's mid/vocal fade-out finishes (mirrors Mixer.swift).
        // If PhraseCutoff was placed far past the intro (>24 beats after entry, e.g. very late bass swap),
        // evaluate against the standard 4-bar intro fade window so B's mids are never muted for a whole verse.
        let standardFadeEndBeat: Int = {
            let midHitBeat = min(swapBeat, max(entryBeat, cutEndBeat + 1))
            return min(swapBeat, max(midHitBeat + 8, entryBeat + 16))
        }()
        let usePhraseCutoff = !manualCutActive && phraseCutoffBeat != nil && (phraseCutoffBeat! - entryBeat) <= 24
        let aFadeEndBeat: Int
        if manualCutActive {
            aFadeEndBeat = cutEndBeat
        } else if usePhraseCutoff, let cutoff = phraseCutoffBeat {
            aFadeEndBeat = cutoff
        } else {
            aFadeEndBeat = standardFadeEndBeat
        }
        guard aFadeEndBeat > entryBeat + 2 else { return nil }

        // 1. Check whether A's loop carries sustained vocals.
        var aMaxVocal = 0.0
        var aVocalBeats = 0
        for b in loopBeats {
            let v = outgoingSoundScores[b]?.vocal ?? 0.0
            if v > aMaxVocal { aMaxVocal = v }
            if v >= supportingVocalThreshold { aVocalBeats += 1 }
        }
        guard aMaxVocal >= activeVocalThreshold, aVocalBeats >= minOutgoingVocalBeats else {
            return nil
        }

        // 2. Check whether B's intro has active vocals inside A's vocal fade-out window.
        let bWindow = entryBeat..<aFadeEndBeat
        var bMaxVocal = 0.0
        var bVocalBeats = 0
        var bFirstVocalBeat: Int? = nil
        for b in bWindow {
            let v = incomingSoundScores[b]?.vocal ?? 0.0
            if v > bMaxVocal { bMaxVocal = v }
            if v >= supportingVocalThreshold {
                bVocalBeats += 1
                if bFirstVocalBeat == nil { bFirstVocalBeat = b }
            }
        }
        guard bMaxVocal >= activeVocalThreshold || bVocalBeats >= 2 else {
            return nil
        }

        // 3. Hold B's mid/vocal band hidden until A's voice has dropped cleanly (~ -18 to -20 dB or silent),
        // then smoothly reveal B's mid band over 1 bar (4 beats).
        let revealStart: Int
        if manualCutActive {
            revealStart = max(entryBeat + 1, aFadeEndBeat)
        } else if usePhraseCutoff {
            revealStart = max(entryBeat + 4, aFadeEndBeat - 1)
        } else {
            // Equal-power fade over up to 32 beats reaches ~0.098 (-20.2 dB) at 2 beats before aFadeEndBeat.
            revealStart = max(entryBeat + 4, aFadeEndBeat - 2)
        }
        let revealEnd = revealStart + revealFadeBeats
        return VocalGuard(
            bMidRevealStartBeat: revealStart,
            bMidRevealEndBeat: revealEnd,
            bFirstVocalBeat: bFirstVocalBeat ?? entryBeat,
            aLoopMaxVocal: aMaxVocal,
            bIntroMaxVocal: bMaxVocal
        )
    }
}


/// General adaptive melodic-clash detector combining physical tonality/harmonic prominence
/// with cached Apple SoundAnalysis melodic/vocal scores.
/// Activates only when BOTH outgoing A's loop carries a strong, sustained non-vocal melody
/// AND incoming B's opening bars also carry a strong, audible melody — so blending them
/// would create harmonic clash / mud. Defers to manual cuts and VocalClashGuard.
public enum MelodicClashCut {
    public static let minOutgoingTonalRatio = 0.85
    public static let minOutgoingTonalityDB = 6.0
    public static let minOutgoingHarmVsP50DB = 0.5
    public static let minOutgoingMelVsP50DB = 0.5
    public static let maxOutgoingVocalSA = 0.35
    public static let minOutgoingMelodicSA = 0.25

    public static let minIncomingTonalRatio = 0.75
    public static let minIncomingTonalityDB = 6.0
    public static let minIncomingHarmVsP50DB = -6.0
    public static let minIncomingMeanMelodicSA = 0.25
    public static let minIncomingMaxMelodicSA = 0.35

    public static func detect(
        outgoing: [ClassifiedBeat],
        incoming: [ClassifiedBeat],
        outgoingMeasurements: [BeatMeasurement],
        incomingMeasurements: [BeatMeasurement],
        outgoingSoundScores: [Int: BeatSoundScore],
        incomingSoundScores: [Int: BeatSoundScore],
        loop: LoopPick,
        entryBeat: Int,
        vocalGuard: VocalGuard?,
        manualCutActive: Bool
    ) -> Bool {
        guard !manualCutActive, vocalGuard == nil else { return false }
        guard !outgoingMeasurements.isEmpty, !incomingMeasurements.isEmpty else { return false }

        let aClassMap = Dictionary(uniqueKeysWithValues: outgoing.map { ($0.index, $0) })
        let aMeasMap = Dictionary(uniqueKeysWithValues: outgoingMeasurements.map { ($0.index, $0) })
        let aHarmP50 = Math.percentile(outgoingMeasurements.map(\.harmonic200to1500), 50)
        let aMelP50 = Math.percentile(outgoingMeasurements.map(\.melodic300to4000), 50)

        var aCount = 0
        var aTonalCount = 0
        var aTonalitySum = 0.0
        var aHarmVsP50Sum = 0.0
        var aMelVsP50Sum = 0.0
        var aSACount = 0
        var aMaxMelodicSA = 0.0
        var aMaxVocalSA = 0.0

        for beat in loop.startBeat..<(loop.startBeat + max(1, loop.lengthBeats)) {
            if let c = aClassMap[beat], let m = aMeasMap[beat] {
                aCount += 1
                if c.tonal { aTonalCount += 1 }
                aTonalitySum += (m.harmonic200to1500 - m.percussive200to1500)
                aHarmVsP50Sum += (m.harmonic200to1500 - aHarmP50)
                aMelVsP50Sum += (m.melodic300to4000 - aMelP50)
            }
            if let sc = outgoingSoundScores[beat] {
                aSACount += 1
                aMaxMelodicSA = max(aMaxMelodicSA, sc.melodic)
                aMaxVocalSA = max(aMaxVocalSA, sc.vocal)
            }
        }
        guard aCount >= 4 else { return false }
        let aTonalRatio = Double(aTonalCount) / Double(aCount)
        let aMeanTonality = aTonalitySum / Double(aCount)
        let aMeanHarmVsP50 = aHarmVsP50Sum / Double(aCount)
        let aMeanMelVsP50 = aMelVsP50Sum / Double(aCount)

        guard aTonalRatio >= minOutgoingTonalRatio,
              aMeanTonality >= minOutgoingTonalityDB,
              aMeanHarmVsP50 >= minOutgoingHarmVsP50DB,
              aMeanMelVsP50 >= minOutgoingMelVsP50DB else {
            return false
        }
        if aSACount > 0 {
            guard aMaxVocalSA < maxOutgoingVocalSA,
                  aMaxMelodicSA >= minOutgoingMelodicSA else {
                return false
            }
        }

        let bClassMap = Dictionary(uniqueKeysWithValues: incoming.map { ($0.index, $0) })
        let bMeasMap = Dictionary(uniqueKeysWithValues: incomingMeasurements.map { ($0.index, $0) })
        let bHarmP50 = Math.percentile(incomingMeasurements.map(\.harmonic200to1500), 50)

        var bCount = 0
        var bTonalCount = 0
        var bTonalitySum = 0.0
        var bHarmVsP50Sum = 0.0
        var bSACount = 0
        var bMelodicSASum = 0.0
        var bMaxMelodicSA = 0.0

        for beat in entryBeat..<(entryBeat + 8) {
            if let c = bClassMap[beat], let m = bMeasMap[beat] {
                bCount += 1
                if c.tonal { bTonalCount += 1 }
                bTonalitySum += (m.harmonic200to1500 - m.percussive200to1500)
                bHarmVsP50Sum += (m.harmonic200to1500 - bHarmP50)
            }
            if let sc = incomingSoundScores[beat] {
                bSACount += 1
                bMelodicSASum += sc.melodic
                bMaxMelodicSA = max(bMaxMelodicSA, sc.melodic)
            }
        }
        guard bCount >= 1 else { return false }
        let bTonalRatio = Double(bTonalCount) / Double(bCount)
        let bMeanTonality = bTonalitySum / Double(bCount)
        let bMeanHarmVsP50 = bHarmVsP50Sum / Double(bCount)

        guard bTonalRatio >= minIncomingTonalRatio,
              bMeanTonality >= minIncomingTonalityDB,
              bMeanHarmVsP50 >= minIncomingHarmVsP50DB else {
            return false
        }
        if bSACount > 0 {
            let bMeanMelodicSA = bMelodicSASum / Double(bSACount)
            guard bMeanMelodicSA >= minIncomingMeanMelodicSA || bMaxMelodicSA >= minIncomingMaxMelodicSA else {
                return false
            }
        }
        return true
    }
}
