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
