import Foundation
import XCTest
@testable import BrowserCore

final class VMStartupCloseTests: XCTestCase {
    func testOnlyOneDeadlineAndExplicitShutdownWinsUntilConsumed() {
        var close = VMStartupClose()
        XCTAssertTrue(close.request(.sleep))
        XCTAssertFalse(close.request(.sleep))
        XCTAssertFalse(close.request(.shutDown))
        XCTAssertFalse(close.request(.sleep))
        XCTAssertEqual(close.take(), .shutDown)
        XCTAssertNil(close.take())
        XCTAssertTrue(close.request(.sleep))
        XCTAssertEqual(close.take(), .sleep)
    }

    private func withState(_ body: (VMLibrary.MachineFiles) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let files = VMLibrary.MachineFiles(directory: url)
        try Data("guest disk".utf8).write(to: files.disk)
        try Data("guest memory".utf8).write(to: files.state)
        let mark = try XCTUnwrap(VMSavedState.mark(ofDisk: files.disk))
        try VMSavedState(stamp: "settings", diskLength: mark.length, diskModified: mark.modified)
            .write(to: files.stateInfo)
        try body(files)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.disk.path))
    }

    func testCloseAndKeepDuringRejectedWakePreservesBothFilesAndReportsRetry() throws {
        try withState { files in
            let before = try [files.state, files.stateInfo, files.disk].map { try Data(contentsOf: $0) }
            var close = VMStartupClose()
            XCTAssertTrue(close.request(.sleep))
            let result = try XCTUnwrap(close.rejectedWake(files: files, stamp: "settings"))
            let line = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            let event = try XCTUnwrap(VMHelperEvent.parse(line))
            XCTAssertEqual(event.kind, .stopped)
            XCTAssertEqual(event.asleep, true)
            XCTAssertEqual(event.notWoken, VMWakeRefusal.failed.rawValue)
            XCTAssertEqual(try [files.state, files.stateInfo, files.disk].map { try Data(contentsOf: $0) }, before)
            XCTAssertNil(VMSavedState.read(from: files.stateInfo)?.refusal(stamp: "settings", disk: files.disk))
        }
    }

    func testColdFallbackAndExplicitShutdownInvalidateBeforeReusingDisk() throws {
        for shutdown in [false, true] {
            try withState { files in
                var close = VMStartupClose()
                if shutdown { XCTAssertTrue(close.request(.shutDown)) }
                let result = close.rejectedWake(files: files, stamp: "settings")
                if shutdown {
                    XCTAssertEqual(result?.kind, .stopped)
                    XCTAssertEqual(result?.asleep, false)
                    XCTAssertNil(result?.notWoken)
                } else {
                    XCTAssertNil(result)
                    XCTAssertTrue(files.hasSavedState)
                    try files.invalidateBeforeRunning()
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: files.state.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: files.stateInfo.path))
                XCTAssertEqual(try Data(contentsOf: files.disk), Data("guest disk".utf8))
            }
        }
    }

    func testNoRetryPromiseForChangedDiskSettingsOrIncompletePair() throws {
        for change in ["disk", "settings", "missing", "damaged"] {
            try withState { files in
                var close = VMStartupClose()
                XCTAssertTrue(close.request(.sleep))
                if change == "disk" { try Data("new disk contents".utf8).write(to: files.disk) }
                if change == "missing" { try FileManager.default.removeItem(at: files.state) }
                if change == "damaged" { try Data([1, 2]).write(to: files.stateInfo) }
                let result = try XCTUnwrap(close.rejectedWake(files: files, stamp: change == "settings" ? "new" : "settings"))
                XCTAssertEqual(result.kind, .stopped)
                XCTAssertEqual(result.notWoken, VMWakeRefusal.failed.rawValue)
                XCTAssertEqual(result.asleep, false)
                XCTAssertFalse(files.hasSavedState)
            }
        }
    }

    func testConfirmedStartSurvivesRequestEncodingAndLeavesDiskAlone() throws {
        try withState { files in
            var request = VMHelperRequest(mode: .run)
            XCTAssertNil(try VMHelperRequest.parse(request.line()).startAnew)
            request.startAnew = try VMConfirmedState(files)
            let decoded = try VMHelperRequest.parse(request.line())
            let confirmed = try XCTUnwrap(decoded.startAnew)
            try confirmed.verify(files)
            XCTAssertTrue(files.hasSavedState)
            try files.invalidateBeforeRunning(confirmed: confirmed)
            XCTAssertFalse(files.hasSavedState)
            XCTAssertEqual(try Data(contentsOf: files.disk), Data("guest disk".utf8))
            try files.invalidateBeforeRunning()
        }
    }

    func testReplacementAfterConfirmationAbortsWithoutTouchingEitherFile() throws {
        for replaceNote in [true, false] {
            try withState { files in
                let confirmed = try VMConfirmedState(files)
                let url = replaceNote ? files.stateInfo : files.state
                try Data("new state".utf8).write(to: url, options: .atomic)
                XCTAssertThrowsError(try files.invalidateBeforeRunning(confirmed: confirmed)) {
                    XCTAssertEqual(VMFailureKind.of($0), .stateChanged)
                }
                XCTAssertTrue(files.hasSavedState)
                XCTAssertEqual(try Data(contentsOf: url), Data("new state".utf8))
            }
        }
    }

    func testUnexpectedDirectoryStopsLaunchAndIsNeverRecursivelyRemoved() throws {
        try withState { files in
            try FileManager.default.removeItem(at: files.stateInfo)
            try FileManager.default.createDirectory(at: files.stateInfo, withIntermediateDirectories: false)
            let inside = files.stateInfo.appendingPathComponent("keep")
            try Data([42]).write(to: inside)
            XCTAssertThrowsError(try VMConfirmedState(files))
            XCTAssertThrowsError(try files.invalidateBeforeRunning())
            files.discardSavedState()
            XCTAssertEqual(try Data(contentsOf: inside), Data([42]))
        }
    }
}
