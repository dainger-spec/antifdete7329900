// Compile with Sources/PrivacyBrowser/App/QuitCoordinator.swift on macOS.
// No Apple event is sent. The only application passed to the coordinator is this fixture.
import AppKit

@main
@MainActor
struct VMQuitCheck {
    static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let event = NSAppleEventDescriptor(eventClass: 0x61657674, eventID: 0x71756974,
                                           targetDescriptor: nil, returnID: -1, transactionID: 0)
        precondition(!QuitCoordinator.isSystemQuitEvent(event))
        event.setAttribute(NSAppleEventDescriptor(int32: 1), forKeyword: 0x7768793f)
        precondition(QuitCoordinator.isSystemQuitEvent(event))

        var accepted = false
        var confirmations = 0
        var seals = 0
        var exits = 0
        var coordinator: QuitCoordinator!
        coordinator = QuitCoordinator(
            hasActivity: { seals == 0 },
            lockForQuit: {
                precondition(coordinator.allowsExtraSaveTime)
                precondition(coordinator.shouldTerminate(app) == .terminateCancel)
                await Task.yield()
                precondition(coordinator.allowsExtraSaveTime)
                seals += 1
            },
            terminate: { exits += 1 },
            confirm: { confirmations += 1; return accepted })
        precondition(!coordinator.allowsExtraSaveTime)
        precondition(coordinator.shouldTerminate(app) == .terminateCancel)
        for _ in 0..<100 where confirmations == 0 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(confirmations == 1 && seals == 0 && exits == 0 && !coordinator.allowsExtraSaveTime)
        accepted = true
        precondition(coordinator.shouldTerminate(app) == .terminateCancel)
        for _ in 0..<100 where exits == 0 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(confirmations == 2 && seals == 1 && exits == 1 && !coordinator.allowsExtraSaveTime)
        precondition(coordinator.shouldTerminate(app) == .terminateNow)
        coordinator = nil
        print("PASS local quit classification, cancellation, repeated quit, one close and one exit")
    }
}
