import Foundation

public struct MixMeasurements: Sendable, Equatable {
    public var melodicOverlapSeconds: Double
    public var melodicLevelOverlapSeconds: Double
    public var hummingWithin6dBSeconds: Double
    public var bassStepDB: Double
    public var truePeakDBTP: Double
    public var samplePeakDBFS: Double
    public var safetyGainDB: Double
    public var bassMatchDB: Double
    public var aExactSeconds: Double
    public var bExactFromSeconds: Double
    public var bShiftMilliseconds: Double

    public init(
        melodicOverlapSeconds: Double,
        melodicLevelOverlapSeconds: Double,
        hummingWithin6dBSeconds: Double,
        bassStepDB: Double,
        truePeakDBTP: Double,
        samplePeakDBFS: Double,
        safetyGainDB: Double,
        bassMatchDB: Double,
        aExactSeconds: Double,
        bExactFromSeconds: Double,
        bShiftMilliseconds: Double
    ) {
        self.melodicOverlapSeconds = melodicOverlapSeconds
        self.melodicLevelOverlapSeconds = melodicLevelOverlapSeconds
        self.hummingWithin6dBSeconds = hummingWithin6dBSeconds
        self.bassStepDB = bassStepDB
        self.truePeakDBTP = truePeakDBTP
        self.samplePeakDBFS = samplePeakDBFS
        self.safetyGainDB = safetyGainDB
        self.bassMatchDB = bassMatchDB
        self.aExactSeconds = aExactSeconds
        self.bExactFromSeconds = bExactFromSeconds
        self.bShiftMilliseconds = bShiftMilliseconds
    }
}

public enum MixGains {
    /// v7: `clip(levelB - levelA - fader, -3, +8)`. The fader is undone so the
    /// net bass change lands on B's level.
    public static func bassMatchDB(levelA: Double, levelB: Double, faderDB: Double) -> Double {
        Math.clamp(levelB - levelA - faderDB, -3, 8)
    }
}

enum OverlapMeter {
    struct Overlap {
        var within6dB: Double
        var atMelodicLevel: Double
    }

    /// 100 ms frames, HPSS margin 2, matching `meas_v7.py`.
    static func harmonicOverlap(
        a: [Double],
        b: [Double],
        sampleRate: Double,
        lowHz: Double,
        highHz: Double
    ) -> Overlap {
        let hop = max(1, Int((0.1 * sampleRate).rounded()))
        let ha = frameEnergy(a, sampleRate: sampleRate, hop: hop, lowHz: lowHz, highHz: highHz)
        let hb = frameEnergy(b, sampleRate: sampleRate, hop: hop, lowHz: lowHz, highHz: highHz)
        let n = min(ha.count, hb.count)
        guard n > 0 else { return Overlap(within6dB: 0, atMelodicLevel: 0) }
        let aSlice = Array(ha.prefix(n))
        let bSlice = Array(hb.prefix(n))
        let ref = max(Math.percentile(aSlice, 90), Math.percentile(bSlice, 90))
        var within = 0
        var melodic = 0
        for i in 0..<n {
            let active = aSlice[i] > ref - 20 && bSlice[i] > ref - 20
            let close = abs(aSlice[i] - bSlice[i]) <= 6
            if active && close {
                within += 1
                if aSlice[i] > ref - 8 || bSlice[i] > ref - 8 { melodic += 1 }
            }
        }
        let frame = Double(hop) / sampleRate
        return Overlap(within6dB: Double(within) * frame, atMelodicLevel: Double(melodic) * frame)
    }

    static func frameEnergy(
        _ x: [Double],
        sampleRate: Double,
        hop: Int,
        lowHz: Double,
        highHz: Double
    ) -> [Double] {
        guard x.count > 64 else { return [] }
        let stft = STFT(nFFT: 4096, hop: hop)
        var spec = stft.analyze(x)
        let separated = HPSS.separate(spec, margin: 2, power: 2, kernel: 31)
        spec = separated.harmonic
        let frequencies = stft.frequencies(sampleRate: sampleRate)
        var energies = [Double](repeating: -200, count: spec.frames)
        for frame in 0..<spec.frames {
            var sum = 0.0
            for bin in 0..<spec.bins where frequencies[bin] >= lowHz && frequencies[bin] < highHz {
                sum += spec.power(frame, bin)
            }
            energies[frame] = 10 * log10(sum + 1e-12)
        }
        return energies
    }

    static func bassStepDB(mix: [Double], sampleRate: Double, swapTime: Double, beatPeriod: Double) -> Double {
        let after = level(mix, sampleRate: sampleRate, t0: swapTime, t1: swapTime + 2 * beatPeriod)
        let before = level(mix, sampleRate: sampleRate, t0: swapTime - 2 * beatPeriod, t1: swapTime)
        return after - before
    }

    static func level(_ x: [Double], sampleRate: Double, t0: Double, t1: Double) -> Double {
        let a = max(0, Int(t0 * sampleRate))
        let b = min(x.count, Int(t1 * sampleRate))
        guard b - a > 16 else { return -120 }
        let band = Crossover.bassMeter(Array(x[a..<b]), sampleRate: sampleRate)
        return 20 * log10(Math.rms(band) + 1e-12)
    }
}
