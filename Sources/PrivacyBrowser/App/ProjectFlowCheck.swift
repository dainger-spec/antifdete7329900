#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    private static func verifyProjectWindows(_ model: AppModel, _ ids: [UUID]) throws {
        let safari = ProcessInfo.processInfo.environment["PB_SAFARI_CHROME"] == "1"
        try require(ids.allSatisfy { model.manager?.reportedSafariWindow[$0] == safari && model.manager?.hasReportedWindow($0) == true },
                    "The actual profile window type did not match the requested interface")
        print("PROJECT verified \(ids.count) windows in \(safari ? "Safari" : "Lumen")")
    }

    static func checkProjectSearch(_ model: AppModel) async throws {
        let ru = ProcessInfo.processInfo.environment["PRIVACYBROWSER_LANG"] == "ru"
        let name = ru ? "Север Центр" : "North Central"
        let reversed = name.split(separator: " ").reversed().joined(separator: " ")
        try model.saveProject(WorkspaceProject(name: reversed), replacing: nil)
        for i in 1...98 {
            try model.saveProject(WorkspaceProject(name: "\(name) \(i)"), replacing: nil)
        }
        let target = WorkspaceProject(name: name)
        try model.saveProject(target, replacing: nil)
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 960, height: 620))
        defer { window.close() }
        try await settle()
        model.showingPalette = true
        try await settle()
        guard let palette = window.attachedSheet else { throw Failure(reason: "Missing palette") }
        try await type(name.uppercased(), into: .paletteSearch, in: palette)
        try await snapshot(palette, "project-search")
        try press("\r", code: 36, in: palette)
        try await settle()
        guard let sheet = window.attachedSheet, model.projectRuns.last == target.id else {
            throw Failure(reason: "Return selected a similar project")
        }
        guard let row = find(.projectRow(target.id), in: sheet.contentView),
              row.visibleRect.height >= row.bounds.height - 1, !row.visibleRect.isEmpty else {
            throw Failure(reason: "Selected project outside visible list")
        }
        try await snapshot(sheet, "project-selected")
    }

    static func checkProjects(_ model: AppModel) async throws {
        guard let port = UInt16(ProcessInfo.processInfo.environment["LUMEN_TEST_PORT"] ?? ""), port > 0,
              let manager = model.manager else { throw Failure(reason: "Missing loopback fixture") }
        func make(_ name: String, _ path: String) throws -> UUID {
            let url = URL(string: "http://127.0.0.1:\(port)/\(path)")!
            return try model.createProfile(name: name, configuration: ProfileConfiguration(startURL: url, matchProxyLocation: false))
        }
        let a = try make("Studio", "direct")
        let b = try make("Office", "retry")
        let ru = ProcessInfo.processInfo.environment["PRIVACYBROWSER_LANG"] == "ru"
        var project = WorkspaceProject(name: ru ? "Магазин" : "Store")
        project.symbol = "cart"
        project.notes = ru ? "Каталог и заказы" : "Catalogue and orders"
        project.add([.profile(a), .profile(b)])
        project.entries[0].links = try WorkspaceProject.workLinks("http://127.0.0.1:\(port)/work")
        try model.saveProject(project, replacing: nil)
        var shared = WorkspaceProject(name: ru ? "Поддержка" : "Support")

        let original = manager.launchGate
        defer { manager.launchGate = original }
        var attempts: [UUID] = []
        var refuse = true
        let denial = ru ? "Тестовый отказ при запуске" : "Test launch refusal"
        manager.launchGate = { id in
            attempts.append(id)
            if let error = original?(id) { return error }
            return id == b && refuse ? DraftProblem(denial) : nil
        }
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 960, height: 690))
        defer { window.close() }
        try await settle()
        try click(window, .projects)
        try await settle()
        guard let sheet = window.attachedSheet else { throw Failure(reason: "Missing projects") }
        try click(sheet, .newProject)
        try await settle()
        guard let create = sheet.attachedSheet else { throw Failure(reason: "Missing new project editor") }
        try await type(shared.name, into: .projectName, in: create)
        try click(create, .projectAdd("Studio"))
        try await settle()
        try click(create, .projectSave)
        try await settle()
        guard let saved = model.projects.last, saved.name == shared.name, saved.entries.map(\.id) == [.profile(a)] else {
            throw Failure(reason: "New project lost its profile")
        }
        shared = saved
        try escape(sheet)
        try await settle()
        model.showingPalette = true
        try await settle()
        guard let palette = window.attachedSheet else { throw Failure(reason: "Missing command palette") }
        try await type(project.name, into: .paletteSearch, in: palette)
        try press("\r", code: 36, in: palette)
        try await settle()
        guard let sheet = window.attachedSheet, model.projectRuns.last == project.id else {
            throw Failure(reason: "Palette did not select the requested project")
        }
        try click(sheet, .projectEdit)
        try await settle()
        guard let editor = sheet.attachedSheet else { throw Failure(reason: "Missing project editor") }
        try await snapshot(editor, "project-editor")
        try click(editor, .projectSave)
        try await settle()
        try require(model.projects == [project, shared], "Editing changed membership, order or links")
        func wait(_ count: Int) async throws {
            for _ in 0..<300 {
                if attempts.count == count && model.projectRuns.runs[project.id]?.active == false { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure(reason: "Project did not settle after \(attempts.count) attempts")
        }
        try click(sheet, .projectStart)
        try await wait(2)
        try require(model.projectRuns.runs[project.id]?.results[.profile(b)] == .failed(denial), "Lost refusal")
        NSApp.activate(ignoringOtherApps: true)
        sheet.makeKeyAndOrderFront(nil)
        try await snapshot(sheet, "project-retry")
        refuse = false
        try click(sheet, .projectRetry)
        try await wait(3)
        try require(attempts.filter { $0 == a }.count == 1 && attempts.filter { $0 == b }.count == 2,
                    "Retry launched the wrong members")
        try require(model.projectRuns.runs[project.id]?.retry.isEmpty == true, "Failure remained")
        try verifyProjectWindows(model, [a, b])
        model.runProject(shared, retrying: false)
        try require(model.projectRuns.runs[shared.id]?.results[.profile(a)] == .opened && attempts.count == 3,
                    "Shared profile was launched again")
        try await snapshot(sheet, "project-open")
        sheet.makeKeyAndOrderFront(nil)
        try click(sheet, .projectLayout)
        try await settle()
        func capture() async throws -> WorkspaceProject {
            sheet.makeKeyAndOrderFront(nil)
            try click(sheet, .projectCapture)
            try await settle()
            for _ in 0..<40 where model.projectRuns.capture != nil { try await Task.sleep(for: .milliseconds(100)) }
            guard let value = model.projects.first, value.entries.allSatisfy({ $0.placement != nil }) else {
                throw Failure(reason: "Missing saved window position")
            }
            return value
        }
        let savedLayout = try await capture()
        try await snapshot(sheet, "project-layout")
        guard let first = savedLayout.entries.first?.placement else { throw Failure(reason: "No profile window") }
        let smaller = ProjectWindow(frame: .init(x: first.visible.x + 15, y: first.visible.y + 10,
                                                width: 860, height: 600),
                                    on: .init(id: first.display, visible: first.visible))
        manager.restorePlacement(a, smaller)
        try await settle()
        let moved = try await capture()
        try require(moved.entries[0].placement != first, "Window did not move")
        try model.saveProject(savedLayout, replacing: moved)
        model.runProject(savedLayout, retrying: false)
        try await settle()
        let restored = try await capture()
        let expected = first.restored(on: [.init(id: first.display, visible: first.visible)])
        try require(restored.entries[0].placement?.frame == expected, "Project did not restore its saved frame")
        try click(sheet, .projectForget)
        try await settle()
        try require(model.projects == [project, shared], "Forgetting positions changed the project")
        try click(sheet, .projectLayout)
        try await settle()
        try click(sheet, .projectLink)
        try await settle()
        try model.removeProject(shared)
        try require(manager.isRunning(a) && model.projects == [project], "Removing a project affected the other")
        await model.stopProfiles([a,b])
    }

    static func checkStartupProject(_ model: AppModel, password: String) async throws {
        guard let port = UInt16(ProcessInfo.processInfo.environment["LUMEN_TEST_PORT"] ?? ""),
              let url = URL(string: "http://127.0.0.1:\(port)/direct"), let screen = NSScreen.screens.first else {
            throw Failure(reason: "Missing local fixture or display")
        }
        let id = try model.createProfile(name: "Studio", configuration: ProfileConfiguration(startURL: url, matchProxyLocation: false))
        var project = WorkspaceProject(name: "Morning")
        project.add([.profile(id)])
        let bounds = screen.visibleFrame
        let saved = ProjectWindow(frame: .init(x: 11, y: 13, width: 910, height: 610),
                                  on: .init(id: 0, visible: .init(x: 0, y: 0, width: bounds.width, height: bounds.height)))
        project.entries[0].placement = saved
        try model.saveProject(project, replacing: nil)
        try model.setStartupProject(project, enabled: true)
        await model.lock()
        await model.unlock(password: password)
        for _ in 0..<300 {
            if model.projectRuns.runs[project.id]?.results[.profile(id)] == .opened { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(model.isRunning(id), "Unlock did not launch the project")
        try verifyProjectWindows(model, [id])
        model.captureProjectWindows(project)
        for _ in 0..<40 where model.projectRuns.capture != nil { try await Task.sleep(for: .milliseconds(100)) }
        guard let actual = model.projects.first, let placement = actual.entries.first?.placement else {
            throw Failure(reason: "Unlock lost layout")
        }
        try require(placement.display != 0 && placement.frame == saved.restored(on: [.init(id: placement.display, visible: placement.visible)]),
                    "Unlock did not apply the saved layout")
        let previous = model.settings.startup
        defer { model.settings.startup = previous }
        model.settings.startup = .reopenProfiles
        let otherURL = url.deletingLastPathComponent().appendingPathComponent("retry")
        let other = try model.createProfile(name: "Other", configuration: ProfileConfiguration(startURL: otherURL, matchProxyLocation: false))
        await model.launch(other)
        guard let manager = model.manager, await manager.waitForWindow(other, seconds: 30) else {
            throw Failure(reason: "Missing independent window")
        }
        try await settle()
        try verifyProjectWindows(model, [id, other])
        let prior = [id, other].compactMap { manager.processIdentifier(of: $0) }
        await model.lock(forQuit: true)
        await model.unlock(password: password)
        for _ in 0..<400 {
            if model.launchSelection?.states[id] == .opened && model.launchSelection?.states[other] == .opened { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(model.launchSelection?.states[id] == .opened && model.launchSelection?.states[other] == .opened,
                    "Project and ordinary reopen did not share one queue")
        try verifyProjectWindows(model, [id, other])
        let reopened = [id, other].compactMap { model.manager?.processIdentifier(of: $0) }
        try require(prior.count == 2 && Set(reopened).count == 2 && Set(prior).isDisjoint(with: reopened)
                    && model.launchSelection?.ids.count == 2, "Reopen did not produce exactly two new profile processes")
        // A visible window precedes its first navigation. Let the loopback pages finish before locking.
        try await Task.sleep(for: .seconds(2))
        model.settings.startup = .profilesWindow
        try model.setStartupProject(actual, enabled: false)
        await model.lock()
        await model.unlock(password: password)
        try await settle()
        try require(model.deviceSettings.startupProjectID == nil && !model.isRunning(id), "Disabled startup launched a profile")
    }
}
#endif
