#if DEBUG
import AppKit
import BrowserCore
import SwiftUI
import UpdateProgress

extension SettingsFlowCheck {
    /// Render only the disposable app's own content. No updater, external
    /// support page, installer or release feed is needed.
    static func checkUpdateNotices(_ model: AppModel) async throws {
        let version = "0.1.36"
        let recovery = UpdateWindowMode.failed(.recoveryNeeded, version: version)
        guard case .recovery(let text) = recovery else {
            throw Failure(reason: "Failed rollback offered a normal installation")
        }
        try require(text.contains(version), "Recovery notice omitted update version")
        for reason in [UpdateOutcome.Reason.insufficientSpace, .didNotStart, .swapFailed] {
            guard case .notice = UpdateWindowMode.failed(reason, version: version) else {
                throw Failure(reason: "Ordinary failure lost its retry")
            }
        }
        func show<V: View>(_ content: V) -> NSWindow {
            let window = UpdateWindowLayout.window(closable: true, title: L("updates.window.title"),
                                                   content: content.preferredColorScheme(.dark))
            window.isReleasedWhenClosed = false
            window.setFrameOrigin(NSPoint(x: -5000, y: 0))
            window.makeKeyAndOrderFront(nil)
            return window
        }
        func pressReturn(_ window: NSWindow) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36) else { throw Failure(reason: "Cannot make Return") }
            window.sendEvent(event)
        }
        model.updateWindowMode = recovery
        let window = show(UpdateWindowView().environmentObject(model))
        try await snapshot(window, "update-recovery-build")
        try pressReturn(window)
        try await settle()
        try require(model.updateWindowMode == nil, "Return did not dismiss the recovery notice")
        window.close()

        for support in [false, true] {
            var dismissed = false
            let panel = UpdateRecoveryPanel(text: text, support: support ? URL(string: "https://support.invalid") : nil,
                                            close: { dismissed = true })
            let sample = show(panel)
            try await snapshot(sample, support ? "update-recovery-support" : "update-recovery-local")
            try pressReturn(sample)
            try await settle()
            try require(dismissed, "Return must only dismiss recovery")
            sample.close()
        }

        for (name, mode, ready) in [
            ("update-space-start", UpdateWindowMode.notice(L("updates.notice.insufficientSpace")), true),
            ("update-space-install", .failed(.insufficientSpace, version: version), true),
            ("update-rolled-back", .failed(.didNotStart, version: version), false)
        ] {
            guard case .notice(let message) = mode else { throw Failure(reason: "Missing ordinary notice") }
            var actions: [String] = []
            let sample = show(UpdateNoticePanel(text: message, canInstall: ready, install: { actions.append("install") },
                                                retry: { actions.append("retry") }, close: { actions.append("close") }))
            try await snapshot(sample, name)
            try pressReturn(sample)
            try await settle()
            try require(actions == [ready ? "install" : "retry"], "Wrong default action for " + name)
            sample.close()
        }
    }
}
#endif
