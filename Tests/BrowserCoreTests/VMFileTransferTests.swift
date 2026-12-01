#if os(macOS)
import Foundation
import XCTest
@testable import BrowserCore

final class VMFileTransferTests: XCTestCase {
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
