import Foundation

/// The profile may still have unencrypted working files. Give the same recovery
/// instructions for both archives, including when the failure reaches unlock.
enum ProfileSealFailure: LocalizedError {
    case outOfSpace

    var errorDescription: String? { L("profile.seal.outOfSpace") }
}
