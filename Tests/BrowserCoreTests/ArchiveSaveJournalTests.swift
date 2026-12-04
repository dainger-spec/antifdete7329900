#if DEBUG && os(macOS)
import CryptoKit
import Darwin
import XCTest
@testable import BrowserCore

final class ArchiveSaveJournalTests: XCTestCase {
    private let fm = FileManager.default
    private func fixture(_ body: (URL, ProfileRepository, UUID, URL) throws -> Void) throws {
        let root = fm.temporaryDirectory.appendingPathComponent("lumen-save-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "fixture", iterations: 1000))
        let id = try repo.create(name: "Sample", configuration: ProfileConfiguration()).id
        let input = root.appendingPathComponent("input")
        try fm.createDirectory(at: input, withIntermediateDirectories: false)
        try Data("previous".utf8).write(to: input.appendingPathComponent("note"))
        try EncryptedDirectoryArchive.seal(roots: ["data": input], to: repo.safariHomeArchiveURL(for: id), key: repo.profileKey(for: id))
        try Data(repeating: 71, count: 2_100_000).write(to: input.appendingPathComponent("note"))
        try body(root, repo, id, input)
    }

    private func stop(_ stage: String, root: URL, web: Bool = false, settings: Bool = false) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "BrowserCoreTests.ArchiveSaveJournalTests/testInterruptedTransitions",
                           Bundle(for: Self.self).bundlePath]
        var env = ProcessInfo.processInfo.environment
        env["LUMEN_JOURNAL_FIXTURE"] = root.path
        env["LUMEN_JOURNAL_STAGE"] = stage
        env["LUMEN_JOURNAL_SETTINGS"] = settings ? "1" : "0"
        env["LUMEN_JOURNAL_WEB"] = web ? "1" : "0"
        child.environment = env
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 77, stage)
    }

    private func find(_ prefix: String, in folder: URL) throws -> URL {
        let items = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
        XCTAssertEqual(items.count, 1)
        return try XCTUnwrap(items.first)
    }

    func testInterruptedTransitions() throws {
        let env = ProcessInfo.processInfo.environment
        if let path = env["LUMEN_JOURNAL_FIXTURE"], let stage = env["LUMEN_JOURNAL_STAGE"] {
            let root = URL(fileURLWithPath: path)
            let password = env["LUMEN_JOURNAL_SETTINGS"] == "1" ? "settings-fixture" : "fixture"
            let repo = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: password))
            let id = try XCTUnwrap(repo.list().first?.id)
            let dest = env["LUMEN_JOURNAL_WEB"] == "1" ? repo.webDataArchiveURL(for: id) : repo.safariHomeArchiveURL(for: id)
            if stage == "reviewed" {
                let selected = try XCTUnwrap(ArchiveStagingReview.inspect(repo).copies.first)
                _ = ArchiveSaveJournal.$checkpoint.withValue({ if $0 == stage { _exit(77) } }) {
                    ArchiveStagingReview.verify(selected, in: repo)
                }
                return XCTFail("Review never reached its checkpoint")
            }
            if stage == "partial" {
                let key = try repo.profileKey(for: id)
                let _: Void = try ArchiveSaveJournal.save(to: dest, profile: id, using: key) { file in
                    try file.write(contentsOf: Data(repeating: 53, count: 128 * 1024))
                    try file.synchronize()
                    _exit(77)
                }
                return XCTFail("No interruption")
            }
            try ArchiveSaveJournal.$checkpoint.withValue({ if $0 == stage { _exit(77) } }) {
                _ = try EncryptedDirectoryArchive.sealRecording(roots: ["data": root.appendingPathComponent("input")],
                                                                to: dest, key: repo.profileKey(for: id), profile: id)
            }
            return XCTFail("No interruption")
        }
        for web in [false, true] {
            for stage in ["intent", "writing", "partial", "streamed", "ready", "renamed", "installed"] {
                try fixture { root, _, id, input in
                    try stop(stage, root: root, web: web)
                    let repo = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
                    let dest = web ? repo.webDataArchiveURL(for: id) : repo.safariHomeArchiveURL(for: id)
                    let published = ["renamed", "installed"].contains(stage)
                    let staged = stage == "ready"
                    for _ in 0..<2 {
                        let review = ArchiveStagingReview.inspect(repo)
                        XCTAssertFalse(review.incomplete)
                        XCTAssertEqual(review.operations, 1, stage)
                        XCTAssertEqual(review.uncertain, 0, stage)
                        XCTAssertEqual(review.unfinished, published || staged ? 0 : 1, stage)
                        XCTAssertEqual(review.staged, staged ? 1 : 0, stage)
                        XCTAssertEqual(review.published, published ? 1 : 0, stage)
                        XCTAssertEqual(review.count, published || stage == "intent" ? 0 : 1)
                    }
                    let expected = try Data(contentsOf: input.appendingPathComponent("note"))
                    if published || !web {
                        let output = root.appendingPathComponent("out")
                        try EncryptedDirectoryArchive.unseal(from: dest, key: repo.profileKey(for: id), destinations: ["data": output])
                        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("note")), published ? expected : Data("previous".utf8))
                    } else { XCTAssertFalse(fm.fileExists(atPath: dest.path)) }
                    if staged {
                        let temp = try find(".\(dest.lastPathComponent).", in: repo.directory(for: id))
                        let output = root.appendingPathComponent("other")
                        try EncryptedDirectoryArchive.unseal(from: temp, key: repo.profileKey(for: id), destinations: ["data": output])
                        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("note")), expected)
                    }
                    try EncryptedDirectoryArchive.sealRecording(roots: ["data": input], to: dest, key: repo.profileKey(for: id), profile: id)
                    let after = ArchiveStagingReview.inspect(repo)
                    XCTAssertEqual(after.operations, 1) // prior record is retained
                    XCTAssertEqual(after.count, published || stage == "intent" ? 0 : 1)
                    XCTAssertEqual(after.uncertain, 1)
                }
            }
        }
    }

    func testSeveralInterruptedSavesRemainDistinctAndReviewSurvivesAnotherStop() throws {
        try fixture { root, repo, id, input in
            let folder = repo.directory(for: id)
            let original = try Data(contentsOf: repo.safariHomeArchiveURL(for: id))
            try stop("ready", root: root)
            let first = try XCTUnwrap(ArchiveStagingReview.inspect(repo).copies.first)
            try Data("different".utf8).write(to: input.appendingPathComponent("note"))
            try stop("ready", root: root)
            try stop("ready", root: root, web: true)
            try stop("partial", root: root)
            let before = try fm.contentsOfDirectory(atPath: folder.path).sorted()
            let review = ArchiveStagingReview.inspect(repo)
            XCTAssertEqual(review.copies.count, 3)
            XCTAssertEqual(review.copies.filter(\.safari).count, 2)
            XCTAssertEqual(Set(review.copies.map(\.id)).count, 3)
            XCTAssertTrue(review.copies.contains(first))
            XCTAssertEqual(review.unfinished, 1)
            try stop("reviewed", root: root)
            for copy in review.copies {
                XCTAssertEqual(ArchiveStagingReview.verify(copy, in: repo), .matched)
            }
            XCTAssertEqual(ArchiveStagingReview.inspect(repo).copies, review.copies)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path).sorted(), before)
            XCTAssertEqual(try Data(contentsOf: repo.safariHomeArchiveURL(for: id)), original)
            // Both ready copies and the partial write for this destination become stale.
            try EncryptedDirectoryArchive.seal(roots: ["data": input], to: repo.safariHomeArchiveURL(for: id),
                                               key: repo.profileKey(for: id))
            for copy in review.copies {
                XCTAssertEqual(ArchiveStagingReview.verify(copy, in: repo), copy.safari ? .unavailable : .matched)
            }
            XCTAssertEqual(ArchiveStagingReview.inspect(repo).uncertain, 3)
        }
    }

    func testSelectedCopyHonoursManagerHelperAndRestoreLocksWithoutCreatingFiles() throws {
        try fixture { root, repo, id, _ in
            try stop("ready", root: root)
            let selected = try XCTUnwrap(ArchiveStagingReview.inspect(repo).copies.first)
            let folder = repo.directory(for: id)
            let home = folder.appendingPathComponent("home.lock")
            let points = repo.restorePointsDirectory(for: id)
            XCTAssertEqual(ArchiveStagingReview.verify(selected, in: repo), .matched)
            XCTAssertFalse(fm.fileExists(atPath: home.path))
            XCTAssertFalse(fm.fileExists(atPath: points.path))
            try Data().write(to: home)
            try fm.createDirectory(at: points, withIntermediateDirectories: false)
            for url in [folder, home, points] {
                let fd = open(url.path, O_RDONLY | O_CLOEXEC)
                guard fd >= 0 else { return XCTFail("Open lock") }
                defer { close(fd) }
                XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
                XCTAssertEqual(ArchiveStagingReview.verify(selected, in: repo), .busy)
                XCTAssertEqual(flock(fd, LOCK_UN), 0)
                XCTAssertEqual(ArchiveStagingReview.verify(selected, in: repo), .matched)
            }
            try fm.removeItem(at: home)
            try fm.createSymbolicLink(at: home, withDestinationURL: repo.safariHomeArchiveURL(for: id))
            XCTAssertEqual(ArchiveStagingReview.verify(selected, in: repo), .unavailable)
        }
    }

    func testCancellingVerificationReleasesWriterLocksAndSuppressesSuccess() throws {
        try fixture { root, repo, id, _ in
            try stop("ready", root: root)
            let copy = try XCTUnwrap(ArchiveStagingReview.inspect(repo).copies.first)
            let folder = repo.directory(for: id)
            let home = folder.appendingPathComponent("home.lock")
            let points = repo.restorePointsDirectory(for: id)
            try Data().write(to: home)
            try fm.createDirectory(at: points, withIntermediateDirectories: false)
            let done = expectation(description: "Cancelled verification")
            Task.detached {
                let result = ArchiveSaveJournal.$checkpoint.withValue({ stage in
                    guard stage == "reviewed" else { return }
                    for url in [folder, home, points] {
                        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
                        guard fd >= 0 else { return XCTFail("Missing lock") }
                        defer { close(fd) }
                        let locked = flock(fd, LOCK_EX | LOCK_NB)
                        let code = errno
                        XCTAssertEqual(locked, -1)
                        XCTAssertEqual(code, EWOULDBLOCK)
                    }
                    withUnsafeCurrentTask { $0?.cancel() }
                }) { ArchiveStagingReview.verify(copy, in: repo) }
                XCTAssertTrue(Task.isCancelled)
                XCTAssertEqual(result, .unavailable)
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
            for url in [folder, home, points] {
                let fd = open(url.path, O_RDONLY | O_CLOEXEC)
                guard fd >= 0 else { return XCTFail("Missing lock after cancellation") }
                defer { close(fd) }
                XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            }
            XCTAssertEqual(ArchiveStagingReview.verify(copy, in: repo), .matched)
        }
    }

    func testReviewRefusesAChangeWhileReadingAndNeverChoosesASibling() throws {
        for change in ["main", "marker", "folder", "lock", "copy"] {
            try fixture { root, repo, id, _ in
                try stop("ready", root: root)
                let first = try XCTUnwrap(ArchiveStagingReview.inspect(repo).copies.first)
                try stop("ready", root: root)
                let folder = repo.directory(for: id)
                let main = repo.safariHomeArchiveURL(for: id)
                let record = folder.appendingPathComponent(ArchiveSaveJournal.name(first.id))
                let copy = folder.appendingPathComponent(".safarihome.pbsa.\(first.id.uuidString).tmp")
                let result = ArchiveSaveJournal.$checkpoint.withValue({ step in
                    guard step == "reviewed" else { return }
                    let fm = FileManager.default
                    switch change {
                    case "main": try Data().write(to: main, options: .atomic)
                    case "marker": try fm.moveItem(at: record, to: root.appendingPathComponent("kept"))
                    case "folder": try fm.moveItem(at: folder, to: root.appendingPathComponent("kept"))
                    case "lock": try Data().write(to: folder.appendingPathComponent("home.lock"))
                    default: try fm.moveItem(at: copy, to: root.appendingPathComponent("kept"))
                    }
                }) { ArchiveStagingReview.verify(first, in: repo) }
                XCTAssertEqual(result, .unavailable, change)
                if change == "main" { XCTAssertEqual(try Data(contentsOf: main), Data()) }
                else if change == "lock" { XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("home.lock").path)) }
                else { XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("kept").path)) }
            }
        }
    }

    /// Opt in with the dedicated SettingsCheck executable and a scratch parent.
    /// Two independent writers exit before publication. The UI sees real records.
    func testSettingsCopyReview() throws {
        let env = ProcessInfo.processInfo.environment
        guard let executable = env["LUMEN_ARCHIVE_REVIEW_APP"], let parent = env["LUMEN_ARCHIVE_REVIEW_TMP"] else {
            throw XCTSkip("Requires an isolated SettingsCheck build and a scratch directory")
        }
        for language in ["ru", "en"] {
            let base = URL(fileURLWithPath: parent).appendingPathComponent("lumen-settings-\(language)-\(UUID())")
            try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            print("Review fixture \(base.path)")
            let tmp = base.appendingPathComponent("tmp")
            try fm.createDirectory(at: tmp, withIntermediateDirectories: false)
            let root = base.appendingPathComponent("vault")
            let repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "settings-fixture", iterations: 1000))
            _ = try repo.create(name: "Studio", configuration: ProfileConfiguration())
            let input = root.appendingPathComponent("input")
            try fm.createDirectory(at: input, withIntermediateDirectories: false)
            for size in [1200, 3200] {
                try Data(repeating: 71, count: size).write(to: input.appendingPathComponent("note"))
                try stop("ready", root: root, settings: true)
            }
            _ = try repo.create(name: "Studio", configuration: ProfileConfiguration())
            let app = Process()
            app.executableURL = URL(fileURLWithPath: executable)
            app.arguments = ["--check-settings-flow", "-ApplePersistenceIgnoreState", "YES"]
            app.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(),
                               "TMPDIR": tmp.path + "/", "PRIVACYBROWSER_VAULT_DIR": root.path,
                               "PRIVACYBROWSER_LANG": language, "PB_GEO_SERVICES_OFF": "1", "PB_SAFARI_CHROME": "1",
                               "LUMEN_SETTINGS_PHASE": "archive-copies"]
            let finished = expectation(description: "Review window closed")
            app.terminationHandler = { _ in finished.fulfill() }
            try app.run()
            guard XCTWaiter.wait(for: [finished], timeout: 90) == .completed else {
                if app.isRunning { app.terminate() }
                return XCTFail("Timed out checking the review window")
            }
            app.waitUntilExit()
            XCTAssertEqual(app.terminationStatus, 0, language)
            XCTAssertTrue(fm.fileExists(atPath: base.appendingPathComponent("refreshed.png").path))
        }
    }

    /// A clean remount can change st_dev even when all the bytes are intact.
    /// Exercise only volumes created here. Leave scratch in place on any detach error.
    func testReviewAfterReplacingAndRemountingADisposableVolume() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LUMEN_TEST_DISK_IMAGE"] == "1")
        let base = fm.temporaryDirectory.appendingPathComponent("lumen-review-\(UUID())")
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let original = base.appendingPathComponent("original.dmg")
        let other = base.appendingPathComponent("other.dmg")
        let mount = base.appendingPathComponent("mount")
        let root = mount.appendingPathComponent("vault")
        func image(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = args
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        func device(_ url: URL) throws -> Int32 {
            var info = stat()
            guard stat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            return info.st_dev
        }
        func mounted<T>(_ disk: URL, at path: URL, _ body: () throws -> T) throws -> T {
            try image(["attach", "-nobrowse", "-noautoopen", "-mountpoint", path.path, disk.path])
            let result: T
            do {
                guard try device(path) != device(base) else { throw CocoaError(.fileWriteUnknown) }
                result = try body()
            } catch {
                try image(["detach", path.path])
                throw error
            }
            try image(["detach", path.path])
            return result
        }
        func files(_ directory: URL) throws -> [String: Data] {
            var values: [String: Data] = [:]
            for name in try fm.subpathsOfDirectory(atPath: directory.path) {
                let url = directory.appendingPathComponent(name)
                if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    values[name] = try Data(contentsOf: url)
                }
            }
            return values
        }
        for disk in [original, other] {
            try image(["create", "-size", "128m", "-fs", "APFS", "-volname", "LumenReview", disk.path])
        }
        let (repo, selected, firstDevice, before) = try mounted(original, at: mount) {
            let repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "fixture", iterations: 1000))
            let id = try repo.create(name: "Sample", configuration: ProfileConfiguration()).id
            let input = root.appendingPathComponent("input")
            try fm.createDirectory(at: input, withIntermediateDirectories: false)
            try Data("original".utf8).write(to: input.appendingPathComponent("note"))
            try EncryptedDirectoryArchive.seal(roots: ["data": input], to: repo.safariHomeArchiveURL(for: id),
                                               key: repo.profileKey(for: id))
            try Data("pending".utf8).write(to: input.appendingPathComponent("note"))
            try stop("ready", root: root)
            let selected = try XCTUnwrap(ArchiveStagingReview.inspect(repo).copies.first)
            XCTAssertEqual(ArchiveStagingReview.verify(selected, in: repo), .matched)
            return (repo, selected, try device(mount), try files(repo.directory(for: id)))
        }
        XCTAssertEqual(ArchiveStagingReview.verify(selected, in: repo), .unavailable)
        try mounted(other, at: mount) {
            XCTAssertEqual(ArchiveStagingReview.verify(selected, in: repo), .unavailable)
            XCTAssertFalse(fm.fileExists(atPath: root.path))
        }
        func checkRemount() throws {
            try mounted(original, at: mount) {
                let changed = try device(mount) != firstDevice
                let review = ArchiveStagingReview.inspect(repo)
                XCTAssertEqual(review.count, 1)
                XCTAssertEqual(review.uncertain, changed ? 1 : 0)
                XCTAssertEqual(review.staged, changed ? 0 : 1)
                XCTAssertEqual(ArchiveStagingReview.verify(selected, in: repo), changed ? .unavailable : .matched)
                XCTAssertTrue(try files(repo.directory(for: selected.profile)) == before)
                print("APFS remount changed device: \(changed), matched: \(review.staged), uncertain: \(review.uncertain)")
            }
        }
        try checkRemount()
        try mounted(other, at: base.appendingPathComponent("alternate")) { try checkRemount() }
        try fm.removeItem(at: base)
    }

    func testChangedEvidenceIsNeverPromotedOrRemoved() throws {
        for kind in ["mac", "bytes", "link", "copy", "otherDestination", "wrongKey", "wrongFolder", "missing"] {
            try fixture { root, repo, id, _ in
                try stop("ready", root: root)
                let folder = repo.directory(for: id)
                let journal = try find(".seal-", in: folder)
                let record = journal.appendingPathComponent("ready")
                let file = try find(".safarihome.pbsa.", in: folder)
                let other = root.appendingPathComponent("other")
                let dest = repo.safariHomeArchiveURL(for: id)
                switch kind {
                case "mac":
                    var data = try Data(contentsOf: record)
                    data[0] ^= 1
                    try data.write(to: record)
                case "bytes":
                    let date = try XCTUnwrap(fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
                    let handle = try FileHandle(forWritingTo: file)
                    try handle.write(contentsOf: Data([0]))
                    try handle.close()
                    try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
                case "link":
                    try fm.moveItem(at: file, to: other)
                    try fm.createSymbolicLink(at: file, withDestinationURL: other)
                case "copy":
                    try fm.moveItem(at: file, to: other)
                    try fm.copyItem(at: other, to: file)
                case "otherDestination": try Data("other".utf8).write(to: dest, options: .atomic)
                case "wrongKey":
                    let fd = open(folder.path, O_RDONLY | O_DIRECTORY)
                    defer { close(fd) }
                    let op = try XCTUnwrap(UUID(uuidString: String(journal.lastPathComponent.dropFirst(6))))
                    XCTAssertEqual(try ArchiveSaveJournal.inspect(folder: fd, profile: id, operation: op,
                                                                 using: SymmetricKey(size: .bits256)), .uncertain)
                    return
                case "wrongFolder":
                    try fm.moveItem(at: folder, to: other)
                    try fm.copyItem(at: other, to: folder)
                default: try fm.removeItem(at: file)
                }
                let before = try Data(contentsOf: dest)
                let entries = try fm.contentsOfDirectory(atPath: folder.path).sorted()
                let review = ArchiveStagingReview.inspect(repo)
                XCTAssertEqual(review.uncertain, 1, kind)
                XCTAssertEqual(review.staged + review.published, 0)
                XCTAssertEqual(try Data(contentsOf: dest), before)
                XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path).sorted(), entries)
            }
        }
    }

    func testCorruptionWhileWritingStopsPublication() throws {
        try fixture { _, repo, id, input in
            let dest = repo.safariHomeArchiveURL(for: id)
            let original = try Data(contentsOf: dest)
            XCTAssertThrowsError(try ArchiveSaveJournal.$checkpoint.withValue({ stage in
                guard stage == "streamed" else { return }
                let items = try FileManager.default.contentsOfDirectory(at: dest.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                let url = try XCTUnwrap(items.first { $0.lastPathComponent.hasPrefix(".safarihome.pbsa.") })
                let handle = try FileHandle(forWritingTo: url)
                try handle.write(contentsOf: Data([0]))
                try handle.close()
            }) {
                try EncryptedDirectoryArchive.sealRecording(roots: ["data": input], to: dest, key: repo.profileKey(for: id), profile: id)
            })
            XCTAssertEqual(try Data(contentsOf: dest), original)
            XCTAssertTrue(fm.fileExists(atPath: input.appendingPathComponent("note").path))
        }
    }

    func testCompetingSaveKeepsBothFiles() throws {
        try fixture { root, repo, id, input in
            let dest = repo.safariHomeArchiveURL(for: id)
            let key = try repo.profileKey(for: id)
            let other = root.appendingPathComponent("other")
            try fm.createDirectory(at: other, withIntermediateDirectories: false)
            try Data("concurrent".utf8).write(to: other.appendingPathComponent("note"))
            XCTAssertThrowsError(try ArchiveSaveJournal.$checkpoint.withValue({ stage in
                if stage == "ready" {
                    try EncryptedDirectoryArchive.seal(roots: ["data": other], to: dest, key: key)
                }
            }) {
                try EncryptedDirectoryArchive.sealRecording(roots: ["data": input], to: dest, key: key, profile: id)
            })
            let review = ArchiveStagingReview.inspect(repo)
            XCTAssertEqual(review.uncertain, 1)
            XCTAssertEqual(review.count, 1)
            let temporary = try find(".safarihome.pbsa.", in: repo.directory(for: id))
            for (path, source) in [(dest, other), (temporary, input)] {
                let output = root.appendingPathComponent(UUID().uuidString)
                try EncryptedDirectoryArchive.unseal(from: path, key: key, destinations: ["data": output])
                XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("note")),
                               try Data(contentsOf: source.appendingPathComponent("note")))
            }
        }
    }

    func testLocalRecordsStayOutOfSyncAndExport() async throws {
        let base = fm.temporaryDirectory.appendingPathComponent("lumen-local-save-\(UUID())")
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("first")
        let repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "fixture", iterations: 1000))
        let id = try repo.create(name: "Sample", configuration: ProfileConfiguration()).id
        let input = root.appendingPathComponent("input")
        try fm.createDirectory(at: input, withIntermediateDirectories: false)
        let note = input.appendingPathComponent("note")
        try Data("previous".utf8).write(to: note)
        let label = ProfileTransfer.safariHomeLabel
        try EncryptedDirectoryArchive.sealRecording(roots: [label: input], to: repo.safariHomeArchiveURL(for: id),
                                                     key: repo.profileKey(for: id), profile: id)
        try Data("unpublished".utf8).write(to: note)
        try stop("ready", root: root)
        XCTAssertEqual(ArchiveStagingReview.inspect(repo).staged, 1)

        let remote = LocalDirectorySyncTransport(directory: base.appendingPathComponent("sync"))
        _ = try await SyncEngine(repository: repo, transport: remote).sync()
        let other = try ProfileRepository(vault: await SyncEngine.bootstrap(transport: remote,
            root: base.appendingPathComponent("second"), password: "fixture"))
        _ = try await SyncEngine(repository: other, transport: remote).sync()
        let exported = base.appendingPathComponent("export")
        try ProfileTransfer.export(id, from: repo, to: exported, password: "fixture", kdf: .generate(iterations: 1000))
        let imported = try ProfileRepository(vault: MasterVault.create(in: base.appendingPathComponent("imported"),
                                                                       password: "fixture", iterations: 1000))
        let copy = try ProfileTransfer.importProfile(from: exported, password: "fixture", into: imported)
        // Sync transports profile settings but deliberately omits both local
        // browser archives. A portable export carries the published archive.
        XCTAssertEqual(try other.summary(for: id).name, "Sample")
        XCTAssertFalse(fm.fileExists(atPath: other.safariHomeArchiveURL(for: id).path))
        for store in [other, imported] {
            let review = ArchiveStagingReview.inspect(store)
            XCTAssertFalse(review.incomplete)
            XCTAssertEqual(review.operations + review.count, 0)
        }
        let output = base.appendingPathComponent("restored")
        try EncryptedDirectoryArchive.unseal(from: imported.safariHomeArchiveURL(for: copy.id),
                                             key: imported.profileKey(for: copy.id), destinations: [label: output])
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("note")), Data("previous".utf8))
        XCTAssertEqual(ArchiveStagingReview.inspect(repo).staged, 1)
    }

    func testFailedSaveRecordAtEachTransitionLeavesSourceForRetry() throws {
        for point in ["intent", "writing", "streamed", "ready", "renamed", "installed"] {
            try fixture { _, repo, id, input in
                let dest = repo.safariHomeArchiveURL(for: id)
                let old = try Data(contentsOf: dest)
                let key = try repo.profileKey(for: id)
                let source = try Data(contentsOf: input.appendingPathComponent("note"))
                XCTAssertThrowsError(try ArchiveSaveJournal.$checkpoint.withValue({ stage in
                    if stage == point { throw POSIXError(.ENOSPC) }
                }) {
                    try EncryptedDirectoryArchive.sealRecording(roots: ["data": input], to: dest, key: key, profile: id)
                }) { XCTAssertTrue(StorageSpace.exhausted(by: $0)) }
                let replaced = ["renamed", "installed"].contains(point)
                XCTAssertEqual(try Data(contentsOf: dest) == old, !replaced)
                XCTAssertEqual(try Data(contentsOf: input.appendingPathComponent("note")), source)
                let review = ArchiveStagingReview.inspect(repo)
                XCTAssertEqual(review.published, replaced ? 1 : 0)
                XCTAssertEqual(review.count, 0)
                XCTAssertEqual(review.operations, replaced ? 1 : 0, point)
                try EncryptedDirectoryArchive.sealRecording(roots: ["data": input], to: dest, key: key, profile: id)
            }
        }
    }

    func testSuccessRetiresOnlyOwnRecordsAndRejectsForeignPaths() throws {
        try fixture { root, repo, id, input in
            let dest = repo.safariHomeArchiveURL(for: id)
            let key = try repo.profileKey(for: id)
            for path in [root.appendingPathComponent("export"), repo.directory(for: id).appendingPathComponent("other.pbsa")] {
                XCTAssertThrowsError(try EncryptedDirectoryArchive.sealRecording(roots: [:], to: path, key: key, profile: id))
            }
            XCTAssertThrowsError(try EncryptedDirectoryArchive.sealRecording(roots: [:], to: dest, key: key, profile: UUID()))
            let before = try fm.contentsOfDirectory(atPath: repo.directory(for: id).path).sorted()
            try EncryptedDirectoryArchive.sealRecording(roots: ["data": input], to: dest, key: key, profile: id)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: repo.directory(for: id).path).sorted(), before)
            XCTAssertEqual(ArchiveStagingReview.inspect(repo).operations, 0)
        }
    }
}
#endif
