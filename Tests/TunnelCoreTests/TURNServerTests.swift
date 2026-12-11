import XCTest
@testable import TunnelCore

/// A relay that records what the TURN server sends through "the proxy", and lets the test play
/// the proxy's answers.
final class FakeRelayFactory: PeerRelayFactory {
    final class Relay: PeerRelay {
        let route: TunnelRoute
        let family: IPAddr.Family
        let onReady: (Result<SocketAddress, Error>) -> Void
        let onReceive: (SocketAddress, [UInt8]) -> Void
        let onClosed: () -> Void
        var sent: [(SocketAddress, [UInt8])] = []
        var closed = false

        init(route: TunnelRoute, family: IPAddr.Family, onReady: @escaping (Result<SocketAddress, Error>) -> Void,
             onReceive: @escaping (SocketAddress, [UInt8]) -> Void, onClosed: @escaping () -> Void) {
            self.route = route
            self.family = family
            self.onReady = onReady
            self.onReceive = onReceive
            self.onClosed = onClosed
        }

        func send(_ payload: [UInt8], to peer: SocketAddress) { sent.append((peer, payload)) }
        func close() { closed = true }
    }

    struct Refused: Error {}

    var relays: [Relay] = []
    /// When set, relays become ready at once with this egress (per route id).
    var egress: [String: SocketAddress] = [:]

    func openRelay(for route: TunnelRoute, family: IPAddr.Family, onReady: @escaping (Result<SocketAddress, Error>) -> Void,
                   onReceive: @escaping (SocketAddress, [UInt8]) -> Void, onClosed: @escaping () -> Void) -> PeerRelay {
        let relay = Relay(route: route, family: family, onReady: onReady, onReceive: onReceive, onClosed: onClosed)
        relays.append(relay)
        if let address = egress[route.id] { onReady(.success(address)) }
        return relay
    }
}

/// The client side of TURN, as a browser speaks it, for driving the server.
struct TURNTestClient {
    let username: String
    let realm: String
    let password: String
    var nonce: [UInt8]?

    var key: [UInt8] { STUNMessage.longTermKey(username: username, realm: realm, password: password) }

    static func transaction() -> [UInt8] { (0..<12).map { _ in UInt8.random(in: 0...255) } }

    func request(_ method: STUNMessage.Method, _ attributes: [(UInt16, [UInt8])], transaction: [UInt8] = transaction(),
                 authenticated: Bool = true) -> [UInt8] {
        var all = attributes.map { (type: $0.0, value: $0.1) }
        if authenticated, let nonce {
            all += [(STUNMessage.Attribute.username, Array(username.utf8)), (STUNMessage.Attribute.realm, Array(realm.utf8)),
                    (STUNMessage.Attribute.nonce, nonce)]
        }
        let message = STUNMessage(method: method.rawValue, messageClass: .request, transactionID: transaction, attributes: all)
        return message.encode(integrityKey: authenticated && nonce != nil ? key : nil, fingerprint: true)
    }
}

final class TURNServerTests: XCTestCase {
    let client = SocketAddress(ip: IPAddr("192.168.1.20")!, port: 50000)
    let relayAddress = SocketAddress(ip: TunnelAddressing.relayIPv4(slot: 0), port: 3478)
    let egress = SocketAddress(ip: IPAddr("203.0.113.9")!, port: 40001)
    let peer = SocketAddress(ip: IPAddr("198.51.100.7")!, port: 61000)

    var clock = 1_000_000.0
    var sent: [[UInt8]] = []
    var relays = FakeRelayFactory()
    var server: TURNServer!
    var turn = TURNTestClient(username: "user", realm: TunnelAddressing.realm, password: "secret", nonce: nil)

    /// The proxy's TCP exit is the egress's address unless a test says otherwise.
    func route(_ id: String = "route-a", slot: Int = 0, username: String = "user", password: String = "secret",
               exit: IPAddr? = IPAddr("203.0.113.9")) -> TunnelRoute {
        TunnelRoute(id: id, relayIPv4: TunnelAddressing.relayIPv4(slot: slot), relayIPv6: TunnelAddressing.relayIPv6(slot: slot),
                    username: username, password: password, proxy: SOCKSProxy(host: "proxy.example", port: 1080), exit: exit)
    }

    override func setUp() {
        relays.egress["route-a"] = egress
        server = TURNServer(route: route(), relays: relays, now: { [unowned self] in self.clock },
                            send: { [unowned self] payload, client, server in
                                XCTAssertEqual(client, self.client)
                                XCTAssertEqual(server, self.relayAddress)
                                self.sent.append(payload)
                            })
    }

    func exchange(_ bytes: [UInt8]) throws -> STUNMessage {
        sent.removeAll()
        server.receive(bytes, from: client, to: relayAddress)
        let reply = try XCTUnwrap(sent.last, "no answer")
        return try XCTUnwrap(STUNMessage.parse(reply))
    }

    /// Unauthenticated Allocate → 401 with realm and nonce → authenticated Allocate → success.
    @discardableResult
    func allocate(family: UInt8? = nil) throws -> STUNMessage {
        var attributes: [(UInt16, [UInt8])] = [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]
        if let family { attributes.append((STUNMessage.Attribute.requestedAddressFamily, [family, 0, 0, 0])) }
        let challenge = try exchange(turn.request(.allocate, attributes, authenticated: false))
        XCTAssertEqual(challenge.messageClass, .error)
        XCTAssertEqual(challenge.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 401)
        XCTAssertEqual(challenge.attribute(STUNMessage.Attribute.realm), Array(TunnelAddressing.realm.utf8))
        turn.nonce = try XCTUnwrap(challenge.attribute(STUNMessage.Attribute.nonce))
        return try exchange(turn.request(.allocate, attributes))
    }

    func testAllocateAnswersWithTheProxyEgressAndAValidIntegrity() throws {
        let transaction = TURNTestClient.transaction()
        _ = try allocate()
        sent.removeAll()
        server.receive(turn.request(.allocate, [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])], transaction: transaction),
                       from: client, to: relayAddress)
        // A second Allocate with another transaction on the same 5-tuple: 437.
        let mismatch = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(sent.last)))
        XCTAssertEqual(mismatch.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 437)
    }

    func testAllocateSuccessContents() throws {
        let success = try allocate()
        XCTAssertEqual(success.messageClass, .success)
        let raw = try XCTUnwrap(sent.last)
        XCTAssertTrue(STUNMessage.verifyIntegrity(raw, key: turn.key))
        XCTAssertTrue(STUNMessage.verifyFingerprint(raw))
        XCTAssertEqual(STUNMessage.decodeXorAddress(try XCTUnwrap(success.attribute(STUNMessage.Attribute.xorRelayedAddress)),
                                                    transactionID: success.transactionID), egress)
        // The mapped address is the egress too: the client's own address is this Mac's.
        XCTAssertEqual(STUNMessage.decodeXorAddress(try XCTUnwrap(success.attribute(STUNMessage.Attribute.xorMappedAddress)),
                                                    transactionID: success.transactionID), egress)
        XCTAssertEqual(success.attribute(STUNMessage.Attribute.lifetime).flatMap(STUNMessage.decodeUInt32), 600)
        XCTAssertEqual(server.allocationCount, 1)
        XCTAssertEqual(relays.relays.count, 1)
        XCTAssertEqual(relays.relays[0].route.proxy.host, "proxy.example")
    }

    func testRetransmittedAllocateGetsTheSameAnswer() throws {
        _ = try allocate()
        let first = try XCTUnwrap(sent.last)
        // Replay the exact request bytes: same transaction → same response, no second relay.
        let message = try XCTUnwrap(STUNMessage.parse(first))
        let replay = turn.request(.allocate, [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])], transaction: message.transactionID)
        sent.removeAll()
        server.receive(replay, from: client, to: relayAddress)
        XCTAssertEqual(sent.last, first)
        XCTAssertEqual(relays.relays.count, 1)
    }

    func testWrongPasswordAndStaleNonce() throws {
        _ = try exchange(turn.request(.allocate, [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])], authenticated: false))
        turn.nonce = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(sent.last))?.attribute(STUNMessage.Attribute.nonce))
        var impostor = turn
        impostor = TURNTestClient(username: "user", realm: TunnelAddressing.realm, password: "guess", nonce: turn.nonce)
        let rejected = try exchange(impostor.request(.allocate, [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]))
        XCTAssertEqual(rejected.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 401)
        XCTAssertTrue(relays.relays.isEmpty)
        clock += TURNServer.nonceLifetime + 1
        let stale = try exchange(turn.request(.allocate, [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]))
        XCTAssertEqual(stale.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 438)
        XCTAssertNotNil(stale.attribute(STUNMessage.Attribute.nonce))
    }

    func testUnsupportedRequestsAreRefused() throws {
        _ = try allocate(family: 2) // an IPv6 allocation while the proxy's egress is IPv4
        let answer = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(sent.last)))
        XCTAssertEqual(answer.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 440)
        XCTAssertEqual(server.allocationCount, 0)
        XCTAssertTrue(relays.relays[0].closed)
        let tcp = try exchange(turn.request(.allocate, [(STUNMessage.Attribute.requestedTransport, [6, 0, 0, 0])]))
        XCTAssertEqual(tcp.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 442)
        let evenPort = try exchange(turn.request(.allocate, [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0]),
                                                            (STUNMessage.Attribute.evenPort, [0x80, 0, 0, 0])]))
        XCTAssertEqual(evenPort.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 420)
        XCTAssertEqual(evenPort.attribute(STUNMessage.Attribute.unknownAttributes), [0x00, 0x18])
    }

    func testProxyFailureGives508AndNoAllocation() throws {
        relays.egress = [:]
        _ = try exchange(turn.request(.allocate, [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])], authenticated: false))
        turn.nonce = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(sent.last))?.attribute(STUNMessage.Attribute.nonce))
        sent.removeAll()
        server.receive(turn.request(.allocate, [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]), from: client, to: relayAddress)
        XCTAssertTrue(sent.isEmpty, "no answer until the proxy answered")
        relays.relays[0].onReady(.failure(FakeRelayFactory.Refused()))
        let answer = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(sent.last)))
        XCTAssertEqual(answer.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 508)
        XCTAssertTrue(STUNMessage.verifyIntegrity(try XCTUnwrap(sent.last), key: turn.key))
        XCTAssertEqual(server.allocationCount, 0)
        XCTAssertTrue(relays.relays[0].closed)
    }

    func testPermissionsSendAndDataIndications() throws {
        try allocate()
        let relay = relays.relays[0]
        let peerAttribute = { (transaction: [UInt8]) in STUNMessage.xorAddress(self.peer, transactionID: transaction) }

        // Without a permission nothing is sent and nothing comes back.
        let earlyTransaction = TURNTestClient.transaction()
        server.receive(STUNMessage(method: STUNMessage.Method.send.rawValue, messageClass: .indication, transactionID: earlyTransaction,
                                   attributes: [(STUNMessage.Attribute.xorPeerAddress, peerAttribute(earlyTransaction)),
                                                (STUNMessage.Attribute.data, [1, 2, 3])]).encode(), from: client, to: relayAddress)
        XCTAssertTrue(relay.sent.isEmpty)

        let permissionTransaction = TURNTestClient.transaction()
        let permission = try exchange(turn.request(.createPermission, [(STUNMessage.Attribute.xorPeerAddress, peerAttribute(permissionTransaction))],
                                                   transaction: permissionTransaction))
        XCTAssertEqual(permission.messageClass, .success)

        let sendTransaction = TURNTestClient.transaction()
        server.receive(STUNMessage(method: STUNMessage.Method.send.rawValue, messageClass: .indication, transactionID: sendTransaction,
                                   attributes: [(STUNMessage.Attribute.xorPeerAddress, peerAttribute(sendTransaction)),
                                                (STUNMessage.Attribute.data, [1, 2, 3])]).encode(), from: client, to: relayAddress)
        XCTAssertEqual(relay.sent.count, 1)
        XCTAssertEqual(relay.sent[0].0, peer)
        XCTAssertEqual(relay.sent[0].1, [1, 2, 3])

        // The peer answers through the proxy: a Data indication to the client.
        sent.removeAll()
        relay.onReceive(peer, [9, 8, 7, 6, 5])
        let data = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(sent.last)))
        XCTAssertEqual(data.messageClass, .indication)
        XCTAssertEqual(data.method, STUNMessage.Method.data.rawValue)
        XCTAssertEqual(data.attribute(STUNMessage.Attribute.data), [9, 8, 7, 6, 5])
        XCTAssertEqual(STUNMessage.decodeXorAddress(try XCTUnwrap(data.attribute(STUNMessage.Attribute.xorPeerAddress)),
                                                    transactionID: data.transactionID), peer)

        // Another host the page has no permission for is not let through.
        sent.removeAll()
        relay.onReceive(SocketAddress(ip: IPAddr("198.51.100.8")!, port: 61000), [1])
        XCTAssertTrue(sent.isEmpty)

        // Permissions expire after 300 s.
        clock += TURNServer.permissionLifetime + 1
        server.expire()
        relay.onReceive(peer, [1])
        XCTAssertTrue(sent.isEmpty)
    }

    func testChannelsCarryDataBothWays() throws {
        try allocate()
        let relay = relays.relays[0]
        let transaction = TURNTestClient.transaction()
        let bind = try exchange(turn.request(.channelBind, [(STUNMessage.Attribute.channelNumber, [0x40, 0x01, 0, 0]),
                                                            (STUNMessage.Attribute.xorPeerAddress, STUNMessage.xorAddress(peer, transactionID: transaction))],
                                             transaction: transaction))
        XCTAssertEqual(bind.messageClass, .success)
        server.receive([0x40, 0x01, 0, 3, 7, 7, 7], from: client, to: relayAddress) // unpadded, as libwebrtc sends it
        XCTAssertEqual(relay.sent.last?.1, [7, 7, 7])
        XCTAssertEqual(relay.sent.last?.0, peer)
        server.receive([0x40, 0x01, 0, 2, 8, 8, 0, 0], from: client, to: relayAddress) // padded
        XCTAssertEqual(relay.sent.last?.1, [8, 8])
        sent.removeAll()
        relay.onReceive(peer, [1, 2, 3, 4, 5])
        XCTAssertEqual(sent.last, [0x40, 0x01, 0, 5, 1, 2, 3, 4, 5])
        // An unbound channel is ignored; the same channel for another peer is refused.
        server.receive([0x40, 0x02, 0, 1, 1, 0, 0, 0], from: client, to: relayAddress)
        XCTAssertEqual(relay.sent.count, 2)
        let other = SocketAddress(ip: IPAddr("198.51.100.9")!, port: 1)
        let otherTransaction = TURNTestClient.transaction()
        let conflict = try exchange(turn.request(.channelBind, [(STUNMessage.Attribute.channelNumber, [0x40, 0x01, 0, 0]),
                                                                (STUNMessage.Attribute.xorPeerAddress, STUNMessage.xorAddress(other, transactionID: otherTransaction))],
                                                 transaction: otherTransaction))
        XCTAssertEqual(conflict.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 400)
        // An IPv6 peer on an IPv4 allocation: 443.
        let v6Transaction = TURNTestClient.transaction()
        let mismatch = try exchange(turn.request(.createPermission, [(STUNMessage.Attribute.xorPeerAddress,
                                                                      STUNMessage.xorAddress(SocketAddress(ip: IPAddr("2001:db8::1")!, port: 1), transactionID: v6Transaction))],
                                                 transaction: v6Transaction))
        XCTAssertEqual(mismatch.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 443)
    }

    /// The relay sends to Internet addresses only: nothing on the proxy's own host or networks.
    func testPeersOnTheProxysOwnNetworksAreForbidden() throws {
        try allocate()
        for literal in ["10.0.0.5", "127.0.0.1", "100.64.1.1", "169.254.1.1", "192.168.1.1", "224.0.0.251", TunnelAddressing.relayIPv4(slot: 0).description] {
            let transaction = TURNTestClient.transaction()
            let refused = try exchange(turn.request(.createPermission, [(STUNMessage.Attribute.xorPeerAddress,
                STUNMessage.xorAddress(SocketAddress(ip: IPAddr(literal)!, port: 9), transactionID: transaction))], transaction: transaction))
            XCTAssertEqual(refused.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 403, literal)
        }
        let transaction = TURNTestClient.transaction()
        let allowed = try exchange(turn.request(.createPermission, [(STUNMessage.Attribute.xorPeerAddress,
            STUNMessage.xorAddress(peer, transactionID: transaction))], transaction: transaction))
        XCTAssertEqual(allowed.messageClass, .success)
    }

    func testGlobalUnicast() {
        for global in ["8.8.8.8", "198.51.100.7", "2606:4700:49::", "64:ff9b::808:808"] {
            XCTAssertTrue(IPAddr(global)!.isGlobalUnicast, global)
        }
        for local in ["0.0.0.0", "172.31.255.255", "198.19.0.1", "255.255.255.255", "::1", "::ffff:8.8.8.8", "2002:808:808::1",
                      "2001:0:4136:e378::1", "fd6b:3a1c:94e2:1::a", "fe80::1", "ff02::fb", "64:ff9b::a00:1"] {
            XCTAssertFalse(IPAddr(local)!.isGlobalUnicast, local)
        }
    }

    func testRefreshZeroDeallocatesAndExpiryCloses() throws {
        try allocate()
        let refreshed = try exchange(turn.request(.refresh, [(STUNMessage.Attribute.lifetime, STUNMessage.uint32(1200))]))
        XCTAssertEqual(refreshed.attribute(STUNMessage.Attribute.lifetime).flatMap(STUNMessage.decodeUInt32), 1200)
        let deallocated = try exchange(turn.request(.refresh, [(STUNMessage.Attribute.lifetime, STUNMessage.uint32(0))]))
        XCTAssertEqual(deallocated.messageClass, .success)
        XCTAssertEqual(server.allocationCount, 0)
        XCTAssertTrue(relays.relays[0].closed)
        let gone = try exchange(turn.request(.refresh, []))
        XCTAssertEqual(gone.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 437)

        try allocate()
        clock += Double(TURNServer.defaultLifetime) + 1
        server.expire()
        XCTAssertEqual(server.allocationCount, 0)
        XCTAssertTrue(relays.relays[1].closed)
    }

    func testAProxyThatDropsTheAssociationEndsTheAllocation() throws {
        try allocate()
        relays.relays[0].onClosed()
        XCTAssertEqual(server.allocationCount, 0)
        XCTAssertTrue(relays.relays[0].closed)
        let refresh = try exchange(turn.request(.refresh, []))
        XCTAssertEqual(refresh.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 437)
    }

    func testEgressProbe() throws {
        let probe = EgressProbe()
        let request = try XCTUnwrap(STUNMessage.parse(probe.request))
        XCTAssertEqual(request.messageClass, .request)
        let mapped = SocketAddress(ip: IPAddr("203.0.113.5")!, port: 4444)
        let response = STUNMessage(method: STUNMessage.Method.binding.rawValue, messageClass: .success, transactionID: probe.transactionID,
                                   attributes: [(STUNMessage.Attribute.xorMappedAddress, STUNMessage.xorAddress(mapped, transactionID: probe.transactionID))])
        XCTAssertEqual(probe.mappedAddress(in: response.encode()), mapped)
        XCTAssertNil(EgressProbe().mappedAddress(in: response.encode()), "another probe's answer")
        XCTAssertEqual(EgressProbe.destination("stun.example.org:3478"), .name("stun.example.org", port: 3478))
        XCTAssertEqual(EgressProbe.destination("[2001:db8::1]:19302"), .address(SocketAddress(ip: IPAddr("2001:db8::1")!, port: 19302)))
        XCTAssertNil(EgressProbe.destination("nonsense"))
    }

    func bindingRequest() -> [UInt8] {
        STUNMessage(method: STUNMessage.Method.binding.rawValue, messageClass: .request, transactionID: TURNTestClient.transaction())
            .encode(fingerprint: true)
    }

    /// libwebrtc asks the TURN server as a STUN server too, without credentials, from the socket of
    /// its allocation: that 5-tuple gets the relayed address (the proxy's egress), never its own.
    func testBindingOnAnAllocationsTupleGetsTheRelayedAddress() throws {
        server.receive(bindingRequest(), from: client, to: relayAddress)
        XCTAssertTrue(sent.isEmpty, "no allocation yet: unanswered, the client retransmits")
        try allocate()
        let answer = try exchange(bindingRequest())
        XCTAssertEqual(answer.messageClass, .success)
        XCTAssertNil(answer.attribute(STUNMessage.Attribute.messageIntegrity))
        XCTAssertEqual(STUNMessage.decodeXorAddress(try XCTUnwrap(answer.attribute(STUNMessage.Attribute.xorMappedAddress)),
                                                    transactionID: answer.transactionID), egress)
        XCTAssertEqual(relays.relays.count, 1, "no other association is opened for it")
    }

    /// Any process on the Mac reaches the relay addresses: without an allocation of its own, a
    /// Binding tells it nothing (and opens nothing through the proxy).
    func testBindingFromAnotherTupleGetsNothing() throws {
        try allocate()
        sent.removeAll()
        let stranger = SocketAddress(ip: IPAddr("192.168.1.20")!, port: 50999)
        var answers: [[UInt8]] = []
        let other = TURNServer(route: route(), relays: relays, now: { [unowned self] in self.clock },
                               send: { payload, _, _ in answers.append(payload) })
        other.receive(bindingRequest(), from: stranger, to: relayAddress)
        server.receive(bindingRequest(), from: stranger, to: relayAddress)
        XCTAssertTrue(answers.isEmpty)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(relays.relays.count, 1)
    }

    /// A 5-tuple whose Allocate failed gets 500 to its Bindings, so gathering completes at once.
    func testBindingAfterAFailedAllocationIsRefused() throws {
        relays.egress = [:]
        let attributes: [(UInt16, [UInt8])] = [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]
        turn.nonce = try XCTUnwrap(exchange(turn.request(.allocate, attributes, authenticated: false)).attribute(STUNMessage.Attribute.nonce))
        server.receive(turn.request(.allocate, attributes), from: client, to: relayAddress)
        relays.relays[0].onReady(.failure(FakeRelayFactory.Refused()))
        let refused = try exchange(bindingRequest())
        XCTAssertEqual(refused.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 500)
        clock += TURNServer.failedTupleLifetime + 1
        server.expire()
        sent.removeAll()
        server.receive(bindingRequest(), from: client, to: relayAddress)
        XCTAssertTrue(sent.isEmpty)
    }

    /// A peer datagram too large for a Data indication is dropped, not a trap in the extension.
    func testOversizedPeerDatagramIsDropped() throws {
        try allocate()
        let relay = relays.relays[0]
        let transaction = TURNTestClient.transaction()
        _ = try exchange(turn.request(.createPermission, [(STUNMessage.Attribute.xorPeerAddress, STUNMessage.xorAddress(peer, transactionID: transaction))],
                                      transaction: transaction))
        sent.removeAll()
        relay.onReceive(peer, [UInt8](repeating: 1, count: 65_520))
        XCTAssertTrue(sent.isEmpty)
        relay.onReceive(peer, [UInt8](repeating: 1, count: 1_000))
        XCTAssertEqual(sent.count, 1)
    }

    /// Sent to the IPv6 relay address without REQUESTED-ADDRESS-FAMILY (libwebrtc never sends it),
    /// an Allocate asks for an IPv6 relay.
    func testAllocationFamilyFollowsTheServerAddress() throws {
        let v6Server = SocketAddress(ip: TunnelAddressing.relayIPv6(slot: 0), port: 3478)
        let v6Egress = SocketAddress(ip: IPAddr("2001:db8:5::9")!, port: 40002)
        relays.egress["route-a"] = v6Egress
        var answers: [[UInt8]] = []
        let server = TURNServer(route: route(exit: v6Egress.ip), relays: relays, now: { [unowned self] in self.clock },
                                send: { payload, _, _ in answers.append(payload) })
        let v6Client = SocketAddress(ip: IPAddr("2001:db8:1::20")!, port: 50000)
        let attributes: [(UInt16, [UInt8])] = [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]
        server.receive(turn.request(.allocate, attributes, authenticated: false), from: v6Client, to: v6Server)
        turn.nonce = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(answers.last))?.attribute(STUNMessage.Attribute.nonce))
        server.receive(turn.request(.allocate, attributes), from: v6Client, to: v6Server)
        let success = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(answers.last)))
        XCTAssertEqual(success.messageClass, .success)
        XCTAssertEqual(relays.relays.last?.family, .v6)
        XCTAssertEqual(STUNMessage.decodeXorAddress(try XCTUnwrap(success.attribute(STUNMessage.Attribute.xorRelayedAddress)),
                                                    transactionID: success.transactionID), v6Egress)
    }

    // MARK: One address: the relayed address is the proxy's TCP exit, or there is none

    /// Allocate on a server for `route`, the relay ready with `egress`: the final answer, and the
    /// server (to look at what it kept).
    func allocate(on route: TunnelRoute, egress: SocketAddress, client: SocketAddress? = nil,
                  server address: SocketAddress? = nil) throws -> (answer: STUNMessage, server: TURNServer) {
        relays.egress[route.id] = egress
        var answers: [[UInt8]] = []
        let server = TURNServer(route: route, relays: relays, now: { [unowned self] in self.clock },
                                send: { payload, _, _ in answers.append(payload) })
        let client = client ?? self.client
        let address = address ?? relayAddress
        let attributes: [(UInt16, [UInt8])] = [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]
        server.receive(turn.request(.allocate, attributes, authenticated: false), from: client, to: address)
        turn.nonce = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(answers.last))?.attribute(STUNMessage.Attribute.nonce))
        server.receive(turn.request(.allocate, attributes), from: client, to: address)
        return (try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(answers.last))), server)
    }

    func testAllocationCanMatchOnTheThirdAttemptWithoutPublishingEarlierAddresses() throws {
        relays.egress = [:]
        let attributes: [(UInt16, [UInt8])] = [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]
        let challenge = try exchange(turn.request(.allocate, attributes, authenticated: false))
        turn.nonce = try XCTUnwrap(challenge.attribute(STUNMessage.Attribute.nonce))
        let request = turn.request(.allocate, attributes)
        sent.removeAll()
        server.receive(request, from: client, to: relayAddress)

        let first = try XCTUnwrap(relays.relays.first)
        first.onReady(.success(SocketAddress(ip: IPAddr("203.0.113.10")!, port: 40002)))
        XCTAssertTrue(first.closed)
        XCTAssertEqual(relays.relays.count, 2)
        server.receive(request, from: client, to: relayAddress)
        first.onClosed()
        first.onReady(.success(egress))
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(server.allocationCount, 1)
        XCTAssertEqual(relays.relays.count, 2)

        let second = relays.relays[1]
        second.onReady(.success(SocketAddress(ip: IPAddr("203.0.113.11")!, port: 40003)))
        XCTAssertTrue(second.closed)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(relays.relays.count, 3)
        relays.relays[2].onReady(.success(egress))
        let answer = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(sent.last)))
        XCTAssertEqual(answer.messageClass, .success)
        XCTAssertEqual(STUNMessage.decodeXorAddress(try XCTUnwrap(answer.attribute(STUNMessage.Attribute.xorRelayedAddress)),
                                                   transactionID: answer.transactionID), egress)
    }

    func testMobileRouteMeasuresEveryNewAssociation() throws {
        var mobile = route()
        mobile.rotatingWebRTCExit = true
        server = TURNServer(route: mobile, relays: relays, now: { [unowned self] in self.clock },
                            send: { [unowned self] payload, _, _ in self.sent.append(payload) })
        let mappings = [SocketAddress(ip: IPAddr("203.0.113.10")!, port: 40_001),
                        SocketAddress(ip: IPAddr("203.0.113.11")!, port: 40_002)]
        for mapping in mappings {
            relays.egress[mobile.id] = mapping
            let answer = try allocate()
            XCTAssertEqual(answer.messageClass, .success)
            for type in [STUNMessage.Attribute.xorRelayedAddress, STUNMessage.Attribute.xorMappedAddress] {
                XCTAssertEqual(STUNMessage.decodeXorAddress(try XCTUnwrap(answer.attribute(type)),
                                                           transactionID: answer.transactionID), mapping)
            }
            let close = try exchange(turn.request(.refresh, [(STUNMessage.Attribute.lifetime, STUNMessage.uint32(0))]))
            XCTAssertEqual(close.messageClass, .success)
            XCTAssertEqual(server.allocationCount, 0)
        }
        XCTAssertEqual(relays.relays.count, 2)
    }

    func testMobileRouteStillRequiresAPublicMappingAndKnownTCPExit() throws {
        var mobile = route()
        mobile.rotatingWebRTCExit = true
        for address in [SocketAddress(ip: IPAddr("192.168.1.3")!, port: 40_001),
                        SocketAddress(ip: IPAddr("100.64.1.2")!, port: 40_001),
                        SocketAddress(ip: egress.ip, port: 0)] {
            let (answer, server) = try allocate(on: mobile, egress: address)
            XCTAssertEqual(answer.messageClass, .error)
            XCTAssertNil(answer.attribute(STUNMessage.Attribute.xorRelayedAddress))
            XCTAssertEqual(server.allocationCount, 0)
        }
        mobile.exit = nil
        XCTAssertFalse(mobile.acceptsVerifiedEgress(egress))
    }

    func testLateMismatchDoesNotStartAnotherAssociation() throws {
        relays.egress = [:]
        let attributes: [(UInt16, [UInt8])] = [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]
        let challenge = try exchange(turn.request(.allocate, attributes, authenticated: false))
        turn.nonce = try XCTUnwrap(challenge.attribute(STUNMessage.Attribute.nonce))
        sent.removeAll()
        server.receive(turn.request(.allocate, attributes), from: client, to: relayAddress)
        clock += 10
        let first = try XCTUnwrap(relays.relays.first)
        first.onReady(.success(SocketAddress(ip: IPAddr("203.0.113.10")!, port: 40002)))

        let answer = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(sent.last)))
        XCTAssertEqual(answer.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 403)
        XCTAssertEqual(relays.relays.count, 1)
        XCTAssertTrue(first.closed)
        XCTAssertEqual(server.allocationCount, 0)
    }

    func testTheExitsOwnAddressOnAnotherPortIsTheRelayedAddress() throws {
        let (answer, server) = try allocate(on: route("one-address"), egress: SocketAddress(ip: IPAddr("203.0.113.9")!, port: 52_000))
        XCTAssertEqual(answer.messageClass, .success)
        XCTAssertEqual(STUNMessage.decodeXorAddress(try XCTUnwrap(answer.attribute(STUNMessage.Attribute.xorRelayedAddress)),
                                                    transactionID: answer.transactionID),
                       SocketAddress(ip: IPAddr("203.0.113.9")!, port: 52_000))
        XCTAssertEqual(server.allocationCount, 1)
    }

    /// A proxy whose UDP leaves from another address than its TCP (the next one in its subnet, as
    /// a pool might): no relayed address, the association closed, the 5-tuple refused.
    func testARelayedAddressOtherThanTheExitIsRefused() throws {
        let (answer, server) = try allocate(on: route("elsewhere"), egress: SocketAddress(ip: IPAddr("203.0.113.10")!, port: 40_001))
        XCTAssertEqual(answer.messageClass, .error)
        XCTAssertEqual(answer.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 403)
        XCTAssertNil(answer.attribute(STUNMessage.Attribute.xorRelayedAddress))
        XCTAssertNil(answer.attribute(STUNMessage.Attribute.xorMappedAddress))
        XCTAssertEqual(server.allocationCount, 0)
        XCTAssertEqual(relays.relays.count, 3)
        XCTAssertTrue(relays.relays.allSatisfy(\.closed), "all mismatched associations are closed")
    }

    /// No exit known for the route: nothing to compare with, so no relayed address at all.
    func testARouteWithoutAnExitGetsNoRelayedAddress() throws {
        let (answer, server) = try allocate(on: route("no-exit", exit: nil), egress: egress)
        XCTAssertEqual(answer.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 403)
        XCTAssertEqual(server.allocationCount, 0)
        XCTAssertTrue(try XCTUnwrap(relays.relays.last).closed)
    }

    /// An IPv6 relay next to an IPv4 exit would be a second address too.
    func testAnIPv6RelayIsRefusedWhileTheExitIsIPv4() throws {
        let (answer, server) = try allocate(on: route("v6"), egress: SocketAddress(ip: IPAddr("2001:db8:5::9")!, port: 40_002),
                                            client: SocketAddress(ip: IPAddr("2001:db8:1::20")!, port: 50_000),
                                            server: SocketAddress(ip: TunnelAddressing.relayIPv6(slot: 0), port: 3478))
        XCTAssertEqual(answer.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 403)
        XCTAssertEqual(server.allocationCount, 0)
    }

    // MARK: Which clients may allocate

    /// The server, asking `admit` about each client; the answers are given by the test.
    func admittingServer(_ admit: @escaping TURNServer.Admit) -> TURNServer {
        TURNServer(route: route(), relays: relays, now: { [unowned self] in self.clock },
                   send: { [unowned self] payload, _, _ in self.sent.append(payload) }, admit: admit)
    }

    /// A client with the credentials whose socket is not the profile's: 403, and nothing is opened
    /// through the proxy for it — not before the answer, not after.
    func testAClientNotAdmittedIsForbiddenAndNoAssociationIsOpened() throws {
        var asked: [(client: SocketAddress, server: SocketAddress)] = []
        var answers: [(Bool) -> Void] = []
        server = admittingServer { client, server, answer in
            asked.append((client, server))
            answers.append(answer)
        }
        let attributes: [(UInt16, [UInt8])] = [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]
        // The first, unauthenticated Allocate is challenged without asking.
        let challenge = try exchange(turn.request(.allocate, attributes, authenticated: false))
        XCTAssertEqual(challenge.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 401)
        XCTAssertTrue(asked.isEmpty)
        turn.nonce = try XCTUnwrap(challenge.attribute(STUNMessage.Attribute.nonce))
        let request = turn.request(.allocate, attributes)
        sent.removeAll()
        server.receive(request, from: client, to: relayAddress)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.client, client)
        XCTAssertEqual(asked.first?.server, relayAddress)
        XCTAssertTrue(sent.isEmpty, "no answer while the client is looked at")
        XCTAssertTrue(relays.relays.isEmpty, "no association before the client is admitted")
        // Its retransmission is the same transaction: not asked again, not answered yet.
        server.receive(request, from: client, to: relayAddress)
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(sent.isEmpty)
        answers[0](false)
        let raw = try XCTUnwrap(sent.last)
        let refused = try XCTUnwrap(STUNMessage.parse(raw))
        XCTAssertEqual(refused.messageClass, .error)
        XCTAssertEqual(refused.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 403)
        XCTAssertTrue(STUNMessage.verifyIntegrity(raw, key: turn.key))
        XCTAssertEqual(server.allocationCount, 0)
        XCTAssertTrue(relays.relays.isEmpty)
        // Its Bindings get the failed tuple's 500, never a relayed address.
        let binding = try exchange(bindingRequest())
        XCTAssertEqual(binding.attribute(STUNMessage.Attribute.errorCode).flatMap(STUNMessage.decodeErrorCode), 500)
        // A late second answer changes nothing.
        answers[0](true)
        XCTAssertTrue(relays.relays.isEmpty)
        XCTAssertEqual(server.allocationCount, 0)
    }

    /// A client admitted — at once or later — allocates as without the check.
    func testAnAdmittedClientAllocates() throws {
        server = admittingServer { _, _, answer in answer(true) }
        let success = try allocate()
        XCTAssertEqual(success.messageClass, .success)
        XCTAssertEqual(STUNMessage.decodeXorAddress(try XCTUnwrap(success.attribute(STUNMessage.Attribute.xorRelayedAddress)),
                                                    transactionID: success.transactionID), egress)
        XCTAssertEqual(relays.relays.count, 1)

        var pending: ((Bool) -> Void)?
        let later = SocketAddress(ip: IPAddr("192.168.1.20")!, port: 50001)
        sent.removeAll()
        let other = admittingServer { _, _, answer in pending = answer }
        var otherTurn = TURNTestClient(username: "user", realm: TunnelAddressing.realm, password: "secret", nonce: nil)
        let attributes: [(UInt16, [UInt8])] = [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]
        other.receive(otherTurn.request(.allocate, attributes, authenticated: false), from: later, to: relayAddress)
        otherTurn.nonce = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(sent.last))?.attribute(STUNMessage.Attribute.nonce))
        sent.removeAll()
        other.receive(otherTurn.request(.allocate, attributes), from: later, to: relayAddress)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(relays.relays.count, 1)
        try XCTUnwrap(pending)(true)
        let answer = try XCTUnwrap(STUNMessage.parse(try XCTUnwrap(sent.last)))
        XCTAssertEqual(answer.messageClass, .success)
        XCTAssertEqual(other.allocationCount, 1)
        XCTAssertEqual(relays.relays.count, 2)
    }

    /// The allocation went (its client deallocated it) before the answer came: nothing is opened.
    func testAnAnswerForAnAllocationThatWentOpensNothing() throws {
        var pending: ((Bool) -> Void)?
        server = admittingServer { _, _, answer in pending = answer }
        let attributes: [(UInt16, [UInt8])] = [(STUNMessage.Attribute.requestedTransport, [17, 0, 0, 0])]
        turn.nonce = try XCTUnwrap(exchange(turn.request(.allocate, attributes, authenticated: false)).attribute(STUNMessage.Attribute.nonce))
        server.receive(turn.request(.allocate, attributes), from: client, to: relayAddress)
        _ = try exchange(turn.request(.refresh, [(STUNMessage.Attribute.lifetime, STUNMessage.uint32(0))]))
        XCTAssertEqual(server.allocationCount, 0)
        try XCTUnwrap(pending)(true)
        XCTAssertTrue(relays.relays.isEmpty)
        XCTAssertEqual(server.allocationCount, 0)
    }

    func testExitTrace() {
        let trace = "fl=12f34\nh=1.1.1.1\nip=198.51.100.23\nts=1762000000.123\nvisit_scheme=https\nuag=Mozilla/5.0\ncolo=AMS\n"
        XCTAssertEqual(ExitTrace.ipv4(in: trace), IPAddr("198.51.100.23"))
        XCTAssertEqual(ExitTrace.ipv4(in: "ip= 198.51.100.24 \r\nip=198.51.100.25\n"), IPAddr("198.51.100.24"), "the first ip= line")
        XCTAssertNil(ExitTrace.ipv4(in: "fl=1\nip=2001:db8::23\n"), "an IPv6 exit cannot be compared with an IPv4 relay")
        XCTAssertNil(ExitTrace.ipv4(in: "fl=1\nh=1.1.1.1\n"))
        XCTAssertNil(ExitTrace.ipv4(in: "ip=not-an-address\n"))
        XCTAssertNil(ExitTrace.ipv4(in: "<html>ip=198.51.100.23</html>"), "only a line of its own")
        XCTAssertNil(ExitTrace.ipv4(in: ""))
    }
}
