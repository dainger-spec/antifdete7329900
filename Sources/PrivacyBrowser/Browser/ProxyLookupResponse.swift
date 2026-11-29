import Foundation

/// A location service or an exit trace returns a small text document. Count the decoded
/// bytes as they arrive, including when the server omits the content length.
struct ProxyLookupResponse {
    let status: Int?
    let data: Data?

    static func read(_ request: URLRequest, in session: URLSession, limit: Int) async throws -> Self {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200, response.expectedContentLength <= Int64(limit) else {
            return Self(status: status, data: nil)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { return Self(status: status, data: nil) }
            data.append(byte)
        }
        return Self(status: status, data: data)
    }
}
