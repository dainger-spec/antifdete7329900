import Darwin
import Foundation

/// The manager holds the profile directory from preparation through the final seal. The helper
/// holds the existing home.lock while it runs, so it remains visible to a restarted manager.
final class SafariHomeAccess {
    private let directory: FileHandle
    private var homeLock: FileHandle?

    private init(directory: FileHandle, homeLock: FileHandle) {
        self.directory = directory
        self.homeLock = homeLock
    }

    static func claim(_ folder: URL) throws -> SafariHomeAccess? {
        guard let directory = try lock(folder, flags: O_RDONLY | O_DIRECTORY),
              let home = try claimHome(in: folder) else { return nil }
        return SafariHomeAccess(directory: directory, homeLock: home)
    }

    static func claimHome(in folder: URL) throws -> FileHandle? {
        try lock(folder.appendingPathComponent("home.lock"), flags: O_RDWR | O_CREAT)
    }

    static func isBusy(_ folder: URL) -> Bool {
        do {
            guard let directory = try lock(folder, flags: O_RDONLY | O_DIRECTORY) else { return true }
            defer { withExtendedLifetime(directory) {} }
            return try lock(folder.appendingPathComponent("home.lock"), flags: O_RDWR) == nil
        } catch let error as POSIXError where error.code == .ENOENT {
            return false
        } catch {
            return true
        }
    }

    /// Only immediately before spawning the helper. Competing managers still need the directory.
    func handOffToChild() { homeLock = nil }

    func reclaimHome(in folder: URL) throws {
        guard let handle = try Self.claimHome(in: folder) else { throw POSIXError(.EBUSY) }
        homeLock = handle
    }

    private static func lock(_ url: URL, flags: Int32) throws -> FileHandle? {
        let fd = open(url.path, flags | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        var opened = stat(), current = stat()
        guard fstat(fd, &opened) == 0, lstat(url.path, &current) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else { throw POSIXError(.ESTALE) }
        if flags & O_DIRECTORY == 0, opened.st_mode & S_IFMT != S_IFREG { throw POSIXError(.EINVAL) }
        return handle
    }
}
