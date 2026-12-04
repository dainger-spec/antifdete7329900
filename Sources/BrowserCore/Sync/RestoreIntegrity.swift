import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension VaultRestore {
    // Outside the set of entries moved into the vault. Only a completed
    // download writes a valid digest. The journal carries it across restarts.
    static let receiptName = ".restore-sha256"

    // A plain 32-byte download receipt must never authorize startup to install.
    // Only after move.json commits do we replace the receipt with a second
    // record. Older clients still understand move.json and remove the receipt.
    private static let committedPrefix = Data("Lumen committed vault move, version 2\n".utf8)

    static func hasMoveRecord(in directory: URL) throws -> Bool {
        if try entryType(directory.appendingPathComponent(journalName)) != nil { return true }
        let receipt = directory.appendingPathComponent(receiptName)
        guard try entryType(receipt) == S_IFREG else { return false }
        // Startup only needs the marker, even when its payload was damaged.
        let handle = try FileHandle(forReadingFrom: receipt)
        defer { try? handle.close() }
        return try handle.readBlock(upToCount: committedPrefix.count) == committedPrefix
    }

    struct MoveRecords {
        let journal: Journal
        enum Source { case download, primary, mirror, both }
        let source: Source
    }

    static func writeCommittedReceipt(_ journal: Journal, in directory: URL) throws {
        let payload = try JSONEncoder().encode(journal)
        let bytes = committedPrefix + Data(SHA256.hash(data: payload)) + payload
        try SecureFile.write(bytes, to: directory.appendingPathComponent(receiptName))
    }

    /// Decide which description can be checked. No file is repaired here.
    /// completeMove still verifies the vault ID, rename order and full tree.
    static func moveRecords(in directory: URL, mayBegin: Bool) throws -> MoveRecords {
        let primaryURL = directory.appendingPathComponent(journalName)
        let receiptURL = directory.appendingPathComponent(receiptName)
        let primaryType = try entryType(primaryURL)
        let receiptType = try entryType(receiptURL)
        guard primaryType == nil || primaryType == S_IFREG,
              receiptType == nil || receiptType == S_IFREG else { throw Problem.damagedStaging }
        let decoder = JSONDecoder()
        let receipt = try receiptType == nil ? Data() : SecureFile.read(receiptURL)
        let committed = receipt.starts(with: committedPrefix)
        var mirror: Journal?
        if committed {
            let record = receipt.dropFirst(committedPrefix.count)
            let payload = Data(record.dropFirst(32))
            if record.prefix(32).elementsEqual(SHA256.hash(data: payload)) {
                let decoded = try decoder.decode(Journal.self, from: payload)
                guard decoded.format == 2, decoded.checksum?.count == 32 else { throw Problem.damagedStaging }
                mirror = decoded
            }
        }
        if primaryType != nil {
            let bytes = try SecureFile.read(primaryURL)
            if let primary = try? decoder.decode(Journal.self, from: bytes) {
                // Never guess between two readable, conflicting journals or
                // fall back to the legacy structural check for a mirrored move.
                guard (!committed || primary.format == 2), mirror == nil || primary == mirror else {
                    throw Problem.damagedStaging
                }
                return MoveRecords(journal: primary, source: mirror == nil ? .primary : .both)
            }
        }
        if let mirror {
            return MoveRecords(journal: mirror, source: .mirror)
        }
        guard primaryType == nil, mayBegin, receipt.count == 32 else { throw Problem.damagedStaging }
        let journal = Journal(format: 2, names: try namesToMove(in: directory), checksum: receipt)
        return MoveRecords(journal: journal, source: .download)
    }

    static func namesToMove(in directory: URL) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { !$0.hasPrefix(".") && $0 != journalName && $0 != vaultFileName }
        return names.sorted() + [vaultFileName]
    }

    /// A deterministic SHA-256 over names, types, directory boundaries and
    /// the bytes of every file. Only the digest is persisted. A restart reads
    /// each top-level entry from whichever side of the rename it is on.
    static func digest(_ id: UUID, names: [String], location: (String) -> URL) throws -> Data {
        var tree = SHA256()
        func field(_ text: String) {
            let bytes = Data(text.utf8)
            tree.update(data: withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { Data($0) })
            tree.update(data: bytes)
        }
        func include(_ name: String, at url: URL) throws {
            try Task.checkCancellation()
            field(name)
            switch try entryType(url) {
            case S_IFREG:
                field("file")
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var file = SHA256()
                while let block = try handle.readBlock(upToCount: 1 << 20), !block.isEmpty {
                    try Task.checkCancellation()
                    file.update(data: block)
                }
                tree.update(data: Data(file.finalize()))
            case S_IFDIR:
                field("directory")
                let children = try FileManager.default.contentsOfDirectory(atPath: url.path)
                    .filter { $0 != ".DS_Store" }.sorted()
                field(String(children.count))
                for child in children { try include(child, at: url.appendingPathComponent(child)) }
            default:
                throw Problem.damagedStaging
            }
        }
        field("Lumen restore 2")
        field(id.uuidString)
        for name in names { try include(name, at: location(name)) }
        return Data(tree.finalize())
    }

    static func beginDownload(in directory: URL) throws {
        guard try !hasMoveRecord(in: directory) else {
            throw Problem.movePending
        }
        let receipt = directory.appendingPathComponent(receiptName)
        if try entryType(receipt) != nil {
            // A failed or cancelled second attempt must never authorize a move.
            try SecureFile.write(Data(), to: receipt)
        }
    }

    static func recordDownload(_ repository: ProfileRepository, transport: ReadOnlySyncTransport) throws {
        let vault = repository.vault
        let directory = vault.root
        let checksum = try digest(vault.vaultID, names: namesToMove(in: directory)) { directory.appendingPathComponent($0) }
        guard try MasterVault.readHeader(in: directory) == vault.header,
              try whatIsNotHere(repository, listed: transport.lastListed).missing == 0 else {
            throw Problem.damagedStaging
        }
        _ = try DeviceSettings.load(from: vault)
        let copy = try ProfileRepository(vault: vault)
        _ = try SyncEngine(repository: copy, transport: transport).keptPlace()
        guard copy.indexState == .read, copy.currentIndex() == repository.currentIndex() else {
            throw Problem.damagedStaging
        }
        // Reuse the ordinary reader for existing files. Some profiles legitimately
        // never sent their settings. The caller reports those profiles separately.
        for profile in copy.list() {
            for file in ProfileSyncFile.allCases {
                try Task.checkCancellation()
                let url = copy.url(of: file, for: profile.id)
                guard let kind = try entryType(url) else { continue }
                guard kind == S_IFREG, copy.opensSyncedFile(file, profileID: profile.id, data: try SecureFile.read(url)) else {
                    throw Problem.damagedStaging
                }
            }
        }
        try Task.checkCancellation()
        try SecureFile.write(checksum, to: directory.appendingPathComponent(receiptName))
    }
}
