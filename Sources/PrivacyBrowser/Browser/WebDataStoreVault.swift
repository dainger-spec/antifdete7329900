import BrowserCore
import CryptoKit
import Foundation
import os
import WebKit

/// Keeps a profile's WebKit data (cookies, localStorage, IndexedDB, cache, service
/// workers, HSTS, …) encrypted on disk while the profile is not running.
///
/// PLATFORM LIMITATION — why this is an archive/restore cycle and not transparent encryption:
/// WebKit writes a persistent `WKWebsiteDataStore(forIdentifier:)` to directories it
/// chooses itself; there is no public API to relocate it (e.g. into an encrypted disk
/// image) or to supply an encryption key. (`_WKWebsiteDataStoreConfiguration` can set
/// directories but is private API.) So:
///   * on launch, `webdata.pbsa` is decrypted into WebKit's directories;
///   * while the profile runs, that data is plaintext on disk (protected only by
///     FileVault, file permissions and — when sandboxed — the app container);
///   * on stop, the directories are archived + encrypted and then removed via
///     `WKWebsiteDataStore.remove(forIdentifier:)`.
///
/// Directory locations come from `WebKitDataLayout` (discovery by UUID name, plus translation
/// between the sandboxed and non-sandboxed layouts). `--self-test` verifies them on the
/// running macOS version.
///
/// A crash while a profile is running leaves plaintext on disk until the next unlock,
/// when `ProfileManager.recoverUnsealedProfiles` re-seals it.
@MainActor
final class WebDataStoreVault {
    private let repository: ProfileRepository
    private let log = Logger(subsystem: "PrivacyBrowser", category: "WebDataStoreVault")

    /// Set when the app quits (`ProfileManager.prepareForQuit`): a live store WebKit still holds
    /// after the last attempt is force-sealed (see `forceSeal`) instead of left decrypted. Only
    /// right before the process exits — a running app may still use the store.
    var forceSealWhenStoreStaysInUse = false

    /// Seconds to wait before each attempt to seal a live store (self-test hook).
    var retryDelays: [UInt64] = [1, 2, 3, 5, 8]

    init(repository: ProfileRepository) {
        self.repository = repository
    }

    enum VaultError: LocalizedError {
        case storeStillInUse(UUID)

        var errorDescription: String? {
            switch self {
            case .storeStillInUse:
                return L("webdata.error.stillInUse")
            }
        }
    }

    struct SealResult {
        var directories: [URL] = []
        var stats = EncryptedDirectoryArchive.Stats()
        var attempts = 0
        /// Sealed by `forceSeal`: WebKit kept the store in use until the end.
        var forced = false
        /// How many times the data was archived, and how many times it was not because it was
        /// still what the last archive read (`archiveIfChanged`).
        var archivePasses = 0
        var archivePassesSkipped = 0
    }

    /// Written by `forceSeal`, and by every seal before it deletes what it sealed (removed once all
    /// of it is gone): the archive is the profile's data, and WebKit directories found later are
    /// residue — written after a forced seal, or left by a deletion that stopped part-way — to be
    /// discarded, never sealed over the archive. A multi-root restore reuses this marker,
    /// recording the identities of its own directories until every rename succeeds.
    func forcedSealMarkerURL(for profileID: UUID) -> URL {
        repository.directory(for: profileID).appendingPathComponent("webdata.forced")
    }

    /// Layout of the running process (sandboxed or not).
    nonisolated static var layout: WebKitDataLayout {
        WebKitDataLayout(library: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].resolvingSymlinksInPath(),
                         bundleID: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName,
                         sandboxed: AppEnvironment.isSandboxed)
    }

    nonisolated static func discoverDirectories(for profileID: UUID) -> [URL] {
        layout.discoverDirectories(for: profileID)
    }

    /// Identifiers whose `WKWebsiteDataStore(forIdentifier:)` this process created and has not
    /// removed yet. Only these are passed to `WKWebsiteDataStore.remove(forIdentifier:)`; any
    /// other profile's data is deleted by sweeping its directories. This gate is what fixes the
    /// delete crash: before it, deleting a profile right after unlock handed WebKit an identifier
    /// in a process where no WebKit object existed yet (see `ensureWebKitInitialized`).
    private static var registeredStoreIDs: Set<UUID> = []

    private static var webKitInitialized = false

    /// How many times this process called `remove(forIdentifier:)` (self-test hook).
    private(set) static var removeCallCount = 0

    /// Whether `deleteData` would hand this profile's identifier to WebKit (self-test hook).
    static func isRegistered(_ profileID: UUID) -> Bool {
        registeredStoreIDs.contains(profileID)
    }

    /// Initializes WebKit (`InitializeWebKit2`, which installs `RunLoop::main()`).
    ///
    /// `WKWebsiteDataStore.nonPersistent()` and `remove(forIdentifier:)` do not initialize WebKit
    /// themselves, yet both use `RunLoop::main()`: the non-persistent store's constructor builds a
    /// timer on it (`AuthenticatorManager`), and `remove` completes through it from its IO queue.
    /// As the first WebKit use in the process (e.g. right after unlock) either one is an
    /// EXC_BAD_ACCESS. `WKWebsiteDataStore(forIdentifier:)`, `.default()` and `WKWebView` do
    /// initialize WebKit.
    ///
    /// Creates neither a data store nor a web view: it creates a configuration's process pool,
    /// which initializes WebKit on every macOS version (macOS 14's `WKWebViewConfiguration.init`
    /// already does it; newer WebKit does it when the pool is created).
    static func ensureWebKitInitialized() {
        guard !webKitInitialized else { return }
        (ProcessPoolInitializer() as WebKitInitializing).initializeWebKit()
        webKitInitialized = true
    }

    /// The only caller of `WKWebsiteDataStore.remove(forIdentifier:)`. Main-actor isolated (the
    /// class is `@MainActor`), so no queue hopping is needed.
    private static func removeStore(for profileID: UUID) async throws {
        // Defensive: a registered identifier implies `makeStore` already initialized WebKit.
        ensureWebKitInitialized()
        removeCallCount += 1
        try await WKWebsiteDataStore.remove(forIdentifier: profileID)
        // Removed: a later delete of this profile only sweeps directories. The next launch
        // registers it again through `makeStore`.
        registeredStoreIDs.remove(profileID)
    }

    /// Creates a profile's persistent data store. Always use this instead of calling
    /// `WKWebsiteDataStore(forIdentifier:)` directly, so `deleteData` knows it may remove it.
    ///
    /// The store is the one `WKWebsiteDataStore(forIdentifier:)` makes — the same directories —
    /// but with a browser's share of the disk for what sites store (`BrowserStorageQuota`), as
    /// Safari's own stores have it. A store of this identifier WebKit still holds (a seal it has
    /// not let go of yet) is that store again, as `forIdentifier:` would return it: never a second
    /// one on the same directories.
    static func makeStore(for profileID: UUID) -> WKWebsiteDataStore {
        registeredStoreIDs.insert(profileID)
        excludeRootsFromCopies()
        if let live = liveStores.object(forKey: profileID as NSUUID) { return live }
        let store = BrowserStorageQuota.persistentStore(identifier: profileID) ?? WKWebsiteDataStore(forIdentifier: profileID)
        liveStores.setObject(store, forKey: profileID as NSUUID)
        return store
    }

    /// The stores `makeStore` made that WebKit or the app still hold, by profile.
    private static let liveStores = NSMapTable<NSUUID, WKWebsiteDataStore>.strongToWeakObjects()

    private static var rootsExcluded = false

    /// WebKit's directories of this app hold a running profile's data in plaintext: excluded from
    /// Time Machine and its local snapshots, which would keep that plaintext after the seal. The
    /// exclusion is an attribute of the folder, which the app never removes (only the profiles'
    /// directories inside it), so once per process is enough.
    private static func excludeRootsFromCopies() {
        guard !rootsExcluded else { return }
        rootsExcluded = true
        for root in layout.searchRoots {
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var url = root
                try url.setResourceValues(values)
                // Read back from a URL of its own (no cached value): set, or only said to be.
                let readBack = try URL(fileURLWithPath: root.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
                if readBack != true {
                    // Measured in the sandboxed build (CI run 384): set without an error, read back
                    // false. The same mark written as the attribute it is, and what that does.
                    exclusionFailures.append("\(root.lastPathComponent): set without error, reads back \(String(describing: readBack)); \(markExcludedDirectly(root))")
                }
            } catch {
                exclusionFailures.append("\(root.lastPathComponent): \(error.logKind) \(error.localizedDescription)")
                Logger(subsystem: "PrivacyBrowser", category: "WebDataStoreVault")
                    .error("Could not keep \(root.path, privacy: .private) out of backups: \(error.logKind, privacy: .public)")
            }
        }
    }

    /// Time Machine's exclusion mark written directly (the extended attribute the resource value
    /// stands for), and what came of it.
    private static func markExcludedDirectly(_ root: URL) -> String {
        guard let value = try? PropertyListSerialization.data(fromPropertyList: "com.apple.backupd", format: .binary, options: 0) else {
            return "no attribute value"
        }
        let name = "com.apple.metadata:com_apple_backup_excludeItem"
        let result = value.withUnsafeBytes { setxattr(root.path, name, $0.baseAddress, $0.count, 0, 0) }
        if result != 0 { return "setxattr: \(String(cString: strerror(errno)))" }
        let readBack = try? URL(fileURLWithPath: root.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        return "setxattr: done, reads back \(String(describing: readBack))"
    }

    /// The roots `excludeRootsFromCopies` could not mark, and why (the self-test shows them).
    private(set) static var exclusionFailures: [String] = []
    /// Whether `excludeRootsFromCopies` has run in this process (the self-test shows it).
    static var rootsExclusionRan: Bool { rootsExcluded }

    // MARK: Launch

    /// What the profile's store comes up with at a launch (`prepareForLaunch`).
    enum Restored: Equatable {
        /// Plaintext an earlier run left (a crash): used as it is.
        case residue
        /// The archive, decrypted.
        case archive
        /// Neither: the store starts empty (a profile that never stored anything — or whose
        /// archive is gone; its synced cookies are then not recorded as deleted, CookieJarDocument.atLaunch).
        case nothing
    }

    /// Decrypts the profile's archived WebKit data into WebKit's directories.
    /// Must be called before the profile's `WKWebsiteDataStore` is created.
    @discardableResult
    func prepareForLaunch(profileID: UUID, key: SymmetricKey) async throws -> Restored {
        let layout = Self.layout
        try await discardArchivedResidue(profileID: profileID, key: key)
        let residue = layout.discoverDirectories(for: profileID)
        if !residue.isEmpty {
            // Leftover plaintext from a crash. It is newer than the archive (it was produced
            // by unsealing that archive and then browsing), so keep it; the next stop seals it.
            log.notice("Using unsealed WebKit data left by a previous run for profile \(profileID.uuidString, privacy: .public)")
            return .residue
        }
        let archive = repository.webDataArchiveURL(for: profileID)
        guard FileManager.default.fileExists(atPath: archive.path) else { return .nothing }
        let marker = forcedSealMarkerURL(for: profileID)
        _ = try await Task.detached(priority: .userInitiated) {
            try EncryptedDirectoryArchive.unseal(from: archive, key: key, installationMarker: marker) { label in
                try layout.destination(forLabel: label, profileID: profileID)
            }
        }.value
        return .archive
    }

    // MARK: Stop

    /// Seals the profile's WebKit data. Call after every `WKWebView` and the
    /// `WKWebsiteDataStore` of the profile have been released.
    ///
    /// PLATFORM LIMITATION: there is no public "close/flush data store" API. WebKit's
    /// network process tears the session down asynchronously after the last reference to
    /// the data store goes away. We therefore: wait, archive, then call
    /// `WKWebsiteDataStore.remove(forIdentifier:)`, which fails while the store is still in
    /// use. On failure the cycle is repeated with a longer wait. A write that lands between
    /// the archive and the successful removal would be lost (never leaked in plaintext).
    ///
    /// `activeStore` must be true only when this process created the profile's
    /// `WKWebsiteDataStore` (i.e. the profile ran). Pass false for crash recovery at unlock:
    /// no live store references the leftover directories, so there is nothing for WebKit to
    /// coordinate — we archive and delete them directly, without any WebKit API (WebKit is
    /// usually not even initialized yet at that point; see `ensureWebKitInitialized`).
    @discardableResult
    func seal(profileID: UUID, key: SymmetricKey, activeStore: Bool = true) async throws -> SealResult {
        let archive = repository.webDataArchiveURL(for: profileID)
        let layout = Self.layout
        var result = SealResult()
        // Recovery after a forced seal: the directories are what WebKit wrote after that seal,
        // and the archive already holds the profile's data.
        if !activeStore, try await discardArchivedResidue(profileID: profileID, key: key) {
            result.attempts = 1
            return result
        }
        // A live store needs settle time and a WebKit-coordinated removal, with retries.
        // Recovered-from-disk data needs neither: archive once and delete the files.
        let delays: [UInt64] = activeStore ? retryDelays : [0]
        var lastError: Error?
        // What this seal's last archive read (`archiveIfChanged`): none yet.
        var archived: DirectoryStamp?
        for seconds in delays {
            result.attempts += 1
            if seconds > 0 { try? await Task.sleep(nanoseconds: seconds * 1_000_000_000) }
            let directories = layout.discoverDirectories(for: profileID)
            if directories.isEmpty { return result } // nothing was ever written, or already sealed
            result.directories = directories
            do {
                let roots = Dictionary(uniqueKeysWithValues: try directories.map { (try layout.label(for: $0), $0) })
                let stats = try await archiveIfChanged(roots, to: archive, key: key, since: archived)
                if let stats {
                    result.stats = stats
                    result.archivePasses += 1
                    archived = Self.settled(stats.stamp)
                } else {
                    result.archivePassesSkipped += 1
                }
                if activeStore {
                    try await Self.removeStore(for: profileID)
                }
            } catch {
                lastError = error
                log.notice("Seal attempt \(result.attempts) for \(profileID.uuidString, privacy: .public) failed: \(error.logKind, privacy: .public) \(String(describing: error), privacy: .private)")
                continue
            }
            // The archive holds the profile's data now. Whatever the sweep leaves, should it stop
            // part-way, is part of that data: never sealed again over the archive — the next attempt
            // used to, putting part of the profile in place of all of it — nor taken at the next
            // launch for newer data. The marker says so, as after a forced seal, before anything is
            // deleted; the next launch or unlock discards what is left. Without the marker nothing
            // is deleted: whole plaintext is sealed again at the next unlock, as after a crash.
            let marker = forcedSealMarkerURL(for: profileID)
            do {
                try Data().write(to: marker, options: .atomic)
            } catch {
                log.error("Sealed profile \(profileID.uuidString, privacy: .public), but its marker could not be written (\(error.logKind, privacy: .public)): its WebKit data is kept whole until the next unlock seals it")
                return result
            }
            // Sweep the directories. `remove(forIdentifier:)` usually clears them for a live
            // store; recovered data is simply deleted here.
            var swept = true
            for directory in layout.discoverDirectories(for: profileID) {
                do {
                    try FileManager.default.removeItem(at: directory)
                } catch {
                    swept = false
                    log.error("Sealed profile \(profileID.uuidString, privacy: .public), but could not delete \(directory.path, privacy: .private) (\(error.logKind, privacy: .public)): what is left is discarded at the next launch or unlock, never sealed")
                }
            }
            // All of it gone: the archive is current, and nothing found later is residue.
            if swept { try? FileManager.default.removeItem(at: marker) }
            log.info("Sealed profile \(profileID.uuidString, privacy: .public): \(result.stats.files) files, \(result.stats.bytes) bytes (activeStore=\(activeStore)), archived \(result.archivePasses) time(s), unchanged at \(result.archivePassesSkipped) more attempt(s)")
            return result
        }
        if activeStore && forceSealWhenStoreStaysInUse {
            log.error("WebKit kept the data store of \(profileID.uuidString, privacy: .public) in use through \(result.attempts) attempts (\(lastError.map { $0.logKind } ?? "no error", privacy: .public) \(String(describing: lastError), privacy: .private)); forcing the seal before quitting")
            return try await forceSeal(profileID: profileID, key: key, result: result, archived: archived)
        }
        log.error("Giving up sealing \(profileID.uuidString, privacy: .public): \(lastError.map { $0.logKind } ?? "no error", privacy: .public) \(String(describing: lastError), privacy: .private)")
        throw VaultError.storeStillInUse(profileID)
    }

    /// Quitting, and WebKit still holds the store after every attempt (it lets go only when the
    /// process exits): archive what is on disk now and delete the plaintext without WebKit.
    /// Nothing in this process uses the store again. Whatever WebKit writes between this and the
    /// exit is residue: the marker, written before the deletion, makes the next launch or unlock
    /// discard it instead of preferring it over this archive as it would crash leftovers.
    ///
    /// `archived`: what the last archive of this seal read. Data that is still that is not
    /// archived once more (`archiveIfChanged`): the archive there holds it.
    private func forceSeal(profileID: UUID, key: SymmetricKey, result: SealResult, archived: DirectoryStamp?) async throws -> SealResult {
        let archive = repository.webDataArchiveURL(for: profileID)
        let marker = forcedSealMarkerURL(for: profileID)
        let layout = Self.layout
        var result = result
        var archived = archived
        // Two tries: a file WebKit replaces while it is being read fails one archive pass.
        for _ in 0..<2 {
            result.attempts += 1
            let directories = layout.discoverDirectories(for: profileID)
            if directories.isEmpty { return result } // WebKit removed them after all
            result.directories = directories
            do {
                let roots = Dictionary(uniqueKeysWithValues: try directories.map { (try layout.label(for: $0), $0) })
                let stats = try await archiveIfChanged(roots, to: archive, key: key, since: archived)
                if let stats {
                    result.stats = stats
                    result.archivePasses += 1
                    archived = Self.settled(stats.stamp)
                } else {
                    result.archivePassesSkipped += 1
                }
                // Without the marker, residue would later be taken for newer data: never delete first.
                try Data().write(to: marker, options: .atomic)
                for directory in directories {
                    do {
                        try FileManager.default.removeItem(at: directory)
                    } catch {
                        // Left for the next launch or unlock to discard (the marker is in place).
                        log.error("Forced seal of \(profileID.uuidString, privacy: .public) could not delete \(directory.path, privacy: .private): \(error.logKind, privacy: .public) \(String(describing: error), privacy: .private)")
                    }
                }
                result.forced = true
                log.error("Force-sealed profile \(profileID.uuidString, privacy: .public): \(result.stats.files) files, \(result.stats.bytes) bytes, archived \(result.archivePasses) time(s), unchanged at \(result.archivePassesSkipped) more attempt(s)")
                return result
            } catch {
                log.error("Forced seal attempt for \(profileID.uuidString, privacy: .public) failed: \(error.logKind, privacy: .public) \(String(describing: error), privacy: .private)")
            }
        }
        throw VaultError.storeStillInUse(profileID)
    }

    /// Archives `roots` into `archive` — unless they are still what the last archive of this seal
    /// read (`last`, its `Stats.stamp`): then the archive there holds them as they are, and nil is
    /// returned. Each attempt archived the data whole — every file read, encrypted and written, the
    /// network cache with them — before it asked WebKit to remove the store: where WebKit keeps the
    /// store until the process ends (a profile in Safari's window: every stop CI has measured),
    /// that was four archives of the same data for one stop.
    ///
    /// "Still what it read": every directory and file beneath them has the place, kind,
    /// permissions, number, size and times it had when the archive looked at it, which it did
    /// before it read anything of it (`DirectoryStamp`). Anything else — a write since, a file
    /// more or less, a stamp that could not be taken — is archived again, as before.
    ///
    /// And only an archive of settled data stands for a later one (`settled`).
    private func archiveIfChanged(_ roots: [String: URL], to archive: URL, key: SymmetricKey,
                                  since last: DirectoryStamp?) async throws -> EncryptedDirectoryArchive.Stats? {
        if let last {
            let now = await Task.detached(priority: .userInitiated) { DirectoryStamp.of(roots: roots) }.value
            if now == last { return nil }
        }
        return try await Task.detached(priority: .userInitiated) {
            try EncryptedDirectoryArchive.seal(roots: roots, to: archive, key: key)
        }.value
    }

    /// How long every entry must have been unchanged when an archive looked at it for that archive
    /// to stand for a later one (`settled`).
    static let settledAfter: TimeInterval = 0.5

    /// `stamp`, an archive's, when the archive may stand for a later one of the same data: nothing
    /// it read had changed within `settledAfter` before it began. WebKit writes some files through
    /// a memory mapping — the file gets its size and its times as it is made, its bytes a moment
    /// later — and one read in between would be archived unfinished and look unchanged afterwards.
    /// An archive that met anything so new is followed by another at the next attempt, as every
    /// archive was before.
    static func settled(_ stamp: DirectoryStamp?) -> DirectoryStamp? {
        guard let stamp, stamp.quietSeconds >= settledAfter else { return nil }
        return stamp
    }

    /// WebKit data of the profile is on disk unsealed — a run that did not get to seal (a crash),
    /// or a forced seal's residue — so the archive is not the whole of it: the next launch takes
    /// those directories, and the next stop seals them over the archive. A restore point is
    /// neither made from nor put into such a profile.
    func holdsUnsealedData(profileID: UUID) -> Bool {
        !Self.discoverDirectories(for: profileID).isEmpty
    }

    /// An empty marker is a completed seal. A restore records the directories it owns and
    /// can remove only those copies. Keep the marker if recovery cannot finish.
    @discardableResult
    private func discardArchivedResidue(profileID: UUID, key: SymmetricKey) async throws -> Bool {
        let marker = forcedSealMarkerURL(for: profileID)
        let archive = repository.webDataArchiveURL(for: profileID)
        let layout = Self.layout
        return try await Task.detached(priority: .userInitiated) {
            let record: Data
            do { record = try Data(contentsOf: marker) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
            if record.isEmpty {
                let directories = layout.discoverDirectories(for: profileID)
                if !directories.isEmpty {
                    _ = try EncryptedDirectoryArchive.labels(in: archive, key: key)
                    for directory in directories { try FileManager.default.removeItem(at: directory) }
                }
            } else {
                try EncryptedDirectoryArchive.discardInterruptedInstallation(record: record, from: archive, key: key) { label in
                    try layout.destination(forLabel: label, profileID: profileID)
                }
            }
            try FileManager.default.removeItem(at: marker)
            return true
        }.value
    }

    // MARK: Delete

    /// Removes the profile's WebKit data — only for the person's Delete
    /// (`ProfileManager.deleteBecauseThePersonAsked`). For a profile whose store this process did not
    /// create (just created, or never launched since unlock) WebKit has no store to
    /// remove — and right after unlock no WebKit object exists, so `remove(forIdentifier:)` would
    /// crash; deleting the leftover directories is enough.
    func deleteData(profileID: UUID) async {
        if Self.registeredStoreIDs.contains(profileID) {
            do {
                try await Self.removeStore(for: profileID)
            } catch {
                log.notice("remove(forIdentifier:) for \(profileID.uuidString, privacy: .public): \(error.logKind, privacy: .public) \(String(describing: error), privacy: .private)")
            }
        }
        for directory in Self.discoverDirectories(for: profileID) {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

/// `WKWebViewConfiguration.processPool` is deprecated (separate pools no longer have an effect),
/// not removed, and creating the pool is the store-free way to initialize WebKit. Calling the
/// deprecated getter from a deprecated witness through a protocol keeps the build warning-free.
@MainActor
private protocol WebKitInitializing {
    func initializeWebKit()
}

@MainActor
private struct ProcessPoolInitializer: WebKitInitializing {
    @available(macOS, deprecated: 12.0)
    func initializeWebKit() {
        _ = WKWebViewConfiguration().processPool
    }
}
