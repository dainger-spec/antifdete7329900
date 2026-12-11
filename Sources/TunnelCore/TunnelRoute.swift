import Foundation

/// A profile's way out for WebRTC: the TURN server the profile's pages are pointed at (on
/// 127.0.0.1, in the app's own process, `WebRTCRelays`, which takes allocations only from sockets of
/// the profile's process), the credentials only those pages are given, and the profile's SOCKS5
/// proxy the relayed UDP leaves through. One route per running profile, each
/// with its own server, credentials and proxy: profiles behind different proxies relay side by side.
public struct TunnelRoute: Codable, Equatable, Sendable {
    /// Random per profile launch; the extension never learns which profile it is.
    public var id: String
    public var relayIPv4: IPAddr
    public var relayIPv6: IPAddr
    public var port: UInt16
    public var realm: String
    public var username: String
    public var password: String
    public var proxy: SOCKSProxy
    /// STUN servers ("host:port") asked, through the proxy, for the proxy's public UDP address —
    /// the relayed address pages see. Names are resolved by the proxy.
    public var stunServers: [String]
    /// The same for an IPv6 relayed address: IPv6 literals, so the probe can only succeed when the
    /// proxy itself reaches the IPv6 Internet.
    public var stunServersIPv6: [String]
    /// Public TCP address found through the proxy at launch.
    public var exit: IPAddr?
    /// Mobile SOCKS5 proxies may assign a different IPv4 address to each association.
    public var rotatingWebRTCExit: Bool?

    /// Called only with a mapping obtained from STUN over this proxy's UDP association.
    public func acceptsVerifiedEgress(_ address: SocketAddress) -> Bool {
        guard let exit, address.port != 0 else { return false }
        if rotatingWebRTCExit == true {
            return address.family == .v4 && address.ip.isGlobalUnicast
        }
        return address.ip == exit
    }

    public init(id: String, relayIPv4: IPAddr, relayIPv6: IPAddr, port: UInt16 = TunnelAddressing.turnPort,
                realm: String = TunnelAddressing.realm, username: String, password: String, proxy: SOCKSProxy,
                stunServers: [String] = TunnelAddressing.defaultSTUNServers,
                stunServersIPv6: [String] = TunnelAddressing.defaultSTUNServersIPv6, exit: IPAddr? = nil,
                rotatingWebRTCExit: Bool? = nil) {
        self.id = id
        self.relayIPv4 = relayIPv4
        self.relayIPv6 = relayIPv6
        self.port = port
        self.realm = realm
        self.username = username
        self.password = password
        self.proxy = proxy
        self.stunServers = stunServers
        self.stunServersIPv6 = stunServersIPv6
        self.exit = exit
        self.rotatingWebRTCExit = rotatingWebRTCExit
    }

    /// The TURN URLs a page of this profile is given (UDP only, IPv4 and IPv6).
    public var turnURLs: [String] {
        ["turn:\(relayIPv4):\(port)?transport=udp", "turn:[\(relayIPv6)]:\(port)?transport=udp"]
    }

    public var endpoints: [SocketAddress] {
        [SocketAddress(ip: relayIPv4, port: port), SocketAddress(ip: relayIPv6, port: port)]
    }
}

public struct SOCKSProxy: Codable, Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public var username: String?
    public var password: String?

    public init(host: String, port: UInt16, username: String? = nil, password: String? = nil) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
    }

    public var credentials: SOCKS5.Credentials? {
        guard let username, let password, !username.isEmpty else { return nil }
        return SOCKS5.Credentials(username: username, password: password)
    }
}

/// Addresses and names of the relay. The TEST-NET-1 /24 and the unique-local /64 were the packet
/// tunnel's virtual relays (until 2 November 2026); the TURN server still refuses them as peers, and
/// the tests use them as relay addresses.
public enum TunnelAddressing {
    /// TEST-NET-1 (RFC 5737): never routed on the Internet, never handed out on a LAN. Not the
    /// benchmarking range 198.18.0.0/15, which sing-box, Clash and Surge use for their fake IPs:
    /// a more specific route of ours there would take traffic of theirs.
    public static let ipv4Network = IPAddr("192.0.2.0")!
    public static let ipv4PrefixLength = 24
    public static let ipv4Mask = "255.255.255.0"
    /// The tunnel interface's own address (not a relay).
    public static let ipv4Interface = IPAddr("192.0.2.1")!
    /// A unique-local IPv6 /64 (RFC 4193, random global ID).
    public static let ipv6Network = IPAddr("fd6b:3a1c:94e2:1::")!
    public static let ipv6PrefixLength = 64
    public static let ipv6Interface = IPAddr("fd6b:3a1c:94e2:1::1")!
    public static let turnPort: UInt16 = 3478
    public static let realm = "privacybrowser.relay"
    // A SOCKS5 proxy may resolve both names to IPv6. Also probe Cloudflare's A record so the
    // IPv4 relay can be verified through the same SOCKS5 association.
    public static let defaultSTUNServers = ["stun.cloudflare.com:3478", "stun.l.google.com:19302", "162.159.207.0:3478"]
    /// The AAAA records of the two names above (October 2026).
    public static let defaultSTUNServersIPv6 = ["[2606:4700:49::]:3478", "[2001:4860:4864:5:8000::1]:19302"]
    /// Relay slots: host numbers 10…249 of the /24 (and the same in the /64).
    public static let slots = 0..<240

    public static func relayIPv4(slot: Int) -> IPAddr {
        IPAddr(bytes: Array(ipv4Network.bytes[0..<3]) + [UInt8(10 + slot)])!
    }

    public static func relayIPv6(slot: Int) -> IPAddr {
        IPAddr(bytes: Array(ipv6Network.bytes[0..<15]) + [UInt8(10 + slot)])!
    }
}
