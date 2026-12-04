import XCTest
@testable import BrowserCore

final class ProfileTemplateTests: XCTestCase {
    func testExplicitDefaultsSurviveEncryptionAndOldSettingsStillOpen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try MasterVault.create(in: root, password: "pw", iterations: 1000)
        var settings = try JSONDecoder().decode(DeviceSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(try settings.profileTemplates().isEmpty)
        var item = ProfileTemplate(name: "My personal template")
        item.colour = .init(nil)
        item.window = .init(nil)
        item.history = .init(enabled: false, days: 0)
        item.menusInAppLanguage = false
        item.tags = ["Local label"]
        try settings.saveTemplate(item)
        try settings.save(to: vault)
        XCTAssertEqual(try DeviceSettings.load(from: vault).profileTemplates(), [item])
        let bytes = try Data(contentsOf: root.appendingPathComponent("settings.bin"))
        for text in [item.name, "Local label"] { XCTAssertNil(bytes.range(of: Data(text.utf8))) }
    }

    func testOnlyChosenKeysAndIndependentRenameAndRemoval() throws {
        var settings = DeviceSettings()
        var first = ProfileTemplate(name: "  Studio  ")
        first.search = .google
        try settings.saveTemplate(first)
        var second = ProfileTemplate(name: "studio")
        second.search = .bing
        XCTAssertThrowsError(try settings.saveTemplate(second))
        second.name = "Other"
        try settings.saveTemplate(second)
        let saved = try settings.profileTemplates()[0]
        XCTAssertEqual(saved.name, "Studio")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id","name","search"])
        first.name = "Renamed"
        try settings.saveTemplate(first)
        XCTAssertEqual(try settings.profileTemplates(), [first,second])
        try settings.removeTemplate(first.id)
        XCTAssertEqual(try settings.profileTemplates(), [second])
        try settings.removeTemplate(second.id)
        XCTAssertNil(settings.templateData)
    }

    func testMalformedOrNewerLibrarySurvivesOtherSettingsChanges() throws {
        for data in [Data([0]), Data(#"{"format":2,"items":[]}"#.utf8)] {
            var settings = DeviceSettings()
            settings.templateData = data
            var item = ProfileTemplate(name: "Example")
            item.search = .google
            XCTAssertThrowsError(try settings.saveTemplate(item))
            XCTAssertThrowsError(try settings.removeTemplate(item.id))
            settings.setPinned(true, profiles: [UUID()])
            let reopened = try JSONDecoder().decode(DeviceSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(reopened.templateData, data)
        }
    }

    func testInvalidFieldsNeverReplaceSavedVersion() throws {
        var settings = DeviceSettings()
        var item = ProfileTemplate(name: "Test")
        XCTAssertThrowsError(try settings.saveTemplate(item))
        item.window = .init(.custom(width: 1024, height: 768))
        try settings.saveTemplate(item)
        let good = item
        item.window = .init(.custom(width: 0, height: 1))
        XCTAssertThrowsError(try settings.saveTemplate(item))
        item = good
        item.tags = ["Test","test"]
        XCTAssertThrowsError(try settings.saveTemplate(item))
        item = good
        item.colour = .init(-1)
        XCTAssertThrowsError(try settings.saveTemplate(item))
        XCTAssertEqual(try settings.profileTemplates(), [good])
    }
}
