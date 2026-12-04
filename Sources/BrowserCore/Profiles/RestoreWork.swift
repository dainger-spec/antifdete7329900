import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Same-volume renames keep the originals available without another full copy.
/// Only the presence of the applying directory means live files may have changed.
/// Leaving that state is one rename, both on success and after a complete rollback.
struct RestoreWork {
    let repository: ProfileRepository
    let id: UUID

    private var base: URL { repository.restorePointsDirectory(for: id) }
    private var live: URL { repository.directory(for: id) }
    private var preparing: URL { base.appendingPathComponent(".lumen-preparing") }
    private var applying: URL { base.appendingPathComponent(".lumen-applying") }
    private var finished: URL { base.appendingPathComponent(".lumen-finished") }
    private var creating: URL { base.appendingPathComponent(".lumen-creating") }
    var incoming: URL { preparing.appendingPathComponent("incoming") }

    private struct Plan: Codable {
        let previous: Set<String>
        let replacement: Set<String>
    }

    private func manifest(in directory: URL) throws -> EncryptedDocumentFile<Plan> {
        EncryptedDocumentFile(url: directory.appendingPathComponent("plan.bin"),
                              key: try repository.profileKey(for: id).derive(info: "restore-work", salt: id.rawBytes),
                              aad: "restore-work:v1:\(id.uuidString)")
    }

    static func isDirectory(_ url: URL) throws -> Bool {
        var entry = stat()
        guard lstat(url.path, &entry) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard entry.st_mode & S_IFMT == S_IFDIR else { throw RestorePointProblem.damaged }
        return true
    }

    func needsRecovery() throws -> Bool {
        try Self.isDirectory(applying) || Self.isDirectory(preparing)
            || Self.isDirectory(finished) || Self.isDirectory(creating)
    }

    func prepare() throws {
        try ProfileRepository.makeRestoreDirectory(preparing)
        do {
            try ProfileRepository.makeRestoreDirectory(incoming)
            try ProfileRepository.makeRestoreDirectory(preparing.appendingPathComponent("previous"))
        } catch {
            discardPreparation()
            throw error
        }
    }

    func discardPreparation() { try? FileManager.default.removeItem(at: preparing) }

    func apply(previous: Set<String>, replacement: Set<String>, afterMove: (Int) throws -> Void) throws {
        let plan = Plan(previous: previous, replacement: replacement)
        try manifest(in: preparing).save(plan)
        try ProfileRepository.moveForRestore(preparing, to: applying)
        let old = applying.appendingPathComponent("previous")
        let new = applying.appendingPathComponent("incoming")
        var moves = 0
        do {
            for name in ProfileRepository.restorePointFiles {
                let current = live.appendingPathComponent(name)
                if previous.contains(name) {
                    try ProfileRepository.moveForRestore(current, to: old.appendingPathComponent(name))
                    moves += 1
                    try afterMove(moves)
                }
                if replacement.contains(name) {
                    try ProfileRepository.moveForRestore(new.appendingPathComponent(name), to: current)
                    moves += 1
                    try afterMove(moves)
                }
            }
            try finish()
        } catch {
            do { try rollback() } catch { throw RestorePointProblem.recoveryNeeded }
            throw error
        }
    }

    /// Run under the point directory lock. A crash during rollback is safe to retry.
    /// No copy or new journal write is needed to put the original files back.
    private func rollback() throws {
        let old = applying.appendingPathComponent("previous")
        let new = applying.appendingPathComponent("incoming")
        guard try Self.isDirectory(old), try Self.isDirectory(new),
              try isScratch(applying, nested: false),
              let plan = try manifest(in: applying).load(),
              plan.previous.union(plan.replacement).isSubset(of: ProfileRepository.restorePointFiles),
              Set(try FileManager.default.contentsOfDirectory(atPath: old.path)).isSubset(of: plan.previous),
              Set(try FileManager.default.contentsOfDirectory(atPath: new.path)).isSubset(of: plan.replacement) else {
            throw RestorePointProblem.recoveryNeeded
        }
        for name in ProfileRepository.restorePointFiles.reversed() {
            let current = live.appendingPathComponent(name)
            let saved = old.appendingPathComponent(name)
            let staged = new.appendingPathComponent(name)
            let hasOriginal = try ProfileRepository.regularFileSize(saved) != nil
            if plan.previous.contains(name), !hasOriginal {
                // Not moved yet, or already restored on an earlier pass.
                guard try ProfileRepository.regularFileSize(current) != nil,
                      (try ProfileRepository.regularFileSize(staged) != nil) == plan.replacement.contains(name)
                else { throw RestorePointProblem.recoveryNeeded }
                continue
            }
            guard hasOriginal == plan.previous.contains(name) else { throw RestorePointProblem.recoveryNeeded }
            if plan.replacement.contains(name), try ProfileRepository.regularFileSize(staged) == nil {
                guard try ProfileRepository.regularFileSize(current) != nil else { throw RestorePointProblem.recoveryNeeded }
                try ProfileRepository.moveForRestore(current, to: staged)
            }
            guard try ProfileRepository.regularFileSize(current) == nil else { throw RestorePointProblem.recoveryNeeded }
            if hasOriginal {
                try ProfileRepository.moveForRestore(saved, to: current)
            }
        }
        try finish()
    }

    private func finish() throws {
        try ProfileRepository.moveForRestore(applying, to: finished)
        // The transaction has committed. Cleanup can be retried at the next unlock.
        try? cleanInactive(finished)
    }

    func recover() throws {
        if try Self.isDirectory(applying) {
            do { try rollback() } catch { throw RestorePointProblem.recoveryNeeded }
        }
        for directory in [creating, preparing, finished] where try Self.isDirectory(directory) {
            try cleanInactive(directory)
        }
    }

    /// Outside the applying phase, unexpected contents can be set aside intact.
    /// They must neither be deleted nor keep unrelated profiles locked out.
    private func cleanInactive(_ directory: URL) throws {
        if (try? isScratch(directory, nested: false)) == true {
            try FileManager.default.removeItem(at: directory)
        } else {
            let preserved = base.appendingPathComponent(".lumen-preserved-" + UUID().uuidString)
            try ProfileRepository.moveForRestore(directory, to: preserved)
        }
    }

    private func isScratch(_ directory: URL, nested: Bool) throws -> Bool {
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let child = directory.appendingPathComponent(name)
            if !nested && directory != creating && ["incoming", "previous"].contains(name) {
                guard try Self.isDirectory(child), try isScratch(child, nested: true) else { return false }
                continue
            }
            if nested || directory == creating {
                if ProfileRepository.restorePointFiles.contains(name), try ProfileRepository.regularFileSize(child) != nil { continue }
            }
            let manifest = directory == creating ? "point.bin" : "plan.bin"
            let temporary = name.hasPrefix(".\(manifest).") && name.hasSuffix(".tmp")
                && UUID(uuidString: String(name.dropFirst(manifest.count + 2).dropLast(4))) != nil
            guard !nested, name == manifest || temporary, try ProfileRepository.regularFileSize(child) != nil else { return false }
        }
        return true
    }
}

extension ProfileRepository {
    static func makeRestoreDirectory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// A failed rename must never remove its source, especially during rollback.
    static func moveForRestore(_ source: URL, to destination: URL) throws {
        #if canImport(Darwin)
        let result = Darwin.renamex_np(source.path, destination.path, UInt32(RENAME_EXCL))
        #else
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw POSIXError(.EEXIST) }
        let result = Glibc.rename(source.path, destination.path)
        #endif
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func withRestoreLock<T>(for id: UUID, _ body: () throws -> T) throws -> T {
        do {
            let folder = restorePointsDirectory(for: id)
            try SecureFile.ensureDirectory(folder)
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw RestorePointProblem.busy }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try RestoreWork(repository: self, id: id).recover()
            return try body()
        } catch {
            // SecureFile wraps small metadata writes in CoreError.io. A full volume
            // can prevent even creating the first directory or the point description.
            if case CoreError.io = error,
               let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory(for: id).path),
               (attributes[.systemFreeSize] as? NSNumber)?.int64Value == 0 {
                throw RestorePointProblem.insufficientSpace
            }
            if StorageSpace.exhausted(by: error) {
                throw RestorePointProblem.insufficientSpace
            }
            throw error
        }
    }

    /// Before a launch or sync can observe files from two different points.
    public func recoverInterruptedRestore(for id: UUID) throws {
        guard try RestoreWork.isDirectory(restorePointsDirectory(for: id)),
              try RestoreWork(repository: self, id: id).needsRecovery() else { return }
        try withRestoreLock(for: id) {}
    }

    func recoverInterruptedRestores() throws {
        for entry in currentIndex().entries { try recoverInterruptedRestore(for: entry.summary.id) }
    }
}
