#if os(macOS)
import Foundation

/// The privileged helper relays Enhanced GRE datagrams between one configured
/// IPv4 peer and an anonymous socket. No PPP credentials reach the helper.
@objc package protocol PPTPGREService {
    func open(_ remoteIPv4: Data, callID: UInt16, reply: @escaping (FileHandle?, Int32) -> Void)
}

package enum PPTPGRENames {
    package static func label(bundleID: String) -> String { bundleID + ".PPTPGRE" }
    package static func plist(bundleID: String) -> String { label(bundleID: bundleID) + ".plist" }
}
#endif
