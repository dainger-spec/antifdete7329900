#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import XCTest
@testable import BrowserCore

/// The probe (`ProxyProbe`) against real servers on the loopback interface, one per way a proxy
/// can behave — the states the Proxies screen must tell apart: a silent proxy (today's case: the
/// port open, no handshake), one that closes at once, a refused port, a name that does not resolve,
/// SOCKS5 and HTTP proxies with and without a login, right and wrong credentials, a proxy that
/// cannot reach the site, an HTTP proxy that refuses this Mac (403), a port that speaks both, and
/// something that is no proxy at all.
final class ProxyProbeTests: XCTestCase {
    /// Short timeouts: the servers are on this machine.
    let probe = ProxyProbe(targetHost: "geo.probe.invalid", targetPort: 443,
                           timeouts: .init(resolve: 3, connect: 2, answer: 1.5, grace: 0.5), latencySamples: 3)

    private func proxy(_ kind: ProxySettings.Kind, _ server: FakeProxyServer, user: String? = nil, password: String? = nil) -> ProxySettings {
        ProxySettings(kind: kind, host: "127.0.0.1", port: server.port, username: user, password: password)
    }

    private func loopback(_ server: FakeProxyServer) throws -> ProbeSocket.Address {
        guard case let .addresses(addresses) = ProbeSocket.resolve("127.0.0.1", port: server.port, timeout: 2) else {
            throw POSIXError(.EADDRNOTAVAIL)
        }
        return try XCTUnwrap(addresses.first)
    }

    func testGatewayPoolKeepsTheEndpointThatOpenedATunnel() throws {
        for kind in [ProxySettings.Kind.httpConnect, .socks5] {
            let wrong = try FakeProxyServer(.closeAtOnce)
            let healthy = try FakeProxyServer(kind == .socks5 ? .socks5(login: ("u", "p")) : .http(login: ("u", "p"), status: 200))
            defer { wrong.stop(); healthy.stop() }
            let settings = ProxySettings(kind: kind, host: "pool.example", port: healthy.port,
                                         username: "u", password: "p", excludedDomains: ["intranet.example"])
            var launch = probe
            launch.protocolSelection = .configured
            launch.latencySamples = 1
            // Two listeners on loopback stand in for the two endpoints of a DNS answer.
            let diagnosis = try launch.diagnose(settings, at: [loopback(wrong), loopback(healthy)])
            XCTAssertEqual(diagnosis.verdict, .works)
            XCTAssertEqual(healthy.acceptedConnections, 1)
            let transport = diagnosis.transport(for: settings)
            var expected = settings
            expected.host = "127.0.0.1"
            XCTAssertEqual(transport, expected)
            XCTAssertEqual(launch.runNow(transport).verdict, .works)
            XCTAssertEqual(healthy.acceptedConnections, 2)
            // The child's launch pipe carries the selection, a saved report never does.
            let gateway = try XCTUnwrap(diagnosis.gateway)
            let record = try ProxyRoutes.encodeRecord([:], gateway: gateway)
            let child = try ProxyRoutes.readLaunchRecord(XrayLinkProxyTests.reader(record))
            XCTAssertEqual(child.gateway?.transport(for: settings), expected)
            let saved = try JSONDecoder().decode(ProxyDiagnosis.self, from: JSONEncoder().encode(diagnosis))
            XCTAssertEqual(saved.transport(for: settings), settings)
            var otherAccount = settings
            otherAccount.username = "other"
            XCTAssertEqual(gateway.transport(for: otherAccount), otherAccount)
            var tls = settings
            tls.tlsToProxy = true
            XCTAssertEqual(gateway.transport(for: tls), tls)
        }
    }

    func testGatewayPoolRetriesHTTP400ButStopsOnExplicitAccessRefusals() throws {
        let healthy = try FakeProxyServer(.http(login: nil, status: 200))
        defer { healthy.stop() }
        var launch = probe
        launch.protocolSelection = .configured
        launch.latencySamples = 1
        let settings = ProxySettings(kind: .httpConnect, host: "pool.example", port: healthy.port)
        for (status, expected) in [(400, ProxyDiagnosis.Verdict.works), (403, .refusedByProxy), (407, .credentialsNeeded)] {
            let first = try FakeProxyServer(.http(login: nil, status: status))
            defer { first.stop() }
            let before = healthy.acceptedConnections
            let diagnosis = try launch.diagnose(settings, at: [loopback(first), loopback(healthy)])
            XCTAssertEqual(diagnosis.verdict, expected)
            XCTAssertEqual(healthy.acceptedConnections - before, expected == .works ? 1 : 0)
        }
        let rejecting = try FakeProxyServer(.http(login: ("u", "p"), status: 200))
        defer { rejecting.stop() }
        var login = settings
        login.username = "u"
        login.password = "wrong"
        let before = healthy.acceptedConnections
        XCTAssertEqual(try launch.diagnose(login, at: [loopback(rejecting), loopback(healthy)]).verdict, .credentialsRejected)
        XCTAssertEqual(healthy.acceptedConnections, before)
        XCTAssertNil(ProxyGateway(proxy: settings, address: "240.0.0.92"))
    }

    // MARK: The states that must differ

    func testTodaysCaseAPortThatTakesTheConnectionAndSaysNothingIsSilent() throws {
        let server = try FakeProxyServer(.silent)
        defer { server.stop() }
        for kind in ProxySettings.Kind.allCases {
            let settings = proxy(kind, server, user: "u", password: "p")
            let diagnosis = probe.runNow(settings)
            if settings.localRelay != nil {
                XCTAssertEqual(diagnosis.verdict, .relayNotStarted, "\(kind)")
                XCTAssertNil(diagnosis.connectedAddress)
                continue
            }
            XCTAssertEqual(diagnosis.verdict, .silent, "\(kind)")
            XCTAssertEqual(diagnosis.failedStep, 3)
            XCTAssertEqual(diagnosis.connectedAddress, "127.0.0.1")
            XCTAssertTrue(diagnosis.kinds.isEmpty)
        }
    }

    func testAPortThatClosesAtOnceIsToldFromASilentOne() throws {
        let server = try FakeProxyServer(.closeAtOnce)
        defer { server.stop() }
        XCTAssertEqual(probe.runNow(proxy(.socks5, server)).verdict, .closedWithoutAnswer)
    }

    func testARefusedConnectionAndANameThatDoesNotResolve() throws {
        let port = try FakeProxyServer.closedPort()
        let refused = probe.runNow(ProxySettings(kind: .socks5, host: "127.0.0.1", port: port))
        XCTAssertEqual(refused.verdict, .refused)
        XCTAssertEqual(refused.failedStep, 2)
        let unknown = probe.runNow(ProxySettings(kind: .httpConnect, host: "no-such-proxy.invalid", port: 1080))
        // A resolver that cannot be asked at all (no network) is said apart from a name it does not know.
        if unknown.verdict == .substituteDNS {
            XCTAssertTrue(SubstituteDNS.isSubstitute(try XCTUnwrap(unknown.connectedAddress)))
        } else {
            XCTAssertTrue([.hostNotFound, .resolverFailed].contains(unknown.verdict), "\(unknown)")
        }
        XCTAssertEqual(unknown.failedStep, 1)
    }

    /// A VPN whose DNS answers every name with a substitute address (fake IP), a name that does not
    /// exist too: what fails afterwards at that address is said as that, not as a proxy that
    /// refuses, closes or says nothing.
    func testAVPNsSubstituteAddressesAreToldApart() {
        for address in ["198.18.0.1", "198.19.255.254", "240.0.0.91", "255.255.255.255", "::ffff:198.18.0.7", "::FFFF:240.0.0.1"] {
            XCTAssertTrue(SubstituteDNS.isSubstitute(address), address)
        }
        for address in ["198.17.255.255", "198.20.0.1", "239.255.255.255", "203.0.113.5", "127.0.0.1", "10.0.0.1",
                        "100.64.0.1", "2001:db8::5", "fc00::1", "::1", "198.18.0", "198.18.0.256", "240.0.0.91.1",
                        "proxy.example", ""] {
            XCTAssertFalse(SubstituteDNS.isSubstitute(address), address)
        }

        let fake = ["240.0.0.91"]
        for verdict: ProxyDiagnosis.Verdict in [.refused, .unreachable, .connectTimeout, .silent, .closedWithoutAnswer] {
            let said = ProxyProbe.substituted(ProxyDiagnosis(verdict: verdict), addresses: fake)
            XCTAssertEqual(said.verdict, .substituteDNS, "\(verdict)")
            XCTAssertEqual(said.connectedAddress, "240.0.0.91", "\(verdict)")
            XCTAssertEqual(said.failedStep, 1)
            XCTAssertFalse(said.isWorking)
        }
        // The connection taken, at the second address: that one is said.
        XCTAssertEqual(ProxyProbe.substituted(ProxyDiagnosis(verdict: .closedWithoutAnswer, connectedAddress: "198.18.0.9"),
                                              addresses: ["198.18.0.8", "198.18.0.9"]).connectedAddress, "198.18.0.9")
        // Something answered: the VPN reached a real host by its name, and what it said stands.
        for verdict: ProxyDiagnosis.Verdict in [.works, .reachable, .notAProxy, .credentialsNeeded, .credentialsRejected,
                                                .refusedByProxy, .noUpstream] {
            XCTAssertEqual(ProxyProbe.substituted(ProxyDiagnosis(verdict: verdict), addresses: fake).verdict, verdict)
        }
        // One real address among them is a real answer; no address, nothing to say.
        XCTAssertEqual(ProxyProbe.substituted(ProxyDiagnosis(verdict: .refused), addresses: ["240.0.0.91", "203.0.113.5"]).verdict, .refused)
        XCTAssertEqual(ProxyProbe.substituted(ProxyDiagnosis(verdict: .refused), addresses: []).verdict, .refused)

        // An address written in the settings is not a resolver's answer: what fails there keeps its verdict.
        for host in ["198.18.0.1", "240.0.0.91", "2001:db8::5"] {
            XCTAssertTrue(ProbeSocket.isNumeric(host), host)
        }
        for host in ["proxy.example", "no-such-proxy.invalid", ""] {
            XCTAssertFalse(ProbeSocket.isNumeric(host), host)
        }
    }

    func testSomethingThatIsNoProxyIsSaidSoWithWhatItAnswered() throws {
        let server = try FakeProxyServer(.banner("SSH-2.0-OpenSSH_9.6\r\n"))
        defer { server.stop() }
        let diagnosis = probe.runNow(proxy(.socks5, server))
        XCTAssertEqual(diagnosis.verdict, .notAProxy)
        XCTAssertEqual(diagnosis.answer, "SSH-2.0-OpenSSH_9.6")
    }

    func testConnectionTimeExcludesSlowTunnelResponse() throws {
        // Reproduce a roughly 1.8 s tunnel without slowing down the usual suite.
        let slow = ProcessInfo.processInfo.environment["LUMEN_TEST_SLOW_PROXY"] == "1"
        let delay: TimeInterval = slow ? 1.8 : 0.25
        for kind in [ProxySettings.Kind.httpConnect, .socks5] {
            let server = try FakeProxyServer(.delayedWorkingProtocol(kind, delay: delay))
            defer { server.stop() }
            var check = probe
            check.timeouts.answer = delay + 1.5
            check.protocolSelection = .configured
            let result = check.runNow(proxy(kind, server))
            let tcp = try XCTUnwrap(result.connectTimes)
            XCTAssertEqual(tcp.count, 3)
            XCTAssertEqual(server.acceptedConnections, 3)
            XCTAssertEqual(result.latencies.count, tcp.count)
            for (total, connect) in zip(result.latencies, tcp) {
                XCTAssertGreaterThanOrEqual(connect, 1)
                XCTAssertGreaterThanOrEqual(total - connect, Int(delay * 1000) - 30)
            }
            // The list and the open profile read the saved result, sometimes much later.
            let checkResult = ProxyCheckResult(latencyMilliseconds: result.medianLatency, diagnosis: result)
            let persisted = try JSONDecoder().decode(ProxyCheckResult.self, from: JSONEncoder().encode(checkResult))
            let tcpMedian = try XCTUnwrap(persisted.proxyConnectMilliseconds)
            let shown = try XCTUnwrap(persisted.proxyTimingMilliseconds)
            let tunnel = try XCTUnwrap(persisted.latencyMilliseconds)
            XCTAssertEqual(tcpMedian, tcp.sorted()[1])
            if kind == .socks5 {
                XCTAssertEqual(persisted.diagnosis?.socksGreetingTimes?.count, 3)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(persisted.proxyTimingMilliseconds), Int(delay * 1000) - 30)
                var legacy = persisted
                legacy.diagnosis?.socksGreetingTimes = nil
                XCTAssertNil(legacy.proxyTimingMilliseconds)
            } else {
                XCTAssertEqual(shown, tcpMedian)
            }
            XCTAssertGreaterThanOrEqual(tunnel - tcpMedian, Int(delay * 1000) - 30)
            if slow { print("Local \(kind) TCP \(tcp), tunnel \(result.latencies), displayed \(shown) ms") }
        }
    }

    // MARK: SOCKS5

    func testASOCKS5ProxyIsFoundWhateverTheListSaysAndTheTargetIsNamedToIt() throws {
        let server = try FakeProxyServer(.socks5(login: nil))
        defer { server.stop() }
        // Listed as HTTP: the probe finds what it is.
        let diagnosis = probe.runNow(proxy(.httpConnect, server))
        XCTAssertEqual(diagnosis.verdict, .works)
        XCTAssertEqual(diagnosis.kinds, [.socks5])
        XCTAssertEqual(diagnosis.transport(for: proxy(.httpConnect, server)), proxy(.socks5, server))
        XCTAssertEqual(diagnosis.authentication, .notRequired)
        XCTAssertEqual(diagnosis.latencyAttempts, 3)
        XCTAssertEqual(diagnosis.latencies.count, 3, "\(diagnosis)")
        XCTAssertNotNil(diagnosis.medianLatency)
        // The target goes to the proxy by name (address type 3): this Mac resolves nothing of it.
        XCTAssertTrue(server.socksTargets.allSatisfy { $0 == "3 geo.probe.invalid:443" }, "\(server.socksTargets)")
        XCTAssertFalse(server.socksTargets.isEmpty)
    }

    func testASOCKS5LoginIsNeededTakenOrRefused() throws {
        let server = try FakeProxyServer(.socks5(login: ("pb-user", "pb-pass")))
        defer { server.stop() }
        let none = probe.runNow(proxy(.socks5, server))
        XCTAssertEqual(none.verdict, .credentialsNeeded)
        XCTAssertEqual(none.authentication, .missing)
        XCTAssertEqual(none.kinds, [.socks5])
        let wrong = probe.runNow(proxy(.socks5, server, user: "pb-user", password: "nope"))
        XCTAssertEqual(wrong.verdict, .credentialsRejected)
        XCTAssertEqual(wrong.authentication, .rejected)
        XCTAssertEqual(wrong.failedStep, 4)
        let right = probe.runNow(proxy(.socks5, server, user: "pb-user", password: "pb-pass"))
        XCTAssertEqual(right.verdict, .works)
        XCTAssertEqual(right.authentication, .accepted)
        // The password is the proxy's to know: it is in no part of the diagnosis.
        let encoded = String(decoding: try JSONEncoder().encode([none, wrong, right]), as: UTF8.self)
        XCTAssertFalse(encoded.contains("pb-pass") || encoded.contains("nope") || encoded.contains("pb-user"), encoded)
    }

    func testASOCKS5ProxyThatCannotReachTheSiteOrSaysNothingAfterTheLogin() throws {
        let refusing = try FakeProxyServer(.socks5(login: nil, connectReply: 0x05))
        defer { refusing.stop() }
        let refused = probe.runNow(proxy(.socks5, refusing))
        XCTAssertEqual(refused.verdict, .noUpstream)
        XCTAssertEqual(refused.answer, "SOCKS5 reply 0x05: connection refused")
        XCTAssertEqual(refused.failedStep, 5)
        let stalling = try FakeProxyServer(.socks5(login: nil, silentAfterGreeting: true))
        defer { stalling.stop() }
        XCTAssertEqual(probe.runNow(proxy(.socks5, stalling)).verdict, .noUpstream)
    }

    // MARK: HTTP CONNECT

    func testAnHTTPProxyIsFoundAndItsLoginIsNeededTakenOrRefused() throws {
        let open = try FakeProxyServer(.http(login: nil, status: 200))
        defer { open.stop() }
        let works = probe.runNow(proxy(.socks5, open))
        XCTAssertEqual(works.verdict, .works)
        XCTAssertEqual(works.kinds, [.httpConnect])
        XCTAssertEqual(works.transport(for: proxy(.socks5, open)), proxy(.httpConnect, open))
        XCTAssertEqual(works.answer, "HTTP/1.1 200 Connection Established")
        XCTAssertTrue(open.httpTargets.allSatisfy { $0 == "geo.probe.invalid:443" }, "\(open.httpTargets)")

        let guarded = try FakeProxyServer(.http(login: ("pb-user", "pb-pass"), status: 200))
        defer { guarded.stop() }
        XCTAssertEqual(probe.runNow(proxy(.httpConnect, guarded)).verdict, .credentialsNeeded)
        let wrong = probe.runNow(proxy(.httpConnect, guarded, user: "pb-user", password: "wrong"))
        XCTAssertEqual(wrong.verdict, .credentialsRejected)
        XCTAssertEqual(wrong.answer, "HTTP/1.1 407 Proxy Authentication Required")
        let right = probe.runNow(proxy(.httpConnect, guarded, user: "pb-user", password: "pb-pass"))
        XCTAssertEqual(right.verdict, .works)
        XCTAssertEqual(right.authentication, .accepted)
    }

    func testAnHTTPProxyThatRefusesThisMacOrCannotReachTheSiteOrIsNoProxy() throws {
        let forbidding = try FakeProxyServer(.http(login: nil, status: 403))
        defer { forbidding.stop() }
        let forbidden = probe.runNow(proxy(.httpConnect, forbidding))
        XCTAssertEqual(forbidden.verdict, .refusedByProxy)
        XCTAssertEqual(forbidden.answer, "HTTP/1.1 403 Forbidden")
        let gateway = try FakeProxyServer(.http(login: nil, status: 502))
        defer { gateway.stop() }
        XCTAssertEqual(probe.runNow(proxy(.httpConnect, gateway)).verdict, .noUpstream)
        let webServer = try FakeProxyServer(.http(login: nil, status: 405))
        defer { webServer.stop() }
        XCTAssertEqual(probe.runNow(proxy(.httpConnect, webServer)).verdict, .notAProxy)
    }

    func testSingleSampleReusesTheReachabilityConnectionForEitherPreferredProtocol() throws {
        for kind: ProxySettings.Kind in [.socks5, .httpConnect] {
            let server = try FakeProxyServer(.mixed)
            defer { server.stop() }
            var check = probe
            check.latencySamples = 1
            let result = check.runNow(proxy(kind, server))
            XCTAssertEqual(result.verdict, .works)
            XCTAssertEqual(result.kinds.first, kind)
            XCTAssertEqual(result.latencies.count, 1)
            XCTAssertEqual(server.acceptedConnections, 2)
        }
    }

    func testQuickRefusalAllowsTheWorkingProtocolItsNormalDeadline() throws {
        for kind: ProxySettings.Kind in [.httpConnect, .socks5] {
            let server = try FakeProxyServer(.delayedWorkingProtocol(kind))
            defer { server.stop() }
            var check = probe
            check.timeouts.grace = 0.03
            check.latencySamples = 1
            let result = check.runNow(proxy(kind, server))
            XCTAssertEqual(result.verdict, .works, "\(kind)")
            XCTAssertEqual(result.kinds.first, kind)
        }
    }

    func testLaunchSendsOnlyTheConfiguredHandshakeWhenItWorks() throws {
        for mode: ProxyProbe.ProtocolSelection in [.configured, .configuredThenAlternative] {
            for kind: ProxySettings.Kind in [.socks5, .httpConnect] {
                let server = try FakeProxyServer(.mixed)
                defer { server.stop() }
                var check = probe
                check.latencySamples = 1
                check.protocolSelection = mode
                let result = check.runNow(proxy(kind, server, user: "test", password: "test"))
                XCTAssertEqual(result.verdict, .works)
                XCTAssertEqual(result.kinds, [kind])
                XCTAssertEqual(server.acceptedConnections, 1)
            }
        }
    }

    func testLaunchUsesAnotherProtocolOnlyWhenItCanApplyIt() throws {
        for kind: ProxySettings.Kind in [.httpConnect, .socks5] {
            let server = try FakeProxyServer(.delayedWorkingProtocol(kind))
            defer { server.stop() }
            let settings = proxy(kind == .httpConnect ? .socks5 : .httpConnect, server)
            var check = probe
            check.latencySamples = 1
            check.protocolSelection = .configured
            XCTAssertFalse(check.runNow(settings).isWorking)
            XCTAssertEqual(server.acceptedConnections, 1)
            check.protocolSelection = .configuredThenAlternative
            let result = check.runNow(settings)
            XCTAssertEqual(result.verdict, .works)
            XCTAssertEqual(result.transport(for: settings).kind, kind)
            XCTAssertEqual(server.acceptedConnections, 3)
        }
    }

    func testLaunchProbeUsesLiteralIPv6DestinationAndRejectsOutOfRangePortBeforeConnecting() throws {
        let server = try FakeProxyServer(.mixed)
        defer { server.stop() }
        var check = probe
        check.protocolSelection = .configured
        check.latencySamples = 1
        check.targetPort = 65536
        XCTAssertFalse(check.runNow(proxy(.socks5, server)).isWorking)
        XCTAssertEqual(server.acceptedConnections, 0)
        check.targetPort = 8443
        for name in ["2001:db8::1", "[2001:db8::1]"] {
            check.targetHost = name
            XCTAssertTrue(check.runNow(proxy(.socks5, server)).isWorking)
            XCTAssertTrue(check.runNow(proxy(.httpConnect, server)).isWorking)
        }
        XCTAssertEqual(server.httpTargets, Array(repeating: "[2001:db8::1]:8443", count: 2))
        XCTAssertEqual(server.socksTargets, Array(repeating: "4 20010db8000000000000000000000001:8443", count: 2))
    }

    func testClosedConnectionDuringSuccessfulConnectReplyIsNotAWorkingTunnel() throws {
        let socks = try FakeProxyServer(.socks5(login: nil, boundAddressAndPort: [1, 127, 0, 0, 1]))
        defer { socks.stop() }
        let http = try FakeProxyServer(.http(login: nil, status: 200, complete: false))
        defer { http.stop() }
        for (kind, server): (ProxySettings.Kind, FakeProxyServer) in [(.socks5, socks), (.httpConnect, http)] {
            let result = probe.runNow(proxy(kind, server))
            XCTAssertEqual(result.verdict, .noUpstream, "\(kind)")
            XCTAssertTrue(result.latencies.isEmpty)
        }
    }

    func testSOCKS5AllowsIPv6AndDomainInSuccessfulConnectReply() throws {
        for address: [UInt8] in [[4] + Array(repeating: 0, count: 16), [3, 3, 97, 98, 99]] {
            let server = try FakeProxyServer(.socks5(login: nil, boundAddressAndPort: address + [1, 187]))
            defer { server.stop() }
            XCTAssertEqual(probe.runNow(proxy(.socks5, server)).verdict, .works)
        }
    }

    func testHTTPConnectNeedsTheHeaderTerminatorWithinTheReadLimit() throws {
        let prefix = "HTTP/1.1 200 Connection Established\r\nProxy-Agent: "
        let ending = "\r\n\r\n"
        let padding = 16 * 1024 - prefix.utf8.count - ending.utf8.count
        for extraByte in 0...1 {
            let header = prefix + String(repeating: "a", count: padding + extraByte) + ending
            let server = try FakeProxyServer(.banner(header))
            defer { server.stop() }
            var check = probe
            check.latencySamples = 1
            let result = check.runNow(proxy(.httpConnect, server))
            XCTAssertEqual(result.verdict, extraByte == 0 ? .works : .noUpstream)
        }
    }

    func testHTTPConnectWaitsForTheFinalStatusAfterInformationalHeaders() throws {
        for (code, verdict): (Int, ProxyDiagnosis.Verdict) in [(200, .works), (407, .credentialsNeeded), (502, .noUpstream)] {
            let server = try FakeProxyServer(.banner("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 \(code) Final\r\n\r\n"))
            defer { server.stop() }
            var check = probe
            check.protocolSelection = .configured
            check.latencySamples = 1
            XCTAssertEqual(check.runNow(proxy(.httpConnect, server)).verdict, verdict)
        }
    }

    func testAPortThatSpeaksBothListsBothTheListedTypeFirst() throws {
        let server = try FakeProxyServer(.mixed)
        defer { server.stop() }
        XCTAssertEqual(probe.runNow(proxy(.httpConnect, server)).kinds, [.httpConnect, .socks5])
        XCTAssertEqual(probe.runNow(proxy(.socks5, server)).kinds, [.socks5, .httpConnect])
    }

    func testATLSProxyIsOnlyConnectedTo() throws {
        let server = try FakeProxyServer(.silent)
        defer { server.stop() }
        var tls = proxy(.httpConnect, server)
        tls.tlsToProxy = true
        let diagnosis = probe.runNow(tls)
        XCTAssertEqual(diagnosis.verdict, .reachable)
        XCTAssertTrue(diagnosis.isWorking)
    }

    // MARK: Pieces

    func testMedianAndTolerantDecoding() throws {
        XCTAssertEqual(ProxyDiagnosis(verdict: .works, latencies: [300, 100, 200]).medianLatency, 200)
        XCTAssertEqual(ProxyDiagnosis(verdict: .works, latencies: [300, 100]).medianLatency, 100)
        XCTAssertNil(ProxyDiagnosis(verdict: .works).medianLatency)
        let later = Data(#"{"verdict":"somethingNew","kinds":["socks5"],"latencies":[5]}"#.utf8)
        let read = try JSONDecoder().decode(ProxyDiagnosis.self, from: later)
        XCTAssertEqual(read.verdict, .silent)
        XCTAssertEqual(read.kinds, [.socks5])
        // The substitute verdict and its address survive a round trip.
        let substitute = ProxyDiagnosis(verdict: .substituteDNS, connectedAddress: "240.0.0.91")
        XCTAssertEqual(try JSONDecoder().decode(ProxyDiagnosis.self, from: JSONEncoder().encode(substitute)), substitute)
    }

    func testWirePieces() {
        XCTAssertEqual(ProxyProbe.statusCode("HTTP/1.1 407 Proxy Authentication Required"), 407)
        XCTAssertNil(ProxyProbe.statusCode("SSH-2.0-OpenSSH"))
        XCTAssertEqual(ProxyProbe.authority("2001:db8::1", 443), "[2001:db8::1]:443")
        XCTAssertEqual(ProxyProbe.ipv4Bytes("203.0.113.5"), [203, 0, 113, 5])
        XCTAssertNil(ProxyProbe.ipv4Bytes("geo.example"))
        XCTAssertEqual(ProxyProbe.printable(Data([0x16, 0x03, 0x01]), more: nil), "16 03 01")
    }
}

// MARK: - A proxy on the loopback interface that behaves as told

final class FakeProxyServer: @unchecked Sendable {
    enum Behavior {
        /// Takes the connection and says nothing, ever.
        case silent
        /// Takes the connection and closes it.
        case closeAtOnce
        /// Says `text` and nothing more.
        case banner(String)
        /// A SOCKS5 proxy: with a login when `login` is set; its answer to CONNECT is `connectReply`,
        /// or none after the greeting when `silentAfterGreeting`.
        case socks5(login: (String, String)?, connectReply: UInt8 = 0x00, silentAfterGreeting: Bool = false,
                    boundAddressAndPort: [UInt8] = [1, 0, 0, 0, 0, 0, 0])
        /// An HTTP proxy: 407 without the right `login`, `status` to CONNECT otherwise.
        case http(login: (String, String)?, status: Int, complete: Bool = true)
        /// SOCKS5 and HTTP on the same port, without logins.
        case mixed
        case delayedWorkingProtocol(ProxySettings.Kind, delay: TimeInterval = 0.25)
    }

    let behavior: Behavior
    private(set) var port = 0
    private let listener: Int32
    private let lock = NSLock()
    private var open: [Int32] = []
    private var stopped = false
    private var accepts = 0
    var acceptedConnections: Int { lock.withLock { accepts } }
    private var _socksTargets: [String] = []
    private var _httpTargets: [String] = []

    var socksTargets: [String] { lock.withLock { _socksTargets } }
    var httpTargets: [String] { lock.withLock { _httpTargets } }

    init(_ behavior: Behavior) throws {
        self.behavior = behavior
        listener = socket(AF_INET, Self.stream, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        var one: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = Self.loopback(port: 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(listener, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        Thread { [self] in acceptLoop() }.start()
    }

    /// A port nothing listens on (bound, then let go).
    static func closedPort() throws -> Int {
        let server = try FakeProxyServer(.silent)
        let port = server.port
        server.stop()
        return port
    }

    func stop() {
        let toClose: [Int32] = lock.withLock {
            stopped = true
            let all = open
            open = []
            return all
        }
        _ = shutdown(listener, Self.both)
        _ = Self.close(listener)
        for descriptor in toClose {
            _ = shutdown(descriptor, Self.both)
            _ = Self.close(descriptor)
        }
    }

    private func acceptLoop() {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            let keep: Bool = lock.withLock {
                guard !stopped else { return false }
                accepts += 1
                open.append(client)
                return true
            }
            guard keep else { _ = Self.close(client); return }
            Thread { [self] in serve(client) }.start()
        }
    }

    private func serve(_ client: Int32) {
        switch behavior {
        case .silent:
            return // held open until stop()
        case .closeAtOnce:
            finish(client)
        case .banner(let text):
            write(client, Array(text.utf8))
        case let .socks5(login, connectReply, silent, address):
            guard let first = read(client, 1)?.first else { return finish(client) }
            guard first == 0x05 else { return finish(client) }
            socks(client, login: login, connectReply: connectReply, silent: silent, boundAddressAndPort: address)
        case let .http(login, status, complete):
            guard let first = read(client, 1)?.first else { return finish(client) }
            guard first != 0x05 else { return } // a SOCKS5 greeting: a real HTTP proxy waits for more
            http(client, first: first, login: login, status: status, complete: complete)
        case .mixed:
            guard let first = read(client, 1)?.first else { return finish(client) }
            if first == 0x05 { socks(client, login: nil, connectReply: 0, silent: false) } else { http(client, first: first, login: nil, status: 200) }
        case .delayedWorkingProtocol(let working, let delay):
            guard let first = read(client, 1)?.first else { return finish(client) }
            let kind: ProxySettings.Kind = first == 0x05 ? .socks5 : .httpConnect
            if kind == working {
                Thread.sleep(forTimeInterval: delay)
                guard !lock.withLock({ stopped }) else { return }
            }
            if kind == .socks5 {
                socks(client, login: nil, connectReply: kind == working ? 0 : 5, silent: false)
            } else {
                http(client, first: first, login: nil, status: kind == working ? 200 : 405)
            }
        }
    }

    private func socks(_ client: Int32, login: (String, String)?, connectReply: UInt8, silent: Bool,
                       boundAddressAndPort: [UInt8] = [1, 0, 0, 0, 0, 0, 0]) {
        guard let count = read(client, 1)?.first, let methods = read(client, Int(count)) else { return finish(client) }
        if let login {
            guard methods.contains(0x02) else { write(client, [0x05, 0xFF]); return finish(client) }
            write(client, [0x05, 0x02])
            guard let header = read(client, 2), let user = read(client, Int(header[1])),
                  let passwordLength = read(client, 1)?.first, let password = read(client, Int(passwordLength)) else { return finish(client) }
            guard String(decoding: user, as: UTF8.self) == login.0, String(decoding: password, as: UTF8.self) == login.1 else {
                write(client, [0x01, 0x01])
                return finish(client)
            }
            write(client, [0x01, 0x00])
        } else {
            write(client, [0x05, 0x00])
        }
        guard let request = read(client, 4) else { return finish(client) }
        var target = "\(request[3]) "
        switch request[3] {
        case 0x01:
            guard let address = read(client, 4) else { return finish(client) }
            target += address.map(String.init).joined(separator: ".")
        case 0x03:
            guard let length = read(client, 1)?.first, let name = read(client, Int(length)) else { return finish(client) }
            target += String(decoding: name, as: UTF8.self)
        case 0x04:
            guard let address = read(client, 16) else { return finish(client) }
            target += address.map { String(format: "%02x", $0) }.joined()
        default:
            return finish(client)
        }
        guard let port = read(client, 2) else { return finish(client) }
        target += ":\(Int(port[0]) << 8 | Int(port[1]))"
        lock.withLock { _socksTargets.append(target) }
        if silent { return }
        write(client, [0x05, connectReply, 0x00] + boundAddressAndPort)
        finish(client)
    }

    private func http(_ client: Int32, first: UInt8, login: (String, String)?, status: Int, complete: Bool = true) {
        var head = [first]
        while !head.suffix(4).elementsEqual(Array("\r\n\r\n".utf8)) && head.count < 8192 {
            guard let byte = read(client, 1) else { return finish(client) }
            head += byte
        }
        let text = String(decoding: head, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        let target = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "?"
        lock.withLock { _httpTargets.append(target) }
        if let login {
            let expected = "Basic " + Data("\(login.0):\(login.1)".utf8).base64EncodedString()
            let given = lines.first { $0.lowercased().hasPrefix("proxy-authorization:") }?
                .split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) }
            guard given == expected else {
                write(client, Array("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"t\"\r\nContent-Length: 0\r\n\r\n".utf8))
                return finish(client)
            }
        }
        let reason = [200: "Connection Established", 403: "Forbidden", 405: "Method Not Allowed", 502: "Bad Gateway"][status] ?? "Status"
        let ending = complete ? "\r\n\r\n" : "\r\n"
        write(client, Array("HTTP/1.1 \(status) \(reason)\(ending)".utf8))
        finish(client)
    }

    private func read(_ client: Int32, _ count: Int) -> [UInt8]? {
        guard count > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buffer.withUnsafeMutableBytes { recv(client, $0.baseAddress!.advanced(by: got), count - got, 0) }
            guard n > 0 else { return nil }
            got += n
        }
        return buffer
    }

    private func write(_ client: Int32, _ bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { Self.send(client, $0.baseAddress!, bytes.count) }
    }

    private func finish(_ client: Int32) {
        let mine: Bool = lock.withLock {
            guard let index = open.firstIndex(of: client) else { return false }
            open.remove(at: index)
            return true
        }
        if mine { _ = Self.close(client) }
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    #if canImport(Darwin)
    private static let stream = SOCK_STREAM
    private static let both = SHUT_RDWR
    private static func close(_ descriptor: Int32) -> Int32 { Darwin.close(descriptor) }
    private static func send(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { Darwin.send(descriptor, bytes, count, 0) }
    #else
    private static let stream = Int32(SOCK_STREAM.rawValue)
    private static let both = Int32(SHUT_RDWR)
    private static func close(_ descriptor: Int32) -> Int32 { Glibc.close(descriptor) }
    private static func send(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
        Glibc.send(descriptor, bytes, count, Int32(MSG_NOSIGNAL))
    }
    #endif
}
