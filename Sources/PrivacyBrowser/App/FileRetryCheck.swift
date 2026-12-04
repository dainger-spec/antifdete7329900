#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    /// Use an empty synthetic profile and a new test vault. All events stay in this process.
    static func checkFileRetry(_ model: AppModel, password: String, base: URL) async throws {
        func waitFor(_ description: String, _ ready: () -> Bool) async throws {
            for _ in 0..<120 {
                if ready() { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure(reason: description)
        }
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        let screen = host(UnlockView().environmentObject(model), size: CGSize(width: 860, height: 720))
        try await settle()
        func secureField(_ root: NSView?) -> NSSecureTextField? {
            if let field = root as? NSSecureTextField { return field }
            for child in root?.subviews ?? [] {
                if let field = secureField(child) { return field }
            }
            return nil
        }
        func enter(_ value: String, in window: NSWindow) async throws {
            window.makeKeyAndOrderFront(nil)
            guard let field = secureField(window.contentView), window.makeFirstResponder(field),
                  let editor = field.currentEditor() as? NSTextView else {
                throw Failure(reason: "Cannot edit the secure field")
            }
            editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await settle()
        }
        try await enter("incorrect", in: screen)
        try click(screen, .unlockSubmit)
        try await waitFor("Missing inline retry") { find(.unlockProblem, in: screen.contentView) != nil }
        try await snapshot(screen, "unlock-retry")
        try require(model.repository == nil && model.errorMessage == nil, "Unexpected unlock or duplicate alert")
        guard let editor = screen.firstResponder as? NSTextView, editor.isFieldEditor, editor.string.isEmpty else {
            throw Failure(reason: "Retry field should be empty and focused")
        }
        editor.insertText(password, replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        try click(screen, .unlockSubmit)
        try await waitFor("Could not unlock on retry") { model.repository != nil && !model.isWorking }
        try require(!model.unlockFailed && model.errorMessage == nil, "Stale unlock error")
        screen.close()

        let id = try model.createProfile(name: "Studio", configuration: .init())
        let file = base.appendingPathComponent("Studio.pbprofile")
        let pass = "fixture-export-only"
        _ = try await model.exportProfile(id, to: file, password: pass)
        let bytes = try Data(contentsOf: file)
        let other = base.appendingPathComponent("Other.pbprofile")
        func expect(_ key: String) async throws {
            do {
                _ = try await model.readProfileExport(other, password: pass)
            } catch {
                try require(profileImportErrorText(error, opening: true) == L(key), "Wrong guidance for " + key)
                return
            }
            throw Failure(reason: "Unexpectedly read fixture for " + key)
        }
        try await expect("transfer.error.missing")
        try Data("unrelated".utf8).write(to: other)
        try await expect("transfer.error.notExport")
        try bytes.prefix(15).write(to: other)
        try await expect("transfer.error.damaged")
        try require(profileImportErrorText(CoreError.unsupportedFormat("fixture"), opening: true)
                    == L("transfer.error.version"), "Recognised format reported as unrelated")
        try require(profileImportErrorText(CocoaError(.fileReadNoPermission), opening: true)
                    == L("transfer.error.access"), "Missing permissions guidance")

        let sheet = host(ProfileImportView(checking: file).environmentObject(model), size: CGSize(width: 480, height: 460))
        defer { sheet.close() }
        try await settle()
        let problem = Key.importProblem(L("transfer.error.password"))
        try await enter("incorrect", in: sheet)
        try click(sheet, .importOpen)
        try await waitFor("Missing export guidance") { find(problem, in: sheet.contentView) != nil }
        try await snapshot(sheet, "import-retry")
        try await enter(pass, in: sheet)
        try require(find(problem, in: sheet.contentView) == nil, "Stale export error")
        try click(sheet, .importOpen)
        try await waitFor("Could not preview export") { find(.importConfirm, in: sheet.contentView) != nil }
        try require(model.profiles.map(\.id) == [id], "Preview changed profile list")
        try click(sheet, .importConfirm)
        try await waitFor("Could not import on retry") { model.profiles.count == 2 }
        try require(model.profiles.contains { $0.id == id }, "Original profile missing")
        try await snapshot(sheet, "import-finished")
    }
}
#endif
