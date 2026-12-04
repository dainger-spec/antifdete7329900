import Foundation
import XCTest
@testable import BrowserCore

final class UpdateRateTests: XCTestCase {
    func testRecentSpeedExcludesPrefixAndAdaptsToAccelerationAndSlowdown() {
        var meter = UpdateTransferRate()
        var bytes: Int64 = 10_000
        XCTAssertNil(meter.sample(bytes, total: 50_000, at: 0).remaining)
        for second in 1...24 {
            let rate: Int64 = second <= 8 ? 10 : (second <= 16 ? 1_000 : 50)
            bytes += rate
            let result = meter.sample(bytes, total: 50_000, at: Double(second))
            if second % 8 == 0 {
                XCTAssertEqual(result.bytesPerSecond, Double(rate))
                XCTAssertEqual(result.remaining, Double(50_000 - bytes) / Double(rate))
            }
        }
    }

    func testPauseRemovesStaleEstimateAndAFullRestartResetsTheMeter() {
        var meter = UpdateTransferRate()
        _ = meter.sample(0, total: 100, at: 0)
        XCTAssertNil(meter.sample(5, total: 100, at: 0.5).remaining)
        XCTAssertEqual(meter.sample(10, total: 100, at: 1).remaining, 9)
        let pause = meter.sample(10, total: 100, at: 6)
        XCTAssertEqual(pause.phase, .stalled)
        XCTAssertNil(pause.remaining)
        XCTAssertNil(pause.bytesPerSecond)
        XCTAssertEqual(meter.sample(30, total: 100, at: 7).bytesPerSecond, 20)
        XCTAssertNil(meter.sample(0, total: 100, at: 8).remaining)
        let complete = meter.sample(100, total: 100, at: 9)
        XCTAssertEqual(complete.fraction, 1)
        XCTAssertNil(complete.remaining)
    }
}

#if os(macOS)
/// One independent script per URL. No test contacts the public update feed.
private final class ArchiveStub: URLProtocol {
    enum Reply { case body(Int, Data, String? = nil), openPrefix(Data, Int), suffix(Data), hang }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var scripts: [URL: [Reply]] = [:]
    nonisolated(unsafe) private static var requests: [URL: [URLRequest]] = [:]

    nonisolated(unsafe) private static var opened: [URL: ArchiveStub] = [:]

    static func disconnect(_ url: URL) {
        let stub = lock.withLock { opened.removeValue(forKey: url) }
        if let stub { stub.client?.urlProtocol(stub, didFailWithError: URLError(.networkConnectionLost)) }
    }

    static func set(_ url: URL, _ replies: [Reply]) {
        lock.withLock { scripts[url] = replies; requests[url] = [] }
    }

    static func ranges(_ url: URL) -> [String] {
        lock.withLock { (requests[url] ?? []).map { $0.value(forHTTPHeaderField: "Range") ?? "full" } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let reply: Reply = Self.lock.withLock {
            Self.requests[url, default: []].append(request)
            guard Self.scripts[url]?.isEmpty == false else { return .body(404, Data()) }
            return Self.scripts[url]!.removeFirst()
        }
        let code: Int, data: Data, range: String?
        switch reply {
        case .hang: return
        case .openPrefix(let prefix, _):
            Self.lock.withLock { Self.opened[url] = self }
            (code, data, range) = (200, prefix, nil)
        case .suffix(let all):
            let value = request.value(forHTTPHeaderField: "Range") ?? ""
            if value.hasPrefix("bytes="), let start = Int(value.dropFirst(6).dropLast()), (0..<all.count).contains(start) {
                (code, data, range) = (206, Data(all.dropFirst(start)), "bytes \(start)-\(all.count - 1)/\(all.count)")
            } else {
                (code, data, range) = (200, all, nil)
            }
        case let .body(status, bytes, value): (code, data, range) = (status, bytes, value)
        }
        var headers = ["Content-Length": String(data.count)]
        if case .openPrefix(_, let total) = reply { headers["Content-Length"] = String(total) }
        headers["Content-Range"] = range
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        if case .openPrefix = reply { return }
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class UpdateDownloadTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var bytes = Data("abcdefghijkl".utf8)
    private var target: URL { root.appendingPathComponent("release.zip") }
    private var partial: URL { root.appendingPathComponent("Lumen-download-" + item.sha256 + ".part") }
    private var item: AppcastItem!
    private var keys: [String: Data]!
    private var session: URLSession!

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try signFixture()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ArchiveStub.self]
        config.timeoutIntervalForRequest = 5
        session = URLSession(configuration: config)
    }

    private func signFixture() throws {
        let original = root.appendingPathComponent("original")
        try bytes.write(to: original)
        let key = UpdateSigner.newKey()
        keys = [UpdateKeys.keyID(of: key.publicKey): key.publicKey]
        item = try UpdateSigner.item(archive: original, version: "1.0", build: "10", minimumSystemVersion: "14",
                                     url: URL(string: "https://updates.example/" + UUID().uuidString)!,
                                     notes: "", publishedAt: Date(), privateKey: key.privateKey)
    }

    override func tearDownWithError() throws {
        session?.invalidateAndCancel()
        try FileManager.default.removeItem(at: root)
    }

    private func run(_ replies: [ArchiveStub.Reply]) async throws {
        ArchiveStub.set(item.url, replies)
        try await UpdateArchiveDownload(item: item).download(using: session, keys: keys, to: target)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    }

    func testShortTransferRetriesFromTheFirstMissingByte() async throws {
        try await run([.body(200, bytes.prefix(4)), .body(206, bytes.dropFirst(4), "bytes 4-11/12")])
        XCTAssertEqual(ArchiveStub.ranges(item.url), ["full", "bytes=4-"])
    }

    func testLostConnectionKeepsWrittenBytesAndRetries() async throws {
        // URLSession may discard queued callbacks if the connection fails before it
        // delivers any data. Interrupt only once the writer has persisted the prefix.
        bytes = Data(repeating: 75, count: 1_048_576) + bytes
        try signFixture()
        let prefix = Data(bytes.prefix(524_288))
        ArchiveStub.set(item.url, [.openPrefix(prefix, bytes.count), .suffix(bytes)])
        let transfer = UpdateArchiveDownload(item: item)
        let task = Task { [session = session!, keys = keys!, target] in
            try await transfer.download(using: session, keys: keys, to: target)
        }
        for _ in 0..<200 {
            if transfer.progress.received == prefix.count { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(transfer.progress.received, Int64(prefix.count))
        ArchiveStub.disconnect(item.url)
        try await task.value
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertEqual(ArchiveStub.ranges(item.url), ["full", "bytes=524288-"])
    }

    func testOnlySupersededPartialFilesAreRemoved() async throws {
        let obsolete = root.appendingPathComponent("Lumen-download-" + String(repeating: "a", count: 64) + ".part")
        let unrelated = root.appendingPathComponent("Lumen-download-not-a-release.part")
        try bytes.write(to: obsolete)
        try bytes.write(to: unrelated)
        try await run([.body(200, bytes)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: obsolete.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), bytes)
    }

    func testSecondDownloadCannotReplaceAFileInUse() async throws {
        ArchiveStub.set(item.url, [.hang])
        let transfer = UpdateArchiveDownload(item: item)
        let task = Task { [session = session!, keys = keys!, target] in
            try await transfer.download(using: session, keys: keys, to: target)
        }
        defer { task.cancel() }
        for _ in 0..<100 {
            if !ArchiveStub.ranges(item.url).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ArchiveStub.ranges(item.url), ["full"])
        do {
            try await UpdateArchiveDownload(item: item).download(using: session, keys: keys, to: target)
            XCTFail("Expected exclusive access")
        } catch { XCTAssertEqual((error as? POSIXError)?.code, .EACCES) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
        task.cancel()
        _ = await task.result
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    }

    func testServerIgnoringRangeReplacesPrefix() async throws {
        try Data("bad".utf8).write(to: partial)
        try await run([.body(200, bytes)])
        XCTAssertEqual(ArchiveStub.ranges(item.url), ["bytes=3-"])
    }

    func testMismatchedRangeAnd416EachRestartOnlyOnce() async throws {
        for response in [ArchiveStub.Reply.body(206, bytes, "bytes 0-11/12"), .body(416, Data())] {
            try bytes.prefix(4).write(to: partial)
            try await run([response, .body(200, bytes)])
            XCTAssertEqual(ArchiveStub.ranges(item.url), ["bytes=4-", "full"])
        }
    }

    func testRetriesAreBoundedAndAnotherRunResumesAfterTemporaryFailure() async throws {
        do {
            try await run([.body(200, bytes.prefix(4)), .body(503, Data()), .body(503, Data())])
            XCTFail("Expected temporary failure")
        } catch { XCTAssertEqual(error as? UpdateArchiveDownload.Failure, .status(503)) }
        XCTAssertEqual(ArchiveStub.ranges(item.url), ["full", "bytes=4-", "bytes=4-"])
        XCTAssertEqual(try Data(contentsOf: partial), bytes.prefix(4))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        try await run([.body(206, bytes.dropFirst(4), "bytes 4-11/12")])
        XCTAssertEqual(ArchiveStub.ranges(item.url), ["bytes=4-"])
    }

    func testBadHashSignatureOrLengthNeverReplacesPreviousArchive() async throws {
        let previous = Data("already staged".utf8)
        try previous.write(to: target)
        for expected in [UpdateError.archiveHash, .archiveLength(expected: 12, found: 13), .badSignature("archive")] {
            try bytes.prefix(4).write(to: partial)
            var tail = Data(bytes.dropFirst(4))
            if expected == .archiveHash { tail[0] ^= 1 }
            if expected == .archiveLength(expected: 12, found: 13) { tail.append(0) }
            if expected == .badSignature("archive") { item.edSignature[0] ^= 1 }
            do {
                try await run([.body(206, tail, "bytes 4-11/12")])
                XCTFail("Accepted invalid archive")
            } catch { XCTAssertEqual(error as? UpdateError, expected) }
            XCTAssertEqual(ArchiveStub.ranges(item.url), ["bytes=4-"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
            XCTAssertEqual(try Data(contentsOf: target), previous)
        }
    }

    func testCompletePartialStillNeedsVerificationAnd404IsNotRetried() async throws {
        try bytes.write(to: partial)
        try await run([])
        XCTAssertEqual(ArchiveStub.ranges(item.url), [])
        do {
            try await run([.body(404, Data())])
            XCTFail("Expected refusal")
        } catch { XCTAssertEqual(error as? UpdateArchiveDownload.Failure, .status(404)) }
        XCTAssertEqual(ArchiveStub.ranges(item.url), ["full"])
    }

    func testCancelDuringTransferOrRetryStopsWithoutInstalling() async throws {
        for waiting in [false, true] {
            ArchiveStub.set(item.url, waiting ? [.body(200, bytes.prefix(4))] : [.hang])
            let transfer = UpdateArchiveDownload(item: item)
            let task = Task { [session = session!, keys = keys!, target] in
                try await transfer.download(using: session, keys: keys, to: target)
            }
            for _ in 0..<100 {
                if waiting ? transfer.progress.phase == .retrying : !ArchiveStub.ranges(item.url).isEmpty { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            if waiting { XCTAssertEqual(transfer.progress.phase, .retrying) }
            task.cancel()
            do { try await task.value; XCTFail("Expected cancellation") }
            catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertEqual(ArchiveStub.ranges(item.url), ["full"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        }
    }
}
#endif
