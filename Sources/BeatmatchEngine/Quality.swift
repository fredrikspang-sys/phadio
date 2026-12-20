import Foundation

public enum Loudness {
    /// Integrated LUFS, BS.1770 gated mean square after K-weighting. Silence returns −70.
    public static func integrated(left: [Double], right: [Double], sampleRate: Double) -> Double {
        let weightedL = kWeight(left, sampleRate: sampleRate)
        let weightedR = kWeight(right, sampleRate: sampleRate)
        let count = min(weightedL.count, weightedR.count)
        let block = max(1, Int((0.4 * sampleRate).rounded()))
        let hop = max(1, Int((0.1 * sampleRate).rounded()))
        guard count >= block else {
            return momentary(left: weightedL, right: weightedR)
        }
        var powers: [Double] = []
        var start = 0
        while start + block <= count {
            var sum = 0.0
            for i in start..<(start + block) {
                sum += weightedL[i] * weightedL[i] + weightedR[i] * weightedR[i]
            }
            powers.append(sum / Double(block))
            start += hop
        }
        return gated(powers)
    }

    public static func integrated(left: [Int16], right: [Int16], sampleRate: Double) -> Double {
        let count = min(left.count, right.count)
        return integrated(
            left: (0..<count).map { Double(left[$0]) / 32768.0 },
            right: (0..<count).map { Double(right[$0]) / 32768.0 },
            sampleRate: sampleRate
        )
    }

    /// Ungated K-weighted loudness of the whole buffer.
    public static func momentary(left: [Int16], right: [Int16], sampleRate: Double) -> Double {
        let count = min(left.count, right.count)
        let l = (0..<count).map { Double(left[$0]) / 32768.0 }
        let r = (0..<count).map { Double(right[$0]) / 32768.0 }
        return momentary(left: kWeight(l, sampleRate: sampleRate), right: kWeight(r, sampleRate: sampleRate))
    }

    /// Short-term loudness, 3 s window, 1 s hop, ungated. Time is the end of each window.
    public static func shortTerm(left: [Double], right: [Double], sampleRate: Double) -> [(time: Double, lufs: Double)] {
        let weightedL = kWeight(left, sampleRate: sampleRate)
        let weightedR = kWeight(right, sampleRate: sampleRate)
        let count = min(weightedL.count, weightedR.count)
        let window = max(1, Int((3 * sampleRate).rounded()))
        let hop = max(1, Int(sampleRate.rounded()))
        guard count >= window else {
            let value = momentary(left: weightedL, right: weightedR)
            return [(time: Double(count) / sampleRate, lufs: value)]
        }
        var out: [(time: Double, lufs: Double)] = []
        var start = 0
        while start + window <= count {
            var sum = 0.0
            for i in start..<(start + window) {
                sum += weightedL[i] * weightedL[i] + weightedR[i] * weightedR[i]
            }
            let end = start + window
            out.append((time: Double(end) / sampleRate, lufs: lufs(sum / Double(window))))
            start += hop
        }
        return out
    }

    static func kWeight(_ x: [Double], sampleRate: Double) -> [Double] {
        guard x.count >= 8, sampleRate > 0 else { return x }
        let shelf = highShelf(sampleRate: sampleRate)
        let highpass = rlbHighpass(sampleRate: sampleRate)
        return highpass.filtered(shelf.filtered(x))
    }

    private static func momentary(left: [Double], right: [Double]) -> Double {
        let count = min(left.count, right.count)
        guard count > 0 else { return -70 }
        var sum = 0.0
        for i in 0..<count { sum += left[i] * left[i] + right[i] * right[i] }
        return lufs(sum / Double(count))
    }

    private static func gated(_ powers: [Double]) -> Double {
        let absolute = powers.filter { lufs($0) > -70 }
        guard !absolute.isEmpty else { return -70 }
        let absoluteMean = absolute.reduce(0, +) / Double(absolute.count)
        let relativeGate = lufs(absoluteMean) - 10
        let relative = absolute.filter { lufs($0) >= relativeGate }
        guard !relative.isEmpty else { return lufs(absoluteMean) }
        return lufs(relative.reduce(0, +) / Double(relative.count))
    }

    private static func lufs(_ meanSquare: Double) -> Double {
        -0.691 + 10 * log10(max(meanSquare, 1e-18))
    }

    /// BS.1770 pre-filter, high shelf near +4 dB.
    private static func highShelf(sampleRate: Double) -> Biquad {
        let gain = 3.999843853973347
        let f0 = 1681.974450955533
        let q = 0.7071752369554196
        let a = pow(10, gain / 40)
        let w0 = 2 * Double.pi * f0 / sampleRate
        let alpha = sin(w0) / 2 * sqrt((a + 1 / a) * (1 / q - 1) + 2)
        let cosw = cos(w0)
        let b0 = a * ((a + 1) + (a - 1) * cosw + 2 * sqrt(a) * alpha)
        let b1 = -2 * a * ((a - 1) + (a + 1) * cosw)
        let b2 = a * ((a + 1) + (a - 1) * cosw - 2 * sqrt(a) * alpha)
        let a0 = (a + 1) - (a - 1) * cosw + 2 * sqrt(a) * alpha
        let a1 = 2 * ((a - 1) - (a + 1) * cosw)
        let a2 = (a + 1) - (a - 1) * cosw - 2 * sqrt(a) * alpha
        return Biquad(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    /// BS.1770 RLB highpass, about 38 Hz.
    private static func rlbHighpass(sampleRate: Double) -> Biquad {
        let f0 = 38.13547087602444
        let q = 0.5003270373238773
        let w0 = 2 * Double.pi * f0 / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cosw = cos(w0)
        let b0 = (1 + cosw) / 2
        let b1 = -(1 + cosw)
        let b2 = (1 + cosw) / 2
        let a0 = 1 + alpha
        let a1 = -2 * cosw
        let a2 = 1 - alpha
        return Biquad(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}

public struct QualityThresholds: Sendable, Equatable {
    public var loudnessJumpLU: Double
    public var tempoDifferenceBPM: Double
    public var bandClashLevel: Int
    public var widthJump: Double
    public var melodicOverlapSeconds: Double
    public var truePeakDBTP: Double

    public init(
        loudnessJumpLU: Double = 4,
        tempoDifferenceBPM: Double = 8,
        bandClashLevel: Int = 4,
        widthJump: Double = 0.35,
        melodicOverlapSeconds: Double = 0.4,
        truePeakDBTP: Double = -1
    ) {
        self.loudnessJumpLU = loudnessJumpLU
        self.tempoDifferenceBPM = tempoDifferenceBPM
        self.bandClashLevel = bandClashLevel
        self.widthJump = widthJump
        self.melodicOverlapSeconds = melodicOverlapSeconds
        self.truePeakDBTP = truePeakDBTP
    }

    public static let standard = QualityThresholds()
}

public struct QualityFlag: Sendable, Equatable, Identifiable {
    public var id: String
    public var code: String
    public var band: String?
    public var seconds: Double?
    public var detail: String

    public init(code: String, band: String? = nil, seconds: Double? = nil, detail: String) {
        self.code = code
        self.band = band
        self.seconds = seconds
        self.detail = detail
        self.id = [code, band ?? "", detail].joined(separator: "|")
    }
}

public struct QualityReport: Sendable, Equatable {
    public var integratedOutgoing: Double?
    public var integratedIncoming: Double?
    public var loudnessJump: Double?
    public var truePeakDBTP: Double?
    public var tempoOutgoing: Double
    public var tempoIncoming: Double
    public var flags: [QualityFlag]

    public init(
        integratedOutgoing: Double?,
        integratedIncoming: Double?,
        loudnessJump: Double?,
        truePeakDBTP: Double?,
        tempoOutgoing: Double,
        tempoIncoming: Double,
        flags: [QualityFlag]
    ) {
        self.integratedOutgoing = integratedOutgoing
        self.integratedIncoming = integratedIncoming
        self.loudnessJump = loudnessJump
        self.truePeakDBTP = truePeakDBTP
        self.tempoOutgoing = tempoOutgoing
        self.tempoIncoming = tempoIncoming
        self.flags = flags
    }

    public func norwegianText(outgoing: String, incoming: String) -> String {
        var lines = ["Kvalitetsrapport", "\(outgoing) → \(incoming)", ""]
        if let integratedOutgoing {
            lines.append(String(format: "Integrert A: %.1f LUFS", integratedOutgoing))
        }
        if let integratedIncoming {
            lines.append(String(format: "Integrert B: %.1f LUFS", integratedIncoming))
        }
        if let loudnessJump {
            lines.append(String(format: "Hopp i loudness: %+.1f LU", loudnessJump))
        }
        if let truePeakDBTP {
            lines.append(String(format: "True peak: %.1f dBTP", truePeakDBTP))
        }
        lines.append(String(format: "Tempo: %.1f BPM → %.1f BPM", tempoOutgoing, tempoIncoming))
        lines.append("Ingen limiter og ingen kompressor. B strekkes ikke.")
        if flags.isEmpty {
            lines.append("Ingen varsler.")
        } else {
            lines.append("")
            for flag in flags {
                lines.append(QualityReport.norwegian(flag))
            }
        }
        return lines.joined(separator: "\n")
    }

    public static func norwegian(_ flag: QualityFlag) -> String {
        switch flag.code {
        case "band-clash":
            if flag.band == "B" { return "Dobbel bass: begge er sterke under 200 Hz i overlappen." }
            return "Maskering i \(flag.band ?? "et bånd"): begge låtene er sterke der i overlappen."
        case "key-clash":
            return "Toneartene ligger langt fra hverandre. \(flag.detail)"
        case "phase":
            return "Faseproblem: venstre og høyre er i motfase (korrelasjon under 0)."
        case "width-jump":
            return "Stereobredden hopper mellom A og B. \(flag.detail)"
        case "loudness-jump":
            return "Lydstyrken hopper mer enn terskelen. \(flag.detail)"
        case "tempo":
            return "Tempoet skiller mer enn terskelen. \(flag.detail)"
        case "melodic-overlap":
            return "Melodi i 200–1500 Hz overlapper. \(flag.detail)"
        case "clipping":
            return "Kilden peak'er på eller over 0 dBFS. \(flag.detail)"
        case "true-peak":
            return "True peak ligger over taket. \(flag.detail)"
        case "bit-exact":
            return "Bit-eksakt utenfor den behandlede delen. \(flag.detail)"
        default:
            return flag.detail
        }
    }
}

public enum QualityAudit {
    public static let bandLabels = ["sub", "bass", "low-mid", "mid", "high-mid", "presence", "air"]

    /// Flags from the bar portraits that cover the overlap, plus the plan's timing.
    /// Pass the bars that actually overlap, not the whole song: the last bars of A and the first of B.
    public static func assess(
        outgoing: [BarPortrait],
        incoming: [BarPortrait],
        outgoingKey: String,
        incomingKey: String,
        plan: TransitionPlan?,
        outgoingGrid: BeatGrid,
        incomingGrid: BeatGrid,
        integratedOutgoing: Double? = nil,
        integratedIncoming: Double? = nil,
        truePeakDBTP: Double? = nil,
        samplePeakDBFS: Double? = nil,
        exactUntil: Double? = nil,
        exactFrom: Double? = nil,
        firstTonalBeat: Int? = nil,
        thresholds: QualityThresholds = .standard
    ) -> QualityReport {
        var flags: [QualityFlag] = []
        let bands = min(7, outgoing.map(\.bands.count).min() ?? 0, incoming.map(\.bands.count).min() ?? 0)
        if bands > 0 && !outgoing.isEmpty && !incoming.isEmpty {
            for index in 0..<bands {
                let a = meanBand(outgoing, index)
                let b = meanBand(incoming, index)
                if a >= thresholds.bandClashLevel && b >= thresholds.bandClashLevel {
                    let name = BarText.bandNames[index]
                    flags.append(QualityFlag(
                        code: "band-clash",
                        band: name,
                        detail: "\(name) \(a)/\(b)"
                    ))
                }
            }
        }
        if !KeyEstimate.compatible(outgoingKey, incomingKey) {
            flags.append(QualityFlag(code: "key-clash", detail: "\(outgoingKey) mot \(incomingKey)"))
        }
        let worstPhase = (outgoing + incoming).map(\.correlation).min() ?? 1
        if worstPhase < 0 {
            flags.append(QualityFlag(code: "phase", detail: String(format: "c %.2f", worstPhase)))
        }
        if !outgoing.isEmpty && !incoming.isEmpty {
            let widthA = outgoing.reduce(0.0) { $0 + $1.width } / Double(outgoing.count)
            let widthB = incoming.reduce(0.0) { $0 + $1.width } / Double(incoming.count)
            let jump = abs(widthA - widthB)
            if jump > thresholds.widthJump {
                flags.append(QualityFlag(code: "width-jump", detail: String(format: "Δ %.2f", jump)))
            }
        }
        let tempoDelta = abs(outgoingGrid.bpm - incomingGrid.bpm)
        if tempoDelta > thresholds.tempoDifferenceBPM {
            flags.append(QualityFlag(code: "tempo", detail: String(format: "%.1f BPM", tempoDelta)))
        }
        if let plan, let first = firstTonalBeat, plan.cutEndBeat > first {
            let seconds = Double(plan.cutEndBeat - first) * incomingGrid.period
            if seconds > thresholds.melodicOverlapSeconds {
                flags.append(QualityFlag(
                    code: "melodic-overlap",
                    seconds: seconds,
                    detail: String(format: "%.2f s", seconds)
                ))
            }
        }
        var jump: Double?
        if let integratedOutgoing, let integratedIncoming {
            jump = integratedIncoming - integratedOutgoing
            if abs(jump ?? 0) > thresholds.loudnessJumpLU {
                flags.append(QualityFlag(code: "loudness-jump", detail: String(format: "%+.1f LU", jump ?? 0)))
            }
        }
        if let samplePeakDBFS, samplePeakDBFS >= -0.1 {
            flags.append(QualityFlag(code: "clipping", detail: String(format: "%.1f dBFS", samplePeakDBFS)))
        }
        if let truePeakDBTP, truePeakDBTP > thresholds.truePeakDBTP {
            flags.append(QualityFlag(code: "true-peak", detail: String(format: "%.1f dBTP", truePeakDBTP)))
        }
        if exactUntil != nil || exactFrom != nil {
            let until = exactUntil ?? 0
            let from = exactFrom ?? 0
            flags.append(QualityFlag(
                code: "bit-exact",
                detail: String(format: "A til %.2f s, B fra %.2f s", until, from)
            ))
        }
        return QualityReport(
            integratedOutgoing: integratedOutgoing,
            integratedIncoming: integratedIncoming,
            loudnessJump: jump,
            truePeakDBTP: truePeakDBTP,
            tempoOutgoing: outgoingGrid.bpm,
            tempoIncoming: incomingGrid.bpm,
            flags: flags
        )
    }

    /// Melodic overlap in seconds when the cut finishes after B's first tonal beat.
    /// `firstTonalBeat` comes from the classified incoming grid.
    public static func melodicOverlap(
        plan: TransitionPlan,
        firstTonalBeat: Int?,
        period: Double,
        thresholds: QualityThresholds = .standard
    ) -> QualityFlag? {
        guard let first = firstTonalBeat, plan.cutEndBeat > first else { return nil }
        let seconds = Double(plan.cutEndBeat - first) * period
        guard seconds > thresholds.melodicOverlapSeconds else { return nil }
        return QualityFlag(code: "melodic-overlap", seconds: seconds, detail: String(format: "%.2f s", seconds))
    }

    private static func meanBand(_ bars: [BarPortrait], _ index: Int) -> Int {
        let mean = bars.reduce(0.0) { $0 + Double($1.bands[index]) } / Double(bars.count)
        return Int(mean.rounded())
    }
}
