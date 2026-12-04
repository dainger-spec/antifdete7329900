import Foundation
import XCTest
@testable import BrowserCore

final class VMGuestUsageTests: XCTestCase {
    func testOnlyMatchingBoundedNumbers() throws {
        let value = try XCTUnwrap(VMGuestUsage("abc 0 0 8192 4096\n", request: "abc"))
        XCTAssertEqual(value.cpuPercent, 0)
        XCTAssertEqual(value.wired, 8192)
        XCTAssertNotNil(VMGuestUsage("abc 100 0 0 0", request: "abc"))
        for text in ["previous 12 1 2 3", "abc 101 1 2 3", "abc -1 1 2 3", "abc 12 0 0",
                     "abc 12 1 2 3 4", "abc 12 18446744073709551615 1 2", "abc 12 +1 2 3"] {
            XCTAssertNil(VMGuestUsage(text, request: "abc"))
        }
    }

    func testRoundTripIgnoresOldReplyAndRejectsCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = VMLibrary.MachineFiles(directory: root)
        try FileManager.default.createDirectory(at: files.share, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = files.share.appendingPathComponent("lumen-usage-request")
        let reply = files.share.appendingPathComponent("lumen-usage")
        try Data("old 91 1 2 3".utf8).write(to: reply)
        let task = Task { try await VMGuestUsage.sample(files) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: request.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let id = try String(contentsOf: request, encoding: .utf8)
        XCTAssertEqual(id.count, 32)
        // A busy guest can miss the previous seven-second deadline during sign-in.
        try await Task.sleep(for: .seconds(8))
        try Data("\(id) 38 1 2 3".utf8).write(to: reply, options: .atomic)
        let result = try await task.value
        XCTAssertEqual(result?.cpuPercent, 38)
        let cancelled = Task { try await VMGuestUsage.sample(files) }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Returned a sample after cancellation") }
        catch is CancellationError {}
    }
}
