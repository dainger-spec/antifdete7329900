import CLwIP
import XCTest

final class PPTPPPPTests: XCTestCase {
    private final class Peer {
        var sent: [[UInt8]] = []
        var address: [UInt8]?
        var dns: [UInt8]?
        var error: Int32?

        func feed(_ protocolBytes: [UInt8], _ body: [UInt8]) {
            (protocolBytes + body).withUnsafeBufferPointer { lumen_ppp_input($0.baseAddress, $0.count) }
        }

        func last(_ protocolBytes: [UInt8], code: UInt8) throws -> [UInt8] {
            try XCTUnwrap(sent.last { $0.starts(with: protocolBytes + [code]) })
        }
    }

    private func withLink(requireMPPE: Bool, _ body: (Peer) throws -> Void) rethrows {
        let peer = Peer()
        let started = lumen_ppp_start("user", "secret", requireMPPE ? 1 : 0, { context, bytes, count in
            let peer = Unmanaged<Peer>.fromOpaque(context!).takeUnretainedValue()
            peer.sent.append(Array(UnsafeBufferPointer(start: bytes, count: count)))
        }, { context, error, _, address, dns in
            let peer = Unmanaged<Peer>.fromOpaque(context!).takeUnretainedValue()
            if error != 0 { peer.error = error }
            peer.address = address.map { Array(UnsafeBufferPointer(start: $0, count: 4)) }
            peer.dns = dns.map { Array(UnsafeBufferPointer(start: $0, count: 8)) }
        }, Unmanaged.passUnretained(peer).toOpaque())
        XCTAssertEqual(started, 1)
        defer { lumen_ppp_stop() }
        try body(peer)
    }

    func testLCPAuthenticationAddressAndDNS() throws {
        try withLink(requireMPPE: false) { peer in
            let lcp: [UInt8] = [0xc0, 0x21], pap: [UInt8] = [0xc0, 0x23], ipcp: [UInt8] = [0x80, 0x21]
            let localLCP = try peer.last(lcp, code: 1)
            peer.feed(lcp, [1, 13, 0, 8, 3, 4, 0xc0, 0x23]) // Ask for PAP.
            var acknowledgement = Array(localLCP.dropFirst(2))
            acknowledgement[0] = 2
            peer.feed(lcp, acknowledgement)
            let login = try peer.last(pap, code: 1)
            var expectedLogin: [UInt8] = [4]
            expectedLogin.append(contentsOf: "user".utf8)
            expectedLogin.append(6)
            expectedLogin.append(contentsOf: "secret".utf8)
            XCTAssertEqual(Array(login.dropFirst(6)), expectedLogin)
            peer.feed(pap, [2, login[3], 0, 5, 0])

            let initial = try peer.last(ipcp, code: 1)
            let address: [UInt8] = [10, 8, 0, 2], dns: [UInt8] = [10, 8, 0, 1]
            peer.feed(ipcp, [1, 14, 0, 10, 3, 6, 10, 8, 0, 1])
            var configureNak: [UInt8] = [3, initial[3], 0, 22, 3, 6]
            configureNak.append(contentsOf: address)
            configureNak.append(contentsOf: [129, 6])
            configureNak.append(contentsOf: dns)
            configureNak.append(contentsOf: [131, 6])
            configureNak.append(contentsOf: dns)
            peer.feed(ipcp, configureNak)
            let configured = try peer.last(ipcp, code: 1)
            var configuredAck = Array(configured.dropFirst(2))
            configuredAck[0] = 2
            peer.feed(ipcp, configuredAck)

            XCTAssertNil(peer.error)
            XCTAssertEqual(peer.address, address)
            XCTAssertEqual(peer.dns, dns + dns)
        }
    }

    func testRequiredEncryptionRefusesPasswordAuthentication() {
        withLink(requireMPPE: true) { peer in
            let lcp: [UInt8] = [0xc0, 0x21]
            peer.feed(lcp, [1, 1, 0, 8, 3, 4, 0xc0, 0x23])
            XCTAssertFalse(peer.sent.contains { $0.starts(with: [0xc0, 0x23]) })
            let rejection = peer.sent.last { $0.starts(with: lcp + [3]) || $0.starts(with: lcp + [4]) }
            XCTAssertNotNil(rejection)
            XCTAssertNil(peer.address)
        }
    }
}
