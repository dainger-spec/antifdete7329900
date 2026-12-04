import Foundation

/// Sync "server" backed by a directory (e.g. a folder on an external disk, a NAS
/// mount, or a cloud-drive folder). Each object is `<objectID>.json` containing
/// `{"revision": n, "blob": base64}`.
///
/// Writers sharing the same file system and advisory lock serialize the
/// revision check and replacement. Independent cloud-drive replicas, older
/// clients and mounts without shared locks can still produce conflicting writes.
public actor LocalDirectorySyncTransport: SyncTransport {
    /// The file was readable but was not a complete sync object. Keep I/O
    /// failures separate so callers can still report permission and disk errors.
    public struct InvalidObject: Error, LocalizedError {
        public var errorDescription: String? { "A file in the sync folder has an invalid format." }
    }

    private struct StoredObject: Codable {
        var revision: Int
        var blob: Data
    }

    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// The folder, as `SyncEngine` keeps it with its records (`SyncEngine.place(of:)`): they are of
    /// this folder only, and another folder — or this one after the account — starts over.
    nonisolated var place: String { directory.standardizedFileURL.path }

    #if DEBUG
    // Let an integration fixture change the selected destination while the real
    // folder request is outstanding. Scoped to the task, with no timing guesses.
    @TaskLocal public static var beforeListingForCheck: (@Sendable () async -> Void)?
    #endif

    public func listObjects() async throws -> [RemoteObjectInfo] {
        #if DEBUG
        if let pause = Self.beforeListingForCheck { await pause() }
        #endif
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .compactMap { name in
                let objectID = String(name.dropLast(5))
                guard Self.isValidObjectID(objectID), let stored = try load(objectID) else { return nil }
                return RemoteObjectInfo(objectID: objectID, revision: stored.revision)
            }
    }

    public func fetch(objectID: String) async throws -> Data? {
        try load(objectID)?.blob
    }

    public func store(objectID: String, revision: Int, data: Data, expectedRevision: Int?) async throws {
        guard (1..<Int.max).contains(revision) else { throw CoreError.corruptData("invalid sync revision") }
        let destination = try url(objectID)
        let bytes = try JSONCoding.encoder.encode(StoredObject(revision: revision, blob: data))
        try await FileLock.withFolderWriteLock(in: directory) {
            let current = try load(objectID)
            guard current?.revision == expectedRevision else {
                throw CoreError.syncConflict(objectID: objectID, remoteRevision: current?.revision ?? 0)
            }
            try SecureFile.write(bytes, to: destination)
        }
    }

    private func load(_ objectID: String) throws -> StoredObject? {
        let url = try url(objectID)
        // A failed read must never count as permission to create revision one.
        let bytes: Data
        do {
            bytes = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            throw CoreError.io("read \(url.lastPathComponent): \(error)")
        }
        let object: StoredObject
        do {
            object = try JSONCoding.decoder.decode(StoredObject.self, from: bytes)
        } catch is DecodingError {
            throw InvalidObject()
        }
        guard (1..<Int.max).contains(object.revision) else { throw InvalidObject() }
        return object
    }

    private func url(_ objectID: String) throws -> URL {
        guard Self.isValidObjectID(objectID) else { throw CoreError.corruptData("invalid object ID") }
        return directory.appendingPathComponent("\(objectID).json")
    }

    static func isValidObjectID(_ id: String) -> Bool { SyncObjectID.isValid(id) }
}
