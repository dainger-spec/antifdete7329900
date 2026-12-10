import XCTest
@testable import PPTPLink

final class PPTPControlSessionTests: XCTestCase {
    private let localID: UInt16 = 32_001
    private let peerID: UInt16 = 31_000

    func testOutgoingCallAndDisconnect() throws {
        var session = PPTPControlSession(localCallID: localID, receiveWindow: 64)
        XCTAssertEqual(session.initialMessage.type, 1)
        XCTAssertEqual(try session.receive(startReply()), [.outgoingCall(id: localID, receiveWindow: 64)])
        XCTAssertEqual(try session.receive(callReply(for: localID)), [.setLinkInfo(peer: peerID)])
        XCTAssertEqual(session.state, .connected(peer: peerID, receiveWindow: 16))
        XCTAssertEqual(session.closingMessages().map(\.type), [12, 3])
        XCTAssertEqual(session.closingMessages()[0].body.uint16(at: 0), localID)
        XCTAssertEqual(try session.receive(.echo(id: 0x55123456)), [.init(type: 6, body: [0x55, 0x12, 0x34, 0x56, 1, 0, 0, 0])])
        var disconnect: [UInt8] = []
        disconnect.put(peerID)
        disconnect += [1, 0, 0, 0] + [UInt8](repeating: 0, count: 130)
        XCTAssertEqual(try session.receive(.init(type: 13, body: disconnect)), [])
        XCTAssertEqual(session.state, .ended)
        XCTAssertTrue(session.closingMessages().isEmpty)
    }

    func testRefusesBadRepliesBeforeConnecting() throws {
        var session = PPTPControlSession(localCallID: localID, receiveWindow: 64)
        XCTAssertThrowsError(try session.receive(callReply(for: localID))) {
            XCTAssertEqual($0 as? PPTPControlSession.Failure, .unexpectedMessage)
        }
        XCTAssertThrowsError(try session.receive(startReply(result: 2))) {
            XCTAssertEqual($0 as? PPTPControlSession.Failure, .serverRefused(result: 2, error: 0))
        }
        _ = try session.receive(startReply())
        XCTAssertThrowsError(try session.receive(callReply(for: 1))) {
            XCTAssertEqual($0 as? PPTPControlSession.Failure, .wrongCall)
        }
        XCTAssertThrowsError(try session.receive(callReply(for: localID, result: 7))) {
            XCTAssertEqual($0 as? PPTPControlSession.Failure, .serverRefused(result: 7, error: 0))
        }
        XCTAssertEqual(session.state, .calling)
    }

    private func startReply(result: UInt8 = 1) -> PPTPWire.Control {
        .init(type: 2, body: [1, 0, result, 0] + [UInt8](repeating: 0, count: 140))
    }

    private func callReply(for id: UInt16, result: UInt8 = 1) -> PPTPWire.Control {
        var body: [UInt8] = []
        body.put(peerID)
        body.put(id)
        body += [result, 0, 0, 0]
        body.put(UInt32(100_000_000))
        body.put(UInt16(16))
        body += [UInt8](repeating: 0, count: 6)
        return .init(type: 8, body: body)
    }
}
