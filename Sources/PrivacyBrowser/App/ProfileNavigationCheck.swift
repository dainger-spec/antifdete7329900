#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    /// Exercise the contextual NSMenu in this test process only. The host
    /// window lives offscreen, so dispatch by title once AppKit tracks it.
    static func chooseMenuItem(_ title: String, at key: Key, in window: NSWindow, primary: Bool = false) async throws {
        guard let view = find(key, in: window.contentView) else { throw Failure(reason: "Missing menu anchor") }
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        var chosen = false
        let token = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                            object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                let timer = Timer(timeInterval: 0.15, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        let index = menu.indexOfItem(withTitle: title)
                        menu.cancelTracking()
                        guard index >= 0, menu.items[index].isEnabled else { return }
                        chosen = true
                        menu.performActionForItem(at: index)
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let events: [NSEvent.EventType] = primary ? [.leftMouseDown, .leftMouseUp] : [.rightMouseDown, .rightMouseUp]
        for type in events {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw Failure(reason: "Cannot create menu event")
            }
            NSApp.postEvent(event, atStart: false)
        }
        for _ in 0..<30 where !chosen { try await Task.sleep(for: .milliseconds(100)) }
        try require(chosen, "Missing enabled menu item: \(title)")
        try await settle()
    }

    static func checkShortSidebar(_ model: AppModel) async throws {
        let ru = ProcessInfo.processInfo.environment["PRIVACYBROWSER_LANG"] == "ru"
        let tag = ru ? "Январь длинное название тега" : "Zulu long name of the final tag"
        var config = ProfileConfiguration(matchProxyLocation: false)
        config.tags = [tag]
        let one = try model.createProfile(name: "Studio", configuration: config)
        config.tags = ["Alpha"]
        let two = try model.createProfile(name: "Office", configuration: config)
        guard let repository = model.repository else { throw Failure(reason: "Missing test catalogue") }
        let extra = try (1...498).map { try repository.create(name: "Studio \($0)", configuration: config).id }
        model.refresh()
        let pins = Array(extra.suffix(50).reversed())
        model.setPinned(true, profiles: pins)
        try require(model.deviceSettings.pinnedProfiles == pins, "Pin order lost")
        // Exercise the same range selection as Shift-click without changing
        // the physical keyboard state. Include the boundary of the pinned group.
        let order = pins + [one, two] + Array(extra.dropLast(50))
        var selection = ProfileSelection()
        selection.click(order[470], .plain, order: order)
        selection.click(order[10], .extend, order: order)
        try require(selection.ids == Set(order[10...470]), "Reverse range lost or added rows")
        selection.keep(only: Set(pins))
        try require(selection.ids == Set(pins.dropFirst(10)) && selection.anchor == nil, "Hidden selection survived")
        for i in 1...24 {
            var rule = SavedProfileFilter()
            rule.name = "Studio \(i)"
            rule.query = rule.name
            rule.tags = ["Alpha"]
            try model.saveFilter(rule)
        }
        var last = SavedProfileFilter()
        last.name = ru ? "Январская подборка с длинным названием" : "Zulu collection with a long name"
        last.query = "Office"
        try model.saveFilter(last)
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 960, height: 560))
        defer { window.close() }
        try await settle()
        func visible(_ key: Key) -> Bool {
            guard let content = window.contentView, let view = find(key, in: content) else { return false }
            let rect = view.convert(view.bounds, to: content)
            var viewport = content.bounds
            if case .filter = key {
                guard let scroll = find(.sidebarScroll, in: content) else { return false }
                viewport = viewport.intersection(scroll.convert(scroll.bounds, to: content))
            }
            return !rect.isEmpty && !view.visibleRect.isEmpty && viewport.insetBy(dx: -1, dy: -1).contains(rect)
        }
        try require(visible(.row(pins[0])) && visible(.row(pins[1])), "First pinned rows missing")
        try require(!visible(.filter(.tag(tag))), "Fixture must require scrolling")
        for (text, filter, expected, hidden, image) in [
            (last.name, ProfileFilter.saved(last), two, one, "sidebar-collection"),
            ("#" + tag, .tag(tag), one, two, "sidebar-tag")
        ] {
            model.showingPalette = true
            try await settle()
            guard let sheet = window.attachedSheet else { throw Failure(reason: "Missing palette") }
            try await type(text, into: .paletteSearch, in: sheet)
            try press("\r", code: 36, in: sheet)
            try await settle()
            try await snapshot(window, image)
            try require(window.attachedSheet == nil && visible(.row(expected)) && !visible(.row(hidden)), "Wrong filter")
            try require(visible(.filter(filter)), "Selected filter outside sidebar")
            try require(visible(.headerNew) && visible(.search), "Header controls clipped")
            try require(visible(.sidebarLock) && visible(.sidebarSettings), "Sidebar footer clipped")
        }
    }

    static func checkIssues(_ model: AppModel, repository: ProfileRepository) async throws {
        var config = ProfileConfiguration(matchProxyLocation: false)
        let proxy = ProxySettings(kind: .socks5, host: "proxy.example.invalid", port: 8080)
        config.proxy = proxy
        let first = try model.createProfile(name: "North", configuration: config)
        let second = try model.createProfile(name: "South", configuration: config)
        model.reportProxyProblem(of: first, proxy: proxy, diagnosis: ProxyDiagnosis(verdict: .refused), notStarted: true)
        model.reportProxyProblem(of: second, proxy: proxy, diagnosis: ProxyDiagnosis(verdict: .hostNotFound), notStarted: true)
        model.setPinned(true, profiles: [second])
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 1240, height: 800))
        defer { window.close() }
        try await snapshot(window, "issues")
        try click(window, .issue(second))
        try await settle()
        guard let sheet = window.attachedSheet else { throw Failure(reason: "Issue did not open an editor") }
        try await snapshot(sheet, "issue-connection")
        guard let field = find(.connectionField, in: sheet.contentView), let content = sheet.contentView else {
            throw Failure(reason: "Missing connection section")
        }
        let frame = field.convert(field.bounds, to: nil)
        try require(!field.visibleRect.isEmpty && frame.midY > content.bounds.height * 0.60,
                    "Connection did not open near the top: \(frame), height \(content.bounds.height)")
        try click(sheet, .cancelEditor)
        try await settle()
        try require(window.attachedSheet == nil && find(.selected(second), in: window.contentView) != nil,
                    "Return lost the affected row")
        try require(model.proxyProblems.count == 2 && !model.isRunning(second), "Viewing a problem launched or dismissed it")
        try require(try repository.loadConfiguration(second).proxy == proxy, "Cancel changed connection")
    }

    static func checkCollections(_ model: AppModel, repository: ProfileRepository, reopened: Bool) async throws {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        if !reopened {
            var config = ProfileConfiguration(matchProxyLocation: false)
            config.tags = ["Design", "North"]
            _ = try model.createProfile(name: "Studio One", configuration: config)
            config.tags = ["North"]
            _ = try model.createProfile(name: "Studio Two", configuration: config)
            _ = try model.createProfile(name: "Archive", configuration: config)
        }
        let ids = Dictionary(uniqueKeysWithValues: repository.list().map { ($0.name, $0.id) })
        guard let a = ids["Studio One"], let b = ids["Studio Two"], let c = ids["Archive"] else {
            throw Failure(reason: "Missing collection fixtures")
        }
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 1220, height: 860))
        defer { window.close() }
        try await settle()
        func visible(_ expected: [UUID]) throws {
            let shown = [a, b, c].filter { find(.row($0), in: window.contentView) != nil }
            try require(shown == expected, "Unexpected collection membership")
        }
        if !reopened {
            try click(window, .newCollection)
            try await settle()
            guard let sheet = window.attachedSheet else { throw Failure(reason: "No collection editor") }
            try await type("Design", into: .collectionName, in: sheet)
            try await type("Studio", into: .collectionQuery, in: sheet)
            try await type("design, NORTH", into: .collectionTags, in: sheet)
            try await snapshot(sheet, "collection-editor")
            try click(sheet, .saveCollection)
            try await settle()
            try visible([a])
            try click(window, .editCollection)
            try await settle()
            guard let edit = window.attachedSheet else { throw Failure(reason: "No edit sheet") }
            try await type("North", into: .collectionTags, in: edit)
            try escape(edit)
            try await answer("editor.discard.keep", in: edit)
            try require(window.attachedSheet === edit, "Escape dropped the edited collection")
            try await type("Northern studio", into: .collectionName, in: edit)
            try click(edit, .saveCollection)
            try await settle()
            try visible([a, b])
        }
        guard model.savedFilters.count == 1, var rule = model.savedFilters.first,
              rule.name == "Northern studio" else { throw Failure(reason: "Changed collection not saved") }
        try click(window, .filter(.saved(rule)))
        try await snapshot(window, "collection")
        try visible([a, b])

        // Start from identical membership. Later the collection follows a tag edit,
        // while the two overlapping projects must retain their own ordered entries.
        if !reopened {
            var fixed = WorkspaceProject(name: "Studio work")
            fixed.add([.profile(a), .profile(b)])
            try model.saveProject(fixed, replacing: nil)
            var other = WorkspaceProject(name: "Archive work")
            other.add([.profile(c), .profile(b)])
            try model.saveProject(other, replacing: nil)
        }
        guard let fixed = model.projects.first(where: { $0.name == "Studio work" }),
              let other = model.projects.first(where: { $0.name == "Archive work" }) else {
            throw Failure(reason: "Missing local projects")
        }
        func verifyProjects() throws {
            let saved = try DeviceSettings.load(from: repository.vault).projects()
            for list in [model.projects, saved] {
                try require(list.first(where: { $0.id == fixed.id })?.entries.map(\.id) == [.profile(a), .profile(b)]
                            && list.first(where: { $0.id == other.id })?.entries.map(\.id) == [.profile(c), .profile(b)],
                            "Filtering changed project membership or order")
            }
        }
        try verifyProjects()
        if reopened {
            var config = try repository.loadConfiguration(a)
            config.tags = []
            try model.updateProfile(a, name: "Studio One", configuration: config)
            try await settle()
            try visible([b])
            try verifyProjects()
            try click(window, .projects)
            try await settle()
            guard let projects = window.attachedSheet else { throw Failure(reason: "Missing project list") }
            for id in [other.id, fixed.id, other.id] {
                try click(projects, .projectRow(id))
                try await settle()
                try require(model.projectRuns.last == id, "Switching did not select the requested project")
            }
            try await snapshot(projects, "projects-inside-collection")
            try escape(projects)
            try await settle()
            try visible([b])
            try click(window, .projects)
            try await settle()
            guard let again = window.attachedSheet, model.projectRuns.last == other.id else {
                throw Failure(reason: "Returning from a collection lost the last project")
            }
            try escape(again)
            try await settle()
            try visible([b])
            try await snapshot(window, "collection-after-switch")
            for key in ["common.cancel", "common.delete"] {
                try await chooseMenuItem(L("collection.delete"), at: .filter(.saved(rule)), in: window)
                guard let sheet = window.attachedSheet,
                      let button = descendants(sheet.contentView).compactMap({ $0 as? NSButton })
                        .first(where: { $0.title == L(key) && $0.isEnabled }) else {
                    throw Failure(reason: "Missing collection confirmation button")
                }
                if key == "common.cancel" { try await snapshot(sheet, "collection-delete") }
                button.performClick(nil)
                try await settle()
                if key == "common.cancel" {
                    try require(model.savedFilters == [rule], "Cancel removed the collection")
                    try visible([b])
                }
            }
            try await settle()
            try visible([a, b, c])
            try require(model.savedFilters.isEmpty && repository.list().count == 3, "Removal changed profiles")
            try require(try DeviceSettings.load(from: repository.vault).savedFilters().isEmpty, "Removal was not saved")
            try verifyProjects()
            print("COLLECTION PASS live filtering, project switching, remembered choice and independent removal")
        }
        rule.route = .direct
        rule.pinned = true
        rule.temporary = true
        rule.state = .stopped
        var row = ProfileRowItem(id: b, name: "Studio Two", activity: .stopped, exit: .direct,
                                 ephemeral: true, appearsAs: "Mac", tags: ["north"], pinRank: 0)
        try require(rule.includes(row), "Combined rule rejected a matching profile")
        row.exit = .privateRelay
        try require(!rule.includes(row), "Relay appeared in a direct collection")
        rule.route = .relay
        try require(rule.includes(row), "Relay missing")
        row.exit = .unreadable
        try require(!rule.includes(row), "Unreadable route appeared as relay")
        rule.route = .any
        rule.state = .attention
        try require(rule.includes(row), "Unreadable settings lost their warning")
        row.pinRank = nil
        try require(!rule.includes(row), "Unpinned profile stayed in pinned collection")
    }

    static func checkPins(_ model: AppModel, repository: ProfileRepository, reopened: Bool) async throws {
        if !reopened {
            var config = ProfileConfiguration(matchProxyLocation: false)
            config.tags = ["Design"]
            let a = try model.createProfile(name: "Atlas", configuration: config)
            config.tags = ["Studio", "North"]
            let b = try model.createProfile(name: "Studio", configuration: config)
            config.tags = ["Archive"]
            let c = try model.createProfile(name: "Archive", configuration: config)
            model.setPinned(true, profiles: [b, a, b, UUID()])
            try repository.rename(b, to: "Studio North")
            try repository.markLaunched(b)
            try repository.markLaunched(c)
            model.refresh()
        }
        let ids = Dictionary(uniqueKeysWithValues: repository.list().map { ($0.name, $0.id) })
        guard let a = ids["Atlas"], let b = ids["Studio North"], let c = ids["Archive"] else {
            throw Failure(reason: "Missing profiles")
        }
        try require(model.deviceSettings.pinnedProfiles == [b, a], "Pin order changed")
        let suite = AppEnvironment.vaultDirectory.deletingLastPathComponent().lastPathComponent
        guard let preferences = UserDefaults(suiteName: suite) else { throw Failure(reason: "No test preferences") }
        if !reopened {
            preferences.set(false, forKey: "profiles.columns.exit")
            preferences.set(true, forKey: "profiles.columns.tags")
            preferences.set(true, forKey: "profiles.columns.lastLaunch")
        }
        preferences.set(false, forKey: "profiles.inspector")
        let window = host(ProfileListView().environmentObject(model).defaultAppStorage(preferences),
                          size: CGSize(width: 1420, height: 760))
        defer {
            window.close()
            if reopened { preferences.removePersistentDomain(forName: suite) }
        }
        func checkRows(_ expected: [UUID]) throws {
            let positions = [a, b, c].compactMap { id -> (UUID, CGFloat)? in
                guard let view = find(.row(id), in: window.contentView) else { return nil }
                return (id, view.convert(view.bounds, to: nil).midY)
            }
            try require(positions.sorted { $0.1 > $1.1 }.map { $0.0 } == expected, "Expected \(expected), got \(positions), saved \(model.deviceSettings.pinnedProfiles)")
        }
        try await snapshot(window, "all")
        try checkRows([b, a, c])
        func checkColumns(_ expected: [String]) throws {
            let columns = ["exit", "device", "tags", "date"].filter { find(.column($0), in: window.contentView) != nil }
            try require(columns == expected, "Unexpected columns \(columns)")
        }
        try checkColumns(["device", "tags", "date"])
        if reopened {
            try await chooseMenuItem(L("profiles.columns.reset"), at: .column("tags"), in: window)
            try await settle()
            try await snapshot(window, "default-columns")
            try checkColumns(["exit", "device"])
        }
        let narrow = ProfileColumns(contentWidth: ProfileColumns.minimumCompactWidth, compact: true,
                                    tags: true, lastLaunch: true)
        try require(narrow.showsExit && !narrow.showsTags && !narrow.showsLastLaunch && !narrow.showsAppearsAs,
                    "Optional columns squeezed the compact name or status")
        window.setContentSize(NSSize(width: 1170, height: 760))
        try await settle()
        try click(window, .filter(.pinned))
        try await snapshot(window, "pinned")
        try checkRows([b, a])
        try click(window, .filter(.recent))
        try await snapshot(window, "recent")
        try checkRows([c, b])

        var focused: UUID?
        var selected: ProfileFilter?
        var actions = ProfileActions()
        actions.showWindow = { focused = $0 }
        actions.setPinned = { model.setPinned($1, profiles: $0) }
        let running = ProfileRowItem(id: b, name: "Studio North", activity: .running, exit: .direct,
                                     ephemeral: false, appearsAs: "Mac", lastUsed: Date(), pinRank: 0)
        var stopped = ProfileRowItem(id: a, name: "Atlas", activity: .stopped, exit: .direct,
                                     ephemeral: false, appearsAs: "Mac", pinRank: 1)
        stopped.tags = ["Studio"]
        let commands = AppPalette.completed(ProfileListView.navigationCommands([running, stopped], actions: actions) {
            selected = $0
        }, model: model, openSettings: {})
        CommandPaletteView.rank(commands, query: running.name).first?.run()
        try require(focused == b && !commands.contains { $0.id == "focus-\(a)" }, "Wrong window command")
        CommandPaletteView.rank(commands, query: ProfileFilter.recent.title).first?.run()
        try require(selected == .recent, "Recent not found in palette")
        model.manager?.showRunningProfile(b)
        try require(!model.isRunning(b), "Stale command started a stopped profile")
        if reopened {
            try click(window, .filter(.pinned))
            try await settle()
            let unpin = CommandPaletteView.rank(commands, query: L("profiles.row.unpin") + " Studio North").first
            try require(unpin?.id == "pin-\(b)", "Unpin missing from search")
            unpin?.run()
            try require(model.deviceSettings.pinnedProfiles == [a], "Unpin did not persist")
            try await settle()
            try checkRows([a])
            model.setPinned(false, profiles: [a, b])
            try await settle()
            try checkRows([])
            try require(find(.filter(.pinned), in: window.contentView) != nil, "Lost active empty collection")
            try require(try DeviceSettings.load(from: repository.vault).pinnedProfiles.isEmpty, "Unpin was not saved")
        }
    }
}
#endif
