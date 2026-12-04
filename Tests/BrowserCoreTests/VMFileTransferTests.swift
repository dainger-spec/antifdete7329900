#if os(macOS)
import Foundation
import XCTest
@testable import BrowserCore

final class VMFileTransferTests: XCTestCase {
    func testCancelLargeCopyThenRetryWithoutReplacingExistingFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = root.appendingPathComponent("guest")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "Отчёт 🌙.dat"
        let source = root.appendingPathComponent(name)
        let bytes = Data(repeating: 91, count: 16 * 1024 * 1024 + 17)
        try bytes.write(to: source)
        try Data([7]).write(to: target.appendingPathComponent(name))
        var partial = false
        XCTAssertThrowsError(try VMFileTransfer.copy(source, to: target, name: name, fromGuest: false) { done, total in
            if done > 0 && done < total { partial = true; throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(partial)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [name])
        var last: Int64 = -1
        let result = try VMFileTransfer.copy(source, to: target, name: name, fromGuest: false) { done, total in
            XCTAssertGreaterThanOrEqual(done, last)
            XCTAssertEqual(total, Int64(bytes.count))
            last = done
        }
        XCTAssertEqual(last, Int64(bytes.count))
        XCTAssertEqual(result.lastPathComponent, "Отчёт 🌙 (2).dat")
        XCTAssertEqual(try Data(contentsOf: result), bytes)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(name)), Data([7]))
    }

    func testEmptyFileAndSourceChangedDuringCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("input")
        try Data().write(to: source)
        let empty = try VMFileTransfer.copy(source, to: root, name: "empty", fromGuest: false) { _, _ in }
        XCTAssertEqual(try Data(contentsOf: empty), Data())
        try Data(repeating: 1, count: 3 * 1024 * 1024).write(to: source)
        XCTAssertThrowsError(try VMFileTransfer.copy(source, to: root, name: "changed", fromGuest: false) { done, total in
            if done > 0 && done < total { try Data([1]).write(to: source) }
        })
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: root.path)), ["input", "empty"])
    }

    func testBatchRetryUsesPositionsAndKeepsEarlierDeliveriesOnCancel() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = root.appendingPathComponent("guest")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        try Data([1]).write(to: first)
        let progress = Progress.discreteProgress(totalUnitCount: 300)
        var batch = VMFileTransfer.Batch()
        batch.send(first, to: target, name: "one.txt", progress: progress)
        batch.send(second, to: target, name: "one.txt", progress: progress)
        XCTAssertEqual(progress.completedUnitCount, 200)
        progress.cancel()
        batch.send(first, to: target, name: "cancelled", progress: progress) { XCTFail("Prepared after cancel") }
        XCTAssertEqual(batch.sent, 1)
        XCTAssertEqual(batch.failed, [1])
        XCTAssertEqual(batch.errors.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["one.txt"])
        try Data([2]).write(to: second)
        var retry = VMFileTransfer.Batch()
        for (index, file) in [first, second].enumerated() where batch.failed.contains(index) {
            retry.send(file, to: target, name: "one.txt", progress: Progress.discreteProgress(totalUnitCount: 100))
        }
        XCTAssertEqual(retry.sent, 1)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("one.txt")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("one (2).txt")), Data([2]))
    }

    func testBothDirectionsKeepBytesAndExistingNames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = VMLibrary.MachineFiles(directory: root)
        let desktop = root.appendingPathComponent("Desktop")
        for folder in [desktop, files.filesToGuest, files.filesFromGuest] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let name = "Зима 🌙 09:10:11.png"
        let data = Data((0...255).map(UInt8.init))
        let source = desktop.appendingPathComponent(name)
        try data.write(to: source)
        let delivered = try VMFileTransfer.copy(source, to: files.filesToGuest, name: name, fromGuest: false)
        XCTAssertEqual(try Data(contentsOf: delivered), data)
        try FileManager.default.copyItem(at: delivered, to: files.filesFromGuest.appendingPathComponent(name))
        XCTAssertEqual(try VMFileTransfer.outgoingFiles(in: files.filesFromGuest).map(\.lastPathComponent), [name])
        let received = try VMFileTransfer.copy(files.filesFromGuest.appendingPathComponent(name), to: desktop, name: name, fromGuest: true)
        XCTAssertEqual(received.lastPathComponent, "Зима 🌙 09:10:11 (2).png")
        XCTAssertEqual(try Data(contentsOf: received), data)
        XCTAssertEqual(try Data(contentsOf: source), data)
        XCTAssertGreaterThan(getxattr(received.path, "com.apple.quarantine", nil, 0, 0, 0), 0)
        XCTAssertThrowsError(try VMFileTransfer.copy(source, to: desktop, name: name, fromGuest: true, unique: false))
    }

    func testOnlyNamedRegularFilesAreExported() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample.txt")
        try Data("test".utf8).write(to: file)
        for bad in ["../escape", "/outside", ".hidden", "two\nlines"] {
            XCTAssertThrowsError(try VMFileTransfer.copy(file, to: root, name: bad, fromGuest: true))
        }
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try VMFileTransfer.copy(link, to: root, name: "copy", fromGuest: true))
        XCTAssertThrowsError(try VMFileTransfer.copy(root, to: root, name: "copy", fromGuest: true))
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("another"))
        XCTAssertThrowsError(try VMFileTransfer.copy(file, to: root, name: "copy", fromGuest: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("copy").path))
    }

    func testParkingHidesFilesAndReplacedFoldersAreNeverFollowed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = VMLibrary.MachineFiles(directory: root.appendingPathComponent("vm"))
        let outside = root.appendingPathComponent("outside")
        let manager = FileManager.default
        for folder in [files.share, outside] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? manager.removeItem(at: root) }
        try VMFileTransfer.configure(files, enabled: true)
        let item = files.filesFromGuest.appendingPathComponent("sample.txt")
        try Data("sample".utf8).write(to: item)
        XCTAssertEqual(try VMFileTransfer.outgoingFiles(in: files.filesFromGuest), [item])
        try VMFileTransfer.configure(files, enabled: false)
        XCTAssertFalse(manager.fileExists(atPath: files.filesFromGuest.path))
        try VMFileTransfer.configure(files, enabled: false)
        try VMFileTransfer.configure(files, enabled: true)
        XCTAssertEqual(try Data(contentsOf: item), Data("sample".utf8))

        let secret = outside.appendingPathComponent("sample.txt")
        try Data("outside".utf8).write(to: secret)
        try manager.removeItem(at: files.filesFromGuest)
        try manager.createSymbolicLink(at: files.filesFromGuest, withDestinationURL: outside)
        XCTAssertThrowsError(try VMFileTransfer.outgoingFiles(in: files.filesFromGuest))
        XCTAssertThrowsError(try VMFileTransfer.copy(item, to: root, name: "copy", fromGuest: true))
        try manager.removeItem(at: files.filesToGuest)
        try manager.createSymbolicLink(at: files.filesToGuest, withDestinationURL: outside)
        XCTAssertThrowsError(try VMFileTransfer.copy(secret, to: files.filesToGuest, name: "copy", fromGuest: false))
        XCTAssertFalse(manager.fileExists(atPath: outside.appendingPathComponent("copy").path))
        try VMFileTransfer.configure(files, enabled: false)
        try VMFileTransfer.configure(files, enabled: true)
        XCTAssertEqual(try VMFileTransfer.outgoingFiles(in: files.filesFromGuest), [])
        XCTAssertNoThrow(try VMFileTransfer.copy(secret, to: files.filesToGuest, name: "local-copy", fromGuest: false))
        XCTAssertFalse(manager.fileExists(atPath: outside.appendingPathComponent("local-copy").path))
    }

    func testOptInIsLocalToOneMachineAndChangesWakeCompatibility() throws {
        let root = FileManager.default.temporaryDirectory
        let library = VMLibrary(root: root)
        var profile = VMProfile(name: "Mac")
        let make = { (profile: VMProfile) in VMHelperRequest.run(profile: profile, library: library, hostCores: 8, texts: [:]) }
        let off = make(profile)
        XCTAssertNil(off.transfersFiles)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        old.removeValue(forKey: "transfersFiles")
        XCTAssertFalse(try JSONDecoder().decode(VMProfile.self, from: JSONSerialization.data(withJSONObject: old)).transfersFiles)
        profile.transfersFiles = true
        let on = make(profile)
        XCTAssertEqual(on.transfersFiles, true)
        XCTAssertNotEqual(on.stateStamp, off.stateStamp)
        let copy = profile.duplicate(named: "Another Mac")
        XCTAssertEqual(make(copy).transfersFiles, true)
        XCTAssertFalse(copy.sharesClipboard)
        XCTAssertNotEqual(library.machine(for: copy.id).filesToGuest, library.machine(for: profile.id).filesToGuest)
        XCTAssertNotEqual(library.machine(for: copy.id).filesFromGuest, library.machine(for: profile.id).filesFromGuest)
        profile.sharesClipboard = true
        let both = profile.duplicate(named: "Both")
        XCTAssertTrue(both.sharesClipboard && both.transfersFiles)
    }
}
#endif
