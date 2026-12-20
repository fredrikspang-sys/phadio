import Foundation

/// A song left the playlist before its queued work ran.
public struct AnalysisJobError: Error, Sendable, Equatable {
    public var message: String
    public var isCancelled: Bool

    public init(message: String, isCancelled: Bool) {
        self.message = message
        self.isCancelled = isCancelled
    }

    public static let removed = AnalysisJobError(
        message: "The song was removed before analysis finished.",
        isCancelled: true
    )
}

/// At most `limit` utility workers. Waiting jobs do not sit on Swift
/// cooperative threads. Focused songs are ordered ahead of the rest.
/// A job that has already started is left to finish. `finish` runs on the main queue.
public final class AnalysisScheduler: @unchecked Sendable {
    public static let shared = AnalysisScheduler()

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var waiting: [Job] = []
    private var running = 0
    private var ticket = 0
    private var focusIDs = Set<UUID>()
    private var cancelled = Set<UUID>()
    private var inflight = Set<UUID>()
    private let limit: Int

    private struct Job {
        var ticket: Int
        var song: UUID?
        var rank: Int
        var run: @Sendable () -> Void
        var cancel: @Sendable () -> Void
    }

    public init(limit: Int = 2, queue: DispatchQueue? = nil) {
        self.limit = max(1, limit)
        self.queue = queue ?? DispatchQueue(label: "beatmatch.analysis", qos: .utility, attributes: .concurrent)
    }

    public func focus(_ songs: [UUID]) {
        lock.lock()
        focusIDs = Set(songs)
        for index in waiting.indices {
            waiting[index].rank = rank(waiting[index].song)
        }
        sortWaiting()
        lock.unlock()
        pump()
    }

    /// Drops every waiting job for `song` and resumes it. A job that already
    /// started is marked cancelled so the caller can ignore the result.
    public func cancel(song: UUID) {
        lock.lock()
        cancelled.insert(song)
        let dropped = waiting.filter { $0.song == song }
        waiting.removeAll { $0.song == song }
        lock.unlock()
        for job in dropped {
            job.cancel()
        }
    }

    /// Drops waiting jobs whose song is not in `active`. Jobs with no song stay.
    public func cancelAllExcept(_ active: Set<UUID>) {
        lock.lock()
        cancelled.subtract(active)
        for song in inflight where !active.contains(song) {
            cancelled.insert(song)
        }
        let dropped = waiting.filter { job in
            guard let song = job.song else { return false }
            return !active.contains(song)
        }
        waiting.removeAll { job in
            guard let song = job.song else { return false }
            return !active.contains(song)
        }
        for song in dropped.compactMap(\.song) {
            cancelled.insert(song)
        }
        lock.unlock()
        for job in dropped {
            job.cancel()
        }
    }

    public func isCancelled(_ song: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled.contains(song)
    }

    public func waitingCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return waiting.count
    }

    public func perform<T: Sendable>(
        song: UUID?,
        work: @escaping @Sendable () throws -> T,
        finish: @escaping @Sendable (Result<T, AnalysisJobError>) -> Void
    ) {
        let run: @Sendable () -> Void = {
            let result = Self.capture(work)
            DispatchQueue.main.async {
                finish(result)
            }
        }
        let cancel: @Sendable () -> Void = {
            DispatchQueue.main.async {
                finish(.failure(.removed))
            }
        }
        lock.lock()
        if let song, cancelled.contains(song) {
            lock.unlock()
            cancel()
            return
        }
        ticket += 1
        waiting.append(Job(ticket: ticket, song: song, rank: rank(song), run: run, cancel: cancel))
        sortWaiting()
        lock.unlock()
        pump()
    }

    /// Stays on the main actor so scheduling a read does not need a cooperative
    /// pool thread. The heavy work still runs on `queue`.
    @MainActor
    public func perform<T: Sendable>(
        song: UUID?,
        work: @escaping @Sendable () throws -> T
    ) async -> Result<T, AnalysisJobError> {
        await withCheckedContinuation { continuation in
            perform(song: song, work: work) { result in
                continuation.resume(returning: result)
            }
        }
    }

    private func rank(_ song: UUID?) -> Int {
        guard let song, focusIDs.contains(song) else { return 1 }
        return 0
    }

    private func sortWaiting() {
        waiting.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.ticket < rhs.ticket
        }
    }

    /// Starts queued jobs until `limit` are in flight. The lock is not held
    /// across the worker, and `async` is not required to run the block inline.
    private func pump() {
        var starts: [Job] = []
        lock.lock()
        while running < limit, !waiting.isEmpty {
            let job = waiting.removeFirst()
            running += 1
            starts.append(job)
        }
        lock.unlock()
        for job in starts {
            let song = job.song
            let run = job.run
            let cancel = job.cancel
            queue.async {
                let skip: Bool
                self.lock.lock()
                if let song, self.cancelled.contains(song) {
                    skip = true
                } else {
                    skip = false
                    if let song { self.inflight.insert(song) }
                }
                self.lock.unlock()
                if skip {
                    cancel()
                } else {
                    run()
                    self.lock.lock()
                    if let song { self.inflight.remove(song) }
                    self.lock.unlock()
                }
                self.lock.lock()
                self.running -= 1
                self.lock.unlock()
                self.pump()
            }
        }
    }

    private static func capture<T>(_ work: () throws -> T) -> Result<T, AnalysisJobError> {
        do {
            return .success(try work())
        } catch {
            return .failure(AnalysisJobError(message: message(for: error), isCancelled: false))
        }
    }

    private static func message(for error: Error) -> String {
        if let plan = error as? PlanError { return plan.message }
        if let wav = error as? WAVError { return wav.description }
        let text = error.localizedDescription
        if text.isEmpty { return String(describing: error) }
        return text
    }
}
