import BrowserCore
import Foundation
import Network

/// Maps `ProxySettings` onto Network.framework `ProxyConfiguration`, which WebKit applies
/// per data store via `WKWebsiteDataStore.proxyConfigurations` (macOS 14+).
///
/// What this covers (native, enforced by WebKit's network process for that data store):
///   * HTTP and HTTPS loads, WebSockets, fetch/XHR, service-worker fetches, media loads.
///   * `allowFailover = false`: if the proxy is unreachable, loads fail instead of
///     silently going direct (fail-closed).
///   * DNS: with HTTP CONNECT the hostname is sent to the proxy in the CONNECT request;
///     with SOCKS5 Network.framework sends the hostname (remote resolution). Verify on
///     your setup with a packet capture (`sudo tcpdump -i any port 53`), as Apple does not
///     document this explicitly.
///   * QUIC: with a proxy WebKit's loads stay on HTTP/2 through it; HTTP/3 is not used
///     (measured by `scripts/leak_check.py` against a site that offers HTTP/3).
///
/// What it does NOT cover (platform limitations):
///   * WebRTC (STUN, TURN over UDP or TCP, media): WebKit opens those sockets itself, without
///     the proxy. A proxied profile runs with WebRTC off, or relay-only through the app's relay
///     for a SOCKS5 proxy, held there by the network guard (`WebRTCGate`, docs/TUNNEL.md).
///   * Traffic the app process itself makes outside WebKit (none in this prototype besides sync).
///   * WebKit's Safe Browsing lookups (made by the system outside the data store); this is
///     why `safeBrowsingEnabled` defaults to false.
///   * DNS prefetching of link hostnames before navigation (WebKit may resolve via the system
///     resolver). There is no public switch to disable DNS prefetch in WKWebView.
enum ProxyConfigurationFactory {
    /// `[]` only for "no proxy configured". A configured proxy that cannot be applied throws:
    /// returning `[]` would mean a direct connection, i.e. fail-open.
    static func make(_ settings: ProxySettings?) throws -> [ProxyConfiguration] {
        guard let settings else { return [] }
        try settings.validate() // a bare host name or IP, port 1–65535, consistent credentials
        // A proxy a relay of the app's carries — a share link's, an OpenVPN connection — is its relay
        // (SOCKS5 on 127.0.0.1, `ProxyRoutes`), and with no relay running for it, a proxy that does
        // not exist: never `[]`, which would be direct, and never the link's server or the VPN
        // server, which only the relay may talk to (docs/TUNNEL.md, "Relays").
        if settings.localRelay != nil {
            guard let route = ProxyRoutes.shared.connectable(settings), route.localRelay == nil else { return [deadProxy] }
            return try make(route)
        }
        guard let port = NWEndpoint.Port(rawValue: UInt16(settings.port)) else {
            throw CoreError.invalidConfiguration("proxy port \(settings.port)")
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(settings.host), port: port)

        var configuration: ProxyConfiguration
        switch settings.kind {
        case .httpConnect:
            configuration = ProxyConfiguration(httpCONNECTProxy: endpoint,
                                               tlsOptions: settings.tlsToProxy ? NWProtocolTLS.Options() : nil)
        case .socks5:
            configuration = ProxyConfiguration(socksv5Proxy: endpoint)
        case .xray, .pptp:
            // Taken to its relay above.
            return [deadProxy]
        }
        if let username = settings.username, let password = settings.password {
            // Also answered by BrowserTab when WebKit forwards the proxy's auth challenge.
            configuration.applyCredential(username: username, password: password)
        }
        configuration.allowFailover = false
        configuration.excludedDomains = settings.excludedDomains
        return [configuration]
    }

    /// The login a challenge from `settings`'s proxy is answered with: for a proxy a relay of the
    /// app's carries, its relay's (`ProxyRoutes`) — never the link's secret or the VPN's own login,
    /// which only the relay uses; none while no relay runs for it. Any other proxy's own.
    static func credential(for settings: ProxySettings?) -> URLCredential? {
        guard let settings, let reach = ProxyRoutes.shared.connectable(settings), reach.localRelay == nil,
              let username = reach.username else { return nil }
        return URLCredential(user: username, password: reach.password ?? "", persistence: .forSession)
    }

    /// A proxy nothing listens at, failover off: every load through it fails.
    static var deadProxy: ProxyConfiguration {
        var dead = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 1))
        dead.allowFailover = false
        return dead
    }

    /// For the app's own requests about a profile's proxy (where it exits): through the proxy
    /// whatever the profile's bypass list says. A request that went around it would come from this
    /// Mac's own address — and be answered with it.
    static func makeWithoutBypass(_ settings: ProxySettings) throws -> [ProxyConfiguration] {
        var settings = settings
        settings.excludedDomains = []
        return try make(settings)
    }
}
