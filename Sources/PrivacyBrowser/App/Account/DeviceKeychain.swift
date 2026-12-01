import BrowserCore
import Foundation
import LocalAuthentication
import Security

struct DeviceKeychain: DeviceCredentialStore {
    private func item(_ reference: String) throws -> [String: Any] {
        guard let task = SecTaskCreateFromSelf(nil),
              let appID = SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) as? String else {
            throw failure(errSecMissingEntitlement)
        }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecUseDataProtectionKeychain as String: true,
                kSecAttrAccessGroup as String: appID,
                kSecAttrService as String: "io.lumenbrowser.Lumen.device-credential",
                kSecAttrAccount as String: reference,
                kSecAttrSynchronizable as String: false]
    }

    private func failure(_ status: OSStatus) -> CoreError {
        .io("device Keychain status \(status)")
    }

    func read(_ reference: String) throws -> ServerToken? {
        var query = try item(reference)
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw failure(status) }
        guard let bytes = result as? Data, let value = String(data: bytes, encoding: .utf8), !value.isEmpty else {
            throw failure(errSecDecode)
        }
        return ServerToken(value)
    }

    func store(_ token: ServerToken, reference: String) throws {
        var query = try item(reference)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecValueData as String] = Data(token.unredacted().utf8)
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem, try read(reference) == token { return }
        guard status == errSecSuccess else { throw failure(status) }
    }

    func remove(_ reference: String) throws {
        let status = SecItemDelete(try item(reference) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }
}
