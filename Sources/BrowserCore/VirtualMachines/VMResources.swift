import Foundation

/// Configured guest resources. This is a budget, independent of current OS memory pressure.
public struct VMResources: Equatable, Sendable {
    public let memoryGB: Int
    public let cores: Int

    public init(profile: VMProfile, hostCores: Int) {
        memoryGB = profile.memoryGB
        cores = min(profile.cores ?? VMRequirements.coresWanted, VMRequirements.cores(hostCores: hostCores))
    }

    public struct Forecast: Equatable, Sendable {
        public let machine: VMResources
        public let hostBytes: Int64
        public let remainingBytes: Int64
        public var guestBytes: Int64 { hostBytes - remainingBytes }
        public var tight: Bool { remainingBytes < VMRequirements.hostReserveBytes }

        /// Pass only the other machines, including any base installation or setup.
        public init(machine: VMResources, hostBytes: Int64, otherMemoryGB: [Int]) {
            self.machine = machine
            self.hostBytes = hostBytes
            remainingBytes = VMRequirements.memoryLeft(hostMemory: hostBytes, runningGB: otherMemoryGB + [machine.memoryGB])
        }
    }
}

extension VMLibrary {
    public var volumeRoom: (free: Int64?, clones: Bool?) {
        var url = root
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        #if os(macOS)
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                            .volumeAvailableCapacityKey, .volumeSupportsFileCloningKey]) else {
            return (nil, nil)
        }
        return (VMStartRoom.free(importantUsage: values.volumeAvailableCapacityForImportantUsage,
                                 available: values.volumeAvailableCapacity.map { Int64($0) }),
                values.volumeSupportsFileCloning)
        #else
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        let free = (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
        return (VMStartRoom.free(importantUsage: nil, available: free), nil)
        #endif
    }

    /// Use the same calculation for the inspector and the fresh check at Start.
    public func startEstimate(for id: UUID) -> VMStartRoom.Estimate {
        let room = volumeRoom
        let copy = room.clones == false && !machine(for: id).isComplete
        return .init(free: room.free, copyBytes: copy ? Self.allocatedSize(of: baseDirectory) : nil)
    }
}
