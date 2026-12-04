import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A close can arrive from the window, Lock and Quit during the same start.
/// Schedule one deadline. Only an explicit shutdown can replace a pending save.
public struct VMStartupClose: Sendable {
    public enum Action: Sendable { case sleep, shutDown }
    public private(set) var pending: Action?

    public init() {}

    public mutating func request(_ action: Action) -> Bool {
        let first = pending == nil
        if pending != .shutDown { pending = action }
        return first
    }

    public mutating func take() -> Action? {
        defer { pending = nil }
        return pending
    }

    /// Called only after restore failed, before the guest could resume. A regular
    /// open still falls back to a cold start. When closing, leave a matching
    /// state available for a retry and tell the app what actually survived.
    public func rejectedWake(files: VMLibrary.MachineFiles, stamp: String?) -> VMHelperEvent? {
        if pending == .sleep, files.hasSavedState,
           let info = VMSavedState.read(from: files.stateInfo),
           info.refusal(stamp: stamp, disk: files.disk) == nil {
            return VMHelperEvent(kind: .stopped, notWoken: VMWakeRefusal.failed.rawValue, asleep: true)
        }
        guard let pending else { return nil }
        files.discardSavedState()
        return VMHelperEvent(kind: .stopped, notWoken: pending == .sleep ? VMWakeRefusal.failed.rawValue : nil, asleep: false)
    }
}

extension VMLibrary.MachineFiles {
    public func discardSavedState() {
        // Invalidate the note first if the process stops between removals.
        for url in [stateInfo, state] { try? unlinkStateFile(url) }
    }
}

/// Identifies the two files covered by a Start Anew confirmation. Only metadata
/// crosses the helper pipe. Recheck under the machine lock after launch checks.
public struct VMConfirmedState: Codable, Equatable, Sendable {
    private struct File: Codable, Equatable, Sendable {
        let number: UInt64
        let size: UInt64
        let modified: Double

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let id = attributes[.systemFileNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let date = attributes[.modificationDate] as? Date else {
                throw VMFailure(.stateChanged, "Saved state unavailable")
            }
            number = id.uint64Value
            self.size = size.uint64Value
            modified = date.timeIntervalSince1970
        }
    }

    private let state: File
    private let note: File

    public init(_ files: VMLibrary.MachineFiles) throws {
        state = try File(files.state)
        note = try File(files.stateInfo)
    }

    public func verify(_ files: VMLibrary.MachineFiles) throws {
        guard (try? Self(files)) == self else {
            throw VMFailure(.stateChanged, "Saved state changed before launch")
        }
    }
}

extension VMLibrary.MachineFiles {
    /// Called under the machine lock just before the guest may write to its disk.
    /// Refuse to run if an old state could remain usable beside the changed disk.
    public func invalidateBeforeRunning(confirmed: VMConfirmedState? = nil) throws {
        try confirmed?.verify(self)
        for url in [stateInfo, state] { try unlinkStateFile(url) }
    }

    /// An unexpected directory must never be removed recursively.
    private func unlinkStateFile(_ url: URL) throws {
        guard unlink(url.path) != 0 else { return }
        let code = errno
        guard code != ENOENT else { return }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
}
