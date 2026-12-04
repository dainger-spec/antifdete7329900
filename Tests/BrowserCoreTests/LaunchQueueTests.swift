import XCTest
@testable import BrowserCore

final class LaunchQueueTests: XCTestCase {
    func testClosingOneWindowDoesNotClearFailuresOrReviveOnIndependentLaunch() {
        let a = UUID(), b = UUID(), c = UUID()
        var batch = LaunchQueue.Selection()
        batch.append([a,b,c])
        for id in [a,b,c] {
            XCTAssertTrue(batch.start(id, available: true))
            batch.finish(id, window: id != c, running: id != c)
        }
        XCTAssertTrue(batch.markClosed(except: [b]))
        XCTAssertEqual(batch.matching(.opened), [b])
        XCTAssertEqual(batch.matching(.closed), [a])
        XCTAssertFalse(batch.markClosed(except: [a,b]))
        batch.retryFailures()
        XCTAssertEqual(batch.matching(.waiting), [c])
        batch.append([a])
        XCTAssertEqual(batch.matching(.waiting), [a,c])
    }

    /// What a run of the queue did: the order profiles were started in, and the most that were
    /// started at a time with their window not up yet.
    @MainActor
    private final class Record {
        var started: [Int] = []
        var starting = 0
        var most = 0
        var up: [Int] = []
    }

    /// Windows that come up after different times: never more than four starting at a time, four
    /// at the start, every profile started in its order and waited for.
    @MainActor
    func testAtMostFourStartAtATime() async {
        let record = Record()
        await LaunchQueue.run(Array(0..<11), start: { id in
            record.started.append(id)
            record.starting += 1
            record.most = max(record.most, record.starting)
        }, windowUp: { id in
            try? await Task.sleep(nanoseconds: UInt64(5 + (id * 7) % 4 * 6) * 1_000_000)
            record.starting -= 1
            record.up.append(id)
        })
        XCTAssertEqual(record.started, Array(0..<11))
        XCTAssertEqual(record.most, LaunchQueue.atOnce)
        XCTAssertEqual(record.up.sorted(), Array(0..<11))
        XCTAssertEqual(record.starting, 0)
    }

    /// One at a time is one after the other: each started once the one before it is up.
    @MainActor
    func testOneAtATimeWaitsForEachWindow() async {
        let record = Record()
        await LaunchQueue.run(Array(0..<5), atOnce: 1, start: { id in
            XCTAssertEqual(record.up, Array(0..<id), "started before the window before it was up")
            record.started.append(id)
        }, windowUp: { id in
            try? await Task.sleep(nanoseconds: 2_000_000)
            record.up.append(id)
        })
        XCTAssertEqual(record.started, Array(0..<5))
    }

    /// Nothing more is started once the queue is told to stop (the vault locked meanwhile) — not even
    /// one already queued when the answer changed; those started are still waited for. (The first
    /// version asked only as each was queued, and started a seventh and an eighth here: CI run 499.)
    @MainActor
    func testStopsStartingWhenToldTo() async {
        let record = Record()
        await LaunchQueue.run(Array(0..<10), goesOn: { record.started.count < 6 }, start: { id in
            record.started.append(id)
        }, windowUp: { id in
            try? await Task.sleep(nanoseconds: 1_000_000)
            record.up.append(id)
        })
        XCTAssertEqual(record.started, Array(0..<6))
        XCTAssertEqual(record.up.sorted(), Array(0..<6))
    }
}

extension LaunchQueueTests {
    func testSelectionStopsWaitingOnlyAndSeparatesRetryFromResume() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
        var batch = LaunchQueue.Selection()
        batch.append([a,b,c,d,a])
        XCTAssertTrue(batch.start(a, available: true))
        XCTAssertTrue(batch.start(b, available: true))
        XCTAssertFalse(batch.start(c, available: false))
        batch.append([a,b,e])
        XCTAssertEqual(batch.ids, [a,b,c,d,e])
        batch.stopWaiting()
        XCTAssertFalse(batch.start(d, available: true))
        XCTAssertTrue(batch.active)
        batch.finish(a, window: true, running: true)
        batch.finish(b, window: false, running: false)
        XCTAssertFalse(batch.active)
        batch.retryFailures()
        XCTAssertEqual(batch.matching(.waiting), [b])
        XCTAssertEqual(batch.matching(.skipped), [c])
        XCTAssertEqual(batch.matching(.opened), [a])
        batch.resumeCancelled()
        XCTAssertEqual(batch.matching(.waiting), [b,d,e])
    }

    func testSlowWindowIsNeverStartedTwiceAndMayReportLate() {
        let id = UUID()
        var batch = LaunchQueue.Selection()
        batch.append([id])
        XCTAssertTrue(batch.start(id, available: true))
        batch.finish(id, window: false, running: true)
        batch.retryFailures()
        XCTAssertEqual(batch.states[id], .unconfirmed)
        batch.finish(id, window: true, running: true)
        XCTAssertEqual(batch.states[id], .opened)
        batch.finish(id, window: false, running: false)
        XCTAssertEqual(batch.states[id], .opened)
    }

    @MainActor
    func testShortTimeoutAndCancellationDoNotEndOtherWindowWaits() async {
        let id = UUID(), waits = ProfileWindowWaiters()
        let long = Task { await waits.wait(for: id, seconds: 3) }
        let cancelled = Task { await waits.wait(for: id, seconds: 3) }
        let short = await waits.wait(for: id, seconds: 0.04)
        XCTAssertFalse(short)
        cancelled.cancel()
        let cancelledResult = await cancelled.value
        XCTAssertFalse(cancelledResult)
        waits.finish(id, up: true)
        let result = await long.value
        XCTAssertTrue(result)
    }

    @MainActor
    func testOldLaunchTimeoutCannotFailNextWindow() async throws {
        let id = UUID(), waits = ProfileWindowWaiters()
        let first = Task { await waits.wait(for: id, seconds: 0.12) }
        try await Task.sleep(for: .milliseconds(20))
        waits.finish(id, up: true)
        let opened = await first.value
        XCTAssertTrue(opened)
        let second = Task { await waits.wait(for: id, seconds: 3) }
        try await Task.sleep(for: .milliseconds(180))
        waits.finish(id, up: true)
        let reopened = await second.value
        XCTAssertTrue(reopened)
    }
}
