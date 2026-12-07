#if DEBUG
import AppKit
import BrowserCore
import WebKit
import SwiftUI

/// scripts/check_profile_seal.py runs a dedicated, disposable application identity.
/// All files below WebKit's test roots belong to freshly generated fixture IDs.
@MainActor
enum ProfileSealCheck {
    struct Failure: Error { let reason: String }
    private static let fm = FileManager.default
    private static let count = 2048

    static func start() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let env = ProcessInfo.processInfo.environment
                guard Bundle.main.bundleIdentifier == "io.lumenbrowser.Lumen.SealCheck",
                      let path = env["LUMEN_SEAL_ROOT"], let mode = env["LUMEN_SEAL_CASE"] else {
                    throw Failure(reason: "Use scripts/check_profile_seal.py and a dedicated debug bundle")
                }
                let root = URL(fileURLWithPath: path, isDirectory: true)
                let repo: ProfileRepository
                let id: UUID
                if mode == "recover" {
                    repo = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
                    let items = repo.list()
                    guard items.count == 1, let item = items.first, item.name == "Seal fixture" else {
                        throw Failure(reason: "Wrong fixture")
                    }
                    id = item.id
                } else {
                    repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "fixture", iterations: 1000))
                    id = try repo.create(name: "Seal fixture", configuration: ProfileConfiguration(matchProxyLocation: false)).id
                }
                let vault = WebDataStoreVault(repository: repo)
                vault.retryDelays = [0, 1]
                switch mode {
                case "interrupt": try await interrupt(repo, vault, id)
                case "recover": try await recover(repo, vault, id)
                case "uncertain", "marker-failure": try await uncertain(repo, vault, id, failWrite: mode == "marker-failure")
                case "busy": try await busy(repo, vault, id)
                case "stop-full": try await stopFull(repo, id, root)
                case "full": try await full(repo, vault, id, root)
                default: throw Failure(reason: "Unknown fixture")
                }
                for dir in WebDataStoreVault.discoverDirectories(for: id) { try fm.removeItem(at: dir) }
                print("SEAL PASS \(mode)")
                exit(0)
            } catch {
                print("SEAL FAIL \(error)")
                exit(1)
            }
        }
        NSApp.run()
        exit(1)
    }

    private static func expect(_ value: Bool, _ reason: String) throws {
        if !value { throw Failure(reason: reason) }
    }

    private static func page(_ id: UUID) async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WebDataStoreVault.makeStore(for: id)
        let view = WKWebView(frame: .zero, configuration: config)
        view.loadHTMLString("<p>Local fixture</p>", baseURL: nil)
        try await Task.sleep(for: .milliseconds(800))
        return view
    }

    private static func directory(_ id: UUID, extra: Bool = false) -> URL {
        let root = WebDataStoreVault.layout.searchRoots[0].appendingPathComponent("WebsiteDataStore")
        return (extra ? root.appendingPathComponent("Fixture") : root).appendingPathComponent(id.uuidString.lowercased())
    }

    private static func interrupt(_ repo: ProfileRepository, _ vault: WebDataStoreVault, _ id: UUID) async throws {
        _ = try await page(id)
        try await Task.sleep(for: .seconds(1))
        let files = directory(id).appendingPathComponent("fixture")
        // The extra root belongs to the archive, but WebKit itself does not sweep it.
        // It leaves real residue even if a helper finishes deleting after our exit.
        let extra = directory(id, extra: true)
        for url in [files, extra] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        try Data("keep".utf8).write(to: extra.appendingPathComponent("second"))
        for i in 0..<count { try Data(String(i).utf8).write(to: files.appendingPathComponent(String(i))) }
        let marker = vault.forcedSealMarkerURL(for: id)
        let calls = WebDataStoreVault.removeCallCount
        // While awaiting the real WebKit callback, before the manager's own sweep.
        let observer = Task { @MainActor in
            while !Task.isCancelled {
                if WebDataStoreVault.removeCallCount > calls, WebDataStoreVault.isRegistered(id),
                   let names = try? fm.contentsOfDirectory(atPath: files.path), !names.isEmpty, names.count < count {
                    print("SEAL mid-removal remaining=\(names.count) marker=\(fm.fileExists(atPath: marker.path))")
                    _exit(fm.fileExists(atPath: marker.path) ? 86 : 87)
                }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        defer { observer.cancel() }
        try await vault.seal(profileID: id, key: repo.profileKey(for: id))
        throw Failure(reason: "Did not observe WebKit part-way through removal")
    }

    private static func recover(_ repo: ProfileRepository, _ vault: WebDataStoreVault, _ id: UUID) async throws {
        let key = try repo.profileKey(for: id)
        let archive = repo.webDataArchiveURL(for: id)
        let marker = vault.forcedSealMarkerURL(for: id)
        let bytes = try Data(contentsOf: archive)
        try expect(try Data(contentsOf: marker) == WebDataStoreVault.pendingRemoval, "Missing pending marker")
        let extra = directory(id, extra: true).appendingPathComponent("second")
        try expect(fm.fileExists(atPath: marker.path) && fm.fileExists(atPath: extra.path), "Missing interrupted removal")
        do {
            try await vault.seal(profileID: id, key: key)
            throw Failure(reason: "Active retry overwrote interrupted removal")
        } catch WebDataStoreVault.VaultError.cleanupPending {}
        let manager = ProfileManager(repository: repo)
        var errors: [String] = []
        manager.onError = { errors.append($0) }
        try bytes.dropLast().write(to: archive, options: .atomic)
        await manager.recoverUnsealedProfiles()
        try expect(errors.count == 1 && fm.fileExists(atPath: marker.path) && fm.fileExists(atPath: extra.path),
                   "Unreadable archive must preserve residue and report failure")
        try bytes.write(to: archive, options: .atomic)
        errors.removeAll()
        await manager.recoverUnsealedProfiles()
        try expect(errors.isEmpty && !fm.fileExists(atPath: marker.path), "Unlock did not finish cleanup")
        try expect(try Data(contentsOf: archive) == bytes, "Archive changed")
        try expect(try await vault.prepareForLaunch(profileID: id, key: key) == .archive, "Expected archive")
        let files = directory(id).appendingPathComponent("fixture")
        for i in 0..<count {
            try expect(try Data(contentsOf: files.appendingPathComponent(String(i))) == Data(String(i).utf8), "Wrong restored file")
        }
        try expect(try Data(contentsOf: extra) == Data("keep".utf8), "Missing extra root")
        print("SEAL verified \(count) files and extra root after interrupted removal")
    }

    private static func busy(_ repo: ProfileRepository, _ vault: WebDataStoreVault, _ id: UUID) async throws {
        let key = try repo.profileKey(for: id)
        let marker = vault.forcedSealMarkerURL(for: id)
        let sample = directory(id).appendingPathComponent("sample")
        var held: WKWebView? = try await page(id)
        try fm.createDirectory(at: directory(id), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: sample)
        do {
            try await vault.seal(profileID: id, key: key)
            throw Failure(reason: "Accepted a live view")
        } catch WebDataStoreVault.VaultError.storeStillInUse {}
        try expect(!fm.fileExists(atPath: marker.path), "Busy refusal left a deletion marker")
        let archive = repo.webDataArchiveURL(for: id)
        let label = try WebDataStoreVault.layout.label(for: directory(id))
        let stamp = try EncryptedDirectoryArchive.seal(roots: [label: directory(id)], to: archive, key: key).stamp
        try WebDataStoreVault.pendingRemoval.write(to: marker, options: .atomic)
        try Data("new".utf8).write(to: sample)
        let networkBusy = NSError(domain: "WKWebSiteDataStore", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Data store is in use (by network process)"])
        guard case .storeStillInUse(let found) = try await vault.removalFailure(networkBusy, profileID: id, archived: stamp)
                as? WebDataStoreVault.VaultError, found == id else {
            throw Failure(reason: "Network process refusal was not recognized")
        }
        try expect(!fm.fileExists(atPath: marker.path), "Network process refusal left a deletion marker")
        vault.forceSealWhenStoreStaysInUse = true
        let result = try await vault.seal(profileID: id, key: key)
        try expect(result.forced && fm.fileExists(atPath: marker.path), "Forced quit lost marker")
        withExtendedLifetime(held) {}
        held = nil
        try await Task.sleep(for: .seconds(1))
        try expect(try await vault.prepareForLaunch(profileID: id, key: key) == .archive, "Expected archive")
        try expect(try Data(contentsOf: sample) == Data("new".utf8), "Lost later write")
        vault.forceSealWhenStoreStaysInUse = false
        _ = try await page(id)
        try await Task.sleep(for: .seconds(1))
        try await vault.seal(profileID: id, key: key)
        try expect(!fm.fileExists(atPath: marker.path) && !WebDataStoreVault.isRegistered(id), "Normal stop did not finish")
    }

    /// Exercise the error handler directly. The OS does not provide a way to
    /// choose the error returned by a partially completed asynchronous removal.
    private static func uncertain(_ repo: ProfileRepository, _ vault: WebDataStoreVault, _ id: UUID, failWrite: Bool) async throws {
        let key = try repo.profileKey(for: id)
        let marker = vault.forcedSealMarkerURL(for: id)
        let archive = repo.webDataArchiveURL(for: id)
        let dir = directory(id)
        let sample = dir.appendingPathComponent("sample")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: sample)
        let label = try WebDataStoreVault.layout.label(for: dir)
        let stats = try EncryptedDirectoryArchive.seal(roots: [label: dir], to: archive, key: key)
        let saved = try Data(contentsOf: archive)
        let failure = POSIXError(.EIO)
        try WebDataStoreVault.pendingRemoval.write(to: marker, options: .atomic)
        let retry = try await vault.removalFailure(failure, profileID: id, archived: stats.stamp)
        try expect((retry as NSError).code == Int(EIO) && !fm.fileExists(atPath: marker.path), "Unchanged tree cannot retry")
        try WebDataStoreVault.pendingRemoval.write(to: marker, options: .atomic)
        let newer = Data("new".utf8)
        try newer.write(to: sample)
        // Code 1 without the explicit refusal must not authorize overwriting a changed tree.
        let unknown = NSError(domain: "WKWebSiteDataStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown"])
        let folder = marker.deletingLastPathComponent()
        let mode = try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as! NSNumber
        if failWrite { try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path) }
        defer { if failWrite { try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path) } }
        do {
            _ = try await vault.removalFailure(unknown, profileID: id, archived: stats.stamp)
            throw Failure(reason: "Ambiguous removal allowed retry")
        } catch WebDataStoreVault.VaultError.uncertainRemoval where !failWrite {
        } catch where failWrite && (error as NSError).domain == NSCocoaErrorDomain {
            try expect(try Data(contentsOf: marker) == WebDataStoreVault.pendingRemoval, "Lost pending marker")
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
        }
        let again = WebDataStoreVault(repository: repo)
        for active in [true, false] {
            do {
                try await again.seal(profileID: id, key: key, activeStore: active)
                throw Failure(reason: "Ambiguous removal allowed resealing")
            } catch WebDataStoreVault.VaultError.cleanupPending where active && failWrite {
            } catch WebDataStoreVault.VaultError.uncertainRemoval where !active || !failWrite {}
        }
        do {
            _ = try await again.prepareForLaunch(profileID: id, key: key)
            throw Failure(reason: "Ambiguous removal allowed launch")
        } catch WebDataStoreVault.VaultError.uncertainRemoval {}
        try expect(try Data(contentsOf: archive) == saved, "Changed archive")
        try expect(try Data(contentsOf: sample) == newer, "Changed working copy")
        try expect(try !Data(contentsOf: marker).isEmpty, "Lost review record")

        if !failWrite {
            let manager = ProfileManager(repository: repo)
            do {
                try await manager.launch(id)
                throw Failure(reason: "Normal launch ignored the conflicting archive")
            } catch WebDataStoreVault.VaultError.uncertainRemoval {}

            let reviewRecord = try Data(contentsOf: marker)
            func backups() throws -> [URL] {
                try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: []).filter {
                    $0.lastPathComponent.hasPrefix("webdata-recovery-") && $0.pathExtension == "pbsa"
                }
            }

            let damaged = Data(saved.dropLast())
            try damaged.write(to: archive, options: .atomic)
            do {
                try await manager.restoreProfileArchive(id)
                throw Failure(reason: "Recovered a damaged archive")
            } catch where !(error is Failure) {}
            try expect(try Data(contentsOf: archive) == damaged && Data(contentsOf: sample) == newer
                        && Data(contentsOf: marker) == reviewRecord && backups().isEmpty,
                       "A damaged archive caused the working files or marker to change")
            try saved.write(to: archive, options: .atomic)
            var configuration = try repo.loadConfiguration(id)
            configuration.startURL = URL(string: "about:blank")
            try repo.saveConfiguration(configuration, for: id)
            let homeVault = SafariHomeVault(repository: repo)
            let home = homeVault.homeDirectory(for: id)
            let currentLayout = WebDataStoreVault.layout
            let childLayout = WebKitDataLayout(library: home.appendingPathComponent("Library"),
                                               bundleID: currentLayout.bundleID, sandboxed: currentLayout.sandboxed)
            let childDirectory = try childLayout.destination(forLabel: label, profileID: id)
            try fm.createDirectory(at: childDirectory, withIntermediateDirectories: true)
            let childNewer = Data("newer in profile process".utf8)
            let childSample = childDirectory.appendingPathComponent("sample")
            try childNewer.write(to: childSample)
            let safariFile = home.appendingPathComponent("safari-state")
            try Data("Safari state".utf8).write(to: safariFile)
            try await homeVault.seal(profileID: id, key: key)

            let model = AppModel()
            model.welcomeFinished = true
            await model.unlock(password: "fixture")
            guard let opened = model.manager else { throw Failure(reason: "Could not open the recovery fixture") }
            await opened.waitWhileBusy()
            try expect(model.errorMessage == nil, "Unlock interrupted the user before they chose a profile")
            await model.launch(id)
            try expect(model.archiveRecoveryProfile == id
                        && model.errorMessage?.contains(L("webdata.recovery.explanation")) == true,
                       "Opening the blocked profile did not offer archive recovery")
            model.errorMessage = nil
            try expect(model.archiveRecoveryProfile == nil, "Dismissing the recovery alert kept its action")

            await model.recoverProfileArchive(id)
            try expect(await opened.waitForWindow(id, seconds: 30) && model.errorMessage == nil,
                       "Recovery did not open the original profile")
            var backedUp: Set<Data> = []
            for (index, backup) in try backups().enumerated() {
                let check = repo.root.appendingPathComponent("recovery-backup-check-\(index)", isDirectory: true)
                try EncryptedDirectoryArchive.unseal(from: backup, key: key, destinations: [label: check])
                backedUp.insert(try Data(contentsOf: check.appendingPathComponent("sample")))
            }
            try expect(backedUp == [newer, childNewer], "A working version was missing from the encrypted backups")
            try expect(!fm.fileExists(atPath: marker.path), "Recovery left the original profile blocked")
            try expect(try Data(contentsOf: childSample) == Data("old".utf8) && Data(contentsOf: archive) == saved,
                       "Restoring did not keep the chosen archive intact")
            try expect(try Data(contentsOf: safariFile) == Data("Safari state".utf8),
                       "Restoring website data changed other Safari state")
            await model.stop(id)
            await model.launch(id)
            try expect(await opened.waitForWindow(id, seconds: 30) && model.errorMessage == nil,
                       "The recovery alert returned when reopening the original profile")
            await model.stop(id)
            await model.lock()
            // Recreate the legacy marker and changed file for the automatic
            // retry below, independently of the user's choice just checked.
            try saved.write(to: archive, options: .atomic)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try reviewRecord.write(to: marker, options: .atomic)
            try newer.write(to: sample)
        }

        // Once the live owner has closed, a tree left partially removed can
        // contain only archived files even though the earlier seal marked it uncertain.
        try fm.removeItem(at: sample)
        try expect(try await again.prepareForLaunch(profileID: id, key: key) == .archive,
                   "Verified removal residue blocked launch")
        try expect(try Data(contentsOf: sample) == Data("old".utf8), "Incomplete archive restore")
        try expect(try Data(contentsOf: archive) == saved, "Recovery rewrote the archive")
        try expect(!fm.fileExists(atPath: marker.path), "Recovery left the profile blocked")
    }

    private static func restrict(_ root: URL, leaving bytes: Int) throws -> URL {
        let attributes = try fm.attributesOfFileSystem(forPath: root.path)
        guard let total = attributes[.systemSize] as? NSNumber, total.intValue <= 128 << 20,
              let free = attributes[.systemFreeSize] as? NSNumber, (12 << 20 ... 128 << 20).contains(free.intValue) else {
            throw Failure(reason: "Requires the small dedicated disk image")
        }
        let filler = root.appendingPathComponent("filler")
        try Data(repeating: 0, count: free.intValue - bytes).write(to: filler)
        return filler
    }

    private static func alertText(_ view: NSView?) -> String {
        guard let view else { return "" }
        if let field = view as? NSTextField { return field.stringValue }
        if let text = view as? NSTextView { return text.string }
        return view.subviews.map { alertText($0) }.joined(separator: " ")
    }

    private static func stopFull(_ repo: ProfileRepository, _ id: UUID, _ root: URL) async throws {
        guard AppEnvironment.vaultDirectory.standardizedFileURL == root.standardizedFileURL,
              Bundle.main.object(forInfoDictionaryKey: "PBAccountServerURL") == nil,
              ProcessInfo.processInfo.environment["PB_ACCOUNT_SERVER_URL"] == nil else {
            throw Failure(reason: "Requires an isolated local vault")
        }
        let model = AppModel()
        model.welcomeFinished = true
        await model.unlock(password: "fixture")
        guard let manager = model.manager else { throw Failure(reason: "Could not open fixture") }
        let window = SettingsFlowCheck.host(RootView().environmentObject(model), size: CGSize(width: 940, height: 650))
        defer { window.orderOut(nil) }
        let home = SafariHomeVault(repository: repo)
        let sample = home.homeDirectory(for: id).appendingPathComponent("sample")
        let payload = Data(repeating: 21, count: 12 << 20)
        try await manager.launch(id)
        guard await manager.waitForWindow(id, seconds: 30) else { throw Failure(reason: "Missing fixture window") }
        try payload.write(to: sample)
        let filler = try restrict(root, leaving: 4 << 20)
        await model.stop(id)
        let expected = L("profile.seal.outOfSpace")
        try expect(model.errorMessage?.contains(expected) == true, "Missing stop error: \(model.errorMessage ?? "none")")
        for _ in 0..<80 where !alertText(window.attachedSheet?.contentView).contains(expected) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let shown = alertText(window.attachedSheet?.contentView)
        try expect(shown.contains(expected) && shown.contains("Seal fixture"), "Missing alert text: \(shown)")
        print("SEAL stop alert \(shown)")
        try expect(try Data(contentsOf: sample) == payload, "Stop removed working data")
        try fm.removeItem(at: filler)
        model.errorMessage = nil
        await model.lock()
        await model.unlock(password: "fixture")
        guard let reopened = model.manager else { throw Failure(reason: "Could not unlock after freeing space") }
        for _ in 0..<200 where fm.fileExists(atPath: sample.path) { try await Task.sleep(for: .milliseconds(50)) }
        await reopened.waitWhileBusy()
        try expect(!fm.fileExists(atPath: sample.path) && model.errorMessage == nil, "Unlock did not retry the seal")
        try await reopened.launch(id)
        try expect(await reopened.waitForWindow(id, seconds: 30), "No window after recovery")
        try expect(try Data(contentsOf: sample) == payload, "Reopening lost working data")
        await model.stop(id)
        try expect(model.errorMessage == nil && !fm.fileExists(atPath: sample.path), "Second stop failed")
        await model.lock()
    }

    private static func full(_ repo: ProfileRepository, _ vault: WebDataStoreVault, _ id: UUID, _ root: URL) async throws {
        let home = SafariHomeVault(repository: repo)
        let key = try repo.profileKey(for: id)
        let sources = [directory(id), home.homeDirectory(for: id)]
        let archives = [repo.webDataArchiveURL(for: id), repo.safariHomeArchiveURL(for: id)]
        func seed(_ data: Data) throws {
            for dir in sources {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try data.write(to: dir.appendingPathComponent("sample"))
            }
        }
        try seed(Data("old".utf8))
        try await vault.seal(profileID: id, key: key, activeStore: false)
        try await home.seal(profileID: id, key: key)
        let old = try archives.map { try Data(contentsOf: $0) }
        let large = Data(repeating: 43, count: 8 << 20)
        try seed(large)
        let filler = try restrict(root, leaving: 2 << 20)
        let manager = ProfileManager(repository: repo)
        var errors: [String] = []
        manager.onError = { errors.append($0) }
        let expected = L("profile.seal.outOfSpace")
        try expect(expected.contains(Localization.languageCode == "ru" ? "Освободите место" : "Free up space"), "Missing translation")
        let calls = WebDataStoreVault.removeCallCount
        vault.forceSealWhenStoreStaysInUse = true
        do {
            try await vault.seal(profileID: id, key: key)
            throw Failure(reason: "Unexpected seal on a full disk")
        } catch ProfileSealFailure.outOfSpace {}
        await manager.recoverUnsealedProfiles()
        for text in errors { print("SEAL message \(text)") }
        try expect(errors.count == 2 && errors.allSatisfy { $0.contains(expected) }, "Wrong recovery messages")
        try expect(WebDataStoreVault.removeCallCount == calls, "Removal started after failed write")
        for (index, url) in archives.enumerated() {
            try expect(try Data(contentsOf: url) == old[index], "Prior archive changed")
            try expect(try Data(contentsOf: sources[index].appendingPathComponent("sample")) == large, "Working file lost")
        }
        try fm.removeItem(at: filler)
        errors.removeAll()
        await manager.recoverUnsealedProfiles()
        try expect(errors.isEmpty && sources.allSatisfy { !fm.fileExists(atPath: $0.path) }, "Retry failed")
        _ = try await vault.prepareForLaunch(profileID: id, key: key)
        _ = try await home.prepareForLaunch(profileID: id, key: key)
        for dir in sources {
            try expect(try Data(contentsOf: dir.appendingPathComponent("sample")) == large, "Wrong bytes after retry")
        }
    }
}
#endif
