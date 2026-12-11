#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// An IPv4 or IPv6 address inside the tunnel, as bytes in network order.
public struct TunnelAddress: Hashable, Sendable, CustomStringConvertible {
    public enum Family: Int32, Sendable { case v4 = 4, v6 = 6 }

    public let family: Family
    /// 4 bytes for IPv4, 16 for IPv6.
    public let bytes: [UInt8]

    public init?(family: Family, bytes: [UInt8]) {
        guard bytes.count == (family == .v4 ? 4 : 16) else { return nil }
        self.family = family
        self.bytes = bytes
    }

    /// A literal ("10.8.0.1", "fd00::1"); nil for anything else, a host name included.
    public init?(_ text: String) {
        var trimmed = Substring(text)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") { trimmed = trimmed.dropFirst().dropLast() }
        guard !trimmed.isEmpty, trimmed.count <= 64, !trimmed.contains("%") else { return nil }
        var four = in_addr()
        if inet_pton(AF_INET, String(trimmed), &four) == 1 {
            self.family = .v4
            self.bytes = withUnsafeBytes(of: &four) { Array($0) }
            return
        }
        var six = in6_addr()
        if inet_pton(AF_INET6, String(trimmed), &six) == 1 {
            self.family = .v6
            self.bytes = withUnsafeBytes(of: &six) { Array($0) }
            return
        }
        return nil
    }

    /// Resolve the outer VPN server only, before starting the tunnel. Names requested
    /// by the guest are resolved separately, through the tunnel.
    public static func resolveServer(_ host: String, family: Family? = nil) -> TunnelAddress? {
        if let literal = TunnelAddress(host) {
            return family == nil || family == literal.family ? literal : nil
        }
        var hints = addrinfo()
        hints.ai_socktype = TunnelSystem.streamType
        switch family {
        case .v4: hints.ai_family = AF_INET
        case .v6: hints.ai_family = AF_INET6
        case nil: hints.ai_family = AF_UNSPEC
        }
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }
        var four: TunnelAddress?
        var six: TunnelAddress?
        var entry: UnsafeMutablePointer<addrinfo>? = first
        while let current = entry {
            if let socketAddress = current.pointee.ai_addr, Int(current.pointee.ai_addrlen) <= MemoryLayout<sockaddr_storage>.size {
                var storage = sockaddr_storage()
                memcpy(&storage, socketAddress, Int(current.pointee.ai_addrlen))
                if let endpoint = TunnelSystem.endpoint(of: storage) {
                    // An answer that is this Mac itself would make the forwarder a way back in.
                    if !TunnelSystem.isLoopback(endpoint.address) && !endpoint.address.isAny {
                        if endpoint.address.family == .v4, four == nil { four = endpoint.address }
                        if endpoint.address.family == .v6, six == nil { six = endpoint.address }
                    }
                }
            }
            entry = current.pointee.ai_next
        }
        return four ?? six
    }

    public var isAny: Bool { bytes.allSatisfy { $0 == 0 } }

    public var description: String {
        var buffer = [CChar](repeating: 0, count: 64)
        let ok: Bool = bytes.withUnsafeBufferPointer { source in
            inet_ntop(family == .v4 ? AF_INET : AF_INET6, source.baseAddress, &buffer, socklen_t(buffer.count)) != nil
        }
        guard ok else { return "?" }
        return String(cString: buffer)
    }
}
