#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import XCTest
@testable import OpenVPNLink
import BrowserCore

final class VPNEndpointTests: XCTestCase {
    func testServerLiteralMustMatchRequestedFamily() {
        for (host, expected, wrong) in [("192.0.2.1", TunnelAddress.Family.v4, TunnelAddress.Family.v6),
                                        ("[2001:db8::1]", .v6, .v4)] {
            let address = TunnelAddress(host)
            XCTAssertNotNil(address)
            XCTAssertEqual(TunnelAddress.resolveServer(host), address)
            XCTAssertEqual(TunnelAddress.resolveServer(host, family: expected), address)
            XCTAssertNil(TunnelAddress.resolveServer(host, family: wrong))
        }
    }
}

/// The forwarders that are OpenVPN's only way to its servers: each carries to its one target,
/// UDP only for the first local sender, TCP both ways with its ends passed on.
final class LoopbackForwardersTests: XCTestCase {
    func testDroppingOwnerAfterAbortedLaunchReleasesPort() throws {
        // A tunnel setup error can discard the owner before it can call stop().
        let local = TunnelAddress("127.0.0.1")!
        var owner: LoopbackForwarders? = try .init(targets: [.init(address: local, port: 9, transport: .udp)])
        let port = try XCTUnwrap(owner?.ports.first)
        weak var reference = owner
        owner = nil
        XCTAssertNil(reference)

        let probe = socket(AF_INET, TestSockets.datagram, 0)
        XCTAssertGreaterThanOrEqual(probe, 0)
        defer { close(probe) }
        var storage = sockaddr_storage()
        let length = TunnelSystem.fill(&storage, address: local, port: port)
        for _ in 0..<100 {
            let result = withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { systemBind(probe, $0, length) }
            }
            if result == 0 { return }
            guard errno == EADDRINUSE else { return XCTFail("bind failed with errno \(errno)") }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTFail("forwarder still owns the port")
    }

    private func udpSocket(bindTo port: UInt16 = 0) -> (Int32, UInt16) {
        let descriptor = socket(AF_INET, TestSockets.datagram, 0)
        var storage = sockaddr_storage()
        let length = TunnelSystem.fill(&storage, address: TunnelAddress("127.0.0.1")!, port: port)
        _ = withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { systemBind(descriptor, $0, length) } }
        TestSockets.setTimeout(descriptor, seconds: 3)
        return (descriptor, TunnelSystem.localAddress(descriptor)!.port)
    }

    private func sendTo(_ descriptor: Int32, port: UInt16, _ bytes: [UInt8]) {
        var storage = sockaddr_storage()
        let length = TunnelSystem.fill(&storage, address: TunnelAddress("127.0.0.1")!, port: port)
        _ = withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(descriptor, bytes, bytes.count, 0, $0, length) } }
    }

    private func receive(_ descriptor: Int32) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: 2048)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        return count > 0 ? Array(buffer[0..<count]) : nil
    }

    func testUDPGoesToItsTargetAndComesBackToItsFirstSenderOnly() throws {
        let (server, serverPort) = udpSocket()
        defer { close(server) }
        let forwarders = try LoopbackForwarders(targets: [.init(address: TunnelAddress("127.0.0.1")!, port: serverPort, transport: .udp)])
        defer { forwarders.stop() }
        let (client, _) = udpSocket()
        let (intruder, _) = udpSocket()
        defer { close(client); close(intruder) }

        sendTo(client, port: forwarders.ports[0], Array("hello".utf8))
        // The server sees it from the forwarder's own socket, and answers there.
        var from = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var buffer = [UInt8](repeating: 0, count: 2048)
        let count = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(server, &buffer, buffer.count, 0, $0, &length) } }
        XCTAssertEqual(Array(buffer[0..<max(0, count)]), Array("hello".utf8))
        _ = withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(server, Array("answer".utf8), 6, 0, $0, length) } }
        XCTAssertEqual(receive(client), Array("answer".utf8))

        // Another sender on this Mac is not carried, and gets nothing back.
        sendTo(intruder, port: forwarders.ports[0], Array("intrude".utf8))
        Thread.sleep(forTimeInterval: 0.3)
        var pending = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&pending, 1, 300), 0, "nothing reached the server from the second sender")
        XCTAssertEqual(forwarders.currentCounts.refused, 1)
    }

    func testMissingIPv6RouteLeavesOtherTargetsAtTheirOriginalIndices() throws {
        let (server, serverPort) = udpSocket()
        let (client, clientPort) = udpSocket()
        defer { close(client); close(server) }
        let ipv4 = LoopbackForwarders.Target(address: TunnelAddress("127.0.0.1")!, port: serverPort, transport: .udp)
        let ipv6 = LoopbackForwarders.Target(address: TunnelAddress("2001:db8::1")!, port: 1194, transport: .udp)
        let tcp = LoopbackForwarders.Target(address: ipv4.address, port: 443, transport: .tcp)
        let connect: LoopbackForwarders.UDPConnector = { fd, target in
            if target.address.family == .v6 { errno = EHOSTUNREACH; return -1 }
            return TunnelSystem.connect(fd, to: target.address, port: target.port)
        }
        for (targets, expected) in [([ipv6, ipv4, tcp], [1, 2]), ([ipv4, ipv6, tcp], [0, 2])] {
            let relay = try LoopbackForwarders(targets: targets, udpClientPort: clientPort, connectUDP: connect)
            defer { relay.stop() }
            XCTAssertEqual(relay.bindings.map(\.targetIndex), expected)
            sendTo(client, port: try XCTUnwrap(relay.bindings.first?.port), [7])
            XCTAssertEqual(receive(server), [7])
        }
        XCTAssertThrowsError(try LoopbackForwarders(targets: [ipv6], udpClientPort: clientPort, connectUDP: connect)) {
            XCTAssertEqual($0 as? LoopbackForwarders.ForwarderError, .socket(EHOSTUNREACH))
        }
        XCTAssertThrowsError(try LoopbackForwarders(targets: [tcp, ipv6], udpClientPort: clientPort, connectUDP: { _, _ in
            errno = EMFILE
            return -1
        })) { XCTAssertEqual($0 as? LoopbackForwarders.ForwarderError, .socket(EMFILE)) }
    }

    func testRestartRenewsOnlyServerSocketAndKeepsPinnedClient() throws {
        let (server, serverPort) = udpSocket()
        let (client, clientPort) = udpSocket()
        let (other, _) = udpSocket()
        defer { close(client); close(other); close(server) }
        let relay = try LoopbackForwarders(targets: [
            .init(address: TunnelAddress("127.0.0.1")!, port: serverPort, transport: .udp)
        ], udpClientPort: clientPort)
        defer { relay.stop() }
        let port = relay.ports[0]
        func roundTrip(_ byte: UInt8) throws -> UInt16 {
            sendTo(client, port: port, [byte])
            var source = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            var request: UInt8 = 0
            let count = withUnsafeMutablePointer(to: &source) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(server, &request, 1, 0, $0, &length) }
            }
            XCTAssertEqual(count, 1)
            XCTAssertEqual(request, byte)
            let externalPort = try XCTUnwrap(TunnelSystem.endpoint(of: source)?.port)
            sendTo(server, port: externalPort, [byte])
            XCTAssertEqual(receive(client), [byte])
            return externalPort
        }
        var previous = try roundTrip(1)
        for byte: UInt8 in [2, 3] {
            relay.restartUDP()
            sendTo(other, port: port, [0])
            let next = try roundTrip(byte)
            XCTAssertNotEqual(previous, next)
            previous = next
        }
        XCTAssertEqual(relay.currentCounts.refused, 2)
        relay.stop()
        relay.restartUDP()
    }

    func testAssignedUDPPortRejectsOtherSendersEvenBeforeFirstPacket() throws {
        let (server, serverPort) = udpSocket()
        let (client, clientPort) = udpSocket()
        let (other, _) = udpSocket()
        defer { close(client); close(other); close(server) }
        let forwarders = try LoopbackForwarders(targets: [
            .init(address: TunnelAddress("127.0.0.1")!, port: serverPort, transport: .udp)
        ], udpClientPort: clientPort)
        defer { forwarders.stop() }
        let port = forwarders.ports[0]
        sendTo(other, port: port, [1])
        sendTo(client, port: port, [2])
        sendTo(other, port: port, [3])
        sendTo(client, port: port, [4])
        XCTAssertEqual(receive(server), [2])
        XCTAssertEqual(receive(server), [4])
        XCTAssertEqual(forwarders.currentCounts.refused, 2)
    }

    #if os(macOS)
    // The real client must get a second handshake through the *same* forwarder.
    // A local UDP sink is enough. No TUN, network routes, VPN account or server.
    func testOpenVPNRestartsThroughTheSameForwarder() throws {
        try restartOpenVPN(mixed: false)
    }

    func testOpenVPNCanSwitchFromUDPToTCPAndBack() throws {
        try restartOpenVPN(mixed: true)
    }

    private func restartOpenVPN(mixed: Bool) throws {
        guard let path = ProcessInfo.processInfo.environment["LUMEN_TEST_OPENVPN"] else {
            throw XCTSkip("Set LUMEN_TEST_OPENVPN to run the bundled client")
        }
        let (server, serverPort) = udpSocket()
        defer { close(server) }
        let tcp = mixed ? TestSockets.listener() : nil
        defer { if let tcp { close(tcp.descriptor) } }
        let (reservation, sourcePort) = try XCTUnwrap(TunnelSystem.loopbackDatagramSocket())
        var reserved = true
        defer { if reserved { close(reservation) } }
        let local = TunnelAddress("127.0.0.1")!
        var targets = [LoopbackForwarders.Target(address: local, port: serverPort, transport: .udp)]
        if let tcp { targets.append(.init(address: local, port: tcp.port, transport: .tcp)) }
        let forwarders = try LoopbackForwarders(targets: targets, udpClientPort: sourcePort)
        defer { forwarders.stop() }
        let ports = Dictionary(uniqueKeysWithValues: forwarders.bindings.map { ($0.targetIndex, $0.port) })
        let fingerprint = Array(repeating: "AB", count: 32).joined(separator: ":")
        let configuration = try OpenVPNConfiguration.parse("""
            client
            dev tun
            peer-fingerprint \(fingerprint)
            remote-cert-tls server
            auth-user-pass
            remote vpn.invalid 1194 udp
            \(mixed ? "remote other.invalid 443 tcp6-client" : "")
            """)
        let text = try configuration.runtime(forwarders: ports, tunnelProgram: "/usr/bin/false",
                                             username: "fixture", password: "test",
                                             listeningDescriptor: 7, statusDescriptor: 8,
                                             verifierHex: String(repeating: "ab", count: 32), udpClientPort: sourcePort)
        let client = Process()
        client.executableURL = URL(fileURLWithPath: path)
        client.arguments = ["--config", "stdin"]
        let input = Pipe(), log = Pipe()
        client.standardInput = input
        client.standardOutput = log
        client.standardError = log
        close(reservation)
        reserved = false
        try client.run()
        defer {
            if client.isRunning { client.terminate() }
            client.waitUntilExit()
        }
        try input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try input.fileHandleForWriting.close()
        let first = try XCTUnwrap(receive(server), "missing initial handshake")
        guard client.isRunning else { return XCTFail("client exited before restart") }
        XCTAssertEqual(kill(client.processIdentifier, SIGUSR1), 0)
        forwarders.restartUDP()
        if let tcp {
            var pending = pollfd(fd: tcp.descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&pending, 1, 7000) == 1 else { return XCTFail("no TCP fallback") }
            let connection = accept(tcp.descriptor, nil, nil)
            guard connection >= 0 else { return XCTFail("TCP accept failed") }
            defer { close(connection) }
            TestSockets.setTimeout(connection, seconds: 3)
            XCTAssertNotNil(receive(connection), "missing TCP handshake")
            guard client.isRunning else { return XCTFail("client exited during TCP fallback") }
            XCTAssertEqual(kill(client.processIdentifier, SIGUSR1), 0)
            forwarders.restartUDP()
        }
        TestSockets.setTimeout(server, seconds: 7)
        let next = receive(server)
        if client.isRunning { client.terminate() }
        client.waitUntilExit()
        let lines = String(decoding: log.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(lines.contains("SIGUSR1"))
        XCTAssertNotNil(next, "restart packet was not forwarded")
        XCTAssertNotEqual(first, next)
        XCTAssertEqual(forwarders.currentCounts.refused, 0)
        XCTAssertEqual(lines.components(separatedBy: "127.0.0.1:\(sourcePort)").count - 1, 2)
    }
    #endif

    func testTCPCarriesBothWaysAndPassesEachEndOn() throws {
        let (listener, port) = TestSockets.listener()
        defer { close(listener) }
        let payload = TestSockets.random(count: 2 << 20)
        let upload = TestSockets.random(count: 1 << 20)
        let served = expectation(description: "the server read the client's bytes to their end")
        var received: [UInt8] = []
        Thread {
            let connection = accept(listener, nil, nil)
            TestSockets.setTimeout(connection, seconds: 20)
            TestSockets.sendAll(connection, payload)
            shutdown(connection, Int32(SHUT_WR))
            received = TestSockets.receiveToEnd(connection).bytes
            close(connection)
            served.fulfill()
        }.start()
        let forwarders = try LoopbackForwarders(targets: [.init(address: TunnelAddress("127.0.0.1")!, port: port, transport: .tcp)])
        defer { forwarders.stop() }
        let client = TestSockets.connect(to: "127.0.0.1", port: forwarders.ports[0])
        defer { close(client) }
        Thread {
            TestSockets.sendAll(client, upload)
            shutdown(client, Int32(SHUT_WR))
        }.start()
        let (bytes, ended) = TestSockets.receiveToEnd(client)
        XCTAssertTrue(ended)
        XCTAssertTrue(bytes == payload)
        wait(for: [served], timeout: 20)
        XCTAssertTrue(received == upload)
    }

    func testATargetThatRefusesEndsTheClientsConnection() throws {
        // A port nothing listens on: the forwarder's connection is refused, and so is the client's.
        let (probe, port) = TestSockets.listener()
        close(probe)
        let forwarders = try LoopbackForwarders(targets: [.init(address: TunnelAddress("127.0.0.1")!, port: port, transport: .tcp)])
        defer { forwarders.stop() }
        let client = TestSockets.connect(to: "127.0.0.1", port: forwarders.ports[0])
        defer { close(client) }
        let (bytes, ended) = TestSockets.receiveToEnd(client)
        XCTAssertTrue(bytes.isEmpty)
        XCTAssertTrue(ended)
    }

    func testStoppedForwardersCloseTheirPorts() throws {
        let forwarders = try LoopbackForwarders(targets: [.init(address: TunnelAddress("127.0.0.1")!, port: 9, transport: .tcp)])
        let port = forwarders.ports[0]
        forwarders.stop()
        Thread.sleep(forTimeInterval: 1.5)
        let descriptor = socket(AF_INET, TestSockets.stream, 0)
        defer { close(descriptor) }
        var storage = sockaddr_storage()
        let length = TunnelSystem.fill(&storage, address: TunnelAddress("127.0.0.1")!, port: port)
        let result = withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc_connect(descriptor, $0, length) } }
        XCTAssertNotEqual(result, 0, "nothing listens there any more")
    }
}
