#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

public enum SyncConflictResolution: Sendable {
    case keepLocal
    /// Take the remote version. The local file is preserved next to the original as `<name>.conflict`.
    case keepRemote
}

public struct SyncReport: Equatable, Sendable {
    /// Counts of profile files observed during this run. One file per profile and kind.
    /// Recheck local file identities at the end without reading their contents again.
    public struct CopyCounts: Codable, Equatable, Sendable {
        public internal(set) var local = 0
        public internal(set) var confirmed = 0
    }
    public internal(set) var copies: [String: CopyCounts] = [:]
    /// A partial enumeration cannot supply totals, even when the observed list is empty.
    var countedAllProfiles = true

    public var pushed: [String] = []
    public var pulled: [String] = []
    /// Objects changed during comparison here or remotely, or refused for size or quota.
    public var deferred: [String] = []
    /// Objects changed on both sides where one version won and the other was kept as
    /// `<file>.conflict` (or dropped, by `resolveConflict: .keepLocal`): config, passwords.
    public var resolvedConflicts: [String] = []
    /// Objects changed on both sides and merged record by record (bookmarks, history, cookies).
    public var merged: [String] = []
    /// Profiles removed from the index by a remote deletion. Their local files are retained.
    public var deletedProfileIDs: [UUID] = []
    /// The sync location's vault header against this device's (`SyncEngine.publishVaultHeader`).
    public var passwordHeader: PasswordHeader = .same
    /// Profile files whose copy on this device does not open (damaged, cut short, another key's):
    /// never pushed, never written over (docs/DESTRUCTIVE_PATHS.md).
    public var unreadable: [UnreadableCopy] = []
    /// Profiles whose settings changed here only, but older than the server's (R2): put back from a
    /// backup. The server's stayed the profile's settings; this Mac's are kept as a version of them
    /// (`KeptSettings.Origin.restored`), never pushed over the newer ones.
    public var restoredSettings: [UUID] = []
    /// Profiles that hold more kept versions of their settings than `KeptSettings.reviewAbove`
    /// after this sync: the person is asked to go through them; none is removed for them.
    public var settingsVersionsToReview: [UUID] = []
    /// Objects the server refused for the plan's sync space (`507 quota_exceeded`) or for their size
    /// (`413 too_large`): deferred, as after a lost compare-and-swap (they are in `deferred` too), and
    /// the run went on with the rest (the Lumen server's CONTRACT §16.1).
    public var deferredOverQuota: [String] = []
    public var deferredTooLarge: [String] = []

    /// The profiles whose files the server refused for their size (`deferredTooLarge`), each with the
    /// names of those files as in its folder (`config.bin`: its settings, which hold the camera's
    /// image and video), in the order refused — what the app names to the person. What is no
    /// profile's file (the index, the tags' colours) is not here.
    public var tooLargeByProfile: [(profileID: UUID, files: [String])] {
        var order: [UUID] = []
        var files: [UUID: [String]] = [:]
        for name in deferredTooLarge {
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "profile", let id = UUID(uuidString: String(parts[1])),
                  let file = ProfileSyncFile(rawValue: String(parts[2])) else { continue }
            if files[id] == nil { order.append(id) }
            files[id, default: []].append(file.rawValue + ".bin")
        }
        return order.map { (profileID: $0, files: files[$0] ?? []) }
    }
    /// This run forgot what the device last synced before comparing anything: the sync location's
    /// data is not what those records describe — they are another place's (another folder or server,
    /// the account after a folder, a folder after the account), the server's generation is another
    /// one (put back from a copy, its data deleted), or an object they name is gone from it or older
    /// there (CONTRACT §16.2). Every object was compared anew; nothing here was lost or taken over by
    /// an older copy.
    public var startedOver = false

    public struct UnreadableCopy: Equatable, Sendable {
        public var profileID: UUID
        /// The file's name in the profile's folder (`config.bin`).
        public var file: String
        /// The server's copy was taken in its place, and this device's kept beside it under this
        /// name (`config.bin.unreadable`). Nil: the server has no copy that opens; nothing was
        /// written on either side, and the file is as it was.
        public var keptAs: String?

        public init(profileID: UUID, file: String, keptAs: String?) {
            self.profileID = profileID
            self.file = file
            self.keptAs = keptAs
        }
    }

    /// Whose master password a new device sets up with: the header the sync location keeps.
    public enum PasswordHeader: String, Codable, Equatable, Sendable {
        /// This device's.
        case same
        /// This device's, put there by this sync: newer than the one there (a change of the master
        /// password made here, or the vault's generation raised here).
        case published
        /// Another device's, newer: the master password was changed there later. This device keeps
        /// its own `vault.json`, which still opens with its own password.
        case newerElsewhere
        /// Another device's of the same count of changes: changed there and here apart, or before
        /// changes were counted. The first one there stays; this device keeps its own.
        case differentElsewhere
    }
}

/// Client side of the optional encrypted sync.
///
/// Synced objects:
/// * `vault-header`            plaintext `VaultHeader` (salt, KDF params, wrapped VMK) — lets a
///                             new device unlock with the master password.
/// * `index`                   the profile index; merged automatically (see `ProfileIndex.merge`).
/// * `profile/<id>/config`     the profile's encrypted `config.bin`, as-is.
/// * `profile/<id>/passwords`  the profile's encrypted `passwords.bin`, as-is.
/// * `profile/<id>/bookmarks`  `bookmarks.bin`; concurrent edits are merged per bookmark.
/// * `profile/<id>/history`    `history.bin`; concurrent edits are merged per URL.
/// * `profile/<id>/cookies`    `cookies.bin`, the persistent cookies; merged per cookie, the newer
///                             change winning (`CookieJarDocument`).
///
/// A config changed on two devices: the newer settings win (`settingsModifiedAt`), and the other
/// device's file is kept as `config.bin.conflict`; when only what the browser keeps for itself
/// differs (the proxy location), the remote file, no copy; without a time on either side, or
/// equal ones, `resolveConflict`.
///
/// A profile file this device cannot open is never pushed and never written over: the server's
/// copy, when one opens, is taken in its place and this device's kept beside it as
/// `<file>.unreadable` (`SyncReport.unreadable`). Settings lost here are taken back from the
/// server: the profile does not start without them.
///
/// Profile files are already encrypted with per-profile keys; the envelope adds a second
/// layer that hides object names and binds blobs to their name and revision.
///
/// NOT synced: WebKit data store archives (localStorage/IndexedDB/cache; cookies sync through
/// `cookies.bin` instead). They are large and only consistent while the profile is stopped.
///
/// The sync location's data is not always the one this device synced with: a server put back from a
/// copy, its data deleted, another folder or server chosen. The records are of one place — a folder,
/// or a server's address and the vault (`SyncEngine.place(of:)`) — and kept with it. When the place
/// is another than the records' (the account after a folder, back to a folder used before, another
/// server), when the server names a generation of its data (`ServerGenerationTransport`, the Lumen
/// server's CONTRACT §16.2) and it is not the one kept with the records, or an object the records
/// name is missing there or older, the records are forgotten at the run's start
/// (`SyncReport.startedOver`): every object is then compared anew —
/// merged where both sides have it, pushed where only this device has it, never an older copy taken
/// for a newer one. A conflict without a record (no times to tell, or equal) keeps this device's
/// version and keeps the other beside it. `409 generation_changed` on a write stops the run: nothing
/// more is written, and the next run starts over.
///
/// Run sync only while no profile is running: an incoming config replaces the file on disk,
/// not a live session.
public final class SyncEngine: @unchecked Sendable {
    public static let vaultHeaderObjectID = "vault-header"

    private struct ItemState: Codable, Equatable {
        var revision: Int
        var sha256: String
    }

    /// A server generation kept with the records: whose (`ServerGenerationTransport.generationScope`)
    /// and which.
    struct KeptGeneration: Codable, Equatable {
        var scope: String
        var value: String
    }

    /// `sync-state.bin`: what was last synced, object by object, the place those records are of
    /// (`place(of:)`), and the server generation they are of. Format 1 — the map of records alone, as
    /// every version before wrote it — while neither is known; format 2 with a generation (its server
    /// and vault are the place, as the version that brought generations reads it); format 3 with a
    /// place and no generation (a folder, a server that keeps none): a version from before places
    /// refuses it rather than take another place's older copies for newer.
    private struct SyncState {
        var items: [String: ItemState] = [:]
        var server: KeptGeneration?
        var place: String?
    }

    /// Formats 2 and 3 of `sync-state.bin`.
    private struct StateDocument: Codable {
        var format: Int
        var items: [String: ItemState]
        var serverGeneration: KeptGeneration?
        var place: String?
    }

    static let stateFormat = 3
    /// The format of a state with a server generation kept: the one the version before places reads.
    static let generationStateFormat = 2

    private let repository: ProfileRepository
    private let transport: SyncTransport
    private let codec: SyncCodec
    private let resolveConflict: @Sendable (String) -> SyncConflictResolution

    public init(repository: ProfileRepository, transport: SyncTransport,
                resolveConflict: @escaping @Sendable (String) -> SyncConflictResolution = { _ in .keepRemote }) throws {
        self.repository = repository
        self.transport = transport
        self.codec = try SyncCodec(vault: repository.vault)
        self.resolveConflict = resolveConflict
    }

    /// New-device setup: download the vault header, verify the master password against it,
    /// and write it locally. Follow with `ProfileRepository(vault:)` + `SyncEngine.sync()`.
    /// The app does not set a Mac up this way: `VaultRestore` builds the vault aside, writing nothing
    /// to the sync location, and moves it into place only once all of it is there.
    public static func bootstrap(transport: SyncTransport, root: URL, password: String) async throws -> UnlockedVault {
        guard !MasterVault.exists(in: root) else { throw CoreError.vaultAlreadyExists }
        guard let blob = try await transport.fetch(objectID: vaultHeaderObjectID) else { throw CoreError.vaultNotFound }
        let header = try VaultHeader.decodeChecked(blob)
        let vault = try MasterVault.unlock(header: header, root: root, password: password)
        try MasterVault.createHeader(header, in: root)
        return vault
    }

    /// Puts this device's vault header on the sync location when it is the newer one there — after
    /// a change of the master password here (`VaultHeader.passwordRevision`), or the vault's
    /// generation raised here (R3), or when there is none — so that a new device sets up with this
    /// device's password, and not with the one before. Never one over a newer: a header changed
    /// later on another device (a higher count), or apart from this one (the same count, another
    /// key), stays, and the result says so. A newer version's header stops here (docs/UPDATES.md
    /// §4). `listed`: the sync location's objects, when the caller has them.
    @discardableResult
    public func publishVaultHeader(listed: [RemoteObjectInfo]? = nil) async throws -> SyncReport.PasswordHeader {
        let objects: [RemoteObjectInfo]
        if let listed { objects = listed } else { objects = try await transport.listObjects() }
        let local = repository.vault.header
        guard let remote = objects.first(where: { $0.objectID == Self.vaultHeaderObjectID }),
              let blob = try await transport.fetch(objectID: Self.vaultHeaderObjectID) else {
            try await transport.store(objectID: Self.vaultHeaderObjectID, revision: 1,
                                      data: JSONCoding.encoder.encode(local), expectedRevision: nil)
            return .published
        }
        let existing = try VaultHeader.decodeChecked(blob)
        guard existing.vaultID == local.vaultID else { throw CoreError.corruptData("sync location holds a different vault") }
        switch Self.compare(local: local, remote: existing) {
        case .same: return .same
        case .remoteNewer: return .newerElsewhere
        case .apart: return .differentElsewhere
        case .localNewer:
            // Compare-and-swap: a header another device put there meanwhile is not written over.
            try await transport.store(objectID: Self.vaultHeaderObjectID, revision: remote.revision + 1,
                                      data: JSONCoding.encoder.encode(local), expectedRevision: remote.revision)
            return .published
        }
    }

    /// How many times the master password was changed by the header the sync location holds (nil:
    /// none there). A change made knowing it (`UnlockedVault.changePassword(atLeast:)`) is the
    /// newest there, and goes there.
    public func passwordRevisionThere() async throws -> Int? {
        guard let blob = try await transport.fetch(objectID: Self.vaultHeaderObjectID) else { return nil }
        let header = try VaultHeader.decodeChecked(blob)
        guard header.vaultID == repository.vault.vaultID else { throw CoreError.corruptData("sync location holds a different vault") }
        return header.passwordRevision ?? 0
    }

    enum HeaderOrder: Equatable { case same, localNewer, remoteNewer, apart }

    /// Which of two headers of one vault is the newer. More changes of the master password is newer.
    /// With as many: the same key (the same password, as it was wrapped then) is the same header,
    /// but for the vault's generation, where the higher is newer (R3); another key is a change made
    /// apart — or, at 0, one made before changes were counted — and neither is taken for newer.
    static func compare(local: VaultHeader, remote: VaultHeader) -> HeaderOrder {
        let mine = local.passwordRevision ?? 0, theirs = remote.passwordRevision ?? 0
        if mine != theirs { return mine > theirs ? .localNewer : .remoteNewer }
        guard local.wrappedMasterKey == remote.wrappedMasterKey, local.kdf == remote.kdf else { return .apart }
        if local.format != remote.format { return local.format > remote.format ? .localNewer : .remoteNewer }
        return .same
    }

    public func sync() async throws -> SyncReport {
        try repository.recoverInterruptedRestores()
        var report = SyncReport()
        var state = try loadState()
        let generational = transport as? ServerGenerationTransport
        defer {
            // The generation the records are now of: the list's, or the one a write of this run made
            // (§16.2, 6). A refused write leaves the transport's as it was.
            if let generational, let now = generational.serverGeneration, state.server?.scope == generational.generationScope {
                state.server?.value = now
            }
            try? saveState(state)
        }

        let remoteObjects = try await transport.listObjects()
        let remote = Dictionary(remoteObjects.map { ($0.objectID, $0.revision) }, uniquingKeysWith: max)
        // The records describe another server's data, or data this one no longer has: forgotten before
        // anything is compared or written (§16.2, 3–4). This device's files are not touched.
        report.startedOver = startOver(&state, listed: remote, place: Self.place(of: transport),
                                       scope: generational?.generationScope, generation: generational?.serverGeneration)
        // The vault's header there: this device's when it is the newer — a change of the master
        // password made here, so that new devices set up with the new password and not the old,
        // or the vault's generation raised here, so that a version from before refuses the sync
        // location as it refuses the vault (R3). Never an older one over a newer. A newer version's
        // vault there stops the sync here.
        report.passwordHeader = try await publishVaultHeader(listed: remoteObjects)

        let profilesBefore = Set(repository.list().map(\.id))
        let comparedIndex: ProfileIndex
        do {
            comparedIndex = try await syncIndex(remote: remote, state: &state.items, report: &report)
        } catch is SecureFile.Changed {
            report.deferred.append("index")
            report.countedAllProfiles = false
            return report
        }
        let labels = try TagColors.file(for: repository.vault)
        guard let labelURL = labels.url else { throw CoreError.invalidConfiguration("Missing labels location") }
        let labelCopy = try SecureFile.Observation(labelURL)
        do {
            try await syncLabels(file: labels, copy: labelCopy, remote: remote, state: &state.items, report: &report)
        } catch is SecureFile.Changed {
            report.deferred.append("labels")
        }

        // A later request can still be outstanding when an earlier file is edited.
        // Retain only local file identities until the final status is assembled.
        var observed: [(name: String, file: ProfileSyncFile, copy: SecureFile.Observation, confirmed: Bool)] = []
        let index = repository.currentIndex()
        for entry in index.entries {
            let id = entry.summary.id
            for file in ProfileSyncFile.allCases {
                let merge: ((Data, Data) throws -> Data)? = file.isMergeable
                    ? { [repository] local, remote in try repository.mergeSyncedFile(file, profileID: id, local: local, remote: remote) }
                    : nil
                let newer: ((Data, Data) throws -> ProfileRepository.NewerVersion?)? = file.prefersNewer
                    ? { [repository] local, remote in try repository.newerVersion(file, profileID: id, local: local, remote: remote) }
                    : nil
                let check: (Data) throws -> Void = { [repository] data in
                    try repository.checkSyncedFileFormat(file, profileID: id, data: data)
                }
                let opens: (Data) -> Bool = { [repository] data in
                    repository.opensSyncedFile(file, profileID: id, data: data)
                }
                // The version a conflict does not keep as the file: one file of its own beside it,
                // never one written over (R4).
                let keep: (Data, KeptSettings.Origin) throws -> Void = { [repository] data, origin in
                    if file == .config {
                        try repository.keepSettingsVersion(data, origin: origin, for: id)
                    } else {
                        try SecureFile.writeBeside(data, of: repository.url(of: file, for: id), suffix: "conflict")
                    }
                }
                let name = "profile/\(id.uuidString)/\(file.rawValue)"
                let copy = try SecureFile.Observation(repository.url(of: file, for: id))
                var confirmed = false
                do {
                    try await syncFile(name: name, copy: copy, confirmed: &confirmed, profileID: id, file: file,
                                       merge: merge, newer: newer, check: check, opens: opens, keep: keep,
                                       remote: remote, state: &state.items, report: &report)
                } catch is SecureFile.Changed, is RemoteChanged {
                    report.deferred.append(name)
                }
                observed.append((name, file, copy, confirmed))
            }
            if repository.keptSettings(for: id).count > KeptSettings.reviewAbove { report.settingsVersionsToReview.append(id) }
        }

        var deferred = Set(report.deferred)
        func changed(_ name: String) {
            if deferred.insert(name).inserted { report.deferred.append(name) }
        }
        let finalIndex = repository.currentIndex()
        if finalIndex != comparedIndex { changed("index") }
        if try !labelCopy.status().unchanged { changed("labels") }
        for entry in observed {
            let status = try entry.copy.status()
            if !status.unchanged { changed(entry.name) }
            if status.exists {
                report.copies[entry.file.rawValue, default: .init()].local += 1
                if entry.confirmed && status.unchanged {
                    report.copies[entry.file.rawValue, default: .init()].confirmed += 1
                }
            }
        }

        let profilesAfter = Set(finalIndex.entries.map(\.summary.id))
        report.countedAllProfiles = profilesAfter == Set(index.entries.map(\.summary.id))
        report.deletedProfileIDs = profilesBefore.subtracting(profilesAfter).sorted { $0.uuidString < $1.uuidString }
        repository.removeOrphanedDirectories()
        return report
    }

    // MARK: Starting over

    /// Forgets the records when they are not of the sync location's data as it is now; true when it
    /// forgot any. `place`: the transport's (`place(of:)`); `scope` and `generation`: the transport's,
    /// when it speaks of generations.
    /// - The records are of another place — the account after a folder, a folder after the account,
    ///   another folder or server — or of none said (a version from before places kept them): the
    ///   records go, and this place is kept with them from now on. Another place's revisions say
    ///   nothing of this one's: a folder used before the account holds older copies at higher
    ///   revisions than the account's, and with the account's records they were taken for newer.
    /// - The server named a generation, and it is not the one kept for this server and vault (none
    ///   kept counts as another): the records go, and this one is kept with them from now on.
    /// - It named none: a server that keeps no generations, as before. One kept for another address
    ///   (or a folder now) is dropped.
    /// - Whatever the place and generation: an object the records name that is not listed, or listed
    ///   at a lower revision, means the location went back or lost it (a disk snapshot put back, a
    ///   file removed): the records go. Objects are never deleted one by one there, and revisions only
    ///   grow.
    private func startOver(_ state: inout SyncState, listed: [String: Int], place: String?, scope: String?, generation: String?) -> Bool {
        var forget = false
        if state.place != place {
            forget = true
            state.place = place
        }
        if let scope, let generation {
            let current = KeptGeneration(scope: scope, value: generation)
            if state.server != current {
                forget = true
                state.server = current
            }
        } else if let kept = state.server, kept.scope != scope {
            state.server = nil
        }
        if !forget {
            forget = state.items.contains { name, item in
                guard let revision = listed[codec.objectID(for: name)] else { return true }
                return revision < item.revision
            }
        }
        guard forget, !state.items.isEmpty else { return false }
        state.items = [:]
        return true
    }

    /// The place a transport syncs with, as the records keep it: a server's address and the vault
    /// (`ServerGenerationTransport.generationScope`: the account's, or a server of one's own), or a
    /// folder (its path). Nil for a transport that says neither.
    static func place(of transport: SyncTransport) -> String? {
        // A restore reads the place through a transport that writes nothing (`VaultRestore`): the
        // records it leaves are of the place it read, so that the first sync after it goes on from them.
        if let readOnly = transport as? ReadOnlySyncTransport { return place(of: readOnly.inner) }
        if let server = transport as? ServerGenerationTransport { return serverPlace(server.generationScope) }
        if let folder = transport as? LocalDirectorySyncTransport { return "folder|" + folder.place }
        return nil
    }

    /// The place of a server generation's scope: the records of a state with a generation kept are of
    /// that server and vault.
    static func serverPlace(_ scope: String) -> String { "server|" + scope }

    // MARK: Index

    private func syncIndex(remote: [String: Int], state: inout [String: ItemState], report: inout SyncReport) async throws -> ProfileIndex {
        let name = "index"
        let objectID = codec.objectID(for: name)
        let local = repository.currentIndex()
        let known = state[name]
        // An index this device could not read (missing, unreadable) is not an empty one: the
        // server's copy is fetched and taken in whatever its revision, and nothing of this device's
        // is pushed — it once was, the empty index over the server's, whose profiles' keys were
        // then on no copy anywhere.
        let localWasRead = repository.indexState == .read

        if let remoteRevision = remote[objectID], remoteRevision != known?.revision || !localWasRead {
            guard let blob = try await transport.fetch(objectID: objectID) else {
                report.deferred.append(name)
                return local
            }
            let decoded = try codec.decode(blob)
            guard decoded.payload.logicalName == name else { throw CoreError.corruptData("unexpected index object") }
            let remoteRevision = decoded.revision
            // A newer version's index stops the sync: nothing is merged, nothing written either side.
            try DocumentFormat.check(decoded.payload.data, supported: ProfileRepository.indexFormat, what: "index.bin")
            let remoteIndex = try JSONCoding.decoder.decode(ProfileIndex.self, from: decoded.payload.data)
            // Include profiles created or renamed while the reply was outstanding.
            let current = repository.currentIndex()
            let merged = ProfileIndex.merge(current, remoteIndex)
            let mergedBytes = try JSONCoding.encoder.encode(merged)
            if merged != current {
                try repository.replaceIndex(merged, replacing: current)
                report.pulled.append(name)
            }
            if mergedBytes != decoded.payload.data {
                try await push(name: name, data: mergedBytes, revision: remoteRevision + 1,
                               expected: remoteRevision, state: &state, report: &report)
            } else {
                state[name] = ItemState(revision: remoteRevision, sha256: Self.hash(mergedBytes))
            }
            return merged
        }
        let localBytes = try JSONCoding.encoder.encode(local)
        if localWasRead, Self.hash(localBytes) != known?.sha256 {
            let remoteRevision = remote[objectID]
            try await push(name: name, data: localBytes, revision: (remoteRevision ?? 0) + 1,
                           expected: remoteRevision, state: &state, report: &report)
        }
        return local
    }

    // MARK: Tag colours

    /// The tags' colours (`labels.bin`, `TagColors`): whenever either side changed, the two are
    /// merged tag by tag, written here when the merge differs from this device's copy and pushed
    /// when it differs from the server's. A copy here that does not open counts as none: the
    /// server's is taken in and this one kept beside it as `labels.bin.unreadable` — never pushed,
    /// never written over. A newer version's copy, here or there, stops the sync with nothing
    /// written on either side. With nothing there and no colour here, nothing is pushed.
    private func syncLabels(file: EncryptedDocumentFile<TagColors>, copy: SecureFile.Observation,
                            remote: [String: Int], state: inout [String: ItemState], report: inout SyncReport) async throws {
        let name = "labels"
        let objectID = codec.objectID(for: name)
        var localOpens = true
        let local: TagColors
        do {
            local = try file.load() ?? TagColors()
        } catch let error as CoreError {
            if case .newerFormat = error { throw error }
            local = TagColors()
            localOpens = false
        } catch {
            local = TagColors()
            localOpens = false
        }
        let localBytes = try JSONCoding.encoder.encode(local)
        let known = state[name]
        let remoteRevision = remote[objectID]
        let localChanged = localOpens && Self.hash(localBytes) != known?.sha256
        let remoteChanged = remoteRevision != nil && remoteRevision != known?.revision

        if remoteRevision != nil, remoteChanged || localChanged || !localOpens {
            guard let blob = try await transport.fetch(objectID: objectID) else {
                report.deferred.append(name)
                return
            }
            try copy.requireUnchanged()
            let decoded = try codec.decode(blob)
            let remoteRevision = decoded.revision
            guard decoded.payload.logicalName == name else { throw CoreError.corruptData("unexpected object \(decoded.payload.logicalName)") }
            try DocumentFormat.check(decoded.payload.data, supported: TagColors.supportedFormat, what: "labels.bin")
            let theirs = try JSONCoding.decoder.decode(TagColors.self, from: decoded.payload.data)
            let merged = TagColors.merge(local, theirs)
            let mergedBytes = try JSONCoding.encoder.encode(merged)
            if mergedBytes != localBytes || !localOpens {
                try copy.write(file.encode(merged), keepingUnreadable: !localOpens)
                report.pulled.append(name)
            }
            if mergedBytes != decoded.payload.data {
                try await push(name: name, data: mergedBytes, revision: remoteRevision + 1,
                               expected: remoteRevision, state: &state, report: &report)
            } else {
                state[name] = ItemState(revision: remoteRevision, sha256: Self.hash(mergedBytes))
            }
        } else if remoteRevision == nil, localChanged, !local.choices.isEmpty {
            try await push(name: name, data: localBytes, revision: 1, expected: nil, state: &state, report: &report)
        }
    }

    // MARK: Opaque encrypted files

    private struct RemoteChanged: Error {}
    private typealias RemoteCopy = (payload: SyncPayload, revision: Int, objectID: String)

    /// The choice between a restore and a conflict depends on the listed revision.
    /// If a peer advanced it meanwhile, compare again on the next pass.
    private func fetch(_ name: String, revision: Int?, observing copy: SecureFile.Observation) async throws -> RemoteCopy {
        guard let revision, let blob = try await transport.fetch(objectID: codec.objectID(for: name)) else {
            throw RemoteChanged()
        }
        try copy.requireUnchanged()
        let decoded = try codec.decode(blob)
        guard decoded.payload.logicalName == name else { throw CoreError.corruptData("unexpected sync object") }
        guard decoded.revision == revision else { throw RemoteChanged() }
        return decoded
    }

    /// `merge` (bookmarks, history, cookies) combines both versions record by record — whenever
    /// this device's copy changed and the server holds one, whether or not the server's changed
    /// too; `newer` (config) tells which version is newer, the other is kept as `<file>.conflict`;
    /// the rest (passwords, or a config without times) goes through `resolveConflict`.
    ///
    /// `check` refuses a copy a newer version of the app wrote (docs/UPDATES.md §4). It runs on every
    /// remote copy before it is used — pulled, merged, compared, or written over — and on this
    /// device's copy before the two are merged or compared, so such a copy stops the sync with
    /// nothing written on either side.
    ///
    /// `opens` tells whether a copy opens with the profile's key. This device's copy, whenever it is
    /// to be pushed, merged, compared or written over (it or the server's changed), is looked at
    /// first, and one that does not open goes to `takeServerCopy`: never pushed — it once was, over
    /// the server's good copy, the one a person could take back with Sync Now — and never written
    /// over. A copy unchanged on both sides is not opened: nothing is done with it. `neededToStart`
    /// (the settings): this device's copy lost, the server's is taken back.
    private func syncFile(name: String, copy: SecureFile.Observation, confirmed: inout Bool,
                          profileID: UUID, file: ProfileSyncFile,
                          merge: ((Data, Data) throws -> Data)?,
                          newer: ((Data, Data) throws -> ProfileRepository.NewerVersion?)?,
                          check: (Data) throws -> Void, opens: (Data) -> Bool,
                          keep: (Data, KeptSettings.Origin) throws -> Void,
                          remote: [String: Int], state: inout [String: ItemState], report: inout SyncReport) async throws {
        let objectID = codec.objectID(for: name)
        let localData = FileManager.default.fileExists(atPath: copy.url.path) ? try SecureFile.read(copy.url) : nil
        try copy.requireUnchanged()
        let known = state[name]
        let remoteRevision = remote[objectID]
        let localChanged = localData.map { Self.hash($0) != known?.sha256 } ?? false
        let remoteChanged = remoteRevision != nil && remoteRevision != known?.revision

        // The settings lost here (a backup put back without them, a stop between moving an
        // unreadable copy aside and writing the server's): the profile does not start without
        // them, so the server's copy is taken whether or not it changed since this device had it.
        if localData == nil, file.isNeededToStart, remoteRevision != nil {
            let decoded = try await fetch(name, revision: remoteRevision, observing: copy)
            confirmed = try install(decoded, copy: copy, check: check, state: &state, report: &report)
            return
        }
        if localChanged || remoteChanged, let localData, !opens(localData) {
            confirmed = try await takeServerCopy(name: name, copy: copy, profileID: profileID, remoteRevision: remoteRevision,
                                     check: check, opens: opens, state: &state, report: &report)
            return
        }

        switch (localChanged, remoteChanged) {
        case (false, false):
            confirmed = localData != nil && remoteRevision != nil
            return
        case (true, false) where merge == nil || remoteRevision == nil:
            // The settings changed here only, but older than the server's (R2): not an edit, a
            // version put back from a backup. The server's stay the profile's settings, and this
            // Mac's are kept as a version of them — never pushed over the newer ones. The clocks
            // decide only which is the profile's settings; neither is dropped. The same settings
            // with only what the browser keeps for itself changed (the proxy location found at a
            // launch) are no version: pushed as before.
            if let newer, let localData, let remoteRevision {
                let decoded = try await fetch(name, revision: remoteRevision, observing: copy)
                if !decoded.payload.deleted {
                    try check(localData)
                    try check(decoded.payload.data)
                    if let verdict = try newer(localData, decoded.payload.data), verdict.remoteWins, verdict.keepsConflictCopy {
                        try keep(localData, .restored)
                        try copy.write(decoded.payload.data)
                        state[name] = ItemState(revision: decoded.revision, sha256: Self.hash(decoded.payload.data))
                        confirmed = true
                        report.pulled.append(name)
                        report.restoredSettings.append(profileID)
                        return
                    }
                }
            }
            confirmed = try await push(name: name, data: localData!, revision: (remoteRevision ?? 0) + 1,
                           expected: remoteRevision, state: &state, report: &report)
        case (false, true):
            let decoded = try await fetch(name, revision: remoteRevision, observing: copy)
            confirmed = try install(decoded, copy: copy, check: check, state: &state, report: &report)
        case (true, _):
            // Both copies changed — or only this device's copy of a mergeable file did, while the
            // server holds one: merged with it as well, never pushed over it. A copy made anew from
            // nothing (the file lost, one bookmark added since) holds only what was added since;
            // pushed as it was, it took everything else off every other device. The merge goes
            // record by record, with each deletion's tombstone, so what was deleted here still is.
            guard let localData else { return }
            try check(localData)
            let decoded = try await fetch(name, revision: remoteRevision, observing: copy)
            if !decoded.payload.deleted { try check(decoded.payload.data) }
            if let merge {
                let merged = try merge(localData, decoded.payload.data)
                try copy.write(merged)
                report.merged.append(name)
                confirmed = try await push(name: name, data: merged, revision: decoded.revision + 1,
                               expected: decoded.revision, state: &state, report: &report)
                return
            }
            if let newer {
                if let verdict = try newer(localData, decoded.payload.data) {
                    if verdict.keepsConflictCopy { report.resolvedConflicts.append(name) }
                    if verdict.remoteWins {
                        if verdict.keepsConflictCopy { try keep(localData, .thisMac) }
                        try copy.write(decoded.payload.data)
                        state[name] = ItemState(revision: decoded.revision, sha256: Self.hash(decoded.payload.data))
                        confirmed = !decoded.payload.deleted
                        report.pulled.append(name)
                    } else {
                        if verdict.keepsConflictCopy { try keep(decoded.payload.data, .otherDevice) }
                        confirmed = try await push(name: name, data: localData, revision: decoded.revision + 1,
                                       expected: decoded.revision, state: &state, report: &report)
                    }
                    return
                }
            }
            // Whichever side is kept, the remote copy is looked at first: a newer version's copy
            // is not written over, nor pulled. The side not kept is kept beside, as a version.
            let remoteData = decoded.payload.deleted ? nil : decoded.payload.data
            report.resolvedConflicts.append(name)
            // Without a record of what was last synced (the records forgotten: §16.2, 5; or lost),
            // this device's state is the one to go on with: its version stays, the other is kept
            // beside it — a file of its own, never over one kept before.
            let resolution = known == nil ? SyncConflictResolution.keepLocal : resolveConflict(name)
            switch resolution {
            case .keepLocal:
                if let remoteData { try keep(remoteData, .otherDevice) }
                confirmed = try await push(name: name, data: localData, revision: decoded.revision + 1,
                               expected: decoded.revision, state: &state, report: &report)
            case .keepRemote:
                try keep(localData, .thisMac)
                confirmed = try install(decoded, copy: copy, check: check, state: &state, report: &report)
            }
        }
    }

    /// This device's copy of a profile file does not open. The server's copy, when there is one
    /// that opens, is taken in its place, and this device's kept beside it as `<file>.unreadable`
    /// (`-2`, `-3`, … when one is there already): nothing unreadable is ever deleted or written
    /// over. Without one, nothing is written on either side. Either way the report says so. A
    /// newer version's copy on the server stops the sync, as everywhere (`check`).
    private func takeServerCopy(name: String, copy: SecureFile.Observation, profileID: UUID, remoteRevision: Int?,
                                check: (Data) throws -> Void, opens: (Data) -> Bool,
                                state: inout [String: ItemState], report: inout SyncReport) async throws -> Bool {
        let decoded: RemoteCopy?
        if let remoteRevision {
            decoded = try await fetch(name, revision: remoteRevision, observing: copy)
        } else {
            decoded = nil
        }
        guard let decoded, !decoded.payload.deleted, opens(decoded.payload.data) else {
            report.unreadable.append(.init(profileID: profileID, file: copy.url.lastPathComponent, keptAs: nil))
            return false
        }
        try check(decoded.payload.data)
        let aside = try copy.write(decoded.payload.data, keepingUnreadable: true)
        state[name] = ItemState(revision: decoded.revision, sha256: Self.hash(decoded.payload.data))
        report.pulled.append(name)
        report.unreadable.append(.init(profileID: profileID, file: copy.url.lastPathComponent, keptAs: aside?.lastPathComponent))
        return true
    }

    private func install(_ decoded: RemoteCopy, copy: SecureFile.Observation, check: (Data) throws -> Void,
                         state: inout [String: ItemState], report: inout SyncReport) throws -> Bool {
        let name = decoded.payload.logicalName
        if !decoded.payload.deleted {
            try check(decoded.payload.data)
            try copy.write(decoded.payload.data)
        }
        state[name] = ItemState(revision: decoded.revision, sha256: Self.hash(decoded.payload.data))
        report.pulled.append(name)
        return !decoded.payload.deleted
    }

    @discardableResult
    private func push(name: String, data: Data, revision: Int, expected: Int?,
                      state: inout [String: ItemState], report: inout SyncReport) async throws -> Bool {
        let blob = try codec.encode(SyncPayload(logicalName: name, deleted: false, data: data), revision: revision)
        do {
            try await transport.store(objectID: codec.objectID(for: name), revision: revision, data: blob, expectedRevision: expected)
            state[name] = ItemState(revision: revision, sha256: Self.hash(data))
            report.pushed.append(name)
            return true
        } catch CoreError.syncConflict {
            report.deferred.append(name)
        } catch {
            // Too large, or no room left in the plan's sync space: about this object only. It waits
            // for the next sync, and the rest goes on — never the whole run stopped for it (§16.1).
            guard let status = Self.refusalOfOneObject(error) else { throw error }
            report.deferred.append(name)
            if status == 507 { report.deferredOverQuota.append(name) } else { report.deferredTooLarge.append(name) }
        }
        return false
    }

    /// 413 or 507 when `error` is the server's refusal of one object for its size or for the space
    /// left; nil for anything else.
    static func refusalOfOneObject(_ error: Error) -> Int? {
        if let refusal = error as? SyncServerRefusal, refusal.isAboutOneObject { return refusal.status }
        if case CoreError.syncServer(let status, _) = error, status == 413 || status == 507 { return status }
        return nil
    }

    // MARK: The profiles that are in the sync vault

    /// The profiles of this device that are in the sync vault: listed in the index here, and their
    /// settings exchanged with the sync location at least once (this device's sync state knows the
    /// object). A profile made since the last sync is not there yet, and one deleted is in no index.
    /// Empty before the first sync, and when the state cannot be read (nothing is claimed then).
    /// What `profileTokens` of a renewal are made of (`SyncProfileToken`).
    public static func syncedProfileIDs(in repository: ProfileRepository) -> [UUID] {
        let url = repository.root.appendingPathComponent("sync-state.bin")
        guard FileManager.default.fileExists(atPath: url.path),
              let key = try? repository.vault.syncEnvelopeKey,
              let plaintext = try? AEAD.open(SecureFile.read(url), key: key,
                                             aad: "sync-state:v1:\(repository.vault.vaultID.uuidString)"),
              let state = try? decodeState(plaintext) else { return [] }
        return repository.currentIndex().entries.map(\.summary.id)
            .filter { state.items["profile/\($0.uuidString)/\(ProfileSyncFile.config.rawValue)"] != nil }
    }

    // MARK: State

    var stateURL: URL { repository.root.appendingPathComponent("sync-state.bin") }
    var stateAAD: String { "sync-state:v1:\(repository.vault.vaultID.uuidString)" }

    /// The server generation `sync-state.bin` keeps, and for whom; nil when it keeps none.
    func keptServerGeneration() throws -> KeptGeneration? { try loadState().server }

    /// The place `sync-state.bin` keeps its records for (`place(of:)`); nil when it names none.
    func keptPlace() throws -> String? { try loadState().place }

    private func loadState() throws -> SyncState {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return SyncState() }
        let plaintext = try AEAD.open(SecureFile.read(stateURL), key: repository.vault.syncEnvelopeKey, aad: stateAAD)
        return try Self.decodeState(plaintext)
    }

    /// A map of items is format 1 (no place said: a version from before places kept it); the items
    /// with a server generation format 2, whose server and vault are the place; the items with a place
    /// format 3. A newer version's state stops the sync before anything is fetched (starting over from
    /// nothing would push this device's files over newer ones).
    private static func decodeState(_ plaintext: Data) throws -> SyncState {
        try DocumentFormat.check(plaintext, supported: stateFormat, what: "sync-state.bin")
        if let format = DocumentFormat.declared(in: plaintext), format > 1 {
            let document = try JSONCoding.decoder.decode(StateDocument.self, from: plaintext)
            return SyncState(items: document.items, server: document.serverGeneration,
                             place: document.place ?? document.serverGeneration.map { serverPlace($0.scope) })
        }
        return SyncState(items: try JSONCoding.decoder.decode([String: ItemState].self, from: plaintext))
    }

    /// Format 2 while a server generation is kept for the records' place — what the version that
    /// brought generations reads — format 3 with a place and no generation, and format 1 (what every
    /// version before reads) with neither.
    private func saveState(_ state: SyncState) throws {
        let plaintext: Data
        if let server = state.server, state.place == Self.serverPlace(server.scope) {
            plaintext = try JSONCoding.encoder.encode(StateDocument(format: Self.generationStateFormat, items: state.items,
                                                                    serverGeneration: server, place: nil))
        } else if state.place != nil || state.server != nil {
            plaintext = try JSONCoding.encoder.encode(StateDocument(format: Self.stateFormat, items: state.items,
                                                                    serverGeneration: state.server, place: state.place))
        } else {
            plaintext = try JSONCoding.encoder.encode(state.items)
        }
        try SecureFile.write(AEAD.seal(plaintext, key: repository.vault.syncEnvelopeKey, aad: stateAAD), to: stateURL)
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
