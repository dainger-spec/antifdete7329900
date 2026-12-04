import AppKit
import BrowserCore
import SwiftUI

/// Choose where this device syncs to and run a sync.
///
/// Lumen account = the account server, with this Mac's device token (`AccountSync`; offered while this
/// Mac is signed in). Folder = local-only transport (no server). Own server = client for
/// docs/SYNC_SERVER_API.md, its address and token typed in.
struct SyncSettingsView: View {
    /// Shown as a section of Settings: the page alone, without the sheet's title and Done.
    var embedded = false
    enum Mode: String, CaseIterable, Identifiable {
        case off, account, folder, server
        var id: String { rawValue }
        var labelKey: String {
            switch self {
            case .off: return "sync.mode.off"
            case .account: return "sync.mode.account"
            case .folder: return "sync.mode.folder"
            case .server: return "sync.mode.server"
            }
        }
    }

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @State private var mode: Mode = .off
    @State private var server = SyncServerDraft()
    @State private var loaded = false
    @State private var confirmingOff = false
    /// What is wrong with the server's address, and the address it was found in: said under the
    /// field while that is what the field holds (`addressProblem`).
    @State private var serverProblem: (address: String, text: String)?

    var body: some View {
        if embedded {
            SettingsPage(title: L("settings.section.sync"), subtitle: L("settings.sync.subtitle")) {
                rows
            }
            .onAppear(perform: load)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                SheetHeader(title: L("sync.title"), subtitle: L("settings.sync.subtitle"))
                ScrollView {
                    rows
                        .padding(.horizontal, 24)
                        .padding(.bottom, 18)
                }
                .scrollBounceBehavior(.basedOnSize)
                SheetFooter {
                    Button(L("common.done")) {
                        // A server typed and not saved is saved: Return closed the sheet without it.
                        // One that cannot be saved keeps the sheet open, with why under it.
                        if mode == .server, serverChanged, !server.address.isEmpty {
                            guard saveServer() else { return }
                        }
                        dismiss()
                    }
                        .buttonStyle(.lumenPrimary)
                        .keyboardShortcut(.defaultAction)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.closeSync))
                        #endif
                }
            }
            .sheetFrame(width: 620, height: 640)
            // Esc closes it as well: Done was Return only.
            .onExitCommand { dismiss() }
            .background(Theme.raised)
            .onAppear(perform: load)
        }
    }

    /// The design's page: where to (off, a folder, a server) and its place, the last sync with
    /// "Sync now", and what is synced. The same actions as ever.
    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingRow(L("sync.to"), detail: modeDetail, effect: .now) {
                LumenSegmented(selection: $mode, options: modes.map { (value: $0, title: L($0.labelKey)) })
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(L("sync.to"))
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.destinations))
                    #endif
            }
            .onChange(of: mode) { oldValue, newValue in
                // Off forgets the folder or the server and its token: asked first.
                if newValue == .off, model.syncTarget != nil {
                    mode = oldValue
                    confirmingOff = true
                }
            }
            .confirmationDialog(L("sync.off.title"), isPresented: $confirmingOff, titleVisibility: .visible) {
                Button(L("sync.off.confirm"), role: .destructive) {
                    model.clearSyncTarget()
                    mode = .off
                }
                Button(L("common.cancel"), role: .cancel) {}
            } message: {
                Text(L("sync.off.message"))
            }

            switch mode {
            case .off:
                EmptyView()
            case .account:
                SettingsCaption(L("sync.mode.account"))
                SettingRow(L("sync.account.row"), detail: accountRowDetail, effect: nil) {
                    if model.syncTarget == .account && !model.accountSyncOffered {
                        if model.license.isConfigured {
                            Button(L("sync.account.openSettings")) {
                                if !embedded { dismiss() }
                                model.settingsReveal = nil
                                model.settingsSection = .account
                                if !embedded { openSettings() }
                            }
                            .buttonStyle(.lumenSecondary)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.account))
                            #endif
                        }
                    } else if model.syncTarget == .account {
                        Label(L("sync.account.on"), systemImage: "checkmark")
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.running)
                    } else {
                        Button(L("sync.account.turnOn")) { model.setSyncThroughAccount() }
                            .buttonStyle(.lumenSecondary)
                            .disabled(!model.accountSyncOffered)
                    }
                }
                Text(L("sync.account.note"))
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
            case .folder:
                SettingsCaption(L("sync.folder.label"))
                SettingRow(L("sync.folder.row"), detail: L("sync.folder.note"), effect: nil) {
                    HStack(spacing: 10) {
                        Text(folderPath ?? L("sync.folder.none"))
                            .font(.lumenBody)
                            .foregroundStyle(folderPath == nil ? Theme.textTertiary : Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 220, alignment: .trailing)
                            .help(folderPath ?? "")
                        Button(L("sync.folder.choose"), action: chooseFolder)
                            .buttonStyle(.lumenSecondary)
                    }
                }
            case .server:
                SettingsCaption(L("sync.mode.server"))
                SettingRow(L("sync.server.url"), detail: nil, effect: nil) {
                    TextField(L("sync.server.url"), text: $server.address, prompt: Text(verbatim: ""))
                        .lumenField("https://sync.example.com", isEmpty: server.address.isEmpty) // l10n: not text
                        .frame(width: 280)
                        .onSubmit { saveServer() }
                }
                SettingRow(L("sync.server.token"), detail: nil, effect: nil) {
                    SecureField(L("sync.server.token"), text: $server.token, prompt: Text(verbatim: ""))
                        .lumenField()
                        .frame(width: 280)
                        .onSubmit { saveServer() }
                }
                if let serverProblem, serverProblem.address == server.address {
                    Label(serverProblem.text, systemImage: "exclamationmark.triangle.fill")
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 6)
                }
                HStack(alignment: .top, spacing: 16) {
                    Text(L("sync.server.note"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !serverChanged, !server.address.isEmpty {
                        Label(L("sync.server.saved"), systemImage: "checkmark")
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.running)
                    }
                    Button(L("sync.server.save")) { saveServer() }
                        .buttonStyle(.lumenSecondary)
                        .disabled(server.address.isEmpty || !serverChanged)
                }
                .padding(.bottom, 6)
                // A server of one's own lists no vaults: a Mac that brings this vault back from it is
                // asked for the vault's ID ("I already have a vault"), so it is here to be noted.
                if case .server? = model.syncTarget, let vaultID = model.syncVaultID {
                    SettingRow(L("sync.vaultID.row"), detail: L("sync.vaultID.detail"), effect: nil) {
                        VStack(alignment: .trailing, spacing: 6) {
                            Text(verbatim: vaultID.uuidString)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(Theme.textSecondary)
                                .textSelection(.enabled)
                                .lineLimit(1)
                            Button(L("sync.vaultID.copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(vaultID.uuidString, forType: .string)
                            }
                            .buttonStyle(.lumenSecondary)
                        }
                    }
                }
            }

            SettingsCaption(L("sync.status"))
            if showsSavedDestination {
                let line = model.currentSyncLine
                // A previous hold can expire while the account needs attention.
                let clock = model.lastSyncStatus?.heldUntil.map(SyncLine.hold) ?? line
                SyncClock(line: clock) { now in statusRow(line, at: now) }
            } else {
                Text(L("sync.status.chooseDestination"))
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 8)
            }

            if showsSavedDestination, let target = model.syncTarget, !model.isSyncInProgress {
                SyncCopiesView(target: target, status: model.lastSyncStatus)
            }
            SettingsCaption(L("sync.what"))
            SettingRow(L("sync.what.row"), detail: L("sync.footer"), effect: nil) { EmptyView() }
        }
        .disabled(model.isSyncInProgress)
    }

    /// The places offered: the Lumen account while this Mac is signed in to one — or while it is the
    /// place chosen, so that it shows what it is and why it waits.
    private var modes: [Mode] {
        Mode.allCases.filter { $0 != .account || model.accountSyncOffered || model.syncTarget == .account }
    }

    /// What the chosen place is, under "Sync to".
    private var modeDetail: String {
        switch mode {
        case .off: return L("sync.off.note")
        case .account: return L("sync.to.account.detail")
        case .folder: return L("sync.to.folder.detail")
        case .server: return L("sync.to.server.detail")
        }
    }

    /// Under "Sync through the account": why it does not go when this Mac is not signed in.
    private var accountRowDetail: String {
        if model.accountSyncOffered { return L("sync.account.row.detail") }
        if !model.license.isConfigured { return L("sync.account.unavailableBuild") }
        if model.license.record.isSignedIn { return L("sync.account.disabled") }
        return String(format: L("sync.account.signedOut"), L("settings.section.account"))
    }

    /// The account page on the site (its quota and what is used, and "delete sync data").
    private var accountPage: URL? { model.license.configuration?.site("/account") }

    private var folderPath: String? {
        if case let .folder(_, path) = model.syncTarget { return path }
        return nil
    }

    /// Never offer to retry against the old destination while the user edits a new one.
    private var showsSavedDestination: Bool {
        switch (mode, model.syncTarget) {
        case (.off, nil), (.folder, .folder?), (.account, .account?): return true
        case (.server, .server?): return !serverChanged
        default: return false
        }
    }

    private func statusRow(_ line: SyncLine, at now: Date) -> some View {
        let status = model.syncTarget == nil ? nil : model.lastSyncStatus
        let held = line.isHeld(at: now)
        let canRetry = line.needsAttention && !held && line != .attention(.conflicts) && line != .attention(.review)
        return SettingCustomRow(line.title(at: now)) {
            if let success = status?.lastSuccess {
                Text(String(format: L("sync.status.lastSuccess"), success.shown(date: .abbreviated, time: .shortened)))
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let status, !model.isSyncInProgress {
                Text(Self.statusText(status, at: now))
                    .font(.lumenBody)
                    .foregroundStyle(line.needsAttention ? Theme.warning : Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.syncTarget == .account, model.accountSyncOffered, (status.overQuota ?? 0) > 0, let page = accountPage {
                    Button(L("sync.account.openPage")) { SystemOpen.openWebsite(page) }
                        .buttonStyle(.lumenSecondary)
                        .padding(.top, 4)
                }
            }
            if model.syncTarget != nil && line != .accountNeeded && model.hasRunningProfiles {
                Text(L("sync.stopFirst"))
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.top, 2)
            }
        } control: {
            HStack(spacing: 8) {
                if model.isSyncInProgress { ProgressView().controlSize(.small) }
                if line != .accountNeeded {
                    Button(canRetry ? L("sync.status.retry") : L("sync.now")) { Task { await model.syncNow() } }
                        .buttonStyle(.lumenSecondary)
                        .disabled(model.syncTarget == nil || model.isWorking || model.hasRunningProfiles || held)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.sync))
                        #endif
                }
            }
        }
    }

    static func statusText(_ status: DeviceSettings.SyncStatus, at now: Date) -> String {
        let when = status.date.shown(date: .abbreviated, time: .shortened)
        let attempt = String(format: L("sync.status.attempt"), when) + "\n"
        if let until = status.heldUntil {
            return attempt + (until > now ? AccountSyncText.onHold(until) : L("sync.status.resumed"))
        }
        if let error = status.error { return attempt + error }
        var parts = [String(format: L("sync.status.uploaded"), status.pushed),
                     String(format: L("sync.status.downloaded"), status.pulled)]
        if status.merged > 0 { parts.append(String(format: L("sync.status.merged"), status.merged)) }
        var lines = [parts.joined(separator: " · ")]
        // Quota and size are reasons within the deferred total.
        var deferred: [String] = []
        if status.deferred > 0 { deferred.append(String(format: L("sync.status.deferred"), status.deferred)) }
        if let count = status.overQuota { deferred.append(String(format: L("sync.status.overQuota"), count)) }
        if let count = status.tooLarge { deferred.append(String(format: L("sync.status.tooLarge"), count)) }
        if !deferred.isEmpty { lines.append(deferred.joined(separator: " · ")) }
        if status.conflicts > 0 { lines.append(String(format: L("sync.status.conflicts"), status.conflicts)) }
        if let count = status.unreadable { lines.append(String(format: L("sync.status.unreadable"), count)) }
        if let count = status.settingsToReview { lines.append(String(format: L("sync.status.review"), count)) }
        if (status.overQuota ?? 0) > 0 { lines.append(L("sync.account.overQuota")) }
        let synced = (status.issue == nil ? "" : attempt) + lines.joined(separator: "\n")
        // Whose master password a new device joins with (SyncReport.PasswordHeader).
        switch status.passwordHeader {
        case .published?: return synced + "\n" + L("sync.status.passwordPublished")
        case .newerElsewhere?: return synced + "\n" + L("sync.status.passwordNewerElsewhere")
        case .differentElsewhere?: return synced + "\n" + L("sync.status.passwordDifferentElsewhere")
        case .same?, nil: return synced
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        switch model.syncTarget {
        case .none: mode = .off
        case .account: mode = .account
        case .folder: mode = .folder
        case let .server(url, savedToken):
            mode = .server
            server.address = url.absoluteString
            server.token = savedToken
        }
    }

    /// What is typed is not what is saved.
    private var serverChanged: Bool {
        guard case let .server(url, savedToken)? = model.syncTarget else { return true }
        return url.absoluteString != server.address.trimmingCharacters(in: .whitespaces) || savedToken != server.token
    }

    /// Saves the server as typed; false when its address cannot be one, said under the field. A
    /// bare host ("sync.example.com") is taken as https, the only scheme allowed.
    @discardableResult
    private func saveServer() -> Bool {
        var address = server.address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return false }
        if !address.contains("://") {
            address = "https://" + address
            server.address = address
        }
        if let problem = Self.addressProblem(address) {
            serverProblem = (address, problem)
            return false
        }
        guard (try? HTTPSyncTransport.validateToken(server.token)) != nil else {
            serverProblem = (address, L("sync.server.error.token"))
            return false
        }
        serverProblem = nil
        model.setSyncServer(baseURL: address, token: server.token)
        return true
    }

    /// What `HTTPSyncTransport.validate` would refuse in the address, in the interface's language:
    /// its own reasons are English («Недопустимые настройки (sync server URL must use https).»), and
    /// they went to the Profiles window's alert, behind this sheet, where nobody saw them.
    static func addressProblem(_ address: String) -> String? {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else {
            return L("sync.server.error.address")
        }
        guard scheme == "https" else { return L("sync.server.error.https") }
        guard url.query == nil, url.fragment == nil, url.user == nil, url.password == nil else { return L("sync.server.error.extra") }
        return nil
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = L("sync.folder.panel")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.setSyncFolder(url)
    }
}

/// A dated summary of matching profile files. A missing receipt cannot establish
/// whether an older copy is still present at the destination.
struct SyncCopiesView: View {
    let target: DeviceSettings.SyncTarget
    let status: DeviceSettings.SyncStatus?

    private var destination: String {
        switch target {
        case .account: return L("sync.mode.account")
        case .folder: return L("sync.mode.folder")
        case .server: return L("sync.mode.server")
        }
    }

    private func title(_ kind: ProfileSyncFile) -> String {
        switch kind {
        case .config: return L("sync.copies.settings")
        case .bookmarks: return L("inspector.bookmarks")
        case .history: return L("inspector.history")
        case .passwords: return L("editor.section.passwords")
        case .cookies: return L("editor.cookies")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsCaption(L("sync.copies.title"))
            if let status, let copies = status.copies {
                Text(String(format: L("sync.copies.when"), status.date.shown(date: .abbreviated, time: .shortened)))
                    .foregroundStyle(Theme.textSecondary)
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                    GridRow {
                        Text(L("sync.copies.kind")).frame(maxWidth: .infinity, alignment: .leading)
                        Text(L("sync.copies.local"))
                        Text(destination)
                    }
                    .foregroundStyle(Theme.textTertiary)
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(ProfileSyncFile.allCases, id: \.self) { kind in
                        let count = copies[kind.rawValue]
                        let local = count?.local ?? 0
                        let confirmed = count?.confirmed ?? 0
                        GridRow {
                            Text(title(kind))
                            Text(String(local)).gridColumnAlignment(.trailing)
                            Text(String(confirmed)).gridColumnAlignment(.trailing)
                                .foregroundStyle(confirmed < local ? Theme.warning : Theme.textPrimary)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(String(format: L("sync.copies.spoken"), title(kind), local, destination, confirmed))
                    }
                }
                .font(.lumenBody)
                .monospacedDigit()
                .foregroundStyle(Theme.textPrimary)
                Text(L("sync.copies.note"))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L("sync.copies.unknown"))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.lumenSecondary)
        .padding(.bottom, 10)
    }
}
