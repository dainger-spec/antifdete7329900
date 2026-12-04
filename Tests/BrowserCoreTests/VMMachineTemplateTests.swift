import XCTest
@testable import BrowserCore

final class VMMachineTemplateTests: XCTestCase {
    func testOnlyResourceAndWindowPreferencesTravel() throws {
        var original = VMProfile(name: "Private name", proxy: .init(kind: .socks5, host: "private.invalid", port: 8080),
                                 displayID: VMDisplay.presets.last!.id, startURL: "https://private.invalid",
                                 notes: "Private note", cores: VMRequirements.coreChoices.first, soundEnabled: false,
                                 computerName: "Private Mac", startsFullScreen: true, instantWake: true,
                                 sleepsScreenWhenHidden: true)
        original.sharesClipboard = true
        original.transfersFiles = true
        let template = try VMMachineTemplate(name: "  Large  ", from: original)
        XCTAssertEqual(template.name, "Large")
        let encoded = String(decoding: try JSONEncoder().encode(template), as: UTF8.self).lowercased()
        for value in ["private", original.id.uuidString.lowercased(), original.macAddress.lowercased()] {
            XCTAssertFalse(encoded.contains(value))
        }
        let fresh = template.machine(named: "New")
        try fresh.validate()
        XCTAssertEqual(fresh.cores, original.cores)
        XCTAssertEqual(fresh.memoryGB, original.memoryGB)
        XCTAssertEqual(fresh.displayID, original.displayID)
        XCTAssertFalse(fresh.soundEnabled)
        XCTAssertTrue(fresh.instantWake && fresh.startsFullScreen && fresh.sleepsScreenWhenHidden)
        XCTAssertNil(fresh.proxy)
        XCTAssertNil(fresh.startURL)
        XCTAssertNil(fresh.computerName)
        XCTAssertTrue(fresh.notes.isEmpty && !fresh.sharesClipboard && !fresh.transfersFiles)
        XCTAssertNotEqual(fresh.id, original.id)
        XCTAssertNotEqual(fresh.macAddress, original.macAddress)
        XCTAssertNotEqual(template.machine(named: "Next").id, fresh.id)
    }

    func testEncryptedReopenDuplicateStaleEditAndDamage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try MasterVault.create(in: root, password: "test", iterations: 1000)
        let source = VMProfile(name: "Example")
        try VMProfiles(profiles: [source]).save(to: vault)
        let before = try VMProfiles.load(from: vault)
        var list = try VMMachineTemplates.load(from: vault)
        var stale = list
        let item = try VMMachineTemplate(name: "Private template name", from: source)
        try list.add(item, in: vault)
        XCTAssertEqual(try VMMachineTemplates.load(from: vault), list)
        XCTAssertThrowsError(try stale.add(item, in: vault))
        XCTAssertThrowsError(try list.add(VMMachineTemplate(name: item.name.uppercased(), from: source), in: vault))
        let file = root.appendingPathComponent("vm-templates.bin")
        XCTAssertNil(try Data(contentsOf: file).range(of: Data(item.name.utf8)))
        try list.remove(item, in: vault)
        XCTAssertTrue(try VMMachineTemplates.load(from: vault).items.isEmpty)
        let damaged = Data("truncated".utf8)
        try damaged.write(to: file, options: .atomic)
        XCTAssertThrowsError(try list.add(item, in: vault))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        XCTAssertEqual(try VMProfiles.load(from: vault), before)
        XCTAssertEqual(before.profiles.map(\.id), [source.id])
    }
}
