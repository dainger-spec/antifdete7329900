import XCTest
@testable import BrowserCore

final class OpenTabsAutosaveTests: XCTestCase {
    private final class Writes: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        var selections: [Int] { lock.withLock { values } }
        func record(_ tabs: OpenTabs) {
            XCTAssertFalse(Thread.isMainThread)
            lock.withLock { values.append(tabs.windows.first?.selected ?? -1) }
        }
    }

    private static func tabs(_ selected: Int) -> OpenTabs {
        OpenTabs(windows: [.init(tabs: (0..<4).map { URL(string: "https://example.org/\($0)")! }, selected: selected)])
    }

    @MainActor private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for a tab write")
    }

    @MainActor func testBurstSamplesOnceAndSkipsUnchangedOrUnavailableLayout() async throws {
        let writes = Writes()
        let writer = OpenTabsAutosave(delay: .milliseconds(15), write: { writes.record($0) }, failed: { XCTFail("\($0)") })
        var reads = 0
        for index in 0..<100 {
            writer.request { reads += 1; return Self.tabs(index % 4) }
        }
        try await until { writes.selections == [3] }
        XCTAssertEqual(reads, 1)
        writer.request { reads += 1; return Self.tabs(3) }
        try await until { reads == 2 }
        writer.request { reads += 1; return nil }
        try await until { reads == 3 }
        await writer.finish(with: nil)
        XCTAssertEqual(writes.selections, [3])
    }

    @MainActor func testOpeningProtectsSavedStripUntilPagesAppearThenAllowsExplicitClearing() async throws {
        let writes = Writes()
        let writer = OpenTabsAutosave(delay: .milliseconds(5), write: { writes.record($0) }, failed: { XCTFail("\($0)") })
        var reads = 0
        writer.opening(Self.tabs(2))
        writer.request { reads += 1; return OpenTabs(windows: []) }
        try await until { reads == 1 }
        writer.request { reads += 1; return Self.tabs(2) }
        try await until { reads == 2 }
        XCTAssertEqual(writes.selections, [])
        writer.request { OpenTabs(windows: []) }
        try await until { writes.selections == [-1] }
        await writer.finish(with: nil)
    }

    @MainActor func testStopDrainsBlockedWriteAndDiscardsPendingAndLateNotifications() async throws {
        let writes = Writes()
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let writer = OpenTabsAutosave(delay: .milliseconds(5), write: { tabs in
            if tabs.windows.first?.selected == 0 {
                entered.signal()
                XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
            }
            writes.record(tabs)
        }, failed: { XCTFail("\($0)") })
        writer.request {
            // Simulate a notification delivered inside the window read.
            writer.request { Self.tabs(1) }
            return Self.tabs(0)
        }
        try await until { entered.wait(timeout: .now()) == .success }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(writes.selections, [])
        let stop = Task { await writer.finish(with: Self.tabs(2)) }
        try await Task.sleep(for: .milliseconds(30))
        gate.signal()
        let saved = await stop.value
        XCTAssertTrue(saved)
        writer.request { Self.tabs(3) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(writes.selections, [0, 2])
    }

    @MainActor func testFailureRetriesLatestSelectionWithoutAnotherNotification() async throws {
        let writes = Writes()
        var current = 1
        var errors = 0
        let writer = OpenTabsAutosave(delay: .milliseconds(5), retry: .milliseconds(15), write: { tabs in
            writes.record(tabs)
            if tabs.windows.first?.selected == 1 { throw CocoaError(.fileWriteOutOfSpace) }
        }, failed: { _ in errors += 1; current = 2 })
        writer.request { Self.tabs(current) }
        try await until { writes.selections == [1, 2] }
        await writer.finish(with: nil)
        XCTAssertEqual(errors, 1)
    }

    @MainActor func testRetryWhenSelectionReturnsToLastConfirmedValue() async throws {
        let writes = Writes()
        var current = 1
        var samples = 0
        let writer = OpenTabsAutosave(delay: .milliseconds(5), retry: .milliseconds(10), write: { tabs in
            // Model a replacement that became visible before the writer reported failure.
            writes.record(tabs)
            if tabs.windows.first?.selected == 1 { throw CocoaError(.fileWriteUnknown) }
        }, failed: { _ in current = 0 })
        writer.opening(Self.tabs(0))
        writer.request { samples += 1; return Self.tabs(current) }
        try await until { samples >= 2 }
        await writer.finish(with: nil)
        XCTAssertEqual(writes.selections, [1, 0])
    }

    @MainActor func testStopReportsFailedClearAndDoesNotHideAnOutstandingFailure() async throws {
        for final in [nil, OpenTabs(windows: [])] {
            var failures = 0
            let writer = OpenTabsAutosave(delay: .milliseconds(5), retry: .seconds(60),
                write: { _ in throw CocoaError(.fileWriteNoPermission) }, failed: { _ in failures += 1 })
            if final == nil {
                writer.request { Self.tabs(1) }
                try await until { failures == 1 }
            }
            let saved = await writer.finish(with: final)
            XCTAssertFalse(saved)
            XCTAssertEqual(failures, 1)
        }
    }

    @MainActor func testOptOutAtStopForgetsAndCancelsScheduledSample() async throws {
        let writes = Writes()
        let writer = OpenTabsAutosave(write: { writes.record($0) }, failed: { XCTFail("\($0)") })
        writer.request { XCTFail("Read after stop"); return Self.tabs(1) }
        await writer.finish(with: OpenTabs(windows: []))
        XCTAssertEqual(writes.selections, [-1])
    }
}
