#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    static func checkGuide(_ model: AppModel, recoveryOnly: Bool = false) async throws {
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 960, height: 690))
        defer { window.close() }
        // The guide, palette and editor replace one another after dismissal.
        // Wait for the requested control, including when the previous sheet
        // is still attached or the next one is waiting for its animation.
        func sheet(with key: Key) async throws -> NSWindow {
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                if let sheet = window.attachedSheet, find(key, in: sheet.contentView) != nil { return sheet }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            throw Failure(reason: "Guide did not present \(key)")
        }
        try await settle()
        if recoveryOnly {
            guard let repository = model.repository else { throw Failure(reason: "No guide fixture") }
            let base = repository.vault.root.deletingLastPathComponent()
            let a = base.appendingPathComponent("Original"), b = base.appendingPathComponent("Other")
            for folder in [a, b] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
            var settings = ProfileConfiguration(matchProxyLocation: false)
            settings.notes = "First version"
            let id = try model.createProfile(name: "Studio", configuration: settings)
            let url = URL(string: "https://example.invalid/guide")!
            try repository.saveOpenTabs(OpenTabs(windows: [.init(tabs: [url], selected: 0)]), for: id)
            let problem = await model.createRestorePoint(id, name: "Tabs")
            guard problem == nil, let point = model.restorePoints(for: id).first else {
                throw Failure(reason: "No guide restore point")
            }
            model.setSyncFolder(a)
            await model.syncNow()
            guard let original = model.lastSyncStatus, original.issue == nil else {
                throw Failure(reason: "Initial guide exchange failed")
            }
            func problems(_ key: Key) async throws -> NSWindow {
                model.showingPalette = true
                try await settle()
                let palette = try await sheet(with: .paletteSearch)
                try await type(L("guide.problems"), into: .paletteSearch, in: palette)
                try press("\r", code: 36, in: palette)
                try await settle()
                return try await sheet(with: key)
            }
            let file = repository.directory(for: id).appendingPathComponent("config.bin")
            let damage = Data("unreadable test settings".utf8)
            try damage.write(to: file, options: .atomic)
            model.refresh()
            try require(model.details[id] == nil, "Test profile should be unreadable")
            let help = try await problems(.guideIssue(id))
            try await snapshot(help, "guide-recovery")
            try click(help, .guideIssue(id))
            let points = try await sheet(with: .restore(point.id))
            try await snapshot(points, "guide-points")
            try click(points, .closePoints)
            try await settle()
            let again = try await problems(.guideRecoverySync(id))
            try click(again, .guideRecoverySync(id))
            let sync = try await sheet(with: .sync)
            try await snapshot(sync, "guide-before-repair")
            try require(try Data(contentsOf: file) == damage && model.lastSyncStatus == original &&
                        model.restorePoints(for: id).count == 1 && !model.isRunning(id),
                        "Opening guidance changed the profile or ran a sync")
            try await pressSync(sync, model: model, twice: false)
            try require(try repository.loadConfiguration(id).notes == "First version" && model.details[id] != nil,
                        "Explicit sync did not restore settings")
            let kept = try FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("config.bin.unreadable") }
            try require(try kept.count == 1 && Data(contentsOf: kept[0]) == damage, "Unreadable original was lost")
            model.errorMessage = nil
            try await settle()
            try click(sync, .closeSync)
            try await settle()

            // Two independent destinations, with different settings and no
            // shared comparison history on returning to the first one.
            model.setSyncFolder(b)
            settings.notes = "Second version"
            try model.updateProfile(id, name: "Studio", configuration: settings)
            await model.syncNow()
            model.setSyncFolder(a)
            await model.syncNow()
            guard let conflict = model.lastSyncStatus, conflict.issue == .conflicts else {
                throw Failure(reason: "Expected a real settings conflict")
            }
            let warning = try await problems(.guideSyncIssue)
            try await snapshot(warning, "guide-conflict")
            try click(warning, .guideSyncIssue)
            let detail = try await sheet(with: .sync)
            try await snapshot(detail, "guide-conflict-detail")
            try require(model.lastSyncStatus == conflict, "Opening a conflict started another exchange")
            try click(detail, .closeSync)
            try await settle()
            let live = try await problems(.guideSyncIssue)
            await model.syncNow()
            try await settle()
            try require(model.lastSyncStatus?.issue == nil && find(.guideSyncIssue, in: live.contentView) == nil,
                        "Resolved warning remained in the open guide")
            try require(try repository.loadConfiguration(id).notes == "Second version" &&
                        repository.keptSettings(for: id).contains { $0.configuration?.notes == "First version" },
                        "A note was lost")
            try await snapshot(live, "guide-resolved")
            try escape(live)
            return
        }
        try click(window, .guide)
        try await settle()
        let guide = try await sheet(with: .guideCreate)
        try await snapshot(guide, "guide-first")
        for page in ["organize", "sync", "help"] {
            try click(guide, .guidePage(page))
            try await settle()
            try await snapshot(guide, "guide-empty-" + page)
        }
        try escape(guide)
        try await settle()
        try require(window.attachedSheet == nil && model.profiles.isEmpty, "Dismissing the guide changed the empty list")
        try click(window, .guide)
        try await settle()
        try await click(sheet(with: .guideCreate), .guideCreate)
        try await settle()
        try await click(sheet(with: .cancelEditor), .cancelEditor)
        try await settle()
        try require(window.attachedSheet == nil && model.profiles.isEmpty, "Cancelled creation changed the list")

        var config = ProfileConfiguration(matchProxyLocation: false)
        let proxy = ProxySettings(kind: .socks5, host: "proxy.example.invalid", port: 8080)
        config.proxy = proxy
        let id = try model.createProfile(name: "Studio", configuration: config)
        model.reportProxyProblem(of: id, proxy: proxy, diagnosis: ProxyDiagnosis(verdict: .hostNotFound), notStarted: true)
        model.showingPalette = true
        try await settle()
        let palette = try await sheet(with: .paletteSearch)
        try await type(L("guide.problems"), into: .paletteSearch, in: palette)
        try press("\r", code: 36, in: palette)
        try await settle()
        let help = try await sheet(with: .guideIssue(id))
        try await snapshot(help, "guide-help")
        try click(help, .guideIssue(id))
        try await settle()
        let editor = try await sheet(with: .connectionField)
        try require(find(.connectionField, in: editor.contentView)?.visibleRect.isEmpty == false, "Connection section was hidden")
        try click(editor, .cancelEditor)
        try await settle()
        try require(!model.isRunning(id) && model.proxyProblems.count == 1, "Review launched or dismissed an issue")
    }
}
#endif
