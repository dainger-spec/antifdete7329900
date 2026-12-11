#if DEBUG
import AppKit
import BrowserCore
import Combine
import SwiftUI

/// Local integration fixture for scripts/check_settings_flow.sh. Each phase runs
/// in a fresh process. Events stay inside the test process.
@MainActor
enum SettingsFlowCheck {
    struct Failure: Error { let reason: String }
    private static let password = "settings-fixture"

    static func start() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Task {
            do {
                try await run()
                print("SETTINGS PASS")
                exit(0)
            } catch {
                print("SETTINGS FAIL \(error)")
                exit(1)
            }
        }
        NSApp.run()
        exit(1)
    }

    static func require(_ condition: Bool, _ reason: String) throws {
        if !condition { throw Failure(reason: reason) }
    }

    /// Exercise the actual lock → setup transition and follow the displayed rename order
    /// in an empty fixture. Never exercise Touch ID or open Finder in this check.
    private static func checkSetAside(root: URL, base: URL) async throws {
        let fm = FileManager.default
        try require(!TouchIDUnlock.buildCanKeepKey && !fm.fileExists(atPath: root.path), "Requires a fresh fixture without a keychain entitlement")
        let previous = try MasterVault.create(in: root, password: password, iterations: 1_000)
        let model = AppModel()
        model.welcomeFinished = true
        try require(model.phase == .locked && model.movedAsideVault == nil, "Expected an existing locked vault")
        let window = host(RootView().environmentObject(model).environment(\.lumenStillFrame, true),
                          size: CGSize(width: 840, height: 760))
        defer { window.orderOut(nil) }
        try await settle()
        // AppKit can order a newly hosted window out on startup. It must be
        // visible to receive the in-process mouse events used in this check.
        window.setFrameOrigin(NSPoint(x: -5000, y: 0))
        window.orderFrontRegardless()
        try await settle()
        for key in ["common.cancel", "unlock.reset.confirm"] {
            try click(window, .setAsideVault)
            try await settle()
            guard let prompt = window.attachedSheet,
                  let action = descendants(prompt.contentView).compactMap({ $0 as? NSButton })
                    .first(where: { $0.title == L(key) && $0.isEnabled }) else {
                throw Failure(reason: "Missing vault confirmation button for \(key)")
            }
            try require(model.phase == .locked && MasterVault.exists(in: root), "Vault moved before confirmation")
            if key == "common.cancel" { try await snapshot(prompt, "set-aside-confirm") }
            action.performClick(nil)
            try await settle()
            if key == "common.cancel" {
                let kept = try MasterVault.unlock(in: root, password: password)
                try require(model.phase == .locked && model.movedAsideVault == nil && kept.vaultID == previous.vaultID,
                            "Cancelling changed the original vault")
            }
        }
        guard model.phase == .setup, let backup = model.movedAsideVault else {
            throw Failure(reason: "Missing setup after setting aside the vault")
        }
        let lines = model.returnInstructions(for: backup).components(separatedBy: "\n")
        try require(lines.count == 3 && lines[1].hasSuffix(backup.lastPathComponent)
                    && lines[2].contains(root.lastPathComponent), "Incorrect previous path or return name")
        try await snapshot(window, "set-aside")
        let previousHandler = SystemOpen.standIn
        var revealed: [URL] = []
        SystemOpen.standIn = { purpose, url in
            guard purpose == .revealInFinder else { return false }
            revealed.append(url)
            return true
        }
        defer { SystemOpen.standIn = previousHandler }
        guard let target = find(.revealPreviousVault, in: window.contentView) else { throw Failure(reason: "Missing Finder link") }
        target.scrollToVisible(target.bounds.insetBy(dx: 0, dy: -40))
        try await settle()
        try require(window.isVisible, "The setup window must receive the test click")
        let count = SystemOpen.requests.count
        try click(window, .revealPreviousVault)
        for _ in 0..<40 where revealed.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        try require(SystemOpen.requests.count == count + 1, "Expected one Finder request from the setup link")
        try require(revealed == [backup], "Finder should select only the folder just set aside")

        let fresh = try MasterVault.create(in: root, password: "replacement-fixture", iterations: 1_000)
        let kept = base.appendingPathComponent("New vault kept separately", isDirectory: true)
        try fm.moveItem(at: root, to: kept)
        try fm.moveItem(at: backup, to: root)
        let oldID = try MasterVault.unlock(in: root, password: password).vaultID
        let newID = try MasterVault.unlock(in: kept, password: "replacement-fixture").vaultID
        try require(oldID == previous.vaultID && newID == fresh.vaultID && oldID != newID, "Vault identities changed")
    }

    private static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = AppEnvironment.vaultDirectory
        let base = root.deletingLastPathComponent()
        let fm = FileManager.default
        guard Bundle.main.bundleIdentifier == "io.lumenbrowser.SettingsCheck",
              Bundle.main.object(forInfoDictionaryKey: "PBAccountServerURL") == nil,
              env["PB_ACCOUNT_SERVER_URL"] == nil, env["PRIVACYBROWSER_VAULT_DIR"] != nil,
              base.lastPathComponent.hasPrefix("lumen-settings-"),
              let phase = env["LUMEN_SETTINGS_PHASE"],
              root.lastPathComponent == "vault" || (phase == "set-aside" &&
                ["PrivacyBrowser", "Lumen Local Preview", "Архив 25%"].contains(root.lastPathComponent)) else {
            throw Failure(reason: "Use scripts/check_settings_flow.sh with a dedicated debug build")
        }
        if phase == "set-aside" { return try await checkSetAside(root: root, base: base) }
        if phase == "account-http" {
            try await checkLocalAccount(root: root, base: base, password: password)
            return
        }
        if phase == "restore-space" { return try await checkRestoreSpace(root: root, volume: base) }
        if phase == "vm-templates-live" {
            // The caller stages a disposable, independent base in this fixture.
            // Never point a running test at an existing machine library.
            try require(!fm.fileExists(atPath: root.path), "Fixture already exists")
            let staged = base.appendingPathComponent("VirtualMachines", isDirectory: true)
            try require(staged.resolvingSymlinksInPath() == staged.standardizedFileURL,
                        "Use a physical fixture directory")
            _ = try MasterVault.create(in: root, password: password, iterations: 1_000)
            try fm.moveItem(at: staged, to: VMLibrary(vaultDirectory: root).root)
        }
        if phase == "pptp-register" { return try checkPPTPRegistration() }
        if phase == "pptp-live" { return try await checkPPTPLive() }
        if phase == "vm-openvpn" {
            try require(!fm.fileExists(atPath: root.path), "Fixture already exists")
            let staged = base.appendingPathComponent("VirtualMachines", isDirectory: true)
            try require(staged.resolvingSymlinksInPath() == staged.standardizedFileURL,
                        "Use a physical fixture directory")
            let vault = try MasterVault.create(in: root, password: password, iterations: 1_000)
            try fm.moveItem(at: staged, to: VMLibrary(vaultDirectory: root).root)
            try await checkVMOpenVPN(vault: vault, base: base)
            return
        }
        if phase == "vm-storage-display" {
            try require(!fm.fileExists(atPath: root.path), "Fixture already exists")
            let vault = try MasterVault.create(in: root, password: password, iterations: 1_000)
            let (center, problem) = try await VMCenter.checkStorageDisplay(vault: vault)
            let window = host(VMStorageView(center: center), size: CGSize(width: 560, height: 540))
            defer { window.close() }
            try await snapshot(window, "storage")
            let note = host(VMNote(problem, storage: {}, expanded: true).padding()
                .frame(width: 460, height: 150, alignment: .leading).background(Theme.raised),
                            size: CGSize(width: 460, height: 150))
            defer { note.close() }
            try await snapshot(note, "save-space")
            return
        }
        if phase == "vm-save-timeout" || phase == "vm-save-late" {
            try require(!fm.fileExists(atPath: root.path), "Fixture already exists")
            let vault = try MasterVault.create(in: root, password: password, iterations: 1_000)
            try await VMCenter.checkSaveTimeout(vault: vault, base: base, lateSave: phase == "vm-save-late")
            return
        }
        if phase == "recovery" { return try await checkRecovery(root: root, base: base) }
        let original = base.appendingPathComponent("Original", isDirectory: true)
        let moved = base.appendingPathComponent("Moved", isDirectory: true)
        let other = base.appendingPathComponent("Other", isDirectory: true)
        let marker = base.appendingPathComponent("last-success")
        if ["project-selection", "project-editing", "sidebar-short", "project-search", "file-retry", "settings-search", "proxy-filters", "proxy-retry", "proxy-timing", "create", "editor", "launch", "queue", "queue-lock", "guide", "guide-recovery", "many", "review-sheets", "vm-templates", "project-startup", "projects", "late", "account-late", "notices", "points-limit", "points", "pins", "collections", "support", "issues", "tags", "rename", "templates"].contains(phase) {
            try require(!fm.fileExists(atPath: root.path), "Fixture already exists")
            _ = try MasterVault.create(in: root, password: password, iterations: 1_000)
        }
        if phase == "account-late" {
            let vault = try MasterVault.unlock(in: root, password: password)
            try DeviceSettings(syncTarget: .account).save(to: vault)
        }
        if phase == "warnings" {
            // Presentation only. No account is connected or contacted.
            let vault = try MasterVault.unlock(in: root, password: password)
            var settings = try DeviceSettings.load(from: vault)
            settings.syncTarget = .account
            var partial = DeviceSettings.SyncStatus(error: "")
            partial.error = nil
            partial.deferred = 3
            partial.overQuota = 2
            partial.tooLarge = 1
            partial.conflicts = 1
            partial.settingsToReview = 1
            settings.recordSync(partial, for: .account)
            try settings.save(to: vault)
        }
        let account = ["warnings", "account-late"].contains(phase) ? LicenseModel(preview: AccountRecord(), state: nil) : nil
        let model = AppModel(accountModel: account)
        if phase == "file-retry" {
            try await checkFileRetry(model, password: password, base: base)
            await model.lock()
            return
        }
        await model.unlock(password: password)
        guard let repository = model.repository else { throw Failure(reason: "Cannot open fixture") }
        defer { NSApp.windows.forEach { $0.orderOut(nil) } }

        switch phase {
        case "templates-inspect":
            // Read an existing fixture without a normal settings save. An older
            // reader can now check protection immediately after unlock.
            try require(try model.profileTemplates().count == 1, "Expected one saved template")
        case "templates", "templates-reopen":
            try await checkTemplates(model, repository: repository, reopened: phase == "templates-reopen")
        case "rename", "rename-reopen":
            try await checkRename(model, repository: repository, reopened: phase == "rename-reopen")
        case "tags":
            try await checkTags(model, repository: repository)
        case "issues":
            try await checkIssues(model, repository: repository)
        case "archive-copies":
            try await checkArchiveCopies(model, repository: repository)
        case "support":
            try await checkSupport(model)
        case "collections", "collections-reopen":
            try await checkCollections(model, repository: repository, reopened: phase == "collections-reopen")
        case "pins", "pins-reopen":
            try await checkPins(model, repository: repository, reopened: phase == "pins-reopen")
        case "notices":
            try await checkUpdateNotices(model)
        case "points-limit":
            let id = try model.createProfile(name: "Studio", configuration: ProfileConfiguration(matchProxyLocation: false))
            try await checkPointLimit(model, repository: repository, id: id)
        case "points":
            try await checkRestorePoints(model, repository: repository)
        case "late":
            try await checkLateSync(model, repository: repository, base: base)
        case "account-late":
            try await checkAccountReplies(model, repository: repository, base: base)
        case "late-reopen":
            try checkReopenedDestination(model, repository: repository, base: base)
        case "settings-search":
            try await checkSettingsSearch(model)
        case "proxy-retry", "proxy-reopen":
            try await checkProxyRetry(model, reopening: phase == "proxy-reopen")
        case "proxy-timing":
            try await checkProxyTiming(model, base: base)
        case "proxy-filters":
            try await checkProxyFilters(model)
        case "many":
            try await checkManyWindows(model)
        case "review-sheets":
            try await checkReviewSheets(model, repository: repository)
        case "vm-space-reopen":
            do { try await checkMachineSpace(model, reopening: true) }
            catch { await model.lock(); throw error }
        case "vm-templates-live":
            do { try await checkLiveMachineTemplate(model) }
            catch { await model.lock(); throw error }
        case "vm-templates":
            try await checkMachineTemplates(repository)
        case "guide", "guide-recovery":
            try await checkGuide(model, recoveryOnly: phase == "guide-recovery")
        case "project-selection", "project-selection-reopen":
            try await checkProjectSelection(model, repository: repository, reopened: phase == "project-selection-reopen")
        case "project-editing", "project-editing-reopen":
            try await checkProjectEditing(model, repository: repository, reopened: phase == "project-editing-reopen")
        case "sidebar-short":
            try await checkShortSidebar(model)
        case "project-search":
            try await checkProjectSearch(model)
        case "project-startup":
            try await checkStartupProject(model, password: password)
        case "projects":
            try await checkProjects(model)
        case "queue-lock":
            try await checkLockDuringQueue(model, password: password)
        case "queue":
            try await checkLaunchQueue(model, base: base)
        case "launch":
            try await checkCreation(model, repository: repository)
        case "editor":
            try await checkEditor(model, repository: repository)
        case "create":
            let id = try model.createProfile(name: "Amber", configuration: ProfileConfiguration(matchProxyLocation: false))
            try await filters(model, id: id, repository: repository)
            try fm.createDirectory(at: original, withIntermediateDirectories: false)
            model.setSyncFolder(original)
            let window = settings(model)
            try await snapshot(window, "before")
            try await pressSync(window, model: model, twice: false)
            guard let success = model.lastSyncStatus?.lastSuccess, model.lastSyncStatus?.issue == nil else {
                throw Failure(reason: "Initial folder sync did not finish")
            }
            try await snapshot(window, "success")
            // The vault serializes dates as ISO 8601 with whole-second precision.
            try String(Int(success.timeIntervalSince1970)).write(to: marker, atomically: true, encoding: .utf8)
            try fm.moveItem(at: original, to: moved)
            // Break one synthetic object for a single attempt, then put its
            // original bytes back. This also forces macOS to resolve the rename.
            guard let object = try fm.contentsOfDirectory(at: moved, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension == "json" }) else { throw Failure(reason: "No synced object") }
            let data = try Data(contentsOf: object)
            try Data("interrupted".utf8).write(to: object, options: .atomic)
            defer { try? data.write(to: object, options: .atomic) }
            await model.syncNow()
            try require(model.lastSyncStatus?.issue == .failed && model.lastSyncStatus?.lastSuccess == success,
                        "A failed sync after a rename must retain the last successful date")
            try await snapshot(window, "failed")
            window.close()
        case "retry", "reopen":
            guard case .folder(_, let path) = model.syncTarget,
                  URL(fileURLWithPath: path).resolvingSymlinksInPath().path == moved.resolvingSymlinksInPath().path,
                  let status = model.lastSyncStatus, let success = status.lastSuccess,
                  let previous = Double(try String(contentsOf: marker, encoding: .utf8)) else {
                throw Failure(reason: "Reopened without the moved folder or its history")
            }
            let window = settings(model)
            try await snapshot(window, phase)
            if phase == "retry" {
                try require(status.issue == .failed && status.error == L("sync.error.invalidFolderFile") &&
                            success.timeIntervalSince1970 == previous,
                            "Relaunch lost the failed attempt or its previous success")
                try await pressSync(window, model: model, twice: true)
                try require(model.lastSyncStatus?.issue == nil, "Retry did not clear the error")
                try await snapshot(window, "recovered")
                // Select the rightmost segment (Own Server), leaving it unsaved.
                try click(window, .destinations, fraction: 0.88)
                try await snapshot(window, "unsaved")
                try require(find(.sync, in: window.contentView) == nil, "Offered a sync to the previous folder")
            } else {
                let config = status.copies?[ProfileSyncFile.config.rawValue]
                try require(status.issue == nil && success.timeIntervalSince1970 > previous &&
                            config?.local == 1 && config?.confirmed == 1, "Recovered sync did not persist")
                try fm.createDirectory(at: other, withIntermediateDirectories: false)
                model.setSyncFolder(other)
                try require(model.lastSyncStatus == nil, "A different folder inherited history")
                try await snapshot(window, "different")
            }
            window.close()
        case "warnings":
            guard let status = model.lastSyncStatus, status.issue == .quota else {
                throw Failure(reason: "Combined warnings lost their status")
            }
            let text = SyncSettingsView.statusText(status, at: Date())
            for (key, count) in [("sync.status.deferred", 3), ("sync.status.overQuota", 2),
                                 ("sync.status.tooLarge", 1), ("sync.status.conflicts", 1), ("sync.status.review", 1)] {
                try require(text.contains(String(format: L(key), count)), "Missing warning \(key)")
            }
            let window = settings(model)
            try await snapshot(window, "warnings")
            try require(model.currentSyncLine == .accountNeeded && find(.sync, in: window.contentView) == nil,
                        "Signed-out account still offers a sync")
            try click(window, .account)
            try await snapshot(window, "account")
            try require(SettingsView.lastSection == .account && find(.account, in: window.contentView) == nil,
                        "Account action did not open the requested section")
            window.close()
            let sheet = host(SyncSettingsView().environmentObject(model), size: CGSize(width: 620, height: 640))
            try await snapshot(sheet, "warnings-sheet")
            sheet.close()
        default:
            throw Failure(reason: "Unknown phase")
        }
        await model.lock()
    }

    // Follow actual controls in both languages. Markers exist only in the
    // fixture, take no input, and let the test inspect the rows SwiftUI drew.
    enum Key: Equatable {
        case unlockProblem, unlockSubmit, setAsideVault, revealPreviousVault
        case importProblem(String), importOpen, importConfirm
        case sync, closeSync, account, destinations, filter(ProfileFilter), row(UUID)
        case issue(UUID), connectionField
        case templates, newTemplate, templateName, templateField(String), saveTemplate, applyTemplate, backTemplates
        case templateItem(UUID), renameTemplate(UUID), deleteTemplate(UUID)
        case editorTags, saveEditor, keepCurrentTags, keepDraftTags
        case settingsSearch, clearSettingsSearch, settingMatch(String)
        case proxyDraftName, proxyDraftAddress, proxyDraftCheck, proxyDraftSave, proxyDraftCancel
        case proxyDraftPending, proxyDraftResult(Bool), proxyDraftError, proxyDraftRotatingExit(Bool)
        case machineProxy, proxySearch, resetProxyFilter, removeSelectedProxies
        case machineMenu, machineSave, machineStart(UUID)
        case machineTemplateName, machineTemplateSave, machineTemplateUse, machineTemplateRemove
        case guide, guideCreate, guidePage(String), guideIssue(UUID), guideSyncIssue, guideRecoverySync(UUID)
        case profileCheck(UUID), profileMenu, projectDelete, newProject, projectName, projectAdd(String), projectLink
        case sidebarLock, sidebarSettings, sidebarScroll, headerNew
        case projects, projectRow(UUID), projectLayout, projectCapture, projectForget, projectStart, projectRetry, projectEdit, projectSave
        case launchDetails, launchFailure(UUID), stopWaiting, resumeWaiting, retryLaunches
        case moveTags, addTags, retryTags, undoTags, tagDetails, resetEmptyTag, renameName, renameTag, resumeRename, renameProblem
        case copyReport, copyRefused, refreshReport, reportText(String)
        case reviewArchives, archiveCount(Int), archiveUnknown(Int)
        case archiveRecheck(UUID), archiveMatched, archiveBusy, archiveChanged
        case stopDetails, dismissStops, stopFailure(UUID)
        case newCollection, editCollection, collectionName, collectionQuery, collectionTags, saveCollection
        case findField, paletteSearch, paletteRow(String), foundField(String), column(String)
        case firstProfile, search, createAndLaunch, startAddress, cancelEditor, searchEngine, openChoice
        case launch(UUID), inspectorLaunch(UUID), selected(UUID)
        case points(UUID), restore(UUID), removePoint(UUID), previousPoint(UUID), returnPrevious(UUID), restoreError(String), restoreDone, closePoints
    }
    private static let checking = CommandLine.arguments.contains("--check-settings-flow")

    @ViewBuilder static func mark(_ key: Key, action: (() -> Void)? = nil) -> some View {
        if checking { Marker(key: key, action: action).allowsHitTesting(false).accessibilityHidden(true) }
    }

    private struct Marker: NSViewRepresentable {
        let key: Key
        let action: (() -> Void)?
        final class Anchor: NSView {
            var key: Key?
            var action: (() -> Void)?
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
        func makeNSView(context: Context) -> Anchor { Anchor() }
        func updateNSView(_ view: Anchor, context: Context) {
            view.key = key
            view.action = action
        }
    }

    static func invoke(_ key: Key, in window: NSWindow) throws {
        guard let action = (find(key, in: window.contentView) as? Marker.Anchor)?.action else {
            throw Failure(reason: "Missing action for \(key)")
        }
        action()
    }

    static func descendants(_ view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap { descendants($0) }
    }

    static func find(_ key: Key, in view: NSView?) -> NSView? {
        guard let view, !view.isHidden else { return nil }
        if let anchor = view as? Marker.Anchor, anchor.key == key { return anchor }
        for child in view.subviews {
            if let match = find(key, in: child) { return match }
        }
        return nil
    }

    private static func displayedReport(in view: NSView?) -> String? {
        guard let view, !view.isHidden else { return nil }
        if let anchor = view as? Marker.Anchor, case .reportText(let value) = anchor.key { return value }
        return view.subviews.lazy.compactMap { displayedReport(in: $0) }.first
    }

    private static func checkArchiveCopies(_ model: AppModel, repository: ProfileRepository) async throws {
        let list = ArchiveStagingReview.inspect(repository)
        guard list.copies.count == 2, let copy = list.copies.first, let other = list.copies.last,
              copy.profile == other.profile, copy.id != other.id else { throw Failure(reason: "Missing interrupted saves") }
        let window = host(SettingsView(section: .diagnostics).environmentObject(model), size: SettingsView.size)
        defer { window.close() }
        func reveal(_ key: Key) async throws {
            for _ in 0..<50 {
                if let view = find(key, in: window.contentView) {
                    view.scrollToVisible(view.bounds.insetBy(dx: 0, dy: -60))
                    try await settle()
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure(reason: "No review control for \(key)")
        }
        func press(_ key: Key) async throws {
            try await reveal(key)
            try click(window, key)
        }
        try await press(.reviewArchives)
        try await reveal(.archiveCount(2))
        guard let report = displayedReport(in: window.contentView), !report.contains(copy.id.uuidString.prefix(8)) else {
            throw Failure(reason: "Missing report or private copy ID included")
        }
        let folder = repository.directory(for: copy.profile)
        do {
            guard let claim = try SafariHomeAccess.claim(folder) else { throw Failure(reason: "Cannot lock fixture") }
            defer { withExtendedLifetime(claim) {} }
            try await press(.archiveRecheck(copy.id))
            try await reveal(.archiveBusy)
            try await snapshot(window, "busy")
        }
        try await press(.archiveRecheck(copy.id))
        try await reveal(.archiveMatched)
        try await snapshot(window, "matched")
        // Simulate the selected file moving while the list is still on screen.
        let file = folder.appendingPathComponent(".safarihome.pbsa.\(copy.id.uuidString).tmp")
        try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("fixture-kept"))
        try await press(.archiveRecheck(copy.id))
        try await reveal(.archiveChanged)
        try require(find(.archiveMatched, in: window.contentView) == nil, "Stale success still visible")
        try await snapshot(window, "changed")
        try await press(.archiveRecheck(other.id))
        try await reveal(.archiveMatched)
        try await press(.reviewArchives)
        try await reveal(.archiveCount(1))
        try require(find(.archiveMatched, in: window.contentView) == nil &&
                    find(.archiveRecheck(copy.id), in: window.contentView) == nil, "Refresh retained a stale result")
        try await reveal(.archiveUnknown(1))
        try require(displayedReport(in: window.contentView) == report, "Review changed the support report")
        try await snapshot(window, "refreshed")
    }

    private static func checkSupport(_ model: AppModel) async throws {
        let marker = "fixture-private-419"
        let address = "https://example.invalid/" + marker
        let path = "/Users/" + marker + "/Documents"
        try require(!Diagnostics.describe(.failed(address + " " + path)).contains(marker), "Raw failure reached report")
        var config = ProfileConfiguration(matchProxyLocation: false)
        config.startURL = URL(string: address)
        config.notes = path + " " + marker + "@example.invalid"
        config.tags = [marker]
        let profile = try model.createProfile(name: marker, configuration: config)
        guard let folder = model.repository?.directory(for: profile) else { throw Failure(reason: "Missing fixture") }
        let candidate = folder.appendingPathComponent(".webdata.pbsa.\(UUID()).tmp")
        try Data(marker.utf8).write(to: candidate)
        let unfinished = folder.appendingPathComponent(".seal-\(UUID())")
        try FileManager.default.createDirectory(at: unfinished, withIntermediateDirectories: false)

        // A private pasteboard keeps the person's real clipboard untouched.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("before", forType: .string)
        var opened = false
        let command = ProfileListView.supportCommand(model: model) { opened = true }
        command.run()
        try require(opened && model.settingsSection == .diagnostics, "Palette did not request Diagnostics")
        var refuse = false
        let settings = SettingsView(section: .sync, writeReport: { text in
            !refuse && SettingsView.copyReport(text, to: board)
        })
        let window = host(settings.environmentObject(model), size: SettingsView.size)
        defer { window.close() }
        func waitForReport(_ count: Int) async throws -> String {
            for _ in 0..<50 {
                if let text = displayedReport(in: window.contentView), text.contains("profiles: \(count),") {
                    try require(!text.contains(marker), "Private fixture text reached report")
                    return text
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure(reason: "Missing report preview")
        }
        let first = try await waitForReport(1)
        try await snapshot(window, "support")
        try require(board.string(forType: .string) == "before", "Preview wrote to the clipboard")
        _ = try model.createProfile(name: "Another", configuration: config)
        try click(window, .copyReport)
        try await settle()
        try require(board.string(forType: .string) == first, "Copy differed from visible preview")
        try click(window, .refreshReport)
        let next = try await waitForReport(2)
        try require(board.string(forType: .string) == first, "Refresh changed clipboard")
        try click(window, .copyReport)
        try await settle()
        try require(board.string(forType: .string) == next, "Copy used stale preview")
        refuse = true
        try click(window, .copyReport)
        try await settle()
        try require(find(.copyRefused, in: window.contentView) != nil &&
                    displayedReport(in: window.contentView) == next, "Refusal hid the report or the manual copy hint")
        try await snapshot(window, "support-refused")
        refuse = false
        board.clearContents()
        try click(window, .copyReport)
        try await settle()
        try require(find(.copyRefused, in: window.contentView) == nil &&
                    board.string(forType: .string) == next, "Retry left an error or copied another report")
        func review(_ count: Int) async throws {
            if let button = find(.reviewArchives, in: window.contentView) { button.scrollToVisible(button.bounds) }
            try await settle()
            try click(window, .reviewArchives)
            for _ in 0..<40 {
                if let result = find(.archiveCount(count), in: window.contentView) {
                    result.scrollToVisible(result.bounds.insetBy(dx: 0, dy: -100))
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure(reason: "Missing local archive count")
        }
        try await review(1)
        try require(find(.archiveUnknown(1), in: window.contentView) != nil, "Missing uncertain save result")
        try await snapshot(window, "support-archives")
        let retained = try Data(contentsOf: candidate)
        try require(retained == Data(marker.utf8) && board.string(forType: .string) == next
                    && displayedReport(in: window.contentView) == next, "Review touched a file or support text")
        try FileManager.default.moveItem(at: candidate, to: folder.appendingPathComponent("fixture-kept"))
        try await review(0)
        try require(find(.archiveUnknown(1), in: window.contentView) != nil, "Save record hidden without a temporary file")
        try require(FileManager.default.fileExists(atPath: unfinished.path), "Review removed a save record")
    }

    private static func filters(_ model: AppModel, id: UUID, repository: ProfileRepository) async throws {
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 1170, height: 770))
        defer { window.close() }
        try await settle()
        try click(window, .filter(.direct))
        try await snapshot(window, "direct")
        try require(find(.row(id), in: window.contentView) != nil, "Unexpected visible rows at direct")
        var config = try repository.loadConfiguration(id)
        func detail(_ configuration: ProfileConfiguration?) -> String {
            ProfileEditorForm.versionDetail(KeptSettings(file: "fixture", origin: .unknown, device: nil,
                                                        keptAt: Date(), configuration: configuration))
        }
        try require(detail(config).hasSuffix(L("editor.versions.direct")), "Wrong direct label in saved settings")
        try require(detail(nil) == L("editor.versions.unreadable"), "Unreadable version appeared usable")
        var other = config
        other.proxy = ProxySettings(kind: .socks5, host: "2001:db8::1", port: 8080)
        try require(detail(other).hasSuffix(String(format: L("editor.versions.proxy"), "[2001:db8::1]:8080")),
                    "Wrong proxy label in saved settings")
        config.checkPrivateRelayAtLaunch = true
        try require(detail(config).hasSuffix(L("editor.proxy.mode.privateRelay")), "Wrong iPR label in saved settings")
        try model.updateProfile(id, name: "Amber", configuration: config)
        try require(model.details[id]?.checksPrivateRelay == true, "List cache missed the relay edit")
        try await snapshot(window, "direct-empty")
        try require(find(.row(id), in: window.contentView) == nil, "Unexpected visible rows at direct-empty")
        try click(window, .filter(.privateRelay))
        try await snapshot(window, "relay")
        try require(find(.row(id), in: window.contentView) != nil, "Unexpected visible rows at relay")
        config.checkPrivateRelayAtLaunch = false
        try model.updateProfile(id, name: "Amber", configuration: config)
        try require(model.details[id]?.checksPrivateRelay == false, "List cache missed the direct edit")
        try await snapshot(window, "relay-empty")
        try require(find(.row(id), in: window.contentView) == nil, "Unexpected visible rows at relay-empty")
        try click(window, .filter(.direct))
        try await snapshot(window, "direct-again")
        try require(find(.row(id), in: window.contentView) != nil, "Unexpected visible rows at direct-again")
    }

    static func pressSync(_ window: NSWindow, model: AppModel, twice: Bool) async throws {
        var completions = 0
        let subscription = model.$deviceSettings.dropFirst().sink { _ in completions += 1 }
        defer { subscription.cancel() }
        for _ in 0..<(twice ? 2 : 1) { try click(window, .sync) }
        for _ in 0..<200 {
            try await Task.sleep(for: .milliseconds(50))
            if completions > 0 && !model.isSyncInProgress { break }
        }
        try await settle()
        try require(completions == 1 && !model.isSyncInProgress, "Expected one completed exchange, saw \(completions)")
    }

    // Two independent vault directories on one Mac. The old folder can finish
    // changing local data, but its outcome must never describe the new folder.
    private static let peerNote = "From peer\n\nПервая правка"
    private static let returnedNote = "Обратно на второй Mac\n\nFinal line 📝\n"

    private static func checkLateSync(_ model: AppModel, repository: ProfileRepository, base: URL) async throws {
        let fm = FileManager.default
        let a = base.appendingPathComponent("Original", isDirectory: true)
        let b = base.appendingPathComponent("Other", isDirectory: true)
        for folder in [a, b] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        let id = try model.createProfile(name: "Notebook", configuration: ProfileConfiguration(matchProxyLocation: false))
        model.setSyncFolder(a)
        await model.syncNow()
        try require(model.lastSyncStatus?.lastSuccess != nil, "Initial exchange failed")

        let transport = LocalDirectorySyncTransport(directory: a)
        let second = base.appendingPathComponent("Peer", isDirectory: true)
        let header = try await VaultRestore.header(at: transport)
        let staged = try VaultRestore.open(header, password: password, root: second).vault
        _ = try await VaultRestore.download(into: staged, from: transport, target: nil)
        let vault = try await VaultRestore.install(staged, root: second, committing: {})
        let peer = try ProfileRepository.openedAtUnlock(vault: vault)
        let engine = try SyncEngine(repository: peer, transport: transport)
        var edited = try peer.loadConfiguration(id)
        edited.notes = peerNote
        try peer.saveConfiguration(edited, for: id)
        _ = try await engine.sync()

        final class Observation {
            var line: SyncLine?
            var snapshotError: Error?
        }
        func switchDuringExchange(to destination: URL?, capture: Bool = false) async throws {
            let observed = Observation()
            let old = model.syncTarget
            try require(old != nil && model.errorMessage == nil, "Missing source or unexpected prior alert")
            await LocalDirectorySyncTransport.$beforeListingForCheck.withValue({ @MainActor in
                guard model.isSyncInProgress, model.syncTarget == old, model.currentSyncLine == .syncing else { return }
                if let destination { model.setSyncFolder(destination) }
                else { model.clearSyncTarget() }
                observed.line = model.currentSyncLine
                if capture {
                    let window = settings(model)
                    defer { window.close() }
                    do { try await snapshot(window, "previous-sync") }
                    catch { observed.snapshotError = error }
                }
            }) {
                await model.syncNow()
            }
            if let error = observed.snapshotError { throw error }
            guard observed.line == .finishingPrevious else {
                throw Failure(reason: "Previous exchange shown as the new destination's state: \(String(describing: observed.line))")
            }
            let disk = try DeviceSettings.load(from: repository.vault)
            try require(!model.isSyncInProgress && model.syncTarget != old && disk.syncTarget == model.syncTarget,
                        "Destination switch did not persist")
            if let destination {
                guard case .folder(_, let path) = model.syncTarget, path == destination.path else {
                    throw Failure(reason: "Wrong folder after late result")
                }
            } else {
                try require(model.syncTarget == nil, "Sync was turned back on")
            }
            try require(model.lastSyncStatus == nil && disk.lastSync == nil && model.errorMessage == nil,
                        "A late result published history or an alert for the previous destination")
        }

        func returnToOriginalDuringExchange() async throws {
            model.setSyncFolder(a)
            let observed = Observation()
            await LocalDirectorySyncTransport.$beforeListingForCheck.withValue({ @MainActor in
                model.setSyncFolder(b)
                model.setSyncFolder(a)
                observed.line = model.currentSyncLine
            }) {
                await model.syncNow()
            }
            let disk = try DeviceSettings.load(from: repository.vault)
            try require(observed.line == .finishingPrevious, "Returning to the same folder revived an old exchange")
            try require(!model.isSyncInProgress && model.lastSyncStatus == nil && disk.lastSync == nil
                        && model.errorMessage == nil, "A previous visit to this folder supplied a result or an alert")
        }

        try await switchDuringExchange(to: b, capture: true)
        try require(try repository.loadConfiguration(id).notes == edited.notes, "Old transfer did not finish pulling the note")
        try require(try fm.contentsOfDirectory(atPath: b.path).isEmpty, "Old exchange wrote into the new folder")
        await model.syncNow()
        try require(model.lastSyncStatus?.lastSuccess != nil, "First exchange with new destination failed")

        try await returnToOriginalDuringExchange()
        model.setSyncFolder(a)
        try await switchDuringExchange(to: nil)
        let files = try fm.contentsOfDirectory(at: a, includingPropertiesForKeys: nil)
        guard let object = files.first(where: { $0.pathExtension == "json" }) else {
            throw Failure(reason: "Missing synthetic sync object")
        }
        let good = try Data(contentsOf: object)
        do {
            try Data("interrupted".utf8).write(to: object, options: .atomic)
            defer { try? good.write(to: object, options: .atomic) }
            try await returnToOriginalDuringExchange()
            model.setSyncFolder(a)
            try await switchDuringExchange(to: b)
            model.setSyncFolder(a)
            try await switchDuringExchange(to: nil)
        }

        model.setSyncFolder(a)
        await model.syncNow()
        try require(model.lastSyncStatus?.lastSuccess != nil, "Retry after repairing the folder failed")
        edited.notes = returnedNote
        try model.updateProfile(id, name: "Notebook", configuration: edited)
        await model.syncNow()
        _ = try await engine.sync()
        try require(try peer.loadConfiguration(id).notes == returnedNote, "Peer did not receive the return edit")
        model.setSyncFolder(b)
        try require(model.lastSyncStatus == nil, "Old success shown before new exchange")
        // B still holds the earlier edit. With no shared comparison history
        // after changing folders, both versions must survive this exchange.
        await model.syncNow()
        try require(model.lastSyncStatus?.issue == .conflicts && model.lastSyncStatus?.lastSuccess == nil,
                    "Expected a conflict without a success date carried over from A")
        try require(try repository.loadConfiguration(id).notes == returnedNote, "Newer edit was replaced")
        try require(repository.keptSettings(for: id).contains { $0.configuration?.notes == peerNote },
                    "Earlier version from B was lost")
        await model.syncNow()
        try checkReopenedDestination(model, repository: repository, base: base)
    }

    private static func checkReopenedDestination(_ model: AppModel, repository: ProfileRepository, base: URL) throws {
        guard case .folder(_, let path) = model.syncTarget, path == base.appendingPathComponent("Other").path else {
            throw Failure(reason: "Wrong destination on reopen")
        }
        guard let status = model.lastSyncStatus else { throw Failure(reason: "No status for new destination") }
        try require(status.issue == nil && status.lastSuccess != nil, "New exchange issue \(String(describing: status.issue))")
        guard let count = status.copies?[ProfileSyncFile.config.rawValue], count.local == 1, count.confirmed == 1 else {
            throw Failure(reason: "Incorrect copy counts for the new destination")
        }
        guard let id = repository.list().first?.id else { throw Failure(reason: "Profile missing on reopen") }
        let vault = try MasterVault.unlock(in: base.appendingPathComponent("Peer"), password: password)
        let peer = try ProfileRepository.openedAtUnlock(vault: vault)
        try require(try repository.loadConfiguration(id).notes == returnedNote, "Local note lost on reopen")
        try require(try peer.loadConfiguration(id).notes == returnedNote, "Peer note lost on reopen")
        try require(repository.keptSettings(for: id).contains { $0.configuration?.notes == peerNote },
                    "Earlier version unavailable after retry or reopen")
    }

    /// Force an interruption after the real journal is written, then start the
    /// app model with a damaged pending file. Everything lives in this fixture.
    private static func checkRecovery(root: URL, base: URL) async throws {
        let fm = FileManager.default
        try require(!fm.fileExists(atPath: root.path), "Fixture already exists")
        let source = try MasterVault.create(in: base.appendingPathComponent("Source"), password: password, iterations: 1_000)
        let repo = try ProfileRepository(vault: source)
        let id = try repo.create(name: "Recovery", configuration: ProfileConfiguration()).id
        let remote = LocalDirectorySyncTransport(directory: base.appendingPathComponent("Sync"))
        _ = try await SyncEngine(repository: repo, transport: remote).sync()
        let header = try await VaultRestore.header(at: remote)
        let staged = try VaultRestore.open(header, password: password, root: root).vault
        _ = try await VaultRestore.download(into: staged, from: remote, target: nil)
        let blocker = root.appendingPathComponent("settings.bin")
        do {
            _ = try await VaultRestore.install(staged, root: root) {
                _ = FileManager.default.createFile(atPath: blocker.path, contents: Data())
            }
            throw Failure(reason: "Expected interrupted transfer")
        } catch VaultRestore.Problem.filesInTheWay { }
        try fm.removeItem(at: blocker)
        let pending = staged.root.appendingPathComponent("settings.bin")
        let original = try Data(contentsOf: pending)
        try Data(repeating: 0, count: original.count).write(to: pending)
        let model = AppModel()
        model.welcomeFinished = true
        try require(model.phase == .recovering, "Setup or unlock appeared during recovery")
        for _ in 0..<200 where model.isWorking { try await Task.sleep(for: .milliseconds(25)) }
        try require(model.moveRecoveryError == L("restore.recovery.changed") && model.phase == .recovering, "Damaged copy was accepted")
        await model.createVault(password: password)
        await model.unlock(password: password)
        try require(model.phase == .recovering && !MasterVault.exists(in: root), "Recovery allowed a new vault")
        let window = host(RootView().environmentObject(model), size: CGSize(width: 840, height: 560))
        defer { window.orderOut(nil) }
        try await snapshot(window, "recovery")
        try original.write(to: pending)
        model.resumeVaultMove()
        for _ in 0..<200 where model.isWorking { try await Task.sleep(for: .milliseconds(25)) }
        try require(model.phase == .locked && model.moveRecoveryError == nil, "Retry did not reach unlock")
        await model.unlock(password: password)
        try require(model.repository?.list().first?.id == id, "Restored profile unavailable")
    }

    private static func settings(_ model: AppModel) -> NSWindow {
        host(SettingsView(section: .sync).environmentObject(model), size: SettingsView.size)
    }

    static func host<V: View>(_ view: V, size: CGSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -5000, y: 0), size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    static func settle() async throws { try await Task.sleep(for: .milliseconds(650)) }

    static func click(_ window: NSWindow, _ key: Key, fraction: CGFloat = 0.5) throws {
        guard let view = find(key, in: window.contentView) else { throw Failure(reason: "Missing control \(key)") }
        let point = view.convert(NSPoint(x: view.bounds.minX + view.bounds.width * fraction, y: view.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw Failure(reason: "Cannot create test click")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }

    static func snapshot(_ window: NSWindow, _ name: String) async throws {
        try await settle()
        guard let view = window.contentView else { throw Failure(reason: "Missing test view") }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width),
            pixelsHigh: Int(view.bounds.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            throw Failure(reason: "Cannot render test window")
        }
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw Failure(reason: "Cannot encode test window")
        }
        let base = AppEnvironment.vaultDirectory.deletingLastPathComponent()
        try png.write(to: base.appendingPathComponent(name + ".png"))
    }
}
#endif
