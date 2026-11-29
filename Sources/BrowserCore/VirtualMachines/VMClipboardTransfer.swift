import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A single, explicitly offered UTF-8 string for this machine. The host stages it privately, then
/// renames it into this guest’s share. No guest-provided path is ever opened for writing.
public struct VMClipboardTransfer {
    public static let maximumBytes = 64 * 1024
    public enum Failure: Error { case empty, tooLarge, changed }

    private let offer: URL
    private let staging: URL
    private let receipt: URL

    public init(files: VMLibrary.MachineFiles) {
        offer = files.share.appendingPathComponent("lumen-clipboard")
        staging = files.directory.appendingPathComponent(".lumen-clipboard-next")
        receipt = files.share.appendingPathComponent("lumen-clipboard-receipt")
    }

    /// Also run before the guest can start or resume, including after a helper crash.
    public func discard() throws {
        for url in [offer, staging] {
            if unlink(url.path) == 0 { continue }
            let error = errno
            if error == ENOENT { continue }
            // A guest-created directory at the offer name contains no transferable text.
            // Leave its contents alone and allow the machine to start.
            if url == offer {
                var entry = stat()
                if lstat(url.path, &entry) == 0 && entry.st_mode & S_IFMT == S_IFDIR { continue }
            }
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
    }

    /// A pasteboard provider may change even while it is supplying the selected text.
    public static func selectedText(at selection: Int, changeCount: () -> Int, read: () -> String?) throws -> String {
        guard changeCount() == selection else { throw Failure.changed }
        let value = read()
        guard changeCount() == selection else { throw Failure.changed }
        guard let value, !value.isEmpty else { throw Failure.empty }
        return value
    }

    public func send(_ text: String) throws -> UUID {
        guard !text.isEmpty else { throw Failure.empty }
        guard text.utf8.count <= Self.maximumBytes else { throw Failure.tooLarge }
        let id = UUID()
        let fd = open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { unlink(staging.path) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: Data((id.uuidString + "\n" + text).utf8))
        try file.close()
        guard rename(staging.path, offer.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return id
    }

    public func acknowledged(_ id: UUID) -> Bool {
        guard case .success(let received) = VMShareFile.read(receipt, maximumBytes: 36) else { return false }
        return received == id.uuidString
    }
}
