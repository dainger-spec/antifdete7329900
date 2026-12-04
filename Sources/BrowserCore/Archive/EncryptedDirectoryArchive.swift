#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Packs one or more directory trees into a single encrypted file and restores them.
/// Used by the app layer to keep WebKit's per-profile data store encrypted while the
/// profile is not running (see `WebDataStoreVault` in the app target).
///
/// Plaintext record stream (inside `EncryptedChunkStream`), integers big-endian:
/// ```
/// record = kind u8 | pathLength u16 | path utf8 | mode u16 | [size u64 | bytes]   (bytes only for files)
/// kind   = 0 end-of-archive, 1 directory, 2 regular file
/// path   = "<rootLabel>/<relative/path>" ('/'-separated, no "." / ".." / empty components)
/// ```
/// Symbolic links and special files are skipped (WebKit data stores contain none;
/// following links could archive data from outside the store).
public enum EncryptedDirectoryArchive {
    public struct Stats: Equatable, Sendable {
        public var directories = 0
        public var files = 0
        public var bytes: UInt64 = 0
        public var skipped: [String] = []
        /// From `seal`: the stamp of what the archive read, each entry as it was before it was
        /// read (`DirectoryStamp`). Nil from anything else, and when an entry could not be looked at.
        public var stamp: DirectoryStamp?

        public init() {}
    }

    public static let defaultChunkSize = 1 << 20

    private enum Kind: UInt8 { case end = 0, directory = 1, file = 2 }

    /// Seals `roots` (label → directory) into `archiveURL`, atomically replacing any
    /// existing archive — except one a newer version wrote, which is refused with
    /// `CoreError.newerFormat` and left as it is. Roots that do not exist are skipped.
    @discardableResult
    public static func seal(roots: [String: URL], to archiveURL: URL, key: SymmetricKey,
                            chunkSize: Int = defaultChunkSize) throws -> Stats {
        for label in roots.keys { try validateComponent(label) }
        let pending = try SecureFile.PendingArchive(beside: archiveURL)
        try EncryptedChunkStream.guardOverwrite(of: archiveURL)
        let stats = try stream(roots, to: pending.handle, key: key, chunkSize: chunkSize)
        try pending.handle.synchronize()
        try pending.publish()
        return stats
    }

    #if os(macOS)
    /// Preview only. The caller holds its normal profile lock for the entire save.
    @discardableResult
    public static func sealRecording(roots: [String: URL], to archiveURL: URL, key: SymmetricKey,
                                     profile: UUID) throws -> Stats {
        for label in roots.keys { try validateComponent(label) }
        return try ArchiveSaveJournal.save(to: archiveURL, profile: profile, using: key) { handle in
            try EncryptedChunkStream.guardOverwrite(of: archiveURL)
            var hash = SHA256()
            let stats = try stream(roots, to: handle, key: key, chunkSize: defaultChunkSize) { hash.update(data: $0) }
            return (stats, Data(hash.finalize()))
        }
    }
    #endif

    private static func stream(_ roots: [String: URL], to handle: FileHandle, key: SymmetricKey,
                               chunkSize: Int, observeBytes: ((Data) -> Void)? = nil) throws -> Stats {
        var stats = Stats()
        let stamp = DirectoryStampBuilder()
        let writer = try EncryptedChunkWriter(handle: handle, key: key, chunkSize: chunkSize, observeBytes: observeBytes)
        for label in roots.keys.sorted() {
            guard let root = roots[label] else { continue }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }
            stamp.add(label, at: root.path)
            try walk(directory: root.path, archivePath: label, writer: writer, stats: &stats, stamp: stamp)
        }
        try writer.write(Data([Kind.end.rawValue]))
        try writer.finish()
        stats.stamp = stamp.stamp
        return stats
    }

    /// Restores an archive. Each root is first extracted to a staging directory next to its
    /// destination and moved into place only after the whole archive authenticated, so a
    /// corrupt or tampered archive never leaves partial plaintext in a destination.
    /// Destinations must not exist.
    @discardableResult
    public static func unseal(from archiveURL: URL, key: SymmetricKey, destinations: [String: URL]) throws -> Stats {
        try unseal(from: archiveURL, key: key) { label in
            guard let destination = destinations[label] else {
                throw CoreError.corruptData("archive root '\(label)' has no destination")
            }
            return destination
        }
    }

    /// Variant where the destination of each root is decided when the root is first
    /// encountered in the (already authenticated) chunk stream.
    /// For a multi-root restore, `installationMarker` records which directories belong to
    /// this restore before the first rename. A caller recovering from process death can
    /// discard those copies and retry from the untouched archive.
    @discardableResult
    public static func unseal(from archiveURL: URL, key: SymmetricKey, installationMarker: URL? = nil,
                              resolveDestination: (String) throws -> URL) throws -> Stats {
        final class Staging {
            var roots: [String: (staged: URL, destination: URL)] = [:]
            var destinations = Set<String>()
        }
        let staging = Staging()
        let stagedRoot: (String) throws -> URL = { label in
            if let existing = staging.roots[label] { return existing.staged }
            try validateComponent(label)
            let destination = try resolveDestination(label)
            guard staging.destinations.insert(destination.standardizedFileURL.path).inserted else {
                throw CoreError.corruptData("multiple archive roots resolve to the same directory")
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                throw CoreError.io("unseal destination for '\(label)' already exists: \(destination.path)")
            }
            try SecureFile.ensureDirectory(destination.deletingLastPathComponent())
            let staged = stagingDirectory(for: destination)
            staging.roots[label] = (staged, destination)
            return staged
        }
        defer {
            for root in staging.roots.values { try? FileManager.default.removeItem(at: root.staged) }
        }

        var stats = Stats()
        do {
            let handle = try FileHandle(forReadingFrom: archiveURL)
            defer { try? handle.close() }
            let reader = try EncryptedChunkReader(handle: handle, key: key, name: archiveURL.lastPathComponent)
            recordLoop: while true {
                let kindByte = try reader.read(1)[0]
                guard let kind = Kind(rawValue: kindByte) else { throw CoreError.corruptData("record kind \(kindByte)") }
                if kind == .end { break recordLoop }
                let pathLength = Int(try readUInt(reader, bytes: 2))
                guard let path = String(data: try reader.read(pathLength), encoding: .utf8) else {
                    throw CoreError.corruptData("path encoding")
                }
                let mode = Int(try readUInt(reader, bytes: 2)) & 0o777
                let target = try resolve(path: path, stagedRoot: stagedRoot)
                switch kind {
                case .directory:
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: (mode | 0o700)])
                    stats.directories += 1
                case .file:
                    let size = try readUInt(reader, bytes: 8)
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                    guard FileManager.default.createFile(atPath: target.path, contents: nil,
                                                         attributes: [.posixPermissions: (mode | 0o600)]) else {
                        throw CoreError.io("cannot create \(target.lastPathComponent)")
                    }
                    let output = try FileHandle(forWritingTo: target)
                    defer { try? output.close() }
                    var remaining = size
                    while remaining > 0 {
                        let piece = Int(min(remaining, UInt64(defaultChunkSize)))
                        try output.write(contentsOf: try reader.read(piece))
                        remaining -= UInt64(piece)
                    }
                    stats.files += 1
                    stats.bytes += size
                case .end:
                    break recordLoop
                }
            }
            try reader.finish()
        }

        let roots = try staging.roots.sorted { $0.key < $1.key }.map { label, paths in
            guard let id = try DirectoryIdentity.read(paths.staged) else { throw CoreError.io("missing staged archive root") }
            return (label: label, paths: paths, id: id)
        }
        let marker = roots.count > 1 ? installationMarker : nil
        let record = InstallationRecord(transaction: UUID(), labels: roots.map(\.label))
        if let marker {
            for root in roots {
                let tag = root.paths.staged.appendingPathComponent(record.tag)
                guard try SecureFile.createNew(Data(), at: tag) else { throw CoreError.io("archive restore tag already exists") }
            }
            guard try SecureFile.createNew(JSONEncoder().encode(record), at: marker) else {
                throw CoreError.io("previous archive installation is still pending")
            }
        }
        var installed = 0
        do {
            for root in roots {
                try moveDirectory(root.paths.staged, to: root.paths.destination)
                installed += 1
            }
            if let marker {
                // All copies are installed and no store has opened them. An empty marker
                // already means the whole archive is authoritative. Commit that state before
                // removing the tags so recovery works even after a second interruption.
                try Data().write(to: marker, options: .atomic)
                for root in roots { try FileManager.default.removeItem(at: root.paths.destination.appendingPathComponent(record.tag)) }
                try FileManager.default.removeItem(at: marker)
            }
        } catch {
            // Leave the on-disk record for recovery, including if cleanup itself fails.
            for root in roots.prefix(installed).reversed() {
                try? root.id.removeCopy(at: root.paths.destination)
            }
            throw error
        }
        return stats
    }

    /// Both paths share a parent. Never replace a directory that appeared during extraction.
    private static func moveDirectory(_ source: URL, to destination: URL) throws {
        #if canImport(Darwin)
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw CoreError.io("move archive directory failed: errno \(errno)")
        }
        #else
        try FileManager.default.moveItem(at: source, to: destination)
        #endif
    }

    /// Retire the whole directory before deleting any children. An interrupted deletion can
    /// then be retried by the staging sweep even if it already removed the ownership tag.
    private static func discardInstalledDirectory(_ directory: URL) throws {
        let staged = stagingDirectory(for: directory)
        try moveDirectory(directory, to: staged)
        try FileManager.default.removeItem(at: staged)
    }

    private struct InstallationRecord: Codable {
        let transaction: UUID
        let labels: [String]
        var tag: String { ".lumen-unseal-" + transaction.uuidString }
    }

    private struct DirectoryIdentity: Equatable {
        let device: UInt64
        let inode: UInt64

        static func read(_ directory: URL) throws -> Self? {
            var info = stat()
            guard lstat(directory.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw CoreError.io("stat archive directory failed: errno \(errno)")
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw CoreError.io("archive root is not a directory") }
            return Self(device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(info.st_ino))
        }

        func removeCopy(at directory: URL) throws {
            guard let existing = try Self.read(directory) else { return }
            guard existing == self else { throw CoreError.io("a different directory occupies an archive destination") }
            try discardInstalledDirectory(directory)
        }
    }

    /// Removes only directories published by the interrupted restore. Labels go through the
    /// caller's normal destination validation. An unrelated occupant needs to be kept.
    public static func discardInterruptedInstallation(record: Data, from archive: URL, key: SymmetricKey,
                                                       resolveDestination: (String) throws -> URL) throws {
        let receipt = try JSONDecoder().decode(InstallationRecord.self, from: record)
        // The surviving copy may be the only readable one if the archive was lost or damaged
        // after the interruption. Authenticate all its chunks before removing any directory.
        let labels = try labels(in: archive, key: key)
        guard receipt.labels.count > 1, Set(receipt.labels) == Set(labels) else {
            throw CoreError.corruptData("archive roots differ from the interrupted installation")
        }
        var installed: [URL] = []
        for label in labels {
            let directory = try resolveDestination(label)
            guard try DirectoryIdentity.read(directory) != nil else { continue }
            // The manager may have sealed and restored the helper's entire home in between.
            // The tag travels with those files even when the directory's inode has changed.
            var info = stat()
            guard lstat(directory.appendingPathComponent(receipt.tag).path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_size == 0 else {
                throw CoreError.io("a different directory occupies an interrupted archive destination")
            }
            installed.append(directory)
        }
        for directory in installed { try discardInstalledDirectory(directory) }
    }

    // MARK: What an unseal that never finished left

    /// Where a root is extracted before it is moved into place: hidden, next to its destination,
    /// named after it — `.<destination>.unseal-<UUID>`.
    static func stagingDirectory(for destination: URL) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).unseal-\(UUID().uuidString)", isDirectory: true)
    }

    /// The name of the destination `name` is the staging directory of (`stagingDirectory(for:)`),
    /// or nil when it is not one.
    static func stagedDestinationName(_ name: String) -> String? {
        guard name.hasPrefix("."), let marker = name.range(of: ".unseal-", options: .backwards),
              UUID(uuidString: String(name[marker.upperBound...])) != nil else { return nil }
        let destination = String(name[name.index(after: name.startIndex)..<marker.lowerBound])
        return destination.isEmpty ? nil : destination
    }

    /// Removes the staging directories that an unseal which never finished left below
    /// `directories`, down to `depth` levels: a crash or a kill while an archive was extracted
    /// leaves part of a profile's plaintext there, which nothing reads and no seal takes in (a
    /// finished unseal moves its directory into place; one that fails removes it itself). The
    /// archive is not touched. `destinationNamed`: only the staging directories of destinations
    /// of that name, case aside (a profile's UUID). Symbolic links are neither followed nor
    /// removed, and a directory named by a UUID is not looked into: it is a store's own (a running
    /// profile's data), and a staging directory is beside a destination, never inside one.
    /// Returns how many were removed, and how many could not be.
    @discardableResult
    public static func removeStagingLeftovers(below directories: [URL], depth: Int,
                                              destinationNamed name: String? = nil,
                                              remove: ((URL, String) throws -> Bool)? = nil) -> (removed: Int, failed: Int) {
        var removed = 0, failed = 0
        func walk(_ directory: URL, level: Int) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
            for entry in names {
                let child = directory.appendingPathComponent(entry, isDirectory: true)
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: child.path),
                      attributes[.type] as? FileAttributeType == .typeDirectory else { continue } // lstat
                if let destination = stagedDestinationName(entry) {
                    if let name, destination.caseInsensitiveCompare(name) != .orderedSame { continue }
                    do {
                        if let remove {
                            guard try remove(child, destination) else { continue }
                        } else {
                            try FileManager.default.removeItem(at: child)
                        }
                        removed += 1
                    } catch {
                        failed += 1
                    }
                } else if level < depth, UUID(uuidString: entry) == nil {
                    walk(child, level: level + 1)
                }
            }
        }
        for directory in directories { walk(directory, level: 0) }
        return (removed, failed)
    }

    // MARK: Re-encrypting without plaintext

    /// An archive to read: where it starts in its file (after whatever the file holds before it)
    /// and its key.
    public struct TranscodeSource {
        public let url: URL
        public let offset: UInt64
        public let key: SymmetricKey
        public init(url: URL, offset: UInt64 = 0, key: SymmetricKey) {
            self.url = url
            self.offset = offset
            self.key = key
        }
    }

    /// An archive to write, after `prefix` (bytes the file starts with), under `key`.
    /// `writtenWhenEmpty`: written, as an archive with no root, even when no root was routed to it
    /// — a file that must exist whatever the sources held (a profile's export), and that replaces
    /// whatever was at `url` before.
    public struct TranscodeDestination {
        public let url: URL
        public let key: SymmetricKey
        public let prefix: Data
        public let writtenWhenEmpty: Bool
        public init(url: URL, key: SymmetricKey, prefix: Data = Data(), writtenWhenEmpty: Bool = false) {
            self.url = url
            self.key = key
            self.prefix = prefix
            self.writtenWhenEmpty = writtenWhenEmpty
        }
    }

    /// Re-encrypts archives without their plaintext ever touching the disk: every record of each
    /// source is read, authenticated and written again — under another key, into one of
    /// `destinations`, with its root renamed — a chunk at a time, in memory.
    ///
    /// `route(source, label)` names the destination (by index) and the new label of each root,
    /// or nil to leave the root out. A destination is written to a temporary file and moved into
    /// place only once every source has authenticated to its end, so a damaged or tampered source
    /// leaves no destination behind; a destination no root was routed to is not written at all,
    /// unless it asks to be (`writtenWhenEmpty`).
    @discardableResult
    public static func transcode(sources: [TranscodeSource], to destinations: [TranscodeDestination],
                                 route: (_ source: Int, _ label: String) throws -> (destination: Int, label: String)?) throws -> Stats {
        try transcode(sources: sources, to: destinations, comparing: nil, route: route)
    }

    /// True only after authenticating the whole archive and checking every surviving
    /// entry in a stable, offline tree. Missing archived entries are expected during cleanup.
    public static func containsResidue(_ roots: [String: URL], in archive: URL, key: SymmetricKey) throws -> Bool {
        guard let before = DirectoryStamp.of(roots: roots) else { return false }
        do {
            let residue = try ArchiveResidue(roots: roots)
            _ = try transcode(sources: [.init(url: archive, key: key)], to: [], comparing: residue) { _, _ in nil }
            return residue.complete && DirectoryStamp.of(roots: roots) == before
        } catch is ArchiveResidue.Difference {
            return false
        }
    }

    private static func transcode(sources: [TranscodeSource], to destinations: [TranscodeDestination],
                                  comparing residue: ArchiveResidue?,
                                  route: (Int, String) throws -> (destination: Int, label: String)?) throws -> Stats {
        final class Output {
            let pending: SecureFile.PendingArchive
            let writer: EncryptedChunkWriter
            var used = false
            init(destination: TranscodeDestination) throws {
                pending = try SecureFile.PendingArchive(beside: destination.url)
                try pending.handle.write(contentsOf: destination.prefix)
                writer = try EncryptedChunkWriter(handle: pending.handle, key: destination.key, chunkSize: EncryptedDirectoryArchive.defaultChunkSize)
            }
        }
        var outputs: [Output] = []
        var stats = Stats()
        do {
            for destination in destinations {
                let output = try Output(destination: destination)
                // Finished and moved into place below even if nothing is routed to it.
                output.used = destination.writtenWhenEmpty
                outputs.append(output)
            }
            for (index, source) in sources.enumerated() {
                let handle = try FileHandle(forReadingFrom: source.url)
                defer { try? handle.close() }
                try handle.seek(toOffset: source.offset)
                let reader = try EncryptedChunkReader(handle: handle, key: source.key, name: source.url.lastPathComponent)
                var routes: [String: (destination: Int, label: String)?] = [:]
                recordLoop: while true {
                    let kindByte = try reader.read(1)[0]
                    guard let kind = Kind(rawValue: kindByte) else { throw CoreError.corruptData("record kind \(kindByte)") }
                    if kind == .end { break recordLoop }
                    let pathLength = Int(try readUInt(reader, bytes: 2))
                    guard let path = String(data: try reader.read(pathLength), encoding: .utf8) else {
                        throw CoreError.corruptData("path encoding")
                    }
                    let mode = Int(try readUInt(reader, bytes: 2)) & 0o777
                    var components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                    for component in components {
                        do { try validateComponent(component) } catch { throw CoreError.unsafeArchivePath(path) }
                    }
                    let label = components[0]
                    if routes[label] == nil {
                        let routed = try route(index, label)
                        if let routed {
                            guard outputs.indices.contains(routed.destination) else { throw CoreError.invalidConfiguration("no destination \(routed.destination)") }
                            try validateComponent(routed.label)
                        }
                        routes[label] = .some(routed)
                    }
                    let target = routes[label] ?? nil
                    if let target {
                        components[0] = target.label
                        let output = outputs[target.destination]
                        output.used = true
                        try writeHeader(kind: kind, path: components.joined(separator: "/"), mode: mode, writer: output.writer)
                    }
                    switch kind {
                    case .directory:
                        _ = try residue?.match(path: path, size: nil)
                        if target != nil { stats.directories += 1 }
                    case .file:
                        let size = try readUInt(reader, bytes: 8)
                        let existing = try residue?.match(path: path, size: size)
                        defer { try? existing?.close() }
                        if let target { try writeUInt(size, bytes: 8, writer: outputs[target.destination].writer) }
                        var remaining = size
                        while remaining > 0 {
                            let piece = Int(min(remaining, UInt64(defaultChunkSize)))
                            let bytes = try reader.read(piece)
                            if let existing { try ArchiveResidue.compare(bytes, with: existing) }
                            if let target { try outputs[target.destination].writer.write(bytes) }
                            remaining -= UInt64(piece)
                        }
                        if target != nil {
                            stats.files += 1
                            stats.bytes += size
                        }
                    case .end:
                        break recordLoop
                    }
                }
                try reader.finish()
            }
            for output in outputs where output.used {
                try output.writer.write(Data([Kind.end.rawValue]))
                try output.writer.finish()
                try output.pending.handle.synchronize()
            }
        }
        for output in outputs where output.used {
            try output.pending.publish()
        }
        return stats
    }

    /// The root labels an archive holds, read and authenticated to its end (nothing is written).
    public static func labels(in archiveURL: URL, offset: UInt64 = 0, key: SymmetricKey) throws -> [String] {
        var labels: [String] = []
        _ = try transcode(sources: [TranscodeSource(url: archiveURL, offset: offset, key: key)], to: []) { _, label in
            labels.append(label)
            return nil
        }
        return labels
    }

    // MARK: Private

    /// `stamp` takes in every entry beneath `directory` (the caller gave it `directory` itself),
    /// each before anything of it is read here: its attributes, its entries, its bytes.
    private static func walk(directory: String, archivePath: String, writer: EncryptedChunkWriter, stats: inout Stats,
                             stamp: DirectoryStampBuilder) throws {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: directory)
        try writeHeader(kind: .directory, path: archivePath, mode: attributes[.posixPermissions] as? Int ?? 0o700, writer: writer)
        stats.directories += 1

        for name in try fm.contentsOfDirectory(atPath: directory).sorted() {
            let fullPath = (directory as NSString).appendingPathComponent(name)
            let childPath = archivePath + "/" + name
            do { try validateComponent(name) } catch { stats.skipped.append(childPath); continue }
            // For the stamp, first: a change made after this — before the size is read below,
            // while the bytes are read, or later — shows in a stamp taken afterwards.
            stamp.add(childPath, at: fullPath)
            // attributesOfItem uses lstat(2): symlinks are reported as links, not followed.
            let childAttributes = try fm.attributesOfItem(atPath: fullPath)
            let type = childAttributes[.type] as? FileAttributeType
            let mode = childAttributes[.posixPermissions] as? Int ?? 0o600
            switch type {
            case .typeDirectory?:
                try walk(directory: fullPath, archivePath: childPath, writer: writer, stats: &stats, stamp: stamp)
            case .typeRegular?:
                let expectedSize = (childAttributes[.size] as? NSNumber)?.uint64Value ?? 0
                try writeHeader(kind: .file, path: childPath, mode: mode, writer: writer)
                try writeUInt(expectedSize, bytes: 8, writer: writer)
                let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: fullPath))
                defer { try? input.close() }
                var remaining = expectedSize
                while remaining > 0 {
                    let piece = try input.readBlock(upToCount: Int(min(remaining, UInt64(defaultChunkSize)))) ?? Data()
                    guard !piece.isEmpty else {
                        // File shrank while being archived → the owner (WebKit) is still writing.
                        throw CoreError.io("\(childPath) changed while archiving")
                    }
                    try writer.write(piece)
                    remaining -= UInt64(piece.count)
                }
                stats.files += 1
                stats.bytes += expectedSize
            default:
                stats.skipped.append(childPath)
            }
        }
    }

    private static func writeHeader(kind: Kind, path: String, mode: Int, writer: EncryptedChunkWriter) throws {
        let pathBytes = Data(path.utf8)
        guard pathBytes.count <= Int(UInt16.max) else { throw CoreError.io("path too long: \(path)") }
        try writer.write(Data([kind.rawValue]))
        try writeUInt(UInt64(pathBytes.count), bytes: 2, writer: writer)
        try writer.write(pathBytes)
        try writeUInt(UInt64(mode & 0o777), bytes: 2, writer: writer)
    }

    private static func writeUInt(_ value: UInt64, bytes: Int, writer: EncryptedChunkWriter) throws {
        var data = Data(count: bytes)
        for i in 0..<bytes { data[i] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(bytes - 1 - i))) }
        try writer.write(data)
    }

    private static func readUInt(_ reader: EncryptedChunkReader, bytes: Int) throws -> UInt64 {
        try reader.read(bytes).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    /// Maps an archive path onto the staging directory for its root, rejecting traversal.
    private static func resolve(path: String, stagedRoot: (String) throws -> URL) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let label = components.first else { throw CoreError.unsafeArchivePath(path) }
        for component in components {
            do { try validateComponent(component) } catch { throw CoreError.unsafeArchivePath(path) }
        }
        let base = try stagedRoot(label)
        let target = components.dropFirst().reduce(base) { $0.appendingPathComponent($1) }
        return target
    }

    static func validateComponent(_ component: String) throws {
        guard !component.isEmpty, component != ".", component != "..",
              !component.contains("/"), !component.contains("\0") else {
            throw CoreError.unsafeArchivePath(component)
        }
    }
}
