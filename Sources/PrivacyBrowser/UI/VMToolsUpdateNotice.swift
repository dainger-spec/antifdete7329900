import BrowserCore
import SwiftUI

struct VMToolsUpdateLayout<Screen: View, Notice: View>: View {
    @ViewBuilder var screen: Screen
    @ViewBuilder var notice: Notice

    var body: some View {
        VStack(spacing: 0) {
            screen
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            notice
        }
        .background(Theme.backdrop)
        .ignoresSafeArea(.container, edges: .top)
    }
}

struct VMToolsUpdateNotice: View {
    @ObservedObject var center: VMCenter
    @ObservedObject var license: LicenseModel
    @AppStorage("vm.tools.dismissedUpdate") private var dismissedVersion = 0
    @State private var expanded = false

    var body: some View {
        if VMCenter.availability == .available,
           (!license.isConfigured || license.record.isSignedIn),
           license.allowsVirtualMachines,
           case .ready(let base) = center.setup,
           base.hasToolsUpdate,
           let installed = base.toolsVersion,
           dismissedVersion != VMGuestTools.version {
            VMToolsUpdateCard(installedVersion: installed, expanded: expanded,
                              baseOpen: center.activity == .guestSetup, canOpen: center.activity == nil,
                              problem: expanded ? center.setupError?.text : nil,
                              details: { expanded.toggle() },
                              update: {
                                  expanded = true
                                  center.openBase(online: false)
                              },
                              dismiss: {
                                  expanded = false
                                  dismissedVersion = VMGuestTools.version
                              })
        }
    }
}

struct VMToolsUpdateCard: View {
    let installedVersion: Int
    let expanded: Bool
    let baseOpen: Bool
    let canOpen: Bool
    var problem: String?
    let details: () -> Void
    let update: () -> Void
    let dismiss: () -> Void

    private var legacyTools: Bool { installedVersion < VMGuestTools.readOnlyToolsFrom }

    var body: some View {
        LumenBanner(tone: .info) {
            VStack(alignment: .leading, spacing: 14) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        heading
                        Spacer(minLength: 8)
                        actions.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        heading
                        actions
                    }
                }
                if expanded {
                    Rectangle().fill(Theme.divider).frame(height: 1)
                    VStack(alignment: .leading, spacing: 10) {
                        step(1, "vm.tools.update.step.base")
                        step(2, legacyTools ? "vm.tools.update.step.legacy" : "vm.tools.update.step.finder")
                        step(3, legacyTools ? "vm.tools.update.step.legacyClose" : "vm.tools.update.step.finish")
                        if let problem {
                            Text(problem)
                                .font(.lumenSecondary)
                                .foregroundStyle(Theme.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("vm-tools-update")
    }

    private var heading: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: "arrow.down.to.line.circle")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(L("vm.tools.update.title"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(String(format: L("vm.tools.update.version"), installedVersion, VMGuestTools.version))
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textSecondary)
                    .monospacedDigit()
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actions: some View {
        HStack(spacing: 7) {
            Button(expanded ? L("vm.tools.update.collapse") : L("vm.tools.update.details"), action: details)
                .buttonStyle(.lumenGhost)
                .accessibilityIdentifier("vm-tools-update-details")
            Button(baseOpen ? L("vm.tools.update.baseOpen") : L("vm.tools.update.open"), action: update)
                .buttonStyle(.lumenPrimary)
                .disabled(!canOpen)
                .accessibilityIdentifier("vm-tools-update-open-base")
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(LumenIconButtonStyle(size: 26))
                .help(L("vm.tools.update.dismiss"))
                .accessibilityLabel(L("vm.tools.update.dismiss"))
        }
    }

    private func step(_ number: Int, _ key: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(number.formatted(.number.locale(Localization.locale)))
                .font(.lumenSecondary)
                .monospacedDigit()
                .foregroundStyle(Theme.accent)
                .frame(width: 16, alignment: .leading)
                .accessibilityHidden(true)
            Text(L(key))
                .font(.lumenBody)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
