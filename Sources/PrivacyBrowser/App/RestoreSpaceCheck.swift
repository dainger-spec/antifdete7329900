#if DEBUG
import AppKit
import BrowserCore
import Combine
import SwiftUI

extension SettingsFlowCheck {
    /// scripts/check_restore_space.py supplies an empty, disposable mounted image.
    /// The real preflight succeeds. Exhaust the image when the download screen appears.
    static func checkRestoreSpace(root: URL, volume: URL) async throws {
        let fm = FileManager.default
        let info = try volume.resourceValues(forKeys: [.isVolumeKey, .volumeTotalCapacityKey, .volumeNameKey])
        guard info.isVolume == true, info.volumeName == "LumenRestoreFixture",
              let bytes = info.volumeTotalCapacity, (80 << 20 ... 128 << 20).contains(bytes),
              !fm.fileExists(atPath: root.path),
              fm.fileExists(atPath: volume.appendingPathComponent("fixture-marker").path) else {
            throw Failure(reason: "Expected a fresh, small test image")
        }
        let password = "local-fixture"
        let source = try ProfileRepository(vault: MasterVault.create(
            in: volume.appendingPathComponent("source"), password: password, iterations: 1000))
        let id = try source.create(name: "Notebook", configuration: ProfileConfiguration()).id
        let folder = volume.appendingPathComponent("sync")
        _ = try await SyncEngine(repository: source, transport: LocalDirectorySyncTransport(directory: folder)).sync()
        let app = AppModel()
        try require(app.root.standardizedFileURL.path == root.standardizedFileURL.path, "Wrong destination")
        let restore = RestoreModel()
        let window = host(LockBackdrop {
            RestoreFlow(restore: restore, onBack: {}).environmentObject(app)
        }, size: CGSize(width: 960, height: 760))
        defer { window.close() }
        try await settle()
        await restore.chooseFolder(folder, app: app)
        try require(restore.step == .password, restore.problem ?? "Folder unavailable")
        let filler = volume.appendingPathComponent("filler")
        try Data().write(to: filler, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: filler)
        defer { try? handle.close() }
        var failure: Error?
        let subscription = restore.$step.first { $0 == .bringing }.sink { _ in
            do {
                for _ in 0..<128 {
                    guard let free = VaultRestore.freeBytes(at: volume), free >= 4096 else { break }
                    try handle.write(contentsOf: Data(repeating: 1, count: min(Int(free), 1 << 20)))
                }
                try handle.synchronize()
            } catch {
                if !StorageSpace.exhausted(by: error) { failure = error }
            }
        }
        await restore.bring(password: password, app: app)
        subscription.cancel()
        if let failure { throw failure }
        try require((VaultRestore.freeBytes(at: volume) ?? .max) < 4096, "Fixture did not fill")
        try require(!MasterVault.exists(in: root), "Incomplete restore was installed")
        try require(restore.interrupted == L("restore.problem.diskFull"),
                    restore.interrupted ?? restore.problem ?? "Missing disk message")
        try handle.truncate(atOffset: 0)
        try await snapshot(window, "interrupted")
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36) else { throw Failure(reason: "Cannot make Return") }
        window.sendEvent(event)
        let deadline = ContinuousClock.now + .seconds(12)
        while restore.step != .done {
            try require(ContinuousClock.now < deadline, restore.interrupted ?? "Return did not resume")
            try await Task.sleep(for: .milliseconds(100))
        }
        let vault = try MasterVault.unlock(in: root, password: password)
        let repo = try ProfileRepository.openedAtUnlock(vault: vault)
        try require(repo.list().map(\.id) == [id], "Missing restored profile")
        try await snapshot(window, "resumed")
    }
}
#endif
