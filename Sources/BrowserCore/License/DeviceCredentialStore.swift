import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A device token must be available before the Lumen vault opens. Its reference is stored
/// beside the signed entitlement. It changes when the server issues a different token.
public protocol DeviceCredentialStore: Sendable {
    func read(_ reference: String) throws -> ServerToken?
    func store(_ token: ServerToken, reference: String) throws
    func remove(_ reference: String) throws
}

extension ServerToken {
    func deviceReference(for deviceID: String, scope: String) -> String {
        let data = Data((deviceID + "\u{0}" + unredacted()).utf8)
        return scope + "." + Data(SHA256.hash(data: data)).base64EncodedString()
    }
}

extension AccountFile {
    /// Stable across retries of a first write. Once committed, the scope travels with the file.
    func credentialScope(previousReference: String?) -> String {
        if let previousReference, let delimiter = previousReference.firstIndex(of: ".") {
            return String(previousReference[..<delimiter])
        }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return Data(SHA256.hash(data: Data(path.utf8))).base64EncodedString()
    }
}
