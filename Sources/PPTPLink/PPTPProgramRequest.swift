import Foundation

/// Passed to the unprivileged tunnel program over an anonymous pipe. The four
/// open descriptors are mapped by the launcher. The credentials have no path,
/// process argument, or environment entry.
package struct PPTPProgramRequest: Codable, Sendable {
    package static let control: Int32 = 3
    package static let gre: Int32 = 4
    package static let listener: Int32 = 5
    package static let lifeline: Int32 = 6
    package static let maximumRequestLength = 8192

    package let callID: UInt16
    package let username: String
    package let password: String
    package let requireEncryption: Bool
    package let verifier: [UInt8]

    package init(callID: UInt16, username: String, password: String, requireEncryption: Bool, verifier: [UInt8]) {
        self.callID = callID
        self.username = username
        self.password = password
        self.requireEncryption = requireEncryption
        self.verifier = verifier
    }
}
