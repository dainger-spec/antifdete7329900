import XCTest
@testable import BrowserCore

final class WorkspaceProjectTests: XCTestCase {
    typealias Target = WorkspaceProject.Target

    func testFixedMembershipAndDynamicFilterAnswerDifferentQuestions() throws {
        let first = UUID(), second = UUID(), third = UUID()
        var rule = SavedProfileFilter()
        rule.name = "Store"
        rule.tags = ["store"]
        var tags = [first: ["store"], second: ["Store"], third: []]
        func matches() -> [UUID] { [first, second, third].filter { rule.accepts(tags: tags[$0] ?? []) } }
        var project = WorkspaceProject(name: "Store")
        project.add(matches().map(Target.profile))
        project.add([.profile(first), .machine(first)])
        tags[first] = []
        tags[third] = ["store"]
        XCTAssertEqual(matches(), [second, third])
        XCTAssertEqual(project.entries.map(\.id), [.profile(first), .profile(second), .machine(first)])
        let plan = project.plan(available: [.profile(first): .open, .profile(third): .stopped, .machine(first): .stopped])
        XCTAssertEqual(plan.map(\.action), [.show, .unavailable, .start])
        XCTAssertEqual(plan[1].entry.id, .profile(second))
    }

    func testProjectsShareAProfileButKeepSeparateLinksAndNotesAfterReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try MasterVault.create(in: root, password: "test", iterations: 1000)
        let shared = Target.profile(UUID())
        var shop = WorkspaceProject(name: "Магазин")
        shop.notes = "Проверить каталог\n\nОбновить цены"
        shop.symbol = "bag"
        shop.colorIndex = 2
        shop.entries = [.init(shared, links: [try XCTUnwrap(URL(string: "https://example.invalid/catalog"))])]
        var support = WorkspaceProject(name: "Поддержка")
        support.entries = [.init(shared, links: [try XCTUnwrap(URL(string: "https://example.invalid/support"))])]
        var settings = try JSONDecoder().decode(DeviceSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(try settings.projects().isEmpty)
        try settings.saveProject(shop)
        try settings.saveProject(support)
        try settings.save(to: vault)
        let bytes = try Data(contentsOf: root.appendingPathComponent("settings.bin"))
        for text in ["example.invalid", "Проверить каталог", "Магазин"] {
            XCTAssertNil(bytes.range(of: Data(text.utf8)))
        }
        var reopened = try DeviceSettings.load(from: vault)
        XCTAssertEqual(try reopened.projects(), [shop, support])
        var edited = shop
        edited.name = "  Новый   магазин "
        edited.remove(shared)
        edited = try reopened.saveProject(edited, replacing: shop)
        XCTAssertEqual(edited.name, "Новый магазин")
        XCTAssertEqual(try reopened.projects(), [edited, support])
        try reopened.removeProject(edited)
        XCTAssertEqual(try reopened.projects(), [support])
    }

    func testRetryRechecksAvailabilityAndNeverRequeuesAnOpeningWindow() {
        let a = UUID(), b = UUID(), c = UUID()
        var project = WorkspaceProject(name: "Work")
        project.add([.profile(a), .profile(b), .profile(c)])
        var queue = LaunchQueue.Selection()
        queue.append([a, b, c])
        for id in queue.ids {
            XCTAssertTrue(queue.start(id, available: true))
            queue.finish(id, window: id == a, running: id == a)
        }
        let failed = Set(queue.matching(.failed).map(Target.profile))
        let steps = project.plan(available: [.profile(a): .open, .profile(b): .opening, .profile(c): .stopped], only: failed)
        XCTAssertEqual(steps.map(\.entry.id), [.profile(b), .profile(c)])
        XCTAssertEqual(steps.map(\.action), [.wait, .start])
    }

    func testStaleEditorCannotOverwriteChangesOrResurrectDeletion() throws {
        let original = WorkspaceProject(name: "Shop")
        var settings = DeviceSettings()
        try settings.saveProject(original)
        var newer = original
        newer.notes = "Keep"
        try settings.saveProject(newer, replacing: original)
        XCTAssertThrowsError(try settings.removeProject(original))
        XCTAssertThrowsError(try settings.saveProject(original, replacing: original))
        XCTAssertThrowsError(try settings.saveProject(WorkspaceProject(name: " shOP ")))
        XCTAssertEqual(try settings.projects(), [newer])
        try settings.removeProject(newer)
        XCTAssertThrowsError(try settings.saveProject(original, replacing: newer))
        XCTAssertNil(settings.projectData)
    }

    func testRejectsAmbiguousTargetsAndNonWebLinksWithoutChangingSavedProject() throws {
        let target = Target.profile(UUID())
        var original = WorkspaceProject(name: "Work")
        original.add([target])
        var settings = DeviceSettings()
        try settings.saveProject(original)
        var edited = original
        edited.entries.append(.init(target))
        XCTAssertThrowsError(try settings.saveProject(edited, replacing: original))
        for address in ["file:///tmp/local", "about:blank", "relative", "https://user@example.invalid", "https://example.invalid:99999/"] {
            edited.entries = [.init(target, links: [try XCTUnwrap(URL(string: address))])]
            XCTAssertThrowsError(try settings.saveProject(edited, replacing: original))
        }
        edited.entries = [.init(.machine(UUID()), links: [try XCTUnwrap(URL(string: "https://example.invalid"))])]
        XCTAssertThrowsError(try settings.saveProject(edited, replacing: original))
        XCTAssertEqual(try settings.projects(), [original])
    }

    func testFutureOrBrokenLibrarySurvivesUnrelatedWrites() throws {
        for bytes in [Data("broken".utf8), Data(#"{"format":2,"unknown":true}"#.utf8)] {
            var settings = DeviceSettings()
            settings.projectData = bytes
            settings.setPinned(true, profiles: [UUID()])
            var copy = try JSONDecoder().decode(DeviceSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertThrowsError(try copy.projects())
            XCTAssertThrowsError(try copy.saveProject(WorkspaceProject(name: "Other")))
            XCTAssertEqual(copy.projectData, bytes)
        }
    }
}

extension WorkspaceProjectTests {
    func testProjectReceiptSurvivesPartialFailureAndRetry() {
        let a = UUID(), b = UUID(), c = UUID()
        var project = WorkspaceProject(name: "Studio")
        project.add([.profile(a), .profile(b), .machine(c)])
        var receipt = WorkspaceProject.Receipt()
        receipt.begin(project.plan(available: [.profile(a): .stopped, .profile(b): .opening]), retrying: false)
        var queue = LaunchQueue.Selection()
        queue.append([a, b])
        XCTAssertTrue(queue.start(a, available: true))
        XCTAssertTrue(queue.start(b, available: true))
        queue.finish(a, window: true, running: true)
        queue.recordFailure("busy", for: b)
        queue.finish(b, window: false, running: false)
        receipt.observe(queue)
        XCTAssertFalse(receipt.active)
        XCTAssertEqual(receipt.results[.profile(b)], .failed("busy"))
        XCTAssertEqual(receipt.retry, [.profile(b), .machine(c)])
        let steps = project.plan(available: [.profile(b): .open, .machine(c): .stopped], only: receipt.retry)
        receipt.begin(steps, retrying: true)
        receipt.observe(queue)
        XCTAssertTrue(receipt.active)
        XCTAssertEqual(receipt.results[.profile(a)], .opened)
        XCTAssertEqual(receipt.results[.profile(b)], .opened)
        receipt.update(.machine(c), .opened)
        XCTAssertFalse(receipt.active)
        XCTAssertTrue(receipt.retry.isEmpty)
    }

    func testLateWindowSurvivesReplacementOfTheSelectionQueue() {
        let id = UUID()
        var project = WorkspaceProject(name: "Store")
        project.add([.profile(id)])
        var receipt = WorkspaceProject.Receipt()
        receipt.begin(project.plan(available: [.profile(id): .open]), retrying: false)
        receipt.awaitingWindow(id)
        var other = LaunchQueue.Selection()
        other.append([id])
        receipt.observe(other)
        XCTAssertEqual(receipt.results[.profile(id)], .unconfirmed)
        receipt.update(.profile(id), .opened)
        XCTAssertTrue(receipt.retry.isEmpty)
    }

    func testRequeueOnlyWhenExplicitlyRestartingAStoppedProfile() {
        let a = UUID(), b = UUID()
        var queue = LaunchQueue.Selection()
        queue.append([a, b])
        XCTAssertTrue(queue.start(a, available: true))
        queue.finish(a, window: true, running: true)
        queue.append([a])
        XCTAssertEqual(queue.states[a], .opened)
        queue.append([a], restartingFinished: true)
        XCTAssertEqual(queue.matching(.waiting), [a, b])
    }

    func testWorkLinksPreserveOrderAndRejectInvalidLines() throws {
        let links = try WorkspaceProject.workLinks(" https://example.org/a \r\n\nhttp://example.org/b\nhttps://example.org/a")
        XCTAssertEqual(links.map(\.absoluteString), ["https://example.org/a", "http://example.org/b"])
        for line in ["file:///tmp", "example.org", "https://user@example.org", "https://example.org:70000", "https://bad host"] {
            XCTAssertThrowsError(try WorkspaceProject.workLinks("https://example.org\n" + line))
        }
    }
}
