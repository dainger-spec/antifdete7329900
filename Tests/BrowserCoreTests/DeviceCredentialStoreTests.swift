import Foundation
import XCTest
@testable import BrowserCore

final class DeviceCredentialStoreTests: XCTestCase {
    private final class Store: DeviceCredentialStore, @unchecked Sendable {
        var items: [String: ServerToken] = [:]
        var locked = false
        var refuseRemoval = false

        func read(_ reference: String) throws -> ServerToken? {
            if locked { throw CoreError.io("locked") }
            return items[reference]
        }
        func store(_ token: ServerToken, reference: String) throws {
            if locked { throw CoreError.io("locked") }
            items[reference] = token
        }
        func remove(_ reference: String) throws {
            if locked || refuseRemoval { throw CoreError.io("locked") }
            items.removeValue(forKey: reference)
        }
    }

    func testMigrationKeepsTheDeviceAndNeverCopiesEitherTokenIntoFormatTwo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let legacy = AccountFile(directory: folder)
        var record = AccountRecord()
        record.deviceID = "machine-one"
        record.deviceToken = ServerToken("fixture-device-secret")
        record.session = .init(sessionToken: ServerToken("fixture-session-secret"), expiresAt: Date(timeIntervalSince1970: 2400000000), idleTimeoutSeconds: 600)
        try legacy.save(record)
        let old = try Data(contentsOf: legacy.url)
        let store = Store()
        let file = AccountFile(directory: folder, credentials: store)
        store.locked = true
        XCTAssertThrowsError(try file.save(record))
        XCTAssertEqual(try Data(contentsOf: legacy.url), old)
        store.locked = false
        try file.save(try XCTUnwrap(file.load()))
        let storedData = try Data(contentsOf: legacy.url)
        for secret in ["fixture-device-secret", "fixture-session-secret"] {
            XCTAssertNil(storedData.range(of: Data(secret.utf8)))
        }
        XCTAssertThrowsError(try legacy.save(AccountRecord()))
        XCTAssertEqual(try Data(contentsOf: legacy.url), storedData)
        var restored = try XCTUnwrap(file.load())
        XCTAssertTrue(restored.isSignedIn)
        XCTAssertEqual(restored.session?.expiresAt, record.session?.expiresAt)
        XCTAssertNil(restored.deviceToken)
        store.locked = true
        XCTAssertThrowsError(try file.restoreDeviceToken(in: &restored))
        try file.save(restored)
        store.locked = false
        try file.restoreDeviceToken(in: &restored)
        XCTAssertEqual(restored.deviceToken, record.deviceToken)
        try file.save(restored)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(try file.load()?.deviceTokenReference, restored.deviceTokenReference)
    }

    func testRotationAndSignOutRetireOnlyCommittedReferencesAndRetryCleanup() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = Store()
        let file = AccountFile(directory: folder, credentials: store)
        var record = AccountRecord()
        record.deviceID = "machine"
        record.deviceToken = ServerToken("fixture-first")
        try file.save(record)
        let original = try XCTUnwrap(file.load()?.deviceTokenReference)
        store.locked = true
        record.deviceToken = ServerToken("fixture-next")
        XCTAssertThrowsError(try file.save(record))
        XCTAssertEqual(try file.load()?.deviceTokenReference, original)
        store.locked = false
        store.refuseRemoval = true
        XCTAssertThrowsError(try file.save(record))
        var rotated = try XCTUnwrap(file.load())
        XCTAssertTrue(rotated.hasRetiredDeviceCredentials)
        try file.restoreDeviceToken(in: &rotated)
        XCTAssertEqual(rotated.deviceToken, record.deviceToken)
        store.refuseRemoval = false
        try file.save(rotated)
        XCTAssertNil(store.items[original])
        XCTAssertEqual(store.items.count, 1)
        rotated.signOut(because: nil)
        try file.save(rotated)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(try file.load()?.isSignedIn, false)
    }
}
