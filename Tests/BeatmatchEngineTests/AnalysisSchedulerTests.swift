import XCTest
@testable import BeatmatchEngine

final class AnalysisSchedulerTests: XCTestCase {
    func testWorkRuns() {
        let scheduler = AnalysisScheduler(limit: 2)
        let done = expectation(description: "done")
        scheduler.perform(song: UUID(), work: { 4 }, finish: { result in
            if case .success(let value) = result {
                XCTAssertEqual(value, 4)
            } else {
                XCTFail("work failed")
            }
            done.fulfill()
        })
        wait(for: [done], timeout: 2)
    }

    func testCancellingWaitingJobsResumesThemAndDoesNotBlockTheNextSong() {
        let scheduler = AnalysisScheduler(limit: 1)
        let started = expectation(description: "started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        scheduler.perform(song: UUID(), work: {
            started.fulfill()
            release.wait()
            return 0
        }, finish: { _ in })
        wait(for: [started], timeout: 2)

        let removed = UUID()
        let cancelled = expectation(description: "cancelled")
        cancelled.expectedFulfillmentCount = 4
        for _ in 0..<4 {
            scheduler.perform(song: removed, work: {
                Thread.sleep(forTimeInterval: 30)
                return 1
            }, finish: { result in
                if case .failure(let error) = result, error.isCancelled {
                    cancelled.fulfill()
                }
            })
        }
        XCTAssertEqual(scheduler.waitingCount(), 4)
        scheduler.cancel(song: removed)
        wait(for: [cancelled], timeout: 2)
        XCTAssertEqual(scheduler.waitingCount(), 0)
        XCTAssertTrue(scheduler.isCancelled(removed))

        let fresh = UUID()
        let ran = expectation(description: "ran")
        scheduler.perform(song: fresh, work: { 7 }, finish: { result in
            if case .success(let value) = result {
                XCTAssertEqual(value, 7)
            } else {
                XCTFail("the new song did not run")
            }
            ran.fulfill()
        })
        XCTAssertEqual(scheduler.waitingCount(), 1)
        release.signal()
        wait(for: [ran], timeout: 2)
    }

    func testACancelledSongDoesNotTakeAWorker() {
        let scheduler = AnalysisScheduler(limit: 1)
        let started = expectation(description: "started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        scheduler.perform(song: UUID(), work: {
            started.fulfill()
            release.wait()
            return 0
        }, finish: { _ in })
        wait(for: [started], timeout: 2)

        let removed = UUID()
        scheduler.cancel(song: removed)
        let done = expectation(description: "done")
        scheduler.perform(song: removed, work: {
            Thread.sleep(forTimeInterval: 30)
            return 1
        }, finish: { result in
            if case .failure(let error) = result, error.isCancelled {
                done.fulfill()
            }
        })
        wait(for: [done], timeout: 2)
        XCTAssertEqual(scheduler.waitingCount(), 0)
        XCTAssertTrue(scheduler.isCancelled(removed))
    }

    func testCancelAllExceptKeepsSongsThatAreStillInTheList() {
        let scheduler = AnalysisScheduler(limit: 1)
        let keptRunning = UUID()
        let keptWaiting = UUID()
        let goneA = UUID()
        let goneB = UUID()
        let started = expectation(description: "started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        scheduler.perform(song: keptRunning, work: {
            started.fulfill()
            release.wait()
            return 0
        }, finish: { _ in })
        wait(for: [started], timeout: 2)

        let dropped = expectation(description: "dropped")
        dropped.expectedFulfillmentCount = 2
        let kept = expectation(description: "kept")
        scheduler.perform(song: goneA, work: { 1 }, finish: { result in
            if case .failure(let error) = result, error.isCancelled {
                dropped.fulfill()
            }
        })
        scheduler.perform(song: keptWaiting, work: { 2 }, finish: { result in
            if case .success(let value) = result, value == 2 {
                kept.fulfill()
            }
        })
        scheduler.perform(song: goneB, work: { 3 }, finish: { result in
            if case .failure(let error) = result, error.isCancelled {
                dropped.fulfill()
            }
        })
        scheduler.cancelAllExcept([keptRunning, keptWaiting])
        wait(for: [dropped], timeout: 2)
        XCTAssertEqual(scheduler.waitingCount(), 1)
        XCTAssertTrue(scheduler.isCancelled(goneA))
        XCTAssertTrue(scheduler.isCancelled(goneB))
        XCTAssertFalse(scheduler.isCancelled(keptWaiting))
        XCTAssertFalse(scheduler.isCancelled(keptRunning))
        release.signal()
        wait(for: [kept], timeout: 2)
    }

    func testAsyncWaitingJobResumesWhenCancelled() {
        let scheduler = AnalysisScheduler(limit: 1)
        let started = expectation(description: "started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        scheduler.perform(song: UUID(), work: {
            started.fulfill()
            release.wait()
            return 0
        }, finish: { _ in })
        wait(for: [started], timeout: 2)

        let song = UUID()
        let done = expectation(description: "done")
        var wasCancelled = false
        Task { @MainActor in
            let result = await scheduler.perform(song: song) { 5 }
            if case .failure(let error) = result, error.isCancelled {
                wasCancelled = true
            }
            done.fulfill()
        }
        let deadline = Date().addingTimeInterval(1)
        while scheduler.waitingCount() == 0 && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(scheduler.waitingCount(), 1)
        scheduler.cancel(song: song)
        wait(for: [done], timeout: 2)
        XCTAssertTrue(wasCancelled)
        XCTAssertEqual(scheduler.waitingCount(), 0)
    }

    func testFocusedSongRunsAheadOfEarlierJobs() {
        let scheduler = AnalysisScheduler(limit: 1)
        let started = expectation(description: "started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        scheduler.perform(song: UUID(), work: {
            started.fulfill()
            release.wait()
            return 0
        }, finish: { _ in })
        wait(for: [started], timeout: 2)

        let background = UUID()
        let focused = UUID()
        let order = OrderBox()
        let both = expectation(description: "both")
        both.expectedFulfillmentCount = 2
        scheduler.perform(song: background, work: { background }, finish: { result in
            if case .success(let id) = result {
                order.append(id)
            }
            both.fulfill()
        })
        scheduler.perform(song: focused, work: { focused }, finish: { result in
            if case .success(let id) = result {
                order.append(id)
            }
            both.fulfill()
        })
        scheduler.focus([focused])
        release.signal()
        wait(for: [both], timeout: 2)
        XCTAssertEqual(order.values, [focused, background])
    }
}

private final class OrderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var valuesStorage: [UUID] = []
    func append(_ id: UUID) {
        lock.lock()
        valuesStorage.append(id)
        lock.unlock()
    }
    var values: [UUID] {
        lock.lock()
        defer { lock.unlock() }
        return valuesStorage
    }
}
