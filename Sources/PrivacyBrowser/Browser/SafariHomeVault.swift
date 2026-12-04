import BrowserCore
import CryptoKit
import Foundation
import os

/// The directory a profile's process gives Safari's frameworks as its home
/// (`CFFIXED_USER_HOME`, see `ProfileProcess`), encrypted between runs like everything else a
/// profile owns.
///
/// WHY SEPARATELY FROM `WebDataStoreVault`. That one seals what WebKit writes, and it does it in
/// the process that was browsing, after WebKit released the data store. This directory is what
/// *Safari's own* frameworks write — its history, its tab snapshots, its per-site settings, the
/// `com.apple.Safari` preferences — and it has to exist, with its contents, before the profile's
/// process starts: `CFFIXED_USER_HOME` is read once at process start, and Safari's chrome reads
/// those files while it builds its window, long before the launch that unseals the WebKit data.
/// So this cycle belongs to the manager process: unseal, start the child, and seal again once the
/// child has exited and nothing holds the files.
@MainActor
final class SafariHomeVault {
    private let repository: ProfileRepository
    private let log = Logger(subsystem: "PrivacyBrowser", category: "SafariHomeVault")

    init(repository: ProfileRepository) {
        self.repository = repository
    }

    /// How many homes this process restored from their archives and sealed into them, and how
    /// long that took in all and at the longest (docs/SCALE.md).
    struct Timing {
        var count = 0
        var seconds = 0.0
        var longest = 0.0

        mutating func add(_ duration: TimeInterval) {
            count += 1
            seconds += duration
            longest = max(longest, duration)
        }
    }
    private(set) static var restores = Timing()
    private(set) static var seals = Timing()

    /// The home directory itself, handed to the child as `CFFIXED_USER_HOME`.
    ///
    /// Plaintext for as long as the profile runs, so it is kept out of what copies a disk behind
    /// the vault's back: its name ends in `.noindex`, which Spotlight does not index, and it is
    /// excluded from Time Machine (and so from its local snapshots) whenever it is made
    /// (`excludeFromCopies`). A home of an earlier build, named `home`, is moved here.
    nonisolated func homeDirectory(for profileID: UUID) -> URL {
        let folder = repository.directory(for: profileID)
        let home = folder.appendingPathComponent("home.noindex", isDirectory: true)
        let earlier = folder.appendingPathComponent("home", isDirectory: true)
        if FileManager.default.fileExists(atPath: earlier.path), !FileManager.default.fileExists(atPath: home.path) {
            try? FileManager.default.moveItem(at: earlier, to: home)
        }
        return home
    }

    /// The profile process's temporary folder (`TMPDIR`), inside its home: plaintext only while the
    /// profile runs, and emptied rather than sealed when it stops.
    nonisolated static func temporaryDirectory(inHome home: URL) -> URL {
        home.appendingPathComponent("tmp", isDirectory: true)
    }

    /// Makes `home` exist, excluded from backups (the exclusion is an attribute of the folder, so
    /// it is set again each time the folder is made anew).
    private func excludeFromCopies(_ home: URL) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = home
        try url.setResourceValues(values)
    }

    /// An ephemeral profile keeps nothing between runs: Safari's state of it neither.
    private nonisolated func isEphemeral(_ profileID: UUID, key: SymmetricKey) -> Bool {
        (try? repository.loadConfiguration(profileID, key: key))?.ephemeral ?? false
    }

    /// Removes Safari's state of the profile, the plaintext and the archive.
    private nonisolated func discard(profileID: UUID) {
        try? FileManager.default.removeItem(at: homeDirectory(for: profileID))
        try? FileManager.default.removeItem(at: archiveURL(for: profileID))
        try? FileManager.default.removeItem(at: sealedMarkerURL(for: profileID))
    }

    /// Written by a seal before it deletes the home it sealed, removed once the home is gone: a home
    /// found with it is what a deletion that stopped part-way left of a state the archive holds
    /// whole — discarded at the next launch or seal, never sealed over the archive nor used as the
    /// profile's state (as `webdata.forced` for the WebKit data).
    nonisolated func sealedMarkerURL(for profileID: UUID) -> URL {
        repository.directory(for: profileID).appendingPathComponent("home.sealed")
    }

    private struct RecoveryFailure: LocalizedError {
        let detail: String
        var errorDescription: String? { String(format: L("recovery.homeArchiveUnavailable"), detail) }
    }

    /// A marker records a completed seal, but the archive may have disappeared
    /// or become unreadable since then. Authenticate the entire stream before
    /// deleting the last local files. Ordinary launches have no marker to check.
    private nonisolated func discardResidueOfASeal(profileID: UUID, key: SymmetricKey) throws -> Bool {
        let marker = sealedMarkerURL(for: profileID)
        let record: Data
        do { record = try Data(contentsOf: marker) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
        let home = homeDirectory(for: profileID)
        guard record.isEmpty else { throw CoreError.corruptData("unexpected Safari seal marker") }
        // A permissions or I/O failure must leave the marker in place. Otherwise
        // a later unlock could seal an incomplete home over the intact archive.
        let hasHome: Bool
        do {
            _ = try FileManager.default.attributesOfItem(atPath: home.path)
            hasHome = true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            hasHome = false
        }
        if hasHome {
            do {
                let labels = try EncryptedDirectoryArchive.labels(in: archiveURL(for: profileID), key: key)
                guard labels == [Self.label] else { throw CoreError.corruptData("unexpected Safari archive contents") }
            } catch {
                throw RecoveryFailure(detail: error.localizedDescription)
            }
            log.notice("Discarding what a deletion left of Safari's sealed home of \(profileID.uuidString, privacy: .public)")
            try FileManager.default.removeItem(at: home)
        }
        try FileManager.default.removeItem(at: marker)
        return true
    }

    /// A stopped profile with remaining files needs recovery before its
    /// archive can be copied or replaced by a restore point.
    func holdsUnsealedHome(profileID: UUID) -> Bool {
        Self.holdsAnyFile(homeDirectory(for: profileID))
    }

    private nonisolated func archiveURL(for profileID: UUID) -> URL {
        repository.safariHomeArchiveURL(for: profileID)
    }

    private nonisolated static let label = ProfileTransfer.safariHomeLabel

    enum Preparation {
        case localHome, restoredArchive
    }

    /// Restores the directory from its archive, ready for the child process to be started.
    /// Anything already there is left alone: it is plaintext from a run that did not get to seal
    /// (a crash), it is newer than the archive, and the next seal takes it.
    @discardableResult
    func prepareForLaunch(profileID: UUID, key: SymmetricKey) async throws -> Preparation {
        let home = homeDirectory(for: profileID)
        if isEphemeral(profileID, key: key) {
            discard(profileID: profileID)
            try excludeFromCopies(home)
            return .localHome
        }
        _ = try await Task.detached(priority: .userInitiated) {
            try self.discardResidueOfASeal(profileID: profileID, key: key)
        }.value
        // A restore that fails leaves no directory behind: an empty one would be sealed over the
        // archive at the next stop or unlock — the profile's Safari state replaced by nothing for a
        // restore that did not happen (a full disk, a damaged chunk, a newer version's archive:
        // docs/UPDATES.md §4).
        var leavesHome = true
        defer {
            if leavesHome {
                try? excludeFromCopies(home)
                flattenNestedHome(home, profileID: profileID)
            }
        }
        let contents = try? FileManager.default.contentsOfDirectory(atPath: home.path)
        if let contents, !contents.isEmpty {
            log.notice("Using Safari's unsealed home left by a previous run of \(profileID.uuidString, privacy: .public)")
            return .localHome
        }
        let archive = archiveURL(for: profileID)
        guard FileManager.default.fileExists(atPath: archive.path) else { return .localHome }
        leavesHome = false
        // The archive restores the directory itself and refuses to write over one that is there,
        // so an empty leftover (the child creates the directory before it runs, and a profile that
        // never wrote anything leaves it behind) is removed first.
        if contents != nil { try FileManager.default.removeItem(at: home) }
        let started = Date()
        _ = try await Task.detached(priority: .userInitiated) {
            try EncryptedDirectoryArchive.unseal(from: archive, key: key) { label in
                guard label == Self.label else { throw CoreError.corruptData("unexpected label \(label) in Safari's home archive") }
                return home
            }
        }.value
        Self.restores.add(Date().timeIntervalSince(started))
        leavesHome = true
        return .restoredArchive
    }

    /// No child has used the prepared home. A restored copy can be removed with its archive
    /// intact. A local home can hold newer state from an interrupted run and needs a full seal.
    func closeUnstartedHome(_ preparation: Preparation, profileID: UUID, key: SymmetricKey) async throws {
        switch preparation {
        case .localHome:
            try await seal(profileID: profileID, key: key)
        case .restoredArchive:
            try await Task.detached(priority: .userInitiated) {
                try Data().write(to: self.sealedMarkerURL(for: profileID), options: .atomic)
                _ = try self.discardResidueOfASeal(profileID: profileID, key: key)
            }.value
        }
    }

    /// Archives the directory and removes the plaintext. Call once the profile's process has
    /// exited: while it runs, Safari's frameworks are writing in there.
    func seal(profileID: UUID, key: SymmetricKey) async throws {
        do {
            try await Task.detached(priority: .userInitiated) {
                try await self.sealFiles(profileID: profileID, key: key)
            }.value
        } catch where StorageSpace.exhausted(by: error) {
            throw ProfileSealFailure.outOfSpace
        }
    }

    private nonisolated func sealFiles(profileID: UUID, key: SymmetricKey) async throws {
        let home = homeDirectory(for: profileID)
        // What a seal's deletion left part of is already in the archive: discarded, not sealed.
        if try discardResidueOfASeal(profileID: profileID, key: key) { return }
        guard FileManager.default.fileExists(atPath: home.path) else { return }
        if isEphemeral(profileID, key: key) {
            discard(profileID: profileID)
            log.notice("Discarded Safari's state of the ephemeral profile \(profileID.uuidString, privacy: .public)")
            return
        }
        // Temporary files are the run's: they are not kept for the next one.
        try? FileManager.default.removeItem(at: Self.temporaryDirectory(inHome: home))
        // A home without a single file is not Safari's state of the profile — Safari writes its
        // history, tabs and settings there as it runs — but a directory a launch left that did not
        // get to restore the archive. Sealed over the archive, it would put nothing in place of the
        // profile's Safari state: it is removed instead, and the archive kept as it is.
        let archive = archiveURL(for: profileID)
        if FileManager.default.fileExists(atPath: archive.path), !Self.holdsAnyFile(home) {
            try FileManager.default.removeItem(at: home)
            log.notice("Safari's home of \(profileID.uuidString, privacy: .public) held no file: removed, its archive kept")
            return
        }
        let started = Date()
        let stats: EncryptedDirectoryArchive.Stats
        if AppEnvironment.isLocalPreview {
            stats = try EncryptedDirectoryArchive.sealRecording(roots: [Self.label: home], to: archive, key: key, profile: profileID)
        } else {
            stats = try EncryptedDirectoryArchive.seal(roots: [Self.label: home], to: archive, key: key)
        }
        let seconds = Date().timeIntervalSince(started)
        await MainActor.run { Self.seals.add(seconds) }
        // The archive holds the state now: a deletion that stops part-way leaves part of it, which
        // the marker, written first, keeps from being sealed over the archive or used. Without the
        // marker nothing is deleted: the whole home is sealed again by the next stop or unlock.
        let marker = sealedMarkerURL(for: profileID)
        try Data().write(to: marker, options: .atomic)
        try FileManager.default.removeItem(at: home)
        try? FileManager.default.removeItem(at: marker)
        log.notice("Sealed Safari's home for \(profileID.uuidString, privacy: .public): \(stats.files, privacy: .public) files, \(stats.bytes, privacy: .public) bytes")
    }

    /// Whether `directory` holds a file anywhere beneath it (directories alone do not count; a
    /// directory that cannot be walked is taken to hold some).
    nonisolated static func holdsAnyFile(_ directory: URL) -> Bool {
        guard let walk = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) else { return true }
        for case let url as URL in walk where (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
            return true
        }
        return false
    }

    // MARK: Homes nested in the home

    /// Safari's state that builds before 1 November put one or more homes deep in the home
    /// (`SafariPaths.moved`), brought up into the home before the profile's process starts.
    private func flattenNestedHome(_ home: URL, profileID: UUID) {
        guard let realHome = SafariPaths.realHome else { return }
        let (levels, files) = Self.flattenNested(home: home, realHome: realHome)
        guard levels > 0 else { return }
        log.notice("Brought Safari's state of \(profileID.uuidString, privacy: .public) up from \(Int(levels), privacy: .public) homes nested in its home: \(Int(files), privacy: .public) files")
    }

    /// The homes nested in `home` — `<home>/<home's path under the account's home>`, again and
    /// again — merged into `home`, and gone. Where two levels hold the same file, the newer one
    /// stays; an SQLite database goes with its journal files (`-wal`, `-shm`, `-journal`), decided
    /// by the newest of them, so that a database never meets another level's journal. Nothing is
    /// done for a home outside the account's ~/Library, where nothing was ever nested. Returns how
    /// many nested homes there were and how many files came up.
    @discardableResult
    nonisolated static func flattenNested(home: URL, realHome: String) -> (levels: Int, files: Int) {
        let homePath = home.standardizedFileURL.path
        guard (homePath + "/").hasPrefix(realHome + "/Library/") else { return (0, 0) }
        let suffix = String(homePath.dropFirst(realHome.count))
        var levels: [String] = []
        var next = homePath + suffix
        while FileManager.default.fileExists(atPath: next) {
            levels.append(next)
            next += suffix
        }
        guard let first = levels.first else { return (0, 0) }
        var files = 0
        // Shallowest first: a deeper level's newer files replace a shallower one's as they come.
        for (index, level) in levels.enumerated() {
            let skipping = index + 1 < levels.count ? levels[index + 1] : nil
            files += merge(URL(fileURLWithPath: level, isDirectory: true), into: home, skipping: skipping)
        }
        try? FileManager.default.removeItem(atPath: first)
        // The folders above the first level that only the nesting made, if nothing else is in them.
        var parent = (first as NSString).deletingLastPathComponent
        let stop = homePath + "/Library"
        while parent.count > stop.count, parent.hasPrefix(stop + "/"),
              (try? FileManager.default.contentsOfDirectory(atPath: parent))?.isEmpty == true {
            try? FileManager.default.removeItem(atPath: parent)
            parent = (parent as NSString).deletingLastPathComponent
        }
        return (levels.count, files)
    }

    private nonisolated static let journalSuffixes = ["-wal", "-shm", "-journal"]

    /// Moves what is in `source` into `destination`, folders merged, `skipping` (the next nested
    /// level) left where it is. Returns how many files moved.
    private nonisolated static func merge(_ source: URL, into destination: URL, skipping: String?) -> Int {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: source.path) else { return 0 }
        try? manager.createDirectory(at: destination, withIntermediateDirectories: true)
        var moved = 0
        for name in names {
            let from = source.appendingPathComponent(name)
            if from.path == skipping { continue }
            // A journal file goes with its database. One without its database at this level is not
            // moved at all — next to another level's database it would be read as that one's — and
            // goes with the nested folders.
            if journalSuffixes.contains(where: { name.hasSuffix($0) }) { continue }
            let to = destination.appendingPathComponent(name)
            var fromIsFolder: ObjCBool = false, toIsFolder: ObjCBool = false
            guard manager.fileExists(atPath: from.path, isDirectory: &fromIsFolder) else { continue }
            let toExists = manager.fileExists(atPath: to.path, isDirectory: &toIsFolder)
            if fromIsFolder.boolValue, toExists, toIsFolder.boolValue {
                moved += merge(from, into: to, skipping: skipping)
                continue
            }
            // A file (and its journal files, if any): the newer of the two sides stays.
            let group = [name] + journalSuffixes.map { name + $0 }
            let fromGroup = group.map { source.appendingPathComponent($0) }.filter { manager.fileExists(atPath: $0.path) }
            let toGroup = group.map { destination.appendingPathComponent($0) }.filter { manager.fileExists(atPath: $0.path) }
            if !toExists || newest(fromGroup) > newest(toGroup) {
                for item in toGroup { try? manager.removeItem(at: item) }
                for item in fromGroup where (try? manager.moveItem(at: item, to: destination.appendingPathComponent(item.lastPathComponent))) != nil {
                    moved += 1
                }
            } else {
                for item in fromGroup { try? manager.removeItem(at: item) }
            }
        }
        return moved
    }

    private nonisolated static func newest(_ items: [URL]) -> Date {
        items.compactMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }
            .max() ?? .distantPast
    }

    /// With the profile itself.
    func delete(profileID: UUID) {
        try? FileManager.default.removeItem(at: homeDirectory(for: profileID))
        try? FileManager.default.removeItem(at: archiveURL(for: profileID))
    }
}
