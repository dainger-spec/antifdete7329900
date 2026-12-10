/// Drives the single outgoing call to a PPTP server. The caller owns TCP I/O,
/// times out the initial negotiation, and closes the link if the peer stops answering.
package struct PPTPControlSession {
    package enum State: Equatable {
        case starting
        case calling
        case connected(peer: UInt16, receiveWindow: UInt16)
        case ended
    }

    package enum Failure: Error, Equatable {
        case unexpectedMessage
        case incompatibleVersion
        case serverRefused(result: UInt8, error: UInt8)
        case wrongCall
    }

    package let localCallID: UInt16
    package let receiveWindow: UInt16
    package private(set) var state: State = .starting

    package init(localCallID: UInt16, receiveWindow: UInt16) {
        self.localCallID = localCallID
        self.receiveWindow = receiveWindow
    }

    package var initialMessage: PPTPWire.Control { .start() }

    package mutating func receive(_ message: PPTPWire.Control) throws -> [PPTPWire.Control] {
        guard state != .ended else { throw Failure.unexpectedMessage }
        let body = message.body
        switch message.type {
        case 2: // Start-Control-Connection-Reply
            guard state == .starting, body.count == 144 else { throw Failure.unexpectedMessage }
            guard body.uint16(at: 0) == 0x0100 else { throw Failure.incompatibleVersion }
            try requireSuccess(body[2], error: body[3])
            state = .calling
            return [.outgoingCall(id: localCallID, receiveWindow: receiveWindow)]
        case 8: // Outgoing-Call-Reply
            guard state == .calling, body.count == 20 else { throw Failure.unexpectedMessage }
            guard body.uint16(at: 2) == localCallID else { throw Failure.wrongCall }
            try requireSuccess(body[4], error: body[5])
            let peer = body.uint16(at: 0)
            state = .connected(peer: peer, receiveWindow: max(1, body.uint16(at: 12)))
            return [.setLinkInfo(peer: peer)]
        case 3: // Stop-Control-Connection-Request
            guard body.count == 4 else { throw Failure.unexpectedMessage }
            state = .ended
            return [.init(type: 4, body: [1, 0, 0, 0])]
        case 4: // Stop-Control-Connection-Reply
            guard body.count == 4 else { throw Failure.unexpectedMessage }
            state = .ended
            return []
        case 5: // Echo-Request
            guard body.count == 4 else { throw Failure.unexpectedMessage }
            return [.init(type: 6, body: body + [1, 0, 0, 0])]
        case 6: // Echo-Reply
            guard body.count == 8 else { throw Failure.unexpectedMessage }
            try requireSuccess(body[4], error: body[5])
            return []
        case 13: // Call-Disconnect-Notify
            guard case .connected(let peer, _) = state, body.count == 136 else { throw Failure.unexpectedMessage }
            guard body.uint16(at: 0) == peer else { throw Failure.wrongCall }
            state = .ended
            return []
        case 14, 15: // WAN-Error-Notify and Set-Link-Info
            guard case .connected = state, body.count == (message.type == 14 ? 28 : 12) else {
                throw Failure.unexpectedMessage
            }
            guard body.uint16(at: 0) == localCallID else { throw Failure.wrongCall }
            return []
        default:
            // Ignore unknown and unused message types after validating the control header.
            return []
        }
    }

    package func closingMessages() -> [PPTPWire.Control] {
        guard state != .ended else { return [] }
        let stop = PPTPWire.Control(type: 3, body: [1, 0, 0, 0])
        guard case .connected = state else { return [stop] }
        var clear: [UInt8] = []
        clear.put(localCallID)
        clear.put(UInt16(0))
        return [.init(type: 12, body: clear), stop]
    }

    private func requireSuccess(_ result: UInt8, error: UInt8) throws {
        guard result == 1 else { throw Failure.serverRefused(result: result, error: error) }
    }
}
