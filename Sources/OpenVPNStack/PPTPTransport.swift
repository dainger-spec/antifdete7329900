import CLwIP
import OpenVPNLink
import PPTPLink
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A PPTP connection on a TCP stream and a separate connected GRE datagram
/// channel. Both descriptors belong to the caller. All calls, including those
/// from lwIP, run on the same thread as the tunnel server.
final class PPTPTransport {
    enum Failure: String, Error {
        case timedOut, control, refused, gre, authentication, negotiation, closed
    }

    struct Network {
        let address: TunnelAddress
        let dns: [TunnelSettings.DNSServer]
        let mtu: Int
    }

    let control: Int32
    let gre: Int32
    private let user: String
    private let secret: String
    private let requireEncryption: Bool
    private var stream = PPTPWire.ControlStream()
    private var session: PPTPControlSession
    private var controlWrites: [UInt8] = []
    private var greWrites: [[UInt8]] = []
    private var lastReceived: UInt32?
    private var ackPending = false
    private var nextSequence: UInt32 = 0
    private var outstanding: [(sequence: UInt32, at: Double)] = []
    private var pppStarted = false
    private var nextEcho = TunnelSystem.now + 25
    private var echo: (id: UInt32, expires: Double)?
    private var scratch = [UInt8](repeating: 0, count: 8192)

    private(set) var network: Network?
    private(set) var failure: Failure?

    init(control: Int32, gre: Int32, localCallID: UInt16, user: String, secret: String, requireEncryption: Bool) {
        self.control = control
        self.gre = gre
        self.user = user
        self.secret = secret
        self.requireEncryption = requireEncryption
        session = PPTPControlSession(localCallID: localCallID, receiveWindow: 64)
        controlWrites = session.initialMessage.bytes
        for fd in [control, gre] {
            TunnelSystem.setNonBlocking(fd)
            TunnelSystem.setNoSigPipe(fd)
        }
    }

    var controlEvents: Int16 {
        Int16(POLLIN) | (controlWrites.isEmpty ? 0 : Int16(POLLOUT))
    }

    var greEvents: Int16 {
        Int16(POLLIN) | (canSendData || ackPending ? Int16(POLLOUT) : 0)
    }

    private var canSendData: Bool {
        guard case .connected(_, let window) = session.state else { return false }
        return !greWrites.isEmpty && outstanding.count < min(64, Int(window))
    }

    func step(control readyControl: Int16, gre readyGRE: Int16) {
        guard failure == nil else { return }
        let now = TunnelSystem.now
        if readyControl & Int16(POLLIN) != 0 { readControl() }
        if readyControl & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { failure = failure ?? .closed }
        if failure != nil { return }
        if readyGRE & Int16(POLLIN) != 0 { readGRE() }
        if readyGRE & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { failure = failure ?? .gre }
        if failure != nil { return }
        lumen_net_poll_timers()
        if failure != nil { return }

        // GRE does not retransmit lost frames. The peer's window progresses
        // after a lost ACK as well, so a missing datagram cannot stall PPP.
        outstanding.removeAll { now - $0.at >= 1 }
        if let echo, now >= echo.expires {
            failure = .timedOut
            return
        }
        if echo == nil, now >= nextEcho, case .connected = session.state {
            let id = UInt32.random(in: UInt32.min...UInt32.max)
            echo = (id, now + 15)
            nextEcho = now + 25
            controlWrites += PPTPWire.Control.echo(id: id).bytes
        }
        flushControl()
        flushGRE(now: now)
    }

    func close() {
        if pppStarted {
            lumen_ppp_stop()
            pppStarted = false
        }
        for message in session.closingMessages() { controlWrites += message.bytes }
        flushControl()
    }

    private func readControl() {
        for _ in 0..<16 {
            let count = scratch.withUnsafeMutableBytes { TunnelSystem.receive(control, $0) }
            if count == 0 { failure = .closed; return }
            if count < 0 {
                if !TunnelSystem.wouldBlock(TunnelSystem.lastError) { failure = .control }
                return
            }
            do {
                for message in try stream.read(Array(scratch.prefix(count))) {
                    guard controlWrites.count <= 65_536 else { failure = .control; return }
                    let replies = try session.receive(message)
                    for reply in replies { controlWrites += reply.bytes }
                    if message.type == 6, message.body.uint32(at: 0) == echo?.id { echo = nil }
                    if session.state == .ended { flushControl(); failure = .closed; return }
                    if case .connected = session.state, !pppStarted { startPPP() }
                    if failure != nil { return }
                }
            } catch PPTPControlSession.Failure.serverRefused {
                failure = .refused
                return
            } catch {
                failure = .control
                return
            }
        }
    }

    private func flushControl() {
        while !controlWrites.isEmpty {
            let count = controlWrites.withUnsafeBytes { TunnelSystem.send(control, $0) }
            if count > 0 {
                controlWrites.removeFirst(count)
            } else {
                if !TunnelSystem.wouldBlock(TunnelSystem.lastError) { failure = failure ?? .control }
                return
            }
        }
    }

    private func readGRE() {
        for _ in 0..<256 {
            let count = scratch.withUnsafeMutableBytes { TunnelSystem.receive(gre, $0) }
            if count == 0 { failure = .gre; return }
            if count < 0 {
                if !TunnelSystem.wouldBlock(TunnelSystem.lastError) { failure = .gre }
                return
            }
            guard case .connected = session.state, pppStarted,
                  let packet = PPTPWire.GRE(Array(scratch.prefix(count))), packet.callID == session.localCallID else { continue }
            if let acknowledgement = packet.acknowledgement,
               PPTPWire.GRE.isAfter(nextSequence, acknowledgement) {
                outstanding.removeAll { !PPTPWire.GRE.isAfter($0.sequence, acknowledgement) }
            }
            guard let sequence = packet.sequence else { continue }
            ackPending = true
            guard lastReceived.map({ PPTPWire.GRE.isAfter(sequence, $0) }) != false else { continue }
            lastReceived = sequence
            packet.payload.withUnsafeBufferPointer { lumen_ppp_input($0.baseAddress, $0.count) }
            if failure != nil { return }
        }
    }

    private func flushGRE(now: Double) {
        guard case .connected(let peer, _) = session.state else { return }
        for _ in 0..<64 {
            let payload = canSendData ? greWrites[0] : []
            let sequence: UInt32? = payload.isEmpty ? nil : nextSequence
            guard let datagram = PPTPWire.GRE(callID: peer, sequence: sequence,
                                              acknowledgement: ackPending ? lastReceived : nil, payload: payload) else { return }
            let bytes = datagram.bytes
            if bytes.withUnsafeBytes({ TunnelSystem.send(gre, $0) }) != bytes.count {
                let code = TunnelSystem.lastError
                if !TunnelSystem.wouldBlock(code) && code != ENOBUFS { failure = .gre }
                return
            }
            ackPending = false
            if let sequence {
                outstanding.append((sequence, now))
                nextSequence &+= 1
                greWrites.removeFirst()
            }
        }
    }

    private func startPPP() {
        pppStarted = lumen_ppp_start(user, secret, requireEncryption ? 1 : 0, { context, bytes, count in
            guard let context, let bytes else { return }
            let owner = Unmanaged<PPTPTransport>.fromOpaque(context).takeUnretainedValue()
            if owner.greWrites.count < 256 { owner.greWrites.append(Array(UnsafeBufferPointer(start: bytes, count: count))) }
        }, { context, error, mtu, address, dns in
            guard let context else { return }
            let owner = Unmanaged<PPTPTransport>.fromOpaque(context).takeUnretainedValue()
            guard error == 0, let address else {
                owner.failure = error == LUMEN_PPP_ERR_AUTHENTICATION ? .authentication : .negotiation
                return
            }
            guard let local = TunnelAddress(family: .v4, bytes: Array(UnsafeBufferPointer(start: address, count: 4))),
                  !local.isAny else { owner.failure = .negotiation; return }
            var servers: [TunnelSettings.DNSServer] = []
            if let dns {
                for offset in [0, 4] {
                    let bytes = UnsafeBufferPointer(start: dns.advanced(by: offset), count: 4)
                    if let ip = TunnelAddress(family: .v4, bytes: Array(bytes)), !ip.isAny,
                       !servers.contains(where: { $0.address == ip }) {
                        servers.append(.init(address: ip, port: 53))
                    }
                }
            }
            owner.network = Network(address: local, dns: servers, mtu: Int(mtu))
        }, Unmanaged.passUnretained(self).toOpaque()) == 1
        if !pppStarted { failure = .negotiation }
    }
}
