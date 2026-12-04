#if os(macOS)
import Darwin
import Foundation

/// Copies a regular file into a new inode. The guest only gets its own transfer folders.
public enum VMFileTransfer {
    /// Before the guest starts, put its exchange folders on the existing automounted share,
    /// or park them outside the share when the setting is off. Renames never follow links.
    public static func configure(_ files: VMLibrary.MachineFiles, enabled: Bool) throws {
        let manager = FileManager.default
        if enabled {
            let machine = try openDirectory(files.directory)
            defer { close(machine) }
            // Guest users can have a different uid. Their writable folder stays behind this
            // private ancestor on the host, even when the VM was created with an older version.
            guard fchmod(machine, 0o700) == 0 else { throw systemError() }
        }
        for live in [files.filesToGuest, files.filesFromGuest] {
            let parked = files.transferDirectory.appendingPathComponent(live.lastPathComponent)
            if enabled {
                if try exists(parked) {
                    if try exists(live) { try parkOther(live, in: files.transferDirectory) }
                    try renameExclusive(parked, to: live)
                }
                // The guest may have replaced its transfer folder with a file or a link. Preserve
                // that entry outside the share and restore a real folder before the next boot.
                var info = stat()
                if lstat(live.path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR {
                    try manager.createDirectory(at: files.transferDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
                    try parkOther(live, in: files.transferDirectory)
                }
                if mkdir(live.path, 0o700) != 0 && errno != EEXIST { throw systemError() }
                let fd = try openDirectory(live)
                defer { close(fd) }
                guard fchmod(fd, live == files.filesToGuest ? 0o755 : 0o777) == 0 else { throw systemError() }
            } else if try exists(live) {
                try manager.createDirectory(at: files.transferDirectory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
                if try exists(parked) { try parkOther(live, in: files.transferDirectory) }
                else { try renameExclusive(live, to: parked) }
            }
        }
    }

    private static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw systemError()
    }

    private static func renameExclusive(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw systemError() }
    }

    private static func parkOther(_ source: URL, in directory: URL) throws {
        try renameExclusive(source, to: directory.appendingPathComponent(source.lastPathComponent + "-" + UUID().uuidString))
    }

    private static func openDirectory(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw systemError() }
        return fd
    }

    /// Open the guest-writable directory once so replacing it with a link cannot redirect a listing.
    public static func outgoingFiles(in directory: URL) throws -> [URL] {
        let fd = try openDirectory(directory)
        guard let listing = fdopendir(fd) else { let error = systemError(); close(fd); throw error }
        defer { closedir(listing) }
        var urls: [URL] = []
        while let entry = readdir(listing) {
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            var info = stat()
            if safeName(name), fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
               info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 {
                urls.append(directory.appendingPathComponent(name))
            }
        }
        return urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    public static func safeName(_ name: String) -> Bool {
        // Finder displays a POSIX colon as a slash. Screenshots and other real Mac files
        // can contain one; only a POSIX separator can escape the selected directory here.
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    /// The final name appears only after the copy has succeeded. An existing item is never replaced.
    @discardableResult
    public static func copy(_ source: URL, to directory: URL, name: String, fromGuest: Bool, unique: Bool = true,
                            progress: ((_ copied: Int64, _ total: Int64) throws -> Void)? = nil) throws -> URL {
        guard safeName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
        let sourceDirectory = fromGuest ? try openDirectory(source.deletingLastPathComponent()) : AT_FDCWD
        defer { if fromGuest { close(sourceDirectory) } }
        let reader = openat(sourceDirectory, fromGuest ? source.lastPathComponent : source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard reader >= 0 else { throw systemError() }
        defer { close(reader) }
        var before = stat()
        guard fstat(reader, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              !fromGuest || before.st_nlink == 1 else { throw CocoaError(.fileReadUnsupportedScheme) }
        let destinationDirectory = try openDirectory(directory)
        defer { close(destinationDirectory) }
        let temporary = ".lumen-transfer-" + UUID().uuidString
        let writer = openat(destinationDirectory, temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard writer >= 0 else { throw systemError() }
        defer { close(writer); unlinkat(destinationDirectory, temporary, 0) }
        if let progress {
            try copyBytes(reader, writer, length: before.st_size, progress: progress)
        } else {
            guard fcopyfile(reader, writer, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else { throw systemError() }
        }
        var after = stat()
        guard fstat(reader, &after) == 0, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw POSIXError(.EBUSY) }
        if fromGuest {
            let quarantine = String(format: "0081;%llx;Lumen;", Int64(Date().timeIntervalSince1970))
            guard fsetxattr(writer, "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0) == 0 else { throw systemError() }
        } else {
            // VirtioFS may present a different owner to the signed-in guest.
            guard fchmod(writer, 0o644) == 0 else { throw systemError() }
        }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for number in 1...(unique ? 9999 : 1) {
            try progress?(before.st_size, before.st_size)
            var suffix = number == 1 ? "" : " (\(number))"
            if !ext.isEmpty { suffix += "." + ext }
            var base = stem
            while !base.isEmpty && base.utf8.count + suffix.utf8.count > Int(NAME_MAX) { base.removeLast() }
            let destination = directory.appendingPathComponent(number == 1 ? name : base + suffix)
            if renameatx_np(destinationDirectory, temporary, destinationDirectory, destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0 { return destination }
            guard errno == EEXIST else { throw systemError() }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    // A bounded read lets the sender cancel a large file without closing a
    // descriptor on another thread. Never chase a growing source indefinitely.
    private static func copyBytes(_ reader: Int32, _ writer: Int32, length: Int64,
                                  progress: (Int64, Int64) throws -> Void) throws {
        var copied: Int64 = 0
        try progress(0, length)
        guard length > 0 else { return }
        let capacity = Int(min(length, 1024 * 1024))
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 1)
        defer { buffer.deallocate() }
        while copied < length {
            let count = read(reader, buffer, min(capacity, Int(length - copied)))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw count == 0 ? POSIXError(.EBUSY) : systemError() }
            var offset = 0
            while offset < count {
                let n = write(writer, buffer.advanced(by: offset), count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw n == 0 ? POSIXError(.EIO) : systemError() }
                offset += n
            }
            copied += Int64(count)
            try progress(copied, length)
        }
    }

    /// Original positions distinguish same-named files from different folders.
    /// Each item occupies 100 units. The UI shows the current item and its own
    /// percentage, so a small file never implies a large one is nearly done.
    public struct Batch: Sendable {
        public private(set) var sent = 0
        public private(set) var failed: Set<Int> = []
        public private(set) var errors: [String] = []

        public init() {}

        public mutating func send(_ source: URL, to directory: URL, name: String, progress: Progress,
                                  prepare: () throws -> Void = {}) {
            guard !progress.isCancelled else { return }
            let index = sent + failed.count
            let base = Int64(index) * 100
            do {
                try prepare()
                try VMFileTransfer.copy(source, to: directory, name: name, fromGuest: false) { copied, total in
                    if progress.isCancelled { throw CancellationError() }
                    let percent = total > 0 ? Int64(100 * Double(copied) / Double(total)) : 0
                    let units = base + min(99, percent)
                    if progress.completedUnitCount != units { progress.completedUnitCount = units }
                }
                sent += 1
            } catch is CancellationError {
                progress.cancel()
                return
            } catch {
                failed.insert(index)
                errors.append(name + " — " + error.localizedDescription)
            }
            progress.completedUnitCount = base + 100
        }
    }

    private static func systemError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
#endif
