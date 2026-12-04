import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import BrowserCore

/// Run a real edit after a request has captured its response but before the engine
/// gets it. Each test owns its transport and two independent vault directories.
private actor DelayedExchange: SyncTransport {
    enum Event: Equatable { case listed, fetched(String), stored(String) }
    let server: LocalDirectorySyncTransport
    private var hook: (Event, @Sendable () async throws -> Void)?

    init(_ url: URL) { server = LocalDirectorySyncTransport(directory: url) }

    func once(_ event: Event, _ edit: @escaping @Sendable () async throws -> Void) {
        hook = (event, edit)
    }

    private func deliver(_ event: Event) async throws {
        guard let (wanted, edit) = hook, wanted == event else { return }
        hook = nil
        try await edit()
    }

    func listObjects() async throws -> [RemoteObjectInfo] {
        let reply = try await server.listObjects()
        try await deliver(.listed)
        return reply
    }

    func fetch(objectID: String) async throws -> Data? {
        let reply = try await server.fetch(objectID: objectID)
        try await deliver(.fetched(objectID))
        return reply
    }

    func store(objectID: String, revision: Int, data: Data, expectedRevision: Int?) async throws {
        try await server.store(objectID: objectID, revision: revision, data: data, expectedRevision: expectedRevision)
        try await deliver(.stored(objectID))
    }
}

final class SyncInFlightTests: XCTestCase {
    private var root: URL!
    private var server: DelayedExchange!
    private var a: ProfileRepository!
    private var b: ProfileRepository!
    private var id: UUID!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-live-edit-" + UUID().uuidString)
        server = DelayedExchange(root.appendingPathComponent("remote"))
        a = try ProfileRepository(vault: MasterVault.create(in: root.appendingPathComponent("a"), password: "test", iterations: 1000))
        id = try a.create(name: "Shared", configuration: ProfileConfiguration()).id
        _ = try await sync(a)
        b = try ProfileRepository(vault: await SyncEngine.bootstrap(transport: server, root: root.appendingPathComponent("b"), password: "test"))
        _ = try await sync(b)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    @discardableResult
    private func sync(_ repo: ProfileRepository) async throws -> SyncReport {
        try await SyncEngine(repository: repo, transport: server).sync()
    }

    private func object(_ name: String) throws -> String { try SyncCodec(vault: a.vault).objectID(for: name) }
    private var settings: String { "profile/\(id.uuidString)/config" }

    private static func edit(_ repo: ProfileRepository, _ id: UUID, _ text: String) throws {
        var config = try repo.loadConfiguration(id)
        config.notes = text
        try repo.saveConfiguration(config, for: id)
    }

    private static func bookmark(_ repo: ProfileRepository, _ id: UUID, _ title: String) throws {
        _ = try repo.bookmarkStore(for: id, key: repo.profileKey(for: id))
            .add(title: title, url: URL(string: "https://example.org/" + title)!)
    }

    private static func color(_ repo: ProfileRepository, _ tag: String, _ value: Int) throws {
        let file = try TagColors.file(for: repo.vault)
        var colors = try file.load() ?? TagColors()
        colors.set(value, for: tag)
        try file.save(colors)
    }

    func testNoteSavedDuringPullSurvivesRestartAndRetryKeepsBothVersions() async throws {
        try Self.edit(a, id, "remote")
        try await sync(a)
        let local = b!, profile = id!
        await server.once(.fetched(try object(settings))) { try Self.edit(local, profile, "local\n\nnew") }
        let report = try await sync(b)
        XCTAssertTrue(report.deferred.contains(settings))
        XCTAssertEqual(report.copies["config"]?.confirmed, 0)
        b = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root.appendingPathComponent("b"), password: "test"))
        XCTAssertEqual(try b.loadConfiguration(id).notes, "local\n\nnew")
        let retry = try await sync(b)
        XCTAssertFalse(retry.deferred.contains(settings))
        XCTAssertEqual(retry.copies["config"]?.confirmed, 1)
        let winner = try b.loadConfiguration(id).notes
        let kept = try XCTUnwrap(b.keptSettings(for: id).first)
        try b.useKeptSettings(kept.file, for: id)
        XCTAssertEqual(Set([winner, try b.loadConfiguration(id).notes]), Set(["remote", "local\n\nnew"]))
    }

    func testEditWhileUploadIsAcknowledgedIsNotReportedAsMatching() async throws {
        try Self.edit(b, id, "first")
        let local = b!, profile = id!
        await server.once(.stored(try object(settings))) { try Self.edit(local, profile, "second") }
        let report = try await sync(b)
        XCTAssertTrue(report.deferred.contains(settings))
        XCTAssertEqual(report.copies["config"]?.confirmed, 0)
        let previous = Date(timeIntervalSince1970: 1_700_000_000)
        var history = DeviceSettings(syncTarget: .account)
        history.recordSync(.init(date: previous, report: SyncReport()), for: .account)
        history.recordSync(.init(report: report), for: .account)
        try history.save(to: b.vault)
        let saved = try DeviceSettings.load(from: b.vault).lastSync
        XCTAssertEqual(saved?.issue, .deferred)
        XCTAssertEqual(saved?.lastSuccess, previous)
        XCTAssertEqual(try b.loadConfiguration(id).notes, "second")
        try await sync(b)
        try await sync(a)
        XCTAssertEqual(try a.loadConfiguration(id).notes, "second")
    }

    func testIndexEditWhileFetchingDoesNotLoseNewProfile() async throws {
        try a.rename(id, to: "Renamed")
        try await sync(a)
        let local = b!
        await server.once(.fetched(try object("index"))) {
            _ = try local.create(name: "Just created", configuration: ProfileConfiguration())
        }
        _ = try await sync(b)
        XCTAssertTrue(b.list().contains { $0.name == "Just created" })
        try await sync(b)
        try await sync(a)
        XCTAssertEqual(Set(a.list().map(\.name)), Set(["Renamed", "Just created"]))
    }

    func testNewProfileAfterEnumerationHidesIncompleteTotalsUntilRetry() async throws {
        let local = b!
        try Self.bookmark(local, id, "during")
        await server.once(.stored(try object("profile/\(id.uuidString)/bookmarks"))) {
            _ = try local.create(name: "Added during upload", configuration: ProfileConfiguration())
        }
        let partial = try await sync(local)
        XCTAssertTrue(partial.deferred.contains("index"))
        XCTAssertNil(DeviceSettings.SyncStatus(report: partial).copies)
        let retry = try await sync(local)
        XCTAssertEqual(DeviceSettings.SyncStatus(report: retry).copies?["config"], .init(local: 2, confirmed: 2))
    }

    func testTagsAndBookmarksEditedDuringFetchConverge() async throws {
        try Self.color(a, "one", 1)
        try Self.bookmark(a, id, "first")
        try await sync(a)
        let local = b!, profile = id!
        await server.once(.fetched(try object("labels"))) { try Self.color(local, "two", 2) }
        _ = try await sync(b)
        try Self.bookmark(a, id, "remote")
        try Self.bookmark(b, id, "local")
        try await sync(a)
        let name = "profile/\(id.uuidString)/bookmarks"
        await server.once(.fetched(try object(name))) { try Self.bookmark(local, profile, "late") }
        _ = try await sync(b)
        try await sync(b)
        try await sync(a)
        for repo in [a!, b!] {
            let colors = try XCTUnwrap(TagColors.file(for: repo.vault).load())
            XCTAssertEqual(colors.color(of: "one"), 1)
            XCTAssertEqual(colors.color(of: "two"), 2)
            let store = try repo.bookmarkStore(for: id, key: repo.profileKey(for: id))
            XCTAssertEqual(Set(store.all().map(\.title)), Set(["first", "remote", "local", "late"]))
        }
    }

    func testLateEditOfPreviouslyConfirmedFileWaitsForNextRound() async throws {
        try Self.bookmark(b, id, "later")
        let local = b!, profile = id!
        await server.once(.stored(try object("profile/\(id.uuidString)/bookmarks"))) {
            try Self.edit(local, profile, "after comparison")
        }
        let report = try await sync(b)
        XCTAssertTrue(report.deferred.contains(settings))
        XCTAssertEqual(report.copies["config"]?.confirmed, 0)
        try await sync(b)
        try await sync(a)
        XCTAssertEqual(try a.loadConfiguration(id).notes, "after comparison")
    }

    func testFirstLocalBookmarkCreatedDuringDownloadSurvives() async throws {
        let name = "profile/\(id.uuidString)/bookmarks"
        try Self.bookmark(a, id, "remote")
        try await sync(a)
        let local = b!, profile = id!
        await server.once(.fetched(try object(name))) { try Self.bookmark(local, profile, "first") }
        let report = try await sync(b)
        XCTAssertTrue(report.deferred.contains(name))
        try await sync(b)
        try await sync(a)
        for repo in [a!, b!] {
            let store = try repo.bookmarkStore(for: id, key: repo.profileKey(for: id))
            XCTAssertEqual(Set(store.all().map(\.title)), Set(["remote", "first"]))
        }
    }

    #if DEBUG
    func testChangeAfterPreparingReplacementKeepsNewFileAndCleansTemporary() throws {
        let folder = root.appendingPathComponent("publication")
        let url = folder.appendingPathComponent("notes")
        try SecureFile.write(Data([1]), to: url)
        let observed = try SecureFile.Observation(url)
        try SecureFile.$observeWrite.withValue({ target, step in
            guard target == url, step == .prepared else { return }
            do {
                try SecureFile.$observeWrite.withValue(nil) { try SecureFile.write(Data([2]), to: url) }
            } catch { XCTFail("\(error)") }
        }) {
            XCTAssertThrowsError(try observed.write(Data([3]), keepingUnreadable: true)) {
                XCTAssertTrue($0 is SecureFile.Changed)
            }
        }
        XCTAssertEqual(try Data(contentsOf: url), Data([2]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["notes"])
    }
    #endif

    func testSeparateFolderClientsCannotBothWinTheSameRevision() async throws {
        let folder = root.appendingPathComponent("shared")
        let key = try object("race")
        for revision in 1...2 {
            let winners = try await withThrowingTaskGroup(of: UInt8?.self) { group in
                for byte in UInt8(1)...12 {
                    group.addTask {
                        let client = LocalDirectorySyncTransport(directory: folder)
                        do {
                            try await client.store(objectID: key, revision: revision,
                                data: Data(repeating: byte, count: 256 * 1024),
                                expectedRevision: revision == 1 ? nil : revision - 1)
                            return byte
                        } catch CoreError.syncConflict(let name, let actual) {
                            XCTAssertEqual(name, key)
                            XCTAssertEqual(actual, revision)
                            return nil
                        }
                    }
                }
                var accepted = [UInt8]()
                for try await byte in group { if let byte { accepted.append(byte) } }
                return accepted
            }
            XCTAssertEqual(winners.count, 1)
            let client = LocalDirectorySyncTransport(directory: folder)
            let stored = try await client.fetch(objectID: key)
            XCTAssertEqual(stored, Data(repeating: try XCTUnwrap(winners.first), count: 256 * 1024))
            let objects = try await client.listObjects()
            XCTAssertEqual(objects.map(\.revision), [revision])
        }
    }

    func testPeerAdvancingAfterListWaitsForFreshConflictComparison() async throws {
        try Self.edit(b, id, "here")
        let peer = a!, profile = id!, endpoint = server!
        await server.once(.listed) {
            try Self.edit(peer, profile, "there")
            _ = try await SyncEngine(repository: peer, transport: endpoint).sync()
        }
        let delayed = try await sync(b)
        XCTAssertTrue(delayed.deferred.contains(settings))
        XCTAssertEqual(try b.loadConfiguration(id).notes, "here")
        XCTAssertEqual(delayed.copies["config"]?.confirmed, 0)
        let retry = try await sync(b)
        XCTAssertTrue(retry.resolvedConflicts.contains(settings))
        let winner = try b.loadConfiguration(id).notes
        let kept = try XCTUnwrap(b.keptSettings(for: id).first)
        try b.useKeptSettings(kept.file, for: id)
        XCTAssertEqual(Set([winner, try b.loadConfiguration(id).notes]), ["here", "there"])
    }

    func testLostAcknowledgementAfterCommitRecoversOnReopen() async throws {
        try Self.edit(b, id, "accepted")
        await server.once(.stored(try object(settings))) { throw URLError(.networkConnectionLost) }
        do {
            try await sync(b)
            XCTFail("Expected interrupted acknowledgement")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
        b = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root.appendingPathComponent("b"), password: "test"))
        let retry = try await sync(b)
        XCTAssertEqual(retry.copies["config"]?.confirmed, 1)
        XCTAssertTrue(b.keptSettings(for: id).isEmpty)
        try await sync(a)
        XCTAssertEqual(try a.loadConfiguration(id).notes, "accepted")
    }

    #if DEBUG
    func testCancelledWaitingWriterLeavesFolderUsable() async throws {
        let folder = root.appendingPathComponent("busy")
        try SecureFile.ensureDirectory(folder)
        let path = folder.appendingPathComponent(".lumen-sync.lock").path
        let fd = open(path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return XCTFail("open") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return XCTFail("flock") }
        do {
            try await FileLock.withFolderWriteLock(in: folder, timeout: .zero) { XCTFail("Lock already held") }
            XCTFail("Expected a busy folder")
        } catch is FileLock.FolderBusy {}
        let key = try object("cancel")
        let client = LocalDirectorySyncTransport(directory: folder)
        let waiting = expectation(description: "Another writer owns the lock")
        waiting.assertForOverFulfill = false
        let pending = Task {
            try await FileLock.$waitingForFolder.withValue({ waiting.fulfill() }) {
                try await client.store(objectID: key, revision: 1, data: Data([1]), expectedRevision: nil)
            }
        }
        await fulfillment(of: [waiting], timeout: 2)
        pending.cancel()
        do {
            try await pending.value
            XCTFail("Cancelled writer committed")
        } catch is CancellationError {}
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        try await client.store(objectID: key, revision: 1, data: Data([2]), expectedRevision: nil)
        let data = try await client.fetch(objectID: key)
        XCTAssertEqual(data, Data([2]))
    }
    #endif
}

#if DEBUG && os(macOS)
/// The child pauses after preparing its first write. The parent attempts to
/// create the same object and must see the child's revision once the lock clears.
final class SyncFolderProcessTests: XCTestCase {
    func testRevisionCheckSpansTwoProcesses() async throws {
        let env = ProcessInfo.processInfo.environment
        let childPath = env["LUMEN_FOLDER_RACE_FIXTURE"]
        let folder = childPath.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("lumen-folder-race-" + UUID().uuidString)
        let prepared = folder.appendingPathComponent(".prepared")
        let waiting = folder.appendingPathComponent(".waiting")
        let key = String(repeating: "a", count: 64)
        let client = LocalDirectorySyncTransport(directory: folder)
        if childPath != nil {
            try await SecureFile.$observeWrite.withValue({ url, step in
                guard step == .prepared, url.lastPathComponent == key + ".json" else { return }
                do { try Data().write(to: prepared) } catch { return XCTFail("\(error)") }
                let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                while !FileManager.default.fileExists(atPath: waiting.path) {
                    guard ContinuousClock.now < deadline else { return XCTFail("Parent never waited for the lock") }
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }) {
                try await client.store(objectID: key, revision: 1, data: Data([1]), expectedRevision: nil)
            }
            return
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "BrowserCoreTests.SyncFolderProcessTests/testRevisionCheckSpansTwoProcesses",
                           Bundle(for: Self.self).bundlePath]
        child.environment = env.merging(["LUMEN_FOLDER_RACE_FIXTURE": folder.path]) { _, new in new }
        child.standardOutput = FileHandle.nullDevice
        let exited = XCTestExpectation(description: "The child tester exited")
        child.terminationHandler = { _ in exited.fulfill() }
        try child.run()
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            try? FileManager.default.removeItem(at: folder)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !FileManager.default.fileExists(atPath: prepared.path) {
            guard child.isRunning, ContinuousClock.now < deadline else { return XCTFail("Child never prepared its write") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        do {
            try await FileLock.$waitingForFolder.withValue({ try? Data().write(to: waiting) }) {
                try await client.store(objectID: key, revision: 1, data: Data([2]), expectedRevision: nil)
            }
            XCTFail("Both processes created revision one")
        } catch CoreError.syncConflict(let name, let revision) {
            XCTAssertEqual(name, key)
            XCTAssertEqual(revision, 1)
        }
        await fulfillment(of: [exited], timeout: 10)
        guard !child.isRunning else { return }
        XCTAssertEqual(child.terminationStatus, 0)
        let bytes = try await client.fetch(objectID: key)
        XCTAssertEqual(bytes, Data([1]))
    }
}
#endif
