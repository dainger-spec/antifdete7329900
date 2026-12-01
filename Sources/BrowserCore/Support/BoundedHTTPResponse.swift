import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Reads a credentialed HTTP response in chunks. Delegate callbacks for each task run on the
/// session's serial delegate queue. Only the final, size-checked body crosses into the caller.
public final class BoundedHTTPResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public typealias Reply = (Data, HTTPURLResponse)
    public typealias RedirectCheck = @Sendable (URL, URL) -> Bool
    private let allowsRedirect: RedirectCheck
    private let result: AsyncThrowingStream<Reply, Error>.Continuation
    private var limit: Int
    private var data = Data()
    private var http: HTTPURLResponse?

    private init(limit: Int, allowsRedirect: @escaping RedirectCheck, result: AsyncThrowingStream<Reply, Error>.Continuation) {
        self.allowsRedirect = allowsRedirect
        self.limit = limit
        self.result = result
    }

    public static func read(_ request: URLRequest, in session: URLSession, limit: Int,
                            allowsRedirect: @escaping RedirectCheck = { AccountRequest.isOnServer($1, base: $0) }) async throws -> Reply {
        try Task.checkCancellation()
        let (stream, result) = AsyncThrowingStream<Reply, Error>.makeStream()
        let reader = BoundedHTTPResponse(limit: limit, allowsRedirect: allowsRedirect, result: result)
        #if canImport(FoundationNetworking)
        // Corelibs dispatches streamed body callbacks through the session delegate.
        let operation = URLSession(configuration: session.configuration, delegate: reader, delegateQueue: nil)
        defer { operation.finishTasksAndInvalidate() }
        let task = operation.dataTask(with: request)
        #else
        let task = session.dataTask(with: request)
        task.delegate = reader
        #endif
        result.onTermination = { @Sendable reason in
            if case .cancelled = reason { task.cancel() }
        }
        task.resume()
        for try await reply in stream { return reply }
        throw CancellationError()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let base = task.originalRequest?.url, let target = request.url,
              allowsRedirect(base, target) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            result.finish(throwing: URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        if !(200..<300).contains(response.statusCode) { limit = min(limit, 64 * 1024) }
        guard response.expectedContentLength <= Int64(limit) else {
            result.finish(throwing: URLError(.dataLengthExceedsMaximum))
            completionHandler(.cancel)
            return
        }
        http = response
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard chunk.count <= limit - data.count else {
            result.finish(throwing: URLError(.dataLengthExceedsMaximum))
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            result.finish(throwing: error)
        } else if let response = http ?? task.response as? HTTPURLResponse {
            result.yield((data, response))
            result.finish()
        } else {
            result.finish(throwing: URLError(.badServerResponse))
        }
    }
}
