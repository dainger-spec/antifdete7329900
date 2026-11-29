import Foundation
import XCTest
@testable import BrowserCore

final class VMClipboardTransferTests: XCTestCase {
    func testOnlyThePasteboardVersionSelectedByTheUserIsReadAndTransferred() throws {
        var revision = 7
        let selected = revision
        let original = try VMClipboardTransfer.selectedText(at: selected, changeCount: { revision }) { "chosen" }
        XCTAssertEqual(original, "chosen")
        XCTAssertThrowsError(try VMClipboardTransfer.selectedText(at: selected, changeCount: { revision }) {
            revision += 1
            return "later"
        }) { XCTAssertEqual($0 as? VMClipboardTransfer.Failure, .changed) }
        XCTAssertThrowsError(try VMClipboardTransfer.selectedText(at: selected, changeCount: { revision }) {
            XCTFail("A later pasteboard must not even be read")
            return "later"
        }) { XCTAssertEqual($0 as? VMClipboardTransfer.Failure, .changed) }
    }

    func testCreationMigrationDuplicationAndLaunchRequireOptIn() throws {
        var profile = VMProfile(name: "Test")
        XCTAssertFalse(profile.allowsClipboardImport)
        profile.allowsClipboardImport = true
        let data = try JSONCoding.encoder.encode(profile)
        XCTAssertTrue(try JSONCoding.decoder.decode(VMProfile.self, from: data).allowsClipboardImport)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "allowsClipboardImport")
        let old = try JSONCoding.decoder.decode(VMProfile.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(old.allowsClipboardImport)
        XCTAssertFalse(profile.duplicate(named: "Copy").allowsClipboardImport)

        let library = VMLibrary(root: FileManager.default.temporaryDirectory)
        let enabled = VMHelperRequest.run(profile: profile, library: library, hostCores: 8, texts: [:])
        let disabled = VMHelperRequest.run(profile: old, library: library, hostCores: 8, texts: [:])
        XCTAssertEqual(try VMHelperRequest.parse(enabled.line()).allowsClipboardImport, true)
        XCTAssertNil(disabled.allowsClipboardImport)
        XCTAssertNotEqual(enabled.stateStamp, disabled.stateStamp)
        XCTAssertTrue(VMGuestSettings(profile: profile).text.contains("LUMEN_CLIPBOARD_IMPORT=1\n"))
        XCTAssertFalse(VMGuestSettings(profile: old).text.contains("CLIPBOARD"))
    }

    func testOneOfferIsPrivateBoundedAndAcknowledgedOnlyByItsMachine() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let library = VMLibrary(root: root)
        let a = library.machine(for: UUID()), b = library.machine(for: UUID())
        for files in [a, b] {
            try fm.createDirectory(at: files.tools, withIntermediateDirectories: true)
            try fm.createDirectory(at: files.share, withIntermediateDirectories: true)
        }
        let first = VMClipboardTransfer(files: a), second = VMClipboardTransfer(files: b)
        let value = String(repeating: "é", count: VMClipboardTransfer.maximumBytes / 2)
        XCTAssertThrowsError(try first.send(value + "x"))
        XCTAssertThrowsError(try first.send(""))
        let offer = a.share.appendingPathComponent("lumen-clipboard")
        let external = root.appendingPathComponent("private")
        try Data("unchanged".utf8).write(to: external)
        try fm.createSymbolicLink(at: offer, withDestinationURL: external)
        let id = try first.send(value)
        XCTAssertEqual(try String(contentsOf: external, encoding: .utf8), "unchanged")
        XCTAssertEqual(try String(contentsOf: offer, encoding: .utf8), id.uuidString + "\n" + value)
        XCTAssertEqual(try fm.attributesOfItem(atPath: offer.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: b.share.path).isEmpty)
        let other = try second.send("second")
        let receipt = a.share.appendingPathComponent("lumen-clipboard-receipt")
        let forged = root.appendingPathComponent("other")
        try Data(id.uuidString.utf8).write(to: forged)
        try fm.createSymbolicLink(at: receipt, withDestinationURL: forged)
        XCTAssertFalse(first.acknowledged(id))
        try fm.removeItem(at: receipt)
        try Data(id.uuidString.utf8).write(to: receipt)
        XCTAssertTrue(first.acknowledged(id))
        XCTAssertFalse(first.acknowledged(other))
        XCTAssertFalse(second.acknowledged(id))
        try first.discard()
        XCTAssertFalse(fm.fileExists(atPath: offer.path))
        try fm.createDirectory(at: offer, withIntermediateDirectories: false)
        try first.discard()
        XCTAssertThrowsError(try first.send("next"))
        XCTAssertTrue(fm.fileExists(atPath: b.share.appendingPathComponent("lumen-clipboard").path))
    }
}
