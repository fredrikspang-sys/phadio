import Foundation

/// Reports which intro teaser the mixer will use for a transition (for UI display).
public enum TeaserProbe {
    public enum State: String, Sendable { case disabled, synth, melody, drums, none }

    public static func state(
        aGrid: BeatGrid,
        aFrameCount: Int,
        bAnalysis: SongAnalysis,
        bAudio: SongAudio,
        plan: TransitionPlan,
        parameters: TransitionParameters
    ) -> State {
        if parameters.teaserDisabled == true { return .disabled }
        let drum = DrumTease.inspect(
            aGrid: aGrid, bAnalysis: bAnalysis, aFrameCount: aFrameCount,
            bFrameCount: bAudio.frameCount, plan: plan, parameters: parameters, bAudio: bAudio
        )
        if let drum { return drum.isMelodyTease ? .melody : .drums }
        guard parameters.aCutFinishBeat == nil, plan.vocalGuard == nil else { return .none }
        return SynthTease.findMotif(bAnalysis: bAnalysis, bAudio: bAudio, plan: plan) != nil ? .synth : .none
    }
}
