import Foundation

/// A guest-reported sample, for display only. Never use these values for
/// admission, allocation or billing. The guest can write anything in the share.
public struct VMGuestUsage: Equatable, Sendable {
    public let cpuPercent: Int
    public let active: UInt64
    public let wired: UInt64
    public let compressed: UInt64

    public init?(_ reply: String, request: String) {
        let parts = reply.split(whereSeparator: \.isWhitespace)
        guard parts.count == 5, parts[0] == request,
              parts.dropFirst().allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let cpu = Int(parts[1]), cpu <= 100,
              let active = UInt64(parts[2]), let wired = UInt64(parts[3]), let compressed = UInt64(parts[4]),
              max(active, wired, compressed) <= (1 << 40) else { return nil }
        self.cpuPercent = cpu
        self.active = active
        self.wired = wired
        self.compressed = compressed
    }

    /// A fresh ID per interval rejects old replies after sleep, switching
    /// machines and reopening the inspector. No reliance on the guest clock.
    public static func sample(_ files: VMLibrary.MachineFiles) async throws -> Self? {
        try await sampler.sample(files)
    }

    // Keep share I/O off the UI actor even if the caller inherits main isolation.
    private static let sampler = Reader()
    private actor Reader {
        func sample(_ files: VMLibrary.MachineFiles) async throws -> VMGuestUsage? {
            try Task.checkCancellation()
            let request = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let question = files.share.appendingPathComponent("lumen-usage-request")
            let answer = files.share.appendingPathComponent("lumen-usage")
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(20))
            try VMShareFile.write(Data(request.utf8), to: question, stagingIn: files.directory)
            while clock.now < deadline {
                try await Task.sleep(for: .milliseconds(500))
                guard clock.now < deadline else { return nil }
                if case .success(let reply) = VMShareFile.read(answer, maximumBytes: 160),
                   let value = VMGuestUsage(reply, request: request) { return value }
            }
            return nil
        }
    }
}
