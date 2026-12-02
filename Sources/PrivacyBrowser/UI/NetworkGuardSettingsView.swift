import AppKit
import BrowserCore
import SwiftUI

/// The network guard (`NetworkGuard`, docs/TUNNEL.md): where it stands, what the person can do
/// about it, and how WebRTC goes through a proxy with it. Installing it starts here, and only here
/// or where a profile points here: never by itself at the app's start. Before macOS asks anything,
/// the page says what it will ask and why (`explaining`), once per press of Install.
struct NetworkGuardSettingsView: View {
    /// Shown as a section of Settings: the page alone, without the sheet's title and Done.
    var embedded = false
    @ObservedObject var networkGuard = NetworkGuard.shared
    @Environment(\.dismiss) private var dismiss
    @State private var explaining = false
    @State private var showingHow = false

    var body: some View {
        Group {
            if embedded {
                SettingsPage(title: L("settings.section.webRTC"), subtitle: L("settings.webRTC.subtitle")) {
                    rows
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    SheetHeader(title: L("guard.title"), subtitle: L("settings.webRTC.subtitle"))
                    ScrollView {
                        rows
                            .padding(.horizontal, 24)
                            .padding(.bottom, 18)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    SheetFooter {
                        Button(L("common.done")) { dismiss() }
                            .buttonStyle(.lumenPrimary)
                            .keyboardShortcut(.defaultAction)
                    }
                }
                .sheetFrame(width: 600, height: 640)
                // Esc closes it as well: Done was Return only.
                .onExitCommand { dismiss() }
                .background(Theme.raised)
            }
        }
        .onAppear { networkGuard.refresh() }
        // What macOS is about to ask, and why, before its own windows: the extension (an
        // administrator's approval in System Settings), then the content filter's configuration.
        .alert(L("guard.explain.title"), isPresented: $explaining) {
            Button(L("guard.explain.continue")) { networkGuard.install() }
            Button(L("guard.explain.notNow"), role: .cancel) {}
        } message: {
            Text(L("guard.explain.message"))
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            if networkGuard.installedState != .awaitingApproval { SettingsCaption(L("guard.status")) }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(statusText)
                        .font(.lumenRowTitle)
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let detail {
                    Text(detail)
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 17)
                }
                if networkGuard.installedState == .awaitingApproval {
                    NetworkGuardWalkthrough()
                        .padding(.vertical, 5)
                    HStack(spacing: 8) {
                        NetworkGuardSettingsButton(networkGuard: networkGuard)
                        Button(L("guard.refresh")) { networkGuard.checkAgain() }
                            .buttonStyle(.lumenGhost)
                            .disabled(networkGuard.checking || networkGuard.proving)
                    }
                } else if networkGuard.installedState != .notInBuild {
                    HStack(spacing: 8) {
                        if let action = primaryAction {
                            Button(action.title, action: action.run)
                                .buttonStyle(.lumenSecondary)
                                .disabled(networkGuard.checking)
                        }
                        if networkGuard.installedState == .notInstalled {
                            NetworkGuardExampleButton()
                        }
                        if networkGuard.installedState == .notAnswering || networkGuard.installedState == .off {
                            Button(L("guard.openSettings")) { networkGuard.openSystemSettings() }
                                .buttonStyle(.lumenGhost)
                        }
                        Button(L("guard.refresh")) { networkGuard.checkAgain() }
                            .buttonStyle(.lumenGhost)
                            .disabled(networkGuard.checking || networkGuard.proving)
                    }
                    .padding(.leading, 17)
                    .padding(.top, 4)
                }
            }
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
            .accessibilityElement(children: .contain)

            // How it works: on demand (the owner: no paragraphs the person did not ask for).
            SettingsMoreButton(title: L("settings.webRTC.how"), expanded: $showingHow)
            if showingHow {
                if [.ready, .unproven, .restartNeeded].contains(networkGuard.installedState) {
                    HStack(spacing: 8) {
                        NetworkGuardExampleButton()
                        NetworkGuardSettingsButton(networkGuard: networkGuard)
                    }
                    .padding(.vertical, 8)
                }
                SettingRow(L("guard.how.relay.title"), detail: L("guard.how.relay"), effect: nil) { EmptyView() }
                SettingRow(L("guard.how.guard.title"), detail: L("guard.how.guard"), effect: nil) { EmptyView() }
                SettingRow(L("guard.how.limits.title"), detail: L("guard.how.limits"), effect: nil) { EmptyView() }
            }
        }
    }

    /// The one thing the person can press to move on, where there is one.
    private var primaryAction: (title: String, run: () -> Void)? {
        switch networkGuard.installedState {
        case .notInstalled: return (L("guard.install"), { explaining = true })
        case .off: return (L("guard.enable"), { networkGuard.install() })
        case .notInBuild, .awaitingApproval, .notAnswering, .restartNeeded, .unproven, .ready: return nil
        }
    }

    private var statusText: String {
        if networkGuard.checking { return L("guard.state.checking") }
        if networkGuard.proving { return L("guard.state.proving") }
        if networkGuard.problem == .reboot { return L("guard.state.reboot") }
        switch networkGuard.installedState {
        case .notInBuild:
            return BuildKind.madeForRelease ? L("guard.state.notInBuild.release") : L("guard.state.notInBuild.development")
        case .notInstalled: return L("guard.state.notInstalled")
        case .awaitingApproval: return L("guard.state.awaitingApproval")
        case .off: return L("guard.state.off")
        case .notAnswering: return L("guard.state.notAnswering")
        case .restartNeeded: return L("guard.state.reboot")
        case .unproven: return L("guard.state.unproven")
        case .ready: return L("guard.state.ready")
        }
    }

    /// What it means and what to do: a problem the last attempt met comes first.
    private var detail: String? {
        if !networkGuard.checking, let problem = networkGuard.problem {
            switch problem {
            case .reboot: return L("guard.problem.reboot")
            case .location: return L("guard.problem.location")
            case .signing: return L("guard.problem.signing")
            case .authorization: return L("guard.problem.authorization")
            case .policy: return L("guard.problem.policy")
            case .declined: return L("guard.problem.declined")
            case let .other(reason): return String(format: L("guard.problem.other"), reason)
            }
        }
        switch networkGuard.installedState {
        case .notInBuild: return BuildKind.madeForRelease ? L("guard.notInBuild.release") : L("guard.notInBuild.development")
        case .notInstalled: return L("guard.todo.notInstalled")
        case .awaitingApproval: return nil
        case .off: return L("guard.todo.off")
        case .notAnswering: return L("guard.todo.notAnswering")
        case .restartNeeded: return L("guard.problem.reboot")
        case .unproven:
            if networkGuard.proving { return L("guard.todo.proving") }
            return networkGuard.proofFailed ? L("guard.todo.proofFailed") : L("guard.todo.unproven")
        case .ready: return nil
        }
    }

    /// Green when WebRTC can go through the proxies, amber while it cannot (it is then off in
    /// proxied profiles), red when the last attempt failed; the words beside it say which.
    private var dotColor: Color {
        if networkGuard.checking || networkGuard.proving { return Theme.textTertiary }
        if let problem = networkGuard.problem { return problem == .reboot ? Theme.warning : Theme.danger }
        if networkGuard.proofFailed, networkGuard.installedState == .unproven { return Theme.danger }
        return networkGuard.installedState == .ready ? Theme.running : Theme.warning
    }
}

/// Open the actual Settings category, then reread the extension when the person returns.
struct NetworkGuardSettingsButton: View {
    @ObservedObject var networkGuard: NetworkGuard
    @State private var openedSettings = false

    var body: some View {
        Button {
            openedSettings = true
            networkGuard.openSystemSettings()
        } label: {
            Label(L("guard.openSettings"), systemImage: "arrow.up.forward.app")
        }
        .buttonStyle(.lumenPrimary)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard openedSettings else { return }
            openedSettings = false
            networkGuard.refresh()
        }
    }
}

struct NetworkGuardExampleButton: View {
    @State private var showing = false

    var body: some View {
        Button(L("guard.guide.show")) { showing = true }
            .buttonStyle(.lumenGhost)
            .popover(isPresented: $showing) { NetworkGuardWalkthrough().frame(width: 390).padding(16) }
    }
}

/// A walkthrough of the two macOS panels. Its switch changes only the example.
struct NetworkGuardWalkthrough: View {
    enum Step { case category, permission }
    @State private var step: Step
    @State private var enabled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let blue = Color(red: 0.47, green: 0.73, blue: 1)

    init(step: Step = .category) {
        _step = State(initialValue: step)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L("guard.guide.example")).font(.lumenRowTitle)
                Spacer()
                Text(L(step == .category ? "guard.guide.one" : "guard.guide.two"))
                    .font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
            }
            VStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "gearshape.fill").accessibilityHidden(true)
                    Text(L(step == .category ? "guard.guide.pane" : "guard.guide.category"))
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                }
                .foregroundStyle(Theme.textSecondary).padding(.horizontal, 14).padding(.vertical, 10)
                Divider()
                HStack(spacing: 12) {
                    if step == .category {
                        Image(systemName: "network").font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color(red: 0.16, green: 0.40, blue: 0.65), in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityHidden(true)
                        Text(L("guard.guide.category")).font(.lumenRowTitle)
                    } else {
                        if let icon = NSApp.applicationIconImage {
                            Image(nsImage: icon).resizable().frame(width: 36, height: 36).accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: "Lumen").font(.lumenRowTitle)
                            Text(verbatim: "Lumen network guard").font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    Spacer(minLength: 4)
                    if step == .category {
                        Button { step = .permission } label: {
                            Image(systemName: "info.circle").font(.system(size: 23, weight: .medium))
                                .foregroundStyle(blue).frame(width: 44, height: 36)
                                .background(blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(blue.opacity(0.7)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("guard.guide.info"))
                        .accessibilityIdentifier("guard-example-info")
                    } else {
                        Toggle(L("guard.guide.toggle"), isOn: $enabled)
                            .toggleStyle(.switch).labelsHidden().tint(.blue)
                            .padding(6)
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(blue.opacity(0.7)))
                            .accessibilityIdentifier("guard-example-switch")
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 67)
                .background(.white.opacity(0.055), in: Rectangle())
            }
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline))
            Text(L(step == .category ? "guard.guide.click" : enabled ? "guard.guide.finish" : "guard.guide.turnOn"))
                .font(.lumenBody).foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            if step == .permission {
                Button(L("guard.guide.back")) { step = .category; enabled = false }
                    .buttonStyle(.plain).foregroundStyle(blue).font(.lumenSecondary)
            }
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(16)
        .background(Theme.raisedInset, in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Theme.hairline))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: step)
    }
}
