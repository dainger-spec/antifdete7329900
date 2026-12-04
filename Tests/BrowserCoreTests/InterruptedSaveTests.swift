#if DEBUG && os(macOS)
import XCTest
@testable import BrowserCore

/// Stop a writer without unwinding it. Check the on-disk result through the
/// normal unlock path and a second independent copy synced via a local folder.
final class InterruptedSaveTests: XCTestCase {
    private static let old = "One\n\nTwo\n"
    private static let new = "Исправлено\n\nThree 📝\n"
    private static func tabs(_ changed: Bool) -> OpenTabs {
        let pages = (0..<(changed ? 30 : 5)).map { URL(string: "https://example.invalid/\($0)")! }
        return OpenTabs(windows: [.init(tabs: pages, selected: changed ? 18 : 1)])
    }

    private func interrupt(_ test: String, root: URL, file: String, after: Bool) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "BrowserCoreTests.InterruptedSaveTests/\(test)",
                           Bundle(for: Self.self).bundlePath]
        var environment = ProcessInfo.processInfo.environment
        environment["LUMEN_SAVE_FIXTURE"] = root.path
        environment["LUMEN_SAVE_FILE"] = file
        environment["LUMEN_SAVE_AFTER"] = after ? "1" : "0"
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 73, "\(file), after = \(after)")
    }

    private func writer(root: URL, file: String, after: Bool) throws {
        let repo = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
        let id = try XCTUnwrap(repo.list().first?.id)
        let expected: SecureFile.WriteStep = after ? .replaced : .prepared
        try SecureFile.$observeWrite.withValue({ url, step in
            if url.lastPathComponent == file && step == expected { _exit(73) }
        }) {
            if file == "tabs.bin" {
                try repo.saveOpenTabs(Self.tabs(true), for: id)
            } else {
                var config = try repo.loadConfiguration(id)
                config.notes = Self.new
                try repo.saveConfiguration(config, for: id)
            }
        }
        XCTFail("No interruption at \(file)")
    }

    /// Use a real encrypted stream as the payload. Exit without running the
    /// pending writer's deinit, before and after publishing the replacement.
    func testReviewAfterInterruptedArchivePublication() throws {
        let env = ProcessInfo.processInfo.environment
        if let path = env["LUMEN_SAVE_FIXTURE"], let stage = env["LUMEN_SAVE_FILE"] {
            let root = URL(fileURLWithPath: path)
            let repo = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
            let id = try XCTUnwrap(repo.list().first?.id)
            let bytes = try Data(contentsOf: root.appendingPathComponent("replacement"))
            let pending = try SecureFile.PendingArchive(beside: repo.webDataArchiveURL(for: id))
            try withExtendedLifetime(pending) {
                try pending.handle.write(contentsOf: stage == "partial" ? Data(bytes.prefix(bytes.count / 2)) : bytes)
                try pending.handle.synchronize()
                if env["LUMEN_SAVE_AFTER"] == "1" { try pending.publish() }
                _exit(73)
            }
        }

        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("lumen-archive-\(UUID())")
        defer { try? fm.removeItem(at: base) }
        for stage in ["partial", "ready", "published"] {
            let published = stage == "published"
            let root = base.appendingPathComponent(stage)
            let repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "fixture", iterations: 1_000))
            let id = try repo.create(name: "Notebook", configuration: ProfileConfiguration()).id
            let key = try repo.profileKey(for: id)
            let destination = repo.webDataArchiveURL(for: id)
            let input = root.appendingPathComponent("input")
            let note = input.appendingPathComponent("note")
            try fm.createDirectory(at: input, withIntermediateDirectories: false)
            try Data(Self.old.utf8).write(to: note)
            try EncryptedDirectoryArchive.seal(roots: ["data": input], to: destination, key: key)
            try Data(Self.new.utf8).write(to: note)
            let replacement = root.appendingPathComponent("replacement")
            try EncryptedDirectoryArchive.seal(roots: ["data": input], to: replacement, key: key)

            try interrupt("testReviewAfterInterruptedArchivePublication", root: root, file: stage, after: published)
            let reopened = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
            let review = ArchiveStagingReview.inspect(reopened.profilesDirectory)
            XCTAssertFalse(review.incomplete)
            XCTAssertEqual(review.count, published ? 0 : 1)
            XCTAssertEqual(review.profiles, published ? [] : [id])
            let output = root.appendingPathComponent("restored")
            try EncryptedDirectoryArchive.unseal(from: destination, key: reopened.profileKey(for: id), destinations: ["data": output])
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("note")), Data((published ? Self.new : Self.old).utf8))
            if !published {
                let candidates = try fm.contentsOfDirectory(at: repo.directory(for: id), includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix(".webdata.pbsa.") }
                XCTAssertEqual(candidates.count, 1)
                let expected = try Data(contentsOf: replacement)
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(candidates.first)),
                               stage == "partial" ? Data(expected.prefix(expected.count / 2)) : expected)
            }
        }
    }

    func testInterruptedSettingsIndexAndTabs() async throws {
        let env = ProcessInfo.processInfo.environment
        if let path = env["LUMEN_SAVE_FIXTURE"], let file = env["LUMEN_SAVE_FILE"] {
            try writer(root: URL(fileURLWithPath: path), file: file, after: env["LUMEN_SAVE_AFTER"] == "1")
            return
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-write-\(UUID())")
        defer { try? FileManager.default.removeItem(at: base) }
        for file in ["config.bin", "index.bin", "tabs.bin"] {
            for after in [false, true] {
                let label = "\(file)-\(after ? "after" : "before")"
                let folder = base.appendingPathComponent(label)
                let root = folder.appendingPathComponent("MacA")
                let remote = LocalDirectorySyncTransport(directory: folder.appendingPathComponent("Sync"))
                let repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "fixture", iterations: 1_000))
                var config = ProfileConfiguration()
                config.notes = Self.old
                let id = try repo.create(name: "Notebook", configuration: config).id
                try repo.saveOpenTabs(Self.tabs(false), for: id)
                _ = try await SyncEngine(repository: repo, transport: remote).sync()
                let copy = try ProfileRepository(vault: await SyncEngine.bootstrap(transport: remote,
                    root: folder.appendingPathComponent("MacB"), password: "fixture"))
                let second = try SyncEngine(repository: copy, transport: remote)
                _ = try await second.sync()
                XCTAssertEqual(try copy.loadConfiguration(id).notes, Self.old, label)

                try interrupt("testInterruptedSettingsIndexAndTabs", root: root, file: file, after: after)
                let reopened = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
                XCTAssertEqual(reopened.list().map(\.id), [id], label)
                // The configuration is already replaced when the summary revision is saved.
                let note = file == "index.bin" || (file == "config.bin" && after) ? Self.new : Self.old
                let windows = Self.tabs(file == "tabs.bin" && after).windows
                XCTAssertEqual(try reopened.loadConfiguration(id).notes, note, label)
                XCTAssertEqual(try reopened.openTabs(for: id)?.windows, windows, label)
                let first = try SyncEngine(repository: reopened, transport: remote)
                _ = try await first.sync()
                _ = try await second.sync()
                XCTAssertEqual(try copy.loadConfiguration(id).notes, note, label)
                XCTAssertNil(try copy.openTabs(for: id), label)

                config.notes = "Retry\n\n" + Self.new
                try reopened.saveConfiguration(config, for: id)
                try reopened.saveOpenTabs(Self.tabs(true), for: id)
                _ = try await first.sync()
                _ = try await second.sync()
                XCTAssertEqual(try copy.loadConfiguration(id).notes, config.notes, label)
                let again = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
                XCTAssertEqual(try again.loadConfiguration(id).notes, config.notes, label)
                XCTAssertEqual(try again.openTabs(for: id)?.windows, Self.tabs(true).windows, label)
            }
        }
    }

    /// Before the move journal is committed, only an explicit resume may install
    /// the vault. After that commit, startup must finish even without the folder.
    func testInterruptedFolderRestoreAndJournal() async throws {
        let env = ProcessInfo.processInfo.environment
        if let path = env["LUMEN_SAVE_FIXTURE"], let file = env["LUMEN_SAVE_FILE"] {
            let root = URL(fileURLWithPath: path)
            let remote = LocalDirectorySyncTransport(directory: root.deletingLastPathComponent().appendingPathComponent("Sync"))
            let step: SecureFile.WriteStep = env["LUMEN_SAVE_AFTER"] == "1" ? .replaced : .prepared
            if file == "repair" {
                _ = try SecureFile.$observeWrite.withValue({ url, event in
                    if url.lastPathComponent == VaultRestore.journalName && event == step { _exit(73) }
                }) { try VaultRestore.recoverInterruptedMove(in: root) }
                return XCTFail("Repair did not stop")
            }
            try await SecureFile.$observeWrite.withValue({ url, event in
                guard url.lastPathComponent == file && event == step else { return }
                if file == VaultRestore.receiptName {
                    let main = url.deletingLastPathComponent().appendingPathComponent(VaultRestore.journalName)
                    if !FileManager.default.fileExists(atPath: main.path) { return }
                }
                _exit(73)
            }) {
                let header = try await VaultRestore.header(at: remote)
                let staged = try VaultRestore.open(header, password: "fixture", root: root)
                _ = try await VaultRestore.download(into: staged.vault, from: remote, target: nil)
                _ = try VaultRestore.moveIntoPlace(staged.vault, root: root)
            }
            return XCTFail("Restore did not stop at \(file)")
        }

        let base = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-restore-\(UUID())")
        defer { try? FileManager.default.removeItem(at: base) }
        let source = try ProfileRepository(vault: MasterVault.create(in: base.appendingPathComponent("Source"),
                                                                    password: "fixture", iterations: 1_000))
        var config = ProfileConfiguration()
        config.notes = Self.new
        let id = try source.create(name: "Notebook", configuration: config).id
        let folder = base.appendingPathComponent("Sync")
        let remote = LocalDirectorySyncTransport(directory: folder)
        _ = try await SyncEngine(repository: source, transport: remote).sync()
        let header = try await VaultRestore.header(at: remote)
        func contents() throws -> [String: Data] {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        }
        let original = try contents()
        XCTAssertFalse(original.isEmpty)
        for file in ["config.bin", VaultRestore.journalName, VaultRestore.receiptName] {
            for after in [false, true] {
                let root = base.appendingPathComponent("\(file)-\(after)")
                try interrupt("testInterruptedFolderRestoreAndJournal", root: root, file: file, after: after)
                XCTAssertFalse(MasterVault.exists(in: root))
                if (file == VaultRestore.journalName && after) || file == VaultRestore.receiptName {
                    let offline = base.appendingPathComponent("Offline")
                    try FileManager.default.moveItem(at: folder, to: offline)
                    if file == VaultRestore.receiptName {
                        try checkCommittedCopy(root: root, id: header.vaultID, mirrored: after)
                    } else {
                        try checkSplitMove(root: root, id: header.vaultID)
                    }
                    try FileManager.default.moveItem(at: offline, to: folder)
                } else {
                    XCTAssertFalse(VaultRestore.finishInterruptedMoves(in: root))
                    XCTAssertFalse(MasterVault.exists(in: root))
                    let resumed = try VaultRestore.open(header, password: "fixture", root: root)
                    XCTAssertTrue(resumed.continued)
                    let result = try await VaultRestore.download(into: resumed.vault, from: remote, target: nil)
                    XCTAssertTrue(result.withoutSettings.isEmpty)
                    _ = try VaultRestore.moveIntoPlace(resumed.vault, root: root)
                }
                XCTAssertFalse(VaultRestore.finishInterruptedMoves(in: root))
                let vault = try MasterVault.unlock(in: root, password: "fixture")
                let reopened = try ProfileRepository.openedAtUnlock(vault: vault)
                XCTAssertEqual(reopened.list().map(\.id), [id])
                XCTAssertEqual(try reopened.loadConfiguration(id).notes, Self.new)
                XCTAssertEqual(try contents(), original)
            }
        }
    }

    /// The child has committed move.json and was stopped on either side of the
    /// receipt replacement. The original sync directory is offline throughout.
    private func checkCommittedCopy(root: URL, id: UUID, mirrored: Bool) throws {
        let fm = FileManager.default
        let stage = VaultRestore.stagingDirectory(for: id, in: root)
        let primary = stage.appendingPathComponent(VaultRestore.journalName)
        let receipt = stage.appendingPathComponent(VaultRestore.receiptName)
        let journal = try JSONDecoder().decode(VaultRestore.Journal.self, from: Data(contentsOf: primary))
        let copy = try Data(contentsOf: receipt)
        XCTAssertEqual(copy.count > 32, mirrored)
        XCTAssertTrue(VaultRestore.needsMoveRecovery(in: root))
        guard mirrored else {
            // The primary alone is sufficient during the transition.
            XCTAssertTrue(try VaultRestore.recoverInterruptedMove(in: root))
            return
        }

        let split = try XCTUnwrap(journal.names.firstIndex(of: "profiles"))
        for name in journal.names[...split] {
            try fm.moveItem(at: stage.appendingPathComponent(name), to: root.appendingPathComponent(name))
        }
        let header = try MasterVault.readHeader(in: stage)
        let damaged = Data("interrupted metadata".utf8)
        func variant(_ name: String, _ exercise: (URL, URL, URL) throws -> Void) throws {
            let other = root.deletingLastPathComponent().appendingPathComponent("copy-" + name)
            try fm.copyItem(at: root, to: other)
            let folder = VaultRestore.stagingDirectory(for: id, in: other)
            try exercise(other, folder.appendingPathComponent(VaultRestore.journalName),
                         folder.appendingPathComponent(VaultRestore.receiptName))
        }
        func blocked(_ other: URL) throws {
            XCTAssertTrue(VaultRestore.needsMoveRecovery(in: other))
            XCTAssertThrowsError(try VaultRestore.recoverInterruptedMove(in: other))
            XCTAssertThrowsError(try VaultRestore.discardStagingBecauseThePersonAsked(id, in: other))
            XCTAssertFalse(MasterVault.exists(in: other))
        }
        try variant("missing") { other, main, backup in
            try fm.removeItem(at: main)
            XCTAssertTrue(VaultRestore.needsMoveRecovery(in: other))
            XCTAssertThrowsError(try VaultRestore.open(header, password: "fixture", root: other))
            XCTAssertThrowsError(try VaultRestore.beginDownload(in: backup.deletingLastPathComponent()))
            XCTAssertThrowsError(try VaultRestore.discardStagingBecauseThePersonAsked(id, in: other))
            XCTAssertEqual(try Data(contentsOf: backup), copy)
            XCTAssertTrue(try VaultRestore.recoverInterruptedMove(in: other))
            XCTAssertEqual(try MasterVault.unlock(in: other, password: "fixture").vaultID, id)
            XCTAssertFalse(VaultRestore.needsMoveRecovery(in: other))
        }
        try variant("damaged-copy") { other, _, backup in
            var broken = copy
            broken[broken.count - 1] ^= 1
            try broken.write(to: backup)
            XCTAssertTrue(try VaultRestore.recoverInterruptedMove(in: other))
            XCTAssertFalse(VaultRestore.needsMoveRecovery(in: other))
        }
        try variant("both") { other, main, backup in
            try damaged.write(to: main)
            try damaged.write(to: backup)
            try blocked(other)
            XCTAssertEqual(try Data(contentsOf: main), damaged)
            XCTAssertEqual(try Data(contentsOf: backup), damaged)
        }
        try variant("disagree") { other, main, backup in
            // Even a valid legacy record must not downgrade a verified transfer.
            try JSONEncoder().encode(VaultRestore.Journal(names: journal.names)).write(to: main)
            try blocked(other)
            var different = journal
            different.checksum = Data(repeating: 1, count: 32)
            try JSONEncoder().encode(different).write(to: main)
            try blocked(other)
            XCTAssertEqual(try Data(contentsOf: backup), copy)
        }
        try variant("changed") { other, main, backup in
            try damaged.write(to: main)
            let settings = main.deletingLastPathComponent().appendingPathComponent("settings.bin")
            let good = try Data(contentsOf: settings)
            try damaged.write(to: settings)
            try blocked(other)
            XCTAssertEqual(try Data(contentsOf: main), damaged)
            XCTAssertEqual(try Data(contentsOf: backup), copy)
            try good.write(to: settings)
            XCTAssertTrue(try VaultRestore.recoverInterruptedMove(in: other))
            let kept = try fm.contentsOfDirectory(at: main.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".damaged-move-") }
            XCTAssertEqual(kept.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(kept.first)), damaged)
        }
        for after in [false, true] {
            try variant("repair-\(after)") { other, main, _ in
                try damaged.write(to: main)
                try interrupt("testInterruptedFolderRestoreAndJournal", root: other, file: "repair", after: after)
                XCTAssertTrue(VaultRestore.needsMoveRecovery(in: other))
                XCTAssertTrue(try VaultRestore.recoverInterruptedMove(in: other))
                XCTAssertFalse(VaultRestore.needsMoveRecovery(in: other))
                let vault = try MasterVault.unlock(in: other, password: "fixture")
                let repo = try ProfileRepository.openedAtUnlock(vault: vault)
                let profile = try XCTUnwrap(repo.list().first)
                XCTAssertEqual(try repo.loadConfiguration(profile.id).notes, Self.new)
                let kept = try fm.contentsOfDirectory(at: main.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix(".damaged-move-") }
                XCTAssertEqual(kept.count, 1)
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(kept.first)), damaged)
            }
        }
        try variant("after-header") { other, main, _ in
            for name in journal.names.dropFirst(split + 1) {
                try fm.moveItem(at: main.deletingLastPathComponent().appendingPathComponent(name),
                                to: other.appendingPathComponent(name))
            }
            try fm.removeItem(at: main)
            XCTAssertTrue(VaultRestore.needsMoveRecovery(in: other))
            XCTAssertTrue(try VaultRestore.recoverInterruptedMove(in: other))
            XCTAssertFalse(VaultRestore.needsMoveRecovery(in: other))
        }
        try fm.removeItem(at: primary)
        XCTAssertTrue(try VaultRestore.recoverInterruptedMove(in: root))
    }

    // The child exited immediately after replacing the real journal. Reproduce
    // both a prefix of successful renames and the final pre-cleanup state.
    private func checkSplitMove(root: URL, id: UUID) throws {
        let fm = FileManager.default
        let stage = VaultRestore.stagingDirectory(for: id, in: root)
        let url = stage.appendingPathComponent(VaultRestore.journalName)
        let bytes = try Data(contentsOf: url)
        let journal = try JSONDecoder().decode(VaultRestore.Journal.self, from: bytes)
        XCTAssertEqual(journal.format, 2)
        XCTAssertEqual(journal.checksum?.count, 32)
        let split = try XCTUnwrap(journal.names.firstIndex(of: "profiles"))
        func move(_ name: String) throws {
            try fm.moveItem(at: stage.appendingPathComponent(name), to: root.appendingPathComponent(name))
        }
        for name in journal.names[...split] { try move(name) }
        let profiles = root.appendingPathComponent("profiles")
        let nested = try XCTUnwrap(fm.enumerator(at: profiles, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.first { $0.lastPathComponent == "config.bin" })
        let pending = stage.appendingPathComponent("settings.bin")
        func refused() throws {
            XCTAssertTrue(VaultRestore.needsMoveRecovery(in: root))
            XCTAssertThrowsError(try VaultRestore.recoverInterruptedMove(in: root))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertTrue(fm.fileExists(atPath: pending.path))
            XCTAssertFalse(MasterVault.exists(in: root))
        }
        for file in [nested, pending] {
            let good = try Data(contentsOf: file)
            var damaged = good
            damaged[0] ^= 1
            try damaged.write(to: file)
            try refused()
            XCTAssertEqual(try Data(contentsOf: file), damaged)
            try good.write(to: file)
        }
        let extra = nested.deletingLastPathComponent().appendingPathComponent("extra")
        try Data().write(to: extra)
        try refused()
        try fm.removeItem(at: extra)
        let saved = try Data(contentsOf: nested)
        try fm.removeItem(at: nested)
        try refused()
        try saved.write(to: nested)
        var incomplete = journal
        incomplete.checksum = nil
        try JSONEncoder().encode(incomplete).write(to: url)
        XCTAssertThrowsError(try VaultRestore.recoverInterruptedMove(in: root))
        try bytes.write(to: url)

        // Also exercise actual offline completion from this exact split.
        let duplicate = root.deletingLastPathComponent().appendingPathComponent("split")
        try fm.copyItem(at: root, to: duplicate)
        XCTAssertTrue(try VaultRestore.recoverInterruptedMove(in: duplicate))
        XCTAssertEqual(try MasterVault.unlock(in: duplicate, password: "fixture").vaultID, id)
        XCTAssertFalse(VaultRestore.needsMoveRecovery(in: duplicate))

        for name in journal.names.dropFirst(split + 1) { try move(name) }
        let header = root.appendingPathComponent("vault.json")
        let good = try Data(contentsOf: header)
        // Valid JSON, same vault ID, different bytes. The app must still wait.
        try (good + Data([32])).write(to: header)
        XCTAssertTrue(VaultRestore.needsMoveRecovery(in: root))
        XCTAssertThrowsError(try VaultRestore.recoverInterruptedMove(in: root))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        try good.write(to: header)
        XCTAssertTrue(try VaultRestore.recoverInterruptedMove(in: root))
        XCTAssertFalse(VaultRestore.needsMoveRecovery(in: root))
    }
}
#endif
