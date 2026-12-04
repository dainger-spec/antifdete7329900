import BrowserCore
import Foundation
import XCTest
@testable import UpdateInstaller

/// The installer on real bundles (macOS): apps made here, signed ad hoc with `codesign`, zipped with
/// `ditto`, their zips signed with Ed25519 — and the installer run on them as the helper runs it,
/// with LaunchServices and the process list stood in for.
final class InstallerTests: XCTestCase {
    var root: URL!
    var staging: URL!
    var installed: URL!
    var key: (privateKey: Data, publicKey: Data)!
    let identifier = "dev.local.PrivacyBrowserUpdateTest"
    let start = Date(timeIntervalSince1970: 1_900_000_000)

    /// What the stand-ins saw.
    var launched: [URL] = []
    var beforeLaunch: ((URL) throws -> Void)?
    var launchFails = false
    var processLists: [[BundleProcess]] = []
    /// The bundles the installer looked for processes in, in order.
    var askedAbout: [URL] = []
    var clock: Date!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-installer-\(UUID().uuidString)")
        staging = root.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        key = UpdateSigner.newKey()
        clock = start
        installed = try makeApp(at: root.appendingPathComponent("Applications/PrivacyBrowser.app"), version: "0.1.0", build: "1")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Making apps

    private func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw NSError(domain: tool, code: Int(process.terminationStatus)) }
    }

    /// An app bundle: an executable (a copy of /usr/bin/true), an Info.plist with the update keys,
    /// signed ad hoc — unless `signed` is false.
    @discardableResult
    private func makeApp(at url: URL, version: String, build: String, identifier: String? = nil, signed: Bool = true,
                         keys: [String: String]? = nil) throws -> URL {
        let macOS = url.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appendingPathComponent("PrivacyBrowser"))
        let info: [String: Any] = [
            "CFBundleIdentifier": identifier ?? self.identifier,
            "CFBundleExecutable": "PrivacyBrowser",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "PBUpdatePublicKeys": keys ?? [UpdateKeys.keyID(of: key.publicKey): key.publicKey.base64EncodedString()],
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        if signed { try run("/usr/bin/codesign", ["--force", "--sign", "-", url.path]) }
        return url
    }

    /// A release: the app zipped as `ditto -c -k --keepParent` makes it, its item signed with
    /// `privateKey` (the test key), and the request for it in the staging folder.
    @discardableResult
    private func stage(version: String = "0.2.0", build: String = "2", appBuild: String? = nil, identifier: String? = nil,
                       signed: Bool = true, privateKey: Data? = nil, appPath: String? = nil,
                       requestedAt: Date? = nil) throws -> AppcastItem {
        let made = root.appendingPathComponent("made-\(UUID().uuidString)/PrivacyBrowser.app")
        try makeApp(at: made, version: version, build: appBuild ?? build, identifier: identifier, signed: signed)
        let archive = staging.appendingPathComponent("PrivacyBrowser-\(build).zip")
        try? FileManager.default.removeItem(at: archive)
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", made.path, archive.path])
        let item = try UpdateSigner.item(archive: archive, version: version, build: build, minimumSystemVersion: "14.0",
                                         url: URL(string: "https://updates.example/\(archive.lastPathComponent)")!, notes: "",
                                         publishedAt: start, privateKey: privateKey ?? key.privateKey)
        try UpdateRequest(appPath: appPath ?? installed.path, archive: archive.lastPathComponent, item: item,
                          requestedAt: requestedAt ?? start).write(to: staging)
        return item
    }

    /// The steps the installer said, in order (called from its task).
    final class StepLog: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [UpdateInstallStep] = []
        func append(_ step: UpdateInstallStep) { lock.lock(); steps.append(step); lock.unlock() }
        /// Each step once, in the order first said.
        var unique: [UpdateInstallStep] {
            lock.lock(); defer { lock.unlock() }
            return steps.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
        }
    }

    private func installer(patience: TimeInterval = 600) -> Installer {
        Installer(app: installed, staging: staging, environment: Installer.Environment(
            processes: { [unowned self] bundle in
                self.askedAbout.append(bundle)
                return self.processLists.isEmpty ? [] : self.processLists.removeFirst()
            },
            launch: { [unowned self] url in
                self.launched.append(url)
                try self.beforeLaunch?(url)
                if self.launchFails { throw NSError(domain: "LaunchServices", code: -10810) }
            },
            sleep: { [unowned self] seconds in self.clock = self.clock.addingTimeInterval(seconds) },
            now: { [unowned self] in self.clock },
            system: BuildVersion("14.6")!,
            patience: patience))
    }

    private func build(of app: URL) -> String? {
        (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"]) as? String
    }

    private func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path).filter { $0 != "PrivacyBrowser.app" }
    }

    // MARK: Installing

    func testExtractionSpaceMessagesAcrossReads() {
        for message in ["No space left on device", "Disk quota exceeded"] {
            let bytes = Data(("ditto: destination: " + message + "\n").utf8)
            for split in 0...bytes.count {
                var diagnostic = ExtractionDiagnostic()
                diagnostic.accept(bytes.prefix(split))
                diagnostic.accept(bytes.dropFirst(split))
                diagnostic.accept(Data(repeating: 0, count: 8192))
                XCTAssertTrue(diagnostic.outOfSpace, "split at \(split)")
            }
        }
        var other = ExtractionDiagnostic()
        other.accept(Data("ditto: archive is corrupt".utf8))
        XCTAssertFalse(other.outOfSpace)
    }

    func testAVerifiedReleaseReplacesTheAppAndStartsIt() async throws {
        try stage()
        let (outcome, recorded) = await installer().runWithReceipt()
        XCTAssertTrue(recorded)
        XCTAssertEqual(outcome.result, .installed, outcome.detail)
        XCTAssertEqual(build(of: installed), "2")
        XCTAssertNoThrow(try CodeSignature.check(installed, identifier: identifier, teamID: nil))
        XCTAssertEqual(launched, [installed.standardizedFileURL])
        XCTAssertEqual(try leftovers(), [], "the previous app and the work folder are gone")
        XCTAssertEqual(UpdateOutcome.read(from: staging)?.result, .installed, "left for the app's next launch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.appendingPathComponent(UpdateStaging.requestName).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.appendingPathComponent("PrivacyBrowser-2.zip").path))
    }

    func testHelperKnowsWhenNeitherAttemptCouldRecordTheRollback() async throws {
        try stage()
        // A directory at the destination rejects both atomic replacements,
        // even when cleanup has made more disk space available.
        let blocked = staging.appendingPathComponent(UpdateStaging.outcomeName)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        launchFails = true
        let (outcome, recorded) = await installer().runWithReceipt()
        XCTAssertFalse(recorded)
        XCTAssertEqual(outcome.result, .rolledBack, outcome.detail)
        XCTAssertEqual(build(of: installed), "1")
        XCTAssertNil(UpdateOutcome.read(from: staging))
    }

    func testANewAppThatCannotStartIsSwappedBack() async throws {
        try stage()
        launchFails = true
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .rolledBack, outcome.detail)
        XCTAssertEqual(build(of: installed), "1", "the previous app is back")
        XCTAssertNoThrow(try CodeSignature.check(installed, identifier: identifier, teamID: nil))
        XCTAssertEqual(launched.count, 2, "the new app, then the previous one")
        XCTAssertEqual(try leftovers(), [])
    }

    func testFailedRollbackPreservesBothThePreviousVersionAndAnExistingCopy() async throws {
        try stage()
        let parent = installed.deletingLastPathComponent()
        let existing = parent.appendingPathComponent("PrivacyBrowser (previous version).app")
        try makeApp(at: existing, version: "0.0.9", build: "0")
        beforeLaunch = { url in
            // Another operation moved the new bundle before LaunchServices could open it.
            try FileManager.default.moveItem(at: url, to: parent.appendingPathComponent("Moved.app"))
        }
        launchFails = true
        try UpdateRelaunchWish(at: start).write(to: staging)
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .gaveUp)
        XCTAssertEqual(outcome.kind, .recoveryNeeded)
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(build(of: existing), "0")
        let entries = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        let saved = try XCTUnwrap(entries.first { build(of: $0) == "1" })
        let reported = try XCTUnwrap(outcome.detail.components(separatedBy: "the previous app is at ").last)
        XCTAssertEqual(URL(fileURLWithPath: reported).standardizedFileURL.path, saved.standardizedFileURL.path)
        XCTAssertNoThrow(try CodeSignature.check(saved, identifier: identifier, teamID: nil))
    }

    func testFailedRollbackLeavesWorkFolderWhenParentBecomesReadOnly() async throws {
        try XCTSkipIf(geteuid() == 0, "Root can still rename in a read-only directory")
        try stage()
        let fm = FileManager.default
        let parent = installed.deletingLastPathComponent()
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        beforeLaunch = { url in
            try fm.moveItem(at: url, to: parent.appendingPathComponent("Moved.app"))
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        }
        launchFails = true
        let outcome = await installer().run()
        XCTAssertEqual(outcome.kind, .recoveryNeeded)
        let entries = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        let work = try XCTUnwrap(entries.first { $0.lastPathComponent.hasPrefix(".PrivacyBrowser.app.update-") })
        let saved = work.appendingPathComponent("PrivacyBrowser.app")
        XCTAssertEqual(build(of: saved), "1")
        let reported = try XCTUnwrap(outcome.detail.components(separatedBy: "could not move the previous app from ").last)
        XCTAssertEqual(URL(fileURLWithPath: reported).standardizedFileURL.path, saved.standardizedFileURL.path)
        XCTAssertNoThrow(try CodeSignature.check(saved, identifier: identifier, teamID: nil))
    }

    // MARK: Waiting, never killing

    func testItWaitsForTheAppToGoAndKillsNothing() async throws {
        try stage()
        let app = BundleProcess(pid: 4242, startedAt: start.addingTimeInterval(-3600))
        processLists = [[app], [app], [app]]
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .installed, outcome.detail)
        XCTAssertEqual(clock.timeIntervalSince(start), 1.5, accuracy: 0.01, "three polls of half a second")
    }

    func testItGivesUpOnAnAppThatDoesNotQuit() async throws {
        try stage()
        let app = BundleProcess(pid: 4242, startedAt: start.addingTimeInterval(-3600))
        processLists = Array(repeating: [app], count: 100)
        let outcome = await installer(patience: 10).run()
        XCTAssertEqual(outcome.result, .gaveUp, outcome.detail)
        XCTAssertEqual(build(of: installed), "1")
        XCTAssertTrue(launched.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.appendingPathComponent("PrivacyBrowser-2.zip").path),
                      "kept for the next quit")
    }

    /// Started again after the quit that asked, and left open: the person is using Lumen, that quit
    /// is over; the next one asks again. It is given the step-aside grace first.
    func testAnAppStartedAgainAndLeftOpenEndsTheRequest() async throws {
        try stage()
        processLists = Array(repeating: [BundleProcess(pid: 4343, startedAt: start.addingTimeInterval(30))], count: 200)
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .gaveUp, outcome.detail)
        XCTAssertEqual(outcome.kind, .startedAgain)
        XCTAssertEqual(build(of: installed), "1")
        XCTAssertGreaterThanOrEqual(clock.timeIntervalSince(start), 15, "the grace was given")
        XCTAssertLessThan(clock.timeIntervalSince(start), 20)
        XCTAssertNil(UpdateInstallMarker.read(from: staging), "no marker is left behind")
    }

    /// A Lumen opened during the wait that steps aside (`UpdateStepAside`) — it ends by itself
    /// within the grace — does not end the request: the release is installed and started.
    func testALumenThatStepsAsideDuringTheWaitDoesNotEndTheRequest() async throws {
        try stage()
        let reopened = BundleProcess(pid: 4343, startedAt: start.addingTimeInterval(5))
        processLists = [[reopened], [reopened], []]
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .installed, outcome.detail)
        XCTAssertEqual(build(of: installed), "2")
        XCTAssertEqual(launched, [installed.standardizedFileURL])
    }

    /// Opened again after the wait, while the release was being checked (seconds of hashing,
    /// extracting and checking signatures), and left open: the request ends as it does during the
    /// wait, nothing is swapped, and the archive is kept for the next quit. The reopened app ran on
    /// from a bundle swapped away and deleted (audit 3, #27).
    func testAnAppStartedAgainWhileTheReleaseIsCheckedEndsTheRequest() async throws {
        try stage()
        processLists = [[]] + Array(repeating: [BundleProcess(pid: 4444, startedAt: start.addingTimeInterval(5))], count: 200)
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .gaveUp, outcome.detail)
        XCTAssertEqual(outcome.kind, .startedAgain)
        XCTAssertEqual(build(of: installed), "1")
        XCTAssertTrue(launched.isEmpty)
        XCTAssertEqual(try leftovers(), [], "the extracted release went with the work folder")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.appendingPathComponent("PrivacyBrowser-2.zip").path),
                      "kept for the next quit")
        XCTAssertTrue(askedAbout.allSatisfy { $0 == installed.standardizedFileURL })
    }

    /// One that steps aside while the release is checked: installed all the same.
    func testALumenThatStepsAsideWhileTheReleaseIsCheckedDoesNotEndTheRequest() async throws {
        try stage()
        let reopened = BundleProcess(pid: 4444, startedAt: start.addingTimeInterval(5))
        processLists = [[], [reopened], [reopened], []]
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .installed, outcome.detail)
        XCTAssertEqual(build(of: installed), "2")
        XCTAssertEqual(launched, [installed.standardizedFileURL])
    }

    /// Opened again in the moment between that last look and the swap, and left open: it runs from
    /// the old app at its new place, which is looked at too, and goes back where it was.
    func testAnAppStartedAgainAsItIsSwappedGetsItsAppBack() async throws {
        try stage()
        processLists = [[], []] + Array(repeating: [BundleProcess(pid: 4545, startedAt: start.addingTimeInterval(5))], count: 200)
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .gaveUp, outcome.detail)
        XCTAssertEqual(build(of: installed), "1", "the previous app is back")
        XCTAssertNoThrow(try CodeSignature.check(installed, identifier: identifier, teamID: nil))
        XCTAssertTrue(launched.isEmpty)
        XCTAssertEqual(try leftovers(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.appendingPathComponent("PrivacyBrowser-2.zip").path))
        XCTAssertNotEqual(askedAbout.last, installed.standardizedFileURL, "the last look is at the old app's new place")
        XCTAssertEqual(askedAbout.last?.lastPathComponent, installed.lastPathComponent)
    }

    // MARK: The marker, the steps, the relaunch wish

    /// While it works the installer keeps its marker for this app, with its pid; the steps go
    /// checking → installing → relaunching; the marker is gone before the new app is started.
    func testTheMarkerAndTheStepsOfAnInstall() async throws {
        try stage()
        let app = BundleProcess(pid: 4242, startedAt: start.addingTimeInterval(-3600))
        processLists = [[app], [app], []]
        var markers: [UpdateInstallMarker?] = []
        var markerAtLaunch: UpdateInstallMarker??
        let steps = StepLog()
        var environment = installer().environment
        let staging = staging!
        environment.processes = { [unowned self] bundle in
            markers.append(UpdateInstallMarker.read(from: staging))
            return self.processLists.isEmpty ? [] : self.processLists.removeFirst()
        }
        environment.launch = { [unowned self] url in
            markerAtLaunch = .some(UpdateInstallMarker.read(from: staging))
            self.launched.append(url)
        }
        environment.progress = { steps.append($0) }
        environment.pid = 777
        let outcome = await Installer(app: installed, staging: staging, environment: environment).run()
        XCTAssertEqual(outcome.result, .installed, outcome.detail)
        let first = try XCTUnwrap(markers.first ?? nil)
        XCTAssertEqual(first.pid, 777)
        XCTAssertEqual(first.appPath, installed.standardizedFileURL.path)
        XCTAssertEqual(first.version, "0.2.0")
        XCTAssertEqual(first.step, .checking)
        XCTAssertEqual(markerAtLaunch, .some(nil), "no marker when the new app starts: it must not step aside")
        XCTAssertNil(UpdateInstallMarker.read(from: staging))
        XCTAssertEqual(steps.unique, [.checking, .installing, .relaunching])
    }

    /// A Lumen that stepped aside asked for Lumen: when nothing is installed it gets the version
    /// there was; the wish is used up.
    func testARelaunchWishIsHonouredWhenNothingIsInstalled() async throws {
        try stage(privateKey: UpdateSigner.newKey().privateKey)
        try UpdateRelaunchWish(at: start.addingTimeInterval(1)).write(to: staging)
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .refused, outcome.detail)
        XCTAssertEqual(launched, [installed.standardizedFileURL], "the version there was, started")
        XCTAssertNil(UpdateRelaunchWish.read(from: staging))
    }

    func testAFutureRelaunchWishStartsNothing() async throws {
        try stage(privateKey: UpdateSigner.newKey().privateKey)
        try UpdateRelaunchWish(at: start.addingTimeInterval(3600)).write(to: staging)
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .refused)
        XCTAssertTrue(launched.isEmpty)
        XCTAssertNil(UpdateRelaunchWish.read(from: staging))
    }

    /// An old wish (another install's) starts nothing.
    func testAnOldRelaunchWishStartsNothing() async throws {
        try stage(privateKey: UpdateSigner.newKey().privateKey)
        try UpdateRelaunchWish(at: start.addingTimeInterval(-3600)).write(to: staging)
        _ = await installer().run()
        XCTAssertTrue(launched.isEmpty)
        XCTAssertNil(UpdateRelaunchWish.read(from: staging))
    }

    // MARK: Refusals: nothing replaced

    private func assertRefused(_ expected: String, line: UInt = #line) async throws {
        let before = try FileManager.default.contentsOfDirectory(atPath: installed.appendingPathComponent("Contents").path).sorted()
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .refused, line: line)
        XCTAssertTrue(outcome.detail.contains(expected), "\(outcome.detail)", line: line)
        XCTAssertEqual(build(of: installed), "1", line: line)
        XCTAssertNoThrow(try CodeSignature.check(installed, identifier: identifier, teamID: nil), line: line)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: installed.appendingPathComponent("Contents").path).sorted(),
                       before, line: line)
        XCTAssertTrue(launched.isEmpty, line: line)
        XCTAssertEqual(try leftovers(), [], line: line)
    }

    func testAnArchiveSignedWithAnotherKeyIsRefused() async throws {
        try stage(privateKey: UpdateSigner.newKey().privateKey)
        try await assertRefused("signed with a key this app does not carry")
    }

    func testAForgedArchiveSignatureIsRefused() async throws {
        let item = try stage()
        var forged = item
        forged.edSignature = Data(repeating: 7, count: 64)
        try UpdateRequest(appPath: installed.path, archive: "PrivacyBrowser-2.zip", item: forged, requestedAt: start).write(to: staging)
        try await assertRefused("the signature of the archive does not check")
    }

    func testAnUnsignedAppIsRefused() async throws {
        try stage(signed: false)
        try await assertRefused("the signature does not hold")
    }

    func testAnotherAppIsRefused() async throws {
        try stage(identifier: "org.example.Other")
        try await assertRefused("not \(identifier)")
    }

    func testAnAppWhoseVersionIsNotTheReleasesIsRefused() async throws {
        try stage(build: "2", appBuild: "3")
        try await assertRefused("the release says 0.2.0 (2)")
    }

    func testAnOlderOrTheSameBuildIsRefused() async throws {
        try stage(version: "0.1.0", build: "1")
        try await assertRefused("not newer than the running build 1")
        try stage(version: "0.0.9", build: "0.9")
        try await assertRefused("not newer")
    }

    func testARequestForAnotherAppOrFromAnotherQuitIsRefused() async throws {
        try stage(appPath: root.appendingPathComponent("Elsewhere/PrivacyBrowser.app").path)
        try await assertRefused("the request is for")
        try stage(requestedAt: start.addingTimeInterval(-3600))
        try await assertRefused("not from this quit")
        try stage(requestedAt: start.addingTimeInterval(UpdateStepAside.clockTolerance))
        try await assertRefused("not from this quit")
    }

    /// The keys come from the installed app's signed Info.plist: changed, the signature no longer
    /// holds, and nothing is trusted from it.
    func testAnInstalledAppWhoseKeysWereChangedTrustsNothing() async throws {
        try stage()
        let plist = installed.appendingPathComponent("Contents/Info.plist")
        var info = try XCTUnwrap(NSDictionary(contentsOf: plist) as? [String: Any])
        let other = UpdateSigner.newKey().publicKey
        info["PBUpdatePublicKeys"] = [UpdateKeys.keyID(of: other): other.base64EncodedString()]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .refused)
        XCTAssertTrue(outcome.detail.contains("the signature does not hold"), outcome.detail)
        XCTAssertTrue(launched.isEmpty)
    }

    func testAnAppWithoutKeysInstallsNothing() async throws {
        try FileManager.default.removeItem(at: installed)
        installed = try makeApp(at: installed, version: "0.1.0", build: "1", keys: [:])
        try stage()
        let outcome = await installer().run()
        XCTAssertEqual(outcome.result, .refused)
        XCTAssertTrue(outcome.detail.contains("carries no update keys"), outcome.detail)
    }

    // MARK: Processes

    /// A process started inside the test bundle is found with its start time.
    func testTheProcessesRunningFromABundle() throws {
        XCTAssertEqual(BundleProcess.running(inside: installed), [])
        let tool = installed.appendingPathComponent("Contents/MacOS/sleeper")
        // macOS can terminate a relocated Apple platform executable before it starts.
        let fixture = root.appendingPathComponent("sleeper.c")
        try "#include <unistd.h>\nint main(void) { sleep(30); return 0; }\n".write(to: fixture, atomically: true, encoding: .utf8)
        try run("/usr/bin/cc", [fixture.path, "-o", tool.path])
        let process = Process()
        process.executableURL = tool
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let running = BundleProcess.running(inside: installed)
        XCTAssertEqual(running.map(\.pid), [process.processIdentifier])
        XCTAssertLessThan(abs(running.first?.startedAt.timeIntervalSinceNow ?? 99), 5)
    }
}
