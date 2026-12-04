#if canImport(Darwin)
import Darwin
import Foundation

/// Keeps the directory inode locked until this owner releases it or the process exits.
public final class VMMachineAccess {
    private let descriptor: Int32

    public init(directory: URL, shared: Bool = false) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(fd, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            if code == EWOULDBLOCK { throw VMFailure(.inUse, "Another Lumen process is using this machine.") }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        // An exclusive deletion may have unlinked the directory between open and flock.
        var current = stat(), locked = stat()
        guard fstat(fd, &locked) == 0, stat(directory.path, &current) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard current.st_dev == locked.st_dev, current.st_ino == locked.st_ino else {
            close(fd)
            throw POSIXError(.ESTALE)
        }
        descriptor = fd
    }

    public static func claimIfPresent(_ directory: URL) throws -> VMMachineAccess? {
        do { return try VMMachineAccess(directory: directory) }
        catch let error as POSIXError where error.code == .ENOENT { return nil }
    }

    deinit { close(descriptor) }
}

extension VMLibrary.MachineFiles {
    public func claim() throws -> VMMachineAccess { try VMMachineAccess(directory: directory) }

    /// After an interrupted save the framework can still hold the images
    /// even though the previous helper has released the directory. Probe
    /// under our directory lock, before changing any guest or sleep files.
    /// Virtualization takes its own locks when starting the machine.
    public func storageAvailable() throws -> Bool {
        for file in [auxiliaryStorage, disk] {
            let fd = open(file.path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                if code == EINTR { continue }
                if code == EWOULDBLOCK { return false }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }
        return true
    }

    @discardableResult
    public func prepareDisk(baseDirectory: URL?, newIdentity: () -> Data) throws -> VMMachineAccess {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let access = try claim()
        guard !isComplete else { return access }
        if manager.fileExists(atPath: disk.path) {
            throw VMFailure(.files, "This machine has an existing disk but is missing firmware or identity files. Restore its metadata before starting it.")
        }
        guard let baseDirectory else {
            throw VMFailure(.noBase, "This machine has no disk, and no base system to make it from.")
        }
        let base = VMLibrary.MachineFiles(directory: baseDirectory)
        guard manager.fileExists(atPath: baseDirectory.path) else {
            throw VMFailure(.noBase, "The base system is not installed.")
        }
        let baseAccess = try VMMachineAccess(directory: baseDirectory, shared: true)
        defer { withExtendedLifetime(baseAccess) {} }
        guard base.isComplete else {
            throw VMFailure(.noBase, "The base system is not installed.")
        }
        try manager.createDirectory(at: share, withIntermediateDirectories: true)
        // What a clone that stopped part-way left.
        let made = [auxiliaryStorage, hardwareModel, machineIdentifier]
        for url in made { try? manager.removeItem(at: url) }
        let cloning = directory.appendingPathComponent("disk.img.cloning")
        try? manager.removeItem(at: cloning)
        do {
            if clonefile(base.disk.path, cloning.path, 0) != 0 {
                let code = errno
                guard code == ENOTSUP || code == EXDEV else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                }
                // A volume without copy-on-write support needs a whole copy.
                try manager.copyItem(at: base.disk, to: cloning)
            }
            try manager.copyItem(at: base.auxiliaryStorage, to: auxiliaryStorage)
            try manager.copyItem(at: base.hardwareModel, to: hardwareModel)
            try newIdentity().write(to: machineIdentifier, options: .atomic)
            // Publish the complete disk only after all its companion files exist.
            try manager.moveItem(at: cloning, to: disk)
        } catch {
            // A copy that stopped part-way — a full disk, above all — is gigabytes of nothing: gone
            // now, not left on the full disk until the machine's next start.
            for url in [cloning] + made { try? manager.removeItem(at: url) }
            throw error
        }
        return access
    }
}
#endif
