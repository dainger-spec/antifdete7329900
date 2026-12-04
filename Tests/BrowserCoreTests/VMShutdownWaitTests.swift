import XCTest
@testable import BrowserCore

final class VMShutdownWaitTests: XCTestCase {
    @MainActor private final class Library {
        var busy = true
        var returned = 0
    }

    @MainActor func testLastExitWakesEveryoneEvenAfterCallerCancellation() async throws {
        let wait = VMShutdownWait()
        let library = Library()
        let tasks = (0..<2).map { _ in
            Task { @MainActor in
                await wait.wait(upTo: .seconds(3)) { library.busy }
                library.returned += 1
            }
        }
        tasks[0].cancel()
        try await Task.sleep(for: .milliseconds(25))
        wait.finished()
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(library.returned, 0)
        library.busy = false
        let start = ContinuousClock.now
        wait.finished()
        for task in tasks { await task.value }
        XCTAssertEqual(library.returned, 2)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }

    @MainActor func testNoHelperAndDeadline() async {
        let wait = VMShutdownWait()
        let start = ContinuousClock.now
        await wait.wait(upTo: .seconds(3)) { false }
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        let deadline = ContinuousClock.now
        await wait.wait(upTo: .milliseconds(25)) { true }
        XCTAssertGreaterThanOrEqual(deadline.duration(to: .now), .milliseconds(25))
        wait.finished()
    }
}

extension VMShutdownWaitTests {
    @MainActor func testOnlyFreshWritesExtendTheirOwnGuestAndNeverPastLimit() async {
        let start = ContinuousClock.now
        let writer = VMStateWriteWatch(), stalled = VMStateWriteWatch()
        let first = VMStateWriteWatch.Mark(bytes: 4096, modified: .distantFuture)
        let overwrite = VMStateWriteWatch.Mark(bytes: 4096, modified: .distantPast)
        let larger = VMStateWriteWatch.Mark(bytes: 8192, modified: .distantPast)
        for watch in [writer, stalled] {
            watch.record(first, at: start + .seconds(55))
            watch.record(first, at: start + .seconds(71))
            XCTAssertFalse(watch.stillWriting(since: start, now: start + .seconds(75)))
        }
        writer.record(overwrite, at: start + .seconds(72))
        XCTAssertTrue(writer.stillWriting(since: start, now: start + .seconds(75)))
        XCTAssertFalse(stalled.stillWriting(since: start, now: start + .seconds(75)))
        writer.record(overwrite, at: start + .seconds(98))
        XCTAssertFalse(writer.stillWriting(since: start, now: start + .seconds(102)))
        writer.record(larger, at: start + .seconds(231))
        XCTAssertTrue(writer.stillWriting(since: start, now: start + .seconds(239)))
        XCTAssertFalse(writer.stillWriting(since: start, now: start + .seconds(240)))
    }

    @MainActor func testNewStateCountsButDeletedEmptyOrLinkedStateDoesNot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("state")
        let link = directory.appendingPathComponent("alias")
        let start = ContinuousClock.now
        let watch = VMStateWriteWatch()
        watch.record(VMStateWriteWatch.Mark.read(file), at: start + .seconds(40))
        try Data().write(to: file)
        XCTAssertNil(VMStateWriteWatch.Mark.read(file))
        try Data([1, 2]).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(VMStateWriteWatch.Mark.read(link))
        watch.record(VMStateWriteWatch.Mark.read(file), at: start + .seconds(66))
        XCTAssertTrue(watch.stillWriting(since: start, now: start + .seconds(75)))
        try FileManager.default.removeItem(at: file)
        watch.record(VMStateWriteWatch.Mark.read(file), at: start + .seconds(76))
        XCTAssertFalse(watch.stillWriting(since: start, now: start + .seconds(77)))
    }
}
