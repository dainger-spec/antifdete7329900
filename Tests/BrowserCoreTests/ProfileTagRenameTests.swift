import XCTest
@testable import BrowserCore

final class ProfileTagRenameTests: XCTestCase {
    private var root: URL!
    private var repo: ProfileRepository!
    private var a: UUID!
    private var b: UUID!
    private var settings = DeviceSettings()
    private var vault: UnlockedVault { repo.vault }
    private let time = Date(timeIntervalSince1970: 1_800_000_000)
    private let old = "Север"
    private let new = "Мой магазин"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "pw", iterations: 1_000))
        a = try repo.create(name: "A", configuration: .init(tags: ["A", old, "B"])).id
        b = try repo.create(name: "B", configuration: .init(tags: [old.uppercased()] + (1...19).map(String.init))).id
        var filter = SavedProfileFilter()
        filter.name = old
        filter.query = old
        filter.requireAllTags = false
        filter.tags = ["B", old.lowercased()]
        try settings.saveFilter(filter)
        var template = ProfileTemplate(name: old)
        template.tags = [old, "B"]
        try settings.saveTemplate(template)
        var colors = TagColors()
        colors.set(3, for: old, at: time)
        try colors.save(to: vault)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func inventory() throws -> [UUID: [String]] {
        try Dictionary(uniqueKeysWithValues: repo.list().map { ($0.id, try repo.loadConfiguration($0.id).tags) })
    }

    private func plan(_ target: String? = nil) throws -> ProfileTagRename {
        try ProfileTagRename(source: old, target: target ?? new, profiles: repo.list(), tags: inventory(),
                             settings: settings, colors: TagColors.load(from: vault), now: time)
    }

    func testResumeAfterEachFilePreservesOrderFullProfileLaterEditsAndReferences() throws {
        let original = try TagColors.load(from: vault)
        let request = try plan("  Мой   магазин ")
        try settings.beginTagRename(request)
        try settings.save(to: vault)
        try request.apply(a, in: repo)
        let revision = try repo.summary(for: a).revision
        var edit = try repo.loadConfiguration(b)
        edit.notes = "Later\n\nedit"
        try repo.saveConfiguration(edit, for: b)
        repo = try ProfileRepository.openedAtUnlock(vault: vault)
        var resumed = try DeviceSettings.load(from: vault)
        let copy = try XCTUnwrap(resumed.pendingTagRename())
        _ = try TagColors.edit(5, for: "unrelated", in: vault)
        for id in copy.ids { try copy.apply(id, in: repo) }
        XCTAssertEqual(try repo.summary(for: a).revision, revision)
        XCTAssertEqual(try repo.loadConfiguration(a).tags, ["A",new,"B"])
        XCTAssertEqual(try repo.loadConfiguration(b).tags, [new] + (1...19).map(String.init))
        XCTAssertEqual(try repo.loadConfiguration(b).notes, edit.notes)
        // As if stopped after the colour write but before the last settings write.
        try copy.finish(tags: inventory(), settings: &resumed, vault: vault)
        resumed = try DeviceSettings.load(from: vault)
        try copy.finish(tags: inventory(), settings: &resumed, vault: vault)
        try resumed.save(to: vault)
        let saved = try DeviceSettings.load(from: vault)
        XCTAssertFalse(saved.hasPendingTagRename)
        let rule = try XCTUnwrap(saved.savedFilters().first)
        XCTAssertEqual(rule.id, try settings.savedFilters().first?.id)
        XCTAssertEqual(rule.name, old)
        XCTAssertEqual(rule.query, old)
        XCTAssertEqual(rule.tags, ["B",new])
        XCTAssertFalse(rule.requireAllTags)
        XCTAssertEqual(try saved.profileTemplates().first?.tags, [new,"B"])
        let merged = TagColors.merge(original, try TagColors.load(from: vault))
        XCTAssertNil(merged.color(of: old))
        XCTAssertEqual(merged.color(of: new), 3)
        XCTAssertEqual(merged.color(of: "unrelated"), 5)
    }

    func testCaseOnlyAndInvalidNames() throws {
        for bad in [" ", "a,b", "a\nb", String(repeating: "x", count: 33)] {
            XCTAssertThrowsError(try plan(bad))
        }
        let original = try TagColors.load(from: vault)
        let request = try plan(old.lowercased())
        try settings.beginTagRename(request)
        for id in request.ids { try request.apply(id, in: repo) }
        try request.finish(tags: inventory(), settings: &settings, vault: vault)
        XCTAssertEqual(try repo.loadConfiguration(a).tags[1], old.lowercased())
        XCTAssertEqual(try TagColors.load(from: vault), original)
    }

    func testNoImplicitMergeEvenWithDormantReferences() throws {
        XCTAssertThrowsError(try plan("a"))
        _ = try TagColors.edit(2, for: "Dormant", in: vault)
        XCTAssertThrowsError(try plan("dormant"))
        var rule = SavedProfileFilter()
        rule.name = "Only in filter"
        rule.tags = ["Filter"]
        try settings.saveFilter(rule)
        XCTAssertThrowsError(try plan("filter"))
        var template = ProfileTemplate(name: "Only in template")
        template.tags = ["Template"]
        try settings.saveTemplate(template)
        XCTAssertThrowsError(try plan("template"))
        settings.templateData = Data("{}".utf8)
        XCTAssertThrowsError(try plan())
        XCTAssertFalse(settings.hasPendingTagRename)
        XCTAssertEqual(try repo.loadConfiguration(a).tags[1], old)
    }

    func testConcurrentMembershipAndColourChangesKeepIntentAndNewerData() throws {
        let request = try plan()
        try settings.beginTagRename(request)
        for id in request.ids { try request.apply(id, in: repo) }
        let other = try repo.create(name: "Other", configuration: .init(tags: [new])).id
        XCTAssertThrowsError(try request.finish(tags: inventory(), settings: &settings, vault: vault))
        repo.changeTags(of: [other], adding: [], removing: [new])
        _ = try TagColors.edit(6, for: old, in: vault)
        XCTAssertThrowsError(try request.finish(tags: inventory(), settings: &settings, vault: vault))
        XCTAssertEqual(try TagColors.load(from: vault).color(of: old), 6)
        XCTAssertTrue(settings.hasPendingTagRename)
        XCTAssertThrowsError(try settings.forgetTagRename(UUID()))
        try settings.forgetTagRename(request.id)
        XCTAssertFalse(settings.hasPendingTagRename)
        XCTAssertEqual(try repo.loadConfiguration(a).tags[1], new)
    }

    func testGroupsMatchActualFilterAndKeepEmptySelection() {
        let rows = [["North","north","Журнал","Shop 11"], ["NORTH","Shop 2","журнал"], ["Shop 2"], []]
        let groups = ProfileTags.groups(in: rows, selected: "nOrTh")
        XCTAssertEqual(groups.count, 4)
        XCTAssertTrue(groups.contains { $0.name == "nOrTh" && $0.count == 2 })
        for group in groups {
            XCTAssertEqual(group.count, rows.filter { ProfileTags.contains($0, group.name) }.count)
        }
        XCTAssertEqual(groups.filter { $0.name.hasPrefix("Shop") }.map(\.name), ["Shop 2","Shop 11"])
        XCTAssertEqual(ProfileTags.groups(in: rows, selected: "Empty").last?.count, 0)
    }

    func testUnknownIntentSurvivesUnrelatedSettingsWrites() throws {
        let bytes = Data("future".utf8)
        settings.tagRenameData = bytes
        try settings.save(to: vault)
        let saved = try DeviceSettings.load(from: vault)
        XCTAssertTrue(saved.hasPendingTagRename)
        XCTAssertThrowsError(try saved.pendingTagRename())
        XCTAssertThrowsError(try plan())
        XCTAssertEqual(saved.tagRenameData, bytes)
    }

    #if DEBUG
    func testBatchAndUndoRespectConcurrentChangesDuringWrite() throws {
        let id = try XCTUnwrap(a)
        let repository = try XCTUnwrap(repo)
        var batch = ProfileTagBatch(ids: [id], adding: ["Batch"], removing: [])
        for undo in [false,true] {
            if undo { batch.beginUndo() }
            let later = undo ? "After" : "Before"
            let applied = SecureFile.$observeWrite.withValue({ url, step in
                guard url == repository.configURL(for: id), step == .prepared else { return }
                SecureFile.$observeWrite.withValue(nil) {
                    repository.changeTags(of: [id], adding: [later], removing: [])
                }
            }) { batch.apply(id, in: repository) }
            XCTAssertFalse(applied)
            XCTAssertEqual(batch.issues[id], .edited)
            XCTAssertTrue(try repo.loadConfiguration(id).tags.contains(later))
            if !undo { XCTAssertTrue(batch.apply(id, in: repo)) }
        }
        XCTAssertEqual(try repo.loadConfiguration(id).tags, ["A",old,"B","Before","Batch","After"])
    }

    func testAnotherWriterDuringEncodingWins() throws {
        let request = try plan()
        let id = try XCTUnwrap(a)
        let repository = try XCTUnwrap(repo)
        XCTAssertThrowsError(try SecureFile.$observeWrite.withValue({ url, step in
            guard url == repository.configURL(for: id), step == .prepared else { return }
            SecureFile.$observeWrite.withValue(nil) {
                repository.changeTags(of: [id], adding: ["Later"], removing: [])
            }
        }) { try request.apply(id, in: repository) })
        XCTAssertEqual(try repo.loadConfiguration(a).tags, ["A",old,"B","Later"])
    }
    #endif
}
