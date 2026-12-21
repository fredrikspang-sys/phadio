#if os(macOS)
import AppKit
import Foundation
import UniformTypeIdentifiers
import BeatmatchEngine
import BeatmatchRubberBand

extension PlaylistModel {
    func scheduleWaveform(id: UUID, audio: SongAudio) {
        guard keepsSong(id), let url = songs.first(where: { $0.id == id })?.url else { return }
        waveformBusy = waveformBusy.union([id])
        let box = ModelBox(self)
        Task { @MainActor in
            let cached = await ImportQueue.read { @Sendable () -> WaveformPyramid? in
                WaveformCache.load(for: url)
            }
            guard let model = box.model else { return }
            guard model.keepsSong(id) else {
                model.waveformBusy.remove(id)
                return
            }
            if case .success(let hit?) = cached {
                model.waveforms[id] = hit
                model.waveformBusy.remove(id)
                model.scheduleRGBWaveform(id: id, url: url, audio: audio)
                return
            }
            model.buildWaveform(id: id, url: url, audio: audio)
            model.scheduleRGBWaveform(id: id, url: url, audio: audio)
        }
    }

    func scheduleRGBWaveform(id: UUID, url: URL, audio: SongAudio) {
        guard keepsSong(id), rgbWaveforms[id] == nil else { return }
        let box = ModelBox(self)
        Task { @MainActor in
            let cached = await ImportQueue.read { @Sendable () -> RGBWaveformPyramid? in
                RGBWaveformCache.load(for: url)
            }
            guard let model = box.model, model.keepsSong(id) else { return }
            if case .success(let hit?) = cached {
                model.rgbWaveforms[id] = hit
                return
            }
            AnalysisScheduler.shared.perform(song: id, work: { @Sendable () -> RGBWaveformPyramid in
                let built = RGBWaveformPyramid.build(left: audio.left, right: audio.right, sampleRate: audio.sampleRate)
                RGBWaveformCache.save(built, for: url)
                return built
            }, finish: { result in
                MainActor.assumeIsolated {
                    guard let model = box.model, model.keepsSong(id) else { return }
                    if case .success(let rgb) = result {
                        model.rgbWaveforms[id] = rgb
                    }
                }
            })
        }
    }

    private func buildWaveform(id: UUID, url: URL, audio: SongAudio) {
        guard keepsSong(id) else {
            waveformBusy.remove(id)
            return
        }
        let box = ModelBox(self)
        AnalysisScheduler.shared.perform(song: id, work: { @Sendable () -> WaveformPyramid in
            let built = WaveformPyramid.build(left: audio.left, right: audio.right, sampleRate: audio.sampleRate)
            WaveformCache.save(built, for: url)
            return built
        }, finish: { result in
            MainActor.assumeIsolated {
                guard let model = box.model else { return }
                model.waveformBusy.remove(id)
                guard case .success(let wave) = result else { return }
                guard model.keepsSong(id) else { return }
                model.waveforms[id] = wave
            }
        })
    }

    func schedulePortrait(id: UUID, audio: SongAudio, analysis: SongAnalysis) {
        guard keepsSong(id) else { return }
        let thresholds = drumThresholds
        let box = ModelBox(self)
        AnalysisScheduler.shared.perform(song: id, work: { @Sendable () -> SongPortrait in
            let beats = analysis.classified(.v7)
            return BarAnalysis.song(audio: audio, grid: analysis.grid, beats: beats)
        }, finish: { result in
            MainActor.assumeIsolated {
                guard let model = box.model else { return }
                guard case .success(let portrait) = result else { return }
                guard model.keepsSong(id) else { return }
                model.portraits[id] = portrait.retagged(thresholds)
                model.refreshIntensityRankFeatures()
                if model.waveforms[id] == nil {
                    model.scheduleWaveform(id: id, audio: audio)
                }
                model.refreshBriefs()
                model.scanVocals(for: id)
            }
        })
    }

    private func buildBrief(from: SongItem, to: SongItem) -> String? {
        guard let aAnalysis = from.analysis, let bAnalysis = to.analysis,
              let aPortrait = portraits[from.id], let bPortrait = portraits[to.id] else { return nil }
        let settings = settings(from: from, to: to)
        return MixBrief.transition(
            outgoingName: from.url.deletingPathExtension().lastPathComponent,
            incomingName: to.url.deletingPathExtension().lastPathComponent,
            outgoing: aAnalysis,
            incoming: bAnalysis,
            outgoingBars: aPortrait.bars,
            incomingBars: bPortrait.bars,
            outgoingKey: aPortrait.keyName,
            incomingKey: bPortrait.keyName,
            parameters: settings
        )
    }

    private func ensureBrief(from: SongItem, to: SongItem) -> String? {
        let key = pairKey(from, to)
        if let existing = briefs[key] { return existing }
        guard let built = buildBrief(from: from, to: to) else { return nil }
        briefs[key] = built
        return built
    }

    private func missingBriefMessage(from: SongItem, to: SongItem) -> String {
        if from.analysis == nil || to.analysis == nil {
            return L("Tekstbeskrivelsen er ikke klar ennå. Vent til analysen er ferdig.", "Text description is not ready yet. Wait for analysis to finish.")
        }
        return L("Tekstbeskrivelsen er ikke klar ennå. Vent til taktportrettet er ferdig.", "Text description is not ready yet. Wait for the bar portrait to finish.")
    }

    /// Rebuilds only the brief for one edited pair (a pair's brief depends only on its two songs).
    func refreshBrief(from: SongItem, to: SongItem) {
        if let text = buildBrief(from: from, to: to) {
            briefs[pairKey(from, to)] = text
        }
    }

    func refreshBriefs() {
        guard songs.count >= 2 else { return }
        for index in 0..<(songs.count - 1) {
            let from = songs[index]
            let to = songs[index + 1]
            if let text = buildBrief(from: from, to: to) {
                briefs[pairKey(from, to)] = text
            }
        }
    }

    func scanVocals(for id: UUID) {
        guard keepsSong(id) else { return }
        guard let song = songs.first(where: { $0.id == id }),
              let analysis = song.analysis,
              let portrait = portraits[id] else { return }
        let ranges = Array(vocalRanges(audio: song.audio, analysis: analysis, portrait: portrait).prefix(6))
        let left = song.audio.left
        let right = song.audio.right
        let rate = song.audio.sampleRate
        let personal = currentModelURL()
        let thresholds = drumThresholds
        let period = analysis.grid.period
        let starting = portrait
        let songAudio = song.audio
        let songURL = song.url
        let baseAnalysis = analysis
        let needSoundScores = analysis.soundScores.isEmpty
        let box = ModelBox(self)
        AnalysisScheduler.shared.perform(song: id, work: { @Sendable () -> (SongPortrait, [Int: BeatSoundScore]?) in
            var updated = starting
            for range in ranges {
                let sliceL = Array(left[range.lowerBound..<range.upperBound])
                let sliceR = Array(right[range.lowerBound..<range.upperBound])
                guard let scores = VocalScan.scores(left: sliceL, right: sliceR, sampleRate: rate, personalURL: personal) else { continue }
                let barLength = max(1, Int((period * 4 * rate).rounded()))
                for index in updated.bars.indices {
                    let bar = updated.bars[index]
                    let start = max(0, Int((bar.start * rate).rounded()))
                    let end = start + barLength
                    if start < range.upperBound && end > range.lowerBound {
                        updated.bars[index] = bar.absorbing(
                            vocal: scores.vocal,
                            drum: scores.drum,
                            melodic: scores.melodic,
                            humming: scores.humming,
                            fiddle: scores.fiddle,
                            personal: scores.personal,
                            thresholds: thresholds
                        )
                    }
                }
            }
            var scannedScores: [Int: BeatSoundScore]? = nil
            if needSoundScores {
                let scores = PhraseSoundScan.scan(audio: songAudio, grid: baseAnalysis.grid)
                if !scores.isEmpty {
                    var withScores = baseAnalysis
                    withScores.soundScores = scores
                    AnalysisCache.save(withScores, for: songURL)
                    scannedScores = scores
                }
            }
            return (updated.retagged(thresholds), scannedScores)
        }, finish: { result in
            MainActor.assumeIsolated {
                guard let model = box.model else { return }
                guard case .success(let pair) = result else { return }
                let (updated, scannedScores) = pair
                guard model.keepsSong(id) else { return }
                if let scannedScores, let idx = model.songs.firstIndex(where: { $0.id == id }),
                   var current = model.songs[idx].analysis {
                    current.soundScores = scannedScores
                    model.songs[idx].analysis = current
                    model.analysisRevision += 1
                }
                model.portraits[id] = updated
                model.refreshIntensityRankFeatures()
                model.recordAutoLabels(for: id)
                model.refreshBriefs()
            }
        })
    }

    func suggest(from: SongItem, to: SongItem) {
        let key = pairKey(from, to)
        guard let brief = ensureBrief(from: from, to: to) else {
            assistantNote = missingBriefMessage(from: from, to: to)
            return
        }
        guard let drafted = beginModel() else { return }
        _ = drafted
        assistantBusy = true
        assistantNote = L("Spør modellen om denne overgangen…", "Asking the model about this transition…")
        let examples = styleExamples(excluding: key)
        let prompt = [brief, intensityContext(), examples].filter { !$0.isEmpty }.joined(separator: "\n")
        Task { @MainActor in
            defer { self.assistantBusy = false }
            let result = await Self.modelTransition(prompt: prompt)
            switch result {
            case .failure(let error):
                self.assistantNote = error.message
            case .success(let draft):
                self.storeTransition(draft, from: from, to: to, key: key)
            }
        }
    }

    func explain(from: SongItem, to: SongItem) {
        let key = pairKey(from, to)
        guard let brief = ensureBrief(from: from, to: to) else {
            assistantNote = missingBriefMessage(from: from, to: to)
            return
        }
        guard beginModel() != nil else { return }
        let settings = settings(from: from, to: to)
        let facts = """
        \(brief)
        Current choices: loop \(settings.loopDisabled == true ? "off (straight blend)" : "beat \(settings.loopStartBeat.map(String.init) ?? "auto") bars \(settings.loopBars.map(String.init) ?? "auto")"), 3-band exit \(settings.staggeredEQExit == true ? "on" : "auto/off"), ramp \(settings.rampBars) bars, cut beat \(settings.aCutFinishBeat.map(String.init) ?? "auto"), bass swap \(settings.bassSwapBeat.map(String.init) ?? "auto").
        \(intensityContext())
        Explain these choices in Norwegian from the numbers only.
        """
        assistantBusy = true
        Task { @MainActor in
            defer { self.assistantBusy = false }
            let result = await Self.modelExplanation(prompt: facts)
            switch result {
            case .failure(let error):
                self.assistantNote = error.message
            case .success(let text):
                self.explanations[key] = ShowNotes.sanitize(text)
            }
        }
    }

    func suggestOrder() {
        guard songs.count >= 2 else { return }
        guard beginModel() != nil else { return }
        let scores = displayedIntensity()
        var lines = ["Songs. Return a permutation of the indexes."]
        for (index, song) in songs.enumerated() {
            let bpm = song.analysis.map { String(format: "%.1f", $0.grid.bpm) } ?? "?"
            let effective = song.analysis.map { String(format: "%.1f", IntensityScore.effectiveBPM($0.grid.bpm)) } ?? "?"
            let keyName = portraits[song.id]?.keyName ?? "?"
            let energy = portraits[song.id]?.meanBands.map(String.init).joined(separator: " ") ?? ""
            let intensity = Int((scores[index] * 100).rounded())
            lines.append("\(index) \(song.url.deletingPathExtension().lastPathComponent) bpm \(bpm) eff \(effective) intensity \(intensity)% key \(keyName) bands \(energy)")
        }
        lines.append(intensityContext())
        assistantBusy = true
        let prompt = lines.joined(separator: "\n")
        Task { @MainActor in
            defer { self.assistantBusy = false }
            let result = await Self.modelOrder(prompt: prompt)
            switch result {
            case .failure(let error):
                self.assistantNote = error.message
            case .success(let draft):
                let checked = SuggestionGate.sanitizeOrder(draft.indexes, count: self.songs.count)
                if checked.accepted {
                    self.pendingOrder = checked.indexes
                    self.orderReasons = draft.reasons
                    self.assistantNote = L("Rekkefølgen er et forslag. Trykk Bruk rekkefølge for å flytte låtene.", "The order is a suggestion. Click Apply Order to move the songs.")
                } else {
                    self.pendingOrder = []
                    self.assistantNote = L("Rekkefølgen var ikke en omstokking av låtene, så den ble ikke brukt.", "The order was not a permutation of the songs, so it was ignored.")
                }
            }
        }
    }

    func applySuggestion(from: SongItem, to: SongItem) {
        let key = pairKey(from, to)
        guard let decision = suggestions[key] else { return }
        guard decision.accepted else {
            assistantNote = "Forslaget ble avvist. " + decision.adjustments.map(Self.adjustmentLine).joined(separator: " ")
            return
        }
        var merged = decision.parameters
        let previous = parameters[key]
        if merged.loopDisabled == nil {
            merged.loopDisabled = previous?.loopDisabled
        }
        merged.teaserDisabled = previous?.teaserDisabled
        merged.aLoopLowpass = previous?.aLoopLowpass
        if merged.staggeredEQExit == nil {
            merged.staggeredEQExit = previous?.staggeredEQExit
        }
        merged.loopReverseMode = merged.loopDisabled == true ? .off : (previous?.loopReverseMode ?? .off)
        merged.reverseLoopFadeToCut = previous?.reverseLoopFadeToCut ?? false
        parameters[key] = merged
        measurements[key] = nil
        renderWarnings[key] = nil
        suggestions[key] = nil
        saveSession()
        assistantNote = L("Brukte forslaget. B strekkes ikke, og rampen er ferdig når B kommer inn.", "Applied the suggestion. B is not stretched, and the ramp finishes when B enters.")
    }

    func acceptGhost(_ field: String, from: SongItem, to: SongItem) {
        let key = pairKey(from, to)
        guard let decision = suggestions[key] else { return }
        var settings = self.settings(from: from, to: to)
        switch field {
        case "loop":
            settings.loopDisabled = decision.parameters.loopDisabled
            settings.loopStartBeat = decision.parameters.loopStartBeat
            settings.loopBars = decision.parameters.loopBars
        case "ramp":
            settings.rampBars = decision.parameters.rampBars
        case "cut":
            settings.aCutFinishBeat = decision.parameters.aCutFinishBeat
        case "swap":
            settings.bassSwapBeat = decision.parameters.bassSwapBeat
        case "staggeredEQExit":
            settings.staggeredEQExit = decision.parameters.staggeredEQExit
        default:
            return
        }
        parameters[key] = settings
        measurements[key] = nil
        renderWarnings[key] = nil
        saveSession()
    }

    func rejectGhost(_ field: String, from: SongItem, to: SongItem) {
        let key = pairKey(from, to)
        guard var decision = suggestions[key] else { return }
        let settings = self.settings(from: from, to: to)
        switch field {
        case "loop":
            decision.parameters.loopDisabled = settings.loopDisabled
            decision.parameters.loopStartBeat = settings.loopStartBeat
            decision.parameters.loopBars = settings.loopBars
        case "ramp":
            decision.parameters.rampBars = settings.rampBars
        case "cut":
            decision.parameters.aCutFinishBeat = settings.aCutFinishBeat
        case "swap":
            decision.parameters.bassSwapBeat = settings.bassSwapBeat
        case "staggeredEQExit":
            decision.parameters.staggeredEQExit = settings.staggeredEQExit
        default:
            return
        }
        suggestions[key] = decision
    }

    /// Clears every saved override for this one transition so the automatic defaults apply again.
    func resetTransition(from: SongItem, to: SongItem) {
        recordUndo(from: from, to: to)
        abAutoCompare = false
        let key = pairKey(from, to)
        let hadOverrides = parameters[key] != nil
        parameters[key] = nil
        measurements[key] = nil
        renderWarnings[key] = nil
        suggestions[key] = nil
        if auditionKey.contains("|" + from.url.path + "|" + to.url.path + "|") {
            auditionClip = nil
            auditionKey = ""
        }
        if previewKey == key {
            previewClip = nil
            previewWave = nil
            previewKey = ""
        }
        objectWillChange.send()
        saveSession()
        refreshBrief(from: from, to: to)
        assistantNote = ""
        status = hadOverrides
            ? L("Overgangen er nullstilt til automatiske innstillinger. Sløyfe, rampe, kutt og bassbytte velges automatisk igjen.", "Transition reset to automatic settings. Loop, ramp, cut, and bass swap are chosen automatically again.")
            : "Overgangen bruker allerede automatiske innstillinger."
    }

    /// Number of transitions in the current queue (adjacent song pairs).
    var queueTransitionCount: Int { max(0, songs.count - 1) }

    /// Re-auto-mixes the whole queue: clears every per-transition override, measurement, warning,
    /// suggestion, explanation, report and approval, keeps song order, analysis and stems, and
    /// rebuilds all briefs so every pair uses the automatic defaults (same as a freshly loaded queue).
    /// Each pair gets an undo snapshot, so Undo on a transition restores its previous manual settings.
    func reAutoMixQueue() {
        guard songs.count >= 2 else { return }
        haltPlayback()
        abAutoCompare = false
        var cleared = 0
        for index in 0..<(songs.count - 1) {
            let from = songs[index]
            let to = songs[index + 1]
            let key = pairKey(from, to)
            if parameters[key] != nil { cleared += 1 }
            recordUndo(from: from, to: to)
            parameters[key] = nil
            measurements[key] = nil
            renderWarnings[key] = nil
            suggestions[key] = nil
            explanations[key] = nil
            reports[key] = nil
            reportSummaries[key] = nil
            approvedTransitions[key] = nil
        }
        TeaserStateCache.shared.clear()
        auditionClip = nil
        auditionKey = ""
        previewClip = nil
        previewWave = nil
        previewKey = ""
        objectWillChange.send()
        saveSession()
        refreshBriefs()
        assistantNote = ""
        let total = songs.count - 1
        status = L("Hele køen er automiksa på nytt: \(total) overganger (\(cleared) hadde manuelle innstillinger). Rekkefølge, analyse og stems er beholdt.",
                   "Re-auto-mixed the whole queue: \(total) transitions (\(cleared) had manual overrides). Track order, analysis, and stems are kept.")
    }

    /// Sets manual loopStartBeat on the outgoing song from the current playhead/marker position.
    /// Works even when the transition is refused (no automatic clean rhythm loop found).
    func setLoopStartFromPlayhead(from: SongItem, to: SongItem) {
        recordUndo(from: from, to: to)
        abAutoCompare = false
        guard let analysis = from.analysis else {
            status = L("Vent til analysen av låten som går ut er ferdig.", "Wait for the outgoing song analysis to finish.")
            return
        }
        let durationA = Double(from.audio.frameCount) / max(1, from.audio.sampleRate)
        let fileTime: Double
        if soloSongID == to.id {
            status = L("Markøren står på neste låt (B). Flytt markøren til låten som går ut (A) først.", "Playhead is on the next song (B). Move the playhead to the outgoing song (A) first.")
            return
        } else if soloSongID == from.id {
            fileTime = min(max(0, playhead), durationA)
        } else if let tl = timeline(from: from, to: to) {
            if playhead >= tl.bEntry {
                status = L("Markøren står på neste låt (B). Flytt markøren til låten som går ut (A) først.", "Playhead is on the next song (B). Move the playhead to the outgoing song (A) first.")
                return
            }
            if playhead < tl.loopStart {
                fileTime = max(0, playhead)
            } else {
                let length = max(0.05, tl.loopLength)
                var phase = (playhead - tl.loopStart).truncatingRemainder(dividingBy: length)
                if phase < 0 { phase += length }
                fileTime = tl.loopStart + phase
            }
        } else {
            if playhead > durationA + 0.05 {
                status = L("Markøren ligger etter slutten av låten som går ut (A). Flytt markøren inn i A først.", "Playhead is past the end of outgoing song (A). Move the playhead into A first.")
                return
            }
            fileTime = min(max(0, playhead), durationA)
        }
        let grid = analysis.grid
        let maxBeat = max(grid.indices.max() ?? 0, max(0, grid.indices.count - 1))
        let rawBeat = Int(((fileTime - grid.c0) / max(grid.period, 0.001)).rounded())
        let beat = min(max(0, rawBeat), maxBeat)
        let key = pairKey(from, to)
        var updated = settings(from: from, to: to)
        updated.loopStartBeat = beat
        parameters[key] = updated
        measurements[key] = nil
        saveSession()
        refreshBrief(from: from, to: to)
        let beatTime = grid.time(beat)
        let whole = max(0, Int(beatTime.rounded()))
        let clock = String(format: "%d:%02d", whole / 60, whole % 60)
        status = L("Sløyfestart satt fra markøren til slag \(beat) (\(clock)).", "Loop start set from playhead to beat \(beat) (\(clock)).")
    }

    func nudge(field: String, beat: Int, rampBars: Int?, from: SongItem, to: SongItem) {
        recordUndo(from: from, to: to)
        abAutoCompare = false
        guard let a = from.analysis, let b = to.analysis else { return }
        let current = settings(from: from, to: to)
        let planned = plan(from: from, to: to)
        let request = MixRequest(
            loopStartBeat: field == "loop" ? beat : (current.loopStartBeat ?? planned?.loop?.startBeat ?? 0),
            loopBars: current.loopBars ?? planned?.loop?.bars ?? 4,
            rampBars: rampBars ?? current.rampBars,
            cutFinishBeat: field == "cut" ? beat : (current.aCutFinishBeat ?? planned?.cutEndBeat ?? 4),
            bassSwapBeat: field == "swap" ? beat : (current.bassSwapBeat ?? planned?.swapBeat ?? 8)
        )
        let vocal = vocalByBeat(for: from)
        let decision = SuggestionGate.decide(
            request: request,
            current: current,
            outgoingBeats: a.classified(current.thresholds),
            incomingBeats: b.classified(current.thresholds),
            outgoingGrid: a.grid,
            incomingGrid: b.grid,
            outgoingFrames: from.audio.frameCount,
            incomingFrames: to.audio.frameCount,
            vocalByBeat: vocal
        )
        guard decision.accepted else {
            assistantNote = decision.adjustments.map(Self.adjustmentLine).joined(separator: " ")
            return
        }
        parameters[pairKey(from, to)] = decision.parameters
        measurements[pairKey(from, to)] = nil
        saveSession()
        if decision.adjustments.isEmpty {
            assistantNote = "Verdien er innenfor reglene."
        } else {
            assistantNote = decision.adjustments.map(Self.adjustmentLine).joined(separator: " ")
        }
    }

    func applyOrder() {
        guard pendingOrder.count == songs.count, Set(pendingOrder) == Set(songs.indices) else { return }
        songs = pendingOrder.map { songs[$0] }
        pendingOrder = []
        orderReasons = []
        intensityDraft = nil
        saveSession()
        refreshBriefs()
        assistantNote = L("Rekkefølgen er oppdatert.", "Order updated.")
        haltPlayback()
    }

    static var rateWarning: String { L("Låtene har ulik samplerate, så avspillingen bruker bare låten som går ut.", "The songs have different sample rates, so playback uses only the outgoing song.") }

    func contentBounds(from: SongItem, to: SongItem?) -> (start: Double, end: Double) {
        if let to, let timeline = timeline(from: from, to: to) {
            let start = max(0, timeline.windowStart)
            let end = max(start + 1, timeline.windowEnd)
            return (start, end)
        }
        let aDur = Double(from.audio.frameCount) / max(1, from.audio.sampleRate)
        if let to {
            let bDur = Double(to.audio.frameCount) / max(1, to.audio.sampleRate)
            return (0, max(aDur, bDur, 1))
        }
        return (0, max(aDur, 1))
    }

    func selectRelative(_ delta: Int) {
        guard let id = selection, let index = songs.firstIndex(where: { $0.id == id }) else { return }
        let target = index + delta
        guard songs.indices.contains(target) else { return }
        selection = songs[target].id
    }

    func togglePlayback() {
        guard let id = selection, let song = song(id) else {
            if playing && !playbackPaused { pauseAudition() }
            return
        }
        togglePlayback(from: song, to: next(after: song))
    }

    func togglePlayback(from: SongItem, to: SongItem?) {
        if playing && !playbackPaused {
            pauseAudition()
        } else if playbackPaused {
            resumeAudition(from: from, to: to)
        } else if let soloID = soloSongID, let soloSong = song(soloID) {
            playSongFile(song: soloSong, at: playhead)
        } else {
            playShown(from: from, to: to, at: playhead)
        }
    }

    func playPreview(at time: Double) {
        soloSongID = nil
        guard let clip = previewClip else {
            if let id = selection, let song = song(id) {
                playShown(from: song, to: next(after: song), at: time)
            } else {
                playbackError = Norwegian.surface("There is no audio to play.")
                status = playbackError
                playing = false
            }
            return
        }
        playToken += 1
        preparingToken = 0
        clearPreparingStatus()
        playClip(clip, at: time)
    }

    func playSongFile(song: SongItem, at time: Double) {
        let duration = Double(song.audio.frameCount) / max(1, song.audio.sampleRate)
        var when = time
        if when < 0 || when >= duration - 0.02 { when = 0 }
        soloSongID = song.id
        playhead = when
        playToken += 1
        preparingToken = 0
        clearPreparingStatus()
        let clip = PreviewClip(
            left: song.audio.left,
            right: song.audio.right,
            sampleRate: song.audio.sampleRate,
            startSeconds: 0
        )
        playClip(clip, at: when)
        replacePreparing(with: L("Spiller.", "Playing."))
    }

    func seekSongFile(song: SongItem, time: Double) {
        let duration = Double(song.audio.frameCount) / max(1, song.audio.sampleRate)
        let when = min(max(0, time), max(0, duration))
        soloSongID = song.id
        playhead = when
        if playbackPaused {
            bufferToken += 1
            resumeByReplay = true
            player.stop()
            playing = true
            playbackPaused = true
            return
        }
        if playing {
            playSongFile(song: song, at: when)
        }
    }

    func previewScrub(soloSong: UUID?, time: Double) {
        soloSongID = soloSong
        playhead = time
    }

    func playShown(from: SongItem, to: SongItem?, at time: Double) {
        FullSetPlayerWindowController.shared.stopIfPlaying()
        soloSongID = nil
        let bounds = contentBounds(from: from, to: to)
        var when = time
        if when < bounds.start || when >= bounds.end - 0.02 { when = bounds.start }
        playhead = when
        playToken += 1
        let token = playToken
        playing = true
        playbackPaused = false
        resumeByReplay = false
        playbackError = ""
        if let to,
           abs(to.audio.sampleRate - from.audio.sampleRate) <= 1,
           let aAnalysis = from.analysis,
           let bAnalysis = to.analysis,
           let planned = plan(from: from, to: to),
           !planned.refused,
           let loop = planned.loop {
            let settings = settings(from: from, to: to)
            let aGrid = aAnalysis.grid
            let bGrid = bAnalysis.grid
            let barSeconds = max(4 * aGrid.period, 0.001)
            let earliest = min(bounds.start, when)
            let neededBefore = max(0, aGrid.time(loop.startBeat) - earliest)
            let barsBefore = max(16, Int(ceil(neededBefore / barSeconds)) + 1)
            let barsAfter = 16
            let playSettings = monitorParameters(base: settings, forSave: false)
            let key = renderedAuditionCacheKey(
                from: from,
                to: to,
                plan: planned,
                settings: playSettings,
                barsBefore: barsBefore,
                barsAfter: barsAfter
            )
            if auditionKey == key, let cached = auditionClip, covers(cached, time: when) {
                PlaybackQueue.cancelLatest()
                preparingToken = 0
                playClip(cached, at: when)
                replacePreparing(with: L("Spiller.", "Playing."))
                return
            }
            player.stop()
            activeClip = nil
            preparingToken = token
            status = L("Klargjør avspilling…", "Preparing playback…")
            let aAudio = from.audio
            let bAudio = to.audio
            let aURL = from.url
            let bURL = to.url
            let rate = aAudio.sampleRate
            let box = ModelBox(self)
            PlaybackQueue.runLatest { isCancelled in
                if isCancelled() { throw CancellationError() }
                let aStems = playSettings.aTransitionStems?.anyMuted == true ? StemSeparator.loadCached(for: aURL) : nil
                let bStems = playSettings.bTransitionStems?.anyMuted == true ? StemSeparator.loadCached(for: bURL) : nil
                if isCancelled() { throw CancellationError() }
                let excerpt = try MixRenderer.renderExcerpt(
                    a: aAudio,
                    b: bAudio,
                    aGrid: aGrid,
                    bGrid: bGrid,
                    plan: planned,
                    parameters: playSettings,
                    barsBefore: barsBefore,
                    barsAfter: barsAfter,
                    stretcher: RubberBandTimeStretcher(isCancelled: isCancelled),
                    aAnalysis: aAnalysis,
                    bAnalysis: bAnalysis,
                    aStems: aStems,
                    bStems: bStems,
                    isCancelled: isCancelled
                )
                guard !excerpt.left.isEmpty else { throw PlanError("There is no audio to play.") }
                let loopSample = Int((aGrid.time(loop.startBeat) * rate).rounded())
                let lead = Int((Double(max(0, barsBefore) * 4) * aGrid.period * rate).rounded())
                let aStart = max(0, loopSample - lead)
                return PreviewClip(
                    left: excerpt.left,
                    right: excerpt.right,
                    sampleRate: rate,
                    startSeconds: Double(aStart) / rate
                )
            } finish: { result in
                MainActor.assumeIsolated {
                    box.model?.applyRenderedAudition(
                        token: token,
                        key: key,
                        when: when,
                        mismatched: false,
                        result: result
                    )
                }
            }
            return
        }
        let prepared = auditionSpec(from: from, to: to, bounds: bounds)
        let key = auditionCacheKey(from: from, to: to, spec: prepared.spec)
        if auditionKey == key, let cached = auditionClip {
            PlaybackQueue.cancelLatest()
            preparingToken = 0
            playClip(cached, at: when)
            if prepared.mismatched { playbackError = Self.rateWarning }
            replacePreparing(with: prepared.mismatched ? Self.rateWarning : L("Spiller.", "Playing."))
            return
        }
        if prepared.spec.playsSourceDirectly {
            PlaybackQueue.cancelLatest()
            preparingToken = 0
            let clip = PreviewClip(
                left: from.audio.left,
                right: from.audio.right,
                sampleRate: from.audio.sampleRate,
                startSeconds: 0
            )
            playClip(clip, at: when)
            if prepared.mismatched { playbackError = Self.rateWarning }
            replacePreparing(with: prepared.mismatched ? Self.rateWarning : L("Spiller.", "Playing."))
            return
        }
        player.stop()
        activeClip = nil
        preparingToken = token
        status = L("Klargjør avspilling…", "Preparing playback…")
        let aLeft = from.audio.left
        let aRight = from.audio.right
        let bLeft = prepared.spec.bEntry == nil ? [Int16]() : (to?.audio.left ?? [])
        let bRight = prepared.spec.bEntry == nil ? [Int16]() : (to?.audio.right ?? [])
        let spec = prepared.spec
        let mismatched = prepared.mismatched
        let box = ModelBox(self)
        PlaybackQueue.runLatest { isCancelled in
            if isCancelled() { throw CancellationError() }
            let buffer = AuditionBuilder.render(aLeft: aLeft, aRight: aRight, bLeft: bLeft, bRight: bRight, spec: spec)
            guard !buffer.left.isEmpty else { throw PlanError("There is no audio to play.") }
            return PreviewClip(
                left: buffer.left,
                right: buffer.right,
                sampleRate: spec.sampleRate,
                startSeconds: buffer.startSeconds
            )
        } finish: { result in
            MainActor.assumeIsolated {
                box.model?.applyRenderedAudition(
                    token: token,
                    key: key,
                    when: when,
                    mismatched: mismatched,
                    result: result
                )
            }
        }
    }

    func applyRenderedAudition(
        token: Int,
        key: String,
        when: Double,
        mismatched: Bool,
        result: Result<PreviewClip, UIError>
    ) {
        guard token == playToken else {
            if preparingToken == token {
                clearPreparingStatus()
            }
            return
        }
        switch result {
        case .success(let clip):
            auditionClip = clip
            auditionKey = key
            playClip(clip, at: when)
            if mismatched { playbackError = Self.rateWarning }
            replacePreparing(with: mismatched ? Self.rateWarning : L("Spiller.", "Playing."))
        case .failure(let error):
            playing = false
            playbackPaused = false
            playbackError = error.message
            preparingToken = 0
            status = error.message
        }
    }

    func pauseAudition() {
        PlaybackQueue.cancelLatest()
        playToken += 1
        bufferToken += 1
        preparingToken = 0
        clearPreparingStatus()
        if let clip = activeClip, let frame = player.currentFrame() {
            playhead = clip.startSeconds + Double(frame) / max(clip.sampleRate, 1)
        }
        if player.isScheduled {
            player.pause()
            resumeByReplay = false
        } else {
            player.stop()
            resumeByReplay = true
        }
        playbackPaused = true
        playing = true
    }

    func resumeAudition(from: SongItem, to: SongItem?) {
        FullSetPlayerWindowController.shared.stopIfPlaying()
        if player.isHolding && !resumeByReplay {
            do {
                try player.resume()
                playbackPaused = false
                playing = true
                playbackError = ""
            } catch {
                playing = false
                playbackPaused = false
                playbackError = Self.describe(error)
                status = playbackError
            }
            return
        }
        let time = playhead
        playbackPaused = false
        resumeByReplay = false
        if let soloID = soloSongID, let soloSong = song(soloID) {
            playSongFile(song: soloSong, at: time)
        } else {
            playShown(from: from, to: to, at: time)
        }
    }

    func seekShown(from: SongItem, to: SongItem?, time: Double) {
        soloSongID = nil
        let bounds = contentBounds(from: from, to: to)
        let when = min(max(bounds.start, time), bounds.end)
        playhead = when
        if playbackPaused {
            bufferToken += 1
            resumeByReplay = true
            player.stop()
            playing = true
            playbackPaused = true
            return
        }
        if playing {
            playShown(from: from, to: to, at: when)
        }
    }

    func skipShown(from: SongItem, to: SongItem?, by seconds: Double) {
        if let soloID = soloSongID, let soloSong = song(soloID) {
            seekSongFile(song: soloSong, time: playhead + seconds)
            return
        }
        seekShown(from: from, to: to, time: playhead + seconds)
    }

    func jumpShown(from: SongItem, to: SongItem?, toEnd: Bool) {
        if let soloID = soloSongID, let soloSong = song(soloID) {
            let duration = Double(soloSong.audio.frameCount) / max(1, soloSong.audio.sampleRate)
            let time = toEnd ? max(0, duration - 0.05) : 0
            seekSongFile(song: soloSong, time: time)
            return
        }
        let bounds = contentBounds(from: from, to: to)
        let time = toEnd ? max(bounds.start, bounds.end - 0.05) : bounds.start
        seekShown(from: from, to: to, time: time)
    }

    func stopShown(from: SongItem?, to: SongItem?) {
        soloSongID = nil
        haltPlayback()
        if let from {
            playhead = contentBounds(from: from, to: to).start
        }
    }

    func haltPlayback() {
        PlaybackQueue.cancelLatest()
        playToken += 1
        bufferToken += 1
        preparingToken = 0
        clearPreparingStatus()
        player.stop()
        playing = false
        playbackPaused = false
        resumeByReplay = false
    }

    func tickPlayhead() {
        guard playing, !playbackPaused, !scrubbing, let clip = activeClip else { return }
        guard let frame = player.currentFrame() else { return }
        let count = min(clip.left.count, clip.right.count)
        guard count > 0, clip.sampleRate > 0 else { return }
        if frame >= count - 8 {
            if loopPlayback && count > 32 {
                let warning = playbackError
                playClip(clip, at: clip.startSeconds)
                if !warning.isEmpty { playbackError = warning }
            } else {
                player.stop()
                playing = false
                playbackPaused = false
                playhead = clip.startSeconds
            }
            return
        }
        playhead = clip.startSeconds + Double(frame) / clip.sampleRate
    }

    func prioritizeAnalysis() {
        var ids: [UUID] = []
        if let id = selection, let song = song(id) {
            ids.append(song.id)
            if let partner = next(after: song) {
                ids.append(partner.id)
            }
        }
        AnalysisScheduler.shared.focus(ids)
    }

    func clearPreparingStatus() {
        replacePreparing(with: "")
    }

    private func replacePreparing(with text: String) {
        preparingToken = 0
        if status == "Klargjør avspilling…" || status == "Preparing playback…" {
            status = text
        }
    }

    private func playClip(_ clip: PreviewClip, at time: Double) {
        FullSetPlayerWindowController.shared.stopIfPlaying()
        let count = min(clip.left.count, clip.right.count)
        guard count > 0, clip.sampleRate > 0 else {
            playing = false
            playbackPaused = false
            playbackError = Norwegian.surface("There is no audio to play.")
            status = playbackError
            return
        }
        let frame = Int(((time - clip.startSeconds) * clip.sampleRate).rounded())
        let clamped = min(max(0, frame), count - 1)
        bufferToken += 1
        let token = bufferToken
        player.stopNodeOnly()
        activeClip = clip
        playing = true
        playbackPaused = false
        resumeByReplay = false
        playbackError = ""
        playhead = clip.startSeconds + Double(clamped) / clip.sampleRate
        let left = clip.left
        let right = clip.right
        let sampleRate = clip.sampleRate
        let box = ModelBox(self)
        PlaybackQueue.run {
            try PreviewPlayer.prepareBuffer(
                left: left,
                right: right,
                sampleRate: sampleRate,
                fromFrame: clamped
            )
        } finish: { result in
            MainActor.assumeIsolated {
                guard let model = box.model,
                      model.bufferToken == token,
                      model.playing,
                      !model.playbackPaused else { return }
                switch result {
                case .success(let prepared):
                    do {
                        try model.player.playPrepared(prepared)
                    } catch {
                        model.playing = false
                        model.playbackPaused = false
                        model.playbackError = Self.describe(error)
                        model.status = model.playbackError
                    }
                case .failure(let error):
                    model.playing = false
                    model.playbackPaused = false
                    model.playbackError = error.message
                    model.status = error.message
                }
            }
        }
    }

    private func covers(_ clip: PreviewClip, time: Double) -> Bool {
        let count = min(clip.left.count, clip.right.count)
        guard count > 0, clip.sampleRate > 0 else { return false }
        let end = clip.startSeconds + Double(count) / clip.sampleRate
        return time >= clip.startSeconds - 0.03 && time < end - 0.03
    }

    private func auditionSpec(
        from: SongItem,
        to: SongItem?,
        bounds: (start: Double, end: Double)
    ) -> (spec: AuditionSpec, mismatched: Bool) {
        var mismatched = false
        var loopStart: Double?
        var loopLength: Double?
        var bEntry: Double?
        var bFile: Double?
        if let to, let timeline = timeline(from: from, to: to) {
            if !timeline.loopDisabled {
                loopStart = timeline.loopStart
                loopLength = timeline.loopLength
            }
            if abs(to.audio.sampleRate - from.audio.sampleRate) > 1 {
                mismatched = true
            } else {
                bEntry = timeline.bEntry
                let entry = plan(from: from, to: to)?.entryBeat ?? 0
                bFile = to.analysis?.grid.time(entry) ?? 0
            }
        } else if let to, abs(to.audio.sampleRate - from.audio.sampleRate) > 1 {
            mismatched = true
        }
        let spec = AuditionSpec(
            sampleRate: from.audio.sampleRate,
            start: bounds.start,
            end: bounds.end,
            loopStart: loopStart,
            loopLength: loopLength,
            bEntry: bEntry,
            bFileAtEntry: bFile
        )
        return (spec, mismatched)
    }

    func renderedAuditionCacheKey(
        from: SongItem,
        to: SongItem,
        plan: TransitionPlan,
        settings: TransitionParameters,
        barsBefore: Int,
        barsAfter: Int
    ) -> String {
        let loopStart = plan.loop?.startBeat ?? -1
        let loopLen = plan.loop?.lengthBeats ?? -1
        let loopLenOverride = settings.loopLengthBeats ?? -1
        let loopStartTrim = settings.loopStartTrimMs ?? 0
        let loopEndTrim = settings.loopEndTrimMs ?? 0
        return "mix|\(from.url.path)|\(to.url.path)|\(from.audio.frameCount)|\(to.audio.frameCount)|\(from.audio.sampleRate)|\(plan.effectiveLoopDisabled(for: settings))|\(loopStart)|\(loopLen)|\(loopLenOverride)|\(loopStartTrim)|\(loopEndTrim)|\(plan.rampBeats)|\(plan.entryBeat)|\(plan.cutStartBeat)|\(plan.cutEndBeat)|\(plan.swapBeat)|\(plan.melodicClashCut)|\(plan.phraseCutoffBeat ?? -1)|\(plan.vocalGuard != nil)|\(settings.tonalityDB)|\(settings.melodicMarginDB)|\(settings.highMarginDB)|\(settings.lowHz)|\(settings.highHz)|\(settings.aFaderDB)|\(settings.bGainDB)|\(settings.ceilingDBTP)|\(settings.echoCutOffsetBeats)|\(settings.teaserDisabled == true)|\(settings.aLoopLowpass == true)|\(plan.effectiveStaggeredEQExit(for: settings))|\(settings.loopReverseMode.rawValue)|\(settings.reverseLoopFadeToCut)|\(settings.aTransitionStems ?? .allOn)|\(settings.bTransitionStems ?? .allOn)|\(settings.aStemFades ?? .defaultFast)|\(settings.bStemFades ?? .defaultFast)|\(barsBefore)|\(barsAfter)"
    }

    private func auditionCacheKey(from: SongItem, to: SongItem?, spec: AuditionSpec) -> String {
        let partner = to?.url.path ?? ""
        let bCount = to?.audio.left.count ?? 0
        let loopStart = spec.loopStart ?? -1
        let loopLength = spec.loopLength ?? -1
        let entry = spec.bEntry ?? -1
        let file = spec.bFileAtEntry ?? -1
        return "\(from.url.path)|\(partner)|\(from.audio.left.count)|\(bCount)|\(spec.sampleRate)|\(spec.start)|\(spec.end)|\(loopStart)|\(loopLength)|\(entry)|\(file)"
    }

    func refreshReport(from: SongItem, to: SongItem, measurements: MixMeasurements) {
        let key = pairKey(from, to)
        let aLeft = from.audio.left
        let aRight = from.audio.right
        let bLeft = to.audio.left
        let bRight = to.audio.right
        let rate = from.audio.sampleRate
        Task { @MainActor in
            let levels = await Self.performOffMain { @Sendable () -> (Double, Double) in
                (
                    Loudness.integrated(left: aLeft, right: aRight, sampleRate: rate),
                    Loudness.integrated(left: bLeft, right: bRight, sampleRate: rate)
                )
            }
            let lufs: (Double, Double)
            switch levels {
            case .success(let pair): lufs = pair
            case .failure: lufs = (-70, -70)
            }
            guard let aAnalysis = from.analysis, let bAnalysis = to.analysis else { return }
            let settings = self.settings(from: from, to: to)
            let planned = self.plan(from: from, to: to)
            let timeline = self.timeline(from: from, to: to)
            let portraitA = self.portraits[from.id]
            let portraitB = self.portraits[to.id]
            let first = bAnalysis.classified(settings.thresholds).filter(\.tonal).map(\.index).min()
            let report = QualityAudit.assess(
                outgoing: self.overlapOutgoing(portraitA?.bars ?? [], timeline: timeline),
                incoming: self.overlapIncoming(portraitB?.bars ?? [], timeline: timeline, grid: bAnalysis.grid, entry: planned?.entryBeat ?? 0),
                outgoingKey: portraitA?.keyName ?? "?",
                incomingKey: portraitB?.keyName ?? "?",
                plan: planned,
                outgoingGrid: aAnalysis.grid,
                incomingGrid: bAnalysis.grid,
                integratedOutgoing: lufs.0,
                integratedIncoming: lufs.1,
                truePeakDBTP: measurements.truePeakDBTP,
                samplePeakDBFS: measurements.samplePeakDBFS,
                exactUntil: measurements.aExactSeconds,
                exactFrom: measurements.bExactFromSeconds,
                firstTonalBeat: first
            )
            self.reports[key] = report
            self.summarize(report, key: key)
        }
    }

    func makeShowNotes() {
        let names = songs.map { $0.url.deletingPathExtension().lastPathComponent }
        let analyses = songs.compactMap(\.analysis)
        guard analyses.count == songs.count, songs.count >= 2 else { return }
        let frames = songs.map(\.audio.frameCount)
        let settings = (0..<(songs.count - 1)).map { self.settings(from: songs[$0], to: songs[$0 + 1]) }
        let times = (try? MixClock.dominantSeconds(frameCounts: frames, analyses: analyses, parameters: settings))
            ?? Array(repeating: 0, count: songs.count)
        youtubeText = ShowNotes.fallback(names: names, times: times, language: youtubeLanguage)
        polishShowNotes(names: names, times: times)
    }

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        _ = NSPasteboard.general.setString(text, forType: .string)
        status = L("Kopiert.", "Copied.")
    }

    func saveText(_ text: String, name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = name
        panel.prompt = L("Lagre", "Save")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            status = L("Lagret \(url.lastPathComponent).", "Saved \(url.lastPathComponent).")
        } catch {
            status = Self.describe(error)
        }
    }

    func ghostTimeline(from: SongItem, to: SongItem) -> TransitionTimeline? {
        let key = pairKey(from, to)
        guard let decision = suggestions[key], decision.accepted,
              let a = from.analysis, let b = to.analysis else { return nil }
        let settings = decision.parameters
        let planned = TransitionPlanner.plan(
            outgoing: a.classified(settings.thresholds),
            incoming: b.classified(settings.thresholds),
            outgoingGrid: a.grid,
            incomingGrid: b.grid,
            parameters: settings,
            outgoingBars: portraits[from.id]?.bars ?? [],
            outgoingMeasurements: a.measurements,
            incomingMeasurements: b.measurements,
            outgoingSoundScores: a.soundScores,
            incomingSoundScores: b.soundScores,
            outgoingFrames: from.audio.frameCount
        )
        return TransitionPlanner.timeline(
            plan: planned,
            outgoingGrid: a.grid,
            incomingGrid: b.grid,
            outgoingFrames: from.audio.frameCount,
            incomingFrames: to.audio.frameCount,
            parameters: settings
        )
    }

    nonisolated static func adjustmentLine(_ item: MixAdjustment) -> String {
        switch item.reason {
        case "not-2-or-4":
            return L("Sløyfelengden \(item.requested) ble \(item.used) takter. Assistenten bruker 2 eller 4.", "Loop length \(item.requested) became \(item.used) bars. The assistant uses 2 or 4.")
        case "not-clean":
            return L("Slag \(item.requested) var ikke en gyldig rytmesløyfe. Bruker slag \(item.used).", "Beat \(item.requested) was not a valid rhythm loop. Using beat \(item.used).")
        case "after-melody":
            return L("Kuttet ble flyttet til slag \(item.used), før B sin melodi.", "Cut moved to beat \(item.used), before B's melody.")
        case "melody-at-entry":
            return L("B har melodi fra innslaget. Kuttet ble lagt på slag \(item.used) for en myk overlapp (1–4 takter).", "B is melodic from entry. Cut placed on beat \(item.used) for a smooth 1–4 bar overlap.")
        case "not-downbeat":
            return L("Bassbyttet ble lagt på nedslaget \(item.used).", "Bass swap placed on downbeat \(item.used).")
        case "before-cut":
            return L("Bassbyttet ble flyttet til slag \(item.used), etter kuttet.", "Bass swap moved to beat \(item.used), after the cut.")
        case "none":
            return L("Fant ingen rytmesløyfe i låten. Forslaget ble ikke brukt.", "No rhythm loop found in the song. Suggestion was not applied.")
        case "range":
            return L("Rampen ble begrenset til \(item.used) takter.", "Ramp limited to \(item.used) bars.")
        case "rate":
            return L("Låtene har ulik samplingsrate. Forslaget ble avvist.", "The songs have different sample rates. Suggestion was rejected.")
        case "crossover":
            return "Delefilteret settes til \(item.used) Hz."
        case "not-permutation":
            return L("Rekkefølgen var ikke en omstokking og ble beholdt.", "The order was not a permutation and was kept unchanged.")
        default:
            return item.reason
        }
    }

    private func beginModel() -> Bool? {
        let text = Self.availabilityText()
        if !text.isEmpty {
            assistantNote = text
            return nil
        }
        return true
    }

    static func availabilityText() -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            return OnDeviceMixAssistant.availabilityText()
        }
        #endif
        return L("Assistenten krever macOS 26 med Apple Intelligence. Miksen virker som før.", "Assistant requires macOS 26 with Apple Intelligence. Mixing still works normally.")
    }

    private func storeTransition(_ draft: TransitionDraftBox, from: SongItem, to: SongItem, key: String) {
        guard let a = from.analysis, let b = to.analysis else { return }
        let current = settings(from: from, to: to)
        let decision = SuggestionGate.decide(
            request: MixRequest(
                loopStartBeat: draft.loopStartBeat,
                loopBars: draft.loopBars,
                rampBars: draft.rampBars,
                cutFinishBeat: draft.cutFinishBeat,
                bassSwapBeat: draft.bassSwapBeat,
                loopDisabled: draft.loopDisabled,
                staggeredEQExit: draft.staggeredEQExit
            ),
            current: current,
            outgoingBeats: a.classified(current.thresholds),
            incomingBeats: b.classified(current.thresholds),
            outgoingGrid: a.grid,
            incomingGrid: b.grid,
            outgoingFrames: from.audio.frameCount,
            incomingFrames: to.audio.frameCount,
            vocalByBeat: vocalByBeat(for: from)
        )
        suggestions[key] = decision
        explanations[key] = ShowNotes.sanitize(draft.explanation)
        if decision.adjustments.isEmpty {
            assistantNote = L("Forslaget følger reglene. Det er ikke tatt i bruk før du trykker Bruk forslag.", "The suggestion follows the rules. It is not applied until you click Apply Suggestion.")
        } else {
            assistantNote = decision.adjustments.map(Self.adjustmentLine).joined(separator: " ")
        }
    }

    /// Compact style examples ("fasit") extracted from the user's saved transitions so the
    /// on-device model learns preferred patterns (Loop Off, 3-Band Exit, non-zero B entry, stem mutes)
    /// while staying well inside Apple's 4096-token context window.
    func styleExamples(excluding currentKey: String, maxCount: Int = 5) -> String {
        var rows: [(score: Int, line: String)] = []
        for (key, p) in parameters where key != currentKey {
            let loopOff = p.loopDisabled == true
            let eq3 = p.staggeredEQExit == true
            let skipIntro = p.bEntryBeat > 0
            let stemsA = p.aTransitionStems?.anyMuted == true
            let stemsB = p.bTransitionStems?.anyMuted == true
            let score = (loopOff ? 3 : 0) + (eq3 ? 2 : 0) + (skipIntro ? 2 : 0) + ((stemsA || stemsB) ? 1 : 0)
            guard score > 0 else { continue }
            var parts: [String] = []
            parts.append(loopOff ? "loopOff" : "loop\(p.loopBars ?? 2)b")
            if eq3 { parts.append("3bandEQ") }
            if skipIntro { parts.append("bEntry=\(p.bEntryBeat)") }
            parts.append("ramp=\(p.rampBars)")
            if let swap = p.bassSwapBeat { parts.append("swap=\(swap)") }
            if let cut = p.aCutFinishBeat { parts.append("cut=\(cut)") }
            if stemsA { parts.append("muteAStems") }
            if stemsB { parts.append("muteBStems") }
            rows.append((score, "- " + parts.joined(separator: " ")))
        }
        guard !rows.isEmpty else { return "" }
        let picked = rows.sorted { $0.score > $1.score }.prefix(maxCount).map(\.line)
        return "User style examples:\n" + picked.joined(separator: "\n")
    }

    private func vocalByBeat(for song: SongItem) -> [Int: Double] {
        guard let portrait = portraits[song.id] else { return [:] }
        var map: [Int: Double] = [:]
        for bar in portrait.bars {
            for beat in bar.startBeat..<(bar.startBeat + 4) {
                map[beat] = bar.vocal
            }
        }
        return map
    }

    private func vocalRanges(audio: SongAudio, analysis: SongAnalysis, portrait: SongPortrait) -> [Range<Int>] {
        let beats = analysis.classified(.v7)
        var vocals: [Int: Double] = [:]
        for bar in portrait.bars {
            for beat in bar.startBeat..<(bar.startBeat + 4) { vocals[beat] = bar.vocal }
        }
        let offers = SuggestionGate.offers(beats: beats, grid: analysis.grid, vocalByBeat: vocals)
        var ranges: [Range<Int>] = []
        for offer in offers.prefix(4) {
            if let range = samples(from: analysis.grid.time(offer.startBeat), to: analysis.grid.time(offer.startBeat + offer.bars * 4), audio: audio) {
                ranges.append(range)
            }
        }
        if let first = portrait.bars.prefix(16).first, let last = portrait.bars.prefix(16).last,
           let range = samples(from: first.start, to: last.start + analysis.grid.period * 4, audio: audio) {
            ranges.append(range)
        }
        if let first = portrait.bars.suffix(16).first, let last = portrait.bars.last,
           let range = samples(from: first.start, to: last.start + analysis.grid.period * 4, audio: audio) {
            ranges.append(range)
        }
        return ranges
    }

    private func samples(from start: Double, to end: Double, audio: SongAudio) -> Range<Int>? {
        let s0 = max(0, Int((start * audio.sampleRate).rounded()))
        var s1 = min(audio.frameCount, Int((end * audio.sampleRate).rounded()))
        let cap = s0 + Int(audio.sampleRate * 12)
        if s1 > cap { s1 = cap }
        guard s1 - s0 > Int(audio.sampleRate * 0.5) else { return nil }
        return s0..<s1
    }

    private func overlapOutgoing(_ bars: [BarPortrait], timeline: TransitionTimeline?) -> [BarPortrait] {
        guard let timeline else { return Array(bars.suffix(4)) }
        let chosen = bars.filter { $0.start >= timeline.loopStart - 0.05 && $0.start < timeline.swap }
        return chosen.isEmpty ? Array(bars.suffix(4)) : chosen
    }

    private func overlapIncoming(_ bars: [BarPortrait], timeline: TransitionTimeline?, grid: BeatGrid, entry: Int) -> [BarPortrait] {
        guard let timeline else { return Array(bars.prefix(4)) }
        let entryTime = grid.time(entry)
        let overlap = max(grid.period, timeline.swap - timeline.bEntry)
        let chosen = bars.filter { $0.start >= entryTime - 0.05 && $0.start < entryTime + overlap + grid.period }
        return chosen.isEmpty ? Array(bars.prefix(4)) : chosen
    }

    private func summarize(_ report: QualityReport, key: String) {
        let lines = report.flags.map(QualityReport.norwegian).joined(separator: "\n")
        guard !lines.isEmpty else {
            reportSummaries[key] = ""
            return
        }
        #if canImport(FoundationModels)
        if #available(macOS 26, *), OnDeviceMixAssistant.availabilityText().isEmpty {
            Task { @MainActor in
                let result = await Self.modelSummary(prompt: lines + "\n" + self.intensityContext())
                if case .success(let text) = result {
                    self.reportSummaries[key] = ShowNotes.sanitize(text)
                }
            }
            return
        }
        #endif
        reportSummaries[key] = ""
    }

    private func polishShowNotes(names: [String], times: [Double]) {
        #if canImport(FoundationModels)
        if #available(macOS 26, *), OnDeviceMixAssistant.availabilityText().isEmpty {
            let language = youtubeLanguage == "en" ? "English" : "Norwegian"
            let curve = intensityContext()
            let prompt = """
            Write three short parts for a video description in \(language): mood, genre, history.
            Evocative, no emoji, no artist or project names, no instrument names, no timestamps.
            \(curve)
            """
            Task { @MainActor in
                let result = await Self.modelNotes(prompt: prompt)
                if case .success(let notes) = result {
                    self.youtubeText = ShowNotes.assemble(
                        mood: notes.mood,
                        genre: notes.genre,
                        history: notes.history,
                        names: names,
                        times: times
                    )
                }
            }
        }
        #endif
    }

    func trainingDirectory() -> URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Phadio/training", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func legacyTrainingDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Beatmatch/training", isDirectory: true)
    }

    func readableTrainingFile(_ name: String) -> URL {
        let primary = trainingDirectory().appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: primary.path) {
            return primary
        }
        let legacy = legacyTrainingDirectory().appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: legacy.path) {
            return legacy
        }
        return primary
    }

    func fileHash(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values?.fileSize ?? 0)
        let modified = values?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
        return TrainingStore.contentHash(byteCount: size, modified: modified)
    }

    func reloadTraining() {
        let url = readableTrainingFile("labels.json")
        guard let data = try? Data(contentsOf: url), let catalog = try? TrainingStore.decode(data) else {
            trainingCatalog = .empty
            return
        }
        trainingCatalog = catalog
    }

    func persistTraining() {
        guard let data = try? TrainingStore.encode(trainingCatalog) else { return }
        try? data.write(to: trainingDirectory().appendingPathComponent("labels.json"))
    }

    func recordAutoLabels(for id: UUID) {
        guard let song = songs.first(where: { $0.id == id }),
              let portrait = portraits[id],
              let analysis = song.analysis else { return }
        let hash = fileHash(song.url)
        let period = analysis.grid.period
        let duration = Double(song.audio.frameCount) / song.audio.sampleRate
        let regions: [(start: Double, end: Double, label: String)] = portrait.bars.compactMap { bar in
            guard let label = TrainingLabeler.autoLabel(bar) else { return nil }
            let end = min(duration, bar.start + period * 4)
            guard end > bar.start else { return nil }
            return (bar.start, end, label)
        }
        trainingCatalog = TrainingStore.replaceAuto(trainingCatalog, path: song.url.path, hash: hash, regions: regions)
        persistTraining()
    }

    func confirmLabel(song: SongItem, start: Double, end: Double, label: String) {
        let hash = fileHash(song.url)
        trainingCatalog = TrainingStore.confirm(
            trainingCatalog,
            path: song.url.path,
            hash: hash,
            start: start,
            end: end,
            label: label
        )
        persistTraining()
        trainingNote = "Lagret «\(label)» som bekreftet."
    }

    func addTrainingLabel(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trainingCatalog.labels.contains(trimmed) else { return }
        trainingCatalog.labels.append(trimmed)
        persistTraining()
    }

    func setUsePersonalModel(_ enabled: Bool) {
        drumThresholds.usePersonalModel = enabled
        for (id, portrait) in portraits {
            portraits[id] = portrait.retagged(drumThresholds)
        }
        refreshBriefs()
    }

    func currentModelURL() -> URL? {
        for directory in [trainingDirectory(), legacyTrainingDirectory()] {
            let indexURL = directory.appendingPathComponent("versions.json")
            guard let data = try? Data(contentsOf: indexURL),
                  let index = try? JSONDecoder().decode(ModelVersionIndex.self, from: data),
                  let version = index.versions.max() else { continue }
            let url = directory.appendingPathComponent("model-v\(version).mlmodelc")
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    func trainPersonalModel() {
        guard TrainingGate.ready(trainingCatalog), !trainingBusy else { return }
        #if canImport(CreateML)
        if #available(macOS 14, *) {
            trainingBusy = true
            trainingProgress = 0
            trainingNote = L("Klipper ut bekreftede regioner…", "Extracting confirmed regions…")
            PersonalTrainer.shared.start(model: self)
            return
        }
        #endif
        trainingNote = L("Create ML er ikke med i denne byggingen, så modellen kan ikke trenes her.", "Create ML is not included in this build, so the model cannot be trained here.")
    }

    func rescanScores() {
        prioritizeAnalysis()
        for song in songs where song.analysis != nil {
            scanVocals(for: song.id)
        }
    }

    func cancelTraining() {
        #if canImport(CreateML)
        if #available(macOS 14, *) {
            PersonalTrainer.shared.cancel()
        }
        #endif
        trainingBusy = false
        trainingNote = L("Treningen er avbrutt. Eldre modeller ligger urørt.", "Training cancelled. Existing models remain untouched.")
    }
}

private final class ModelBox: @unchecked Sendable {
    weak var model: PlaylistModel?
    init(_ model: PlaylistModel) { self.model = model }
}

struct TransitionDraftBox: Sendable {
    var loopStartBeat: Int
    var loopBars: Int
    var rampBars: Int
    var cutFinishBeat: Int
    var bassSwapBeat: Int
    var loopDisabled: Bool
    var staggeredEQExit: Bool
    var explanation: String
}

struct OrderDraftBox: Sendable {
    var indexes: [Int]
    var reasons: [String]
}

struct NotesDraftBox: Sendable {
    var mood: String
    var genre: String
    var history: String
}

struct IntensityScoreBox: Sendable {
    var score: Int
    var reason: String
}

extension PlaylistModel {
    fileprivate static func modelTransition(prompt: String) async -> Result<TransitionDraftBox, UIError> {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            do {
                let draft = try await OnDeviceMixAssistant.transition(prompt: prompt)
                return .success(TransitionDraftBox(
                    loopStartBeat: draft.loopStartBeat,
                    loopBars: draft.loopBars,
                    rampBars: draft.rampBars,
                    cutFinishBeat: draft.cutFinishBeat,
                    bassSwapBeat: draft.bassSwapBeat,
                    loopDisabled: draft.loopDisabled,
                    staggeredEQExit: draft.staggeredEQExit,
                    explanation: draft.explanation
                ))
            } catch {
                return .failure(UIError(message: L("Modellen svarte ikke. \(error.localizedDescription)", "The model did not respond. \(error.localizedDescription)")))
            }
        }
        #endif
        return .failure(UIError(message: availabilityText()))
    }

    fileprivate static func modelExplanation(prompt: String) async -> Result<String, UIError> {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            do {
                return .success(try await OnDeviceMixAssistant.explain(prompt: prompt))
            } catch {
                return .failure(UIError(message: L("Modellen svarte ikke. \(error.localizedDescription)", "The model did not respond. \(error.localizedDescription)")))
            }
        }
        #endif
        return .failure(UIError(message: availabilityText()))
    }

    fileprivate static func modelOrder(prompt: String) async -> Result<OrderDraftBox, UIError> {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            do {
                let draft = try await OnDeviceMixAssistant.order(prompt: prompt)
                return .success(OrderDraftBox(indexes: draft.indexes, reasons: draft.reasons))
            } catch {
                return .failure(UIError(message: L("Modellen svarte ikke. \(error.localizedDescription)", "The model did not respond. \(error.localizedDescription)")))
            }
        }
        #endif
        return .failure(UIError(message: availabilityText()))
    }

    fileprivate static func modelSummary(prompt: String) async -> Result<String, UIError> {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            do {
                return .success(try await OnDeviceMixAssistant.summarize(prompt: prompt))
            } catch {
                return .failure(UIError(message: ""))
            }
        }
        #endif
        return .failure(UIError(message: ""))
    }

    static func modelIntensitySingle(prompt: String) async -> Result<IntensityScoreBox, UIError> {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            do {
                let draft = try await OnDeviceMixAssistant.intensitySingle(prompt: prompt)
                let score = min(100, max(0, draft.score))
                var reason = ShowNotes.sanitize(draft.reason)
                if reason.count > 160 {
                    reason = String(reason.prefix(159)) + "…"
                }
                return .success(IntensityScoreBox(score: score, reason: reason))
            } catch {
                return .failure(UIError(message: L("Modellen svarte ikke. \(error.localizedDescription)", "The model did not respond. \(error.localizedDescription)")))
            }
        }
        #endif
        return .failure(UIError(message: availabilityText()))
    }

    fileprivate static func modelNotes(prompt: String) async -> Result<NotesDraftBox, UIError> {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            do {
                let notes = try await OnDeviceMixAssistant.notes(prompt: prompt)
                return .success(NotesDraftBox(mood: notes.mood, genre: notes.genre, history: notes.history))
            } catch {
                return .failure(UIError(message: ""))
            }
        }
        #endif
        return .failure(UIError(message: ""))
    }
}
#endif
