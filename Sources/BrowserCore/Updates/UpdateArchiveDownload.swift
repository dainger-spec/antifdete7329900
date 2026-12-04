#if os(macOS)
import Darwin
import Foundation

/// A single download. A partial belongs to the digest in the signed feed. It is
/// never an installable archive, even after a crash with all bytes on disk.
public final class UpdateArchiveDownload: @unchecked Sendable {
    public enum Failure: Error, Equatable { case status(Int), invalidRange }

    private let item: AppcastItem
    private let lock = NSLock()
    // Only these fields cross the URLSession, download and UI queues.
    private var received: Int64 = 0
    private var phase: UpdateDownloadProgress.Phase = .downloading
    private var rate = UpdateTransferRate()
    private var activeTask: URLSessionDataTask?

    public init(item: AppcastItem) { self.item = item }

    public var progress: UpdateDownloadProgress {
        lock.withLock {
            let total = Int64(item.length)
            guard phase == .downloading else { return .init(received: received, total: total, phase: phase) }
            return rate.sample(received, total: total, at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func start(at offset: Int) {
        lock.withLock {
            received = Int64(offset)
            phase = .downloading
            rate = UpdateTransferRate()
            _ = rate.sample(received, total: Int64(item.length), at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private static let prefix = "Lumen-download-"
    private static let suffix = ".part"

    /// Open only a private regular file. Hold the lock through verification and rename
    /// so a second copy of the app cannot write into the same download.
    private static func openPartial(_ file: URL, create: Bool) throws -> FileHandle {
        let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (create ? O_CREAT : 0)
        let fd = open(file.path, flags, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              fchmod(fd, 0o600) == 0 else {
            close(fd)
            throw POSIXError(.EACCES)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func discardOlderPartials(beside current: URL) {
        let folder = current.deletingLastPathComponent()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            guard name != current.lastPathComponent, name.hasPrefix(prefix), name.hasSuffix(suffix) else { continue }
            let digest = name.dropFirst(prefix.count).dropLast(suffix.count)
            guard digest.count == 64, digest.allSatisfy({ "0123456789abcdef".contains($0) }) else { continue }
            let old = folder.appendingPathComponent(name)
            guard let handle = try? openPartial(old, create: false) else { continue }
            _ = unlink(old.path)
            try? handle.close()
        }
    }

    public func download(using session: URLSession, keys: [String: Data], to archive: URL) async throws {
        try UpdateVerifier.check(item)
        try Task.checkCancellation()
        let file = archive.deletingLastPathComponent().appendingPathComponent(Self.prefix + item.sha256 + Self.suffix)
        let handle = try Self.openPartial(file, create: true)
        defer { try? handle.close() }
        Self.discardOlderPartials(beside: file)
        var keepPartial = false
        defer { if !keepPartial { _ = unlink(file.path) } }
        var retries = 0
        var restarted = false
        if try handle.seekToEnd() > UInt64(item.length) { try handle.truncate(atOffset: 0) }
        while true {
            try Task.checkCancellation()
            let offset = Int(try handle.seekToEnd())
            start(at: offset)
            if offset == item.length { break }
            do {
                try await transfer(using: session, handle: handle, offset: offset)
                break
            } catch {
                try Task.checkCancellation()
                // A server can reject Range or return a mismatched range. Never append
                // such a body. Allow one clean request without a Range header.
                if offset > 0, !restarted, let refusal = error as? Failure,
                   refusal == .status(416) || refusal == .invalidRange {
                    restarted = true
                    try handle.truncate(atOffset: 0)
                    continue
                }
                guard Self.transient(error) else { throw error }
                guard retries < 2 else {
                    keepPartial = (try handle.seekToEnd()) > 0
                    throw error
                }
                retries += 1
                lock.withLock { phase = .retrying }
                try await Task.sleep(for: .seconds(retries == 1 ? 1 : 3))
            }
        }
        try Task.checkCancellation()
        lock.withLock { phase = .checking }
        try handle.synchronize()
        try UpdateVerifier.checkArchive(at: file, item: item, keys: keys)
        try Task.checkCancellation()
        try SecureFile.replace(archive, with: file)
        keepPartial = true // The old name is free. Never unlink another download that just acquired it.
    }

    private static func transient(_ error: Error) -> Bool {
        if let url = error as? URLError {
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed].contains(url.code)
        }
        if case Failure.status(let code) = error { return [408, 500, 502, 503, 504].contains(code) }
        if case UpdateError.archiveLength(let expected, let found) = error { return found < expected }
        return false
    }

    private func transfer(using session: URLSession, handle: FileHandle, offset: Int) async throws {
        var request = URLRequest(url: item.url)
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: request)
        defer { lock.withLock { activeTask = nil } }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                task.delegate = ArchiveWriter(handle: handle, length: item.length, offset: offset, progress: { count in
                    if count == 0 { self.start(at: 0) }
                    else { self.lock.withLock { self.received = Int64(count) } }
                }, completion: completion)
                lock.withLock { activeTask = task }
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            let active = self.lock.withLock { self.activeTask }
            active?.cancel()
        }
    }
}

/// URLSession serializes callbacks for this task. Only count bytes actually written.
/// A full response to a range request replaces the prefix, never concatenates with it.
private final class ArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let handle: FileHandle
    private let length: Int
    private let progress: @Sendable (Int) -> Void
    private let completion: CheckedContinuation<Void, Error>
    private var written: Int
    private var failure: Error?

    init(handle: FileHandle, length: Int, offset: Int, progress: @escaping @Sendable (Int) -> Void,
         completion: CheckedContinuation<Void, Error>) {
        self.handle = handle
        self.length = length
        self.written = offset
        self.progress = progress
        self.completion = completion
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw UpdateArchiveDownload.Failure.status(0) }
            switch http.statusCode {
            case 200:
                if written > 0 {
                    try handle.truncate(atOffset: 0)
                    try handle.seek(toOffset: 0)
                    written = 0
                    progress(0)
                }
            case 206:
                let range = http.value(forHTTPHeaderField: "Content-Range")?.lowercased()
                guard written > 0, range == "bytes \(written)-\(length - 1)/\(length)" else {
                    throw UpdateArchiveDownload.Failure.invalidRange
                }
            default: throw UpdateArchiveDownload.Failure.status(http.statusCode)
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard data.count <= length - written else {
                throw UpdateError.archiveLength(expected: length, found: written + data.count)
            }
            try handle.write(contentsOf: data)
            written += data.count
            progress(written)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let problem = failure ?? error {
            completion.resume(throwing: problem)
        } else if written != length {
            completion.resume(throwing: UpdateError.archiveLength(expected: length, found: written))
        } else {
            completion.resume()
        }
    }
}
#endif
