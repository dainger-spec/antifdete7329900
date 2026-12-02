import Foundation
import ObjCExceptions
import WebKit

/// A clean restart of the same local profile. Use the native properties so a session
/// cookie retains its partition, host scope, flags, path and original creation time.
@MainActor
enum LocalSessionCookies {
    static func encode(_ cookies: [HTTPCookie]) throws -> Data {
        let records = try cookies.map { cookie -> [String: Any] in
            guard let properties = cookie.properties else { throw CocoaError(.coderInvalidValue) }
            return Dictionary(uniqueKeysWithValues: properties.map { key, value in
                if let url = value as? URL { return (key.rawValue, url.absoluteString as Any) }
                return (key.rawValue, value)
            })
        }
        return try PropertyListSerialization.data(fromPropertyList: records, format: .binary, options: 0)
    }

    static func resume(_ data: Data, in store: WKHTTPCookieStore) async throws {
        guard let records = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any]
        else { throw CocoaError(.coderReadCorrupt) }
        let cookies = records.compactMap(decode)
        func identity(_ cookie: HTTPCookie) -> [String] {
            [cookie.name, cookie.domain, cookie.path,
             cookie.properties?[HTTPCookiePropertyKey("StoragePartition")] as? String ?? ""]
        }
        let existing = Set(await store.allCookies().map(identity))
        let now = Date()
        let missing = cookies.filter { !existing.contains(identity($0)) && ($0.expiresDate ?? .distantFuture) > now }
        if !missing.isEmpty {
            for cookie in missing { await store.setCookie(cookie) }
            // WebKit's completion also fires for a refused cookie.
            let restored = Dictionary(await store.allCookies().map { (identity($0), $0) }, uniquingKeysWith: { first, _ in first })
            for cookie in missing {
                guard let actual = restored[identity(cookie)], actual.value == cookie.value,
                      actual.isSessionOnly, actual.isSecure == cookie.isSecure, actual.isHTTPOnly == cookie.isHTTPOnly,
                      actual.sameSitePolicy == cookie.sameSitePolicy, actual.portList == cookie.portList
                else { throw CocoaError(.coderInvalidValue) }
            }
        }
        // Good records have already been restored. The caller keeps the encrypted original
        // aside and reports the partial restore, without replaying it on another launch.
        guard cookies.count == records.count else { throw CocoaError(.coderReadCorrupt) }
    }

    private static func decode(_ value: Any) -> HTTPCookie? {
        let partition = HTTPCookiePropertyKey("StoragePartition")
        guard let record = value as? [String: Any],
              let name = record[HTTPCookiePropertyKey.name.rawValue] as? String,
              let savedValue = record[HTTPCookiePropertyKey.value.rawValue] as? String,
              record[partition.rawValue] == nil || record[partition.rawValue] is String else { return nil }
        let properties = Dictionary(uniqueKeysWithValues: record.map { (HTTPCookiePropertyKey($0.key), $0.value) })
        var parsed: HTTPCookie?
        let exception = PBCatchException {
            guard let cookie = HTTPCookie(properties: properties), cookie.isSessionOnly,
                  cookie.name == name, cookie.value == savedValue,
                  cookie.properties?[partition] as? String == properties[partition] as? String else { return }
            // Foundation can also derive the host and path from the original URL.
            if let domain = properties[.domain] {
                guard let domain = domain as? String, cookie.domain.caseInsensitiveCompare(domain) == .orderedSame else { return }
            }
            if let path = properties[.path], cookie.path != path as? String { return }
            parsed = cookie
        }
        return exception == nil ? parsed : nil
    }
}
