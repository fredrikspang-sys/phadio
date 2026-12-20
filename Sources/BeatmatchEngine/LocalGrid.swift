import Foundation

/// Local tempo/phase refinement of a song's constant beat grid over one window.
///
/// The analysed grid is one straight line (c0 + k * period) for the whole song. Songs
/// played with a live feel can run a few tenths of a percent off that line for a while,
/// so B's groove can drift tens of milliseconds against A's loop during the overlap.
/// This measures the sixteenth-note groove phase of the real transients in 8-beat
/// windows (4-beat hop) and fits a straight line through them, then returns a grid
/// whose c0 and period follow the music in that window. Nothing is resampled; only
/// the beat clock that drives the existing time map changes.
public enum LocalGrid {
    public static let maxPeriodChange = 0.006
    public static let windowBeats = 8
    public static let hopBeats = 4

    public struct Fit: Sendable {
        public var grid: BeatGrid
        public var phaseAtStartMs: Double
        public var driftMsPerBeat: Double
        public var windows: Int
    }

    public static func refine(mono: [Double], grid: BeatGrid, startBeat: Int, beats: Int) -> Fit? {
        guard beats >= windowBeats + hopBeats else { return nil }
        var xs: [Double] = []
        var ys: [Double] = []
        var b = startBeat
        while b + windowBeats <= startBeat + beats {
            let times = (0...windowBeats).map { grid.time(b + $0) }
            if let firstTime = times.first, firstTime >= 0, let phase = OnsetAlignment.localPhase(mono: mono, sampleRate: grid.sampleRate, beatTimes: times) {
                xs.append(Double(b) + Double(windowBeats) / 2)
                ys.append(phase)
            }
            b += hopBeats
        }
        guard xs.count >= 3 else { return nil }
        // Unwrap on the sixteenth circle relative to the median.
        let q = grid.period / 4
        let ref = ys.sorted()[ys.count / 2]
        ys = ys.map { y in var v = y; while v - ref > q / 2 { v -= q }; while v - ref < -q / 2 { v += q }; return v }
        let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
        var sxy = 0.0, sxx = 0.0
        for i in 0..<xs.count { sxy += (xs[i] - mx) * (ys[i] - my); sxx += (xs[i] - mx) * (xs[i] - mx) }
        guard sxx > 0 else { return nil }
        var slope = sxy / sxx
        slope = max(-maxPeriodChange * grid.period, min(maxPeriodChange * grid.period, slope))
        // Phase at the window start beat; new time(k) = old time(k) + intercept + slope * (k - start).
        let atStart = my + slope * (Double(startBeat) - mx)
        guard abs(atStart) <= grid.period / 8 else { return nil }
        // Only trust a consistent fit: enough windows and small scatter around the line.
        var ss = 0.0
        for i in 0..<xs.count { let e = ys[i] - (my + slope * (xs[i] - mx)); ss += e * e }
        guard xs.count >= 4, (ss / Double(xs.count)).squareRoot() <= q / 6 else { return nil }
        var g = grid
        g.period = grid.period + slope
        g.c0 = grid.c0 + atStart - slope * Double(startBeat)
        g.bpm = 60 / g.period
        return Fit(grid: g, phaseAtStartMs: atStart * 1000, driftMsPerBeat: slope * 1000, windows: xs.count)
    }
}
