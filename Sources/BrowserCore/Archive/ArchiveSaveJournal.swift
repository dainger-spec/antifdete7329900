#if os(macOS)
import CryptoKit
import Darwin
import Foundation

/// Local evidence for a single managed save. Never use an old record to delete,
/// install or open a profile. In particular, a valid digest says nothing about
/// whether this is the user's newest copy. Transfers do not use this protocol.
enum ArchiveSaveJournal {
    enum Finding: Equatable { case unfinished, staged(ArchiveStagingReview.Copy), published, uncertain }
    enum Stage: String, Codable, CaseIterable { case intent, writing, ready, installed }
    #if DEBUG
    @TaskLocal static var checkpoint: (@Sendable (String) throws -> Void)?
    #endif
    static func reached(_ name: String) throws {
        #if DEBUG
        try checkpoint?(name)
        #endif
    }

    private enum Kind: String, Codable { case safari = "safarihome.pbsa", web = "webdata.pbsa" }
    private static let flags = O_NOFOLLOW | O_CLOEXEC
    private static let invalid = CoreError.io("Cannot verify local archive save record")
    private static func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private struct Identity: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let birthSeconds: Int64
        let birthNanos: Int64

        init(_ s: stat) {
            device = s.st_dev
            inode = s.st_ino
            birthSeconds = Int64(s.st_birthtimespec.tv_sec)
            birthNanos = Int64(s.st_birthtimespec.tv_nsec)
        }
    }

    // A rename changes ctime. Compare identity, length, mtime and the digest
    // across that boundary. PendingArchive also checks ctime before replacing.
    private struct Stamp: Codable, Equatable {
        let id: Identity
        let bytes: Int64
        let seconds: Int64
        let nanos: Int64
        init(_ s: stat) throws {
            guard s.st_mode & S_IFMT == S_IFREG, s.st_uid == geteuid(), s.st_nlink == 1 else { throw invalid }
            id = Identity(s)
            bytes = s.st_size
            seconds = Int64(s.st_mtimespec.tv_sec)
            nanos = Int64(s.st_mtimespec.tv_nsec)
        }
    }

    private struct Record: Codable {
        let format: Int
        let profile: UUID
        let folder: Identity
        let operation: UUID
        let kind: Kind
        let previous: Stamp?
        var stage: Stage
        var file: Stamp?
        var digest: Data?
        var temporary: String { ".\(kind.rawValue).\(operation.uuidString).tmp" }
    }

    static func name(_ id: UUID) -> String { ".seal-\(id.uuidString)" }

    private static func key(_ key: SymmetricKey, _ id: UUID) -> SymmetricKey {
        key.derive(info: "local-archive-save-v1", salt: id.rawBytes)
    }

    private static func info(_ fd: Int32) throws -> stat {
        var s = stat()
        guard fstat(fd, &s) == 0 else { throw failure() }
        return s
    }

    private static func folderID(_ fd: Int32) throws -> Identity {
        let s = try info(fd)
        guard s.st_mode & S_IFMT == S_IFDIR, s.st_uid == geteuid() else { throw invalid }
        return Identity(s)
    }

    private static func stamp(_ folder: Int32, _ name: String) throws -> Stamp? {
        var s = stat()
        guard fstatat(folder, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw failure()
        }
        return try Stamp(s)
    }

    private static func sync(_ fd: Int32) throws {
        guard fsync(fd) == 0 else { throw failure() }
    }

    private static func read<T>(_ folder: Int32, _ name: String, expected: Stamp,
                                _ body: (FileHandle) throws -> T) throws -> T {
        let fd = openat(folder, name, flags | O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { throw failure() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard try Stamp(info(fd)) == expected else { throw invalid }
        let result = try body(file)
        guard try Stamp(info(fd)) == expected, try stamp(folder, name) == expected else { throw invalid }
        return result
    }

    private static func digest(_ folder: Int32, _ name: String, _ expected: Stamp) throws -> Data {
        try read(folder, name, expected: expected) { handle in
            var hash = SHA256()
            var remaining = expected.bytes
            while remaining > 0 {
                try Task.checkCancellation()
                guard let data = try handle.readBlock(upToCount: Int(min(remaining, 1 << 20))), !data.isEmpty else { throw invalid }
                hash.update(data: data)
                remaining -= Int64(data.count)
            }
            return Data(hash.finalize())
        }
    }

    // New directory per operation. Each transition adds an immutable signed
    // snapshot. A torn .part cannot overwrite the previous complete step.
    static func save<T>(to destination: URL, profile: UUID, using secret: SymmetricKey,
                        write: (FileHandle) throws -> (T, Data)) throws -> T {
        let directory = destination.deletingLastPathComponent()
        guard UUID(uuidString: directory.lastPathComponent) == profile,
              let kind = Kind(rawValue: destination.lastPathComponent) else { throw invalid }
        try SecureFile.ensureDirectory(directory)
        let folder = open(directory.path, flags | O_RDONLY | O_DIRECTORY)
        guard folder >= 0 else { throw failure() }
        defer { close(folder) }
        let op = UUID(), signingKey = key(secret, profile)
        var record = Record(format: 1, profile: profile, folder: try folderID(folder), operation: op,
                            kind: kind, previous: try stamp(folder, kind.rawValue), stage: .intent)
        guard mkdirat(folder, name(op), 0o700) == 0 else { throw failure() }
        let journal = openat(folder, name(op), flags | O_RDONLY | O_DIRECTORY)
        guard journal >= 0 else { throw failure() }
        defer { close(journal) }
        let owned = try folderID(journal)
        try sync(folder)
        var written: [String: Stamp] = [:]
        func advance(_ stage: Stage) throws {
            record.stage = stage
            let bytes = try JSONEncoder().encode(record)
            let mac = Data(HMAC<SHA256>.authenticationCode(for: bytes, using: signingKey))
            let fd = openat(journal, "next", flags | O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw failure() }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            try file.write(contentsOf: mac + bytes)
            try file.synchronize()
            let own = try Stamp(info(fd))
            guard try stamp(journal, "next") == own else { throw invalid }
            guard renameatx_np(journal, "next", journal, stage.rawValue, UInt32(RENAME_EXCL)) == 0 else { throw failure() }
            written[stage.rawValue] = own
            try sync(journal)
            try reached(stage.rawValue)
        }
        func retire() {
            // Only retire this live writer's records. On any doubt the review is
            // read-only. Remove oldest first so the latest snapshot survives a stop.
            for stage in Stage.allCases {
                guard let own = written[stage.rawValue] else { continue }
                guard (try? stamp(journal, stage.rawValue)) == own,
                      unlinkat(journal, stage.rawValue, 0) == 0 else { return }
            }
            var named = stat()
            if fstatat(folder, name(op), &named, AT_SYMLINK_NOFOLLOW) == 0, Identity(named) == owned {
                _ = unlinkat(folder, name(op), AT_REMOVEDIR)
            }
        }

        // If normal error handling discarded an incomplete stream, there is
        // nothing to recover. Keep all evidence on conflict or after rename.
        var renamed = false
        defer {
            if !renamed, (try? (stamp(folder, record.temporary) == nil && stamp(folder, kind.rawValue) == record.previous)) == true {
                retire()
            }
        }
        try advance(.intent)
        let pending = try SecureFile.PendingArchive(beside: destination, operation: op)
        let first = try Stamp(info(pending.handle.fileDescriptor))
        guard try stamp(folder, record.temporary) == first, try stamp(folder, kind.rawValue) == record.previous else { throw invalid }
        record.file = first
        try sync(folder)
        try advance(.writing)
        let (result, expected) = try write(pending.handle)
        try reached("streamed")
        try pending.handle.synchronize()
        let complete = try Stamp(info(pending.handle.fileDescriptor))
        record.file = complete
        guard try digest(folder, record.temporary, complete) == expected else { throw invalid }
        record.digest = expected
        try advance(.ready)
        guard try stamp(folder, record.temporary) == complete else { throw invalid }
        try pending.publish()
        renamed = true
        try reached("renamed")
        try sync(folder)
        guard try stamp(folder, kind.rawValue) == complete else { throw invalid }
        try advance(.installed)

        guard try stamp(folder, kind.rawValue) == complete else { throw invalid }
        retire()
        return result
    }

    static func inspect(folder: Int32, profile: UUID, operation: UUID, using secret: SymmetricKey) throws -> Finding {
        let journal = openat(folder, name(operation), flags | O_RDONLY | O_DIRECTORY)
        guard journal >= 0 else { throw failure() }
        defer { close(journal) }
        _ = try folderID(journal)
        for stage in Stage.allCases.reversed() {
            guard let version = try stamp(journal, stage.rawValue) else { continue }
            guard (33...8192).contains(version.bytes) else { return .uncertain }
            let bytes = try read(journal, stage.rawValue, expected: version) { try $0.readBlock(upToCount: 8193) ?? Data() }
            guard bytes.count == version.bytes else { return .uncertain }
            let payload = Data(bytes.dropFirst(32))
            guard HMAC<SHA256>.isValidAuthenticationCode(bytes.prefix(32), authenticating: payload, using: key(secret, profile)) else { return .uncertain }
            let record = try JSONDecoder().decode(Record.self, from: payload)
            guard record.format == 1, record.operation == operation, record.profile == profile,
                  record.folder == (try folderID(folder)), record.stage == stage else { return .uncertain }
            let main = try stamp(folder, record.kind.rawValue), temp = try stamp(folder, record.temporary)
            switch stage {
            case .intent:
                return main == record.previous && temp == nil ? .unfinished : .uncertain
            case .writing:
                return main == record.previous && temp != nil && temp?.id == record.file?.id ? .unfinished : .uncertain
            case .ready, .installed:
                guard let file = record.file, let hash = record.digest else { return .uncertain }
                // Hashing a large archive takes time. Check both names and the signed
                // record again before reporting a result, including on a live inventory.
                let staged = stage == .ready && main == record.previous && temp == file
                guard staged || (temp == nil && main == file) else { return .uncertain }
                let source = staged ? record.temporary : record.kind.rawValue
                guard try digest(folder, source, file) == hash else { return .uncertain }
                try reached("reviewed")
                var current = stat()
                guard fstatat(folder, name(operation), &current, AT_SYMLINK_NOFOLLOW) == 0,
                      Identity(current) == (try folderID(journal)),
                      try stamp(journal, stage.rawValue) == version,
                      try stamp(folder, record.kind.rawValue) == main,
                      try stamp(folder, record.temporary) == temp else { return .uncertain }
                guard staged else { return .published }
                let date = Date(timeIntervalSince1970: Double(file.seconds) + Double(file.nanos) / 1e9)
                return .staged(.init(id: operation, profile: profile, safari: record.kind == .safari,
                                     modified: date, bytes: file.bytes, recordID: Data(SHA256.hash(data: bytes))))
                return .uncertain
            }
        }
        return .uncertain
    }
}
#endif
