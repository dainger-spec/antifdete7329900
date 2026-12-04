import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import BrowserCore

private final class ListReplyProtocol: URLProtocol {
    struct Reply {
        let expected: String?
        let status: Int
        let generation: String?
        let revision: String?
        let body: String
        init(_ expected: String?, _ status: Int, _ generation: String?, _ revision: String?, _ body: String = "") {
            self.expected = expected
            self.status = status
            self.generation = generation
            self.revision = revision
            self.body = body
        }
    }
    final class Queue: @unchecked Sendable {
        let lock = NSLock()
        var responses: [Reply] = []
    }
    static let queue = Queue()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "list.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let queue = Self.queue
        guard let reply = queue.lock.withLock({ queue.responses.isEmpty ? nil : queue.responses.removeFirst() }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let header = "X-Lumen-List-Revision"
        XCTAssertEqual(request.value(forHTTPHeaderField: header), reply.expected)
        var headers: [String: String] = [:]
        headers[header] = reply.revision
        headers[HTTPSyncTransport.generationHeader] = reply.generation
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class SyncListCacheTests: XCTestCase {
    func testOnlyReuseAfterServerConfirmsBothValues() async throws {
        let digest = String(repeating: "a", count: 64)
        let body = #"{"objects":[{"id":"vault-header","revision":3}]}"#
        let empty = #"{"objects":[]}"#
        let queue = ListReplyProtocol.queue
        queue.lock.withLock {
            queue.responses = [
                .init("check", 200, "g1", digest, body),
                .init(digest, 204, "g1", digest),
                .init(digest, 403, nil, nil),
                .init(digest, 204, "g2", digest),
                .init(nil, 200, "g2", digest, empty),
                .init(digest, 204, "g2", nil),
                .init(nil, 200, "g2", digest, body),
                .init("check", 200, nil, nil, empty),
                .init("check", 200, nil, nil, body),
                .init(nil, 200, "g3", nil, empty)
            ]
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ListReplyProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cache = HTTPSyncTransport.ListCache()
        let vault = UUID()
        func make(_ id: UUID, cached: Bool = true) throws -> HTTPSyncTransport {
            try HTTPSyncTransport(configuration: .init(baseURL: URL(string: "https://list.invalid")!, vaultID: id),
                                  session: session, listCache: cached ? cache : nil)
        }
        let first = try await make(vault).listObjects()
        XCTAssertEqual(first, [.init(objectID: "vault-header", revision: 3)])
        let next = try make(vault)
        let confirmed = try await next.listObjects()
        XCTAssertEqual(confirmed, first)
        XCTAssertEqual(next.serverGeneration, "g1")
        do {
            _ = try await make(vault).listObjects()
            XCTFail("A refusal must not return a saved list")
        } catch CoreError.syncServer(let status, _) { XCTAssertEqual(status, 403) }
        let recreated = try make(vault)
        let changed = try await recreated.listObjects()
        XCTAssertEqual(changed, [])
        XCTAssertEqual(recreated.serverGeneration, "g2")
        let fallback = try await make(vault).listObjects()
        XCTAssertEqual(fallback, first)
        let other = UUID()
        let oldServer = try await make(other).listObjects()
        XCTAssertEqual(oldServer, [])
        let updated = try await make(other).listObjects()
        XCTAssertEqual(updated, first)
        _ = try await make(vault, cached: false).listObjects()
        XCTAssertTrue(queue.lock.withLock { queue.responses.isEmpty })
    }
}
