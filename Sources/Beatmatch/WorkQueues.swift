#if os(macOS)
import Foundation

/// Playback must not wait on the Swift cooperative pool. Analysis of a full
/// playlist can occupy every pool thread, and a `Task.detached` playback job
/// then never starts. `finish` is called on the main queue.
enum PlaybackQueue {
    static let queue = DispatchQueue(label: "beatmatch.playback", qos: .userInteractive)

    static func run<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T,
        finish: @escaping @Sendable (Result<T, UIError>) -> Void
    ) {
        queue.async {
            let result = WorkErrors.capturing(work)
            DispatchQueue.main.async {
                finish(result)
            }
        }
    }

    /// Latest-wins generation for audition renders. Each runLatest bumps it;
    /// a queued job that is no longer current skips its work, and a running job
    /// sees isCancelled() turn true so Rubber Band can stop mid-render.
    private static let generationLock = NSLock()
    nonisolated(unsafe) private static var generation: UInt64 = 0

    private static func bumpGeneration() -> UInt64 {
        generationLock.lock(); defer { generationLock.unlock() }
        generation &+= 1
        return generation
    }

    private static func isCurrent(_ value: UInt64) -> Bool {
        generationLock.lock(); defer { generationLock.unlock() }
        return generation == value
    }

    /// Cancels any queued or running runLatest job (e.g. when playback halts).
    static func cancelLatest() {
        _ = bumpGeneration()
    }

    /// Coalescing variant: only the newest job runs. Superseded or cancelled
    /// jobs never call finish (the caller's token logic already ignores them),
    /// so a CancellationError never surfaces as an error banner.
    static func runLatest<T: Sendable>(
        _ work: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) throws -> T,
        finish: @escaping @Sendable (Result<T, UIError>) -> Void
    ) {
        let mine = bumpGeneration()
        let isCancelled: @Sendable () -> Bool = { !isCurrent(mine) }
        queue.async {
            if isCancelled() { return }
            let result: Result<T, UIError>
            do {
                result = .success(try work(isCancelled))
            } catch is CancellationError {
                return
            } catch {
                if isCancelled() { return }
                result = .failure(UIError(message: Norwegian.surface(PlaylistModel.failureText(error))))
            }
            if isCancelled() { return }
            DispatchQueue.main.async {
                finish(result)
            }
        }
    }
}

/// WAV reads for the sidebar. This queue is never the analysis scheduler, so a
/// dropped song appears while beat grids are still running.
enum ImportQueue {
    static let queue = DispatchQueue(label: "beatmatch.import", qos: .userInitiated, attributes: .concurrent)

    @MainActor
    static func read<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async -> Result<T, UIError> {
        await withCheckedContinuation { continuation in
            queue.async {
                let result = WorkErrors.capturing(work)
                DispatchQueue.main.async {
                    continuation.resume(returning: result)
                }
            }
        }
    }
}

private enum WorkErrors {
    static func capturing<T: Sendable>(_ work: () throws -> T) -> Result<T, UIError> {
        do {
            return .success(try work())
        } catch {
            return .failure(UIError(message: Norwegian.surface(PlaylistModel.failureText(error))))
        }
    }
}
#endif
