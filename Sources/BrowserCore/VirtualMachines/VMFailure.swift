import Foundation

/// Why a machine did not start, its macOS was not installed, or its state was not kept — as a
/// kind the app has words for in the person's language, with what to do about it.
///
/// The helper knows the error as the system gave it: a sentence in the system's words (shown as a
/// technical detail, as before) and, under it, a domain and a code. The kind is decided here, from
/// those alone, where it is tested: the domains and codes are Apple's — Virtualization's
/// (`VZErrorDomain`), Cocoa's, POSIX's — written as the numbers they are, because this file is
/// compiled where the frameworks are not. An error that is none of these has no kind, and is said
/// in the system's words alone, as it always was.
public enum VMFailureKind: String, Codable, Sendable, CaseIterable {
    /// This Mac's disk is full: a disk, a copy or a saved state could not be written.
    case noRoom
    /// Apple's limit of machines running at once on one Mac — which counts every app's machines,
    /// not Lumen's alone.
    case limit
    /// The machine's disk is not one the framework takes: damaged, or held by another program.
    case disk
    /// Files the machine is made of are missing or cannot be read.
    case files
    case inUse
    case stateChanged
    /// This macOS does not run as a guest on this Mac as it is (its virtual Mac model is not
    /// supported here: this Mac's macOS is older than it needs). Named by the helper, which asks
    /// the framework exactly that; no code of the framework's is taken for it.
    case notSupportedHere
    /// The machine has no disk yet, and the base system it is made from is not there.
    case noBase
    /// Apple could not be asked which macOS it offers.
    case catalog
    /// Apple offers no macOS that runs as a guest on this Mac now.
    case nothingOffered
    /// The restore image does not load: not one, damaged, or cut short.
    case image
    /// The restore image's macOS cannot be installed until this Mac's own software is updated.
    case needsUpdate
    /// The installation did not finish.
    case installation
    /// This Mac does not let an app run a virtual machine at all (`VZVirtualMachine.isSupported`
    /// is false): above all a Mac that is itself a virtual machine — macOS runs no virtual machine
    /// inside another. Named by the helper, which asks the framework exactly that.
    case noVirtualization

    /// One error of a chain: its domain and code.
    public struct Cause: Equatable, Sendable {
        public var domain: String
        public var code: Int

        public init(domain: String, code: Int) {
            self.domain = domain
            self.code = code
        }
    }

    public static let virtualizationDomain = "VZErrorDomain"
    public static let cocoaDomain = "NSCocoaErrorDomain"
    public static let posixDomain = "NSPOSIXErrorDomain"

    /// The kind of one error by its domain and code; nil for one the app has no words for.
    public init?(domain: String, code: Int) {
        switch (domain, code) {
        // Virtualization (VZError.Code): invalid disk image 5, the limit of machines 6, out of
        // disk space 8; the installation's: the catalog 10001 and 10002, nothing offered 10003,
        // the image 10004 and 10005, an update needed 10006, the installation failed 10007. Not
        // an invalid configuration (2) or "not supported" (10): each covers too many things for
        // one piece of advice to be true of, and is left in the system's words.
        case (Self.virtualizationDomain, 5): self = .disk
        case (Self.virtualizationDomain, 6): self = .limit
        case (Self.virtualizationDomain, 8): self = .noRoom
        case (Self.virtualizationDomain, 10001), (Self.virtualizationDomain, 10002): self = .catalog
        case (Self.virtualizationDomain, 10003): self = .nothingOffered
        case (Self.virtualizationDomain, 10004), (Self.virtualizationDomain, 10005): self = .image
        case (Self.virtualizationDomain, 10006): self = .needsUpdate
        case (Self.virtualizationDomain, 10007): self = .installation
        // Cocoa: no such file 4 and 260, no permission 257 and 513, out of space 640.
        case (Self.cocoaDomain, 640): self = .noRoom
        case (Self.cocoaDomain, 4), (Self.cocoaDomain, 260), (Self.cocoaDomain, 257), (Self.cocoaDomain, 513): self = .files
        // POSIX: ENOSPC 28 and EDQUOT 69; ENOENT 2 and EACCES 13 (not EPERM, which the system
        // says of far more than files).
        case (Self.posixDomain, 28), (Self.posixDomain, 69): self = .noRoom
        case (Self.posixDomain, 2), (Self.posixDomain, 13): self = .files
        default: return nil
        }
    }

    /// The kind of an error with those under it, the outermost first. A full disk anywhere in the
    /// chain is the reason, whatever the error over it says ("the installation failed", "the
    /// state was not saved"); otherwise the first error the app has words for.
    public static func of(_ chain: [Cause]) -> VMFailureKind? {
        let kinds = chain.compactMap { VMFailureKind(domain: $0.domain, code: $0.code) }
        return kinds.contains(.noRoom) ? .noRoom : kinds.first
    }

    /// The kind of an error as the helper has it: its own (`VMFailure`), or the system's by its
    /// domain and code and those of the errors under it.
    public static func of(_ error: Error) -> VMFailureKind? {
        if let own = error as? VMFailure { return own.kind }
        return of(causes(of: error))
    }

    /// The error's domain and code, then those of the errors under it (`NSUnderlyingErrorKey`), at
    /// most six deep.
    public static func causes(of error: Error) -> [Cause] {
        var chain: [Cause] = []
        var next: NSError? = error as NSError
        while let current = next, chain.count < 6 {
            chain.append(Cause(domain: current.domain, code: current.code))
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return chain
    }
}

/// A failure the helper names itself: its kind, and its own words for the log and for the
/// technical detail under the app's.
public struct VMFailure: LocalizedError, Equatable, Sendable {
    public var kind: VMFailureKind
    public var message: String

    public init(_ kind: VMFailureKind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Whether this Mac is itself a virtual machine: macOS runs no virtual machine inside another, so
/// the section says so at once instead of offering a setup that cannot start (a tester's Mac in a
/// virtual machine, or a cloud Mac).
public enum VMHostSupport {
    /// `model`: the system's `hw.model` ("VirtualMac2,1" in Apple's virtual Macs); `vmmPresent`:
    /// `kern.hv_vmm_present`, 1 under a hypervisor — nil where the system has neither.
    public static func isVirtualMachine(model: String?, vmmPresent: Int?) -> Bool {
        if let vmmPresent, vmmPresent != 0 { return true }
        return model?.hasPrefix("VirtualMac") == true
    }

    #if canImport(Darwin)
    /// This Mac, as the system says it.
    public static var thisMacIsAVirtualMachine: Bool {
        isVirtualMachine(model: sysctlText("hw.model"), vmmPresent: sysctlNumber("kern.hv_vmm_present"))
    }

    private static func sysctlNumber(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    private static func sysctlText(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0, size < 4096 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    #endif
}

/// What stands in the way of starting a machine on a Mac whose disk is nearly full, known before
/// the machine is started (`VMCenter.start`).
public enum VMStartRoom {
    /// The room on a volume as a machine's setup and start go by it: the larger of the system's
    /// two figures — the one "for important usage" counts what macOS can free at need, and is zero
    /// (or none) on volumes that have no such thing, such as an external disk that is not APFS,
    /// where the plain one is the answer. Nil where the system says neither: nothing is then
    /// refused on a guess.
    public static func free(importantUsage: Int64?, available: Int64?) -> Int64? {
        [importantUsage, available].compactMap { $0 }.max()
    }

    /// The least free room a machine is started with. Its macOS writes from its first second —
    /// swap, caches, logs — to a disk that is a file on this Mac's, and this Mac's own memory for
    /// the machine is backed by the same disk; writes that fail because the disk is full are a
    /// disk that fails, to the macOS in the machine.
    public static let floorBytes: Int64 = 2 * VMRequirements.gibibyte

    public enum Problem: Equatable, Sendable {
        /// Less than `floorBytes` is free.
        case full(needed: Int64, free: Int64)
        /// The machine is not made yet, and the volume cannot clone a file: its disk is then a
        /// whole copy of the base's — `needed` with the floor — for which there is no room.
        case copy(needed: Int64, free: Int64)
    }

    public struct Estimate: Equatable, Sendable {
        public let free: Int64?
        public let required: Int64
        public let includesCopy: Bool

        /// nil means no whole copy is expected. An unknown free capacity stays unknown.
        public init(free: Int64?, copyBytes: Int64?) {
            self.free = free
            includesCopy = copyBytes != nil
            required = floorBytes + min(Int64.max - floorBytes, max(0, copyBytes ?? 0))
        }

        public var problem: Problem? {
            guard let free, free < required else { return nil }
            return includesCopy ? .copy(needed: required, free: free) : .full(needed: required, free: free)
        }
    }

    /// `free`: the room on the library's volume, nil when the system does not say (nothing is
    /// then refused). `isMade`: the machine has its disk. `volumeClones`: the volume clones files
    /// (APFS); nil when the system does not say, taken as it does. `baseDiskBytes`: what the
    /// base's disk takes — what a whole copy of it would.
    public static func problem(free: Int64?, isMade: Bool, volumeClones: Bool?, baseDiskBytes: Int64) -> Problem? {
        Estimate(free: free, copyBytes: !isMade && volumeClones == false ? baseDiskBytes : nil).problem
    }
}
