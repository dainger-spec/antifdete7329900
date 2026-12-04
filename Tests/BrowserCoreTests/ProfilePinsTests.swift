import XCTest
@testable import BrowserCore

final class ProfilePinsTests: XCTestCase {
    func testLaunchOrderSurvivesWholeSecondDatesAndOldIndexesStillDecode() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for offset in [0.125, 0.875] {
            let value = ProfileSummary(id: UUID(), name: "Test", createdAt: base,
                                       lastLaunchedAt: base.addingTimeInterval(offset), revision: 1)
            let data = try encoder.encode(value)
            XCTAssertEqual(try decoder.decode(ProfileSummary.self, from: data), value)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            for extra: Any? in [nil, "invalid", base.timeIntervalSinceReferenceDate - 10] {
                object["exactLaunchTime"] = extra
                let legacy = try decoder.decode(ProfileSummary.self, from: JSONSerialization.data(withJSONObject: object))
                XCTAssertEqual(legacy.lastLaunchedAt, base)
            }
        }
    }

    func testPinningUsesStableOrderAndBulkRemoval() {
        let a = UUID(), b = UUID(), c = UUID()
        var settings = DeviceSettings()
        settings.setPinned(true, profiles: [b, a, b])
        settings.setPinned(true, profiles: [a, c])
        XCTAssertEqual(settings.pinnedProfiles, [b, a, c])
        settings.setPinned(false, profiles: [b, UUID(), c])
        settings.setPinned(true, profiles: [b])
        XCTAssertEqual(settings.pinnedProfiles, [a, b])
    }

    func testOldAndMalformedPreferencesKeepStartupChoices() throws {
        let id = UUID()
        let old = try JSONEncoder().encode(DeviceSettings(reopenAtUnlock: [id]))
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("pinnedProfiles"))
        XCTAssertTrue(try JSONDecoder().decode(DeviceSettings.self, from: old).pinnedProfiles.isEmpty)
        for value: Any in [[id.uuidString, "invalid", id.uuidString.lowercased()] as Any, 5] {
            let data = try JSONSerialization.data(withJSONObject: ["reopenAtUnlock": [id.uuidString], "pinnedProfiles": value])
            let settings = try JSONDecoder().decode(DeviceSettings.self, from: data)
            XCTAssertEqual(settings.reopenAtUnlock, [id])
            XCTAssertEqual(settings.pinnedProfiles, value is Int ? [] : [id])
        }
    }

    func testPinsAreEncryptedAndScopedToTheVault() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let a = try MasterVault.create(in: root.appendingPathComponent("a"), password: "pw", iterations: 1000)
        let b = try MasterVault.create(in: root.appendingPathComponent("b"), password: "pw", iterations: 1000)
        let ids = [UUID(), UUID()]
        var settings = DeviceSettings()
        settings.setPinned(true, profiles: ids)
        try settings.save(to: a)
        let bytes = try Data(contentsOf: root.appendingPathComponent("a/settings.bin"))
        XCTAssertNil(bytes.range(of: Data(ids[0].uuidString.utf8)))
        XCTAssertEqual(try DeviceSettings.load(from: a).pinnedProfiles, ids)
        XCTAssertTrue(try DeviceSettings.load(from: b).pinnedProfiles.isEmpty)
    }
}
