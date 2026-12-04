#if DEBUG
import BrowserCore
import Foundation

/// A separate directory acts as an account server. Deliver replies only after
/// performing the requested UI change. No real account, network or timers.
private actor AccountReplies: ServerGenerationTransport {
    enum Event: Equatable { case list, fetch(String), store }
    nonisolated let generationScope = "settings-check.invalid"
    nonisolated let serverGeneration: String? = String(repeating: "1", count: 32)
    let folder: LocalDirectorySyncTransport
    private var pending: (Event, @MainActor @Sendable () throws -> Void)?
    private(set) var lists = 0
    private(set) var writes = 0

    init(_ url: URL) { folder = LocalDirectorySyncTransport(directory: url) }

    func once(_ event: Event, _ action: @escaping @MainActor @Sendable () throws -> Void) {
        pending = (event, action)
    }

    private func deliver(_ event: Event) async throws {
        guard let (wanted, action) = pending, wanted == event else { return }
        pending = nil
        try await action()
    }

    func listObjects() async throws -> [RemoteObjectInfo] {
        lists += 1
        let result = try await folder.listObjects()
        try await deliver(.list)
        return result
    }

    func fetch(objectID: String) async throws -> Data? {
        let data = try await folder.fetch(objectID: objectID)
        try await deliver(.fetch(objectID))
        return data
    }

    func store(objectID: String, revision: Int, data: Data, expectedRevision: Int?) async throws {
        try await folder.store(objectID: objectID, revision: revision, data: data, expectedRevision: expectedRevision)
        writes += 1
        try await deliver(.store)
    }
}

extension SettingsFlowCheck {
    static func checkAccountReplies(_ model: AppModel, repository: ProfileRepository, base: URL) async throws {
        let server = AccountReplies(base.appendingPathComponent("SimulatedAccount"))
        let license = model.license
        license.reconnectPreviewForCheck(as: "fixture-one")
        let id = try repository.create(name: "Notebook", configuration: ProfileConfiguration()).id
        let changed = SyncServerRefusal(status: 409, code: "generation_changed")
        let rejected = SyncServerRefusal(status: 401, code: "unauthorized")
        var renewals = [Bool]()
        var resolutions = 0
        func run(onRenew: @escaping (Bool) -> Void = { _ in }) async {
            renewals = []
            await model.runSync(resolve: { target, _ in
                resolutions += 1
                return (server, nil, target)
            }, renew: { again in
                renewals.append(again)
                onRenew(again)
            })
        }
        func noStaleResult(_ stage: String) throws {
            let disk = try DeviceSettings.load(from: repository.vault)
            try require(!model.isSyncInProgress && model.lastSyncStatus == nil && disk.lastSync == nil
                        && model.errorMessage == nil, "Previous account affected \(stage)")
        }

        await run { _ in license.reconnectPreviewForCheck() }
        try require(resolutions == 0, "Old preparation opened the next connection")
        try noStaleResult("preparation")

        await server.once(.list) {
            license.reconnectPreviewForCheck()
            try require(model.currentSyncLine == .finishingPrevious, "Old account shown as current")
        }
        await run()
        try noStaleResult("listing")
        try require(await server.writes == 0, "Old list started a write")

        let before = await server.lists
        await server.once(.list) { license.reconnectPreviewForCheck(); throw changed }
        await run()
        try require(await server.lists == before + 1, "Old generation started another exchange")
        try noStaleResult("generation retry")

        await server.once(.list) { license.reconnectPreviewForCheck(); throw rejected }
        await run()
        try require(renewals == [false], "Old rejection requested another renewal")
        try noStaleResult("rejection")

        await server.once(.list) { throw rejected }
        await run { if $0 { license.reconnectPreviewForCheck() } }
        try require(renewals == [false, true], "Current refusal did not request its renewal")
        try noStaleResult("second renewal")

        let until = Date(timeIntervalSince1970: 4_102_444_800)
        let pause = SyncServerRefusal(status: 403, code: "sync_on_hold", availableAt: until)
        await server.once(.list) { license.reconnectPreviewForCheck(); throw pause }
        await run()
        try noStaleResult("previous connection pause")

        // Acknowledgement after reconnect cannot undo the accepted first write.
        // The next run must pick it up without submitting more old work.
        await server.once(.store) { license.reconnectPreviewForCheck() }
        await run()
        try require(await server.writes == 1, "Old exchange kept sending objects")
        try noStaleResult("accepted write")

        let prior = await server.lists
        await server.once(.list) { throw changed }
        await run()
        try require(await server.lists == prior + 2, "Current generation did not retry once")
        // Disk dates can have lower precision. Compare each representation to itself.
        let inMemory = model.lastSyncStatus
        let saved = try DeviceSettings.load(from: repository.vault).lastSync
        try require(saved?.lastSuccess != nil && saved?.issue == nil && model.errorMessage == nil, "Fresh exchange failed")

        let peerRoot = base.appendingPathComponent("Second")
        let peerVault = try await SyncEngine.bootstrap(transport: server, root: peerRoot, password: "settings-fixture")
        let peer = try ProfileRepository(vault: peerVault)
        let engine = try SyncEngine(repository: peer, transport: server)
        _ = try await engine.sync()
        var edited = try peer.loadConfiguration(id)
        let original = edited.notes
        edited.notes = "Edited on the other Mac"
        try peer.saveConfiguration(edited, for: id)
        var peerColors = TagColors()
        peerColors.set(2, for: "peer")
        try peerColors.save(to: peerVault)
        _ = try await engine.sync()
        let key = try SyncCodec(vault: repository.vault).objectID(for: "profile/\(id.uuidString)/config")
        await server.once(.fetch(key)) { license.reconnectPreviewForCheck() }
        await run()
        try require(try repository.loadConfiguration(id).notes == original, "Late download replaced local data")
        // The label arrived before the delayed profile. It must remain visible
        // and survive the next local edit even though the overall run stopped.
        try require(try TagColors.load(from: repository.vault).color(of: "peer") == 2, "Label never arrived")
        let visible = model.tagColors.color(of: "peer")
        model.setTagColor(3, for: "local")
        let both = try TagColors.load(from: repository.vault)
        try require(both.color(of: "peer") == 2 && both.color(of: "local") == 3,
                    "Editing another label erased the received choice")
        try require(visible == 2, "Interrupted exchange left a stale label on screen")
        let disk = try DeviceSettings.load(from: repository.vault)
        try require(disk.lastSync == saved, "Late download changed stored history")
        try require(model.lastSyncStatus == inMemory, "Late download changed displayed history")
        try require(model.errorMessage == nil, "Late download presented an alert")
        await run()
        try require(try repository.loadConfiguration(id).notes == edited.notes, "Fresh retry did not retrieve the edit")
        try require(model.lastSyncStatus?.issue == nil && model.lastSyncStatus?.copies?["config"]?.confirmed == 1,
                    "Fresh retry did not confirm the copy")

        license.reconnectPreviewForCheck(as: "fixture-two")
        try require(model.lastSyncStatus == nil, "Another registration inherited a successful exchange")
        try require(SyncLine(settings: model.deviceSettings, syncing: false, registrationID: "fixture-two") == .compareAgain,
                    "Earlier account comparison shown as a first sync")
        license.reconnectPreviewForCheck(as: "fixture-one")
        try require(model.lastSyncStatus?.lastSuccess != nil, "Original registration lost its history")

        // The same connection still owes the server its pause while the
        // person is using a folder. Verify both destinations after disk reload.
        let other = base.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        await server.once(.list) { model.setSyncFolder(other); throw pause }
        await run()
        try require(model.lastSyncStatus == nil && model.errorMessage == nil, "Folder inherited account pause")
        var restored = try DeviceSettings.load(from: repository.vault)
        guard case .folder = restored.syncTarget else { throw Failure(reason: "Folder selection lost") }
        restored.syncTarget = .account
        try require(restored.syncStatus(registrationID: "fixture-one")?.heldUntil == until,
                    "Returning to account lost server pause")
        try require(restored.syncStatus(registrationID: "fixture-two") == nil,
                    "Another registration inherited the pause")
    }
}
#endif
