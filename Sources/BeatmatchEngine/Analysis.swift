import Foundation

public enum SongAnalyzer {
    /// Tempo, beat grid, downbeat, phrase, and the per-beat band energies v7 classifies.
    /// Runs at the file's own sample rate. There is no resample to 22050.
    public static func analyze(
        audio: SongAudio,
        progress: ((Int, Int) -> Void)? = nil
    ) throws -> SongAnalysis {
        let mono = audio.mono()
        guard mono.count > Int(audio.sampleRate) else {
            throw PlanError("\(audio.frameCount) frames is too short to find a beat grid.")
        }
        guard let grid = BeatTracker.track(mono: mono, sampleRate: audio.sampleRate) else {
            throw PlanError("No steady beat grid was found. The tempo may be too free, or the file too quiet.")
        }
        let measurements = FeatureExtractor.measure(
            mono: mono,
            sampleRate: audio.sampleRate,
            grid: grid,
            progress: progress
        )
        return SongAnalysis(grid: grid, measurements: measurements)
    }
}
