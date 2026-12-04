import BrowserCore
import Foundation
import TunnelCore
import TunnelTransport

/// Checks proxies of the list: does it work — and when it does not, why — where does it exit, how
/// slow is it.
///
/// Two parts, both only ever talking to the proxy:
///   1. the proxy itself, step by step (`ProxyProbe`): its name, a connection, a SOCKS5 and an HTTP
///      handshake at once (the type is found, not taken from the list), the login, a tunnel to the
///      geolocation service, three tunnels for the latency. Each way of failing is its own verdict
///      (`ProxyDiagnosis`) — the port that takes the connection and says nothing among them;
///   2. when it works, the lookup a launch makes (`ProxyGeoLookup`) through it, with the type found:
///      the same geolocation services over HTTPS THROUGH the proxy, with the same
///      `ProxyConfiguration` a profile's data store gets (`ProxyConfigurationFactory`,
///      `allowFailover = false`) — where it exits, its city and network.
/// A dead proxy fails the check; it is never gone around — this Mac's own address is never what a
/// service sees. A proxy whose settings cannot be applied is not checked at all. The lookup has its
/// own URLSession, cookie-less and cache-less, with this Mac's Safari User-Agent.
///
/// PRIVACY: the probe's connections go to the proxy alone (the service is named to the proxy, which
/// resolves and reaches it); the lookup is a request to a third-party service through the proxy.
/// Both only when the user asks for a check (the Proxies section), and the probe when a profile with a
/// proxy starts (`ProfileManager`), to say why it would load nothing.
/// A SOCKS5 proxy's UDP is tried too (`udp`): a UDP association and a STUN request, both to the
/// proxy, and only when its UDP answers, where its pages leave from — Cloudflare's trace through
/// the proxy (`ProxyExitLookup`), as a launch asks.
@MainActor
enum ProxyChecker {
    /// Checks running at once: enough to get through a provider's list quickly, few enough not to
    /// look like a flood to the services (or to the proxies' provider).
    static var concurrentChecks = 8
    /// The lookup through a working proxy has this long to answer.
    static var timeout: TimeInterval = 10
    /// The probe's own limits, per step.
    static var probeTimeouts = ProxyProbe.Timeouts()

    /// The probe as the checker runs it: the tunnel goes to the first geolocation service, the one
    /// the lookup asks next.
    static func probe(latencySamples: Int = 3) -> ProxyProbe {
        let url = ProxyGeoLookup.services.first?.url
        let port = url?.port ?? (url?.scheme == "http" ? 80 : 443)
        return ProxyProbe(targetHost: url?.host ?? "ipinfo.io", targetPort: port, timeouts: probeTimeouts,
                          latencySamples: latencySamples,
                          userAgent: ProfileConfiguration().userAgent(hostSafariVersion: HostSafari.version))
    }

    /// What checking `proxy` finds.
    ///
    /// `latencySamples` and `triesUDP` are what the Proxies section's check measures beside "does
    /// it work, and where does it come out": three tunnels for a latency that is steady, and a
    /// SOCKS5 proxy's UDP. A caller that shows no latency asks for one tunnel — a virtual
    /// machine's start (`VMCenter.checkProxy`), which asks for the UDP: a machine's HTTP/3 and
    /// WebRTC go through the proxy only where it carries UDP.
    static func check(_ proxy: ProxySettings, latencySamples: Int = 3, triesUDP: Bool = true,
                      protocolSelection: ProxyProbe.ProtocolSelection = .discoverBoth) async -> ProxyCheckResult {
        // A proxy a relay of the app's carries — a share link's, an OpenVPN connection — is asked
        // through its relay (`LocalRelays`): the one of a profile running on it, or one started for
        // this check and stopped after it. Never the link's server or the VPN server itself.
        guard let relay = proxy.localRelay, ProxyRoutes.shared.route(for: proxy) == nil else {
            return await checkThrough(proxy, latencySamples: latencySamples, triesUDP: triesUDP, protocolSelection: protocolSelection)
        }
        let time = Date()
        guard (try? proxy.validate()) != nil else { return .dead(.invalidSettings, at: time) }
        let owner = UUID()
        do {
            try await LocalRelays.start(for: proxy, owner: owner)
        } catch {
            // A tunnel the VPN server refused the login of needs credentials; any other relay that
            // did not start is a proxy that does not answer — a link's says its relay did not start.
            let needsCredentials = (error as? LocalRelays.Failure)?.isCredentials == true
            var result = ProxyCheckResult.dead(needsCredentials ? .needsCredentials : .noAnswer, at: time)
            if relay == .xray { result.diagnosis = ProxyDiagnosis(verdict: .relayNotStarted) }
            return result
        }
        let result = await checkThrough(proxy, latencySamples: latencySamples, triesUDP: triesUDP, protocolSelection: protocolSelection)
        LocalRelays.stop(owner: owner)
        return result
    }

    private static func checkThrough(_ proxy: ProxySettings, latencySamples: Int, triesUDP: Bool,
                                     protocolSelection: ProxyProbe.ProtocolSelection) async -> ProxyCheckResult {
        let time = Date()
        // Settings that cannot be applied: nothing is sent at all (there would be nothing to send
        // the lookup through but the direct connection).
        guard (try? proxy.validate()) != nil, let configurations = try? ProxyConfigurationFactory.make(proxy), !configurations.isEmpty else {
            return .dead(.invalidSettings, at: time)
        }
        var check = probe(latencySamples: latencySamples)
        check.protocolSelection = protocolSelection
        var diagnosis = await check.run(proxy)
        // A connection to our own local forwarder says nothing about remote latency.
        if proxy.localRelay != nil {
            diagnosis.connectTimes = nil
            diagnosis.socksGreetingTimes = nil
        }
        // What answered a link's check is its relay, as SOCKS5: the type found is the link's own, so
        // that nothing takes the relay's for it (the list's entry, the field's reading).
        if proxy.kind == .xray, !diagnosis.kinds.isEmpty { diagnosis.kinds = [.xray] }
        guard diagnosis.isWorking else {
            var result = ProxyCheckResult.dead(diagnosis.verdict == .credentialsNeeded ? .needsCredentials : .noAnswer, at: time)
            result.diagnosis = diagnosis
            return result
        }
        // Through it, with the type it answered as.
        let found = diagnosis.transport(for: proxy)
        // A SOCKS5 proxy's UDP, tried for real while the lookup runs: what WebRTC through it would get.
        let asksUDP = triesUDP && found.carriesUDP
        async let udp: ProxyUDPSupport? = asksUDP ? await self.udp(found) : nil
        var result = self.result(of: await lookUp(found), at: time)
        result.diagnosis = diagnosis
        if let median = diagnosis.medianLatency { result.latencyMilliseconds = median }
        let tried = await udp
        if result.isAlive { result.udp = tried }
        return result
    }

    /// Whether a SOCKS5 proxy carries WebRTC, found as a launch finds it (`ProfileManager.proxyUDP`):
    /// one UDP association and a STUN request through it (`ProxyUDPCheck`); when it answers, where
    /// the proxy's TCP leaves from (`ProxyExitLookup`, through the proxy), which its UDP must leave
    /// from too. Only the proxy is talked to; the exit is asked only of a proxy whose UDP answered.
    static func udp(_ proxy: ProxySettings) async -> ProxyUDPSupport {
        // A relay's proxy's UDP goes through its relay's SOCKS5 UDP, as a launch's would (`ProxyRoutes`).
        guard let reach = ProxyRoutes.shared.connectable(proxy), reach.kind == .socks5,
              let port = UInt16(exactly: reach.port), port != 0 else { return .unknown }
        let outcome = await ProxyUDPCheck.run(proxy: SOCKSProxy(host: reach.host, port: port,
                                                                username: reach.username, password: reach.password))
        switch outcome {
        case .unsupported: return .unsupported
        case .inconclusive: return .unknown
        case let .supported(egress):
            let userAgent = ProfileConfiguration().userAgent(hostSafariVersion: HostSafari.version)
            guard let exit = await ProxyExitLookup.lookUp(proxy: proxy, userAgent: userAgent) else { return .exitUnknown }
            return egress.ip == exit ? .supported : .elsewhere
        }
    }

    /// The lookup through `proxy` a check makes; nil when its settings cannot be applied, and then
    /// no request is made at all.
    static func lookUp(_ proxy: ProxySettings) async -> ProxyGeoLookup.Result? {
        guard let configurations = try? ProxyConfigurationFactory.make(proxy), !configurations.isEmpty else { return nil }
        return await ProxyGeoLookup.lookUp(proxy: proxy,
                                           userAgent: ProfileConfiguration().userAgent(hostSafariVersion: HostSafari.version),
                                           timeout: timeout)
    }

    /// The verdict on a lookup: alive when a service's answer came back through the proxy (its exit
    /// IP, country, time zone, city and network when the answer said), dead otherwise, and why.
    static func result(of lookup: ProxyGeoLookup.Result?, at time: Date = Date()) -> ProxyCheckResult {
        guard let lookup else { return .dead(.invalidSettings, at: time) }
        if lookup.proxyRequiresCredentials { return .dead(.needsCredentials, at: time) }
        guard lookup.answered else { return .dead(.noAnswer, at: time) }
        var result = ProxyCheckResult.alive(location: lookup.location, latency: lookup.latency, at: time)
        result.city = lookup.details.city
        result.asn = lookup.details.asn
        result.organization = lookup.details.organization
        return result
    }

    /// Checks several, at most `limit` (`concurrentChecks`) at a time, and hands each result over
    /// as it comes. Cancelling the calling task stops it: what is still running is cancelled and
    /// reported nowhere (a cancelled check says nothing about the proxy).
    static func checkAll(_ proxies: [(id: UUID, proxy: ProxySettings)], limit: Int? = nil,
                         onResult: @escaping (UUID, ProxyCheckResult) -> Void) async {
        var queue = proxies[...]
        await withTaskGroup(of: (UUID, ProxyCheckResult).self) { group in
            for _ in 0..<max(1, limit ?? concurrentChecks) {
                guard let next = queue.popFirst() else { break }
                group.addTask { @MainActor in (next.id, await ProxyChecker.check(next.proxy)) }
            }
            while let (id, result) = await group.next() {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                onResult(id, result)
                if let next = queue.popFirst() {
                    group.addTask { @MainActor in (next.id, await ProxyChecker.check(next.proxy)) }
                }
            }
        }
    }
}
