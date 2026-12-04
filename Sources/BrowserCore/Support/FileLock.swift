import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// An advisory lock on a file, shared by every process that takes it (`flock(2)` on
/// `<file>.lock`, created owner-only beside it).
///
/// A profile's files can be open in two processes at once: the manager's (the password window, the
/// profile list) and the profile's own (`--profile-session`), each holding what it read in memory.
/// A read-modify-write done under this lock, after reading the file again, cannot lose the other
/// process's change in between.
public enum FileLock {
    public static func withExclusiveLock<T>(on url: URL, _ body: () throws -> T) throws -> T {
        try withExclusiveLock(on: url, ifBusy: nil, body)
    }

    static func withExclusiveLock<T>(on url: URL, ifBusy: Error?, _ body: () throws -> T) throws -> T {
        let lockURL = url.appendingPathExtension("lock")
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(lockURL.path, O_RDWR | O_CREAT, 0o600)
        guard descriptor >= 0 else { throw CoreError.io("cannot open \(lockURL.lastPathComponent): errno \(errno)") }
        defer { close(descriptor) }
        let operation = ifBusy == nil ? LOCK_EX : LOCK_EX | LOCK_NB
        while flock(descriptor, operation) != 0 {
            if errno == EWOULDBLOCK, let ifBusy { throw ifBusy }
            guard errno == EINTR else { throw CoreError.io("cannot lock \(lockURL.lastPathComponent): errno \(errno)") }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    public struct FolderBusy: LocalizedError {
        public var errorDescription: String? { "The sync folder is busy. Try again in a moment." }
    }

    #if DEBUG
    @TaskLocal static var waitingForFolder: (@Sendable () -> Void)?
    #endif

    /// Coordinate independent clients of one mounted folder. Leave the lock file
    /// in place so waiters and new arrivals always lock the same inode. Never block
    /// a Swift executor waiting for a peer or suspend while holding the lock.
    static func withFolderWriteLock<T>(in directory: URL, timeout: Duration = .seconds(5),
                                       _ body: () throws -> T) async throws -> T {
        try Task.checkCancellation()
        try SecureFile.ensureDirectory(directory)
        let url = directory.appendingPathComponent(".lumen-sync.lock")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CoreError.io("cannot open sync folder lock: errno \(errno)") }
        defer { close(descriptor) }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EAGAIN || code == EINTR else {
                throw CoreError.io("cannot lock sync folder: errno \(code)")
            }
            guard ContinuousClock.now < deadline else { throw FolderBusy() }
            #if DEBUG
            waitingForFolder?()
            #endif
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        defer { flock(descriptor, LOCK_UN) }
        try Task.checkCancellation()
        return try body()
    }

    /// What identifies the file's current contents: its inode (an atomic replace makes a new one),
    /// size and modification time. nil when there is no file.
    public static func stamp(of url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        return "\(inode)-\(size)-\(modified)"
    }
}
