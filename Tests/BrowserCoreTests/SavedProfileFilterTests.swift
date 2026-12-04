import XCTest
@testable import BrowserCore

final class SavedProfileFilterTests: XCTestCase {
    func testTagRulesNamesAndEditingInPlace() throws {
        var first = SavedProfileFilter(), second = SavedProfileFilter()
        first.name = "  Design   team "
        first.tags = [" Work ", "work", "North"]
        first.route = .direct
        first.pinned = true
        first.query = "  Notes  "
        second.name = "design TEAM"
        var settings = DeviceSettings()
        try settings.saveFilter(first)
        XCTAssertThrowsError(try settings.saveFilter(second))
        second.name = "Another"
        try settings.saveFilter(second)
        first.name = "Renamed"
        try settings.saveFilter(first)
        let items = try settings.savedFilters()
        XCTAssertEqual(items.map(\.name), ["Renamed", "Another"])
        XCTAssertEqual(items[0].tags, ["Work", "North"])
        XCTAssertEqual(items[0].query, "Notes")
        XCTAssertTrue(items[0].accepts(tags: ["north", "WORK"]))
        XCTAssertFalse(items[0].accepts(tags: ["north"]))
        first.requireAllTags = false
        XCTAssertTrue(first.normalized.accepts(tags: ["north"]))
        XCTAssertFalse(first.normalized.accepts(tags: ["northwest"]))
        XCTAssertTrue(second.accepts(tags: []))
        try settings.removeFilter(first.id)
        XCTAssertEqual(try settings.savedFilters(), [second])
        try settings.removeFilter(second.id)
        XCTAssertNil(settings.filterData)
    }

    func testFutureOrDamagedCollectionsSurviveUnrelatedSettingsChanges() throws {
        for bytes in [Data("broken".utf8), Data(#"{"format":99,"items":[]}"#.utf8)] {
            var settings = DeviceSettings()
            settings.filterData = bytes
            settings.setPinned(true, profiles: [UUID()])
            var copy = try JSONDecoder().decode(DeviceSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertThrowsError(try copy.savedFilters())
            XCTAssertThrowsError(try copy.removeFilter(UUID()))
            XCTAssertEqual(copy.filterData, bytes)
            XCTAssertEqual(copy.pinnedProfiles, settings.pinnedProfiles)
        }
    }

    func testOldSettingsAndEncryptedReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try MasterVault.create(in: root, password: "pw", iterations: 1000)
        var settings = try JSONDecoder().decode(DeviceSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(try settings.savedFilters().isEmpty)
        var rule = SavedProfileFilter()
        rule.name = "Personal collection"
        rule.route = .relay
        rule.state = .stopped
        rule.temporary = true
        try settings.saveFilter(rule)
        try settings.save(to: vault)
        XCTAssertEqual(try DeviceSettings.load(from: vault).savedFilters(), [rule])
        let bytes = try Data(contentsOf: root.appendingPathComponent("settings.bin"))
        XCTAssertNil(bytes.range(of: Data(rule.name.utf8)))
    }
}
