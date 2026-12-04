import XCTest
@testable import BrowserCore

final class RestorePointTests: XCTestCase {
    private var base: URL!
    private var repository: ProfileRepository!
    private var id: UUID!

    override func setUpWithError() throws {
        // The crash child exits without tearDown. Keep its fixture under the parent's directory.
        let temporary = ProcessInfo.processInfo.environment["LUMEN_POINT_CRASH_FIXTURE"]
            .map { URL(fileURLWithPath: $0).deletingLastPathComponent() } ?? FileManager.default.temporaryDirectory
        base = temporary.appendingPathComponent("pb-restore-\(UUID().uuidString)")
        repository = try ProfileRepository(vault: MasterVault.create(in: base.appendingPathComponent("A"), password: "pw", iterations: 1_000))
        id = try repository.create(name: "P", configuration: ProfileConfiguration()).id
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func file(_ name: String) -> URL { repository.directory(for: id).appendingPathComponent(name) }
    private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: file(name)) }
    private func read(_ name: String) -> String? { (try? Data(contentsOf: file(name))).map { String(decoding: $0, as: UTF8.self) } }

    func testAPointHoldsTheBrowsingStateAndARestorePutsItBackKeepingWhatItReplaced() throws {
        try write("webdata.pbsa", "site data 1")
        try write("history.bin", "history 1")
        try write("cookies.bin", "cookies 1")
        try write("config.bin.keep", "not part of it") // not one of the point's files
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let point = try repository.createRestorePoint(for: id, name: "  Before sign-up  ", at: start)
        XCTAssertEqual(point.name, "Before sign-up")
        XCTAssertEqual(point.kind, .manual)
        XCTAssertEqual(point.files, ["webdata.pbsa", "history.bin", "cookies.bin"])
        XCTAssertEqual(point.bytes, Int64("site data 1".utf8.count + "history 1".utf8.count + "cookies 1".utf8.count))
        XCTAssertEqual(repository.restorePoints(for: id), [point])

        // The profile goes on: new data, and a file the point did not have.
        try write("webdata.pbsa", "site data 2")
        try write("history.bin", "history 2")
        try write("cookies.bin", "cookies 2")
        try write("tabs.bin", "tabs 2")

        let kept = try repository.restore(point.id, for: id, at: start.addingTimeInterval(60))
        XCTAssertEqual(read("webdata.pbsa"), "site data 1")
        XCTAssertEqual(read("history.bin"), "history 1")
        XCTAssertEqual(read("cookies.bin"), "cookies 1")
        XCTAssertNil(read("tabs.bin"), "the point had no open tabs: none now")
        XCTAssertEqual(read("config.bin.keep"), "not part of it")
        XCTAssertEqual(kept.kind, .beforeRestore)
        XCTAssertEqual(kept.files, ["webdata.pbsa", "history.bin", "cookies.bin", "tabs.bin"])
        XCTAssertEqual(repository.restorePoints(for: id).map(\.id), [kept.id, point.id], "newest first")

        // The restore is undone by restoring what it kept.
        try repository.restore(kept.id, for: id, at: start.addingTimeInterval(120))
        XCTAssertEqual(read("webdata.pbsa"), "site data 2")
        XCTAssertEqual(read("tabs.bin"), "tabs 2")
        XCTAssertEqual(repository.restorePoints(for: id).count, 3)
        // Nothing left behind by the copies.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: repository.directory(for: id).path).filter { $0.hasSuffix(".restoring") }
        XCTAssertEqual(leftovers, [])
    }

    func testPointsAreBoundedRemovedOnlyByTheirOwnRemovalAndADamagedOneIsNotRestored() throws {
        try write("webdata.pbsa", "data")
        for index in 0..<ProfileRepository.maximumRestorePoints {
            try repository.createRestorePoint(for: id, name: "\(index)", at: Date(timeIntervalSince1970: Double(1_800_000_000 + index)))
        }
        XCTAssertThrowsError(try repository.createRestorePoint(for: id, name: "one more")) { error in
            XCTAssertEqual(error as? RestorePointProblem, .full(ProfileRepository.maximumRestorePoints))
        }
        let newest = try XCTUnwrap(repository.restorePoints(for: id).first)
        XCTAssertEqual(newest.name, "\(ProfileRepository.maximumRestorePoints - 1)")
        // A full list refuses a restore too: the state it would replace could not be kept.
        XCTAssertThrowsError(try repository.restore(newest.id, for: id))
        XCTAssertEqual(read("webdata.pbsa"), "data")

        try repository.removeRestorePoint(newest.id, for: id)
        XCTAssertEqual(repository.restorePoints(for: id).count, ProfileRepository.maximumRestorePoints - 1)
        XCTAssertEqual(read("webdata.pbsa"), "data", "the profile's own files are not touched")
        XCTAssertThrowsError(try repository.removeRestorePoint(newest.id, for: id)) { error in
            XCTAssertEqual(error as? RestorePointProblem, .notFound)
        }

        // A point missing a copy is refused before anything changes.
        let other = try XCTUnwrap(repository.restorePoints(for: id).first)
        try FileManager.default.removeItem(at: repository.restorePointDirectory(other.id, for: id).appendingPathComponent("webdata.pbsa"))
        try write("webdata.pbsa", "now")
        XCTAssertThrowsError(try repository.restore(other.id, for: id)) { error in
            XCTAssertEqual(error as? RestorePointProblem, .damaged)
        }
        XCTAssertEqual(read("webdata.pbsa"), "now")

        // A description that does not open is not listed, and its folder stays.
        try Data("damaged".utf8).write(to: repository.restorePointDirectory(other.id, for: id).appendingPathComponent("point.bin"))
        XCTAssertFalse(repository.restorePoints(for: id).contains { $0.id == other.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: repository.restorePointDirectory(other.id, for: id).path))
    }

    func testATruncatedCopyIsRefusedBeforeAnyLiveFileChanges() throws {
        try write("webdata.pbsa", "original website data")
        try write("history.bin", "original history")
        let point = try repository.createRestorePoint(for: id, name: "Before")
        try write("webdata.pbsa", "current website data")
        try write("history.bin", "current history")
        let savedHistory = repository.restorePointDirectory(point.id, for: id).appendingPathComponent("history.bin")
        try Data("partial".utf8).write(to: savedHistory)
        XCTAssertThrowsError(try repository.restore(point.id, for: id)) {
            XCTAssertEqual($0 as? RestorePointProblem, .damaged)
        }
        XCTAssertEqual(read("webdata.pbsa"), "current website data")
        XCTAssertEqual(read("history.bin"), "current history")
        XCTAssertEqual(repository.restorePoints(for: id).map(\.id), [point.id])
    }

    func testSameLengthChangeFailsBeforeTakingAnUndoPoint() throws {
        try write("history.bin", "saved")
        let point = try repository.createRestorePoint(for: id, name: "Before")
        XCTAssertTrue(point.hasChecksums)
        try write("history.bin", "current")
        let copy = repository.restorePointDirectory(point.id, for: id).appendingPathComponent("history.bin")
        try Data("other".utf8).write(to: copy)
        XCTAssertThrowsError(try repository.restore(point.id, for: id)) {
            XCTAssertEqual($0 as? RestorePointProblem, .damaged)
        }
        XCTAssertEqual(read("history.bin"), "current")
        XCTAssertEqual(repository.restorePoints(for: id).map(\.id), [point.id])
        XCTAssertEqual(try Data(contentsOf: copy), Data("other".utf8))
    }

    func testManySmallFilesSurviveIntegrityRefusalRestoreAndUndo() throws {
        let groups = ProcessInfo.processInfo.environment["LUMEN_MANY_FILES"] == "1" ? 64 : 2
        let perGroup = 64
        let fm = FileManager.default
        let key = try repository.profileKey(for: id)
        let archive = repository.webDataArchiveURL(for: id)
        let label = "WebKit|WebsiteDataStore|" + id.uuidString
        func payload(_ version: String, _ group: Int, _ index: Int) -> Data {
            index == 0 ? Data() : Data("\(version) / \(group) / \(index)".utf8)
        }
        func save(_ version: String) throws {
            let tree = base.appendingPathComponent(version)
            for group in 0..<groups {
                let dir = tree.appendingPathComponent("\(version)-\(group)")
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                for i in 0..<perGroup {
                    try payload(version, group, i).write(to: dir.appendingPathComponent(String(i)))
                }
            }
            let stats = try EncryptedDirectoryArchive.seal(roots: [label: tree], to: archive, key: key)
            XCTAssertEqual(stats.files, groups * perGroup)
            try fm.removeItem(at: tree)
        }
        func verify(_ version: String) throws {
            let tree = base.appendingPathComponent("restored")
            let stats = try EncryptedDirectoryArchive.unseal(from: archive, key: key, destinations: [label: tree])
            XCTAssertEqual(stats.files, groups * perGroup)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: tree.path).count, groups)
            for group in 0..<groups {
                let dir = tree.appendingPathComponent("\(version)-\(group)")
                XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path).count, perGroup)
                for i in 0..<perGroup {
                    XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(String(i))), payload(version, group, i))
                }
            }
            try fm.removeItem(at: tree)
        }
        try save("first")
        let point = try repository.createRestorePoint(for: id, name: "Small files")
        try save("second")
        let current = try Data(contentsOf: archive)
        let copy = repository.restorePointDirectory(point.id, for: id).appendingPathComponent(archive.lastPathComponent)
        let original = try Data(contentsOf: copy)
        var changed = original
        changed[changed.count - 1] ^= 1
        try changed.write(to: copy, options: .atomic)
        XCTAssertThrowsError(try repository.restore(point.id, for: id)) {
            XCTAssertEqual($0 as? RestorePointProblem, .damaged)
        }
        XCTAssertEqual(try Data(contentsOf: archive), current)
        XCTAssertEqual(repository.restorePoints(for: id).map(\.id), [point.id])
        try original.write(to: copy, options: .atomic)
        let undo = try repository.restore(point.id, for: id)
        try verify("first")
        try repository.restore(undo.id, for: id)
        try verify("second")
    }

    func testOlderPointWithoutHashesStillRestoresAndIsLabelledAsLegacy() throws {
        try write("tabs.bin", "saved")
        var point = try repository.createRestorePoint(for: id, name: "Older")
        point.fileDigests = nil
        point.fileSizes = nil
        try repository.restorePointFile(point.id, for: id).save(point)
        XCTAssertFalse(try XCTUnwrap(repository.restorePoints(for: id).first).hasChecksums)
        try write("tabs.bin", "current")
        let undo = try repository.restore(point.id, for: id)
        XCTAssertTrue(undo.hasChecksums)
        XCTAssertEqual(read("tabs.bin"), "saved")
    }

    func testFailureAtEveryRenameRollsBackReplacedAddedAndRemovedFiles() throws {
        try write("history.bin", "saved")
        try write("tabs.bin", "saved tabs")
        let point = try repository.createRestorePoint(for: id, name: "Before")
        try write("history.bin", "current")
        try write("webdata.pbsa", "current archive")
        try FileManager.default.removeItem(at: file("tabs.bin"))
        for stop in 1...4 {
            XCTAssertThrowsError(try repository.restore(point.id, for: id, at: Date()) { move in
                if move == stop { throw POSIXError(.ENOSPC) }
            }) {
                XCTAssertEqual($0 as? RestorePointProblem, .insufficientSpace)
            }
            XCTAssertEqual(read("history.bin"), "current")
            XCTAssertEqual(read("webdata.pbsa"), "current archive")
            XCTAssertNil(read("tabs.bin"))
            XCTAssertFalse(try RestoreWork(repository: repository, id: id).needsRecovery())
        }
        try repository.restore(point.id, for: id)
        XCTAssertEqual(read("history.bin"), "saved")
        XCTAssertEqual(read("tabs.bin"), "saved tabs")
        XCTAssertNil(read("webdata.pbsa"))
    }

    func testUnrecognisedScratchContentsAreNeverDeleted() throws {
        let scratch = repository.restorePointsDirectory(for: id).appendingPathComponent(".lumen-preparing")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let unrelated = scratch.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: unrelated)
        try repository.recoverInterruptedRestore(for: id)
        let folders = try FileManager.default.contentsOfDirectory(at: scratch.deletingLastPathComponent(),
                                                                  includingPropertiesForKeys: nil)
        let preserved = try XCTUnwrap(folders.first { $0.lastPathComponent.hasPrefix(".lumen-preserved-") })
        XCTAssertEqual(try Data(contentsOf: preserved.appendingPathComponent("keep.txt")), Data("keep".utf8))
        try repository.createRestorePoint(for: id, name: "Still usable")
    }

    func testRollbackCanResumeAfterAnObstructionIsRemoved() throws {
        try write("history.bin", "saved")
        try write("tabs.bin", "saved tabs")
        let point = try repository.createRestorePoint(for: id, name: "Before")
        try write("history.bin", "current")
        try write("tabs.bin", "current tabs")
        let pending = repository.restorePointsDirectory(for: id).appendingPathComponent(".lumen-applying")
        let fm = FileManager.default
        let obstruction = file("history.bin")
        let displaced = file("aside.bin")
        XCTAssertThrowsError(try repository.restore(point.id, for: id, at: Date()) { move in
            if move == 4 {
                try fm.moveItem(at: obstruction, to: displaced)
                try fm.createDirectory(at: obstruction, withIntermediateDirectories: false)
                throw POSIXError(.EIO)
            }
        }) { XCTAssertEqual($0 as? RestorePointProblem, .recoveryNeeded) }
        XCTAssertEqual(read("tabs.bin"), "current tabs")
        XCTAssertTrue(fm.fileExists(atPath: pending.path))
        XCTAssertThrowsError(try repository.recoverInterruptedRestore(for: id))
        try fm.removeItem(at: obstruction)
        try fm.moveItem(at: displaced, to: obstruction)
        try repository.recoverInterruptedRestore(for: id)
        XCTAssertEqual(read("history.bin"), "current")
        XCTAssertEqual(read("tabs.bin"), "current tabs")
        XCTAssertFalse(fm.fileExists(atPath: pending.path))
    }

    func testMultiBlockDamageAndIncompleteManifestLeaveCurrentStateIntact() throws {
        let bytes = Data(repeating: 7, count: (2 << 20) + 17)
        try bytes.write(to: file("history.bin"))
        var point = try repository.createRestorePoint(for: id, name: "Large")
        try write("history.bin", "current")
        let saved = repository.restorePointDirectory(point.id, for: id).appendingPathComponent("history.bin")
        var changed = bytes
        changed[changed.count - 1] = 9
        try changed.write(to: saved)
        XCTAssertThrowsError(try repository.restore(point.id, for: id)) {
            XCTAssertEqual($0 as? RestorePointProblem, .damaged)
        }
        try bytes.write(to: saved)
        point.fileSizes = nil
        try repository.restorePointFile(point.id, for: id).save(point)
        XCTAssertThrowsError(try repository.restore(point.id, for: id)) {
            XCTAssertEqual($0 as? RestorePointProblem, .damaged)
        }
        XCTAssertEqual(read("history.bin"), "current")
        XCTAssertEqual(repository.restorePoints(for: id).count, 1)
    }

    func testCleanupAfterCommitNeverRevertsTheCommittedState() throws {
        try write("history.bin", "committed")
        let folder = repository.restorePointsDirectory(for: id)
        let previous = folder.appendingPathComponent(".lumen-finished/previous")
        try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: previous.appendingPathComponent("history.bin"))
        let reopened = try ProfileRepository.openedAtUnlock(vault: repository.vault)
        XCTAssertFalse(try RestoreWork(repository: reopened, id: id).needsRecovery())
        XCTAssertEqual(read("history.bin"), "committed")
    }

    func testUnreadableActivePlanBlocksUnlockAndSyncAndKeepsBothVersions() async throws {
        try write("history.bin", "replacement")
        let fm = FileManager.default
        let work = repository.restorePointsDirectory(for: id).appendingPathComponent(".lumen-applying")
        for folder in ["previous", "incoming"] {
            try fm.createDirectory(at: work.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let prior = work.appendingPathComponent("previous/history.bin")
        let plan = work.appendingPathComponent("plan.bin")
        try Data("original".utf8).write(to: prior)
        try Data("interrupted".utf8).write(to: plan)
        XCTAssertThrowsError(try ProfileRepository.openedAtUnlock(vault: repository.vault)) {
            XCTAssertEqual($0 as? RestorePointProblem, .recoveryNeeded)
        }
        let transport = LocalDirectorySyncTransport(directory: base.appendingPathComponent("sync"))
        let engine = try SyncEngine(repository: repository, transport: transport)
        do {
            _ = try await engine.sync()
            XCTFail("A partial restore must not be synced")
        } catch {
            XCTAssertEqual(error as? RestorePointProblem, .recoveryNeeded)
        }
        let uploaded = try await transport.listObjects()
        XCTAssertTrue(uploaded.isEmpty)
        XCTAssertEqual(read("history.bin"), "replacement")
        XCTAssertEqual(try Data(contentsOf: prior), Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf: plan), Data("interrupted".utf8))
    }

    func testASecondWriterCannotRecoverAnActiveTransaction() throws {
        try write("history.bin", "saved")
        let point = try repository.createRestorePoint(for: id, name: "Before")
        try write("history.bin", "current")
        _ = try repository.restore(point.id, for: id, at: Date()) { _ in
            XCTAssertThrowsError(try repository.recoverInterruptedRestore(for: id)) {
                XCTAssertEqual($0 as? RestorePointProblem, .busy)
            }
            XCTAssertThrowsError(try repository.removeRestorePoint(point.id, for: id))
        }
        XCTAssertEqual(read("history.bin"), "saved")
    }

    #if os(macOS)
    /// The child exits with no stack unwinding. Reopening must recover from disk alone.
    func testUnlockRecoversAtEveryInterruptedRestoreRename() throws {
        let env = ProcessInfo.processInfo.environment
        if let root = env["LUMEN_POINT_CRASH_FIXTURE"], let value = env["LUMEN_POINT_CRASH_STEP"],
           let step = Int(value) {
            let directory = URL(fileURLWithPath: root)
            let vault = try MasterVault.create(in: directory, password: "fixture", iterations: 1_000)
            let repo = try ProfileRepository(vault: vault)
            var config = ProfileConfiguration()
            config.notes = "one\n\ntwo"
            let profile = try repo.create(name: "Crash fixture", configuration: config).id
            let folder = repo.directory(for: profile)
            try Data("saved".utf8).write(to: folder.appendingPathComponent("history.bin"))
            try Data("saved tabs".utf8).write(to: folder.appendingPathComponent("tabs.bin"))
            let point = try repo.createRestorePoint(for: profile, name: "Before")
            try Data("current".utf8).write(to: folder.appendingPathComponent("history.bin"))
            try Data("current archive".utf8).write(to: folder.appendingPathComponent("webdata.pbsa"))
            try FileManager.default.removeItem(at: folder.appendingPathComponent("tabs.bin"))
            _ = try repo.restore(point.id, for: profile, at: Date()) { move in
                if move == step { _exit(73) }
            }
            return XCTFail("Child did not stop during replacement")
        }

        for step in 1...4 {
            let directory = base.appendingPathComponent("interrupted-\(step)")
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            child.arguments = ["xctest", "-XCTest", "BrowserCoreTests.RestorePointTests/testUnlockRecoversAtEveryInterruptedRestoreRename",
                               Bundle(for: Self.self).bundlePath]
            var environment = env
            environment["LUMEN_POINT_CRASH_FIXTURE"] = directory.path
            environment["LUMEN_POINT_CRASH_STEP"] = String(step)
            child.environment = environment
            child.standardOutput = FileHandle.nullDevice
            try child.run()
            child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 73)
            let vault = try MasterVault.unlock(in: directory, password: "fixture")
            let reopened = try ProfileRepository.openedAtUnlock(vault: vault)
            let profile = try XCTUnwrap(reopened.list().first?.id)
            let folder = reopened.directory(for: profile)
            XCTAssertEqual(try reopened.loadConfiguration(profile).notes, "one\n\ntwo")
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("history.bin")), Data("current".utf8))
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("webdata.pbsa")), Data("current archive".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("tabs.bin").path))
            XCTAssertFalse(try RestoreWork(repository: reopened, id: profile).needsRecovery())
            let saved = try XCTUnwrap(reopened.restorePoints(for: profile).first { $0.kind == .manual })
            try reopened.restore(saved.id, for: profile)
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("history.bin")), Data("saved".utf8))
        }
    }
    #endif

    func testUnexpectedDirectoryInTheProfileIsPreserved() throws {
        try write("history.bin", "old")
        let point = try repository.createRestorePoint(for: id, name: "Before")
        try write("history.bin", "current")
        let contents = file("tabs.bin").appendingPathComponent("notes")
        try SecureFile.write(Data("keep".utf8), to: contents)
        XCTAssertThrowsError(try repository.restore(point.id, for: id)) {
            XCTAssertEqual($0 as? RestorePointProblem, .damaged)
        }
        XCTAssertEqual(try Data(contentsOf: contents), Data("keep".utf8))
        XCTAssertEqual(read("history.bin"), "current")
        XCTAssertEqual(repository.restorePoints(for: id).map(\.id), [point.id])
    }

    func testPointsAndTheJournalStayOnThisMacEncrypted() async throws {
        // No files of its own: the export below reads the real ones.
        let point = try repository.createRestorePoint(for: id, name: "Secret name")
        try repository.record(.launched, for: id)
        try repository.record(.warmedUp, detail: "14 pages", for: id)
        let description = try Data(contentsOf: repository.restorePointDirectory(point.id, for: id).appendingPathComponent("point.bin"))
        XCTAssertNil(description.range(of: Data("Secret name".utf8)))
        XCTAssertNil(try Data(contentsOf: repository.journalURL(for: id)).range(of: Data("14 pages".utf8)))

        let transport = LocalDirectorySyncTransport(directory: base.appendingPathComponent("server"))
        let report = try await SyncEngine(repository: repository, transport: transport).sync()
        XCTAssertFalse(report.pushed.contains { $0.contains("restore") || $0.contains("journal") }, "\(report.pushed)")

        let exported = base.appendingPathComponent("P.pbprofile")
        try ProfileTransfer.export(id, from: repository, to: exported, password: "transfer", kdf: KDFParameters.generate(iterations: 1_000))
        let imported = try ProfileTransfer.importProfile(from: exported, password: "transfer", into: repository, name: "Copy")
        XCTAssertEqual(repository.restorePoints(for: imported.id), [])
        XCTAssertEqual(try repository.journal(for: imported.id).events, [])

        let counts = repository.counts(for: id, cookies: false)
        XCTAssertEqual(counts.restorePoints, 1)
        XCTAssertEqual(counts.recentEvents.map(\.known), [.warmedUp, .launched], "the newest first")
    }

    func testTheJournalKeepsTheNewestAndKindsItDoesNotKnow() throws {
        var journal = ProfileJournal()
        for index in 0..<(ProfileJournal.maximumEvents + 5) {
            journal.add(ProfileJournal.Event(at: Date(timeIntervalSince1970: Double(index)), kind: .launched, detail: "\(index)"))
        }
        XCTAssertEqual(journal.events.count, ProfileJournal.maximumEvents)
        XCTAssertEqual(journal.events.first?.detail, "5")
        XCTAssertEqual(journal.latest(2).map(\.detail), ["\(ProfileJournal.maximumEvents + 4)", "\(ProfileJournal.maximumEvents + 3)"])
        XCTAssertEqual(ProfileJournal.Event(at: Date(), kind: .proxyChanged, detail: String(repeating: "x", count: 500)).detail.count, 120)

        let later = #"{"events": [{"id": "\#(UUID().uuidString)", "at": "2026-01-01T00:00:00Z", "kind": "somethingNew", "detail": ""}]}"#
        let read = try JSONCoding.decoder.decode(ProfileJournal.self, from: Data(later.utf8))
        XCTAssertNil(read.events.first?.known)
        let written = String(decoding: try JSONCoding.encoder.encode(read), as: UTF8.self)
        XCTAssertTrue(written.contains("somethingNew"), "a later version's event is written back as it was")
    }
}
