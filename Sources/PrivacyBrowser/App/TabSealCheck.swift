#if DEBUG
import BrowserCore
import Foundation

/// Two separate manager processes, one disposable vault. The first exits
/// without unwinding. The second must use the normal unlock and launch paths.
@MainActor
struct TabSealCheck {
    typealias Failure = TabRestoreCheck.Failure

    let root: URL
    let marked: Bool
    let live: Bool
    let reopening: Bool

    init?(_ env: [String: String], mode: String) throws {
        guard ["seal-write", "seal-cleanup", "seal-live"].contains(mode) else { return nil }
        guard let token = UUID(uuidString: env["LUMEN_SEAL_FIXTURE"] ?? "") else {
            throw Failure(reason: "Missing test identifier")
        }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-tab-check-" + token.uuidString)
        marked = mode == "seal-cleanup"
        live = mode == "seal-live"
        reopening = env["LUMEN_SEAL_REOPEN"] == "1"
    }

    private let old = Data("old fixture".utf8)
    private let latest = Data("latest fixture".utf8)

    func seed(_ repo: ProfileRepository, _ id: UUID) async throws {
        let vault = SafariHomeVault(repository: repo)
        let home = vault.homeDirectory(for: id)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try old.write(to: home.appendingPathComponent("sample"))
        try await vault.seal(profileID: id, key: repo.profileKey(for: id))
    }

    func interrupt(_ manager: ProfileManager, _ repo: ProfileRepository, _ id: UUID) async throws -> Never {
        let vault = SafariHomeVault(repository: repo)
        let home = vault.homeDirectory(for: id)
        let sample = home.appendingPathComponent("sample")
        guard try Data(contentsOf: sample) == old else { throw Failure(reason: "Missing old fixture") }
        try latest.write(to: sample)
        try latest.write(to: home.appendingPathComponent("second"))
        if live {
            guard let pid = manager.processIdentifier(of: id), let usage = ScaleCheck.processUsage(of: pid) else {
                throw Failure(reason: "Expected the fixture child to be running")
            }
            let child = Child(pid: pid, started: usage.ri_proc_start_abstime)
            try JSONEncoder().encode(child).write(to: root.appendingPathComponent("fixture-child"))
            print("TABS exiting manager with the profile still open")
            _exit(86)
        }
        if marked {
            // Force a real failed deletion after the archive and marker commit.
            var values = URLResourceValues()
            values.isUserImmutable = true
            var file = sample
            try file.setResourceValues(values)
            var failed = false
            do { try await manager.stop(id) } catch { failed = true }
            values.isUserImmutable = false
            try file.setResourceValues(values)
            guard failed, FileManager.default.fileExists(atPath: vault.sealedMarkerURL(for: id).path) else {
                throw Failure(reason: "Expected interrupted cleanup")
            }
            // Directory enumeration order varies. Ensure one file is missing.
            let second = home.appendingPathComponent("second")
            if FileManager.default.fileExists(atPath: second.path) { try FileManager.default.removeItem(at: second) }
            print("TABS exiting manager with incomplete cleanup")
            _exit(86)
        }
        // Observe the real temporary archive, with no interruption hook in
        // release code. The old archive and the complete home must still exist.
        try Data(repeating: 91, count: 64 << 20).write(to: home.appendingPathComponent("payload"))
        let archive = repo.safariHomeArchiveURL(for: id)
        let observer = Task.detached {
            while !Task.isCancelled {
                if let bytes = try Self.partialSize(archive), bytes >= 8 << 20 && bytes < 64 << 20 {
                    print("TABS exiting manager during archive write, bytes=\(bytes)")
                    _exit(86)
                }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { observer.cancel() }
        try await manager.stop(id)
        throw Failure(reason: "Missed the archive write")
    }

    private nonisolated static func partialSize(_ archive: URL) throws -> Int? {
        let directory = archive.deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let partial = files.first { $0.lastPathComponent.hasPrefix(".\(archive.lastPathComponent).") && $0.pathExtension == "tmp" }
        return try partial?.resourceValues(forKeys: [.fileSizeKey]).fileSize
    }

    private struct Child: Codable {
        let pid: pid_t
        let started: UInt64
    }

    /// The old child sees EOF and owns its home until it finishes closing.
    /// Unlock can race that shutdown. Let the manager's normal retry do the
    /// work, without starting a second writer or forcing the old child to quit.
    private func recoverLive(_ manager: ProfileManager, _ repo: ProfileRepository, _ id: UUID) async throws {
        let child = try JSONDecoder().decode(Child.self, from: Data(contentsOf: root.appendingPathComponent("fixture-child")))
        let vault = SafariHomeVault(repository: repo)
        let home = vault.homeDirectory(for: id)
        let marker = vault.sealedMarkerURL(for: id)
        let fm = FileManager.default
        func running() -> Bool { ScaleCheck.processUsage(of: child.pid)?.ri_proc_start_abstime == child.started }
        let overlapped = running()
        let busy = SafariHomeAccess.isBusy(repo.directory(for: id))
        let start = ProcessInfo.processInfo.systemUptime
        await manager.recoverUnsealedProfiles()
        for _ in 0..<900 {
            if !running(), !fm.fileExists(atPath: home.path), !fm.fileExists(atPath: marker.path),
               let access = try SafariHomeAccess.claim(repo.directory(for: id)) {
                defer { withExtendedLifetime(access) {} }
                let labels = try EncryptedDirectoryArchive.labels(in: repo.safariHomeArchiveURL(for: id),
                                                                  key: repo.profileKey(for: id))
                guard labels == [ProfileTransfer.safariHomeLabel] else { throw Failure(reason: "Missing recovered archive") }
                let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                print("TABS previous_child_at_unlock=\(overlapped) home_busy=\(busy) exited_and_resealed_ms=\(ms)")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(reason: "Previous child or its unsealed home survived manager recovery")
    }

    func recover(_ manager: ProfileManager, _ repo: ProfileRepository, _ id: UUID) async throws {
        let vault = SafariHomeVault(repository: repo)
        let home = vault.homeDirectory(for: id)
        let sample = home.appendingPathComponent("sample")
        let archive = repo.safariHomeArchiveURL(for: id)
        let marker = vault.sealedMarkerURL(for: id)
        let fm = FileManager.default
        let key = try repo.profileKey(for: id)
        var errors: [String] = []
        manager.onError = { errors.append($0) }
        defer { manager.onError = nil }
        if live {
            try await recoverLive(manager, repo, id)
            guard errors.isEmpty else { throw Failure(reason: "Live recovery reported an error") }
            return
        }
        guard try Data(contentsOf: sample) == latest, fm.fileExists(atPath: marker.path) == marked else {
            throw Failure(reason: "Unexpected state after process exit")
        }
        if marked {
            let backup = root.appendingPathComponent("original")
            try fm.moveItem(at: archive, to: backup)
            for variant in ["missing", "truncated", "wrong-root"] {
                if variant == "truncated" { try Data(contentsOf: backup).dropLast().write(to: archive) }
                if variant == "wrong-root" {
                    try EncryptedDirectoryArchive.seal(roots: ["other": home], to: archive, key: key)
                }
                let before = variant == "missing" ? nil : try Data(contentsOf: archive)
                errors.removeAll()
                await manager.recoverUnsealedProfiles()
                guard errors.count == 1 else { throw Failure(reason: "Unlock did not report \(variant)") }
                var refused = false
                do { _ = try await vault.prepareForLaunch(profileID: id, key: key) } catch { refused = true }
                guard refused, try Data(contentsOf: sample) == latest, fm.fileExists(atPath: marker.path) else {
                    throw Failure(reason: "Lost local files or allowed launch with \(variant)")
                }
                do {
                    _ = try await manager.createRestorePoint(id, name: "Must refuse")
                    throw Failure(reason: "Allowed a restore point while cleanup was unresolved")
                } catch ProfileManager.RestorePointRefusal.unsealed {}
                let after = fm.fileExists(atPath: archive.path) ? try Data(contentsOf: archive) : nil
                guard before == after else { throw Failure(reason: "Recovery altered the rejected archive") }
                print("TABS preserved remainder and blocked launch and backup with \(variant) archive")
                if variant != "missing" { try fm.removeItem(at: archive) }
            }
            try fm.moveItem(at: backup, to: archive)
            try Data([1]).write(to: marker)
            errors.removeAll()
            await manager.recoverUnsealedProfiles()
            guard errors.count == 1, try Data(contentsOf: marker) == Data([1]), try Data(contentsOf: sample) == latest else {
                throw Failure(reason: "Unexpected marker was accepted")
            }
            try Data().write(to: marker)
        } else {
            guard let bytes = try Self.partialSize(archive), bytes >= 8 << 20, bytes < 64 << 20 else {
                throw Failure(reason: "No interrupted archive")
            }
            let prior = root.appendingPathComponent("prior")
            try EncryptedDirectoryArchive.unseal(from: archive, key: key, destinations: [ProfileTransfer.safariHomeLabel: prior])
            guard try Data(contentsOf: prior.appendingPathComponent("sample")) == old else {
                throw Failure(reason: "Previous archive was replaced early")
            }
        }
        errors.removeAll()
        await manager.recoverUnsealedProfiles()
        guard errors.isEmpty, !fm.fileExists(atPath: home.path), !fm.fileExists(atPath: marker.path) else {
            throw Failure(reason: "Unlock recovery failed")
        }
        if marked {
            _ = try await manager.createRestorePoint(id, name: "After recovery")
            // A crash can also leave the marker alone, after removal of the
            // last file. The next launch must clear it and restore normally.
            try Data().write(to: marker)
        }
        print("TABS manager recovered, unfinished temporary archive bytes=\(try Self.partialSize(archive) ?? 0)")
    }

    func verify(_ repo: ProfileRepository, _ id: UUID) throws {
        let home = SafariHomeVault(repository: repo).homeDirectory(for: id)
        for name in ["sample", "second"] {
            guard try Data(contentsOf: home.appendingPathComponent(name)) == latest else {
                throw Failure(reason: "Lost latest \(name)")
            }
        }
        if !marked && !live {
            let data = try Data(contentsOf: home.appendingPathComponent("payload"), options: .mappedIfSafe)
            guard data == Data(repeating: 91, count: 64 << 20) else { throw Failure(reason: "Payload differs") }
        }
        print("TABS latest fixture files restored")
    }
}
#endif
