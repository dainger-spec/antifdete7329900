#if os(macOS)
import Darwin
import Foundation

/// A local inventory, never a recovery decision. A matching name can belong to
/// an active writer, a partial archive or an unrelated file. Never read its
/// contents on name alone. An unlocked repository can additionally verify
/// signed save records. Neither mode changes anything.
public struct ArchiveStagingReview: Sendable {
    public private(set) var profiles: Set<UUID> = []
    public private(set) var count = 0
    public private(set) var incomplete = false

    public private(set) var journalProfiles: Set<UUID> = []
    public private(set) var unfinished = 0
    /// Only complete files that still agree with the signed record and the
    /// original destination. Never rank them by date or infer which to install.
    public struct Copy: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let profile: UUID
        public let safari: Bool
        public let modified: Date
        public let bytes: Int64
        let recordID: Data
    }

    public enum Verification: Sendable { case matched, busy, unavailable }
    public private(set) var copies: [Copy] = []
    public var staged: Int { copies.count }
    public private(set) var published = 0
    public private(set) var uncertain = 0
    public var operations: Int { unfinished + staged + published + uncertain }

    public static func inspect(_ profilesDirectory: URL) -> Self {
        inspect(profilesDirectory, repository: nil)
    }

    public static func inspect(_ repository: ProfileRepository) -> Self {
        inspect(repository.profilesDirectory, repository: repository)
    }

    private static func inspect(_ profilesDirectory: URL, repository: ProfileRepository?) -> Self {
        var result = Self()
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(profilesDirectory.path, flags)
        guard root >= 0 else {
            result.incomplete = errno != ENOENT
            return result
        }
        // Include unlisted folders. Hold both directories open so a renamed
        // folder or a link cannot redirect a later lookup to another tree.
        let complete = enumerate(root) { name in
            guard let id = UUID(uuidString: name) else { return }
            let folder = openat(root, name, flags)
            guard folder >= 0 else { result.incomplete = true; return }
            let listed = enumerate(folder) { file in
                if let repository, file.hasPrefix(".seal-") {
                    result.journalProfiles.insert(id)
                    guard let operation = UUID(uuidString: String(file.dropFirst(6))),
                          file == ArchiveSaveJournal.name(operation) else { result.uncertain += 1; return }
                    do {
                        let finding = try ArchiveSaveJournal.inspect(folder: folder, profile: id, operation: operation,
                                                                     using: repository.profileKey(for: id))
                        switch finding {
                        case .unfinished: result.unfinished += 1
                        case .staged(let copy): result.copies.append(copy)
                        case .published: result.published += 1
                        case .uncertain: result.uncertain += 1
                        }
                    } catch {
                        result.uncertain += 1
                    }
                    return
                }
                guard matchesArchiveName(file) else { return }
                var info = stat()
                guard fstatat(folder, file, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
                    result.incomplete = true
                    return
                }
                result.count += 1
                result.profiles.insert(id)
            }
            if !listed { result.incomplete = true }
        }
        if !complete { result.incomplete = true }
        result.copies.sort {
            if $0.profile != $1.profile { return $0.profile.uuidString < $1.profile.uuidString }
            if $0.safari != $1.safari { return $0.safari }
            return $0.id.uuidString < $1.id.uuidString
        }
        return result
    }

    /// Reopen the selected operation, never a path from the interface. Hold the
    /// same directory, helper and restore locks as the writers. A shared lock
    /// suffices for a read. Never create a missing lock or run restore cleanup.
    /// This result describes only this check and cannot authorise a later write.
    public static func verify(_ copy: Copy, in repository: ProfileRepository) -> Verification {
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        let root = open(repository.profilesDirectory.path, flags | O_DIRECTORY)
        guard root >= 0 else { return .unavailable }
        defer { close(root) }
        let folder = openat(root, copy.profile.uuidString, flags | O_DIRECTORY)
        guard folder >= 0 else { return .unavailable }
        defer { close(folder) }
        var held: [String: Int32] = [:]
        defer { for fd in held.values { close(fd) } }
        let locks = [("home.lock", false), (repository.restorePointsDirectory(for: copy.profile).lastPathComponent, true)]
        do {
            try sharedLock(folder)
            for (name, directory) in locks {
                let fd = openat(folder, name, flags | (directory ? O_DIRECTORY : 0))
                if fd < 0 && errno == ENOENT { continue }
                guard fd >= 0 else { return .unavailable }
                held[name] = fd
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
                      directory || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1) else { return .unavailable }
                try sharedLock(fd)
            }
            try Task.checkCancellation()
            let finding = try ArchiveSaveJournal.inspect(folder: folder, profile: copy.profile, operation: copy.id,
                                                         using: repository.profileKey(for: copy.profile))
            guard finding == .staged(copy) else { return .unavailable }
            // A renamed directory or a newly created helper lock invalidates the snapshot.
            var path = stat()
            guard lstat(repository.profilesDirectory.path, &path) == 0, same(root, path),
                  fstatat(root, copy.profile.uuidString, &path, AT_SYMLINK_NOFOLLOW) == 0, same(folder, path)
            else { return .unavailable }
            for (name, _) in locks {
                let found = fstatat(folder, name, &path, AT_SYMLINK_NOFOLLOW) == 0
                if let fd = held[name] {
                    guard found, same(fd, path) else { return .unavailable }
                } else if found || errno != ENOENT { return .unavailable }
            }
            try Task.checkCancellation()
            return .matched
        } catch let error as POSIXError where error.code == .EWOULDBLOCK {
            return .busy
        } catch {
            return .unavailable
        }
    }

    private static func sharedLock(_ fd: Int32) throws {
        while flock(fd, LOCK_SH | LOCK_NB) != 0 {
            let code = errno
            if code != EINTR { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }
    }

    private static func same(_ fd: Int32, _ path: stat) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_dev == path.st_dev && info.st_ino == path.st_ino
    }

    private static func matchesArchiveName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 5 && parts[0].isEmpty && (parts[1] == "webdata" || parts[1] == "safarihome")
            && parts[2] == "pbsa" && UUID(uuidString: String(parts[3])) != nil && parts[4] == "tmp"
    }

    /// Consumes the descriptor. Distinguish end of directory from a failed read.
    private static func enumerate(_ fd: Int32, visit: (String) -> Void) -> Bool {
        guard let listing = fdopendir(fd) else { close(fd); return false }
        defer { closedir(listing) }
        while !Task.isCancelled {
            errno = 0
            guard let entry = readdir(listing) else { return errno == 0 }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            visit(name)
        }
        return false
    }
}
#endif
