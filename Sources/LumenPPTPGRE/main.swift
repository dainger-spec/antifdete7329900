import Darwin
import Foundation
import PPTPLink
import Security

private struct SocketFailure: Error { let code: Int32 }

/// Opens one kernel GRE socket. The unprivileged process receives a connected
/// UNIX datagram socket. It cannot set IP headers or redirect the GRE socket.
private final class GREChannel {
    let handoff: FileHandle
    private let raw: Int32
    private let local: Int32
    private let peer: [UInt8]
    private let callID: UInt16
    private let queue = DispatchQueue(label: "Lumen.PPTP.GRE")
    private let outside: DispatchSourceRead
    private let inside: DispatchSourceRead

    init(peer: [UInt8], callID: UInt16) throws {
        guard peer.count == 4, peer[0] > 0, peer[0] < 224, callID != 0 else {
            throw SocketFailure(code: EINVAL)
        }
        let socketFD = socket(AF_INET, SOCK_RAW, IPPROTO_GRE)
        guard socketFD >= 0 else { throw SocketFailure(code: errno) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        withUnsafeMutableBytes(of: &address.sin_addr) { $0.copyBytes(from: peer) }
        let length = socklen_t(address.sin_len)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socketFD, $0, length) }
        }
        guard connected == 0 else {
            let code = errno
            close(socketFD)
            throw SocketFailure(code: code)
        }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
            let code = errno
            close(socketFD)
            throw SocketFailure(code: code)
        }
        for fd in [socketFD, pair[0], pair[1]] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        self.raw = socketFD
        local = pair[0]
        handoff = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        self.peer = peer
        self.callID = callID
        outside = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: queue)
        inside = DispatchSource.makeReadSource(fileDescriptor: pair[0], queue: queue)
        outside.setEventHandler { [weak self] in self?.forwardInbound() }
        inside.setEventHandler { [weak self] in self?.forwardOutbound() }
        outside.setCancelHandler { close(socketFD) }
        let localFD = local
        inside.setCancelHandler { close(localFD) }
        outside.resume()
        inside.resume()
    }

    deinit {
        inside.cancel()
        outside.cancel()
    }

    private func forwardInbound() {
        var bytes = [UInt8](repeating: 0, count: 8192)
        for _ in 0..<128 {
            let count = bytes.withUnsafeMutableBytes { recv(raw, $0.baseAddress, $0.count, 0) }
            guard count >= 0 else { return }
            guard count >= 20, bytes[0] >> 4 == 4, bytes[9] == IPPROTO_GRE,
                  bytes[12..<16].elementsEqual(peer) else { continue }
            let header = Int(bytes[0] & 15) * 4
            guard header >= 20, header + 8 <= count,
                  let greeting = PPTPWire.GRE(Array(bytes[header..<count])), greeting.callID == callID else { continue }
            _ = bytes.withUnsafeBytes {
                send(local, $0.baseAddress?.advanced(by: header), count - header, 0)
            }
        }
    }

    private func forwardOutbound() {
        var bytes = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<128 {
            let count = bytes.withUnsafeMutableBytes { recv(local, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { return }
            guard count <= 1620, PPTPWire.GRE(Array(bytes.prefix(count))) != nil else { continue }
            _ = bytes.withUnsafeBytes { send(raw, $0.baseAddress, count, 0) }
        }
    }
}

private final class Client: NSObject, PPTPGREService {
    private let lock = NSLock()
    private var channel: GREChannel?

    func open(_ remoteIPv4: Data, callID: UInt16, reply: @escaping (FileHandle?, Int32) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard channel == nil, remoteIPv4.count == 4 else { reply(nil, EINVAL); return }
        do {
            let channel = try GREChannel(peer: [UInt8](remoteIPv4), callID: callID)
            self.channel = channel
            reply(channel.handoff, 0)
        } catch let failure as SocketFailure {
            reply(nil, failure.code)
        } catch {
            reply(nil, EIO)
        }
    }
}

private final class Daemon: NSObject, NSXPCListenerDelegate {
    let requirement: String

    init(bundleID: String, teamID: String) {
        requirement = "anchor apple generic and identifier \"\(bundleID)\" and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: PPTPGREService.self)
        connection.exportedObject = Client()
        connection.resume()
        return true
    }

    static func ownTeam() -> String? {
        var code: SecCode?
        var physical: SecStaticCode?
        var properties: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &physical) == errSecSuccess, let physical,
              SecCodeCopySigningInformation(physical, SecCSFlags(rawValue: kSecCSSigningInformation), &properties) == errSecSuccess,
              let fields = properties as? [String: Any] else { return nil }
        return fields[kSecCodeInfoTeamIdentifier as String] as? String
    }
}

let arguments = CommandLine.arguments
guard arguments.count == 2,
      arguments[1].range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil,
      let team = Daemon.ownTeam(),
      team.range(of: #"^[A-Z0-9]+$"#, options: .regularExpression) != nil else { exit(1) }
private let delegate = Daemon(bundleID: arguments[1], teamID: team)
let listener = NSXPCListener(machServiceName: PPTPGRENames.label(bundleID: arguments[1]))
listener.delegate = delegate
listener.resume()
RunLoop.current.run()
