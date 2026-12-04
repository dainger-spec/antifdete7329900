import Foundation

extension FileHandle {
    /// Foundation on Darwin can retain each temporary read buffer until the
    /// surrounding autorelease pool drains. Bound that lifetime to one read,
    /// including when a large archive runs entirely in one background task.
    func readBlock(upToCount count: Int) throws -> Data? {
        #if canImport(ObjectiveC)
        return try autoreleasepool { try read(upToCount: count) }
        #else
        return try read(upToCount: count)
        #endif
    }
}

/// Small-file persistence helpers: atomic replace, owner-only permissions.
public enum SecureFile {
    // Serialize only publication and the check immediately preceding it. The sync
    // engine never holds this lock across network requests, encryption or fsync.
    private static let publication = NSRecursiveLock()

    /// A different local edit won the race. Leave it in place for the next comparison.
    struct Changed: Error {}

    /// Local writers publish by replacement. The inode distinguishes two same-sized
    /// edits, including within one clock tick. Also notice in-place edits by other tools.
    private struct Version: Equatable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let seconds: Int64
        let nanos: Int64

        static func read(_ url: URL) throws -> Version? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                let code = errno
                if code == ENOENT { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            #if canImport(Darwin)
            let changed = info.st_ctimespec
            #else
            let changed = info.st_ctim
            #endif
            return Version(device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(info.st_ino),
                           size: Int64(info.st_size), seconds: Int64(changed.tv_sec), nanos: Int64(changed.tv_nsec))
        }
    }

    /// Owned by one exchange. Absence is a version too: a file created while the
    /// download was outstanding must not be replaced by that download.
    final class Observation {
        let url: URL
        private var expected: Version?

        init(_ url: URL) throws {
            self.url = url
            expected = try Version.read(url)
        }

        func status() throws -> (exists: Bool, unchanged: Bool) {
            let current = try Version.read(url)
            return (current != nil, current == expected)
        }

        func requireUnchanged() throws {
            guard try status().unchanged else { throw Changed() }
        }

        /// Only remove the file that the caller checked. Another writer may
        /// have replaced it while its format was being read.
        func removeIfPresent() throws {
            publication.lock()
            defer { publication.unlock() }
            if let current = try Version.read(url) {
                guard current == expected else { throw Changed() }
                if unlink(url.path) != 0 {
                    let code = errno
                    guard code == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                }
            }
            expected = nil
        }

        @discardableResult
        func write(_ data: Data, keepingUnreadable: Bool = false) throws -> URL? {
            try requireUnchanged()
            let temp = try writeTemporary(data, beside: url)
            #if DEBUG
            observeWrite?(url, .prepared)
            #endif
            publication.lock()
            defer { publication.unlock() }
            let aside: URL?
            do {
                try requireUnchanged()
                aside = keepingUnreadable ? try moveAside(url, suffix: "unreadable") : nil
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw error
            }
            try replace(url, with: temp)
            guard let installed = try Version.read(url) else { throw Changed() }
            expected = installed
            #if DEBUG
            observeWrite?(url, .replaced)
            #endif
            return aside
        }
    }

    #if DEBUG
    // Let a child test process stop on either side of the real rename, scoped
    // to that task. Reopening runs in a separate process with no observer.
    enum WriteStep: Sendable { case prepared, replaced }
    @TaskLocal static var observeWrite: (@Sendable (URL, WriteStep) -> Void)?
    #endif

    /// Writes `data` atomically (temp file + rename) with mode 0600.
    public static func write(_ data: Data, to url: URL) throws {
        let temporary = try writeTemporary(data, beside: url)
        #if DEBUG
        observeWrite?(url, .prepared)
        #endif
        try replace(url, with: temporary)
        #if DEBUG
        observeWrite?(url, .replaced)
        #endif
    }

    /// Writes `data` to `url` only if nothing is there yet, atomically: the file appears complete
    /// or not at all, and an existing file is never replaced — there is no window between
    /// "checked" and "written". Returns false if `url` already exists.
    @discardableResult
    public static func createNew(_ data: Data, at url: URL) throws -> Bool {
        let temp = try writeTemporary(data, beside: url)
        publication.lock()
        defer { publication.unlock() }
        var result: Int32
        #if canImport(Darwin)
        result = renamex_np(temp.path, url.path, UInt32(RENAME_EXCL))
        if result != 0, errno == ENOTSUP || errno == EINVAL { // file system without RENAME_EXCL
            result = linkExclusively(temp, url)
        }
        #else
        result = linkExclusively(temp, url)
        #endif
        let code = errno
        if result != 0 {
            try? FileManager.default.removeItem(at: temp)
            if code == EEXIST { return false }
            throw CoreError.io("create \(url.lastPathComponent) failed: errno \(code)")
        }
        return true
    }

    /// link(2) fails with EEXIST instead of replacing; the temp name is removed afterwards.
    private static func linkExclusively(_ temp: URL, _ url: URL) -> Int32 {
        let result = link(temp.path, url.path)
        if result == 0 { unlink(temp.path) }
        return result
    }

    private static func writeTemporary(_ data: Data, beside url: URL) throws -> URL {
        let directory = url.deletingLastPathComponent()
        try ensureDirectory(directory)
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        // Keep the OS reason even when there is no room to create the temporary file.
        let descriptor = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOSPC || code == EDQUOT { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .ENOSPC) }
            throw CoreError.io("cannot create \(temp.path)")
        }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: temp)
            if StorageSpace.exhausted(by: error) { throw error }
            throw CoreError.io("write \(url.lastPathComponent): \(error)")
        }
        return temp
    }

    /// Writes `data` over the file at `url` in place — no temp file beside it — readable by its
    /// owner alone (0600) from the first byte on, a file that was there before included. For a
    /// file the user chose in a save panel: the App Sandbox lets the app write that one file and
    /// nothing next to it. A symbolic link at `url` is refused, not followed.
    public static func writeOwnerOnly(_ data: Data, over url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CoreError.io("open \(url.lastPathComponent) failed: errno \(errno)") }
        defer { _ = close(descriptor) }
        // A file that was there keeps its mode through O_CREAT: made owner-only before the data.
        guard fchmod(descriptor, 0o600) == 0 else { throw CoreError.io("chmod \(url.lastPathComponent) failed: errno \(errno)") }
        do {
            try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: data)
        } catch {
            throw CoreError.io("write \(url.lastPathComponent): \(error)")
        }
    }

    public static func read(_ url: URL) throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw CoreError.io("read \(url.lastPathComponent): \(error)")
        }
    }

    /// Moves the file at `url` aside, next to it — `<name>.<suffix>`, then `<name>.<suffix>-2`, … —
    /// never over a file there already. For a file that could not be read: it is never deleted
    /// and never written over (docs/DESTRUCTIVE_PATHS.md), only moved out of the way of a readable
    /// one. Returns where it went.
    @discardableResult
    public static func moveAside(_ url: URL, suffix: String) throws -> URL {
        publication.lock()
        defer { publication.unlock() }
        var aside = url.appendingPathExtension(suffix)
        var next = 2
        while FileManager.default.fileExists(atPath: aside.path) {
            aside = url.appendingPathExtension("\(suffix)-\(next)")
            next += 1
        }
        try FileManager.default.moveItem(at: url, to: aside)
        return aside
    }

    /// Writes `data` beside the file at `url` — `<name>.<suffix>`, then `<name>.<suffix>-2`, … —
    /// never over a file there already. Returns where it went.
    @discardableResult
    public static func writeBeside(_ data: Data, of url: URL, suffix: String) throws -> URL {
        var beside = url.appendingPathExtension(suffix)
        var next = 2
        while try !createNew(data, at: beside) {
            beside = url.appendingPathExtension("\(suffix)-\(next)")
            next += 1
        }
        return beside
    }

    /// Atomically moves `source` over `destination` (rename(2) on the same volume).
    public static func replace(_ destination: URL, with source: URL) throws {
        publication.lock()
        defer { publication.unlock() }
        if rename(source.path, destination.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: source)
            throw CoreError.io("rename to \(destination.lastPathComponent) failed: errno \(code)")
        }
    }

    /// Creates a directory (and parents) with mode 0700.
    public static func ensureDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw CoreError.io("\(url.path) is not a directory") }
            return
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            if StorageSpace.exhausted(by: error) { throw error }
            throw CoreError.io("mkdir \(url.path): \(error)")
        }
    }
}

extension SecureFile {
    /// One archive writer owns one descriptor until publication or cancellation.
    /// Keep the descriptor open so the inode cannot be reused during cleanup.
    /// Callers still hold their usual profile locks across the whole operation.
    final class PendingArchive {
        let url: URL
        let handle: FileHandle
        private let destination: URL
        private let original: Version?
        private var finished = false

        init(beside destination: URL, operation: UUID = UUID()) throws {
            self.destination = destination
            original = try Version.read(destination)
            let directory = destination.deletingLastPathComponent()
            try SecureFile.ensureDirectory(directory)
            url = directory.appendingPathComponent(".\(destination.lastPathComponent).\(operation.uuidString).tmp")
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        private var ownsTemporaryFile: Bool {
            var opened = stat(), named = stat()
            return fstat(handle.fileDescriptor, &opened) == 0 && lstat(url.path, &named) == 0
                && named.st_mode & S_IFMT == S_IFREG && named.st_uid == geteuid() && named.st_nlink == 1
                && named.st_dev == opened.st_dev && named.st_ino == opened.st_ino
        }

        /// Call only after the complete encrypted stream has been synchronised.
        /// If another writer won, leave both completed copies for reconciliation.
        func publish() throws {
            publication.lock()
            defer { publication.unlock() }
            guard !finished, ownsTemporaryFile else { throw CoreError.io("archive staging file changed") }
            guard try Version.read(destination) == original else {
                finished = true
                throw CoreError.io("archive destination changed during save")
            }
            guard rename(url.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            finished = true
        }

        deinit {
            publication.lock()
            if !finished && ownsTemporaryFile { _ = unlink(url.path) }
            publication.unlock()
            try? handle.close()
        }
    }
}
