#if DEBUG
import AppKit
import BrowserCore

/// Local integration check, driven by scripts/check_tab_restore.py. Only fixture
/// windows and loopback pages. The observer must never raise or select a window.
@MainActor
enum TabRestoreCheck {
    struct Failure: Error { let reason: String }

    static func start() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await check()
                print("TABS PASS")
                exit(0)
            } catch {
                print("TABS FAIL \(error)")
                exit(1)
            }
        }
        NSApp.run()
        exit(1)
    }

    private static func check() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = UInt16(env["LUMEN_TEST_PORT"] ?? ""), port > 0,
              let count = Int(env["LUMEN_TEST_COUNT"] ?? ""), (1...OpenTabs.maximumTotalTabs).contains(count),
              let selected = Int(env["LUMEN_TEST_SELECTED"] ?? ""), (0..<count).contains(selected) else {
            throw Failure(reason: "Use scripts/check_tab_restore.py with a local debug build")
        }
        let mode = env["LUMEN_TEST_CASE"] ?? "normal"
        let safari = env["PB_SAFARI_CHROME"] != "0"
        let upgrade = mode == "upgrade"
        let writing = upgrade && env["LUMEN_UPGRADE_WRITE"] == "1"
        let fixture = UUID(uuidString: env["LUMEN_UPGRADE_FIXTURE"] ?? "")
        guard !upgrade || (fixture != nil && count > 1) else { throw Failure(reason: "Missing upgrade fixture") }
        let fresh = writing || ["same-page-close", "loading-close", "short-close", "submitted-close", "native-close"].contains(mode)
        let urls = (0..<count).map { number in
            URL(string: "http://127.0.0.1:\(port)/tab/\(mode == "same-page-close" ? 0 : (mode == "duplicates" ? number % 4 : number))")!
        }
        var expected = [OpenTabs.Window(tabs: urls, selected: selected)]
        if mode == "multiple" {
            guard count <= OpenTabs.maximumTotalTabs / 2 else { throw Failure(reason: "Too many tabs across two windows") }
            // Distinct addresses let the server prove that both windows loaded.
            let other = (count..<(2 * count)).reversed().map { URL(string: "http://127.0.0.1:\(port)/tab/\($0)")! }
            expected.append(.init(tabs: other, selected: 0))
        } else if ["focus-pair", "checkpoint-pair"].contains(mode) {
            expected.append(.init(tabs: Array(urls.reversed()), selected: 0))
        }
        let seal = try TabSealCheck(env, mode: mode)
        let root = seal?.root ?? FileManager.default.temporaryDirectory.appendingPathComponent("lumen-tab-check-" + (fixture ?? UUID()).uuidString)
        let repository: ProfileRepository
        let id: UUID
        // Seed an old strip even for opt-outs. It must never open, and stopping
        // the profile must forget it. Use a distinct start page to catch stray loads.
        let optOut = ["off", "ephemeral", "no-history"].contains(mode)
        let startURL = optOut ? urls[0].deletingLastPathComponent().appendingPathComponent("start") : urls[0]
        BrowsingPreferences.current.restoreTabs = mode != "off"
        let original = OpenTabs(windows: expected)
        if seal?.reopening == true || (upgrade && !writing) {
            if seal?.live == true { expected[0].selected = (selected + 1) % count }
            repository = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
            let profiles = repository.list()
            guard profiles.count == 1, let fixture = profiles.first, fixture.name == "Lumen · Tabs",
                  try repository.openTabs(for: fixture.id)?.windows == expected else {
                throw Failure(reason: "Missing fixture or wrong saved strip after manager exit")
            }
            id = fixture.id
            if upgrade {
                // Simulate the settings the manager finds on this Mac after an update.
                // Use the real settings reader and child launch, never the user's defaults.
                let suite = "pb-upgrade-" + UUID().uuidString
                let defaults = UserDefaults(suiteName: suite)!
                defer { defaults.removePersistentDomain(forName: suite) }
                if env["LUMEN_UPGRADE_DATE"] == "1" {
                    defaults.set(fixture.createdAt.addingTimeInterval(60), forKey: "PBSettingsTabRestoration")
                } else {
                    defaults.set(true, forKey: "PBSettingsTabRestoration")
                }
                let settings = AppSettings(defaults: defaults)
                print("TABS upgrade disk=\(expected[0].tabs.count) switch=\(settings.browsing.restoreTabs)")
            }
        } else {
            repository = try ProfileRepository(vault: MasterVault.create(in: root, password: "fixture", iterations: 1000))
            id = try repository.create(name: "Lumen · Tabs", configuration: ProfileConfiguration(
                startURL: startURL, ephemeral: mode == "ephemeral", historyEnabled: mode != "no-history",
                matchProxyLocation: false)).id
            if !fresh { try repository.saveOpenTabs(original, for: id) }
            try await seal?.seed(repository, id)
        }
        if optOut { expected = [.init(tabs: [startURL])] }
        let manager = ProfileManager(repository: repository)
        var answer: WindowLook?
        manager.onWindowLook = { _, value in answer = value }
        func probe(_ action: WindowProbeAction) async throws -> WindowLook {
            answer = nil
            guard manager.lookAtWindow(id, action) else {
                throw Failure(reason: "Missing profile process")
            }
            for _ in 0..<400 {
                if let answer { return answer }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw Failure(reason: "No response from the profile")
        }
        let memory = mode == "memory" ? TabRestoreMemory() : nil
        func observe(select: Int? = nil, close: Bool = false) async throws -> WindowLook {
            let look = try await probe(.tabLayout(select: select, close: close, measure: memory != nil))
            if let memory, look.found, let child = manager.processIdentifier(of: id) {
                try memory.record(look.tabProcesses ?? [], expected: count, child: child)
            }
            return look
        }
        // Only interrupt the child just launched for this disposable vault. Wait
        // for the parent to finish sealing its files before attempting a relaunch.
        func interruptFixture() async throws {
            var exitStatus: Int32?
            var errors: [String] = []
            manager.onChildExited = { exited, status in
                if exited == id { exitStatus = status }
            }
            manager.onError = { errors.append($0) }
            defer {
                manager.onChildExited = nil
                manager.onError = nil
            }
            guard let pid = manager.processIdentifier(of: id), pid > 1, pid != getpid(),
                  kill(pid, SIGKILL) == 0 else { throw Failure(reason: "Could not interrupt fixture child") }
            for _ in 0..<600 {
                if exitStatus != nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let exitStatus, exitStatus != 0, !manager.isRunning(id),
                  errors == [String(format: L("profile.crashed"), "Lumen · Tabs")] else {
                throw Failure(reason: "Expected an abnormal exit, completed sealing and one recovery message")
            }
            print("TABS interrupted_child_exit=\(exitStatus) sealed=true")
        }
        func waitForCheckpoint() async throws {
            let began = ProcessInfo.processInfo.systemUptime
            var seen: [[Int]] = []
            for _ in 0..<160 {
                let saved = try repository.openTabs(for: id)?.windows ?? []
                seen = saved.map { [$0.tabs.count, $0.selected] }
                if saved == expected {
                    let ms = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
                    print("TABS checkpoint_wait_ms=\(ms) layouts=\(seen)")
                    return
                }
                guard saved.flatMap(\.tabs).count >= expected.flatMap(\.tabs).count else {
                    let present = Set(saved.flatMap(\.tabs))
                    let missing = urls.indices.filter { !present.contains(urls[$0]) }
                    throw Failure(reason: "Partial checkpoint on disk: \(seen), missing positions \(missing)")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure(reason: "Missing live checkpoint. Last disk layout \(seen)")
        }
        func launchAndVerify(_ mode: String) async throws {
            let checkpoint = mode.hasPrefix("checkpoint")
            let adding = fresh && mode != "normal"
            let closeWindow = mode == "window-close" || (adding && !writing)
            let initial = expected.map { [$0.tabs.count, $0.selected] }.sorted { $0.lexicographicallyPrecedes($1) }
            let start = ProcessInfo.processInfo.systemUptime
            func elapsed() -> Int { Int((ProcessInfo.processInfo.systemUptime - start) * 1000) }
            try await manager.launch(id)
            guard await manager.waitForWindow(id, seconds: 30) else { throw Failure(reason: "No window") }
            if adding {
                for _ in 0..<120 {
                    if try await observe().windowTitle == urls[0].path { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                let immediate = mode == "submitted-close" || mode == "native-close"
                let fast = writing && env["LUMEN_TEST_FAST_SWITCH"] == "1"
                for url in urls.dropFirst() {
                    let entry = try await probe(.appendLocalTab(url.absoluteString, checkSubmission: immediate, native: mode == "native-close"))
                    if fast { print("TABS input \(entry.detail)") }
                    guard entry.found else {
                        throw Failure(reason: "Cannot enter the next fixture address")
                    }
                    if !immediate && !fast { try await Task.sleep(for: .milliseconds(60)) }
                }
                if !fast && selected != count - 1 { _ = try await observe(select: selected) }
                let live = try await observe()
                print("TABS newly_entered=\(live.tabs) readable=\(live.urls.filter { !$0.isEmpty }.count)")
            }
            var visible = false, finished = false, closing = false, sawFront = false
            var sawAddresses = false
            var lastLayout = ""
            var selectionAtInterruption: Int?
            while elapsed() < 60_000 {
                let look = try await observe()
                guard look.found else { try await Task.sleep(for: .milliseconds(30)); continue }
                guard look.hostsSafariChrome == safari else { throw Failure(reason: "Unexpected window type") }
                if upgrade {
                    let slots = look.urls.map { text in urls.firstIndex(where: { $0.absoluteString == text }) ?? -1 }
                    let layout = "selected=\(look.selected) slots=\(slots)"
                    if layout != lastLayout {
                        print("TABS observed at \(elapsed()) ms \(layout)")
                        lastLayout = layout
                    }
                }
                if closing && look.tabs == count { try await Task.sleep(for: .milliseconds(30)); continue }
                if closing {
                    expected[0].selected = look.selected
                    closing = false
                }
                guard look.tabs == expected[0].tabs.count, look.selected == expected[0].selected,
                      expected[0].tabs.indices.contains(look.selected) else {
                    throw Failure(reason: "Visible strip has \(look.tabs) tabs, selected \(look.selected), at \(elapsed()) ms")
                }
                if !visible {
                    visible = true
                    print("TABS visible_ms=\(elapsed()) count=\(look.tabs) selected=\(look.selected)")
                    if let times = look.tabMilestones {
                        if let began = times["previewBegin"] {
                            guard let restored = times["previewRestored"], let shown = times["visible"],
                                  began <= restored, restored <= shown else {
                                throw Failure(reason: "Native preview method was not restored before presentation. Milestones \(times)")
                            }
                            if let skipped = times["previewSkipped"], !(began...restored).contains(skipped) {
                                throw Failure(reason: "Skipped a preview outside strip assembly")
                            }
                        }
                        let marks = times.sorted { $0.value < $1.value }.map {
                            "\($0.key)=\(Int(($0.value - start) * 1000))"
                        }
                        print("TABS launch_ms " + marks.joined(separator: " "))
                    }
                    if mode == "focus" || ["focus-pair", "checkpoint-pair"].contains(mode) {
                        expected[0].selected = count - 1
                        _ = try await observe(select: count - 1)
                        let addresses = expected.flatMap { $0.tabs.map(\.absoluteString) }.sorted()
                        var step = WindowProbeAction.EditStep.begin
                        var second = false
                        var firstEdit = 0
                        var completeAt: Int?
                        while elapsed() < 60_000 {
                            let state = try await probe(.restoreInput(step))
                            guard state.found else { throw Failure(reason: "\(step) at \(elapsed()) ms. \(state.detail)") }
                            if step != .check {
                                guard let typed = state.tabMilestones?[step == .begin ? "typed" : "typedOther"] else {
                                    throw Failure(reason: "Missing input time")
                                }
                                print("TABS input_ms=\(Int((typed - start) * 1000)) step=\(step) addressed=\(state.urls.count)/\(addresses.count)")
                                guard state.urls.count < addresses.count else { throw Failure(reason: "Typed after loading finished") }
                                if step == .begin { firstEdit = elapsed() } else { second = true }
                            }
                            if state.urls.sorted() == addresses {
                                if completeAt == nil { completeAt = elapsed() }
                                if let completeAt, elapsed() - completeAt >= 500, mode == "focus" || second {
                                    print("TABS focus_preserved_ms=\(elapsed() - firstEdit)")
                                    finished = true
                                    break
                                }
                            }
                            step = ["focus-pair", "checkpoint-pair"].contains(mode) && !second && elapsed() - firstEdit >= 300 ? .otherWindow : .check
                            try await Task.sleep(for: .milliseconds(60))
                        }
                        if ["focus-pair", "checkpoint-pair"].contains(mode) { expected.swapAt(0, 1) }
                        let final = try await observe()
                        guard final.selected == expected[0].selected,
                              final.urls == expected[0].tabs.map(\.absoluteString) else {
                            throw Failure(reason: "Front window changed while editing")
                        }
                        break
                    }
                    if mode == "interrupt" || mode == "checkpoint" || mode == "checkpoint-slow" {
                        if mode == "checkpoint-slow" {
                            // Let a background sample see the provisional address
                            // before switching away, while the server withholds headers.
                            try await Task.sleep(for: .milliseconds(950))
                            guard try repository.openTabs(for: id)?.windows == expected else {
                                throw Failure(reason: "Provisional read changed the saved strip")
                            }
                        }
                        let next = (selected + 1) % count
                        _ = try await observe(select: next)
                        let changed = try await observe()
                        let addressed = zip(changed.urls, urls).filter { $0.0 == $0.1.absoluteString }.count
                        guard changed.found, changed.tabs == count, changed.selected == next, addressed < count else {
                            throw Failure(reason: "Expected a new selection while addresses were still pending")
                        }
                        if checkpoint { expected[0].selected = next }
                        else { selectionAtInterruption = next }
                        print("TABS interrupt selected=\(next) addressed=\(addressed)/\(count)")
                        finished = true
                        break
                    }
                    if mode == "early" || closeWindow { finished = true; break }
                    if mode == "switch" {
                        expected[0].selected = count - 1
                        _ = try await observe(select: count - 1)
                        continue
                    }
                    if mode == "close" || mode == "checkpoint-close" {
                        expected[0].tabs.remove(at: selected)
                        _ = try await observe(close: true)
                        closing = true
                        continue
                    }
                }
                let front = expected[0].tabs[look.selected]
                if !sawFront && look.detail == front.absoluteString && look.windowTitle == front.path {
                    sawFront = true
                    print("TABS front_title_ms=\(elapsed())")
                }
                let addresses = expected[0].tabs.map(\.absoluteString)
                if !sawAddresses && zip(look.urls, addresses).allSatisfy({ actual, expected in
                    actual == expected || (mode == "unavailable" && expected == urls[0].absoluteString)
                }) && look.urls.count == addresses.count {
                    sawAddresses = true
                    print("TABS all_reachable_addresses_ms=\(elapsed())")
                }
                let needsCommits = upgrade && env["LUMEN_TEST_FAST_SWITCH"] == "1"
                if sawFront && sawAddresses && (!needsCommits || look.tabMilestones?["allCommitted"] != nil) {
                    if mode == "multiple" {
                        // Keep the profile alive until the background queue reaches
                        // the last page. The server checks exact counts after stop.
                        let marker = URL(string: "http://127.0.0.1:\(port)/both-windows")!
                        let (_, response) = try await URLSession.shared.data(from: marker)
                        guard (response as? HTTPURLResponse)?.statusCode == 204 else {
                            try await Task.sleep(for: .milliseconds(100))
                            continue
                        }
                    }
                    finished = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard finished else { throw Failure(reason: "Timed out waiting for tab addresses") }
            if mode != "early" && !closeWindow && mode != "interrupt" && !checkpoint { try await Task.sleep(for: .milliseconds(500)) }
            if let memory {
                // Include idle samples once every requested address has appeared.
                for _ in 0..<12 {
                    try await Task.sleep(for: .milliseconds(250))
                    _ = try await observe()
                }
                try memory.report(expected: count)
            }
            if mode == "checkpoint-idle" {
                // No page loads or focus changes left to trigger a save.
                try await Task.sleep(for: .seconds(2))
                let next = (selected + 1) % count
                _ = try await observe(select: next)
                expected[0].selected = next
            }
            if checkpoint { try await waitForCheckpoint() }
            if optOut {
                let live = try repository.openTabs(for: id)
                guard live?.windows == original.windows else { throw Failure(reason: "An opted-out profile wrote tabs while open") }
            }
            if !optOut && !adding {
                // Include every restored window. A switch or close after the
                // first sample must not change the original expectation.
                let layouts = (answer?.firstTabLayouts ?? []).sorted { $0.lexicographicallyPrecedes($1) }
                print("TABS first_appkit_layouts=\(layouts)")
                guard layouts == initial else {
                    throw Failure(reason: "First visible window layouts differ from \(initial)")
                }
            }
            if let times = answer?.tabMilestones, let sent = times["foregroundSubmitted"] {
                for reason in ["frontCommitted", "frontDeadline"] {
                    if let released = times[reason] {
                        print("TABS background_reason=\(reason) wait_ms=\(Int((released - sent) * 1000))")
                    }
                }
            }
            if let answer { print("TABS \(answer.action)") }
            if let seal {
                if !seal.reopening {
                    if seal.live {
                        expected[0].selected = (selected + 1) % count
                        _ = try await observe(select: expected[0].selected)
                        try await waitForCheckpoint()
                    }
                    try await seal.interrupt(manager, repository, id)
                }
                try seal.verify(repository, id)
            }
            if mode == "interrupt" || checkpoint { try await interruptFixture() }
            else if closeWindow {
                var exitStatus: Int32?
                manager.onChildExited = { exited, status in
                    if exited == id { exitStatus = status }
                }
                defer { manager.onChildExited = nil }
                guard manager.lookAtWindow(id, .clickFixtureClose(shortRead: ["short-close", "submitted-close", "native-close"].contains(mode))) else { throw Failure(reason: "Cannot click the close button") }
                for _ in 0..<600 {
                    if exitStatus != nil { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard exitStatus == 0 else { throw Failure(reason: "Window did not close normally") }
            } else { try await manager.stop(id) }
            await memory?.reportAfterStop()
            let reopened = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
            let saved = try reopened.openTabs(for: id)?.windows ?? []
            if let selectionAtInterruption {
                // A more recent checkpoint is also valid. Never accept missing,
                // reordered or duplicate additions to the last saved strip.
                if saved.first?.selected == selectionAtInterruption { expected[0].selected = selectionAtInterruption }
                print("TABS recovered_selection=\(saved.first?.selected ?? -1)")
            }
            guard saved == (optOut ? [] : expected) else {
                let present = Set(saved.flatMap(\.tabs))
                let missing = urls.indices.filter { !present.contains(urls[$0]) }
                throw Failure(reason: "Saved layout differs. Counts and selections \(saved.map { [$0.tabs.count, $0.selected] }), missing distinct positions \(missing)")
            }
        }
        do {
            if let seal, seal.reopening { try await seal.recover(manager, repository, id) }
            try await launchAndVerify(mode)
            if writing {
                print("TABS saved upgrade fixture after manager stop")
                return
            }
            if fresh || mode == "early" || mode == "window-close" || mode == "interrupt" || mode == "focus-pair" || mode.hasPrefix("checkpoint") {
                // The child may have exited before its first request reached
                // loopback. Mark the boundary before starting the next child so
                // the server can check the new selection independently.
                let front = expected[0].tabs[expected[0].selected]
                let marker = URL(string: "http://127.0.0.1:\(port)/reopen\(front.path)")!
                let (_, response) = try await URLSession.shared.data(from: marker)
                guard (response as? HTTPURLResponse)?.statusCode == 204 else {
                    throw Failure(reason: "Could not mark the second launch")
                }
                print("TABS reopening after \(mode)")
                try await launchAndVerify("normal")
            }
            try FileManager.default.removeItem(at: root)
        } catch {
            if manager.isRunning(id) { try? await manager.stop(id) }
            if upgrade {
                let kept = try? repository.openTabs(for: id)
                print("TABS after stop slots=\(kept?.windows.flatMap { $0.tabs }.map { urls.firstIndex(of: $0) ?? -1 } ?? [])")
            }
            print("TABS fixture retained at \(root.path)")
            throw error
        }
    }
}
#endif
