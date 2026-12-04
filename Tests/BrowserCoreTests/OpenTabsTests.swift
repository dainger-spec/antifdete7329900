import XCTest
@testable import BrowserCore

final class OpenTabsTests: XCTestCase {
    private func url(_ text: String) -> URL { URL(string: text)! }

    func testRemovalDoesNotDeleteAnotherWritersReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("tabs.bin")
        try SecureFile.write(Data([1]), to: file)
        let observed = try SecureFile.Observation(file)
        try SecureFile.write(Data([2]), to: file)
        XCTAssertThrowsError(try observed.removeIfPresent()) { XCTAssertTrue($0 is SecureFile.Changed) }
        XCTAssertEqual(try Data(contentsOf: file), Data([2]))
    }

    #if os(macOS)
    @MainActor func testFailedRemovalRetriesWhenFolderBecomesWritable() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tabs-permissions-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "fixture", iterations: 1_000))
        let id = try repo.create(name: "Tabs", configuration: ProfileConfiguration()).id
        let saved = OpenTabs(windows: [.init(tabs: [url("https://example.org/")])])
        try repo.saveOpenTabs(saved, for: id)
        let folder = repo.openTabsURL(for: id).deletingLastPathComponent().path
        let mode = try XCTUnwrap(fm.attributesOfItem(atPath: folder)[.posixPermissions])
        defer { try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: folder) }
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        guard !fm.isWritableFile(atPath: folder) else { throw XCTSkip("Requires an unprivileged test process") }
        XCTAssertThrowsError(try repo.removeOpenTabs(for: id))
        XCTAssertEqual(try repo.openTabs(for: id)?.windows, saved.windows)

        var errors = 0
        let writer = OpenTabsAutosave(delay: .milliseconds(5), retry: .milliseconds(30), write: { tabs in
            if tabs.windows.isEmpty { try repo.removeOpenTabs(for: id) }
            else { try repo.saveOpenTabs(tabs, for: id) }
        }, failed: { _ in errors += 1 })
        writer.opening(saved)
        var sampled = false
        writer.request { sampled = true; return saved }
        let start = ContinuousClock.now
        while !sampled && start.duration(to: .now) < .seconds(3) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(sampled)
        writer.request { OpenTabs(windows: []) }
        let attempt = ContinuousClock.now
        while errors == 0 && attempt.duration(to: .now) < .seconds(3) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertGreaterThan(errors, 0)
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: folder)
        // No new window event. The scheduled retry alone must remove the file.
        let retry = ContinuousClock.now
        while try repo.openTabs(for: id) != nil, retry.duration(to: .now) < .seconds(3) {
            try await Task.sleep(for: .milliseconds(10))
        }
        await writer.finish(with: nil)
        XCTAssertNil(try repo.openTabs(for: id))
        XCTAssertNoThrow(try repo.removeOpenTabs(for: id))
    }
    #endif

    func testLoadOrderPrioritisesNeighboursWithoutChangingTheStrip() {
        let tabs = Array(repeating: url("https://example.org"), count: 7)
        let window = OpenTabs.Window(tabs: tabs, selected: 4)
        XCTAssertEqual(window.loadOrder(restoredCount: 7), [4, 5, 3, 6, 2, 1, 0])
        XCTAssertEqual(window.loadOrder(restoredCount: 3), [2, 1, 0])
        XCTAssertEqual(window.loadOrder(restoredCount: 0), [])
        XCTAssertEqual(window.loadOrder(restoredCount: 1), [0])
        for selected in -1...tabs.count {
            let strip = OpenTabs.Window(tabs: tabs, selected: selected)
            let order = strip.loadOrder(restoredCount: tabs.count + 1)
            XCTAssertEqual(order.sorted(), Array(tabs.indices))
            XCTAssertEqual(order.first, min(max(0, selected), tabs.count - 1))
        }
        XCTAssertEqual(window.tabs, tabs)
        XCTAssertEqual(window.selected, 4)
    }

    func testOnlyWebAddressesAreKeptAndTheShownTabFollows() {
        let tabs = OpenTabs(windows: [
            .init(tabs: [url("about:blank"), url("https://a.example/one"), url("file:///Users/me/secret.pdf"),
                         url("http://b.example/two?q=1"), url("javascript:alert(1)")], selected: 3),
            .init(tabs: [url("about:blank"), url("data:text/html,x")], selected: 1),
            .init(tabs: [url("https://c.example/")], selected: 7),
        ])
        XCTAssertEqual(tabs.windows, [
            .init(tabs: [url("https://a.example/one"), url("http://b.example/two?q=1")], selected: 1),
            .init(tabs: [url("https://c.example/")], selected: 0),
        ], "a window left without a page is dropped; an index past the end shows the first tab")
    }

    func testLargeWindowRoundTripsPastOneHundredIncludingDuplicatesAndSelection() throws {
        let many = (0..<240).map { url("https://example.com/\($0 % 173)") }
        let source = OpenTabs.Window(tabs: many, selected: 227)
        let windows = Array(repeating: OpenTabs.Window(tabs: [url("about:blank")]), count: 23) + [source]
        let saved = OpenTabs(windows: windows)
        XCTAssertEqual(saved.windows, [source])
        XCTAssertEqual(try JSONDecoder().decode(OpenTabs.self, from: JSONEncoder().encode(saved)).windows, [source])
    }

    func testSevenIdenticalTabsSurviveSavingAlongsideALargeWindow() throws {
        let repeated = url("https://example.org/")
        let count = OpenTabs.maximumTotalTabs - 7
        let other = (0..<count).map { url("https://example.org/\($0)") }
        for selected in 0..<7 {
            var observed = [ObservedTab(window: 42, url: nil)]
            for index in other.indices {
                observed.append(ObservedTab(window: 1, url: other[index], isSelected: index == count - 1))
                if index < 7 {
                    observed.append(ObservedTab(window: 42, url: repeated, isSelected: index == selected))
                }
            }
            let saved = OpenTabs(windows: OpenTabs.windows(of: observed))
            let data = try JSONEncoder().encode(saved)
            let reopened = try JSONDecoder().decode(OpenTabs.self, from: data)
            XCTAssertEqual(reopened.windows, [
                .init(tabs: Array(repeating: repeated, count: 7), selected: selected),
                .init(tabs: other, selected: count - 1)
            ])
        }
    }

    func testTotalBudgetIsSharedAndRetainsEachSelectedPage() {
        let many = (0..<OpenTabs.maximumTotalTabs + 5).map { url("https://example.com/\($0)") }
        let small = OpenTabs.Window(tabs: Array(many.prefix(7)), selected: 1)
        let large = OpenTabs.Window(tabs: many, selected: many.count - 1)
        let saved = OpenTabs(windows: [large, small, large])
        XCTAssertEqual(saved.windows[1], small)
        XCTAssertEqual(saved.windows.flatMap(\.tabs).count, OpenTabs.maximumTotalTabs)
        for i in [0, 2] {
            let window = saved.windows[i]
            XCTAssertEqual(window.tabs[window.selected], many.last)
            XCTAssertGreaterThan(window.tabs.count, 900)
        }
        let full = OpenTabs(windows: Array(repeating: large, count: OpenTabs.maximumWindows + 3))
        XCTAssertEqual(full.windows.count, OpenTabs.maximumWindows)
        XCTAssertTrue(full.windows.allSatisfy { $0.tabs.count == 100 })
    }

    func testKeptEncryptedForThisMacAndFilteredAgainWhenRead() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-tabs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try ProfileRepository(vault: MasterVault.create(in: root, password: "tabs", iterations: 1_000))
        let id = try repository.create(name: "Tabs", configuration: ProfileConfiguration()).id
        XCTAssertNil(try repository.openTabs(for: id))
        let tabs = OpenTabs(windows: [.init(tabs: [url("https://secret-site.example/path")])])
        try repository.saveOpenTabs(tabs, for: id)
        XCTAssertEqual(try repository.openTabs(for: id)?.windows, tabs.windows)
        let stored = try Data(contentsOf: repository.openTabsURL(for: id))
        XCTAssertNil(stored.range(of: Data("secret-site".utf8)), "the addresses are not in the file in clear")
        XCTAssertFalse(ProfileSyncFile.allCases.map(\.rawValue).contains("tabs.bin"), "never synced")
        try repository.removeOpenTabs(for: id)
        XCTAssertNil(try repository.openTabs(for: id))

        // What a file holds is filtered again when it is read: a page of another kind never opens.
        let planted = #"{"format":1,"windows":[{"tabs":["file:///etc/passwd","https://a.example/"],"selected":0}]}"#
        let file = try repository.openTabsFile(for: id)
        try SecureFile.write(AEAD.seal(Data(planted.utf8), key: file.key, aad: file.aad), to: repository.openTabsURL(for: id))
        XCTAssertEqual(try repository.openTabs(for: id)?.windows, [.init(tabs: [url("https://a.example/")])])
    }

    func testAChromesTabsBecomeWindowsWithTheTabShown() {
        // Safari's chrome hands out the tabs of every window as one list.
        let seen = [
            ObservedTab(window: 7, url: url("https://a.example/")),
            ObservedTab(window: 3, url: nil, isSelected: true),
            ObservedTab(window: 7, url: nil),
            ObservedTab(window: 7, url: url("https://b.example/"), isSelected: true),
            ObservedTab(window: 3, url: url("https://c.example/")),
            ObservedTab(window: 9, url: nil, isSelected: true),
        ]
        let windows = OpenTabs.windows(of: seen)
        XCTAssertEqual(windows.map(\.tabs.count), [3, 2, 1], "the windows in the order their first tab came, every tab in its place")
        XCTAssertEqual(windows.map(\.selected), [2, 0, 0])
        XCTAssertEqual(OpenTabs(windows: windows).windows, [
            .init(tabs: [url("https://a.example/"), url("https://b.example/")], selected: 1),
            .init(tabs: [url("https://c.example/")], selected: 0),
        ], "a tab without a page is not kept, the tab shown stays the one shown, a window of start pages is dropped")
        XCTAssertTrue(OpenTabs(windows: OpenTabs.windows(of: [])).windows.isEmpty)
    }

    func testTheFewestPressesToTheTabThatWasShown() {
        func steps(_ current: Int, _ wanted: Int, _ count: Int) -> [Int] {
            let found = OpenTabs.selectionSteps(from: current, to: wanted, count: count)
            return [found.presses, found.forward ? 1 : 0]
        }
        XCTAssertEqual(steps(4, 0, 5), [1, 1], "from the last tab, next goes round to the first")
        XCTAssertEqual(steps(4, 3, 5), [1, 0])
        XCTAssertEqual(steps(4, 2, 5), [2, 0])
        XCTAssertEqual(steps(4, 1, 5), [2, 1])
        XCTAssertEqual(steps(0, 2, 4), [2, 1], "as near either way: next")
        XCTAssertEqual(steps(1, 1, 3)[0], 0)
        XCTAssertEqual(steps(0, 0, 1)[0], 0)
        XCTAssertEqual(steps(0, 5, 3)[0], 0, "a tab the window does not have is not looked for")
        XCTAssertEqual(steps(-1, 1, 3)[0], 0)
        // Every pair of a window's tabs: that many presses that way arrive.
        for count in 2...7 {
            for current in 0..<count {
                for wanted in 0..<count {
                    let found = OpenTabs.selectionSteps(from: current, to: wanted, count: count)
                    let arrived = ((current + (found.forward ? found.presses : -found.presses)) % count + count) % count
                    XCTAssertEqual(arrived, wanted)
                    XCTAssertLessThanOrEqual(found.presses, count / 2)
                }
            }
        }
    }
}
