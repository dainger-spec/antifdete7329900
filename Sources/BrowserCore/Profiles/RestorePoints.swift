import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A copy of a stopped profile's browsing state, to go back to: its website data (cookies, local
/// storage, IndexedDB, caches: `webdata.pbsa`), Safari's own state (`safarihome.pbsa`), its history,
/// its synced cookies and their baseline, the tabs it left open, and its cookie snapshots. Not its settings, passwords,
/// bookmarks or one-time codes — those are what the person set up, and a restore that took a saved
/// password away would be a loss, not a way back.
///
/// Made before a step that may go wrong — a registration, a warm-up, a cookie import — so that the
/// profile can be put back as it was. The files are copied as they are on disk, still encrypted
/// under the profile's key (on APFS the copy is a clone: it costs no room until one of them
/// changes). Kept in `profiles/<uuid>/restore-points/<point>/`, with a description `point.bin`
/// sealed under the profile's key; this Mac only — not synced, not in a profile export.
///
/// A restore keeps the state it replaces as a point of its own first (`Kind.beforeRestore`): a
/// restore can always be undone, and nothing of the profile is lost by one.
public struct RestorePoint: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Made by the person.
        case manual
        /// The state a restore replaced, kept by it.
        case beforeRestore
    }

    public var id: UUID
    /// The person's name for it; empty: shown by its date.
    public var name: String
    public var createdAt: Date
    public var kind: Kind
    /// The files of `ProfileRepository.restorePointFiles` the profile had then, copied into the
    /// point. Those it did not have, it did not have: a restore removes them.
    public var files: [String]
    /// The size of the copies, as the files were (a clone takes less room on disk).
    public var bytes: Int64
    /// Sizes of the completed copies. Points created before this field used bytes for display only.
    var fileSizes: [String: Int64]?
    /// Digests of the encrypted files, authenticated by the sealed point description.
    /// Older points have no reference digest. Never silently promote them to verified.
    var fileDigests: [String: Data]?
    public var hasChecksums: Bool { fileDigests != nil }

    public init(id: UUID = UUID(), name: String, createdAt: Date, kind: Kind, files: [String], bytes: Int64) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.kind = kind
        self.files = files
        self.bytes = bytes
    }

    private enum CodingKeys: String, CodingKey { case id, name, createdAt, kind, files, bytes, fileSizes, fileDigests }

    /// Tolerant of a kind a later version added: read as the person's own.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        kind = (try? c.decode(Kind.self, forKey: .kind)) ?? .manual
        files = try c.decode([String].self, forKey: .files)
        bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
        fileSizes = try c.decodeIfPresent([String: Int64].self, forKey: .fileSizes)
        fileDigests = try c.decodeIfPresent([String: Data].self, forKey: .fileDigests)
    }
}

/// Why a restore point was not made, restored or removed.
public enum RestorePointProblem: Error, Equatable, Sendable {
    /// The profile has `ProfileRepository.maximumRestorePoints` already: one is to go first.
    case full(Int)
    /// No such point (removed meanwhile), or one of its copies is missing.
    case notFound
    case damaged
    case busy
    case recoveryNeeded
    case insufficientSpace
}

extension ProfileRepository {
    /// The files a restore point holds: the profile's browsing state, nothing it was set up with.
    /// The cookie snapshots and the running mark go with the website data they are of
    /// (docs/COOKIE_RECOVERY.md): a point put back brings back its own, so that its next launch
    /// neither takes the point's cookies for a loss nor puts back the cookies of the state it replaced.
    public static let restorePointFiles = ["webdata.pbsa", "safarihome.pbsa", "history.bin", "cookies.bin",
                                           "cookies-baseline.bin", "tabs.bin", "session-cookies.bin", "cookie-snapshots.bin", "cookies-running"]
    /// At most this many per profile: each holds the profile's whole website data.
    public static let maximumRestorePoints = 20

    func restorePointsDirectory(for id: UUID) -> URL {
        directory(for: id).appendingPathComponent("restore-points", isDirectory: true)
    }

    func restorePointDirectory(_ point: UUID, for id: UUID) -> URL {
        restorePointsDirectory(for: id).appendingPathComponent(point.uuidString, isDirectory: true)
    }

    func restorePointFile(_ point: UUID, for id: UUID) throws -> EncryptedDocumentFile<RestorePoint> {
        EncryptedDocumentFile(url: restorePointDirectory(point, for: id).appendingPathComponent("point.bin"),
                              key: try profileKey(for: id).derive(info: "restore-point", salt: id.rawBytes),
                              aad: "restore-point:v1:\(id.uuidString):\(point.uuidString)")
    }

    /// The profile's restore points, newest first. A folder whose description does not open — damaged,
    /// another key's, a later version's — is not listed, and left as it is.
    public func restorePoints(for id: UUID) -> [RestorePoint] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: restorePointsDirectory(for: id).path)) ?? []
        return names.compactMap { name -> RestorePoint? in
            guard let point = UUID(uuidString: name),
                  (try? RestoreWork.isDirectory(restorePointDirectory(point, for: id))) == true,
                  let read = try? restorePointFile(point, for: id).load(),
                  read.id == point else { return nil }
            return read
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    /// Copies the profile's browsing state (`restorePointFiles`, those it has) into a new point.
    /// The caller makes sure the profile is stopped and its data sealed: the files on disk are then
    /// the whole of it. A point that could not be made whole is taken back, nothing of the profile
    /// touched.
    @discardableResult
    public func createRestorePoint(for id: UUID, name: String, kind: RestorePoint.Kind = .manual,
                                   at date: Date = Date()) throws -> RestorePoint {
        try withRestoreLock(for: id) {
            try makePoint(for: id, name: name, kind: kind, at: date)
        }
    }

    private func makePoint(for id: UUID, name: String, kind: RestorePoint.Kind, at date: Date) throws -> RestorePoint {
        guard restorePoints(for: id).count < Self.maximumRestorePoints else {
            throw RestorePointProblem.full(Self.maximumRestorePoints)
        }
        let pointID = UUID()
        let folder = restorePointDirectory(pointID, for: id)
        let staging = restorePointsDirectory(for: id).appendingPathComponent(".lumen-creating")
        try Self.makeRestoreDirectory(staging)
        defer { try? FileManager.default.removeItem(at: staging) }
        var sizes: [String: Int64] = [:]
        var digests: [String: Data] = [:]
        var bytes: Int64 = 0
        for file in Self.restorePointFiles {
            let source = directory(for: id).appendingPathComponent(file)
            guard let originalSize = try Self.regularFileSize(source) else { continue }
            let copy = staging.appendingPathComponent(file)
            try Self.copyForRestore(source, to: copy, size: originalSize)
            let digest = try Self.digest(copy)
            guard try Self.digest(source) == digest else { throw RestorePointProblem.damaged }
            sizes[file] = originalSize
            digests[file] = digest
            let (total, overflow) = bytes.addingReportingOverflow(originalSize)
            guard !overflow else { throw RestorePointProblem.damaged }
            bytes = total
        }
        var point = RestorePoint(id: pointID, name: String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)),
                                 createdAt: date, kind: kind, files: Self.restorePointFiles.filter { sizes[$0] != nil }, bytes: bytes)
        point.fileSizes = sizes
        point.fileDigests = digests
        let description = try restorePointFile(pointID, for: id)
        try SecureFile.write(description.encode(point), to: staging.appendingPathComponent("point.bin"))
        try Self.moveForRestore(staging, to: folder)
        return point
    }

    /// Read in fixed-size blocks so a large point never needs its own size in RAM.
    private static func digest(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let block = try handle.readBlock(upToCount: 1 << 20), !block.isEmpty {
            hash.update(data: block)
        }
        return Data(hash.finalize())
    }

    private static func copyForRestore(_ source: URL, to copy: URL, size: Int64) throws {
        // Clones may fit even if the logical size exceeds free space. Actually allocate
        // both the staged files and the undo point before the first live rename.
        #if os(macOS)
        if let volume = try? copy.deletingLastPathComponent().resourceValues(forKeys: [
            .volumeSupportsFileCloningKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey
        ]), volume.volumeSupportsFileCloning == false,
           // Important-usage capacity can be zero on a writable external volume.
           let free = volume.volumeAvailableCapacity, Int64(free) < size,
           (volume.volumeAvailableCapacityForImportantUsage ?? 0) < size {
            throw RestorePointProblem.insufficientSpace
        }
        #endif
        try FileManager.default.copyItem(at: source, to: copy)
        guard try regularFileSize(copy) == size else { throw RestorePointProblem.damaged }
    }

    /// Only verified staging files can enter the replacement transaction. A legacy
    /// point still gets a full read and every check supported by its original manifest.
    private func stage(_ point: RestorePoint, for id: UUID, in staging: URL) throws {
        let files = Set(point.files)
        let folder = restorePointDirectory(point.id, for: id)
        guard files.count == point.files.count, files.isSubset(of: Self.restorePointFiles),
              !point.hasChecksums || point.fileSizes != nil,
              point.fileSizes.map({ Set($0.keys) == files }) ?? true,
              point.fileDigests.map({ Set($0.keys) == files }) ?? true else { throw RestorePointProblem.damaged }
        var total: Int64 = 0
        for file in point.files {
            let source = folder.appendingPathComponent(file), copy = staging.appendingPathComponent(file)
            guard let size = try Self.regularFileSize(source),
                  point.fileSizes?[file].map({ $0 == size }) ?? true else { throw RestorePointProblem.damaged }
            try Self.copyForRestore(source, to: copy, size: size)
            let digest = try Self.digest(copy)
            if let expected = point.fileDigests?[file], expected != digest { throw RestorePointProblem.damaged }
            let (sum, overflow) = total.addingReportingOverflow(size)
            guard !overflow else { throw RestorePointProblem.damaged }
            total = sum
        }
        if point.fileDigests != nil && total != point.bytes { throw RestorePointProblem.damaged }
    }

    /// Stage and verify the entire point, keep an undo point, then replace files.
    /// A failed or interrupted replacement rolls back before this profile is used again.
    @discardableResult
    public func restore(_ pointID: UUID, for id: UUID, at date: Date = Date()) throws -> RestorePoint {
        try restore(pointID, for: id, at: date, afterMove: { _ in })
    }

    /// The callback lets storage tests stop at any individual rename, including a process exit.
    func restore(_ pointID: UUID, for id: UUID, at date: Date, afterMove: (Int) throws -> Void) throws -> RestorePoint {
        try withRestoreLock(for: id) {
            guard let point = restorePoints(for: id).first(where: { $0.id == pointID }) else {
                throw RestorePointProblem.notFound
            }
            guard restorePoints(for: id).count < Self.maximumRestorePoints else {
                throw RestorePointProblem.full(Self.maximumRestorePoints)
            }
            let work = RestoreWork(repository: self, id: id)
            try work.prepare()
            defer { work.discardPreparation() }
            try stage(point, for: id, in: work.incoming)
            let kept = try makePoint(for: id, name: "", kind: .beforeRestore, at: date)
            try work.apply(previous: Set(kept.files), replacement: Set(point.files), afterMove: afterMove)
            return kept
        }
    }

    /// Removes point `pointID` — the person's choice, from its confirmation. The profile's own
    /// files are not touched.
    public func removeRestorePoint(_ pointID: UUID, for id: UUID) throws {
        try withRestoreLock(for: id) {
            let folder = restorePointDirectory(pointID, for: id)
            guard FileManager.default.fileExists(atPath: folder.path) else { throw RestorePointProblem.notFound }
            try FileManager.default.removeItem(at: folder)
        }
    }

    static func regularFileSize(_ url: URL) throws -> Int64? {
        var entry = stat()
        if lstat(url.path, &entry) != 0 {
            if errno == ENOENT { return nil }
            throw CoreError.io("inspect \(url.lastPathComponent): errno \(errno)")
        }
        guard entry.st_mode & S_IFMT == S_IFREG else { throw RestorePointProblem.damaged }
        return Int64(entry.st_size)
    }
}
