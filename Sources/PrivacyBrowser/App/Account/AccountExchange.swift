import BrowserCore
import Foundation

/// Stop at the request boundary when the vault, destination or account changes.
/// An accepted write can already be on the server. The next exchange compares
/// again. Never hand a late download to the engine or start another old request.
struct AccountExchange: ServerGenerationTransport {
    let server: any ServerGenerationTransport
    let isCurrent: @MainActor @Sendable () -> Bool

    var generationScope: String { server.generationScope }
    var serverGeneration: String? { server.serverGeneration }

    private func checked<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        guard await isCurrent() else { throw CancellationError() }
        let reply = try await operation()
        guard await isCurrent() else { throw CancellationError() }
        return reply
    }

    func listObjects() async throws -> [RemoteObjectInfo] {
        try await checked { try await server.listObjects() }
    }

    func fetch(objectID: String) async throws -> Data? {
        try await checked { try await server.fetch(objectID: objectID) }
    }

    func store(objectID: String, revision: Int, data: Data, expectedRevision: Int?) async throws {
        try await checked {
            try await server.store(objectID: objectID, revision: revision, data: data, expectedRevision: expectedRevision)
        }
    }
}
