import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A single UTF-8 string for this machine. The host stages it privately, then
/// renames it into this guest’s share. No guest-provided path is ever opened for writing.
public struct VMClipboardTransfer: Sendable {
    public static let maximumBytes = 64 * 1024
    public enum Failure: Error { case empty, tooLarge, changed }

    private let offer: URL
    private let staging: URL
    private let receipt: URL
    private let guestOffer: URL
    private let sessionFile: URL
    private let directory: URL

    public init(files: VMLibrary.MachineFiles) {
        directory = files.directory
        guestOffer = files.share.appendingPathComponent("lumen-clipboard-from-guest")
        sessionFile = files.share.appendingPathComponent("lumen-clipboard-session")
        offer = files.share.appendingPathComponent("lumen-clipboard")
        staging = files.directory.appendingPathComponent(".lumen-clipboard-next")
        receipt = files.share.appendingPathComponent("lumen-clipboard-receipt")
    }

    /// Also run before the guest can start or resume, including after a helper crash.
    public func discard() throws {
        for url in [sessionFile, guestOffer, offer, staging] {
            try remove(url)
        }
    }

    fileprivate func discardHostOffer() throws {
        try remove(offer)
        try remove(staging)
    }

    private func remove(_ url: URL) throws {
        if unlink(url.path) == 0 { return }
        let error = errno
        if error == ENOENT { return }
        // A guest-created directory at the offer name contains no transferable text.
        // Leave its contents alone and allow the machine to start.
        if url != staging {
            var entry = stat()
            if lstat(url.path, &entry) == 0 && entry.st_mode & S_IFMT == S_IFDIR { return }
        }
        throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
    }

    public func enableGuestCopies(session: UUID) throws {
        try VMShareFile.write(Data(session.uuidString.utf8), to: sessionFile, stagingIn: directory)
    }

    /// Take one complete offer before reading it. A concurrent copy stays at the original
    /// name for the next poll. A directory cannot replace the regular staging file.
    public func takeGuestCopy(session: UUID) -> String? {
        guard VMShareFile.isRegularFile(guestOffer) else { return nil }
        let claimed = directory.appendingPathComponent(".lumen-clipboard-read-" + UUID().uuidString)
        let fd = open(claimed.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        close(fd)
        defer { unlink(claimed.path) }
        guard rename(guestOffer.path, claimed.path) == 0,
              case .success(let message) = VMShareFile.read(claimed, maximumBytes: Self.maximumBytes + 37),
              message.hasPrefix(session.uuidString + "\n") else { return nil }
        let bytes = message.utf8.dropFirst(37)
        guard !bytes.isEmpty else { return nil }
        return String(decoding: bytes, as: UTF8.self)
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

/// One host pasteboard revision replaces the previous offer, even when the guest is slow.
/// A receipt or a deadline removes the plaintext; later guest-local copies remain untouched.
public struct VMClipboardSync {
    private let transfer: VMClipboardTransfer
    private var lastChange: Int?
    private var pending: (id: UUID, deadline: TimeInterval)?
    private var expiredChange: Int?

    public var pendingID: UUID? { pending?.id }

    public init(transfer: VMClipboardTransfer) { self.transfer = transfer }

    public func needsText(at change: Int) -> Bool { change != lastChange }

    public mutating func retireOffer(for change: Int, now: TimeInterval) throws {
        guard let pending else { return }
        let delivered = transfer.acknowledged(pending.id)
        guard change != lastChange || now >= pending.deadline || delivered else { return }
        try transfer.discardHostOffer()
        self.pending = nil
        expiredChange = change == lastChange && !delivered ? change : nil
    }

    /// Only an explicit paste retries expired text. Polling must not keep publishing it.
    public mutating func retryExpiredOffer(at change: Int) {
        if expiredChange == change { lastChange = nil; expiredChange = nil }
    }

    public mutating func copy(at change: Int, now: TimeInterval, changeCount: () -> Int,
                              read: () -> String?) throws {
        guard needsText(at: change) else { return }
        do {
            let value = try VMClipboardTransfer.selectedText(at: change, changeCount: changeCount, read: read)
            pending = (try transfer.send(value), now + 10)
        } catch VMClipboardTransfer.Failure.changed {
            return
        } catch VMClipboardTransfer.Failure.empty {
            // Unsupported pasteboard contents leave the guest's own clipboard alone.
        } catch VMClipboardTransfer.Failure.tooLarge {
            // Do not keep fetching the same oversize item on every poll.
        }
        expiredChange = nil
        lastChange = change
    }
}
