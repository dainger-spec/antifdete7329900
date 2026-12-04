#if os(macOS)
import XCTest
@testable import BrowserCore

/// Opt in locally with LUMEN_TEST_DISK_IMAGE=1 swift test --filter RestoreVolumeTests.
/// Only ever fill a newly attached, small disposable volume. No real profile is opened.
final class RestoreVolumeTests: XCTestCase {
    private func image(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    func testUpdateRequestAndOutcomeReportFullDiskAndRetryWithoutReplacingExistingFiles() async throws {
        try await withImage(format: "HFS+", megabytes: 64) { volume in
            let fm = FileManager.default
            let stage = volume.appendingPathComponent("stage")
            try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            let archive = stage.appendingPathComponent("release.zip")
            let data = Data(repeating: 7, count: 1024)
            try data.write(to: archive)
            let item = try UpdateSigner.item(archive: archive, version: "1.1", build: "2", minimumSystemVersion: "14.0",
                                             url: URL(string: "https://example.org/release.zip")!, notes: "",
                                             publishedAt: Date(), privateKey: UpdateSigner.newKey().privateKey)
            var request = UpdateRequest(appPath: "/fixture", archive: archive.lastPathComponent, item: item, requestedAt: Date())
            var outcome = UpdateOutcome(result: .refused, detail: "old", fromBuild: "1", toBuild: "2", version: "1.1", at: Date())
            try request.write(to: stage)
            try outcome.write(to: stage)
            // Oversized synthetic metadata forces the real atomic write to run out of
            // space without leaving the volume too full to inspect the original files.
            let filler = volume.appendingPathComponent("filler")
            try Data().write(to: filler)
            let handle = try FileHandle(forWritingTo: filler)
            let block = Data(repeating: 0, count: 1 << 20)
            for _ in 0..<64 {
                if try freeBytes(volume) < 3 << 20 { break }
                try handle.write(contentsOf: block)
            }
            try handle.synchronize()
            try handle.close()
            XCTAssertLessThan(try freeBytes(volume), 3 << 20)
            let large = String(repeating: "x", count: 4 << 20)
            request.texts = ["test": large]
            outcome.detail = large
            XCTAssertThrowsError(try request.write(to: stage)) { XCTAssertTrue(StorageSpace.exhausted(by: $0), "\($0)") }
            XCTAssertThrowsError(try outcome.write(to: stage)) { XCTAssertTrue(StorageSpace.exhausted(by: $0), "\($0)") }
            XCTAssertNil(try UpdateRequest.read(from: stage).texts)
            XCTAssertEqual(UpdateOutcome.read(from: stage)?.detail, "old")
            XCTAssertEqual(try Data(contentsOf: archive), data)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: stage.path).sorted(), ["outcome.json", "release.zip", "request.json"])
            try fm.removeItem(at: filler)
            try request.write(to: stage)
            try outcome.write(to: stage)
            XCTAssertEqual(try UpdateRequest.read(from: stage).texts?["test"]?.count, large.count)
            XCTAssertEqual(UpdateOutcome.read(from: stage)?.detail.count, large.count)
        }
    }

    /// A full disk can also stop *repair* of either move record. Model the
    /// committed on-disk states explicitly and exercise the real startup path.
    func testFullVolumeDuringMoveRecordRepair() async throws {
        try await withImage(format: "HFS+", megabytes: 64) { volume in
            let fm = FileManager.default
            let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: base) }
            let vault = try MasterVault.create(in: base.appendingPathComponent("source"),
                                               password: "fixture", iterations: 1000)
            let source = try ProfileRepository(vault: vault)
            var config = ProfileConfiguration()
            config.notes = "Survives both failed repairs"
            let profile = try source.create(name: "Reading", configuration: config).id
            let folder = base.appendingPathComponent("sync")
            let remote = LocalDirectorySyncTransport(directory: folder)
            _ = try await SyncEngine(repository: source, transport: remote).sync()
            let root = volume.appendingPathComponent("destination")
            let header = try await VaultRestore.header(at: remote)
            let staged = try VaultRestore.open(header, password: "fixture", root: root).vault
            _ = try await VaultRestore.download(into: staged, from: remote, target: nil)
            try fm.moveItem(at: folder, to: base.appendingPathComponent("offline"))
            let primary = staged.root.appendingPathComponent(VaultRestore.journalName)
            let receipt = staged.root.appendingPathComponent(VaultRestore.receiptName)
            let digest = try Data(contentsOf: receipt)
            let journal = VaultRestore.Journal(format: 2, names: try VaultRestore.namesToMove(in: staged.root),
                                               checksum: digest)
            let bytes = try JSONEncoder().encode(journal)
            try SecureFile.write(bytes, to: primary)
            try FileLock.withExclusiveLock(on: root.appendingPathComponent(".vault-restore")) {}
            let filler = volume.appendingPathComponent("filler")
            try Data().write(to: filler)
            func failOnFullVolume() throws {
                let file = try FileHandle(forWritingTo: filler)
                defer { try? file.close() }
                do {
                    for _ in 0..<128 {
                        let free = try freeBytes(volume)
                        if free < 4096 { break }
                        try file.write(contentsOf: Data(repeating: 7, count: min(Int(free), 1 << 20)))
                    }
                    try file.synchronize()
                } catch {
                    XCTAssertTrue(StorageSpace.exhausted(by: error), "\(error)")
                }
                XCTAssertLessThan(try freeBytes(volume), 4096)
                XCTAssertThrowsError(try VaultRestore.recoverInterruptedMove(in: root)) {
                    XCTAssertTrue(StorageSpace.exhausted(by: $0), "\($0)")
                }
                XCTAssertTrue(VaultRestore.needsMoveRecovery(in: root))
                XCTAssertFalse(MasterVault.exists(in: root))
                XCTAssertTrue(MasterVault.exists(in: staged.root))
                XCTAssertThrowsError(try VaultRestore.discardStagingBecauseThePersonAsked(header.vaultID, in: root))
                try file.truncate(atOffset: 0)
            }

            // The primary committed, but no space remains to replace the receipt.
            try failOnFullVolume()
            XCTAssertEqual(try Data(contentsOf: primary), bytes)
            XCTAssertEqual(try Data(contentsOf: receipt), digest)
            XCTAssertEqual(try VaultRestore.namesToMove(in: staged.root), journal.names)
            try VaultRestore.writeCommittedReceipt(journal, in: staged.root)
            let mirror = try Data(contentsOf: receipt)
            let first = try XCTUnwrap(journal.names.first)
            try fm.moveItem(at: staged.root.appendingPathComponent(first), to: root.appendingPathComponent(first))
            let damaged = Data("broken".utf8)
            try damaged.write(to: primary)

            // Startup can preserve the broken original but cannot write its replacement.
            try failOnFullVolume()
            XCTAssertEqual(try Data(contentsOf: receipt), mirror)
            XCTAssertTrue(try VaultRestore.recoverInterruptedMove(in: root))
            XCTAssertFalse(VaultRestore.needsMoveRecovery(in: root))
            let kept = try fm.contentsOfDirectory(at: staged.root, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".damaged-move-") }
            XCTAssertEqual(kept.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(kept.first)), damaged)
            let opened = try MasterVault.unlock(in: root, password: "fixture")
            let repo = try ProfileRepository.openedAtUnlock(vault: opened)
            XCTAssertEqual(try repo.loadConfiguration(profile).notes, config.notes)
        }
    }

    /// Two real short writes in the same restore. Only fill the bounded test image.
    func testFolderRestoreResumesAfterFullDownloadAndFullMoveJournal() async throws {
        try await withImage(format: "HFS+", megabytes: 64) { volume in
            let fm = FileManager.default
            let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: base, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: base) }
            let source = try ProfileRepository(vault: MasterVault.create(
                in: base.appendingPathComponent("source"), password: "fixture", iterations: 1000))
            let id = try source.create(name: "Reading", configuration: ProfileConfiguration()).id
            let date = Date(timeIntervalSince1970: 1700000000)
            let title = String(repeating: "a", count: 480)
            let entries = (0..<7000).map { i in
                Bookmark(id: UUID(), title: title, url: "https://example.org/\(i)", position: Double(i),
                         createdAt: date, updatedAt: date)
            }
            try BookmarkStore.file(url: source.bookmarksURL(for: id), profileID: id,
                                   profileKey: source.profileKey(for: id)).save(BookmarkDocument(bookmarks: entries))
            let folder = base.appendingPathComponent("sync")
            let remote = LocalDirectorySyncTransport(directory: folder)
            _ = try await SyncEngine(repository: source, transport: remote).sync()
            func snapshot() throws -> [String: Data] {
                let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
            }
            let original = try snapshot()
            XCTAssertFalse(original.isEmpty)
            let root = volume.appendingPathComponent("destination")
            let header = try await VaultRestore.header(at: remote)
            let target = DeviceSettings.SyncTarget.folder(bookmark: Data([1]), path: folder.path)
            let stage = try VaultRestore.open(header, password: "fixture", root: root)
            let fresh = volume.appendingPathComponent("fresh")
            let freshStage = VaultRestore.stagingDirectory(for: header.vaultID, in: fresh)
            try fm.createDirectory(at: freshStage, withIntermediateDirectories: true)
            let unrelated = root.appendingPathComponent("keep.txt")
            try Data("keep".utf8).write(to: unrelated)
            let filler = volume.appendingPathComponent("filler")
            try Data().write(to: filler)
            let file = try FileHandle(forWritingTo: filler)
            defer { try? file.close() }
            for _ in 0..<64 {
                if try freeBytes(volume) < 3 << 20 { break }
                try file.write(contentsOf: Data(repeating: 7, count: 1 << 20))
            }
            try file.synchronize()
            XCTAssertLessThan(try freeBytes(volume), 3 << 20)
            do {
                _ = try await VaultRestore.download(into: stage.vault, from: remote, target: target)
                XCTFail("The large bookmark file must not fit")
            } catch {
                XCTAssertEqual(error as? VaultRestore.Problem, .diskFull, "\(error)")
            }
            XCTAssertFalse(MasterVault.exists(in: root))
            XCTAssertFalse(VaultRestore.needsMoveRecovery(in: root))
            XCTAssertTrue(try snapshot() == original)
            let partial = try ProfileRepository(vault: stage.vault)
            XCTAssertEqual(partial.list().map(\.id), [id])
            XCTAssertFalse(fm.fileExists(atPath: partial.bookmarksURL(for: id).path))
            try file.truncate(atOffset: 0)
            try file.seek(toOffset: 0)
            let resumed = try VaultRestore.open(header, password: "fixture", root: root)
            XCTAssertTrue(resumed.continued)
            let result = try await VaultRestore.download(into: resumed.vault, from: remote, target: target)
            XCTAssertEqual(result.profiles.map(\.id), [id])
            do {
                _ = try await VaultRestore.install(resumed.vault, root: root) {
                    // Consume the remaining blocks after verification, just before move.json.
                    do {
                        for _ in 0..<128 {
                            guard let free = VaultRestore.freeBytes(at: volume), free >= 4096 else { break }
                            try file.write(contentsOf: Data(repeating: 7, count: min(Int(free), 1 << 20)))
                        }
                        try file.synchronize()
                    } catch {
                        XCTAssertTrue(StorageSpace.exhausted(by: error), "\(error)")
                    }
                }
                XCTFail("Installation must stop before moving any file")
            } catch {
                XCTAssertEqual(error as? VaultRestore.Problem, .diskFull, "\(error)")
            }
            XCTAssertLessThan(try freeBytes(volume), 4096)
            // Another restore cannot even write its first header. It must still be retryable.
            XCTAssertThrowsError(try VaultRestore.open(header, password: "fixture", root: fresh)) {
                XCTAssertEqual($0 as? VaultRestore.Problem, .diskFull, "\($0)")
            }
            XCTAssertFalse(MasterVault.exists(in: freshStage))
            XCTAssertFalse(MasterVault.exists(in: root))
            XCTAssertTrue(MasterVault.exists(in: resumed.vault.root))
            XCTAssertFalse(VaultRestore.needsMoveRecovery(in: root))
            try file.truncate(atOffset: 0)
            XCTAssertFalse(try VaultRestore.open(header, password: "fixture", root: fresh).continued)
            _ = try await VaultRestore.install(resumed.vault, root: root, committing: {})
            let vault = try MasterVault.unlock(in: root, password: "fixture")
            let restored = try ProfileRepository.openedAtUnlock(vault: vault)
            let bookmarks = try restored.bookmarkStore(for: id, key: restored.profileKey(for: id))
            XCTAssertTrue(bookmarks.all() == entries)
            XCTAssertEqual(try DeviceSettings.load(from: vault).syncTarget, target)
            XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep".utf8))
            XCTAssertTrue(try snapshot() == original)
            let next = try await SyncEngine(repository: restored, transport: remote).sync()
            XCTAssertFalse(next.startedOver)
            XCTAssertTrue(next.resolvedConflicts.isEmpty)
        }
    }

    func testFullVolumePreservesLiveFilesAndAllowsRetry() async throws {
        try await withImage(format: "HFS+", megabytes: 64, exercise)
    }

    func testInterruptedSealAndExportKeepPreviousFilesUntilRetry() async throws {
        try await withImage(format: "HFS+", megabytes: 128) { volume in
            let fm = FileManager.default
            let root = volume.appendingPathComponent("vault")
            let repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "fixture", iterations: 1000))
            let id = try repo.create(name: "Packing", configuration: ProfileConfiguration()).id
            let key = try repo.profileKey(for: id)
            let home = volume.appendingPathComponent("working")
            try fm.createDirectory(at: home, withIntermediateDirectories: false)
            let file = home.appendingPathComponent("sample")
            let archive = repo.safariHomeArchiveURL(for: id)
            let export = volume.appendingPathComponent("export")
            let label = ProfileTransfer.safariHomeLabel
            let filler = volume.appendingPathComponent("filler")
            func restrictSpace() throws {
                try Data().write(to: filler)
                let handle = try FileHandle(forWritingTo: filler)
                defer { try? handle.close() }
                let block = Data(repeating: 8, count: 1 << 20)
                for _ in 0..<128 {
                    if try freeBytes(volume) <= 3 << 20 { break }
                    try handle.write(contentsOf: block)
                }
                try handle.synchronize()
                let free = try freeBytes(volume)
                XCTAssertGreaterThan(free, 1 << 20)
                XCTAssertLessThanOrEqual(free, 3 << 20)
            }
            func requireFullDisk(_ error: Error) {
                let ns = error as NSError
                XCTAssertTrue((ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC))
                              || (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError),
                              "Expected a full disk, got \(ns)")
            }
            func seal() throws {
                try EncryptedDirectoryArchive.seal(roots: [label: home], to: archive, key: key)
            }
            func saveExport() throws {
                try ProfileTransfer.export(id, from: repo, to: export, password: "fixture",
                                           kdf: .generate(iterations: 1000))
            }
            try Data("previous".utf8).write(to: file)
            try seal()
            try saveExport()
            let priorArchive = try Data(contentsOf: archive)
            let priorExport = try Data(contentsOf: export)
            let latest = Data(repeating: 37, count: 12 << 20)
            try latest.write(to: file)
            try restrictSpace()
            let folder = archive.deletingLastPathComponent()
            let beforeSeal = try Set(fm.contentsOfDirectory(atPath: folder.path))
            XCTAssertThrowsError(try seal()) { requireFullDisk($0) }
            XCTAssertEqual(try Set(fm.contentsOfDirectory(atPath: folder.path)), beforeSeal)
            XCTAssertEqual(try Data(contentsOf: archive), priorArchive)
            XCTAssertEqual(try Data(contentsOf: file), latest)
            XCTAssertThrowsError(try EncryptedDirectoryArchive.sealRecording(roots: [label: home], to: archive,
                                                                             key: key, profile: id)) { requireFullDisk($0) }
            XCTAssertEqual(try Data(contentsOf: archive), priorArchive)
            XCTAssertEqual(try Data(contentsOf: file), latest)
            try fm.removeItem(at: filler)
            try EncryptedDirectoryArchive.sealRecording(roots: [label: home], to: archive, key: key, profile: id)
            let updatedArchive = try Data(contentsOf: archive)
            try restrictSpace()
            let beforeExport = try Set(fm.contentsOfDirectory(atPath: volume.path))
            XCTAssertThrowsError(try saveExport()) { requireFullDisk($0) }
            XCTAssertEqual(try Set(fm.contentsOfDirectory(atPath: volume.path)), beforeExport)
            XCTAssertEqual(try Data(contentsOf: export), priorExport)
            XCTAssertEqual(try Data(contentsOf: archive), updatedArchive)
            try fm.removeItem(at: filler)
            try saveExport()
            let target = try ProfileRepository(vault: MasterVault.create(in: volume.appendingPathComponent("target"),
                                                                          password: "fixture", iterations: 1000))
            let added = try ProfileTransfer.importProfile(from: export, password: "fixture", into: target)
            let restored = volume.appendingPathComponent("restored")
            try EncryptedDirectoryArchive.unseal(from: target.safariHomeArchiveURL(for: added.id),
                                                 key: target.profileKey(for: added.id), destinations: [label: restored])
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("sample")), latest)
        }
    }

    func testAPFSClonesFitWhenFullCopiesWouldNot() async throws {
        try await withImage(format: "APFS", megabytes: 128) { volume in
            let repo = try ProfileRepository(vault: MasterVault.create(in: volume.appendingPathComponent("vault"),
                                                                       password: "fixture", iterations: 1_000))
            let id = try repo.create(name: "Clone fixture", configuration: ProfileConfiguration()).id
            let history = repo.directory(for: id).appendingPathComponent("history.bin")
            let original = Data(repeating: 7, count: 24 << 20)
            try original.write(to: history)
            let saved = try repo.createRestorePoint(for: id, name: "Before")
            let current = Data("current".utf8)
            try current.write(to: history)
            let filler = volume.appendingPathComponent("filler")
            let block = Data(repeating: 8, count: 1 << 20)
            try Data().write(to: filler)
            let handle = try FileHandle(forWritingTo: filler)
            for _ in 0..<128 {
                if try freeBytes(volume) <= 14 << 20 { break }
                try handle.write(contentsOf: block)
            }
            try handle.synchronize()
            try handle.close()
            XCTAssertLessThan(try freeBytes(volume), original.count)
            let undo = try repo.restore(saved.id, for: id)
            XCTAssertEqual(try Data(contentsOf: history), original)
            try repo.restore(undo.id, for: id)
            XCTAssertEqual(try Data(contentsOf: history), current)
        }
    }

    func testMachineStorageOnVolumeWithoutClonesCountsWholeFile() async throws {
        try await withImage(format: "HFS+", megabytes: 96) { volume in
            let base = volume.appendingPathComponent("base")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let file = base.appendingPathComponent("disk.img")
            try Data(repeating: 5, count: 4 << 20).write(to: file)
            let usage = VMLibrary.baseAllocation(of: base)
            XCTAssertGreaterThanOrEqual(usage.total, 4 << 20)
            if let own = usage.privateBytes { XCTAssertEqual(own, usage.total) }
            XCTAssertEqual(VMLibrary.allocatedSize(of: base, ownOnly: true), usage.total)
            print("HFS allocated=\(usage.total) private=\(String(describing: usage.privateBytes))")
        }
    }

    /// A VM disk can be much larger than its private blocks. Compare the
    /// library's measurement with the free space change on a quiet volume.
    func testMachineClonePrivateBlocksAndSpaceReturnedByRemoval() async throws {
        try await withImage(format: "APFS", megabytes: 512) { volume in
            let fm = FileManager.default
            let library = VMLibrary(root: volume)
            let base = library.base
            let first = library.machine(for: UUID()), second = library.machine(for: UUID())
            for files in [base, first, second] {
                try fm.createDirectory(at: files.directory, withIntermediateDirectories: true)
            }
            let mib = Int64(1 << 20)
            let chunk = Data(repeating: 1, count: Int(mib))
            try Data().write(to: base.disk)
            let writer = try FileHandle(forWritingTo: base.disk)
            for _ in 0..<96 { try writer.write(contentsOf: chunk) }
            try writer.truncate(atOffset: 64 << 30)
            try writer.synchronize()
            try writer.close()
            for machine in [first, second] {
                guard clonefile(base.disk.path, machine.disk.path, 0) == 0 else { throw POSIXError(.EIO) }
                XCTAssertLessThan(VMLibrary.allocatedSize(of: machine.directory, ownOnly: true), mib)
            }
            let edit = try FileHandle(forWritingTo: first.disk)
            for _ in 0..<32 { try edit.write(contentsOf: chunk) }
            try edit.synchronize()
            try edit.close()
            let sleep = first.directory.appendingPathComponent("state.vzvmsave")
            try Data(repeating: 2, count: 16 << 20).write(to: sleep)
            func remove(_ directory: URL, expecting expected: Int64) async throws {
                let counted = VMLibrary.allocatedSize(of: directory, ownOnly: true)
                let allocated = VMLibrary.allocatedSize(of: directory)
                XCTAssertEqual(counted, expected, accuracy: mib)
                let before = Int64(try freeBytes(volume))
                try fm.removeItem(at: directory)
                var returned = Int64(try freeBytes(volume)) - before
                // APFS can defer reclamation until its transaction commits.
                for _ in 0..<50 where abs(returned - counted) > 4 * mib {
                    try await Task.sleep(for: .milliseconds(100))
                    returned = Int64(try freeBytes(volume)) - before
                }
                print("APFS allocated=\(allocated) private=\(counted) returned=\(returned)")
                XCTAssertEqual(returned, counted, accuracy: 4 * mib)
            }
            let shared = VMLibrary.baseAllocation(of: base.directory)
            XCTAssertEqual(shared.total, 96 * mib, accuracy: mib)
            XCTAssertEqual(try XCTUnwrap(shared.privateBytes), 0, accuracy: mib)
            try await remove(first.directory, expecting: 48 * mib)
            try await remove(base.directory, expecting: 0)
            let last = VMLibrary.baseAllocation(of: second.directory)
            XCTAssertEqual(try XCTUnwrap(last.privateBytes), 96 * mib, accuracy: mib)
            try await remove(second.directory, expecting: 96 * mib)
            XCTAssertNil(VMLibrary.baseAllocation(of: second.directory).privateBytes)
        }
    }

    private func freeBytes(_ volume: URL) throws -> Int {
        // URL resource values can be cached across writes. Read the current filesystem count.
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: volume.path)
        return try XCTUnwrap(attributes[.systemFreeSize] as? NSNumber).intValue
    }

    private func withImage(format: String, megabytes: Int, _ body: (URL) async throws -> Void) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LUMEN_TEST_DISK_IMAGE"] == "1")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("lumen-volume-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let disk = root.appendingPathComponent("test.dmg")
        let volume = root.appendingPathComponent("volume")
        try image(["create", "-size", "\(megabytes)m", "-fs", format, "-volname", "LumenFixture", disk.path])
        try image(["attach", "-nobrowse", "-noautoopen", "-mountpoint", volume.path, disk.path])
        do {
            let info = try volume.resourceValues(forKeys: [.isVolumeKey, .volumeTotalCapacityKey])
            guard info.isVolume == true,
                  let capacity = info.volumeTotalCapacity, capacity > 0, capacity <= megabytes << 20 else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            try await body(volume)
        } catch {
            try image(["detach", volume.path])
            try fm.removeItem(at: root)
            throw error
        }
        // Do not recursively remove anything if detach fails.
        try image(["detach", volume.path])
        try fm.removeItem(at: root)
    }

    private func exercise(_ volume: URL) async throws {
        let root = volume.appendingPathComponent("vault")
        let repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "fixture", iterations: 1_000))
        var config = ProfileConfiguration()
        config.notes = "first\n\nlast"
        let id = try repo.create(name: "Space fixture", configuration: config).id
        let empty = try repo.create(name: "No points yet", configuration: ProfileConfiguration()).id
        let history = repo.directory(for: id).appendingPathComponent("history.bin")
        let original = Data(repeating: 5, count: 6 << 20)
        try original.write(to: history)
        let saved = try repo.createRestorePoint(for: id, name: "Large")
        let current = Data("current".utf8)
        try current.write(to: history)
        let tabs = OpenTabs(windows: [.init(tabs: [URL(string: "https://example.org/one")!,
                                                  URL(string: "https://example.org/two")!], selected: 1)])
        try repo.saveOpenTabs(tabs, for: id)
        let settingsFile = try DeviceSettings.file(for: repo.vault)
        let settingsPath = try XCTUnwrap(settingsFile.url)
        let earlier = try JSONSerialization.data(withJSONObject: ["pinnedProfiles": [id.uuidString]])
        let originalSettings = try AEAD.seal(earlier, key: settingsFile.key, aad: settingsFile.aad)
        try SecureFile.write(originalSettings, to: settingsPath)
        let filler = volume.appendingPathComponent("filler")
        try Data().write(to: filler)
        let handle = try FileHandle(forWritingTo: filler)
        let block = Data(repeating: 8, count: 1 << 20)
        for _ in 0..<64 {
            if try freeBytes(volume) <= 2 << 20 { break }
            try handle.write(contentsOf: block)
        }
        XCTAssertThrowsError(try repo.restore(saved.id, for: id)) {
            XCTAssertEqual($0 as? RestorePointProblem, .insufficientSpace, "Unexpected error: \($0)")
        }
        XCTAssertEqual(try Data(contentsOf: history), current)
        XCTAssertEqual(repo.restorePoints(for: id).map(\.id), [saved.id])
        // Exhaust the remaining space and attempt a normal atomic settings/tabs save.
        do {
            for _ in 0..<1024 { try handle.write(contentsOf: Data(repeating: 9, count: 4096)) }
            XCTFail("Expected the disposable volume to fill")
        } catch {
            XCTAssertLessThan(try freeBytes(volume), 4096)
        }
        try handle.close()
        XCTAssertThrowsError(try repo.createRestorePoint(for: empty, name: "No space for metadata")) {
            XCTAssertEqual($0 as? RestorePointProblem, .insufficientSpace, "Unexpected error: \($0)")
        }
        XCTAssertTrue(repo.restorePoints(for: empty).isEmpty)
        var warned = false
        let retained = try DeviceSettings.loadAtUnlock(from: repo.vault) { warned = true }
        XCTAssertTrue(warned)
        XCTAssertEqual(retained.pinnedProfiles, [id])
        XCTAssertEqual(try Data(contentsOf: settingsPath), originalSettings)
        var changed = config
        changed.notes = String(repeating: "new", count: 300)
        XCTAssertThrowsError(try repo.saveConfiguration(changed, for: id))
        XCTAssertThrowsError(try repo.saveOpenTabs(OpenTabs(windows: []), for: id))
        let updated = OpenTabs(windows: [.init(tabs: tabs.windows[0].tabs, selected: 0)])
        try await checkAutosave(repo, id, old: tabs, updated: updated, filler: filler)
        let upgraded = try DeviceSettings.loadAtUnlock(from: repo.vault) { XCTFail("Retry failed with space available") }
        XCTAssertEqual(upgraded, retained)
        XCTAssertEqual(try DocumentFormat.declared(in: settingsFile.open(Data(contentsOf: settingsPath))), 3)
        let reopened = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
        try reopened.createRestorePoint(for: empty, name: "Space available")
        XCTAssertEqual(try reopened.loadConfiguration(id).notes, config.notes)
        XCTAssertEqual(try reopened.openTabs(for: id)?.windows, updated.windows)
        let undo = try reopened.restore(saved.id, for: id)
        XCTAssertEqual(try Data(contentsOf: history), original)
        XCTAssertNil(try reopened.openTabs(for: id))
        try reopened.restore(undo.id, for: id)
        XCTAssertEqual(try Data(contentsOf: history), current)
        XCTAssertEqual(try reopened.openTabs(for: id)?.windows, updated.windows)
        try reopened.saveConfiguration(changed, for: id)
        XCTAssertEqual(try reopened.loadConfiguration(id).notes, changed.notes)
    }
    /// Keep the profile open across a real failed atomic write. Freeing space
    /// alone must be enough for the pending layout to reach disk.
    @MainActor private func checkAutosave(_ repo: ProfileRepository, _ id: UUID, old: OpenTabs,
                                         updated: OpenTabs, filler: URL) async throws {
        var failed = false
        let writer = OpenTabsAutosave(delay: .milliseconds(10), retry: .milliseconds(100),
                                      write: { try repo.saveOpenTabs($0, for: id) },
                                      failed: { _ in failed = true })
        writer.request { updated }
        do {
            for _ in 0..<300 {
                if failed { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(failed)
            XCTAssertEqual(try repo.openTabs(for: id)?.windows, old.windows)
            try FileManager.default.removeItem(at: filler)
            for _ in 0..<300 {
                if try repo.openTabs(for: id)?.windows == updated.windows { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(try repo.openTabs(for: id)?.windows, updated.windows)
        } catch {
            await writer.finish(with: nil)
            throw error
        }
        await writer.finish(with: nil)
    }
}
#endif
