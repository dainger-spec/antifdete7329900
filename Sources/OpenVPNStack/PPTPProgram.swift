import Foundation
import OpenVPNLink
import PPTPLink
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum PPTPProgram {
    public static func run() -> Int32 {
        let status = TunnelStatus(descriptor: STDOUT_FILENO)
        guard let data = try? readRequest(),
              data.count <= PPTPProgramRequest.maximumRequestLength,
              let request = try? JSONDecoder().decode(PPTPProgramRequest.self, from: data),
              request.verifier.count == 32, request.callID != 0,
              TunnelListener.check(PPTPProgramRequest.listener) != nil,
              TunnelSystem.isSocket(PPTPProgramRequest.control), TunnelSystem.isSocket(PPTPProgramRequest.gre) else {
            status.say(["event": "error", "reason": "request"])
            return 2
        }
        signal(SIGPIPE, SIG_IGN)
        let link = PPTPTransport(control: PPTPProgramRequest.control, gre: PPTPProgramRequest.gre, localCallID: request.callID,
                                 user: request.username, secret: request.password, requireEncryption: request.requireEncryption)
        defer { link.close() }
        let deadline = TunnelSystem.now + 35
        while link.network == nil, link.failure == nil, TunnelSystem.now < deadline {
            var descriptors = [
                pollfd(fd: link.control, events: link.controlEvents, revents: 0),
                pollfd(fd: link.gre, events: link.greEvents, revents: 0),
                pollfd(fd: PPTPProgramRequest.lifeline, events: Int16(POLLIN), revents: 0),
            ]
            let ready = TunnelSystem.wait(&descriptors, milliseconds: 200)
            if descriptors[2].revents != 0 || (ready < 0 && !TunnelSystem.wouldBlock(TunnelSystem.lastError)) { return 1 }
            link.step(control: descriptors[0].revents, gre: descriptors[1].revents)
        }
        guard link.failure == nil, let network = link.network else {
            status.say(["event": "error", "reason": (link.failure ?? .timedOut).rawValue])
            return 1
        }
        let settings = TunnelSettings(packetSocket: link.gre, listeningSocket: PPTPProgramRequest.listener,
                                      statusSocket: nil, lifeline: PPTPProgramRequest.lifeline, verifier: request.verifier,
                                      mtu: network.mtu, ipv4: network.address, ipv6: nil,
                                      dnsServers: network.dns.isEmpty ? TunnelSettings.fallbackDNS : network.dns,
                                      dnsPushed: !network.dns.isEmpty)
        let server = TunnelServer(settings: settings, pptp: link)
        TunnelSignals.wake = server.wakeDescriptor
        signal(SIGINT, tunnelSignalHandler)
        signal(SIGTERM, tunnelSignalHandler)
        signal(SIGHUP, tunnelSignalHandler)
        server.start()
        status.say(["event": "up"])
        let ending = server.run()
        status.say(["event": "down", "reason": ending.description])
        return 0
    }
    private static func readRequest() throws -> Data {
        var data = Data()
        let limit = PPTPProgramRequest.maximumRequestLength + 1
        while data.count < limit,
              let chunk = try FileHandle.standardInput.read(upToCount: limit - data.count),
              !chunk.isEmpty {
            data.append(chunk)
        }
        return data
    }

}
