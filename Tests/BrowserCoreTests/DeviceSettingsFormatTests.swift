import Foundation
import XCTest
@testable import BrowserCore

final class DeviceSettingsFormatTests: XCTestCase {
    private func fixture(_ body: (UnlockedVault, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-settings-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try MasterVault.create(in: root, password: "fixture", iterations: 1_000)
        try body(vault, root.appendingPathComponent("settings.bin"))
    }

    private func encrypted(_ object: [String: Any], in vault: UnlockedVault) throws -> Data {
        let file = try DeviceSettings.file(for: vault)
        return try AEAD.seal(JSONSerialization.data(withJSONObject: object), key: file.key, aad: file.aad)
    }

    func testOnlyUseNewMarkerWhileNecessary() throws {
        func expect(_ settings: DeviceSettings, _ version: Int, line: UInt = #line) throws {
            let json = try JSONCoding.encoder.encode(settings)
            XCTAssertEqual(DocumentFormat.declared(in: json), version, line: line)
            XCTAssertEqual(try JSONCoding.decoder.decode(DeviceSettings.self, from: json), settings, line: line)
        }
        let id = UUID()
        for target: DeviceSettings.SyncTarget? in [nil, .account] {
            let plain = DeviceSettings(syncTarget: target, reopenAtUnlock: [id])
            let previous = target == nil ? 1 : 2
            try expect(plain, previous)
            var changed = plain
            changed.setPinned(true, profiles: [id])
            try expect(changed, 3)
            changed.setPinned(false, profiles: [id])
            try expect(changed, previous)
            changed.startupProjectID = id
            try expect(changed, 3)
            for field in [\DeviceSettings.filterData, \.projectData, \.templateData, \.tagRenameData] {
                var value = plain
                value[keyPath: field] = Data([0,1,2])
                try expect(value, 3)
            }
            var status = DeviceSettings.SyncStatus(date: Date(timeIntervalSince1970: 1234), error: "sample")
            changed = plain
            changed.lastSync = status
            try expect(changed, previous)
            status.settingsToReview = 1
            changed.lastSync = status
            try expect(changed, 3)
        }
    }

    func testEarlierPreviewGetsOneMarkerUpgradeOnlyAtUnlock() throws {
        try fixture { vault, path in
            let id = UUID()
            for version in [1, 2] {
                var old: [String: Any] = ["pinnedProfiles": [id.uuidString], "opaque": ["line": "a\n\nb"],
                                          "templateData": Data("opaque library".utf8).base64EncodedString()]
                if version == 2 {
                    old["format"] = 2
                    old["syncTarget"] = ["account": [String: String]()]
                }
                let original = try encrypted(old, in: vault)
                try SecureFile.write(original, to: path)
                let read = try DeviceSettings.load(from: vault)
                XCTAssertEqual(read.pinnedProfiles, [id])
                XCTAssertEqual(try Data(contentsOf: path), original, "Reading for verification changed the file")
                let protected = try DeviceSettings.loadAtUnlock(from: vault) { XCTFail("Upgrade failed") }
                XCTAssertEqual(protected, read)
                let sealed = try Data(contentsOf: path)
                XCTAssertNotEqual(sealed, original)
                let json = try DeviceSettings.file(for: vault).open(sealed)
                old["format"] = 3
                XCTAssertEqual(try JSONSerialization.jsonObject(with: json) as? NSDictionary, old as NSDictionary)
                _ = try DeviceSettings.loadAtUnlock(from: vault) { XCTFail("Second unlock failed") }
                XCTAssertEqual(try Data(contentsOf: path), sealed)
            }
        }
    }

    func testPlainAndMissingSettingsAreNotRewritten() throws {
        try fixture { vault, path in
            XCTAssertEqual(try DeviceSettings.loadAtUnlock(from: vault) { XCTFail() }, DeviceSettings())
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
            for settings in [DeviceSettings(), DeviceSettings(syncTarget: .account)] {
                try settings.save(to: vault)
                let bytes = try Data(contentsOf: path)
                XCTAssertEqual(try DeviceSettings.loadAtUnlock(from: vault) { XCTFail() }, settings)
                XCTAssertEqual(try Data(contentsOf: path), bytes)
            }
        }
    }

    func testNewerSettingsAreNeitherRewrittenNorMovedAside() throws {
        try fixture { vault, path in
            let future = try encrypted(["format": 4, "pinnedProfiles": [UUID().uuidString]], in: vault)
            try SecureFile.write(future, to: path)
            XCTAssertThrowsError(try DeviceSettings.loadAtUnlock(from: vault) { XCTFail() }) {
                XCTAssertEqual($0 as? CoreError, .newerFormat(what: "settings.bin", found: 4, supported: 3))
            }
            XCTAssertThrowsError(try DeviceSettings.moveUnreadableAside(in: vault))
            XCTAssertThrowsError(try DeviceSettings().save(to: vault))
            XCTAssertEqual(try Data(contentsOf: path), future)
        }
    }

    #if DEBUG
    func testConcurrentReplacementWinsDuringMarkerUpgrade() throws {
        try fixture { vault, path in
            let original = try encrypted(["pinnedProfiles": [UUID().uuidString]], in: vault)
            try SecureFile.write(original, to: path)
            let newer = DeviceSettings(reopenAtUnlock: [UUID()])
            let replacement = try DeviceSettings.file(for: vault).encode(newer)
            var warned = false
            let loaded = try SecureFile.$observeWrite.withValue({ url, step in
                if url == path, step == .prepared { try? replacement.write(to: url, options: .atomic) }
            }) {
                try DeviceSettings.loadAtUnlock(from: vault) { warned = true }
            }
            XCTAssertTrue(warned)
            XCTAssertEqual(loaded, newer)
            XCTAssertEqual(try Data(contentsOf: path), replacement)
        }
    }
    #endif
}
