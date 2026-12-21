import Foundation
import BeatmatchEngine
import BeatmatchRB

/// Rubber Band Library 4.0.0 R3 (the "finer" engine), compiled into the app
/// from `Vendor/rubberband` (`single/RubberBandSingle.cpp`). Offline, channels
/// processed together: the library behind `rubberband -3 --centre-focus`.
/// The library's API is 32-bit float, so only this stretch leaves 64-bit.
/// macOS uses the vDSP FFT. Other platforms use Rubber Band's built-in FFT.
/// The resampler is the built-in one. No Homebrew library is linked.
public struct RubberBandTimeStretcher: TimeStretcher {
    /// Polled between 1024-frame blocks inside Rubber Band; true aborts the
    /// stretch within milliseconds and throws CancellationError.
    public let isCancelled: @Sendable () -> Bool

    public init(isCancelled: @escaping @Sendable () -> Bool = { false }) {
        self.isCancelled = isCancelled
    }

    private final class CancelBox {
        let check: @Sendable () -> Bool
        init(_ check: @escaping @Sendable () -> Bool) { self.check = check }
    }

    public var isAvailable: Bool { bm_rubberband_available() != 0 }

    public func stretch(
        left: [Double],
        right: [Double],
        sampleRate: Double,
        map: [TimeMapPoint],
        overallRatio: Double
    ) throws -> StretchedBuffer {
        if isCancelled() { throw CancellationError() }
        if bm_rubberband_available() == 0 {
            throw PlanError("The vendored Rubber Band library did not start the R3 engine.")
        }
        let frames = min(left.count, right.count)
        guard frames > 0 else {
            throw PlanError("There is no loop audio to stretch.")
        }
        var inputL = [Float](repeating: 0, count: frames)
        var inputR = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            inputL[i] = Float(left[i])
            inputR[i] = Float(right[i])
        }
        // Rubber Band R3 sets its initial ratio to first.output / first.input, so an
        // explicit (0, 0) origin key frame gives 0/0 = NaN ("no time stretch will happen")
        // for the first segment. The origin is implicit in Rubber Band; drop it.
        let keyMap = map.filter { $0.inputFrame > 0 && $0.outputFrame > 0 }
        let mapIn = keyMap.map { Int64($0.inputFrame) }
        let mapOut = keyMap.map { Int64($0.outputFrame) }
        var outL: UnsafeMutablePointer<Float>?
        var outR: UnsafeMutablePointer<Float>?
        var outFrames: Int = 0
        var error = [CChar](repeating: 0, count: 512)
        let cancelBox = CancelBox(isCancelled)
        let cancelCtx = Unmanaged.passUnretained(cancelBox).toOpaque()
        let status = inputL.withUnsafeBufferPointer { leftBuf in
            inputR.withUnsafeBufferPointer { rightBuf in
                mapIn.withUnsafeBufferPointer { inBuf in
                    mapOut.withUnsafeBufferPointer { outBuf in
                        bm_rubberband_stretch_cancellable(
                            leftBuf.baseAddress,
                            rightBuf.baseAddress,
                            frames,
                            sampleRate,
                            inBuf.baseAddress,
                            outBuf.baseAddress,
                            keyMap.count,
                            overallRatio,
                            &outL,
                            &outR,
                            &outFrames,
                            &error,
                            error.count,
                            { ctx in
                                guard let ctx else { return 0 }
                                return Unmanaged<CancelBox>.fromOpaque(ctx).takeUnretainedValue().check() ? 1 : 0
                            },
                            cancelCtx
                        )
                    }
                }
            }
        }
        defer {
            bm_rubberband_free(outL)
            bm_rubberband_free(outR)
        }
        withExtendedLifetime(cancelBox) {}
        if status == BM_RUBBERBAND_CANCELLED || isCancelled() {
            throw CancellationError()
        }
        if status != 0 {
            let message = String(cString: error)
            throw PlanError(message.isEmpty ? "Rubber Band failed (\(status))." : message)
        }
        guard let outL, let outR, outFrames > 0 else {
            throw PlanError("Rubber Band returned no audio.")
        }
        var stretchedL = [Double](repeating: 0, count: outFrames)
        var stretchedR = [Double](repeating: 0, count: outFrames)
        for i in 0..<outFrames {
            stretchedL[i] = Double(outL[i])
            stretchedR[i] = Double(outR[i])
        }
        return StretchedBuffer(left: stretchedL, right: stretchedR)
    }
}

/// Real-time stereo Rubber Band R3 stretcher (OptionProcessRealTime | OptionEngineFiner |
/// OptionTransientsCrisp | OptionPhaseLaminar | OptionPitchHighQuality).
public final class RubberBandRealTimeStretcher: RealTimeTimeStretcher {
    private var handle: OpaquePointer?

    public init?(sampleRate: Double, maxProcessSize: Int = 1024) {
        guard let h = rb_rt_create(sampleRate, maxProcessSize) else { return nil }
        self.handle = h
    }

    deinit {
        if let h = handle {
            rb_rt_destroy(h)
        }
    }

    public func reset() {
        guard let h = handle else { return }
        rb_rt_reset(h)
    }

    public func setTimeRatio(_ ratio: Double) {
        guard let h = handle else { return }
        rb_rt_set_time_ratio(h, ratio)
    }

    public func process(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int, isFinal: Bool) {
        guard let h = handle, frames > 0 else { return }
        rb_rt_process(h, left, right, frames, isFinal ? 1 : 0)
    }

    public var available: Int {
        guard let h = handle else { return 0 }
        return Int(rb_rt_available(h))
    }

    public func retrieve(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        guard let h = handle, frames > 0 else { return 0 }
        return Int(rb_rt_retrieve(h, left, right, frames))
    }

    public static func makeFactory() -> RealTimeStretcherFactory {
        { sampleRate, maxProcessSize in
            RubberBandRealTimeStretcher(sampleRate: sampleRate, maxProcessSize: maxProcessSize)
        }
    }
}
