#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

/// Driven by TestMacSyncReview against a disposable local API and PostgreSQL.
/// The test service uses a fake mailbox and billing. No device Keychain store.
extension SettingsFlowCheck {
    static func checkLocalAccount(root: URL, base: URL, password: String) async throws {
        let env = ProcessInfo.processInfo.environment
        guard !FileManager.default.fileExists(atPath: root.path),
              let url = URL(string: env["LUMEN_REVIEW_URL"] ?? ""), url.scheme == "http",
              url.host == "127.0.0.1", let port = url.port, url.absoluteString == "http://127.0.0.1:\(port)",
              let name = env["LUMEN_REVIEW_KEY_ID"],
              let publicKey = Data(base64Encoded: env["LUMEN_REVIEW_PUBLIC_KEY"] ?? ""), publicKey.count == 32
        else { throw Failure(reason: "Expected a fresh local account fixture") }
        _ = try MasterVault.create(in: root, password: password, iterations: 1000)
        let configuration = AccountConfiguration(serverURL: url, siteURL: url, keys: [name: publicKey], source: .environment)
        let license = LicenseModel(root: root, configuration: configuration, deviceCredentials: nil)
        guard case .signedIn = await license.signIn(email: "review@example.com", password: "correct horse battery") else {
            throw Failure(reason: "Local test account sign-in failed")
        }
        guard case .success = await license.activate(label: "Review") else {
            throw Failure(reason: "Could not link the test Mac")
        }
        let model = AppModel(accountModel: license)
        await model.unlock(password: password)
        guard let repo = model.repository, model.accountSyncOffered else { throw Failure(reason: "No local account sync") }
        let config = ProfileConfiguration(matchProxyLocation: false)
        let shared = try repo.create(name: "Notes", configuration: config).id
        let medium = try repo.create(name: "Notebook", configuration: config).id
        let large = try repo.create(name: "Library", configuration: config).id
        model.setSyncThroughAccount()
        try require(model.syncTarget == .account, "Account was not selected")
        let window = host(SettingsView(section: .sync).environmentObject(model), size: SettingsView.size)
        defer { window.close() }
        func reveal(_ window: NSWindow) async throws {
            try await settle()
            guard let button = find(.sync, in: window.contentView) else { throw Failure(reason: "Missing sync button") }
            button.scrollToVisible(button.bounds.insetBy(dx: 0, dy: -100))
            try await settle()
        }
        func run(_ stage: String, in otherWindow: NSWindow? = nil) async throws -> DeviceSettings.SyncStatus {
            let target = otherWindow ?? window
            model.errorMessage = nil
            try await reveal(target)
            try await pressSync(target, model: model, twice: false)
            guard let result = model.lastSyncStatus else { throw Failure(reason: "No result for " + stage) }
            let disk = try DeviceSettings.load(from: repo.vault).syncStatus(registrationID: license.record.deviceID)
            // The file stores dates to whole seconds.
            try require(disk?.lastSuccess.map { floor($0.timeIntervalSince1970) } ==
                        result.lastSuccess.map { floor($0.timeIntervalSince1970) }, "Different saved success time at " + stage)
            try require(disk?.issue == result.issue && disk?.deferred == result.deferred &&
                        disk?.overQuota == result.overQuota && disk?.tooLarge == result.tooLarge &&
                        disk?.conflicts == result.conflicts && disk?.copies == result.copies, "Different persisted status at " + stage)
            print("Review \(stage) deferred=\(result.deferred) quota=\(result.overQuota ?? 0) size=\(result.tooLarge ?? 0) conflicts=\(result.conflicts) confirmed=\(result.copies?["config"]?.confirmed ?? -1) error=\(result.error != nil)")
            try await reveal(target)
            try await snapshot(target, stage)
            return result
        }
        let hold = try await run("hold")
        guard let until = hold.heldUntil, until > Date(), until.timeIntervalSinceNow < 30 else {
            throw Failure(reason: "Expected the server's short hold")
        }
        try click(window, .sync)
        try await settle()
        try require(model.lastSyncStatus == hold && !model.isSyncInProgress, "Retry ran while held")
        while Date() < until { try await Task.sleep(for: .milliseconds(150)) }
        let ready = try await run("ready")
        guard let success = ready.lastSuccess, ready.issue == nil, ready.copies?["config"]?.confirmed == 3 else {
            throw Failure(reason: "First exchange after hold did not confirm all settings")
        }

        // Two sets of synthetic settings. No real profiles or site data.
        let transport = try model.localReviewTransport()
        let remoteRoot = base.appendingPathComponent("Other")
        let vault = try await SyncEngine.bootstrap(transport: transport, root: remoteRoot, password: password)
        let peer = try ProfileRepository(vault: vault)
        let engine = try SyncEngine(repository: peer, transport: transport)
        _ = try await engine.sync()
        func edit(_ repository: ProfileRepository, _ id: UUID, _ note: String, at time: Date = Date()) throws {
            var config = try repository.loadConfiguration(id)
            config.notes = note
            config.settingsModifiedAt = time
            try repository.saveConfiguration(config, for: id)
        }
        // The stored ISO dates have second precision. Make the ordering explicit.
        try edit(peer, shared, "From the other copy", at: Date().addingTimeInterval(-60))
        _ = try await engine.sync()
        try edit(repo, shared, "On this Mac")
        // Keep both notes within the editor’s character limit. Their encoded sizes
        // exceed the test quota (32 KiB) and object limit (96 KiB), respectively.
        try edit(repo, medium, String(repeating: "👩‍💻", count: 3500))
        try edit(repo, large, String(repeating: "👨‍👩‍👧‍👦", count: 3500))
        let combined = try await run("combined")
        try require(combined.issue == .quota && combined.overQuota == 1 && combined.tooLarge == 1 &&
                    combined.copies?["config"]?.confirmed == 1 && combined.deferred == 2 && combined.conflicts == 1 && combined.lastSuccess == success &&
                    model.currentSyncLine == .attention(.quota), "Combined warnings or previous success missing")
        func verifyNotes() throws {
            try require(try repo.loadConfiguration(shared).notes == "On this Mac", "Missing newer note")
            try require(repo.keptSettings(for: shared).contains { $0.configuration?.notes == "From the other copy" },
                        "Missing earlier note")
        }
        try verifyNotes()
        try edit(repo, medium, "Smaller notebook")
        let size = try await run("size")
        try require(size.issue == .size && size.overQuota == nil && size.tooLarge == 1 &&
                    size.copies?["config"]?.confirmed == 2 && size.deferred == 1 && size.lastSuccess == success && model.currentSyncLine == .attention(.size),
                    "Quota or size warning after first correction")
        try edit(repo, large, "Smaller library")
        let clean = try await run("recovered")
        try require(clean.issue == nil && clean.deferred == 0 && clean.lastSuccess == clean.date &&
                    clean.copies?["config"]?.confirmed == 3 && model.currentSyncLine == .synced(clean.date),
                    "Retry did not clear the warnings")
        try edit(repo, large, "After restore")
        try Data().write(to: base.appendingPathComponent("change-generation"))
        let sheet = host(SyncSettingsView().environmentObject(model), size: CGSize(width: 620, height: 640))
        defer { sheet.close() }
        let last = try await run("generation", in: sheet)
        try Data().write(to: base.appendingPathComponent("generation-finished"))
        try await snapshot(window, "original-window")
        // Losing the comparison history makes the still-different server note
        // a conflict. Its copy and the warning must survive the automatic retry.
        try require(last.issue == .conflicts && last.conflicts == 1 && last.lastSuccess == clean.date &&
                    model.currentSyncLine == .attention(.conflicts) && last.copies?["config"]?.confirmed == 3,
                    "Generation retry lost its conflict or confirmation")
        try require(repo.keptSettings(for: large).contains { $0.configuration?.notes == "Smaller library" },
                    "Pre-change server version was lost")
        let settled = try await run("after-generation", in: sheet)
        try require(settled.issue == nil && model.currentSyncLine == .synced(settled.date),
                    "Conflict warning persisted after a clean exchange")
        _ = try await engine.sync()
        try require(try peer.loadConfiguration(large).notes == "After restore" &&
                    peer.loadConfiguration(medium).notes == "Smaller notebook", "The other copy did not receive the corrections")
        try verifyNotes()
        try require(try peer.loadConfiguration(shared).notes == "On this Mac", "Peer did not receive the newer note")

        // The same second is a tie. Either version may be active, but the
        // other must still be available after a retry and reopening the vault.
        let stamp = Date()
        try edit(peer, medium, "Peer in the same second", at: stamp)
        _ = try await engine.sync()
        try edit(repo, medium, "Local in the same second", at: stamp)
        let tie = try await run("tie", in: sheet)
        try require(tie.issue == .conflicts && tie.conflicts == 1, "Missing simultaneous edit warning")
        await model.syncNow()
        try require(model.lastSyncStatus?.issue == nil, "Repeat after simultaneous edit failed")
        _ = try await engine.sync()
        // Restore points and tab strips stay on their own Mac. The next
        // exchange must still deliver a peer's settings, even at the limit.
        try peer.saveOpenTabs(pointTabs("peer"), for: large)
        try await checkPointLimit(model, repository: repo, id: large) {
            try require(try repo.loadConfiguration(large).notes == "After restore", "Restore changed settings")
            try edit(peer, large, "Updated while restored")
            _ = try await engine.sync()
            await model.syncNow()
            try require(model.lastSyncStatus?.issue == nil && model.lastSyncStatus?.copies?["config"]?.confirmed == 3,
                        "Account exchange failed after restore")
            try require(try repo.loadConfiguration(large).notes == "Updated while restored", "Missing peer edit")
            try require(try peer.openTabs(for: large)?.windows == pointTabs("peer").windows &&
                        peer.restorePoints(for: large).isEmpty, "Restore affected the peer")
        }
        await model.syncNow()
        try require(model.lastSyncStatus?.issue == nil, "Account exchange failed after undo")
        _ = try await engine.sync()
        try require(try peer.openTabs(for: large)?.windows == pointTabs("peer").windows &&
                    peer.restorePoints(for: large).isEmpty, "Undo affected the peer")
        await model.lock()
        let reopened = try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: password))
        try require(try reopened.loadConfiguration(large).notes == "Updated while restored" &&
                    reopened.openTabs(for: large)?.windows == pointTabs("new").windows &&
                    reopened.restorePoints(for: large).count == ProfileRepository.maximumRestorePoints,
                    "Reopening lost the peer edit, returned tabs or local points")
        print("Review account restore, next sync, undo and reopen passed")
        let current = try reopened.loadConfiguration(medium).notes
        let kept = reopened.keptSettings(for: medium).compactMap { $0.configuration?.notes }
        try require(kept.count == 1 && Set(kept + [current]) == ["Local in the same second", "Peer in the same second"],
                    "Lost or duplicated a simultaneous edit on reopen")
        try require(try peer.loadConfiguration(medium).notes == current, "Active notes differ after retry")
        print("Review both same-second edits survived retry and reopen")
    }
}
#endif
