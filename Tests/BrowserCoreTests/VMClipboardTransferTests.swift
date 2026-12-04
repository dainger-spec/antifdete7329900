import Foundation
import XCTest
#if canImport(AppKit)
import AppKit
#endif
@testable import BrowserCore

final class VMClipboardTransferTests: XCTestCase {
    func testPauseExpiresOfferAndResumeWaitsForExplicitPasteOrNewCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = VMLibrary(root: root).machine(for: UUID())
        try FileManager.default.createDirectory(at: files.share, withIntermediateDirectories: true)
        let transfer = VMClipboardTransfer(files: files)
        var sync = VMClipboardSync(transfer: transfer)
        try sync.copy(at: 10, now: 1, changeCount: { 10 }, read: { "sample" })
        let first = try XCTUnwrap(sync.pendingID)
        try sync.retireOffer(for: 10, now: 11)
        XCTAssertNil(sync.pendingID)
        XCTAssertFalse(sync.needsText(at: 10))
        sync.retryExpiredOffer(at: 10)
        try sync.copy(at: 10, now: 15, changeCount: { 10 }, read: { "sample" })
        XCTAssertNotEqual(try XCTUnwrap(sync.pendingID), first)
        try sync.retireOffer(for: 11, now: 16)
        XCTAssertNil(sync.pendingID)
        XCTAssertTrue(sync.needsText(at: 11))
        try transfer.discard()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: files.share.path).isEmpty)
    }

    func testOnlyAStablePasteboardRevisionIsReadAndTransferred() throws {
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

    func testClipboardChoiceSurvivesDuplicationAndLaunch() throws {
        var profile = VMProfile(name: "Test")
        XCTAssertFalse(profile.sharesClipboard)
        profile.sharesClipboard = true
        let data = try JSONCoding.encoder.encode(profile)
        XCTAssertTrue(try JSONCoding.decoder.decode(VMProfile.self, from: data).sharesClipboard)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "sharesClipboard")
        legacy["allowsClipboardImport"] = true // An earlier per-click grant is not an automatic grant.
        let old = try JSONCoding.decoder.decode(VMProfile.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(old.sharesClipboard)
        let copy = profile.duplicate(named: "Copy")
        XCTAssertTrue(copy.sharesClipboard)
        XCTAssertFalse(copy.transfersFiles)
        XCTAssertFalse(old.duplicate(named: "Old Copy").sharesClipboard)

        let library = VMLibrary(root: FileManager.default.temporaryDirectory)
        let enabled = VMHelperRequest.run(profile: copy, library: library, hostCores: 8, texts: [:])
        let disabled = VMHelperRequest.run(profile: old, library: library, hostCores: 8, texts: [:])
        XCTAssertEqual(try VMHelperRequest.parse(enabled.line()).sharesClipboard, true)
        XCTAssertNil(disabled.sharesClipboard)
        XCTAssertNotEqual(enabled.stateStamp, disabled.stateStamp)
        XCTAssertTrue(VMGuestSettings(profile: profile).text.contains("LUMEN_CLIPBOARD_IMPORT=1\n"))
        XCTAssertTrue(VMGuestSettings(profile: profile).text.contains("LUMEN_CLIPBOARD_SYNC=1\n"))
        XCTAssertFalse(VMGuestSettings(profile: old).text.contains("CLIPBOARD"))
    }

    func testAutomaticSyncCoalescesEditsAndCleansUpAfterReceiptOrTimeout() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let files = VMLibrary(root: root).machine(for: UUID())
        try fm.createDirectory(at: files.share, withIntermediateDirectories: true)
        let transfer = VMClipboardTransfer(files: files)
        var sync = VMClipboardSync(transfer: transfer)
        let offer = files.share.appendingPathComponent("lumen-clipboard")
        let receipt = files.share.appendingPathComponent("lumen-clipboard-receipt")

        try sync.copy(at: 4, now: 1, changeCount: { 4 }, read: { "first" })
        let oldID = try String(contentsOf: offer, encoding: .utf8).prefix(36)
        try sync.retireOffer(for: 5, now: 2)
        try sync.copy(at: 5, now: 2, changeCount: { 5 }, read: { "вторая строка\n🙂" })
        let current = try String(contentsOf: offer, encoding: .utf8)
        XCTAssertTrue(current.hasSuffix("\nвторая строка\n🙂"))
        try Data(oldID.utf8).write(to: receipt)
        try sync.retireOffer(for: 5, now: 3)
        XCTAssertTrue(fm.fileExists(atPath: offer.path))
        try Data(current.prefix(36).utf8).write(to: receipt)
        try sync.retireOffer(for: 5, now: 4)
        XCTAssertFalse(fm.fileExists(atPath: offer.path))
        try sync.copy(at: 5, now: 5, changeCount: { 5 }, read: { XCTFail("Guest-local copies must survive"); return nil })

        try sync.copy(at: 6, now: 6, changeCount: { 7 }, read: { XCTFail("Revision changed"); return nil })
        XCTAssertTrue(sync.needsText(at: 7))
        try sync.copy(at: 7, now: 7, changeCount: { 7 }, read: { "third" })
        try sync.retireOffer(for: 7, now: 18)
        XCTAssertFalse(fm.fileExists(atPath: offer.path))
        XCTAssertFalse(sync.needsText(at: 7), "Idle polling must leave expired text off the share")
        sync.retryExpiredOffer(at: 7)
        try sync.copy(at: 7, now: 18, changeCount: { 7 }, read: { "third" })
        let retried = try XCTUnwrap(sync.pendingID)
        try Data(retried.uuidString.utf8).write(to: receipt)
        try sync.retireOffer(for: 7, now: 18.5)
        XCTAssertNil(sync.pendingID)
        sync.retryExpiredOffer(at: 7)
        XCTAssertFalse(sync.needsText(at: 7), "After receipt, paste may use a subsequent guest-local copy")
        try sync.copy(at: 8, now: 19, changeCount: { 8 }, read: { nil })
        XCTAssertFalse(sync.needsText(at: 8))
        try sync.copy(at: 9, now: 20, changeCount: { 9 }, read: { String(repeating: "x", count: VMClipboardTransfer.maximumBytes + 1) })
        XCTAssertFalse(fm.fileExists(atPath: offer.path))
    }

    #if canImport(AppKit)
    /// Run the shipped guest observer with a private macOS pasteboard. JXA bridges NSUInteger
    /// values differently from Swift, so the live runtime matters here.
    func testGuestObserverExportsNewPlainTextAndSkipsMarkedCopies() throws {
        let files = VMLibrary.MachineFiles(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let fm = FileManager.default
        try fm.createDirectory(at: files.share, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: files.directory) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/VMGuest/lumen-guest.sh")
        let shell = try String(contentsOf: source, encoding: .utf8)
        let start = try XCTUnwrap(shell.range(of: "<<'LUMEN_CLIPBOARD_JS'\n")).upperBound
        let end = try XCTUnwrap(shell[start...].range(of: "\nLUMEN_CLIPBOARD_JS")).lowerBound
        let observer = String(shell[start..<end]).replacingOccurrences(of: "$.NSPasteboard.generalPasteboard",
                                                                      with: "$.NSPasteboard.pasteboardWithName($(args[2]))")
        let script = files.directory.appendingPathComponent("observer.js")
        try Data(observer.utf8).write(to: script)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let transfer = VMClipboardTransfer(files: files)
        let session = UUID()
        try transfer.enableGuestCopies(session: session)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        child.arguments = ["-l", "JavaScript", script.path, files.share.path,
                           String(ProcessInfo.processInfo.processIdentifier), board.name.rawValue]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }

        let text = "Гость → Mac\nsecond line"
        let limit = Date().addingTimeInterval(8)
        var received: String?
        repeat {
            board.clearContents()
            XCTAssertTrue(board.setString(text, forType: .string))
            Thread.sleep(forTimeInterval: 0.35)
            received = transfer.takeGuestCopy(session: session)
        } while received == nil && child.isRunning && Date() < limit
        XCTAssertEqual(received, text)
        for type in ["io.lumenbrowser.vm-clipboard-origin", "org.nspasteboard.ConcealedType",
                     "org.nspasteboard.TransientType", "public.file-url"] {
            let item = NSPasteboardItem()
            item.setString("skip", forType: .string)
            item.setString("marked", forType: .init(type))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
            Thread.sleep(forTimeInterval: 0.45)
            XCTAssertNil(transfer.takeGuestCopy(session: session), type)
        }
        XCTAssertTrue(child.isRunning)
    }
    #endif

    func testGuestCopiesBelongToOneSessionAndAreConsumedOnlyOnce() throws {
        let fm = FileManager.default
        let files = VMLibrary.MachineFiles(directory: fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try fm.createDirectory(at: files.share, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: files.directory) }
        let transfer = VMClipboardTransfer(files: files)
        let grant = files.share.appendingPathComponent("lumen-clipboard-session")
        let offer = files.share.appendingPathComponent("lumen-clipboard-from-guest")
        let session = UUID()
        try transfer.enableGuestCopies(session: session)
        XCTAssertEqual(try String(contentsOf: grant, encoding: .utf8), session.uuidString)

        func send(_ text: String, from id: UUID) throws {
            try Data((id.uuidString + "\n" + text).utf8).write(to: offer, options: .atomic)
        }
        let text = "Первая строка\n第二行 🌓\n"
        try send(text, from: UUID())
        XCTAssertNil(transfer.takeGuestCopy(session: session))
        try send(text, from: session)
        XCTAssertEqual(transfer.takeGuestCopy(session: session), text)
        XCTAssertNil(transfer.takeGuestCopy(session: session))
        try send("", from: session)
        XCTAssertNil(transfer.takeGuestCopy(session: session))
        try send(String(repeating: "я", count: VMClipboardTransfer.maximumBytes / 2 + 1), from: session)
        XCTAssertNil(transfer.takeGuestCopy(session: session))
        try Data([0xFF]).write(to: offer)
        XCTAssertNil(transfer.takeGuestCopy(session: session))
        let target = files.directory.appendingPathComponent("outside-share")
        try Data("untouched".utf8).write(to: target)
        try fm.createSymbolicLink(at: offer, withDestinationURL: target)
        XCTAssertNil(transfer.takeGuestCopy(session: session))
        try transfer.discard()
        XCTAssertFalse(fm.fileExists(atPath: offer.path))
        XCTAssertFalse(fm.fileExists(atPath: grant.path))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "untouched")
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
