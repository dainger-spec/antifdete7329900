import XCTest
@testable import BrowserCore

/// Tags changed for several profiles at once (the Profiles list's selection): added after each
/// profile's own, removed whatever their case, held to a profile's limit — and saved as an edit,
/// never over settings that do not read.
final class ProfileTaggingTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-tagging-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: The change itself

    func testTagsAreAddedAfterAProfilesOwnAndRemovedWhateverTheirCase() {
        let added = ProfileTags.changing(["ads", "US"], adding: ["warm-up", "ADS", " Q4  campaign "], removing: [])
        XCTAssertEqual(added.tags, ["ads", "US", "warm-up", "Q4 campaign"], "a tag the profile has, in any case, is not added twice")
        XCTAssertEqual(added.notAdded, [])

        let removed = ProfileTags.changing(["ads", "US", "warm-up"], adding: [], removing: ["us", "none such"])
        XCTAssertEqual(removed.tags, ["ads", "warm-up"])

        let both = ProfileTags.changing(["old", "keep"], adding: ["new"], removing: ["OLD"])
        XCTAssertEqual(both.tags, ["keep", "new"])

        // In both lists: what the profile had goes, and the tag is added as it is written now.
        let renamedCase = ProfileTags.changing(["us", "x"], adding: ["US"], removing: ["us"])
        XCTAssertEqual(renamedCase.tags, ["x", "US"])

        let nothing = ProfileTags.changing(["a", "b"], adding: ["A"], removing: ["c"])
        XCTAssertEqual(nothing.tags, ["a", "b"], "nothing to do leaves the tags as they were, in their order")
    }

    func testAProfileHoldsNoMoreThanItsLimitAndWhatDidNotFitIsSaid() {
        let full = (0..<ProfileTags.maximumCount).map { "t\($0)" }
        let over = ProfileTags.changing(full, adding: ["extra", "t3"], removing: [])
        XCTAssertEqual(over.tags, full)
        XCTAssertEqual(over.notAdded, ["extra"], "the tag it already has is not counted as left out")

        // Removing one makes room for one.
        let swapped = ProfileTags.changing(full, adding: ["first", "second"], removing: ["T0"])
        XCTAssertEqual(swapped.tags, Array(full.dropFirst()) + ["first"])
        XCTAssertEqual(swapped.notAdded, ["second"])
        XCTAssertEqual(swapped.tags.count, ProfileTags.maximumCount)
    }

    // MARK: Several profiles

    func testTheTagsOfSeveralProfilesAreChangedAsAnEditOfEach() throws {
        let repository = try ProfileRepository(vault: MasterVault.create(in: root, password: "pw", iterations: 1_000))
        let proxy = ProxySettings(kind: .socks5, host: "gw.example", port: 9000, username: "u", password: "p")
        let a = try repository.create(name: "A", configuration: ProfileConfiguration(proxy: proxy, tags: ["ads", "US"], notes: "kept"))
        let b = try repository.create(name: "B", configuration: ProfileConfiguration(tags: ["client"]))
        let c = try repository.create(name: "C", configuration: ProfileConfiguration(tags: ["Client", "team"]))
        let time = Date(timeIntervalSince1970: 1_800_000_000)

        let outcome = repository.changeTags(of: [a.id, b.id, c.id], adding: ["client", "Q4"], removing: ["us"], at: time)
        XCTAssertEqual(outcome.changed, [a.id, b.id, c.id])
        XCTAssertEqual(outcome.failed, [:])
        XCTAssertEqual(outcome.full, [])
        XCTAssertEqual(try repository.loadConfiguration(a.id).tags, ["ads", "client", "Q4"])
        XCTAssertEqual(try repository.loadConfiguration(b.id).tags, ["client", "Q4"])
        XCTAssertEqual(try repository.loadConfiguration(c.id).tags, ["Client", "team", "Q4"], "its own spelling of a tag it has is kept")

        // An edit of the tags alone: the rest of the settings as they were, a new revision, and the
        // time sync compares settings by.
        let saved = try repository.loadConfiguration(a.id)
        XCTAssertEqual(saved.proxy, proxy)
        XCTAssertEqual(saved.notes, "kept")
        XCTAssertEqual(saved.settingsModifiedAt, time)
        XCTAssertEqual(try repository.summary(for: a.id).revision, 2)

        // The same change again: every profile already stands as asked, and none is written.
        let again = repository.changeTags(of: [a.id, b.id, c.id], adding: ["client", "Q4"], removing: ["us"],
                                          at: time.addingTimeInterval(60))
        XCTAssertEqual(again.changed, [])
        XCTAssertEqual(again.unchanged, [a.id, b.id, c.id])
        XCTAssertEqual(try repository.summary(for: a.id).revision, 2, "nothing to change is no new revision")
        XCTAssertEqual(try repository.loadConfiguration(a.id).settingsModifiedAt, time)
    }

    func testAProfileWhoseSettingsDoNotReadIsLeftAsItIsAndTheOthersAreStillChanged() throws {
        let repository = try ProfileRepository(vault: MasterVault.create(in: root, password: "pw", iterations: 1_000))
        let good = try repository.create(name: "Good", configuration: ProfileConfiguration())
        let broken = try repository.create(name: "Broken", configuration: ProfileConfiguration(tags: ["mine"]))
        let alsoGood = try repository.create(name: "Also good", configuration: ProfileConfiguration())
        // One bit of the AEAD tag flipped: the file no longer opens.
        let url = repository.configURL(for: broken.id)
        var bytes = try Data(contentsOf: url)
        bytes[bytes.count - 1] ^= 0x01
        try bytes.write(to: url)

        let outcome = repository.changeTags(of: [good.id, broken.id, alsoGood.id], adding: ["batch"], removing: [])
        XCTAssertEqual(outcome.changed, [good.id, alsoGood.id])
        XCTAssertEqual(Array(outcome.failed.keys), [broken.id])
        XCTAssertEqual(try Data(contentsOf: url), bytes, "settings that do not read are never written over (R1)")
        XCTAssertEqual(try repository.loadConfiguration(alsoGood.id).tags, ["batch"])
    }

    func testAFullProfileIsSaidAndGetsWhatThereIsRoomFor() throws {
        let repository = try ProfileRepository(vault: MasterVault.create(in: root, password: "pw", iterations: 1_000))
        let almost = (1..<ProfileTags.maximumCount).map { "t\($0)" }
        let profile = try repository.create(name: "Many", configuration: ProfileConfiguration(tags: almost))
        let outcome = repository.changeTags(of: [profile.id], adding: ["one", "two"], removing: [])
        XCTAssertEqual(outcome.changed, [profile.id])
        XCTAssertEqual(outcome.full, [profile.id])
        XCTAssertEqual(try repository.loadConfiguration(profile.id).tags, almost + ["one"])
    }
}

extension ProfileTaggingTests {
    func testBatchListsMaySpanMoreTagsThanOneProfileCanHold() throws {
        let tags = (1...25).map { "Tag \($0)" }
        let result = ProfileTags.changing(["TAG 24", "keep"], adding: [], removing: tags)
        XCTAssertEqual(result.tags, ["keep"])
        let added = ProfileTags.changing([], adding: tags, removing: [])
        XCTAssertEqual(added.tags, Array(tags.prefix(20)))
        XCTAssertEqual(added.notAdded, Array(tags.dropFirst(20)))
    }
}

extension ProfileTaggingTests {
    private func batchRepository() throws -> ProfileRepository {
        try ProfileRepository(vault: MasterVault.create(in: root, password: "pw", iterations: 1_000))
    }

    func testMoveDeduplicatesSelectionAndUndoPreservesOtherSettingsAndOriginalSpelling() throws {
        let repo = try batchRepository()
        let a = try repo.create(name: "A", configuration: ProfileConfiguration(tags: ["North", "South", "other"])).id
        let b = try repo.create(name: "B", configuration: ProfileConfiguration(tags: ["north", "keep"])).id
        var batch = ProfileTagBatch(ids: [a, b, a], adding: ["south"], removing: ["NORTH"], source: "north")
        XCTAssertEqual(batch.outstanding, [a, b])
        XCTAssertTrue(batch.apply(a, in: repo))
        XCTAssertEqual(batch.outstanding, [b])
        XCTAssertFalse(batch.apply(a, in: repo))
        XCTAssertTrue(batch.apply(b, in: repo))
        XCTAssertEqual(try repo.loadConfiguration(a).tags, ["South", "other"])
        XCTAssertEqual(try repo.loadConfiguration(b).tags, ["keep", "south"])
        var latest = try repo.loadConfiguration(b)
        latest.notes = "later"
        try repo.saveConfiguration(latest, for: b)
        batch.beginUndo()
        for id in batch.outstanding { XCTAssertTrue(batch.apply(id, in: repo)) }
        XCTAssertTrue(batch.outstanding.isEmpty)
        XCTAssertEqual(batch.restored, 2)
        XCTAssertEqual(try repo.loadConfiguration(a).tags, ["North", "South", "other"])
        XCTAssertEqual(try repo.loadConfiguration(b).tags, ["north", "keep"])
        XCTAssertEqual(try repo.loadConfiguration(b).notes, "later")
    }

    func testUndoSkipsNewTagEditsAndMoveChecksSourceAtWriteTime() throws {
        let repo = try batchRepository()
        let a = try repo.create(name: "A", configuration: ProfileConfiguration(tags: ["from"])).id
        let b = try repo.create(name: "B", configuration: ProfileConfiguration(tags: ["different"])).id
        var batch = ProfileTagBatch(ids: [a,b], adding: ["to"], removing: ["from"], source: "from")
        XCTAssertTrue(batch.apply(a, in: repo))
        XCTAssertFalse(batch.apply(b, in: repo))
        XCTAssertEqual(batch.issues[b], .edited)
        XCTAssertEqual(try repo.loadConfiguration(b).tags, ["different"])
        repo.changeTags(of: [a], adding: ["later"], removing: [])
        batch.beginUndo()
        XCTAssertEqual(batch.outstanding, [a])
        XCTAssertFalse(batch.apply(a, in: repo))
        XCTAssertEqual(batch.issues[a], .edited)
        XCTAssertEqual(try repo.loadConfiguration(a).tags, ["to", "later"])
        repo.changeTags(of: [a], adding: [], removing: ["later"])
        XCTAssertTrue(batch.apply(a, in: repo))
        XCTAssertEqual(try repo.loadConfiguration(a).tags, ["from"])
    }

    func testFullAndUnreadableRemainIntactAndRetryDoesNotTouchSuccess() throws {
        let repo = try batchRepository()
        let full = (0..<20).map { "t\($0)" }
        let a = try repo.create(name: "A", configuration: ProfileConfiguration(tags: full)).id
        let b = try repo.create(name: "B", configuration: ProfileConfiguration()).id
        let c = try repo.create(name: "C", configuration: ProfileConfiguration()).id
        let file = repo.configURL(for: b)
        let bytes = try Data(contentsOf: file)
        try Data([0]).write(to: file)
        var batch = ProfileTagBatch(ids: [a,b,c], adding: ["x","y"], removing: ["t0"])
        for id in batch.outstanding { batch.apply(id, in: repo) }
        XCTAssertEqual(batch.outstanding, [a,b])
        XCTAssertEqual(batch.issues[a], .full)
        XCTAssertNotNil(batch.issues[b])
        XCTAssertEqual(try repo.loadConfiguration(a).tags, full)
        XCTAssertEqual(try Data(contentsOf: file), Data([0]))
        try bytes.write(to: file)
        repo.changeTags(of: [a], adding: [], removing: ["t1"])
        repo.changeTags(of: [c], adding: ["later"], removing: ["x"])
        for id in batch.outstanding { XCTAssertTrue(batch.apply(id, in: repo)) }
        XCTAssertEqual(batch.changedCount, 3)
        XCTAssertEqual(batch.issues, [:])
        XCTAssertEqual(try repo.loadConfiguration(c).tags, ["y","later"])
        XCTAssertEqual(try repo.loadConfiguration(b).tags, ["x","y"])
        batch.beginUndo()
        for id in batch.outstanding { batch.apply(id, in: repo) }
        XCTAssertEqual(batch.outstanding, [c])
        XCTAssertEqual(try repo.loadConfiguration(a).tags, full.filter { $0 != "t1" })
    }
}

extension ProfileTaggingTests {
    func testSaveIncludesPendingTagAndNeverSilentlyTruncates() {
        XCTAssertEqual(ProfileTags.committing("one,  Two  words\nONE", to: ["Old"]), ["Old", "one", "Two words"])
        XCTAssertNil(ProfileTags.committing(String(repeating: "x", count: 33), to: []))
        let full = (1...20).map(String.init)
        XCTAssertNil(ProfileTags.committing("another", to: full))
        XCTAssertEqual(ProfileTags.committing("20", to: full), full)
    }
}
