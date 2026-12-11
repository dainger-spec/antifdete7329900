import Foundation
import TunnelCore

/// Whether a SOCKS5 proxy relays UDP, found the way the relay will use it: one UDP association
/// (RFC 1928 §7) and a STUN Binding through it to public STUN servers, which are named so that the
/// proxy resolves them. What comes back is the proxy's UDP egress — the address a profile's relay
/// candidates will carry. Nothing is ever sent around the proxy: a step that fails ends the check.
public enum ProxyUDPCheck {
    /// Fixed diagnostic codes. Safe to record without the endpoint or credentials.
    public enum Failure: String, Sendable {
        case proxyConnection, authentication, requestRefused, invalidReply, invalidRelayAddress
        case associationClosed, stunUnanswered, timedOut
    }

    public enum Outcome: Equatable, Sendable {
        /// The proxy relays UDP; `egress` is where its UDP leaves for the Internet.
        case supported(egress: SocketAddress)
        /// The proxy explicitly reported that it does not support UDP ASSOCIATE.
        case unsupported(reason: String)
        /// A transport error, a closed association, or no verifiable STUN reply.
        case inconclusive(reason: Failure)
    }

    /// At most `timeout` for the handshake and the probe together (the relay's own six seconds of
    /// probing fit in the default).
    public static func run(proxy: SOCKSProxy, timeout: TimeInterval = 9,
                           stunServers: [String] = TunnelAddressing.defaultSTUNServers,
                           preservingFor factory: SOCKS5RelayFactory? = nil) async -> Outcome {
        let queue = factory?.queue ?? DispatchQueue(label: "PrivacyBrowser.udp-check")
        return await withCheckedContinuation { continuation in
            queue.async {
                // Retain the association until its one setup callback. On success the
                // profile may claim it for its first admitted TURN allocation.
                var pending: SOCKS5UDPRelay?
                let relay = SOCKS5UDPRelay(proxy: proxy, family: .v4, stunServers: stunServers,
                                           queue: queue, timeout: timeout, log: { _ in }, onReady: { result in
                    guard let relay = pending else { return }
                    pending = nil
                    switch result {
                    case .success(let egress):
                        if let factory { factory.reserve(relay, egress: egress) }
                        else { relay.close() }
                        continuation.resume(returning: .supported(egress: egress))
                    case .failure(SOCKS5.Failure.requestRefused(7)):
                        continuation.resume(returning: .unsupported(reason: "UDP ASSOCIATE command not supported"))
                    case .failure(let error):
                        continuation.resume(returning: .inconclusive(reason: failure(for: error)))
                    }
                }, onReceive: { _, _ in }, onClosed: {})
                pending = relay
                relay.start()
            }
        }
    }

    private static func failure(for error: Error) -> Failure {
        switch error {
        case SOCKS5.Failure.authenticationRejected, SOCKS5.Failure.noAcceptableMethod, SOCKS5.Failure.credentialsTooLong:
            return .authentication
        case SOCKS5.Failure.requestRefused: return .requestRefused
        case SOCKS5.Failure.malformed: return .invalidReply
        case SOCKS5UDPRelay.RelayError.invalidRelayAddress: return .invalidRelayAddress
        case SOCKS5UDPRelay.RelayError.associationClosed: return .associationClosed
        case SOCKS5UDPRelay.RelayError.noEgress: return .stunUnanswered
        case SOCKS5UDPRelay.RelayError.timedOut: return .timedOut
        default: return .proxyConnection
        }
    }
}
