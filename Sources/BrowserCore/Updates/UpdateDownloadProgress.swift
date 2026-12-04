import Foundation

public struct UpdateDownloadProgress: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case downloading, stalled, retrying, checking }
    public let received: Int64
    public let total: Int64
    public let bytesPerSecond: Double?
    public let phase: Phase

    public init(received: Int64, total: Int64, bytesPerSecond: Double? = nil, phase: Phase = .downloading) {
        self.received = received
        self.total = total
        self.bytesPerSecond = bytesPerSecond
        self.phase = phase
    }

    public var fraction: Double? {
        guard total > 0, received > 0 else { return nil }
        return min(1, Double(received) / Double(total))
    }

    public var remaining: TimeInterval? {
        guard phase == .downloading, total > received, let speed = bytesPerSecond, speed > 0 else { return nil }
        return Double(total - received) / speed
    }
}

/// Sample on the UI polling interval, using monotonic time. A resumed prefix was
/// already on disk and contributes no bytes to this connection's speed.
struct UpdateTransferRate {
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    private var lastChange: TimeInterval = 0

    mutating func sample(_ bytes: Int64, total: Int64, at now: TimeInterval) -> UpdateDownloadProgress {
        if let last = samples.last, bytes < last.bytes || now < last.time { samples.removeAll() }
        if samples.last?.bytes != bytes {
            if now - lastChange >= 5, let last = samples.last { samples = [last] }
            lastChange = now
        }
        samples.append((now, bytes))
        while samples.count > 1 && samples[1].time <= now - 8 { samples.removeFirst() }
        if now - lastChange >= 5, bytes < total {
            return .init(received: bytes, total: total, phase: .stalled)
        }
        let first = samples[0]
        let elapsed = now - first.time
        let rate = elapsed >= 1 && bytes > first.bytes ? Double(bytes - first.bytes) / elapsed : nil
        return .init(received: bytes, total: total, bytesPerSecond: rate)
    }
}
