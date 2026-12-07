import AppKit
import BrowserCore
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    /// The Profiles window comes in a moment after the vault opens: "Vault open" shows meanwhile,
    /// while the eclipses part (the design's unlock). No click is asked for; any key or click goes
    /// on at once, and under Reduce Motion (or with the animations off) it is not shown at all
    /// (the owner, 1 November: a second twenty times a day is a price too).
    @State private var showsProfiles = false
    /// The launch screen is opening: the window's screens come in over it (WelcomeSplash).
    @State private var welcomeOpening = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let minimumHeight: CGFloat = 560
    /// How long "Vault open" shows before the profiles.
    static let openPause: UInt64 = 400_000_000

    var body: some View {
        ZStack {
            if let welcome = model.welcome, !model.welcomeFinished, welcome.firstLaunch {
                // The first launch: the launch screen, before the first screen (WelcomeSplash). Its
                // button opens it; when that is over it goes.
                welcomeSplash(welcome)
            }
            if showsScreens {
                // At the first launch, over the launch screen while it opens, as the prototype has it.
                screens
                    .scaleEffect(screensUnderWelcome && !welcomeOpening && !Motion.isReduced(reduceMotion) ? 0.98 : 1)
                    .transition(welcomeArriving)
                    .zIndex(1)
            }
            if let welcome = model.welcome, !model.welcomeFinished, !welcome.firstLaunch {
                // A start with a vault: the lock screen is there from the start, under the launch
                // screen, its password's field holding the keyboard. The launch screen takes no
                // focus: a key opens it and goes on to the field, so a password typed at once is
                // typed whole (it swallowed the first key). It opens by itself, at a key or a
                // click, fading off the lock screen as that scales in from 98 %.
                welcomeSplash(welcome)
                    .zIndex(2)
            }
        }
        .onAppear { showsProfiles = model.phase == .unlocked }
        .onChange(of: model.phase) { _, phase in
            guard phase == .unlocked else {
                showsProfiles = false
                return
            }
            guard !Motion.isReduced(reduceMotion) else {
                showsProfiles = true
                return
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: Self.openPause)
                if model.phase == .unlocked { showProfiles() }
            }
        }
        .frame(minWidth: ProfilesScreen.minimumWindowWidth, minHeight: Self.minimumHeight)
        .background(Theme.surface)
        // Every sheet of the window takes the size it asks for, but never more than this room.
        .providesSheetRoom()
        .tint(Theme.accentFill)
        .alert(model.errorAlertTitle, isPresented: Binding(get: { model.errorMessage != nil },
                                                       set: { if !$0 { model.errorMessage = nil } })) {
            if let id = model.archiveRecoveryProfile {
                Button(L("webdata.recovery.restore")) { Task { await model.recoverProfileArchive(id) } }
                Button(L("common.cancel"), role: .cancel) {}
            } else {
                Button(L("common.ok"), role: .cancel) {}
            }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    /// The launch screen of this start, before the window's screens or over them.
    private func welcomeSplash(_ welcome: WelcomeLaunch.Decision) -> some View {
        WelcomeSplash(greeting: .interfaceGreeting, firstLaunch: welcome.firstLaunch,
                      opening: { openFromWelcome() }, finished: { model.welcomeFinished = true },
                      overScreens: !welcome.firstLaunch)
            // Its window closed meanwhile: a window opened again starts at the first screen.
            .onDisappear { model.welcomeFinished = true }
    }

    /// The window's screens are in: with no launch screen or once it has gone; at the first launch
    /// once it opens; on a start with a vault from the start, under it.
    private var showsScreens: Bool {
        guard let welcome = model.welcome, !model.welcomeFinished else { return true }
        return !welcome.firstLaunch || welcomeOpening
    }

    /// The launch screen is over the window's screens now (a start with a vault).
    private var screensUnderWelcome: Bool {
        guard let welcome = model.welcome else { return false }
        return !welcome.firstLaunch && !model.welcomeFinished
    }

    private var lockPhase: EclipseLight.Phase {
        if model.phase == .unlocked { return .open }
        return model.isWorking ? .busy : .idle
    }

    private func showProfiles() {
        if model.phase == .unlocked { showsProfiles = true }
    }

    /// The window's screens: the first launch's, the lock screen, "Vault open", the profiles.
    private var screens: some View {
        ZStack {
            if model.phase == .unlocked && showsProfiles && model.firstRunSteps.isEmpty {
                ProfileListView().transition(.opacity)
            } else {
                // One backdrop for setup, unlock and "open": its eclipses close in while the
                // password is checked and part when the vault opens.
                LockBackdrop(phase: lockPhase) {
                    switch model.phase {
                    case .recovering:
                        VStack(spacing: 18) {
                            if let message = model.moveRecoveryError {
                                Text(L("restore.recovery.title")).font(.title2.weight(.semibold))
                                Text(message)
                                    .foregroundStyle(Theme.textSecondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                LockActionButton(title: L("restore.recovery.retry")) { model.resumeVaultMove() }
                                    .keyboardShortcut(.defaultAction)
                                LockLink(title: L("index.reveal")) { model.revealVaultFolder() }
                            } else {
                                ProgressView().controlSize(.small)
                                Text(L("restore.bringing.checking"))
                            }
                        }
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                        .padding(24)
                    case .setup where !model.accountStepDone:
                        // The first launch: sign in and connect this Mac, then the master password
                        // (the owner's order, CONTRACT §10.1); no way past it — without a connected
                        // Mac no profile can be made (§8.4).
                        SignInFlow(license: model.license, onFinished: { model.accountStepDone = true }, standalone: false)
                            .transition(.opacity)
                    case .setup: SetupView().transition(.opacity)
                    case .locked: UnlockView().transition(.opacity)
                    // The first run's Touch ID and protection steps, before the profiles (FirstRun).
                    case .unlocked where !model.firstRunSteps.isEmpty: FirstRunView().transition(.opacity)
                    case .unlocked: VaultOpenView().transition(.opacity)
                    }
                }
                .transition(.opacity)
                .overlay {
                    // "Vault open": a key or a click goes on to the profiles at once.
                    if model.phase == .unlocked && !showsProfiles && model.firstRunSteps.isEmpty {
                        SkipLayer(skip: { showProfiles() })
                    }
                }
            }
        }
        .animation(Theme.appearAnimation, value: model.phase)
        .animation(Theme.appearAnimation, value: model.firstRunSteps)
        .animation(.easeOut(duration: 0.25), value: showsProfiles)
    }

    /// The opening (the owner's "then it opens smoothly"): the launch screen eases up and fades by
    /// itself while the window's first screen scales in from 98 % and fades in over it, 0.6 s on the
    /// design's entry curve; under Reduce Motion a cross-fade.
    private func openFromWelcome() {
        let animation: Animation = Motion.isReduced(reduceMotion)
            ? .easeOut(duration: WelcomeTiming.reducedOpening) : Motion.entry(duration: WelcomeTiming.opening)
        withAnimation(animation) {
            welcomeOpening = true
        }
    }

    private var welcomeArriving: AnyTransition {
        if Motion.isReduced(reduceMotion) { return .opacity }
        return .asymmetric(insertion: AnyTransition.scale(scale: 0.98).combined(with: .opacity), removal: .identity)
    }
}

/// Over "Vault open": any key or click calls `skip`. It takes the keyboard's focus while it is
/// there, without a focus ring; VoiceOver does not meet it (the moment is short and goes on alone).
private struct SkipLayer: View {
    let skip: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(perform: skip)
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(phases: .down) { _ in
                skip()
                return .handled
            }
            .onAppear { focused = true }
            .accessibilityHidden(true)
    }
}

/// The Profiles window once unlocked: builds `ProfilesScreen`'s rows from the app model and owns
/// the sheets its actions open.
struct ProfileListView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    private struct EditorRequest: Identifiable {
        let target: ProfileEditorView.Target
        let topic: ProfileEditorForm.Topic
        var id: String { target.id }
        static var new: Self { Self(target: .new, topic: .profile) }
    }
    @State private var editing: EditorRequest?
    @State private var created: (id: UUID, launch: Bool)?
    @State private var revealCreated: UUID?
    @State private var passwordsFor: ProfileSummary?
    @State private var importingCookiesFor: ProfileSummary?
    /// "New warm-up" asked for from the list (a profile's menu, the selection's bar): the Warm-up
    /// section opens with these profiles ticked.
    @State private var warmUpRequest: WarmUpNewRequest?
    @State private var restoringFor: ProfileSummary?
    @State private var duplicating: ProfileSummary?
    @State private var whatSitesSeeFor: ProfileSummary?
    @State private var exporting: ProfileSummary?
    @State private var exportingCookies: ProfileSummary?
    /// "Restore Cookies from a Snapshot…" (`CookieSnapshotsView`).
    @State private var cookieSnapshotsFor: ProfileSummary?
    @State private var importingProfile = false
    @State private var pendingDelete: ProfileSummary?
    /// A kept deleted profile (R3) the person asked to remove for good: confirmed first.
    @State private var removingDeleted: ProfileRepository.KeptDeletedProfile?
    @State private var changingPassword = false
    @State private var showingSync = false
    /// "Sign in" from a license's banner: the sign-in over the Profiles window.
    @State private var signingIn = false
    @State private var showingGuard = false
    @State private var showingAutomation = false
    @State private var guidePage: QuickGuide.Page?
    @State private var afterGuide: (() -> Void)?
    @State private var projectSheet: ProjectSheet.Request?
    @State private var editingCollection: SavedProfileFilter?
    @State private var removingCollection: SavedProfileFilter?
    @State private var filter: ProfileFilter = .all
    @State private var search = ""
    /// What a profile whose proxy does not work says; "Show in Proxies" goes from it to the
    /// window's Proxies section, with that proxy selected.
    @State private var proxySheet: ProxySheet?
    /// The window's section (the profiles, or the proxy list), and the proxies selected there.
    @State private var section: ProfilesSection = .profiles
    @State private var proxySelection: Set<UUID> = []
    @State private var assigningProxies: ProxyAssignView.Request?
    /// The selection whose tags are being changed (`ProfileTagsView`).
    @State private var renamingTag: ProfileTagRenameSheet.Request?
    @State private var tagging: ProfileTagsView.Request?
    @StateObject var tagDrag = ProfileTagDrag()
    /// The order of the list's rows, as the person left it.
    @AppStorage("profiles.order") private var order: ProfileListOrder = .created
    /// Profiles of the selection waiting for the one confirmation that deletes them all.
    @State private var pendingBulkDelete: [UUID] = []
    /// The inspector at the window's right, as the person left it.
    @AppStorage("profiles.inspector") private var showsInspector = true
    @ObservedObject private var networkGuard = NetworkGuard.shared

    var body: some View {
        VMToolsUpdateLayout {
            screen
        } notice: {
            if let center = model.virtualMachines {
                VMToolsUpdateNotice(center: center, license: model.license)
            }
        }
            .environment(\.tagColors, model.tagColors)
            .onChange(of: model.renamedTag) { _, edit in
                if let edit, filter.tagName?.caseInsensitiveCompare(edit.source) == .orderedSame {
                    filter = .tag(edit.target)
                }
            }
            .onChange(of: model.savedFilters) {
                if case .saved(let current) = filter {
                    filter = model.savedFilters.first(where: { $0.id == current.id }).map(ProfileFilter.saved) ?? .all
                }
            }
            .sheet(item: $guidePage, onDismiss: {
                let next = afterGuide
                afterGuide = nil
                if model.phase == .unlocked { next?() }
            }) { page in
                QuickGuide(rows: rows, sync: syncLine, actions: actions, report: {
                    model.settingsReveal = nil
                    model.settingsSection = .diagnostics
                    openSettings()
                }, follow: { next in
                    afterGuide = next
                    guidePage = nil
                }, page: page)
            }
            .sheet(item: $projectSheet) { request in
                ProjectSheet(request: request, model: model)
            }
            .sheet(item: $editingCollection) { initial in
                ProfileCollectionEditor(initial: initial, rows: rows, existing: model.savedFilters, save: { rule in
                    try model.saveFilter(rule)
                    selectCollection(rule)
                    editingCollection = nil
                }, cancel: { editingCollection = nil })
            }
            .alert(L("collection.delete"), isPresented: Binding(
                get: { removingCollection != nil }, set: { if !$0 { removingCollection = nil } }
            ), presenting: removingCollection) { rule in
                Button(L("common.cancel"), role: .cancel) {}
                Button(L("common.delete"), role: .destructive) {
                    do { try model.removeFilter(rule.id) }
                    catch { model.showError(errorText(error)) }
                }
            } message: { rule in
                Text(String(format: L("collection.delete.message"), rule.name))
            }
            .sheet(item: $editing, onDismiss: finishCreation) { request in
                ProfileEditorView(target: request.target, initialTopic: request.topic) { id, launch in created = (id, launch) }
                    .environment(\.tagColors, model.tagColors)
            }
            .sheet(item: $passwordsFor) { profile in PasswordListView(profile: profile) }
            .sheet(item: $importingCookiesFor) { profile in CookieImportView(profile: profile) }
            // What it changes reaches the inspector through the journal (`AppModel.recordInJournal`).
            .sheet(item: $restoringFor) { profile in RestorePointsView(profile: profile) }
            .sheet(item: $duplicating) { profile in DuplicateProfileView(profile: profile) }
            .sheet(item: $whatSitesSeeFor) { profile in
                WhatSitesSeeView(name: profile.name, snapshot: WhatSitesSee(profileID: profile.id, manager: { model.manager },
                                                                            launch: { await model.launch($0) }),
                                 // The profile's check, on the same snapshot: the panel opens on it.
                                 check: { taken in ProfileCheckRun(profileID: profile.id, snapshot: taken, model: { [weak model] in model }) },
                                 showProxy: model.details[profile.id]?.proxyIdentity == nil ? nil : {
                                     let identity = model.details[profile.id]?.proxyIdentity
                                     let entry = identity.flatMap { identity in
                                         model.proxyList?.entries.first { ProxyList.identity(of: $0.proxy) == identity }
                                     }
                                     showProxies(selecting: entry.map { [$0.id] } ?? [])
                                 })
            }
            .sheet(item: $exporting) { profile in ProfileExportView(profile: profile) }
            .sheet(item: $exportingCookies) { profile in CookieExportView(profile: profile) }
            .sheet(item: $cookieSnapshotsFor) { profile in CookieSnapshotsView(profile: profile) }
            .sheet(isPresented: $importingProfile) { ProfileImportView() }
            // "Passwords…" in a browser window's AutoFill list.
            .onReceive(model.$passwordsRequest.compactMap { $0 }) { profile in
                passwordsFor = profile
                model.passwordsRequest = nil
            }
            .sheet(isPresented: $changingPassword) { ChangePasswordView() }
            // §10.1, later: the master password just typed is the account's password or the license's
            // key — said, with the action to change it beside the text.
            .alert(L("license.masterPassword.warningTitle"),
                   isPresented: Binding(get: { model.masterPasswordWarning != nil }, set: { if !$0 { model.masterPasswordWarning = nil } })) {
                Button(L("license.masterPassword.change")) {
                    model.masterPasswordWarning = nil
                    changingPassword = true
                }
                Button(L("license.masterPassword.later"), role: .cancel) { model.masterPasswordWarning = nil }
            } message: {
                Text(model.masterPasswordWarning ?? "")
            }
            .sheet(isPresented: $showingSync) { SyncSettingsView() }
            .sheet(isPresented: $signingIn) {
                SignInFlow(license: model.license, onFinished: { signingIn = false }, onCancel: { signingIn = false })
                    .frame(width: 560, height: 720)
            }
            .sheet(isPresented: $showingGuard) { NetworkGuardSettingsView() }
            .sheet(isPresented: $showingAutomation) { AutomationSettingsView() }
            .confirmationDialog(String(format: L("profiles.delete.title"), pendingDelete?.name ?? ""),
                                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                                titleVisibility: .visible,
                                presenting: pendingDelete) { profile in
                Button(L("profiles.delete.confirm"), role: .destructive) {
                    Task { await model.deleteProfile(profile.id) }
                }
            } message: { profile in
                Text(Self.deletionMessage(L("profiles.delete.message"), unreadable: model.unreadableFiles(for: profile.id)))
            }
            .confirmationDialog(removingDeleted.map(KeptDeletedBox.removeTitle) ?? "",
                                isPresented: Binding(get: { removingDeleted != nil }, set: { if !$0 { removingDeleted = nil } }),
                                titleVisibility: .visible,
                                presenting: removingDeleted) { profile in
                Button(profile.broughtBack ? L("profiles.kept.removeOld") : L("profiles.kept.removeConfirm"), role: .destructive) {
                    model.removeDeletedProfileForGood(profile.id)
                }
            } message: { profile in
                Text(Self.deletionMessage(profile.broughtBack ? L("profiles.kept.removeMessage.broughtBack") : L("profiles.kept.removeMessage"),
                                          unreadable: model.unreadableFiles(for: profile.id)))
            }
            // A profile whose proxy does not work is said by the banner above the list; its check,
            // step by step, opens from there.
            .sheet(item: $proxySheet) { _ in
                ProxyProblemView { id in showProxies(selecting: [id]) }
            }
            // File › New Profile (⌘N).
            .onReceive(model.$newProfileRequest) { requested in
                guard requested else { return }
                model.newProfileRequest = false
                section = .profiles
                editing = .new
            }
            // Settings → Proxies → the list.
            .onReceive(model.$proxiesRequest) { requested in
                guard requested else { return }
                model.proxiesRequest = false
                showProxies(selecting: [])
            }
            // Add, from Settings or a .ovpn opened in the Finder: the section, which takes it.
            .onReceive(model.$proxyAddRequest) { request in
                guard request != nil, model.proxyList != nil else { return }
                showProxies(selecting: [])
            }
            // File › Scenarios, from any window: this one's section.
            .onChange(of: model.scenariosRequested) { _, _ in section = .scenarios }
            .sheet(item: $assigningProxies) { request in ProxyAssignView(request: request) }
            .sheet(item: $tagDrag.proposal) { proposal in
                let ids = Set(proposal.ids)
                ProfileTagTransfer(proposal: proposal, names: model.profiles.filter { ids.contains($0.id) }.map(\.name)) { ids, target, source in
                    model.changeTags(of: ids, adding: [target], removing: source.map { [$0] } ?? [], source: source)
                }
            }
            .sheet(item: $renamingTag) { request in
                ProfileTagRenameSheet(request: request).environmentObject(model)
            }
            .sheet(item: $tagging) { request in ProfileTagsView(request: request).environment(\.tagColors, model.tagColors) }
            // ⌘K.
            .sheet(isPresented: $model.showingPalette) {
                CommandPaletteView(commands: paletteCommands, onClose: { model.showingPalette = false })
            }
            .confirmationDialog(String(format: L("profiles.bulk.delete.title"), pendingBulkDelete.count),
                                isPresented: Binding(get: { !pendingBulkDelete.isEmpty }, set: { if !$0 { pendingBulkDelete = [] } }),
                                titleVisibility: .visible,
                                presenting: pendingBulkDelete.isEmpty ? nil : pendingBulkDelete) { ids in
                Button(L("profiles.bulk.delete.confirm"), role: .destructive) {
                    Task { await model.deleteProfiles(ids) }
                }
            } message: { ids in
                Text(Self.bulkDeletionMessage(String(format: L("profiles.bulk.delete.message"), names(ids)),
                                              unreadable: ids.compactMap { id in
                                                  summary(id).map { (name: $0.name, files: model.unreadableFiles(for: id)) }
                                              }))
            }
    }

    static func navigationCommands(_ rows: [ProfileRowItem], actions: ProfileActions,
                                   select: @escaping (ProfileFilter) -> Void) -> [CommandPaletteView.Command] {
        typealias Command = CommandPaletteView.Command
        var commands = [Command]()
        for (id, target) in [("pinned", ProfileFilter.pinned), ("recent", .recent), ("running", .running)]
            where rows.contains(where: target.includes) {
            commands.append(Command(id: "filter-\(id)", title: target.title, symbol: target.symbol,
                                    run: { select(target) }))
        }
        for tag in ProfileTags.groups(in: rows.lazy.map(\.tags)) {
            let name = tag.name
            commands.append(Command(id: "tag-\(name)", title: "#" + name, detail: L("profiles.tags"),
                                    symbol: ProfileFilter.tag(name).symbol, preferExactTitle: true, requiredPrefix: "#",
                                    run: { select(.tag(name)) }))
        }
        for row in rows {
            if row.activity == .running {
                commands.append(Command(id: "focus-\(row.id)", title: row.name + " — " + L("profiles.row.showWindow"),
                                        detail: row.paletteDetail, symbol: "macwindow", group: .profiles,
                                        opensProfileNamed: row.name, run: { actions.showWindow(row.id) }))
            }
            let pin = row.pinRank == nil
            let title = L(pin ? "profiles.row.pin" : "profiles.row.unpin") + " · " + row.name
            commands.append(Command(id: "pin-\(row.id)", title: title, detail: row.paletteDetail,
                                    symbol: pin ? "pin" : "pin.slash", group: .profiles, foundBy: title,
                                    run: { actions.setPinned([row.id], pin) }))
        }
        return commands
    }

    static func supportCommand(model: AppModel, open: @escaping () -> Void) -> CommandPaletteView.Command {
        .init(id: "report", title: L("settings.diagnostics.preview"),
              detail: L("settings.diagnostics.copy"), symbol: "doc.text.magnifyingglass", run: {
            model.settingsReveal = nil
            model.settingsSection = .diagnostics
            open()
        })
    }

    /// What the command palette (⌘K) offers: making a profile, each profile's own commands, the
    /// proxies, the warm-up queue, Lock and Sync, each section of Settings, the short report.
    private var paletteCommands: [CommandPaletteView.Command] {
        typealias Command = CommandPaletteView.Command
        let actions = self.actions
        var commands = [Command(id: "new", title: L("palette.newProfile"), symbol: "plus", shortcut: "⌘N", run: actions.newProfile)]
        let profiles = rows
        commands.append(Command(id: "projects", title: L("project.title"), symbol: "square.stack",
                                run: { projectSheet = .init() }))
        for project in model.projects {
            commands.append(Command(id: "project-\(project.id)", title: project.name, detail: L("project.title"),
                                    symbol: project.symbol, preferExactTitle: true, run: { projectSheet = .init(selected: project.id) }))
        }
        commands.append(Command(id: "new-collection", title: L("collection.new"), symbol: "folder.badge.plus", run: newCollection))
        for rule in model.savedFilters {
            commands.append(Command(id: "collection-\(rule.id)", title: rule.name, detail: L("collection.mine"),
                                    symbol: "folder", preferExactTitle: true, run: { selectCollection(rule) }))
        }
        commands += Self.navigationCommands(profiles, actions: actions) { target in
            section = .profiles
            filter = target
            search = ""
        }
        for row in profiles {
            let detail = row.paletteDetail
            switch row.activity {
            case .running:
                commands.append(Command(id: "window-\(row.id)", title: String(format: L("palette.newWindow"), row.name),
                                        detail: detail, symbol: "macwindow.badge.plus", group: .profiles, run: { actions.newWindow(row.id) }))
                commands.append(Command(id: "stop-\(row.id)", title: String(format: L("palette.stop"), row.name),
                                        detail: detail, symbol: "stop.circle", group: .profiles, run: { actions.stop(row.id) }))
            case .stopped:
                guard row.exit != .unreadable else { continue }
                commands.append(Command(id: "launch-\(row.id)", title: String(format: L("palette.launch"), row.name),
                                        detail: detail, symbol: "play.circle", group: .profiles,
                                        opensProfileNamed: row.name, run: { actions.launch(row.id) }))
            case .starting, .sealing:
                break
            }
            commands.append(Command(id: "edit-\(row.id)", title: String(format: L("palette.edit"), row.name),
                                    detail: detail, symbol: "slider.horizontal.3", group: .profiles, run: { actions.edit(row.id) }))
            commands.append(Command(id: "warm-\(row.id)", title: String(format: L("palette.warmUp"), row.name),
                                    detail: detail, symbol: "flame", group: .profiles, run: { actions.warmUp(row.id) }))
            commands.append(Command(id: "see-\(row.id)", title: String(format: L("palette.whatSitesSee"), row.name),
                                    detail: detail, symbol: "checkmark.shield", group: .profiles, run: { actions.whatSitesSee(row.id) }))
            commands.append(Command(id: "passwords-\(row.id)", title: String(format: L("palette.passwords"), row.name),
                                    detail: detail, symbol: "key", group: .profiles, run: { actions.passwords(row.id) }))
        }
        commands.append(Command(id: "proxies", title: L("palette.proxies"), symbol: "network", run: actions.openProxies))
        // A .pbprofile from another Mac or a backup: it was only in the header's ⋯ menu and the empty list.
        commands.append(Command(id: "import", title: L("profiles.menu.import"), symbol: "square.and.arrow.down", run: actions.importProfile))
        commands.append(Command(id: "warmQueue", title: L("profiles.menu.warmUpSeveral"), symbol: "flame", run: actions.warmUpQueue))
        commands.append(Command(id: "scenarios", title: L("palette.scenarios"), detail: L("palette.scenarios.detail"),
                                symbol: "play.rectangle", shortcut: "⇧⌘E", run: actions.openScenarios))
        commands.append(Command(id: "automation", title: L("profiles.menu.automation"), detail: L("palette.automation.detail"),
                                symbol: "terminal", run: actions.openAutomation))
        commands.append(Command(id: "guide", title: L("guide.title"), symbol: "map", run: actions.openGuide))
        commands.append(Command(id: "troubleshoot", title: L("guide.problems"), symbol: "stethoscope",
                                run: { guidePage = .help }))
        commands.append(Command(id: "help", title: L("menu.help"), symbol: "book", shortcut: "⌘?", run: actions.openHelp))
        if let syncNow = actions.syncNow {
            commands.append(Command(id: "sync", title: L("palette.syncNow"), symbol: "arrow.triangle.2.circlepath", run: syncNow))
        }
        commands.append(Command(id: "lock", title: L("profiles.action.lock"), symbol: "lock", run: actions.lock))
        for section in SettingsSection.allCases {
            commands.append(Command(id: "settings-\(section.rawValue)", title: String(format: L("palette.settings"), L(section.titleKey)),
                                    symbol: section.symbol, group: .settings, run: {
                model.settingsSection = section
                openSettings()
            }))
        }
        commands.append(Self.supportCommand(model: model) { openSettings() })
        return commands
    }

    /// The screen, with the sidebar's count of proxies kept current as the list changes.
    @ViewBuilder
    private var screen: some View {
        if let proxyList = model.proxyList {
            ObservingProxyList(proxies: proxyList) { list in
                profilesScreen(proxyCount: list.entries.count,
                               proxyAlerts: list.entries.filter { $0.lastCheck?.failure != nil }.count,
                               proxyEntries: list.entries)
            }
        } else {
            profilesScreen(proxyCount: nil)
        }
    }

    /// The sidebar's line about the rights (CONTRACT §17.4): nil in a build without licensing.
    private var rightsLine: RightsLine? {
        guard let state = model.license.state else { return nil }
        let line = LicenseText.sidebar(state, record: model.license.record)
        return RightsLine(title: line.title, caption: line.caption, warning: state.mode != .full)
    }

    /// Wait for the editor to close before starting. A refusal can present an
    /// alert in the main window. Keep the saved row and its Launch button in reach.
    private func finishCreation() {
        guard let result = created else { return }
        created = nil
        guard let row = rows(with: model.proxyList?.entries ?? []).first(where: { $0.id == result.id }) else { return }
        section = .profiles
        if !filter.includes(row) { filter = .all }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty && !ProfilesScreen.matches(row, query) { search = "" }
        revealCreated = result.id
        if result.launch { Task { await model.launch(result.id) } }
    }

    private func profilesScreen(proxyCount: Int?, proxyAlerts: Int = 0, proxyEntries: [ProxyListEntry] = []) -> ProfilesScreen {
        ProfilesScreen(rows: rows(with: proxyEntries), isWorking: model.isWorking, sync: syncLine,
                       filter: $filter, search: $search, revealCreated: $revealCreated, actions: actions,
                       section: $section, proxyCount: proxyCount,
                       proxies: AnyView(ProxyListView(selection: $proxySelection)),
                       virtualMachines: VMCenter.isOffered ? AnyView(VirtualMachinesView(openAccount: actions.openAccount)) : nil,
                       scenarios: AnyView(ScenariosSection()),

                       warmUp: AnyView(WarmUpSectionView(request: $warmUpRequest, openProxies: { showProxies(selecting: []) })),
                       indexNotice: model.indexNotice, revealVault: { model.revealVaultFolder() },
                       keptDeleted: model.keptDeletedProfiles,
                       bringBack: { id in Task { await model.bringBackDeletedProfile(id) } },
                       removeForGood: { removingDeleted = $0 },
                       revealKeptDeleted: { model.revealProfileFolder($0) },
                       proxyAlerts: proxyAlerts,
                       showsInspector: $showsInspector,
                       order: $order,
                       inspectorInfo: { id in
                           let details = model.details[id]
                           // The proxy list's last check of the profile's proxy: its city and latency.
                           let check = details?.proxyIdentity.flatMap { identity in
                               proxyEntries.first { ProxyList.identity(of: $0.proxy) == identity }?.lastCheck
                           }
                           return InspectorInfo(details: details, counts: model.inspectorCounts[id], proxyCheck: check,
                                                webDriver: model.webDriverInfo(for: id))
                       },
                       onInspect: { model.loadInspectorCounts(for: $0) },
                       guardReady: networkGuard.state == .ready,
                       proxyProblem: model.proxyProblems.first.map { problem in
                           ProxyProblemBanner.Item(
                               title: String(format: problem.notStarted ? L("proxyProblem.title.notStarted") : L("proxyProblem.title"),
                                             problem.profileName),
                               text: String(format: problem.notStarted ? L("proxyProblem.subtitle.notStarted") : L("proxyProblem.subtitle"),
                                            problem.proxy.displayAddress),
                               notStarted: problem.notStarted, more: model.proxyProblems.count - 1)
                       },
                       licenseBanners: model.license.state?.banners ?? [],
                       license: model.license,
                       signIn: { signingIn = true },
                       openSystemSettings: { SystemOpen.openSystemSettingsForDateAndTime() },
                       updateApp: { Task { await model.updater?.checkNow() } },
                       rights: rightsLine,
                       openProxyProblem: { proxySheet = .problems },
                       retryProxyProblem: {
                           guard let problem = model.proxyProblems.first else { return }
                           model.dismissProxyProblem(problem)
                           Task { await model.launch(problem.profileID) }
                       },
                       dismissProxyProblem: {
                           if let problem = model.proxyProblems.first { model.dismissProxyProblem(problem) }
                       },
                       guardNotice: model.guardNoticeHidden ? nil : WebRTCProtectionNotice.notice(
                           state: networkGuard.state, checking: networkGuard.checking,
                           // Also before any profile wants it (area A, the owner: a fresh Mac was
                           // never asked); never in a virtual machine (`AppModel.guardReminderWanted`).
                           profilesWantingIt: model.guardReminderWanted),
                       openGuardSettings: {
                           model.settingsSection = .webRTC
                           openSettings()
                       },
                       hideGuardNotice: { model.guardNoticeHidden = true },
                       engineWarning: model.engineWarning,
                       openEngineDetails: {
                           model.settingsSection = .about
                           openSettings()
                       },
                       dismissEngineWarning: { model.engineWarningSeen() },
                       // A release found is said by the update's window and the sidebar's row
                       // (`UpdateSidebarRow`), which stays while it waits; the first launch of a
                       // new version by the update's window over the lock screen (`UpdateInstalledPanel`).
                       updateOffer: nil,
                       dismissUpdateOffer: { model.updateOfferSeen() },
                       updatedTo: model.updatedTo,
                       openUpdates: {
                           model.updatedNoticeSeen()
                           model.showUpdateWindow(.updater, focus: true)
                       },
                       dismissUpdated: { model.updatedNoticeSeen() },
                       pendingUpdate: model.pendingUpdate)
    }

    /// The window's Proxies section; with `ids`, those proxies selected (else the selection it had).
    private func showProxies(selecting ids: Set<UUID>) {
        proxySheet = nil
        if !ids.isEmpty { proxySelection = ids }
        withAnimation(Theme.appearAnimation) { section = .proxies }
    }

    /// Warm-up of several profiles (the selection's bar): the warm-up queue, with them ticked.
    private func warmUpSeveral(_ ids: [UUID]) {
        warmUpRequest = WarmUpNewRequest(profiles: ids)
        withAnimation(Theme.appearAnimation) { section = .warmUp }
    }

    /// "Northwind, Harbor, Atlas and 2 more".
    private func names(_ ids: [UUID]) -> String {
        Self.listed(ids.compactMap { summary($0)?.name })
    }

    /// At most five, then "and N more".
    static func listed(_ items: [String]) -> String {
        guard items.count > 5 else { return items.joined(separator: ", ") }
        return String(format: L("profiles.bulk.namesAndMore"), items.prefix(5).joined(separator: ", "), items.count - 5)
    }

    /// A deletion's confirmation; when the folder it deletes holds files set aside as unreadable
    /// (`ProfileRepository.unreadableFiles`), it says that they go too, by name. The person decides,
    /// knowing (the owner, 1 November): the rule that nothing unreadable is deleted is against
    /// silent loss, not against the person's own decision.
    static func deletionMessage(_ message: String, unreadable: [String]) -> String {
        guard !unreadable.isEmpty else { return message }
        return message + "\n\n" + String(format: L("profiles.delete.unreadable"), unreadable.count, listed(unreadable))
    }

    /// The same for several profiles: which of them hold such files, and how many in all.
    static func bulkDeletionMessage(_ message: String, unreadable: [(name: String, files: [String])]) -> String {
        let holding = unreadable.filter { !$0.files.isEmpty }
        guard !holding.isEmpty else { return message }
        return message + "\n\n" + String(format: L("profiles.bulk.delete.unreadable"), listed(holding.map(\.name)),
                                          holding.reduce(0) { $0 + $1.files.count })
    }

    private var rows: [ProfileRowItem] { rows(with: model.proxyList?.entries ?? []) }

    /// The rows, with where each profile exits by one rule (the owner, 1 November): the country,
    /// with its flag, when it is known — from the profile's last launch through its proxy, else from
    /// the proxy list's last check of that proxy; otherwise the proxy's address, with why its country
    /// is not known. Private Relay names the requested mode, independently of the route of a page.
    ///
    /// The window draws at every change of the model, the manager, the license and the proxy list
    /// (each result of a check of the list), and this runs each time: what it needs of the whole
    /// list of proxies and of all the profiles is found once here — the list by proxy, the
    /// profiles that open only for export — not once per row.
    private func rows(with proxyEntries: [ProxyListEntry]) -> [ProfileRowItem] {
        let listed = ProxyList.entriesByIdentity(proxyEntries)
        let exportOnly = model.license.exportOnlyTest()
        let problems = Dictionary(model.proxyProblems.map { ($0.profileID, $0) }, uniquingKeysWith: { first, _ in first })
        let waiting = Set(model.warmUps?.queue.waiting.map(\.profileID) ?? [])
        let ranks = Dictionary(uniqueKeysWithValues: model.deviceSettings.pinnedProfiles.enumerated().map { ($0.element, $0.offset) })
        let codes = ProfileRowItem.duplicateCodes(model.profiles)
        // A redraw can cover hundreds of identical device labels. Reuse them
        // within this pass only, so edits and unreadable settings take effect immediately.
        struct DeviceLabel: Hashable {
            let os: String
            let matchesEngine: Bool
            let version: String?
        }
        var labels: [DeviceLabel: String] = [:]
        func label(_ details: ProfileDetails) -> String {
            let device = details.deviceGeneration
            let key = DeviceLabel(os: device.osVersionLabel, matchesEngine: device.matchesEngine, version: details.safariVersion)
            if let text = labels[key] { return text }
            let text = ProfileRowItem.appearsAs(device, safariVersion: details.safariVersion, hostSafariVersion: HostSafari.version)
            labels[key] = text
            return text
        }
        return model.profiles.map { profile in
            let running = model.isRunning(profile.id)
            let busy = model.isBusy(profile.id)
            let details = model.details[profile.id]
            // Its proxy getting a new IP before it starts is part of starting.
            let changingIP = !running && model.changingIPBeforeLaunch.contains(profile.id)
            let activity: ProfileRowItem.Activity = changingIP ? .starting
                : busy ? (running ? .starting : .sealing) : (running ? .running : .stopped)
            let warmUp = model.manager?.warmUpStatus(of: profile.id)
            let warmth = model.warmUps?.warmth(of: profile.id)
            let problem = problems[profile.id]
            // No details: its settings could not be read (`AppModel.refresh`) — not "Direct" (R1).
            var exit = ProfileExit.unreadable
            var exitNote: String?
            // Its proxy did not answer: at the profile's last launch, or at the list's last check of it.
            var proxyFailed = problem != nil
            var failureTitle = problem.map { ProxyState(diagnosis: $0.diagnosis) }
                .flatMap { $0.isWorking ? nil : $0.title }
            let lookupFailed = model.manager?.proxyLocationUnknown.contains(profile.id) ?? false
            if let details {
                if let endpoint = details.proxyEndpoint {
                    let check = details.proxyIdentity.flatMap { listed[$0]?.lastCheck }
                    if check?.isAlive == false {
                        proxyFailed = true
                        if failureTitle == nil { failureTitle = ProxyState(check: check).title }
                    }
                    let country = details.exitCountryCode ?? (check?.isAlive == true ? check?.countryCode : nil)
                    exit = .proxy(endpoint: endpoint, countryCode: country)
                    if country == nil { exitNote = ProfileRowItem.unknownCountryNote(check: check, lookupFailed: lookupFailed) }
                } else if details.checksPrivateRelay {
                    exit = .privateRelay
                } else {
                    exit = .direct
                    if details.exitCountryCode == nil, lookupFailed { exitNote = L("inspector.exit.directUnknown") }
                }
            }
            return ProfileRowItem(
                id: profile.id, name: profile.name, activity: activity,
                changingIP: changingIP,
                exit: exit,
                ephemeral: details?.ephemeral ?? false,
                // Settings that could not be read say nothing of how it appears: no default shown for them.
                appearsAs: details.map(label) ?? "—",
                lastUsed: profile.lastLaunchedAt,
                warmUp: warmUp.flatMap { $0.isRunning ? $0 : nil },
                warmUpQueued: waiting.contains(profile.id),
                launchQueued: !running && model.launchSelection?.states[profile.id] == .waiting,
                warmedAt: warmth.flatMap { $0.isWarmed ? $0.date : nil },
                neverWarmed: warmth == .never,
                exitUnconfirmed: lookupFailed,
                exitNote: exitNote,
                tags: details?.tags ?? [], notes: details?.notes ?? "", avatar: details?.avatar,
                problem: problem.map {
                    String(format: $0.notStarted ? L("proxyProblem.subtitle.notStarted") : L("proxyProblem.subtitle"),
                           $0.proxy.displayAddress)
                },
                exportOnly: exportOnly(profile.id),
                directCountry: exit == .direct ? details?.exitCountryCode : nil,
                proxyFailed: proxyFailed, pinRank: ranks[profile.id], failureTitle: failureTitle,
                duplicateCode: codes[profile.id])
        }
    }

    private var syncLine: SyncLine { model.currentSyncLine }

    private func summary(_ id: UUID) -> ProfileSummary? { model.profiles.first { $0.id == id } }

    /// The address holds the API's token: copied marked concealed, as the inspector's Copy does.
    private func copyWebDriverAddress(_ id: UUID) {
        guard case let .address(address)? = model.webDriverInfo(for: id) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(address, forType: .string)
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }

    private func selectCollection(_ rule: SavedProfileFilter) {
        section = .profiles
        search = ""
        filter = .saved(rule)
    }

    private func newCollection() {
        var rule = SavedProfileFilter()
        rule.query = search
        editingCollection = rule
    }

    private func editProfile(_ id: UUID, connection: Bool) {
        guard let profile = summary(id) else { return }
        // Never open a default configuration over a profile we cannot read.
        // The existing error explains how to recover its settings.
        do { _ = try model.configuration(for: id) } catch {
            model.showError(errorText(error))
            return
        }
        editing = EditorRequest(target: .existing(profile), topic: connection ? .connection : .profile)
    }

    private var launchResult: ProfileLaunchResult? {
        guard let batch = model.launchSelection else { return nil }
        let codes = ProfileRowItem.duplicateCodes(model.profiles)
        let names = model.profiles.reduce(into: [UUID: String]()) { result, profile in
            guard batch.states[profile.id] != nil else { return }
            result[profile.id] = [profile.name, codes[profile.id]].compactMap { $0 }.joined(separator: " ")
        }
        return ProfileLaunchResult(batch: batch, names: names,
                                   stop: { model.launchSelection?.stopWaiting() },
                                   retry: { model.retryLaunches(cancelled: false) },
                                   resume: { model.retryLaunches(cancelled: true) },
                                   close: { model.launchSelection = nil })
    }

    private var tagResult: ProfileTagResult? {
        guard let batch = model.tagBatch else { return nil }
        return ProfileTagResult(batch: batch, progress: model.tagProgress,
                                names: Dictionary(model.profiles.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }),
                                retry: { model.retryTags(undo: $0) }, stop: model.stopTags,
                                close: { model.tagBatch = nil })
    }

    private var actions: ProfileActions {
        ProfileActions(
            newProfile: { editing = .new },
            launch: { id in Task { await model.launch(id) } },
            stop: { id in Task { await model.stop(id) } },
            newWindow: { id in model.manager?.openNewWindow(id) },
            showWindow: { id in model.manager?.showRunningProfile(id) },
            setPinned: { ids, pinned in model.setPinned(pinned, profiles: ids) },
            projectCount: model.projects.count, showProjects: { projectSheet = .init(seed: $0) },
            collections: model.savedFilters, newCollection: newCollection,
            editCollection: { editingCollection = $0 }, deleteCollection: { removingCollection = $0 },
            library: { id in model.manager?.showLibrary(id, section: .bookmarks) },
            history: { id in model.manager?.showLibrary(id, section: .history) },
            edit: { editProfile($0, connection: false) },
            editConnection: { editProfile($0, connection: true) },
            passwords: { id in passwordsFor = summary(id) },
            importCookies: { id in importingCookiesFor = summary(id) },
            exportCookies: { id in exportingCookies = summary(id) },
            cookieSnapshots: { id in cookieSnapshotsFor = summary(id) },
            warmUp: { id in warmUpSeveral([id]) },
            restorePoints: { id in restoringFor = summary(id) },
            duplicate: { id in duplicating = summary(id) },
            whatSitesSee: { id in whatSitesSeeFor = summary(id) },
            exportProfile: { id in exporting = summary(id) },
            importProfile: { importingProfile = true },
            delete: { id in pendingDelete = summary(id) },
            lock: { Task { await model.lock() } },
            openSync: { showingSync = true },
            syncNow: model.syncTarget == nil || model.currentSyncLine == .accountNeeded ? nil : { Task { await model.syncNow() } },
            openGuard: { showingGuard = true },
            openAutomation: { showingAutomation = true },
            copyWebDriverAddress: model.webDriverReady ? { id in copyWebDriverAddress(id) } : nil,
            openSettings: { openSettings() },
            openAccount: {
                model.settingsSection = .account
                openSettings()
            },
            openUpdate: { model.showUpdateWindow(.updater, focus: true) },
            changePassword: { changingPassword = true },
            warmUpQueue: { withAnimation(Theme.appearAnimation) { section = .warmUp } },
            openProxies: { showProxies(selecting: []) },
            showProxy: { id in
                // Looked up, never added: the list is only read here.
                let identity = model.details[id]?.proxyIdentity
                let entry = identity.flatMap { identity in
                    model.proxyList?.entries.first { ProxyList.identity(of: $0.proxy) == identity }
                }
                showProxies(selecting: entry.map { [$0.id] } ?? [])
            },
            launchResult: launchResult,
            stopResult: model.stopFailures.isEmpty ? nil : ProfileStopFailures(model: model),
            launchSeveral: { model.launchProfiles($0) },
            stopSeveral: { ids in Task { await model.stopProfiles(ids) } },
            warmUpSeveral: { ids in warmUpSeveral(ids) },
            assignProxies: { ids in assigningProxies = ProxyAssignView.Request(profileIDs: Set(ids), proxyIDs: []) },
            deleteSeveral: { ids in pendingBulkDelete = ids },
            tagSeveral: { ids in tagging = ProfileTagsView.Request(profileIDs: ids) },
            tagDrag: tagDrag, tagResult: tagResult,
            renameStatus: model.deviceSettings.hasPendingTagRename ? ProfileTagRenameStatus(model: model) : nil,
            renameTag: { tag in
                guard !model.deviceSettings.hasPendingTagRename else { model.showError(L("tags.rename.pending")); return }
                renamingTag = .init(source: tag, members: model.tagMembers(tag))
            },
            setTagColor: { tag, color in model.setTagColor(color, for: tag) },
            openPalette: { model.showingPalette = true },
            openScenarios: { section = .scenarios },
            scenarioSeveral: { ids in
                model.scenarioProfilesRequest = ids
                section = .scenarios
            },
            openGuide: { guidePage = .first }, openHelp: { openWindow(id: "help") })
    }
}

/// The proxy sheet of the Profiles window.
enum ProxySheet: Identifiable, Equatable {
    /// What profiles whose proxy does not work say (`AppModel.proxyProblems`).
    case problems

    var id: String { "problems" }
}

/// What the Profiles window's main area shows: the profiles (through a filter), the proxy list, or
/// the virtual machines (docs/VM.md).
enum ProfilesSection: Equatable {
    case profiles
    case proxies
    case virtualMachines
    /// The scenarios: the person's own, the templates, the runs, the schedules (`ScenariosSection`).
    case scenarios

    /// The warm-ups: the profiles by where they stand with them, the templates, the history.
    case warmUp
}

// MARK: - What the screen shows

/// One profile, as its row shows it.
struct ProfileRowItem: Identifiable {
    enum Activity: Equatable { case stopped, starting, running, sealing }

    let id: UUID
    var name: String
    var activity: Activity
    /// Starting, and first its proxy is getting a new IP (`ProxyListEntry.changesIPOnLaunch`).
    var changingIP = false
    var exit: ProfileExit
    var ephemeral: Bool
    var appearsAs: String
    var lastUsed: Date?
    /// The warm-up of this profile while one runs, as the profile's process last reported it.
    var warmUp: WarmUpStatus?
    /// Waiting in the warm-up queue for its turn (`WarmUpCoordinator`).
    var warmUpQueued = false
    /// Waiting for its turn in a selection's Launch (`AppModel.launchSelection`).
    var launchQueued = false
    /// When its last warm-up went through; nil: never warmed up, or not wholly (`WarmUpWarmth`).
    var warmedAt: Date?
    /// Never warmed up on this Mac: the sidebar's "Not warmed up" gathers such profiles.
    var neverWarmed = false
    /// At its last launch no geolocation service answered through its proxy: where it exits is
    /// not confirmed (`ProfileManager.proxyLocationUnknown`).
    var exitUnconfirmed = false
    /// Why its proxy's country is not known, when it is not (the row then shows the proxy's address).
    var exitNote: String?
    /// The person's own tags and notes for the profile, and how its glyph looks.
    var tags: [String] = []
    var notes = ""
    var avatar: ProfileAvatarStyle?
    /// Why it did not start, when its last launch failed (a proxy that did not answer): the row is
    /// among "Need attention" and says so.
    var problem: String?
    /// The license lets it open only for export (CONTRACT §8.4, the owner's decision of 1 November):
    /// the row says "Export only" where a stopped profile's state is; an open one keeps working.
    var exportOnly = false
    /// A profile with no proxy: the country its own connection exits in, once a launch looked it up
    /// (the lead, 7 November: a direct connection is an exit like a proxy's).
    var directCountry: String?
    /// Its proxy did not answer — at its last launch (`problem`), or at the proxy list's last check
    /// of that proxy: the sidebar's "Proxy not working" gathers such profiles.
    var proxyFailed = false
    var pinRank: Int? = nil
    var failureTitle: String?
    var duplicateCode: String? = nil

    /// Assign the same hint in the list and ⌘K, before filtering or sorting.
    /// Never rename a profile or use a row position to identify it.
    static func duplicateCodes(_ profiles: [ProfileSummary]) -> [UUID: String] {
        let groups = Dictionary(grouping: profiles) {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        var result: [UUID: String] = [:]
        for group in groups.values where group.count > 1 {
            let ids = group.map { $0.id.uuidString.replacingOccurrences(of: "-", with: "") }
            var length = 6
            while length < 32 && Set(ids.map { $0.prefix(length) }).count < ids.count { length += 2 }
            for (profile, id) in zip(group, ids) { result[profile.id] = "#" + id.prefix(length) }
        }
        return result
    }

    var issueTitle: String? {
        if exit == .unreadable { return L("profiles.exit.unreadable") }
        if proxyFailed || problem != nil { return failureTitle ?? L("profiles.filter.proxyFailing") }
        if exitUnconfirmed { return L("profiles.exit.lookupFailed") }
        return nil
    }

    var isRunning: Bool { activity == .running }
    /// "Starting…", or "Changing IP…" while its proxy gets a new IP first.
    var startingText: String { changingIP ? L("profiles.row.changingIP") : L("profiles.row.starting") }
    /// Grouped under "Need attention": its last launch failed, or its settings cannot be read (R1).
    var needsAttention: Bool { problem != nil || proxyFailed || exit == .unreadable }
    var isBusy: Bool { activity == .starting || activity == .sealing }
    /// Grouped under "Running" (also while it starts or seals).
    var isActive: Bool { activity != .stopped }
    var usesProxy: Bool { if case .proxy = exit { return true } else { return false } }
    var connectsDirectly: Bool { exit == .direct }
    /// What the search finds the profile by, beside its name, tags and notes: where it exits — its
    /// proxy's address and the country as the row names it, or "Direct" — so that "which profile is
    /// on this proxy" and "the ones in Germany" are one search each.
    var exitSearchTexts: [String] {
        switch exit {
        case .direct:
            return [L("profiles.exit.direct")] + (directCountry.map { [CountryNames.name(for: $0)] } ?? [])
        case .privateRelay:
            return [L("connection.privateRelay"), L("profiles.exit.relayCheck"), "iPR"]
        case let .proxy(endpoint, code):
            return [endpoint] + (code.map { [CountryNames.name(for: $0)] } ?? [])
        case .unreadable:
            return []
        }
    }
    /// The exit's country as two letters ("DE"): found only by exactly that, not by every word
    /// with those letters in it.
    var exitCountryCode: String? {
        switch exit {
        case .direct: return directCountry
        case let .proxy(_, code): return code
        case .privateRelay, .unreadable: return nil
        }
    }
    /// Under the profile's commands in the palette (⌘K): the country it exits in, then its tags.
    var paletteDetail: String {
        var parts = [duplicateCode].compactMap { $0 }
        if case let .proxy(_, code?) = exit { parts.append(CountryNames.name(for: code)) }
        if exit == .privateRelay { parts.append(L("editor.proxy.mode.privateRelay")) }
        return (parts + tags).joined(separator: " · ")
    }

    /// Why a proxy's country is not known: the lookup at its last launch got no answer, the proxy
    /// was never checked (and no launch looked it up), its last check failed, or the check that
    /// passed got no country for its address.
    static func unknownCountryNote(check: ProxyCheckResult?, lookupFailed: Bool) -> String {
        if lookupFailed { return L("profiles.exit.lookupFailed") }
        guard let check else { return L("profiles.exit.unknown.notChecked") }
        return check.isAlive ? L("profiles.exit.unknown.noCountry") : L("profiles.exit.unknown.checkFailed")
    }

    /// How it presents: the device, and the Safari it says it is. On a Mac that is the version its
    /// settings pin, else this Mac's own Safari — what its User-Agent declares
    /// (`DeviceGeneration.userAgent(hostSafariVersion:)`); the catalog's "26" went stale on a Mac
    /// whose Safari is 27 (the owner, 1 November: "Mac · Safari 26" beside a page measuring 27.0.1).
    static func appearsAs(_ generation: DeviceGeneration, safariVersion: String? = nil, hostSafariVersion: String) -> String {
        let device = L("profiles.device.mac")
        var version = generation.osVersionLabel
        if generation.matchesEngine {
            let declared = safariVersion.flatMap { DeviceGeneration.isSafariVersion($0) ? $0 : nil } ?? hostSafariVersion
            if DeviceGeneration.isSafariVersion(declared), let major = declared.split(separator: ".").first {
                version = String(major)
            }
        }
        return String(format: L("profiles.appearsAs"), device, version)
    }
}

/// Configured connection. WebKit reports actual Private Relay use separately, per page.
enum ProfileExit: Equatable {
    case direct
    case privateRelay
    /// Through a proxy; its exit country once a lookup through it found one.
    case proxy(endpoint: String, countryCode: String?)
    /// Its settings could not be read: where it would exit is not known, and it does not start
    /// until they are back (R1). Never shown as "Direct".
    case unreadable
}

enum ProfileFilter: Hashable {
    case all, pinned, recent, running, proxied, direct, privateRelay, ephemeral

    var hasFixedOrder: Bool { self == .pinned || self == .recent }

    /// The profiles whose proxy did not answer (`ProfileRowItem.proxyFailed`): what to give
    /// another proxy to.
    case proxyFailing
    /// The profiles never warmed up (`ProfileRowItem.neverWarmed`).
    case notWarmed
    /// The profiles with this tag, whatever its case.
    case tag(String)

    var tagName: String? {
        if case .tag(let name) = self { return name }
        return nil
    }
    case saved(SavedProfileFilter)

    var title: String {
        switch self {
        case .all: return L("profiles.filter.all")
        case .pinned: return L("profiles.filter.pinned")
        case .recent: return L("profiles.filter.recent")
        case .running: return L("profiles.filter.running")
        case .proxied: return L("profiles.filter.proxied")
        case .direct: return L("profiles.filter.direct")
        case .privateRelay: return L("editor.proxy.mode.privateRelay")
        case .ephemeral: return L("profiles.filter.ephemeral")
        case .proxyFailing: return L("profiles.filter.proxyFailing")
        case .notWarmed: return L("profiles.filter.notWarmed")
        case .saved(let rule): return rule.name
        case .tag(let tag): return tag
        }
    }

    var symbol: String {
        switch self {
        case .all: return "person.2"
        case .pinned: return "pin"
        case .recent: return "clock"
        case .running: return "play.circle"
        case .proxied: return "globe"
        case .direct: return "arrow.right"
        case .privateRelay: return "icloud"
        case .ephemeral: return "hourglass"
        case .proxyFailing: return "exclamationmark.triangle"
        case .notWarmed: return "flame"
        case .saved: return "folder"
        case .tag: return "number"
        }
    }

    func includes(_ row: ProfileRowItem) -> Bool {
        switch self {
        case .all: return true
        case .pinned: return row.pinRank != nil
        case .recent: return row.lastUsed != nil
        case .running: return row.isActive
        case .proxied: return row.usesProxy
        case .direct: return row.connectsDirectly
        case .privateRelay: return row.exit == .privateRelay
        case .ephemeral: return row.ephemeral
        case .proxyFailing: return row.proxyFailed
        case .notWarmed: return row.neverWarmed
        case .saved(let rule): return rule.includes(row)
        case .tag(let tag): return ProfileTags.contains(row.tags, tag)
        }
    }

    /// The tags of `rows`, each once whatever its case, in alphabetical order.
    static func tags(of rows: [ProfileRowItem]) -> [String] {
        ProfileTags.groups(in: rows.lazy.map(\.tags)).map(\.name)
    }
}

extension AppModel {
    /// A historical result can outlive the account connection that produced it.
    var currentSyncLine: SyncLine {
        if isFinishingPreviousSync { return .finishingPrevious }
        if syncTarget == .account && !accountSyncOffered && !isSyncInProgress { return .accountNeeded }
        return SyncLine(settings: deviceSettings, syncing: isSyncInProgress, registrationID: license.record.deviceID)
    }
}

/// The sidebar and settings describe the same attempt, including partial results.
enum SyncLine: Equatable {
    case off, notYet, compareAgain, syncing, finishingPrevious, accountNeeded
    case attention(DeviceSettings.SyncStatus.Issue)
    case hold(Date)
    case synced(Date)

    init(settings: DeviceSettings, syncing: Bool, registrationID: String? = nil) {
        guard settings.syncTarget != nil else { self = .off; return }
        if syncing { self = .syncing; return }
        guard let status = settings.syncStatus(registrationID: registrationID) else {
            self = settings.lastSync == nil ? .notYet : .compareAgain
            return
        }
        if settings.syncTarget == .account, let until = status.heldUntil {
            self = .hold(until)
        } else if let issue = status.issue {
            self = .attention(issue)
        } else {
            self = .synced(status.date)
        }
    }

    var needsAttention: Bool {
        switch self {
        case .attention, .hold, .accountNeeded: return true
        default: return false
        }
    }

    func isHeld(at now: Date) -> Bool {
        if case .hold(let until) = self { return until > now }
        return false
    }

    func title(at now: Date) -> String {
        switch self {
        case .off: return L("profiles.sync.off")
        case .notYet: return L("profiles.sync.notYet")
        case .compareAgain: return L("profiles.sync.compareAgain")
        case .accountNeeded: return L("profiles.sync.accountNeeded")
        case .syncing: return L("profiles.sync.syncing")
        case .finishingPrevious: return L("profiles.sync.finishingPrevious")
        case .hold: return isHeld(at: now) ? L("profiles.sync.paused") : L("profiles.sync.available")
        case .attention(.failed): return L("profiles.sync.failed")
        case .attention(.quota): return L("profiles.sync.quota")
        case .attention(.size): return L("profiles.sync.size")
        case .attention(.unreadable): return L("profiles.sync.unreadable")
        case .attention(.deferred): return L("profiles.sync.partial")
        case .attention(.conflicts): return L("profiles.sync.conflicts")
        case .attention(.review): return L("profiles.sync.review")
        case .synced(let date): return String(format: L("profiles.sync.synced"), date.shownRelative)
        }
    }
}

/// Refresh relative times only when visible. A server pause ends at its exact deadline
/// even if Settings has been left open and the model has not changed.
struct SyncClock<Content: View>: View {
    let line: SyncLine
    @ViewBuilder let content: (Date) -> Content
    @State private var now = Date()

    @ViewBuilder var body: some View {
        switch line {
        case .hold(let until):
            content(now).task(id: until) {
                // An explicit TimelineView can skip its final tick. Recheck wall time
                // after sleep or a clock change, and stop ticking once retry is available.
                while !Task.isCancelled {
                    let current = Date()
                    now = current
                    guard current < until else { return }
                    try? await Task.sleep(for: .seconds(min(60, until.timeIntervalSince(current))))
                }
            }
        case .synced:
            TimelineView(.periodic(from: .now, by: 30)) { clock in content(clock.date) }
        default:
            content(Date())
        }
    }
}

/// What the screen's controls do (closures, so previews can pass none).
struct ProfileActions {
    var newProfile: () -> Void = {}
    var launch: (UUID) -> Void = { _ in }
    var stop: (UUID) -> Void = { _ in }
    var newWindow: (UUID) -> Void = { _ in }
    var showWindow: (UUID) -> Void = { _ in }
    var setPinned: ([UUID], Bool) -> Void = { _, _ in }
    var projectCount = 0
    var showProjects: ([UUID]?) -> Void = { _ in }
    var collections: [SavedProfileFilter] = []
    var newCollection: () -> Void = {}
    var editCollection: (SavedProfileFilter) -> Void = { _ in }
    var deleteCollection: (SavedProfileFilter) -> Void = { _ in }
    var library: (UUID) -> Void = { _ in }
    var history: (UUID) -> Void = { _ in }
    var edit: (UUID) -> Void = { _ in }
    var editConnection: (UUID) -> Void = { _ in }
    var passwords: (UUID) -> Void = { _ in }
    var importCookies: (UUID) -> Void = { _ in }
    var exportCookies: (UUID) -> Void = { _ in }
    /// The profile's cookie snapshots, to restore one (`CookieSnapshotsView`).
    var cookieSnapshots: (UUID) -> Void = { _ in }
    var warmUp: (UUID) -> Void = { _ in }
    /// The profile's restore points and journal (`RestorePointsView`).
    var restorePoints: (UUID) -> Void = { _ in }
    /// Copies of the profile (`DuplicateProfileView`).
    var duplicate: (UUID) -> Void = { _ in }
    /// What a page measures in the profile next to Safari (`WhatSitesSeeView`).
    var whatSitesSee: (UUID) -> Void = { _ in }
    var exportProfile: (UUID) -> Void = { _ in }
    var importProfile: () -> Void = {}
    var delete: (UUID) -> Void = { _ in }
    var lock: () -> Void = {}
    var openSync: () -> Void = {}
    /// Nil while no sync target is set.
    var syncNow: (() -> Void)?
    var openGuard: () -> Void = {}
    /// The local automation API's settings (`AutomationSettingsView`).
    var openAutomation: () -> Void = {}
    /// The profile's WebDriver address to the clipboard. Nil while there is none (the API is off,
    /// or not in the plan).
    var copyWebDriverAddress: ((UUID) -> Void)?
    var openSettings: () -> Void = {}
    /// Settings › Account (the sidebar's line about the rights).
    var openAccount: () -> Void = {}
    /// The update's window (the sidebar's row while a release waits).
    var openUpdate: () -> Void = {}
    var changePassword: () -> Void = {}
    /// Several profiles warmed up one after the other (`WarmUpQueueView`).
    var warmUpQueue: () -> Void = {}
    /// The proxy list (import, checks, assignment).
    var openProxies: () -> Void = {}
    /// The proxy list with this profile's proxy selected (its check, step by step).
    var showProxy: (UUID) -> Void = { _ in }
    // Several selected profiles at once (`ProfileBulkBar`), in the order the list shows them.
    var launchResult: ProfileLaunchResult?
    var stopResult: ProfileStopFailures?
    var launchSeveral: ([UUID]) -> Void = { _ in }
    var stopSeveral: ([UUID]) -> Void = { _ in }
    /// The hook a warm-up queue takes the selection through.
    var warmUpSeveral: ([UUID]) -> Void = { _ in }
    /// Proxies of the list for these profiles, in turn.
    var assignProxies: ([UUID]) -> Void = { _ in }
    /// Asks once, naming how many, before deleting.
    var deleteSeveral: ([UUID]) -> Void = { _ in }
    /// Tags added to and removed from all of them (`ProfileTagsView`).
    var tagSeveral: ([UUID]) -> Void = { _ in }
    var tagDrag = ProfileTagDrag()
    var tagResult: ProfileTagResult?
    var renameStatus: ProfileTagRenameStatus?
    var renameTag: (String) -> Void = { _ in }
    /// A tag's colour for the whole vault (`TagColors`); nil takes it away.
    var setTagColor: (String, Int?) -> Void = { _, _ in }
    /// The sidebar's own rows (the owner, 10 November: in the interface, not behind a menu): the
    /// command palette (⌘K), the scenario editor's window, the app's help.
    var openPalette: () -> Void = {}
    var openScenarios: () -> Void = {}
    /// A scenario for the selected profiles: the Scenarios section, with them chosen for its next run.
    var scenarioSeveral: ([UUID]) -> Void = { _ in }
    var openGuide: () -> Void = {}
    var openHelp: () -> Void = {}
}

// MARK: - The screen

/// The Profiles window (the design's main screen): over the window's black and its two dimmed
/// eclipses, a sidebar (lockup, Profiles and Proxies, the collections, the tags, sync, Lock and
/// Settings), and the profiles in three groups — those that need attention, the running ones,
/// the ones ready to launch. Pure presentation: everything it shows comes in `rows`, everything
/// it does goes out through `actions`.
struct ProfilesScreen: View {
    @AppStorage("profiles.columns.exit") private var showExit = true
    @AppStorage("profiles.columns.device") private var showDevice = true
    @AppStorage("profiles.columns.tags") private var separateTags = false
    @AppStorage("profiles.columns.lastLaunch") private var showLastLaunch = false

    let rows: [ProfileRowItem]
    var isWorking = false
    var sync: SyncLine = .off
    @Binding var filter: ProfileFilter
    @Binding var search: String
    var revealCreated: Binding<UUID?> = .constant(nil)
    var actions = ProfileActions()
    /// The proxy list as a section of the window (the sidebar's Proxies, `proxies`), and how
    /// many proxies it holds; nil: no such section.
    var section: Binding<ProfilesSection> = .constant(.profiles)
    var proxyCount: Int?
    var proxies: AnyView?
    /// The virtual machines as a section of the window (`VirtualMachinesView`); nil: this build
    /// carries no machines (`VMCenter.isOffered`), and the sidebar has no such item.
    var virtualMachines: AnyView?
    /// Nil: the window has no Scenarios section (the snapshots of the other sections).
    var scenarios: AnyView?

    /// The warm-ups as a section of the window (`WarmUpSectionView`); nil: no such item.
    var warmUp: AnyView?
    /// The vault's profile index missing or unreadable, or profile folders it does not list
    /// (AppModel.indexNotice): said above the list, with the vault's folder in the Finder.
    var indexNotice: AppModel.IndexNotice?
    var revealVault: () -> Void = {}
    /// Deleted profiles whose folders are kept (R3), each with what can be done with it.
    var keptDeleted: [ProfileRepository.KeptDeletedProfile] = []
    var bringBack: (UUID) -> Void = { _ in }
    var removeForGood: (ProfileRepository.KeptDeletedProfile) -> Void = { _ in }
    var revealKeptDeleted: (UUID) -> Void = { _ in }
    /// Proxies whose last check failed: said in red beside Proxies.
    var proxyAlerts = 0
    /// The inspector at the right (`ProfileInspectorView`), shown while this is on — the header's
    /// button: beside the list when the window has room for both, over the list's right side when
    /// it has not (the rows keep their columns).
    var showsInspector: Binding<Bool> = .constant(false)
    /// The order of the rows inside each group (`ProfileListOrder`): the ⋯ menu's "Sort by", and a
    /// click on the Name or the State column's title.
    var order: Binding<ProfileListOrder> = .constant(.created)
    /// What the inspector shows of a profile beyond its row.
    var inspectorInfo: (UUID) -> InspectorInfo = { _ in InspectorInfo() }
    /// A profile is inspected: what it keeps is counted (`AppModel.loadInspectorCounts`).
    var onInspect: (UUID) -> Void = { _ in }
    var guardReady = false
    /// The profiles selected as the window opens (the snapshots).
    var initialSelection: [UUID] = []
    /// The banners open behind "N more" as the window opens (the snapshots).
    var initialBannersExpanded = false
    /// A profile whose proxy does not work, said above the list (`ProxyProblemBanner`).
    var proxyProblem: ProxyProblemBanner.Item?
    /// The license's banners (CONTRACT §8.5), most important first, and what they do.
    var licenseBanners: [LicenseBanner] = []
    var license: LicenseModel?
    var signIn: () -> Void = {}
    var openSystemSettings: () -> Void = {}
    var updateApp: () -> Void = {}
    /// The sidebar's line about the rights (§17.4); nil in a build without licensing.
    var rights: RightsLine?
    var openProxyProblem: () -> Void = {}
    var retryProxyProblem: () -> Void = {}
    var dismissProxyProblem: () -> Void = {}
    /// The network guard does not work while some profile wants WebRTC through its SOCKS5 proxy
    /// (`WebRTCProtectionNotice`): said at the foot of the profiles until closed with ×, which
    /// keeps it away until the app starts again.
    var guardNotice: WebRTCProtectionNotice?
    /// Settings, opened at its WebRTC section.
    var openGuardSettings: () -> Void = {}
    var hideGuardNotice: () -> Void = {}
    /// Safari on this Mac runs a newer engine than profiles (`EngineWarning`): said once for each
    /// pair of versions; Details opens Settings › About, OK puts it away for that pair.
    var engineWarning: EngineWarning.Facts?
    var openEngineDetails: () -> Void = {}
    var dismissEngineWarning: () -> Void = {}
    /// The version an update installed at the last quit, said once at the launch it made.
    /// A newer version found by the updater: said here, with the way to Settings › Updates where it
    /// is installed; Later puts it away until the app starts again.
    var updateOffer: UpdateOffer?
    var dismissUpdateOffer: () -> Void = {}
    var updatedTo: String?
    var openUpdates: () -> Void = {}
    var dismissUpdated: () -> Void = {}
    /// A release waiting: the sidebar's row (`UpdateSidebarRow`) while there is one.
    var pendingUpdate: UpdateOffer?
    /// Rows selected with a click, ⌘- and ⇧-click or their checkboxes; one is what the inspector
    /// shows, with two or more `ProfileBulkBar` acts on them all.
    @State private var selection = ProfileSelection()
    @State private var appeared = false
    /// The banners behind "N more" are open.
    @State private var bannersExpanded = false
    @ObservedObject private var appearance = AppearancePreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.lumenStillFrame) private var stillFrame
    @Environment(\.lazyProfileListControl) private var lazyListControl

    static let sidebarWidth: CGFloat = 232
    static let inspectorWidth: CGFloat = 320
    /// Where an inspector's content starts: under the title bar's band, as the sidebar's does. Its
    /// panel still runs to the window's top. A scroll view that reaches under the title bar gets
    /// macOS 26's edge effect there, which a window's picture (`cacheDisplay`, the self-test's
    /// snapshots) does not draw: the whole panel came out empty (CI run 555).
    static let inspectorTop: CGFloat = 44
    /// The table drops "Appears as" below these content widths.
    static let minimumWindowWidth: CGFloat = 920
    /// The header: below the title bar's band, its height, its right margin (the self-test clicks
    /// New profile by them).
    static let headerTop: CGFloat = 36
    static let headerHeight: CGFloat = 56
    static let headerTrailing: CGFloat = 28

    var body: some View {
        let list = display
        let inspected = inspectorShown && list.selected.count == 1 ? list.selected.first : nil
        return GeometryReader { geometry in
            // Beside the list, to the window's top, only when the rows keep their columns; with less
            // room beside the list under the header, the list compact; with too little for that,
            // over the list.
            let room = geometry.size.width - Self.sidebarWidth - Self.inspectorWidth
            let inspectorFits = room >= ProfileColumns.minimumContentWidth
            let inspectorDocks = !inspectorFits && room >= ProfileColumns.minimumCompactWidth
            HStack(spacing: 0) {
                ProfilesSidebar(rows: rows, selectedIDs: list.selected.map(\.id), sync: sync, filter: $filter, section: section, proxyCount: proxyCount,
                                proxyAlerts: proxyAlerts, showsVirtualMachines: virtualMachines != nil,
                                showsScenarios: scenarios != nil, showsWarmUp: warmUp != nil,
                                actions: actions, rights: rights, pendingUpdate: pendingUpdate)
                    .frame(width: Self.sidebarWidth)
                    .lumenFrost()
                    .overlay(alignment: .trailing) { Rectangle().fill(Theme.divider).frame(width: 1) }
                    .opacity(appeared ? 1 : 0)
                // An empty overlay would cover the last row's undo destination
                // and the reset button after moving a whole group.
                main(list, inspectorOver: inspectorShown && !inspectorFits && !inspectorDocks && !list.selected.isEmpty,
                     inspectorDocked: inspectorShown && inspectorDocks)
                if inspectorShown && inspectorFits {
                    inspector(list, top: Self.inspectorTop)
                        .opacity(appeared ? 1 : 0)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(Motion.isReduced(reduceMotion) ? nil : Theme.appearAnimation, value: inspectorShown)
        }
        .background {
            ZStack {
                Theme.backdrop
                if appearance.entryLight {
                    EclipseLight(place: .profiles, brightness: 0.55)
                }
            }
            .ignoresSafeArea()
        }
        .ignoresSafeArea(.container, edges: .top)
        .environment(\.colorScheme, .dark)
        .onChange(of: rows.map(\.id)) { _, ids in selection.keep(only: Set(ids)) }
        .onChange(of: inspected?.id) { _, id in if let id { onInspect(id) } }
        .onChange(of: inspected?.activity) { _, _ in if let id = inspected?.id { onInspect(id) } }
        .onAppear {
            if selection.isEmpty, !initialSelection.isEmpty { selection.select(initialSelection) }
            if initialBannersExpanded { bannersExpanded = true }
            enter()
            if let id = inspected?.id { onInspect(id) }
        }
    }

    /// The list (or the proxies), under the header. `inspectorDocked`: the window has no room for
    /// the inspector beside the whole list, so it stands beside the list under the header, and the
    /// list is compact (`ProfileColumns.compact`): nothing of a row is under it. `inspectorOver`:
    /// not even that — it lies over the list's right side, opaque. Either way the header and the
    /// banners above, with their buttons, stay within reach.
    private func main(_ list: Display, inspectorOver: Bool, inspectorDocked: Bool) -> some View {
        Group {
            if section.wrappedValue == .proxies, let proxies {
                proxies
            } else if section.wrappedValue == .virtualMachines, let virtualMachines {
                virtualMachines
            } else if section.wrappedValue == .scenarios, let scenarios {
                scenarios

            } else if section.wrappedValue == .warmUp, let warmUp {
                warmUp
            } else {
                VStack(spacing: 0) {
                    header(list)
                    bannerStack
                    actions.launchResult
                    actions.stopResult
                    actions.tagResult
                    actions.renameStatus
                    HStack(spacing: 0) {
                    content(list, compact: inspectorDocked)
                        .overlay(alignment: .bottom) {
                            // Floating over the list's foot, while several are selected.
                            if list.selected.count >= 2 {
                                ProfileBulkBar(rows: list.selected, visibleCount: list.ids.count, actions: actions,
                                               selectAll: { selection.select(list.ids) },
                                               clear: { selection.clear() })
                                    .padding(.horizontal, 20)
                                    .padding(.bottom, 18)
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            }
                        }
                        if inspectorDocked {
                            inspector(list, top: 8, docked: true)
                                .transition(.opacity)
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if inspectorOver {
                            inspector(list, top: 8, opaque: true)
                                .shadow(color: .black.opacity(0.55), radius: 30, x: -6)
                                .transition(.move(edge: .trailing).combined(with: .opacity))
                        }
                    }
                    if let guardNotice {
                        GuardNoticeBar(notice: guardNotice, open: openGuardSettings, hide: hideGuardNotice)
                            .padding(.top, 10)
                            .transition(.opacity)
                    }
                }
                .animation(Motion.isReduced(reduceMotion) ? nil : Theme.appearAnimation, value: list.selected.count >= 2)
                .animation(Motion.isReduced(reduceMotion) ? nil : Theme.appearAnimation, value: guardNotice)
            }
        }
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared || Motion.isReduced(reduceMotion) ? 0 : 10)
    }

    // MARK: The banners

    /// What is said above the list, most important first: one banner shows, the others behind
    /// "N more", which opens them in the same order ("collapse" puts them away) — so that solving
    /// one, the person learns of the next (the owner and the designer, 1 November; CONTRACT §8.5
    /// orders the licence's banners the same way, when they come). The vault's index (what the
    /// list shows may be incomplete), then a profile whose proxy does not work (it was just
    /// launched), then deleted profiles whose folders are kept (R3: a decision that can wait).
    private enum ProfilesBanner: Identifiable {
        case license(LicenseBanner)
        case index(AppModel.IndexNotice)
        case proxyProblem(ProxyProblemBanner.Item)
        case engines(EngineWarning.Facts)
        case updated(String)
        case updateOffer(UpdateOffer)
        case keptDeleted

        var id: String {
            switch self {
            case .license(let banner): return "license-\(banner.rank)"
            case .index: return "index"
            case .proxyProblem: return "proxy"
            case .engines: return "engines"
            case .updated: return "updated"
            case .updateOffer: return "update-offer"
            case .keptDeleted: return "kept"
            }
        }
    }

    /// The license's banners that stop work (§8.5's 1–6, and export only after the grace or without
    /// a document that checks) come first, then the vault's index and a proxy that does not work,
    /// then the license's warnings, then kept folders.
    private var banners: [ProfilesBanner] {
        var banners: [ProfilesBanner] = licenseBanners.filter(\.stopsWork).map { .license($0) }
        if let indexNotice { banners.append(.index(indexNotice)) }
        if let proxyProblem { banners.append(.proxyProblem(proxyProblem)) }
        banners += licenseBanners.filter { !$0.stopsWork }.map { .license($0) }
        if let engineWarning { banners.append(.engines(engineWarning)) }
        if let updateOffer { banners.append(.updateOffer(updateOffer)) }
        if let updatedTo { banners.append(.updated(updatedTo)) }
        if !keptDeleted.isEmpty { banners.append(.keptDeleted) }
        return banners
    }

    @ViewBuilder
    private var bannerStack: some View {
        let banners = self.banners
        let shown = bannersExpanded ? banners : Array(banners.prefix(1))
        VStack(spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, banner in
                bannerView(banner)
                    .environment(\.bannerMore, index == 0 && banners.count > 1
                        ? BannerMore(count: banners.count - 1, expanded: bannersExpanded) {
                            withAnimation(Motion.isReduced(reduceMotion) ? nil : Theme.appearAnimation) { bannersExpanded.toggle() }
                        }
                        : nil)
                    .transition(.opacity)
            }
        }
        // Down to one: the next that comes starts behind "1 more" again.
        .onChange(of: banners.count) { _, count in
            if count < 2 { bannersExpanded = false }
        }
    }

    @ViewBuilder
    private func bannerView(_ banner: ProfilesBanner) -> some View {
        switch banner {
        case let .license(item):
            if let license {
                LicenseBannerView(license: license, banner: item, signIn: signIn, openSystemSettings: openSystemSettings, update: updateApp)
            }
        case let .index(notice):
            IndexNoticeBox(notice: notice, reveal: revealVault)
        case let .proxyProblem(item):
            ProxyProblemBanner(item: item, open: openProxyProblem, retry: retryProxyProblem, dismiss: dismissProxyProblem)
        case let .engines(facts):
            EngineWarningBanner(facts: facts, details: openEngineDetails, done: dismissEngineWarning)
        case let .updated(version):
            UpdatedBanner(version: version, details: openUpdates, done: dismissUpdated)
        case let .updateOffer(offer):
            UpdateOfferBanner(offer: offer, open: openUpdates, later: dismissUpdateOffer)
        case .keptDeleted:
            KeptDeletedBox(profiles: keptDeleted, isWorking: isWorking, bringBack: bringBack,
                           removeForGood: removeForGood, reveal: revealKeptDeleted)
        }
    }

    // MARK: The inspector

    /// Shown: turned on, over the profiles (not the proxies), and there are profiles.
    private var inspectorShown: Bool {
        showsInspector.wrappedValue && section.wrappedValue == .profiles && !rows.isEmpty
    }

    /// The one profile selected, which the inspector shows.

    /// `top`: where its content starts — under the title bar's band beside the list
    /// (`inspectorTop`), just under the header over it.
    /// `docked`: beside the list under the header — its top-left corner rounded, a hairline along
    /// its top and left. `opaque`: over the list, so no row shows through it.
    private func inspector(_ list: Display, top: CGFloat, docked: Bool = false, opaque: Bool = false) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: docked ? 14 : 0, style: .continuous)
        return inspectorContent(list)
        .frame(width: Self.inspectorWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top, top)
        .background(shape.fill(opaque ? Theme.sidebar : Theme.sidebar.opacity(docked ? 0.86 : 0.8)))
        .overlay { if docked { shape.strokeBorder(Theme.hairline, lineWidth: 1) } }
        .overlay(alignment: .leading) { if !docked { Rectangle().fill(Theme.divider).frame(width: 1) } }
        .clipShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("inspector.title"))
    }

    private func inspectorContent(_ list: Display) -> some View {
        Group {
            if list.selected.count == 1, let row = list.selected.first {
                ProfileInspectorView(row: row, info: inspectorInfo(row.id), actions: actions,
                                     guardReady: guardReady)
                    .id(row.id)
            } else if list.selected.count > 1 {
                SelectionInspectorView(rows: list.selected, actions: actions)
            } else {
                EmptyInspectorView()
            }
        }
    }

    /// The window comes in: the sidebar fades in, the list rises 10 pt (the design's 0.9 s); under
    /// Reduce Motion only the fade.
    private func enter() {
        guard !appeared else { return }
        if stillFrame {
            appeared = true
            return
        }
        withAnimation(Motion.isReduced(reduceMotion) ? .easeOut(duration: 0.3) : Motion.entry(duration: 0.9).delay(0.2)) {
            appeared = true
        }
    }

    /// Filter and sort once per render. Range selection, bulk commands, the
    /// inspector and the sidebar all need the same visible order.
    private struct Display {
        let groups: [RowGroup]
        let ordered: [ProfileRowItem]
        let ids: [UUID]
        let selected: [ProfileRowItem]
        let countLine: String
    }

    private var usesLazyRows: Bool { rows.count > 40 }

    private var display: Display {
        let matches = visibleRows
        let groups = Self.grouped(matches, filter: filter, order: order.wrappedValue)
        let ordered = groups.flatMap(\.rows)
        let running = matches.lazy.filter(\.isActive).count
        let count: String
        if matches.count != rows.count {
            count = running > 0
                ? String(format: L("profiles.filteredRunning"), matches.count, rows.count, running)
                : String(format: L("profiles.filtered"), matches.count, rows.count)
        } else {
            count = running > 0
                ? String(format: L("profiles.countRunning"), rows.count, running)
                : String(format: L("profiles.count"), rows.count)
        }
        return Display(groups: groups, ordered: ordered, ids: ordered.map(\.id),
                       selected: selection.isEmpty ? [] : ordered.filter { selection.contains($0.id) }, countLine: count)
    }

    private enum GroupKind: Hashable { case pinned, recent, attention, running, ready }

    private struct RowGroup: Identifiable {
        let kind: GroupKind
        let rows: [ProfileRowItem]
        var id: GroupKind { kind }
    }


    private static func grouped(_ matches: [ProfileRowItem], filter: ProfileFilter, order: ProfileListOrder) -> [RowGroup] {
        if filter == .recent {
            let recent = ProfileListOrder.lastUsed.sorted(matches, name: { $0.name }, lastUsed: { $0.lastUsed })
            return recent.isEmpty ? [] : [RowGroup(kind: .recent, rows: recent)]
        }
        let pins = matches.compactMap { row in row.pinRank.map { (rank: $0, row: row) } }
            .sorted { $0.rank < $1.rank }.map(\.row)
        let visible = order.sorted(matches.filter { $0.pinRank == nil }, name: { $0.name }, lastUsed: { $0.lastUsed })
        return [RowGroup(kind: .pinned, rows: pins),
                RowGroup(kind: .attention, rows: visible.filter(\.needsAttention)),
                RowGroup(kind: .running, rows: visible.filter { !$0.needsAttention && $0.isActive }),
                RowGroup(kind: .ready, rows: visible.filter { !$0.needsAttention && !$0.isActive })]
            .filter { !$0.rows.isEmpty }
    }


    private var visibleRows: [ProfileRowItem] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { row in
            filter.includes(row) && (query.isEmpty || Self.matches(row, query))
        }
    }

    /// The search finds a profile by its name, one of its tags or its notes — and by where it
    /// exits: its proxy's address, the country's name as the row shows it or its two letters
    /// alone ("DE"), "Direct" (`ProfileRowItem.exitSearchTexts`).
    nonisolated static func matches(_ row: ProfileRowItem, _ query: String) -> Bool {
        if row.name.localizedCaseInsensitiveContains(query) { return true }
        if row.duplicateCode?.localizedCaseInsensitiveContains(query) == true && query.hasPrefix("#") { return true }
        if row.tags.contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return true }
        if row.notes.localizedCaseInsensitiveContains(query) { return true }
        if row.exitSearchTexts.contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return true }
        return row.exitCountryCode?.caseInsensitiveCompare(query) == .orderedSame
    }

    private func header(_ list: Display) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(filter == .all ? L("profiles.title") : filter.title)
                    .lumenPageTitle()
                    .lineLimit(1)
                    .help(filter.title)
                    .foregroundStyle(Theme.textPrimary)
                Text(list.countLine)
                    .font(.lumenBody)
                    .foregroundStyle(Theme.textSecondary)
                    .monospacedDigit()
            }
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 110, alignment: .leading)
            Spacer(minLength: 12)
            if isWorking {
                ProgressView().controlSize(.small).transition(.opacity)
            }
            // No ⌘K here: that is the command palette's (the sidebar's "Commands and Search"), and
            // this field only filters the list.
            LumenSearchField(text: $search, prompt: L("profiles.search"))
                #if DEBUG
                .background(SettingsFlowCheck.mark(.search))
                #endif
                .frame(minWidth: 100, maxWidth: 280)
            Button {
                showsInspector.wrappedValue.toggle()
            } label: {
                Image(systemName: "sidebar.right")
            }
            .buttonStyle(LumenIconButtonStyle(size: 32, isOn: showsInspector.wrappedValue))
            .help(showsInspector.wrappedValue ? L("inspector.hide") : L("inspector.show"))
            .accessibilityLabel(showsInspector.wrappedValue ? L("inspector.hide") : L("inspector.show"))
            // Import beside New Profile, not only in the ⋯ menu (a tester found OpenVPN only behind
            // one): a profile from another Mac or a backup is how a second Mac starts.
            Button(action: actions.importProfile) {
                Image(systemName: "square.and.arrow.down")
            }
            .buttonStyle(LumenIconButtonStyle(size: 32))
            .help(L("profiles.import.help"))
            .accessibilityLabel(L("profiles.menu.import"))
            // Only what is done rarely, in groups: import, sync, the network guard, automation and the
            // master password (they are in Settings and ⌘K too).
            MoreMenu {
                Button(L("project.new")) { actions.showProjects(list.selected.map(\.id)) }
                Button(L("collection.new"), action: actions.newCollection)
                if case .saved(let rule) = filter {
                    Button(L("collection.edit")) { actions.editCollection(rule) }
                    Button(L("collection.delete")) { actions.deleteCollection(rule) }
                }
                Menu(L("profiles.columns")) { columnOptions }
                if !filter.hasFixedOrder {
                    Picker(L("profiles.sort"), selection: order) {
                        Text(L("profiles.sort.created")).tag(ProfileListOrder.created)
                        Text(L("profiles.sort.name")).tag(ProfileListOrder.name)
                        Text(L("profiles.sort.lastUsed")).tag(ProfileListOrder.lastUsed)
                    }
                }
                Divider()
                Button(L("profiles.menu.import"), action: actions.importProfile)
                Divider()
                Button(L("profiles.menu.sync"), action: actions.openSync)
                Button(L("profiles.menu.syncNow")) { actions.syncNow?() }
                    .disabled(actions.syncNow == nil)
                Divider()
                Button(L("guide.title"), action: actions.openGuide)
                Button(L("profiles.menu.guard"), action: actions.openGuard)
                Button(L("profiles.menu.automation"), action: actions.openAutomation)
                Divider()
                Button(L("profiles.menu.changePassword"), action: actions.changePassword)
            }
            #if DEBUG
            .background(SettingsFlowCheck.mark(.profileMenu))
            #endif
            .help(L("profiles.menu.more"))
            .accessibilityLabel(L("profiles.menu.more"))
            Button(action: actions.newProfile) {
                Label(L("profiles.action.new"), systemImage: "plus")
            }
            .buttonStyle(.lumenPrimary)
            .fixedSize()
            #if DEBUG
            .background(SettingsFlowCheck.mark(.headerNew))
            #endif
            // ⌘N is the File menu's New Profile, which works from every window.
            .help(L("profiles.action.new.help"))
        }
        .frame(height: Self.headerHeight)
        .padding(.leading, 28)
        .padding(.trailing, Self.headerTrailing)
        .padding(.top, Self.headerTop)
        .padding(.bottom, 16)
        .animation(Theme.hoverAnimation, value: isWorking)
    }


    /// `compact`: the inspector stands beside the list (`main`).
    @ViewBuilder
    private func content(_ list: Display, compact: Bool) -> some View {
        if rows.isEmpty, let indexNotice, indexNotice.kind != .unlisted {
            // Not "no profiles yet": the index that lists them is missing or unreadable (the notice
            // above says so), and their folders are kept.
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty {
            EmptyProfilesView(onNew: actions.newProfile, onGuide: actions.openGuide, onImport: actions.importProfile,
                              onProxies: proxyCount == nil ? nil : actions.openProxies)
        } else if list.ids.isEmpty {
            NoMatchesView(query: search.trimmingCharacters(in: .whitespacesAndNewlines), tag: filter.tagName) {
                withAnimation(Theme.appearAnimation) {
                    filter = .all
                    search = ""
                }
            }
        } else {
            GeometryReader { geometry in
                let columns = ProfileColumns(contentWidth: geometry.size.width, compact: compact,
                                             exit: showExit, device: showDevice, tags: separateTags, lastLaunch: showLastLaunch)
                // The column titles stay above the list as it scrolls: at 200 profiles they said which
                // column is which only on the first screen.
                VStack(spacing: 0) {
                columnHeader(columns)
                    .padding(.horizontal, columns.margin)
                ScrollViewReader { scroll in
                    ScrollView {
                        listStack(columns, list)
                            .padding(.horizontal, columns.margin)
                            // The last row stays above the floating bar.
                            .padding(.bottom, list.selected.count >= 2 ? 88 : 24)
                    }
                    .scrollIndicators(.automatic)
                    .animation(usesLazyRows || Motion.isReduced(reduceMotion) ? nil : Motion.reflow, value: list.ids)
                    .onChange(of: revealCreated.wrappedValue, initial: true) { _, id in
                        guard let id else { return }
                        selection.select([id])
                        scroll.scrollTo(id, anchor: .center)
                        revealCreated.wrappedValue = nil
                    }
                }
                }
            }
            // Remove obsolete rows before showing the empty group. Keep
            // the fade when the list returns.
            .transition(.asymmetric(insertion: .opacity, removal: .identity))
        }
    }

    /// Keep small lists eager. For a large catalogue each lazy child is one
    /// stable profile ID, even as a launch moves it between groups. Making a
    /// whole group one lazy child both laid out every row and could leave an
    /// empty viewport after returning from a profile (UISnapshots.listAfterReturn).
    /// Use total size so typing in the search field doesn't replace the stack.
    @ViewBuilder
    private func listStack(_ columns: ProfileColumns, _ list: Display) -> some View {
        if lazyListControl {
            // Historical comparison used only by the snapshot check.
            LazyVStack(alignment: .leading, spacing: 0) { listItems(columns, list) }
        } else if usesLazyRows {
            let headers = Dictionary(uniqueKeysWithValues: list.groups.compactMap { group in
                group.rows.first.map { ($0.id, group) }
            })
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(list.ordered) { row in
                    VStack(alignment: .leading, spacing: 0) {
                        if let group = headers[row.id] { groupHeader(group, list) }
                        profileRow(row, columns, list)
                    }
                }
                footnote
            }
        } else {
            VStack(alignment: .leading, spacing: 0) { listItems(columns, list) }
        }
    }

    @ViewBuilder
    private func listItems(_ columns: ProfileColumns, _ list: Display) -> some View {
        ForEach(list.groups) { group in
            // One group alone has no caption: "Ready to launch 50" under the column titles read as
            // a second header, and the count is the header's own ("Profiles: 50").
            VStack(alignment: .leading, spacing: 0) {
                groupHeader(group, list)
                ForEach(group.rows) { row in profileRow(row, columns, list) }
            }
        }
        footnote
    }

    @ViewBuilder
    private var columnOptions: some View {
        Toggle(L("profiles.column.exit"), isOn: $showExit)
        Toggle(L("profiles.column.appearsAs"), isOn: $showDevice)
        Toggle(L("profiles.columns.tags"), isOn: $separateTags)
        Toggle(L("profiles.columns.lastLaunch"), isOn: $showLastLaunch)
        Divider()
        Text(L("profiles.columns.fit"))
        Button(L("profiles.columns.reset")) {
            showExit = true
            showDevice = true
            separateTags = false
            showLastLaunch = false
        }
        .disabled(showExit && showDevice && !separateTags && !showLastLaunch)
    }

    private func columnHeader(_ columns: ProfileColumns) -> some View {
        HStack(spacing: ProfileColumns.gap) {
            Group {
                if filter.hasFixedOrder {
                    Text(L("profiles.column.name")).lumenCaps()
                } else {
                    SortableColumnTitle(title: L("profiles.column.name"), sorted: order.wrappedValue == .name, ascending: true,
                                        help: L(order.wrappedValue == .name ? "profiles.sort.name.on" : "profiles.sort.name.help")) {
                        order.wrappedValue = order.wrappedValue == .name ? .created : .name
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, ProfileColumns.nameInset)
            if columns.showsTags {
                Text(L("editor.tags")).lumenCaps().frame(width: ProfileColumns.tags, alignment: .leading)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.column("tags")))
                    #endif
            }
            if columns.showsExit {
                Text(L(columns.compact ? "inspector.exit" : "profiles.column.exit")).lumenCaps()
                    .frame(width: columns.exitWidth, alignment: .leading)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.column("exit")))
                    #endif
            }
            if columns.showsAppearsAs {
                Text(L("profiles.column.appearsAs")).lumenCaps().frame(width: ProfileColumns.appearsAs, alignment: .leading)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.column("device")))
                    #endif
            }
            if columns.showsLastLaunch {
                Text(L("profiles.column.lastUsed")).lumenCaps().frame(width: ProfileColumns.lastLaunch, alignment: .leading)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.column("date")))
                    #endif
            }
            // The State column says when a stopped profile was last launched: its title sorts by that.
            Group {
                if filter.hasFixedOrder {
                    Text(L("profiles.column.state")).lumenCaps()
                } else {
                    SortableColumnTitle(title: L("profiles.column.state"), sorted: order.wrappedValue == .lastUsed, ascending: false,
                                        help: L(order.wrappedValue == .lastUsed ? "profiles.sort.lastUsed.on" : "profiles.sort.lastUsed.help")) {
                        order.wrappedValue = order.wrappedValue == .lastUsed ? .created : .lastUsed
                    }
                }
            }
            // Over the states' words, past their marks' slot.
            .padding(.leading, ProfileColumns.stateMark + 7)
            .frame(width: columns.state, alignment: .leading)
            if !columns.compact { Color.clear.frame(width: ProfileColumns.actions, height: 1) }
        }
        .lineLimit(1)
        .padding(.horizontal, ProfileColumns.rowPadding)
        .contentShape(Rectangle())
        .contextMenu { columnOptions }
        .frame(height: 30)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 1) }
    }

    @ViewBuilder
    private func groupHeader(_ group: RowGroup, _ list: Display) -> some View {
        let kind = group.kind
        if list.groups.count > 1 {
            HStack(spacing: 8) {
                Text(groupTitle(kind)).lumenCaps(kind == .attention ? Theme.danger : Theme.textTertiary)
                Text(verbatim: "\(group.rows.count)").lumenCaps(kind == .attention ? Theme.danger : Theme.textTertiary)
                    .monospacedDigit()
            }
            .padding(.leading, ProfileColumns.rowPadding + ProfileColumns.nameInset)
            .frame(height: 42, alignment: .bottomLeading)
            .padding(.bottom, 6)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        } else {
            Color.clear.frame(height: 6)
        }
    }

    private func profileRow(_ row: ProfileRowItem, _ columns: ProfileColumns, _ list: Display) -> some View {
        let selected = list.selected
        return ProfileRow(row: row, columns: columns, actions: actions, isSelected: selection.contains(row.id),
                   showsCheckbox: selected.count >= 2, height: appearance.density.rowHeight,
                   countryBackdrop: appearance.countryBackdrop,
                   // One of several selected: its context menu is the selection's.
                   selection: selected.count >= 2 && selection.contains(row.id) ? selected : [],
                   onClick: { click in selection.click(row.id, click, order: list.ids) },
                   // A double click is what a person opens a thing with: the profile is
                   // launched, and stays the chosen one.
                   onDoubleClick: {
                       selection.select([row.id])
                       if row.activity == .stopped { actions.launch(row.id) }
                   })
            .onDrag {
                actions.tagDrag.begin(row: row.id, selected: selected.map(\.id), source: filter.tagName)
            } preview: {
                Label(selection.contains(row.id) && selected.count > 1
                      ? String(format: L("tags.drop.selection"), selected.count) : row.name,
                      systemImage: "tag").padding(8).background(Theme.raised, in: RoundedRectangle(cornerRadius: 8))
            }
            #if DEBUG
            .background(SettingsFlowCheck.mark(.row(row.id)))
            .background { if selection.contains(row.id) { SettingsFlowCheck.mark(.selected(row.id)) } }
            #endif
    }

    private func groupTitle(_ kind: GroupKind) -> String {
        switch kind {
        case .pinned: return ProfileFilter.pinned.title
        case .recent: return ProfileFilter.recent.title
        case .attention: return L("profiles.group.attention")
        case .running: return L("profiles.group.running")
        case .ready: return L("profiles.group.ready")
        }
    }

    private var footnote: some View {
        Label(L("profiles.footnote.sealed"), systemImage: "lock")
            .font(.system(size: 12))
            .foregroundStyle(Theme.textTertiary)
            .padding(.leading, ProfileColumns.rowPadding + ProfileColumns.nameInset)
            .padding(.top, 18)
    }
}

/// Column widths, and whether "Appears as" fits (the name column takes what is left).
struct ProfileColumns {
    static let gap: CGFloat = 12
    static let rowPadding: CGFloat = 8
    /// The checkbox's slot plus the letters' circle: where names start.
    static let nameInset: CGFloat = 20 + 12 + 30 + 12
    /// Wide enough for "Settings cannot be read" with its sign, whole (R1).
    static let exit: CGFloat = 192
    static let appearsAs: CGFloat = 150
    /// The state column's width while the name keeps its own.
    static let fullState: CGFloat = 196
    /// The narrowest it gets.
    static let minimumState: CGFloat = 132
    static let actions: CGFloat = 68
    /// The slot of a state's mark, before its words.
    static let stateMark: CGFloat = 14
    /// The name's slot (its letters' circle included).
    static let minimumName: CGFloat = 200

    /// The list beside the inspector under the header: the name, the exit as its flag and code (or
    /// its sign alone), the state — no "Appears as", no buttons, narrower page margins.
    let compact: Bool
    /// The exit column: wide enough for "Settings cannot be read", or for a flag and a code.
    let exitWidth: CGFloat
    /// The list's margin at each side.
    let margin: CGFloat
    static let tags: CGFloat = 132
    static let lastLaunch: CGFloat = 142
    let showsExit: Bool
    let showsTags: Bool
    let showsLastLaunch: Bool
    let showsAppearsAs: Bool
    /// The state column: full, or narrower in a narrow window rather than leaving the name a few
    /// letters ("Mar…", "N…" at the narrowest window: CI run 555's profiles-narrow).
    let state: CGFloat

    /// The narrowest list whose rows keep every column but "Appears as" at their full widths: 20 pt
    /// page margins and the rows' own padding on both sides, the columns, the narrowest name.
    static let minimumContentWidth: CGFloat = 2 * 20 + 2 * Self.rowPadding + Self.exit + Self.fullState + Self.actions + 3 * Self.gap + Self.minimumName

    static let compactExit: CGFloat = 48
    static let compactState: CGFloat = 162
    static let compactMargin: CGFloat = 12
    /// The narrowest compact list: its margins and padding, the checkbox, a name of 120 pt beside its
    /// circle, the exit, the state.
    static let minimumCompactWidth: CGFloat = 2 * Self.compactMargin + 2 * Self.rowPadding + Self.nameInset + 120 + Self.compactExit + Self.compactState + 2 * Self.gap

    init(contentWidth: CGFloat, compact: Bool = false, exit: Bool = true, device: Bool = true,
         tags: Bool = false, lastLaunch: Bool = false) {
        self.compact = compact
        showsExit = exit
        exitWidth = compact ? Self.compactExit : Self.exit
        margin = compact ? Self.compactMargin : 20
        // Explicitly requested extra columns take precedence over the default
        // device column. When space runs out, tags return to the name cell.
        let minimum = (compact ? Self.minimumCompactWidth : Self.minimumContentWidth)
            - (exit ? 0 : exitWidth + Self.gap)
        var space = contentWidth - minimum
        func fits(_ wanted: Bool, width: CGFloat) -> Bool {
            guard wanted, space >= width + Self.gap else { return false }
            space -= width + Self.gap
            return true
        }
        showsLastLaunch = fits(lastLaunch, width: Self.lastLaunch)
        showsTags = fits(tags, width: Self.tags)
        showsAppearsAs = fits(device && (!compact || !exit), width: Self.appearsAs)
        let short = max(0, minimum - contentWidth)
        state = compact ? Self.compactState : max(Self.minimumState, Self.fullState - short)
    }
}

// MARK: - Sidebar

private struct ProfilesSidebar: View {
    @Environment(\.tagColors) private var tagColors
    let rows: [ProfileRowItem]
    let selectedIDs: [UUID]
    let sync: SyncLine
    @Binding var filter: ProfileFilter
    @Binding var section: ProfilesSection
    /// Nil: the window has no Proxies section (no list model).
    let proxyCount: Int?
    var proxyAlerts = 0
    /// The window has the Virtual machines section (the build carries them).
    var showsVirtualMachines = false
    /// The window has the Scenarios section; without it the row opens what `actions` has.
    var showsScenarios = false

    /// The window has the Warm-up section.
    var showsWarmUp = false
    let actions: ProfileActions
    var rights: RightsLine?
    var pendingUpdate: UpdateOffer?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // The window's traffic lights sit in this band.
            Color.clear.frame(height: 44)
            LumenBrandLockup.sidebar
                .padding(.leading, 8)
                .padding(.bottom, 16)
            paletteButton
                .padding(.bottom, 10)
            item(.all, title: L("profiles.title"))
            if let proxyCount { proxiesItem(proxyCount) }
            if showsVirtualMachines { virtualMachinesItem }
            if showsWarmUp {
                SidebarItem(symbol: "flame", title: L("warm.title"), count: nil, selected: section == .warmUp) {
                    withAnimation(Theme.appearAnimation) { section = .warmUp }
                }
            }
            // What was behind a menu, in the interface (the owner, 10 November): the scenario
            // editor, the automation API's settings, the app's help.
            SidebarItem(symbol: "play.rectangle", title: L("scenarios.title"), count: nil, selected: showsScenarios && section == .scenarios) {
                if showsScenarios { withAnimation(Theme.appearAnimation) { section = .scenarios } } else { actions.openScenarios() }
            }
            toolItem(symbol: "terminal", title: L("settings.section.automation"), action: actions.openAutomation)
            toolItem(symbol: "book", title: L("sidebar.help"), action: actions.openHelp)
            // The collections and the tags take what the window has left and scroll within it:
            // what is above and the foot keep their places. Rows of a fixed number pushed Lock and
            // Settings out at the window's foot (CI run 557, a 1024 × 768 screen; the window may be
            // 560 pt tall).
            ScrollViewReader { list in
                ScrollView { collectionsAndTags }
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.sidebarScroll))
                    #endif
                    .scrollIndicators(.hidden)
                    .onChange(of: filter, initial: true) { _, value in
                        switch value {
                        case .tag, .saved: list.scrollTo(value)
                        default: break
                        }
                    }
            }
            .frame(maxHeight: .infinity)
            .padding(.bottom, 12)
            if let pendingUpdate {
                UpdateSidebarRow(offer: pendingUpdate, action: actions.openUpdate)
                    .padding(.bottom, 8)
            }
            SyncStatusButton(sync: sync, action: actions.openSync)
                .padding(.bottom, rights == nil ? 8 : 2)
            if let rights {
                RightsStatusButton(title: rights.title, caption: rights.caption, warning: rights.warning, action: actions.openAccount)
                    .padding(.bottom, 8)
            }
            HStack(spacing: 8) {
                Button(action: actions.lock) {
                    Label(L("profiles.action.lock"), systemImage: "lock")
                }
                .buttonStyle(LumenButtonStyle(kind: .secondary, fullWidth: true))
                .help(L("profiles.action.lock.help"))
                #if DEBUG
                .background(SettingsFlowCheck.mark(.sidebarLock))
                #endif
                Button(action: actions.openSettings) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(LumenIconButtonStyle(size: 30))
                .help(L("profiles.menu.settings"))
                .accessibilityLabel(L("profiles.menu.settings"))
                #if DEBUG
                .background(SettingsFlowCheck.mark(.sidebarSettings))
                #endif
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var collectionsAndTags: some View {
        VStack(alignment: .leading, spacing: 2) {
            caption(L("profiles.filters"))
            if filter == .pinned || rows.contains(where: ProfileFilter.pinned.includes) { item(.pinned) }
            if filter == .recent || rows.contains(where: ProfileFilter.recent.includes) { item(.recent) }
            item(.running)
            item(.proxied)
            // Only while there are such profiles (or it is the list shown): then in red, as
            // the count beside Proxies.
            let failing = rows.filter(ProfileFilter.proxyFailing.includes).count
            if failing > 0 || (section == .profiles && filter == .proxyFailing) {
                sidebarButton(symbol: ProfileFilter.proxyFailing.symbol, title: ProfileFilter.proxyFailing.title,
                              count: failing, alert: failing > 0,
                              selected: section == .profiles && filter == .proxyFailing) {
                    filter = .proxyFailing
                    section = .profiles
                }
                .help(L("profiles.filter.proxyFailing.help"))
            }
            item(.direct)
            if filter == .privateRelay || rows.contains(where: ProfileFilter.privateRelay.includes) {
                item(.privateRelay)
            }
            item(.ephemeral)
            // Only while there are such profiles, or it is the list shown.
            if showsWarmUp, rows.contains(where: \.neverWarmed) || (section == .profiles && filter == .notWarmed) {
                item(.notWarmed)
            }
            sidebarButton(symbol: "square.stack", title: L("project.title"), count: actions.projectCount,
                          selected: false) { actions.showProjects(nil) }
                #if DEBUG
                .background(SettingsFlowCheck.mark(.projects))
                #endif
            HStack {
                caption(L("collection.mine"))
                Spacer()
                Button(action: actions.newCollection) { Image(systemName: "plus") }
                    .buttonStyle(LumenIconButtonStyle(size: 24))
                    .help(L("collection.new"))
                    .accessibilityLabel(L("collection.new"))
                    .padding(.top, 14)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.newCollection))
                    #endif
            }
            ForEach(actions.collections) { rule in
                HStack(spacing: 2) {
                    item(.saved(rule)).help(rule.name)
                    if section == .profiles && filter == .saved(rule) {
                        Button { actions.editCollection(rule) } label: { Image(systemName: "pencil") }
                            .buttonStyle(LumenIconButtonStyle(size: 24))
                            .accessibilityLabel(L("collection.edit"))
                            .help(L("collection.edit"))
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.editCollection))
                            #endif
                    }
                }
                .id(ProfileFilter.saved(rule))
                .contextMenu {
                    Button(L("collection.edit")) { actions.editCollection(rule) }
                    Button(L("collection.delete"), role: .destructive) { actions.deleteCollection(rule) }
                }
            }
            let tags = ProfileTags.groups(in: rows.lazy.map(\.tags), selected: filter.tagName)
            if !tags.isEmpty {
                caption(L("profiles.tags"))
                ForEach(tags, id: \.name) { tag in tagItem(tag.name, count: tag.count).id(ProfileFilter.tag(tag.name)) }
            }
        }
        .padding(.bottom, 4)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .lumenCaps()
            .padding(.leading, 10)
            .padding(.top, 20)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    /// The command palette, where a person looks for a way to anything: a field's look, its keys
    /// at the end, and a click opens it.
    private var paletteButton: some View {
        Button(action: actions.openPalette) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
                Text(L("sidebar.palette"))
                    .font(.lumenBody)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    // "Commands and Search" was cut to "Commands and S…" beside its keys.
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                KeyCap(keys: "⌘K", small: true) // l10n: not text
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.field))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.fieldBorder, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L("sidebar.palette.help"))
    }

    /// A row that opens a window or a sheet of its own, not a section of this one: no count, never
    /// the chosen one.
    private func toolItem(symbol: String, title: String, action: @escaping () -> Void) -> some View {
        SidebarItem(symbol: symbol, title: title, count: nil, selected: false, action: action)
    }

    private func item(_ value: ProfileFilter, title: String? = nil) -> some View {
        sidebarButton(symbol: value.symbol, title: title ?? value.title, count: rows.filter(value.includes).count,
                      selected: section == .profiles && filter == value) {
            filter = value
            section = .profiles
        }
        #if DEBUG
        .background(SettingsFlowCheck.mark(.filter(value)))
        #endif
    }

    /// A tag: its colour's dot in place of "#", and its menu, where the colour is chosen for every
    /// profile with the tag.
    private func tagItem(_ tag: String, count: Int) -> some View {
        let value = ProfileFilter.tag(tag)
        let color = tagColors.color(of: tag)
        return SidebarItem(symbol: value.symbol, dot: color, title: tag, count: count,
                           selected: section == .profiles && filter == value) {
            withAnimation(Theme.appearAnimation) {
                filter = value
                section = .profiles
            }
        }
        .help(tag + "\n" + L("tags.color.hint"))
        .modifier(ProfileTagDestination(drag: actions.tagDrag, tag: tag))
        #if DEBUG
        .background(SettingsFlowCheck.mark(.filter(value)))
        #endif
        .contextMenu {
            if section == .profiles, !selectedIDs.isEmpty, filter != value {
                Button(L("tags.drop.selected")) {
                    actions.tagDrag.offer(ids: selectedIDs, source: filter.tagName, target: tag)
                }
                Divider()
            }
            Button(L("tags.rename.menu")) { actions.renameTag(tag) }
            Menu(L("tags.color.menu")) {
                ForEach(0..<ProfileAvatarStyle.colorCount, id: \.self) { index in
                    Toggle(isOn: Binding(get: { color == index }, set: { _ in actions.setTagColor(tag, index) })) {
                        Label { Text(TagDot.name(index)) } icon: { Image(nsImage: Self.dotImage(index)) }
                    }
                }
                Divider()
                Button(L("tags.color.none")) { actions.setTagColor(tag, nil) }
                    .disabled(color == nil)
            }
        }
    }

    /// A colour's dot for a menu item: drawn in its colour, not as a template the menu would tint.
    private static func dotImage(_ color: Int) -> NSImage {
        let tone = NSColor(hex: ProfileAvatar.palette[color % ProfileAvatar.palette.count].text)
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            tone.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    /// The proxy list: a section of the window, beside the profiles. Proxies whose last check
    /// failed are counted in red.
    private func proxiesItem(_ count: Int) -> some View {
        sidebarButton(symbol: "globe", title: L("proxies.title"), count: proxyAlerts > 0 ? proxyAlerts : count,
                      alert: proxyAlerts > 0, selected: section == .proxies) {
            section = .proxies
        }
    }

    /// The virtual machines: profiles that are whole Macs (docs/VM.md), a section of their own.
    private var virtualMachinesItem: some View {
        SidebarItem(symbol: "macwindow.on.rectangle", title: L("vm.title"), count: nil,
                    selected: section == .virtualMachines) {
            withAnimation(Theme.appearAnimation) { section = .virtualMachines }
        }
    }

    private func sidebarButton(symbol: String, title: String, count: Int, alert: Bool = false, selected: Bool,
                               choose: @escaping () -> Void) -> some View {
        SidebarItem(symbol: symbol, title: title, count: count, alert: alert, selected: selected) {
            withAnimation(Theme.appearAnimation) { choose() }
        }
    }
}

/// One of the sidebar's items (the design's `nav`): `t2`, white under the pointer and when chosen
/// (on 6.5 % white); its count at the end, in red with a dot when it is an alert.
struct SidebarItem: View {
    let symbol: String
    /// A tag's colour: its dot in place of the symbol.
    var dot: Int?
    let title: String
    /// Nil: a row that counts nothing (the scenario editor, the automation API, Help).
    let count: Int?
    var alert = false
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Group {
                    if let dot {
                        TagDot(color: dot, size: 8)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: 13))
                            .foregroundStyle(selected || hovered ? Theme.textPrimary : Theme.textTertiary)
                    }
                }
                .frame(width: 18)
                Text(title)
                    .font(.lumenBody)
                    .foregroundStyle(selected || hovered ? Theme.textPrimary : Theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if alert || count != nil {
                    HStack(spacing: 6) {
                        if alert {
                            Circle().fill(Theme.danger).frame(width: 5, height: 5)
                        }
                        if let count {
                            Text(verbatim: "\(count)")
                                .font(.lumenSecondary)
                                .foregroundStyle(alert ? Theme.danger : Theme.textTertiary)
                                .monospacedDigit()
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Theme.rowSelected : (hovered ? Theme.rowHover : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(Motion.hover(hovered), value: hovered)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SyncStatusButton: View {
    let sync: SyncLine
    let action: () -> Void

    var body: some View {
        SyncClock(line: sync) { now in button(text: sync.title(at: now)) }
    }

    private func button(text: String) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(sync.needsAttention ? Theme.warning : Theme.textTertiary)
                    .frame(width: 18)
                if case .synced(let date) = sync {
                    // Two even lines — what, and when — instead of one sentence broken where it
                    // happens to break ("Синхронизировано 4 / минуты назад").
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L("profiles.sync.synced.title"))
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.textSecondary)
                        Text(date.shownRelative)
                            .font(.lumenCaption)
                            .foregroundStyle(Theme.textTertiary)
                            .monospacedDigit()
                    }
                    .lineLimit(1)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(text)
                } else {
                    Text(text)
                        .font(.lumenSecondary)
                        .foregroundStyle(sync.needsAttention ? Theme.warning : Theme.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 8)
        .help(L("profiles.menu.sync"))
    }

    private var symbol: String {
        switch sync {
        case .off: return "arrow.triangle.2.circlepath"
        case .notYet, .compareAgain: return "icloud"
        case .synced: return "checkmark.icloud"
        case .syncing, .finishingPrevious: return "arrow.triangle.2.circlepath"
        case .attention, .hold, .accountNeeded: return "exclamationmark.triangle"
        }
    }
}

// MARK: - Row

/// One profile (the design's `row`): a checkbox (under the pointer, or while some are selected),
/// its letters with the running dot, its name and tags; where it exits; how sites see it; its
/// state; and, under the pointer or selected, Launch or Stop and the ⋯ menu.
struct ProfileRow: View {
    let row: ProfileRowItem
    let columns: ProfileColumns
    let actions: ProfileActions
    var isSelected = false
    /// Several rows are selected: every row shows its checkbox (one selected — the inspector's — shows its own).
    var showsCheckbox = false
    var height: CGFloat = 52
    /// Settings › Appearance: the exit country's flag fading behind the row (`CountryBackdrop`).
    var countryBackdrop = false
    /// The selected rows, when this row is one of several: a right click on it then offers what
    /// can be done to all of them (`SelectionMenuItems`), as the Finder does — not this row's own
    /// menu, which would act on one profile while thirty are selected.
    var selection: [ProfileRowItem] = []
    /// A click on the row itself (not on its buttons or menu): selects it (`ProfileSelection`).
    var onClick: (ProfileSelection.Click) -> Void = { _ in }
    var onDoubleClick: () -> Void = {}
    @State private var hovered = false

    var body: some View {
        ProfileRowContent(row: row, columns: columns, actions: actions, isSelected: isSelected,
                          showsCheckbox: showsCheckbox, height: height, countryBackdrop: countryBackdrop,
                          hovered: hovered, onClick: onClick)
        .contentShape(Rectangle())
        // The row's buttons and ⋯ menu take their own clicks; a click anywhere else selects, and
        // the second click of a double click, made with no modifier, launches (the first selected).
        // One gesture, told apart by the event's click count: a second gesture beside it, for two
        // taps, also heard clicks on the row's checkbox — two quick ones there dropped the whole
        // selection for that one row and launched it (the owner, 12 November).
        .onTapGesture {
            let click = ProfileSelection.Click.current
            if click == .plain, (NSApp.currentEvent?.clickCount ?? 1) == 2 { onDoubleClick() } else { onClick(click) }
        }
        .onHover { hovered = $0 }
        .animation(Motion.hover(hovered), value: hovered)
        .contextMenu {
            if selection.count >= 2 {
                SelectionMenuItems(rows: selection, actions: actions)
            } else {
                ProfileMenuItems(row: row, actions: actions)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text([row.name, row.duplicateCode].compactMap { $0 }.joined(separator: " ")))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

}

// Keep the row's cells behind a concrete view boundary. Applying gestures and
// the context menu to their full SwiftUI tuple copied it on every launch update.
private struct ProfileRowContent: View {
    @Environment(\.tagColors) private var tagColors
    let row: ProfileRowItem
    let columns: ProfileColumns
    let actions: ProfileActions
    let isSelected: Bool
    let showsCheckbox: Bool
    let height: CGFloat
    let countryBackdrop: Bool
    let hovered: Bool
    let onClick: (ProfileSelection.Click) -> Void

    var body: some View {
        HStack(spacing: ProfileColumns.gap) {
            checkbox
            // Over a flag: a soft shadow keeps the avatar and the name apart from its colours.
            nameCell
                .shadow(color: backdropCountry == nil ? .clear : Color.black.opacity(0.6), radius: 2.5, y: 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if columns.showsTags {
                tagsCell.frame(width: ProfileColumns.tags, alignment: .leading)
            }
            if columns.showsExit {
                exitCell.frame(width: columns.exitWidth, alignment: .leading)
            }
            if columns.showsAppearsAs {
                seenCell.frame(width: ProfileColumns.appearsAs, alignment: .leading)
            }
            if columns.showsLastLaunch {
                Text(row.lastUsed.map { $0.shown(date: .numeric, time: .shortened) } ?? "—")
                    .font(.lumenSecondary)
                    .monospacedDigit()
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .help(row.lastUsed.map { $0.shown(date: .long, time: .standard) } ?? "")
                    .frame(width: ProfileColumns.lastLaunch, alignment: .leading)
            }
            stateCell.frame(width: columns.state, alignment: .leading)
            // Beside the inspector the row has no buttons of its own: the inspector has them, and
            // the context menu.
            if !columns.compact { actionsCell.frame(width: ProfileColumns.actions, alignment: .trailing) }
        }
        .padding(.horizontal, ProfileColumns.rowPadding)
        .frame(height: height)
        .background(alignment: .leading) {
            ZStack(alignment: .leading) {
                (isSelected ? Theme.rowSelected : (hovered ? Theme.rowHover : Color.clear))
                if let code = backdropCountry { CountryBackdrop(code: code) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(isSelected ? Theme.hairline : Color.clear, lineWidth: 1))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.divider).frame(height: 1)
                .padding(.leading, ProfileColumns.rowPadding + ProfileColumns.nameInset - 18)
        }
    }

    private var checkbox: some View {
        Button {
            onClick(.toggle)
        } label: {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isSelected ? Theme.textPrimary : Color.clear)
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(isSelected ? Theme.textPrimary : Theme.strongBorder, lineWidth: 1.5))
                .overlay {
                    if isSelected {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.backdrop)
                    }
                }
                .frame(width: 16, height: 16)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if DEBUG
        .background(SettingsFlowCheck.mark(.profileCheck(row.id), action: { onClick(.toggle) }))
        #endif
        .opacity(isSelected || showsCheckbox || hovered ? 1 : 0)
        .accessibilityLabel(String(format: L("profiles.row.select"), row.name))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var backdropCountry: String? {
        countryBackdrop ? row.exitCountryCode : nil
    }

    private var nameCell: some View {
        HStack(spacing: 12) {
            ProfileAvatar(name: row.name, id: row.id, size: 30, style: row.avatar, running: row.isRunning)
            HStack(spacing: 8) {
                Text(row.name)
                    // Semibold: the name is what a row is read by, among 200 of them.
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                if let code = row.duplicateCode {
                    Text(code)
                        .font(.lumenSecondary.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .layoutPriority(2)
                        .help(code)
                }
                if row.pinRank != nil {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary)
                        .help(L("profiles.row.pinned"))
                        .accessibilityLabel(L("profiles.row.pinned"))
                }
                if !row.notes.isEmpty {
                    Image(systemName: "note.text")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textTertiary)
                        .accessibilityLabel(L("profiles.row.hasNotes"))
                }
                if let warmedAt = row.warmedAt {
                    Image(systemName: "flame")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textTertiary)
                        .help(String(format: L("profiles.row.warmed"), warmedAt.shownRelative))
                        .accessibilityLabel(String(format: L("profiles.row.warmed"), warmedAt.shownRelative))
                }
                if !columns.showsTags { tagsCell }
            }
        }
        .help(row.notes)
    }

    @ViewBuilder
    private var tagsCell: some View {
        if !row.tags.isEmpty || row.ephemeral {
            // Whole tags, as many as the column has room for, then "+N" — never a cut one
            // ("●clien…", a lone "…": CI run 555's profiles-narrow).
            let tags = row.tags + (row.ephemeral ? [L("profiles.row.ephemeralTag")] : [])
            ViewThatFits(in: .horizontal) {
                ForEach(Array(stride(from: tags.count, through: 0, by: -1)), id: \.self) { shown in
                    tagLine(tags, shown: shown)
                }
            }
            .accessibilityLabel(tags.joined(separator: ", "))
        }
    }

    /// The first `shown` tags and how many more there are.
    private func tagLine(_ tags: [String], shown: Int) -> some View {
        let rest = tags.count - shown
        let more = rest > 0 ? Text(verbatim: (shown > 0 ? "  +" : "+") + "\(rest)") : Text(verbatim: "")
        return (TagLine.text(Array(tags.prefix(shown)), colors: tagColors) + more)
            .font(.lumenSecondary)
            .foregroundStyle(Theme.textTertiary)
            .lineLimit(1)
            .fixedSize()
    }

    private var exitCell: some View {
        HStack(spacing: 6) {
            ExitLabel(exit: row.exit, note: row.exitNote, directCountry: row.directCountry,
                      signOnly: columns.compact)
        }
    }

    private var seenCell: some View {
        HStack(spacing: 6) {
            Text(row.appearsAs)
                .font(.lumenBody)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
        }
    }

    /// The state: its mark in a slot of its own, then its words — so that the words of every row
    /// start on one edge and a state is told by its mark's shape before it is read.
    @ViewBuilder
    private var stateCell: some View {
        if let reason = row.issueTitle {
            let action = L(row.exit == .unreadable ? "profiles.issue.recovery" : "profiles.issue.connection")
            let showReason = row.activity == .stopped && !row.exportOnly && !row.launchQueued
            HStack(spacing: 7) {
                Button {
                    onClick(.plain)
                    if row.exit == .unreadable { actions.edit(row.id) }
                    else { actions.editConnection(row.id) }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11)).frame(width: ProfileColumns.stateMark)
                        if showReason {
                            Text(reason).font(.lumenSecondary).lineLimit(2).multilineTextAlignment(.leading)
                        }
                    }
                    .foregroundStyle(row.needsAttention ? Theme.danger : Theme.warning)
                    .frame(minHeight: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(reason + "\n" + action)
                .accessibilityLabel(reason + ". " + action)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.issue(row.id)))
                #endif
                if !showReason { stateWords }
            }
        } else {
            HStack(spacing: 7) {
                stateMark.frame(width: ProfileColumns.stateMark)
                stateWords
            }
        }
    }

    @ViewBuilder
    private var stateMark: some View {
        if row.exportOnly, row.activity == .stopped {
            Image(systemName: "square.and.arrow.up").font(.system(size: 11)).foregroundStyle(Theme.warning)
                .accessibilityHidden(true)
        } else {
            switch row.activity {
            case .starting:
                ProgressView().controlSize(.mini)
            case .sealing:
                Image(systemName: "lock").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    .accessibilityHidden(true)
            case .running:
                if let warmUp = row.warmUp {
                    // A ring that fills as the warm-up goes.
                    ZStack {
                        Circle().stroke(Color.white.opacity(0.16), lineWidth: 1.8)
                        Circle().trim(from: 0, to: max(0.04, warmUp.fraction))
                            .stroke(Theme.textPrimary, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 10, height: 10)
                    .accessibilityHidden(true)
                } else if row.warmUpQueued {
                    Color.clear
                } else {
                    RunningDot()
                }
            case .stopped:
                if row.launchQueued {
                    Image(systemName: "clock").font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                        .accessibilityHidden(true)
                } else {
                    Color.clear
                }
            }
        }
    }

    @ViewBuilder
    private var stateWords: some View {
        if row.exportOnly, row.activity == .stopped {
            Text(L("contract.profile.export_only.badge"))
                .font(.lumenBody)
                .foregroundStyle(Theme.warning)
                .lineLimit(1)
                .help(L("license.refusal.exportOnly"))
        } else {
            switch row.activity {
            case .starting:
                busyLine(row.startingText)
            case .sealing:
                busyLine(L("profiles.row.encrypting"))
            case .running:
                if let warmUp = row.warmUp {
                    WarmUpLine(status: warmUp)
                } else if row.warmUpQueued {
                    secondaryLine(L("profiles.row.warmUpQueued"))
                } else {
                    HStack(spacing: 8) {
                        Text(L("profiles.row.running")).font(.lumenBody).foregroundStyle(Theme.textPrimary)
                        if let since = row.lastUsed {
                            Text(Self.runningFor(since))
                                .font(.lumenBody)
                                .foregroundStyle(Theme.textTertiary)
                                .monospacedDigit()
                        }
                    }
                    .lineLimit(1)
                }
            case .stopped:
                if row.launchQueued {
                    secondaryLine(L("profiles.row.launchQueued"))
                } else if row.warmUpQueued {
                    secondaryLine(L("profiles.row.warmUpQueued"))
                } else {
                    Text(lastUsed)
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textTertiary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
    }

    /// "1 h 12 min": how long the profile has run, in the interface's language.
    static func runningFor(_ since: Date) -> String {
        var calendar = Calendar.current
        let formatter = DateComponentsFormatter(); calendar.locale = Localization.locale
        formatter.calendar = calendar
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = since.timeIntervalSinceNow < -3600 ? [.hour, .minute] : [.minute]
        formatter.zeroFormattingBehavior = .dropLeading
        return formatter.string(from: max(60, -since.timeIntervalSinceNow)) ?? ""
    }

    private func secondaryLine(_ text: String) -> some View {
        Text(text).font(.lumenBody).foregroundStyle(Theme.textSecondary).lineLimit(1)
    }

    private func busyLine(_ text: String) -> some View {
        secondaryLine(text)
    }

    private var lastUsed: String {
        guard let date = row.lastUsed else { return L("profiles.lastUsed.never") }
        return date.shownRelative
    }

    private var actionsCell: some View {
        HStack(spacing: 4) {
            switch row.activity {
            case .running:
                Button { actions.stop(row.id) } label: {
                    Image(systemName: "stop.fill").font(.system(size: 9))
                }
                .buttonStyle(LumenRingButtonStyle())
                .help(L("profiles.row.stop"))
                .accessibilityLabel(String(format: L("profiles.row.stopFor"), row.name))
            case .stopped:
                Button { actions.launch(row.id) } label: {
                    Image(systemName: "play.fill").font(.system(size: 9))
                }
                .buttonStyle(LumenRingButtonStyle())
                #if DEBUG
                .background(SettingsFlowCheck.mark(.launch(row.id)))
                #endif
                .help(L("profiles.row.launch"))
                .accessibilityLabel(String(format: L("profiles.row.launchFor"), row.name))
                .disabled(row.exit == .unreadable)
            case .starting, .sealing:
                EmptyView()
            }
            MoreMenu(side: 28) {
                ProfileMenuItems(row: row, actions: actions)
            }
            .disabled(row.isBusy)
            .accessibilityLabel(String(format: L("profiles.row.moreFor"), row.name))
        }
        .opacity(hovered || isSelected ? 1 : 0)
    }
}

/// The round icon button of a row (the design's `ib.ring`): 28 pt, a 16 % ring, brighter under the pointer.
struct LumenRingButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RingButton(configuration: configuration)
    }

    private struct RingButton: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            configuration.label
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(hovered ? Theme.raisedInset : Color.clear))
                .overlay(Circle().strokeBorder(hovered ? Theme.edgeStrong : Theme.strongBorder, lineWidth: 1))
                .contentShape(Circle())
                .scaleEffect(configuration.isPressed && !Motion.isReduced(reduceMotion) ? 0.94 : 1)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovered = isEnabled && $0 }
                .animation(Motion.hover(hovered), value: hovered)
        }
    }
}

/// The ⋯ menu, the row's context menu and the inspector's ⋯.
struct ProfileMenuItems: View {
    let row: ProfileRowItem
    let actions: ProfileActions

    var body: some View {
        // What a right click on a row is most often for comes first, as in the Finder: the row's
        // own Launch and Stop were under the pointer only, and absent from its menu.
        switch row.activity {
        case .stopped:
            Button(L("profiles.row.launch")) { actions.launch(row.id) }
                .disabled(row.exit == .unreadable)
        case .running:
            Button(L("profiles.row.showWindow")) { actions.showWindow(row.id) }
            Button(L("profiles.row.newWindow")) { actions.newWindow(row.id) }
            Button(L("profiles.row.stop")) { actions.stop(row.id) }
        case .starting, .sealing:
            EmptyView()
        }
        Divider()
        if row.isRunning {
            Button(L("profiles.row.library")) { actions.library(row.id) }
        }
        Button(L(row.pinRank == nil ? "profiles.row.pin" : "profiles.row.unpin")) {
            actions.setPinned([row.id], row.pinRank == nil)
        }
        if row.issueTitle != nil && row.exit != .unreadable {
            Button(L("profiles.issue.connection")) { actions.editConnection(row.id) }
        }
        Button(L("profiles.row.edit")) { actions.edit(row.id) }
        Button(L("profiles.row.duplicate")) { actions.duplicate(row.id) }
            .disabled(row.exit == .unreadable)
        Button(L("profiles.row.check")) { actions.whatSitesSee(row.id) }
        Button(L("profiles.row.passwords")) { actions.passwords(row.id) }
        Button(L("profiles.row.importCookies")) { actions.importCookies(row.id) }
        Button(L("profiles.row.exportCookies")) { actions.exportCookies(row.id) }
        // A temporary profile keeps no copy of its cookies.
        if !row.ephemeral {
            Button(L("profiles.row.cookieSnapshots")) { actions.cookieSnapshots(row.id) }
        }
        Button(L("profiles.row.warmUp")) { actions.warmUp(row.id) }
        Button(L("profiles.row.restorePoints")) { actions.restorePoints(row.id) }
        // Absent while there is no address (the API is off, or not in the plan): the inspector's
        // Selenium row says why.
        if let copyAddress = actions.copyWebDriverAddress, row.exit != .unreadable {
            Button(L("profiles.row.copyWebDriver")) { copyAddress(row.id) }
        }
        Divider()
        Button(L("profiles.row.export")) { actions.exportProfile(row.id) }
        Divider()
        Button(L("profiles.row.delete"), role: .destructive) { actions.delete(row.id) }
    }
}

/// The context menu of a row that is one of several selected: what the selection's bar does, for
/// all of them — launch the stopped ones, stop the running ones, warm them up, give them proxies,
/// change their tags, delete them (asked once, naming how many).
private struct SelectionMenuItems: View {
    let rows: [ProfileRowItem]
    let actions: ProfileActions

    var body: some View {
        let ids = rows.map(\.id)
        // Settings that cannot be read do not start (R1): not counted among those to launch.
        let stopped = rows.filter { $0.activity == .stopped && $0.exit != .unreadable }.map(\.id)
        let running = rows.filter(\.isRunning).map(\.id)
        Button(stopped.isEmpty ? L("profiles.bulk.launch") : String(format: L("inspector.launchSome"), stopped.count)) {
            actions.launchSeveral(stopped)
        }
        .disabled(stopped.isEmpty)
        Button(running.isEmpty ? L("profiles.bulk.stop") : String(format: L("inspector.stopSome"), running.count)) {
            actions.stopSeveral(running)
        }
        .disabled(running.isEmpty)
        Divider()
        if rows.contains(where: { $0.pinRank == nil }) {
            Button(L("profiles.row.pin")) { actions.setPinned(ids, true) }
        }
        if rows.contains(where: { $0.pinRank != nil }) {
            Button(L("profiles.row.unpin")) { actions.setPinned(ids, false) }
        }
        Divider()
        Button(L("profiles.bulk.warmUp")) { actions.warmUpSeveral(ids) }
        // As the selection's bar has it.
        Button(L("profiles.bulk.scenario")) { actions.scenarioSeveral(ids) }
        Button(L("profiles.bulk.assignProxy")) { actions.assignProxies(ids) }
        Button(L("profiles.bulk.tags")) { actions.tagSeveral(ids) }
        Divider()
        Button(String(format: L("profiles.selection.delete"), rows.count), role: .destructive) { actions.deleteSeveral(ids) }
    }
}

/// A column's title that sorts the list by that column: a click sorts, another click goes back to
/// the list's own order. Sorted, it is a tone brighter with an arrow beside it — up for A to Z,
/// down for the latest first.
struct SortableColumnTitle: View {
    let title: String
    let sorted: Bool
    var ascending = true
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title).lumenCaps(sorted ? Theme.textSecondary : Theme.textTertiary)
                if sorted {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityHint(help)
        .accessibilityAddTraits(sorted ? .isSelected : [])
    }
}

/// Where a profile exits: the proxy's country with its flag, the proxy's address while its
/// country is unknown, or "Direct".
struct ExitLabel: View {
    let exit: ProfileExit
    var flagSize: CGFloat = 14
    /// The country's flag beside its name.
    var showsFlag = true
    /// Why the country is not known, when it is not (`ProfileRowItem.unknownCountryNote`).
    var note: String?
    /// With no proxy: the country the profile's own connection exits in, when a launch found it.
    var directCountry: String?
    /// The list beside the inspector: where there is no country to say in two letters — no proxy,
    /// a proxy whose country is unknown, settings that cannot be read — the sign alone, with its
    /// words on hover and for VoiceOver.
    var signOnly = false

    var body: some View {
        HStack(spacing: 8) {
            switch exit {
            case .privateRelay:
                Image(systemName: "icloud")
                    .frame(width: flagSize)
                    .accessibilityLabel(L("profiles.exit.relayCheck"))
                    .help(L("editor.privateRelay.scope"))
                if !signOnly {
                    Text(L("profiles.exit.relayCheck")).font(.lumenBody)
                        .help(L("editor.privateRelay.scope"))
                }
            case .direct where directCountry != nil:
                let code = directCountry ?? ""
                if showsFlag {
                    CountryFlag(code: code, size: flagSize)
                        .accessibilityHidden(true)
                }
                ViewThatFits(in: .horizontal) {
                    Text(CountryNames.name(for: code))
                    Text(verbatim: code.uppercased())
                }
                .font(.lumenBody)
                .foregroundStyle(Theme.textPrimary)
                .help(L("profiles.exit.directIn"))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(CountryNames.name(for: code) + ", " + L("profiles.exit.directIn"))
            case .direct:
                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: flagSize)
                    .help(signOnly ? L("profiles.exit.direct") : "")
                    .accessibilityLabel(L("profiles.exit.direct"))
                // No country yet: "Direct" and why on hover — never an empty cell, never a guess.
                if !signOnly {
                    Text(L("profiles.exit.direct"))
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                        .help(note ?? L("inspector.exit.directNotYet"))
                }
            case let .proxy(endpoint, code?):
                // The flag to find it by eye, the words to say what it is — a flag alone tells the
                // Netherlands from France poorly, and nothing to VoiceOver (the owner, 1 November).
                // Short of room, the code ("NL"), never the flag alone.
                if showsFlag {
                    CountryFlag(code: code, size: flagSize)
                        .accessibilityHidden(true)
                }
                ViewThatFits(in: .horizontal) {
                    Text(CountryNames.name(for: code))
                    Text(verbatim: code.uppercased())
                }
                .font(.lumenBody)
                .foregroundStyle(Theme.textPrimary)
                .help(String(format: L("profiles.exit.viaProxy"), endpoint))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(CountryNames.name(for: code))
            case let .proxy(endpoint, nil):
                Image(systemName: "network")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: flagSize)
                    .help(signOnly ? endpoint : "")
                    .accessibilityLabel(endpoint)
                if !signOnly {
                    Text(endpoint)
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textPrimary)
                        .truncationMode(.middle)
                        .help(note ?? L("profiles.exit.unknownCountry"))
                }
            case .unreadable:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warning)
                    .frame(width: flagSize)
                    .help(signOnly ? L("profiles.exit.unreadable") : "")
                    .accessibilityLabel(L("profiles.exit.unreadable"))
                if !signOnly {
                    Text(L("profiles.exit.unreadable"))
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                        .help(String(format: L("profiles.exit.unreadable.help"), L("profiles.menu.syncNow"), L("profiles.menu.more")))
                }
            }
        }
        .lineLimit(1)
    }
}

/// A warm-up's progress in the profile's row: which page of how many, a bar, and how many cookies
/// the run has collected so far — the number the whole thing is for.
private struct WarmUpLine: View {
    let status: WarmUpStatus

    var body: some View {
        // As much as the name column has room for, never more: a line wider than the column
        // pushed the row's other columns out of line and its buttons past the window's edge. The
        // bar goes first, then the cookie count.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { pages; bar; cookies }
            HStack(spacing: 8) { pages; cookies }
            HStack(spacing: 8) { pages; bar }
            pages
        }
        .help(String(format: L("profiles.row.warmingUp"), status.currentPage, status.total))
    }

    private var pages: some View {
        Text(String(format: L("profiles.row.warmUpShort"), status.currentPage, status.total))
            .font(.lumenSecondary)
            .foregroundStyle(Theme.accent)
            .lineLimit(1)
            .monospacedDigit()
            .fixedSize()
    }

    private var bar: some View {
        LumenProgressBar(fraction: status.fraction, width: 48)
    }

    @ViewBuilder
    private var cookies: some View {
        if status.cookies > 0 {
            Text(String(format: L("profiles.row.warmUpCookies"), status.cookies))
                .font(.lumenSecondary)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .monospacedDigit()
                .fixedSize()
        }
    }
}

// MARK: - Empty states

/// The vault's profile index not read as it should be: what happened, that nothing was deleted,
/// and how to get the profiles back — above the list, in the warning box the app uses elsewhere.
struct IndexNoticeBox: View {
    let notice: AppModel.IndexNotice
    let reveal: () -> Void

    var body: some View {
        LumenBanner(tone: .warning) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.warning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.title(notice))
                        .font(.lumenLabel)
                        .foregroundStyle(Theme.textPrimary)
                    Text(Self.text(notice))
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(String(format: L("index.path"), notice.vaultPath))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textTertiary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(L("index.reveal"), action: reveal)
                    .buttonStyle(.lumenSecondary)
            }
        }
    }

    static func title(_ notice: AppModel.IndexNotice) -> String {
        switch notice.kind {
        case .missing: return L("index.missing.title")
        case .unreadable: return L("index.unreadable.title")
        case .unlisted: return L("index.unlisted.title")
        case .takenIn: return L("index.takenIn.title")
        }
    }

    static func text(_ notice: AppModel.IndexNotice) -> String {
        switch notice.kind {
        case .missing: return String(format: L("index.missing.text"), notice.folders)
        case .unreadable: return String(format: L("index.unreadable.text"), notice.folders)
        case .unlisted: return String(format: L("index.unlisted.text"), notice.folders)
        case .takenIn: return String(format: L("index.takenIn.text"), notice.folders)
        }
    }
}

/// Deleted profiles whose folders are kept (R3, docs/DESTRUCTIVE_PATHS.md): deleted on another
/// device, or their folder put back from a backup. Not removed by anything but the person: each can
/// be brought back (as a new profile; its old folder stays until removed) or removed for good. One
/// whose folder cannot be read is never removed by the app: it can be shown in the Finder.
struct KeptDeletedBox: View {
    let profiles: [ProfileRepository.KeptDeletedProfile]
    var isWorking = false
    let bringBack: (UUID) -> Void
    let removeForGood: (ProfileRepository.KeptDeletedProfile) -> Void
    let reveal: (UUID) -> Void

    static func name(_ profile: ProfileRepository.KeptDeletedProfile) -> String {
        profile.name ?? L("profiles.kept.unnamed")
    }

    static func removeTitle(_ profile: ProfileRepository.KeptDeletedProfile) -> String {
        String(format: profile.broughtBack ? L("profiles.kept.removeTitle.broughtBack") : L("profiles.kept.removeTitle"), name(profile))
    }

    /// What is said under its name: that it cannot be read, that it was brought back, or when it was made.
    static func state(_ profile: ProfileRepository.KeptDeletedProfile) -> String? {
        if !profile.isReadable { return L("profiles.kept.unreadable") }
        if profile.broughtBack { return L("profiles.kept.broughtBack") }
        return profile.createdAt.map { String(format: L("profiles.kept.made"), $0.shown(date: .abbreviated, time: .omitted)) }
    }

    var body: some View {
        LumenBanner(tone: .warning) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.warning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("profiles.kept.title"))
                        .font(.lumenLabel)
                        .foregroundStyle(Theme.textPrimary)
                    Text(L("profiles.kept.text"))
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(profiles, id: \.id) { profile in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.name(profile))
                                    .font(.lumenLabel)
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                                if let state = Self.state(profile) {
                                    Text(state)
                                        .font(.lumenSecondary)
                                        .foregroundStyle(Theme.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 12)
                            if profile.isReadable {
                                if !profile.broughtBack {
                                    Button(L("profiles.kept.bringBack")) { bringBack(profile.id) }
                                        .buttonStyle(.lumenSecondary)
                                }
                                Button(profile.broughtBack ? L("profiles.kept.removeOld") : L("profiles.kept.remove")) { removeForGood(profile) }
                                    .buttonStyle(.lumenSecondary)
                            } else {
                                Button(L("profiles.kept.reveal")) { reveal(profile.id) }
                                    .buttonStyle(.lumenSecondary)
                            }
                        }
                        .disabled(isWorking)
                    }
                }
            }
        }
    }
}

/// A box above the list that asks for the person (the design's banner): a tint of its colour and
/// its line, radius 12, its edges in line with the header's.
struct LumenBanner<Content: View>: View {
    /// `info`: news, nothing wrong (an update that installed) — the neutral tint.
    enum Tone { case danger, warning, info }

    let tone: Tone
    @ViewBuilder let content: () -> Content

    private var tint: Color {
        switch tone {
        case .danger: return Theme.dangerTint
        case .warning: return Theme.warningTint
        case .info: return Theme.accentTint
        }
    }

    private var line: Color {
        switch tone {
        case .danger: return Theme.dangerLine
        case .warning: return Theme.warningLine
        case .info: return Theme.accentTintStrong
        }
    }
    /// The first of several banners: "N more" (or "collapse") at its end.
    @Environment(\.bannerMore) private var more

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
            if let more {
                Button(action: more.toggle) {
                    HStack(spacing: 6) {
                        Text(more.expanded ? L("banners.collapse") : String(format: L("banners.more"), more.count))
                            .monospacedDigit()
                        Image(systemName: more.expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .buttonStyle(BannerMoreButtonStyle())
                .fixedSize()
                .help(more.expanded ? L("banners.collapse.help") : L("banners.more.help"))
                .accessibilityLabel(more.expanded ? L("banners.collapse") : String(format: L("banners.more.a11y"), more.count))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(line, lineWidth: 1))
        .padding(.horizontal, ProfilesScreen.headerTrailing)
        .padding(.bottom, 10)
        .accessibilityElement(children: .contain)
    }
}

/// The design's "N more" (`.morex`): a capsule 26 pt high with a fine line and a breath of white,
/// the words in full white and the chevron in grey; the line a shade stronger under the pointer,
/// a press sinking to 98 % (not under Reduce Motion), as the other buttons do.
private struct BannerMoreButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Pill(configuration: configuration)
    }

    private struct Pill: View {
        let configuration: Configuration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(Capsule().fill(Color.white.opacity(hovered ? 0.07 : 0.04)))
                .overlay(Capsule().strokeBorder(hovered ? Theme.edge : Theme.strongBorder, lineWidth: 1))
                .contentShape(Capsule())
                .scaleEffect(configuration.isPressed && !Motion.isReduced(reduceMotion) ? 0.98 : 1)
                .onHover { hovered = $0 }
                .animation(Motion.hover(hovered), value: hovered)
                .animation(Motion.press, value: configuration.isPressed)
        }
    }
}

/// "N more" on the first of several banners: how many, whether they are open, and what opens them.
struct BannerMore {
    let count: Int
    let expanded: Bool
    let toggle: () -> Void
}

private struct BannerMoreKey: EnvironmentKey {
    static let defaultValue: BannerMore? = nil
}

extension EnvironmentValues {
    var bannerMore: BannerMore? {
        get { self[BannerMoreKey.self] }
        set { self[BannerMoreKey.self] = newValue }
    }
}

/// A profile that did not start — or runs and loads nothing — because its proxy does not work
/// (`AppModel.proxyProblems`), said above the list (the design's banner): which profile, which
/// proxy, and what can be done: open the check (step by step, `ProxyProblemPanel`), launch it
/// again, or put the banner away. Several: the first, and how many more.
struct ProxyProblemBanner: View {
    struct Item: Equatable {
        var title: String
        var text: String
        /// Not started (Settings → Proxies): it can be launched again from here.
        var notStarted: Bool
        var more: Int
    }

    let item: Item
    let open: () -> Void
    let retry: () -> Void
    let dismiss: () -> Void

    var body: some View {
        LumenBanner(tone: .danger) {
            HStack(alignment: .center, spacing: 12) {
                Circle().fill(Theme.danger).frame(width: 6, height: 6).accessibilityHidden(true)
                (Text(item.title + ".").font(.lumenLabel).foregroundStyle(Theme.textPrimary)
                    + Text(verbatim: " ")
                    + Text(item.text).font(.lumenBody).foregroundStyle(Theme.textSecondary))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if item.more > 0 {
                    Text(String(format: L("proxyProblem.more.short"), item.more))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textTertiary)
                        .monospacedDigit()
                        .fixedSize()
                }
                Button(L("inspector.failed.open"), action: open)
                    .buttonStyle(.lumenGhost)
                    .fixedSize()
                if item.notStarted {
                    Button(L("inspector.failed.retry"), action: retry)
                        .buttonStyle(.lumenGhost)
                        .fixedSize()
                }
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(LumenIconButtonStyle(size: 26))
                    .help(L("common.close"))
                    .accessibilityLabel(L("common.close"))
            }
        }
    }
}

/// Safari on this Mac is newer than the profiles' engine (`EngineWarning`): what it is, that sites
/// see the older Safari, and that only the next macOS fixes it.
struct EngineWarningBanner: View {
    let facts: EngineWarning.Facts
    let details: () -> Void
    let done: () -> Void

    var body: some View {
        LumenBanner(tone: .warning) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.warning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("engines.banner.title"))
                        .font(.lumenLabel)
                        .foregroundStyle(Theme.textPrimary)
                    Text(EngineWarning.bannerText(facts))
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(L("engines.banner.details"), action: details)
                            .buttonStyle(.lumenGhost)
                        Button(L("engines.banner.ok"), action: done)
                            .buttonStyle(.lumenGhost)
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityIdentifier("engine-warning")
    }
}

/// After an update: the launch it made says once which version now runs (the lead, 7 November: the
/// person was never told an update had been installed). "Details" opens Settings › Updates.
struct UpdatedBanner: View {
    let version: String
    let details: () -> Void
    let done: () -> Void

    var body: some View {
        LumenBanner(tone: .info) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.running)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(format: L("updates.banner.title"), version))
                        .font(.lumenLabel)
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(L("updates.banner.details"), action: details)
                            .buttonStyle(.lumenGhost)
                        Button(L("updates.banner.ok"), action: done)
                            .buttonStyle(.lumenGhost)
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityIdentifier("updated-banner")
    }
}

/// A newer version of the app, as the updater has it (`AppModel.updateOffer`).
struct UpdateOffer: Equatable {
    enum Stage: Equatable {
        /// Found, not downloaded (the "only tell me" policy).
        case available
        case downloading
        /// Downloaded and checked: installed at the next quit, or now from Settings › Updates.
        case ready
        /// Found, but the app cannot be replaced where it is (Settings › Updates says why).
        case blocked
    }

    var version: String
    var stage: Stage
}

/// Above the profiles: a newer version is out. Before, only Settings › Updates said so — and only
/// to someone who went there (the owner, 11 November). What it says follows the updater: found,
/// downloading, ready to install, or not installable here; the button goes to Settings › Updates,
/// where it is installed; Later puts it away until the app starts again.
struct UpdateOfferBanner: View {
    let offer: UpdateOffer
    let open: () -> Void
    let later: () -> Void

    private var detail: String {
        switch offer.stage {
        case .available: return L("updates.offer.available")
        case .downloading: return L("updates.offer.downloading")
        case .ready: return L("updates.offer.ready")
        case .blocked: return L("updates.offer.blocked")
        }
    }

    var body: some View {
        LumenBanner(tone: .info) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(format: L("updates.offer.title"), offer.version))
                        .font(.lumenLabel)
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(detail)
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(offer.stage == .ready ? L("updates.offer.install") : L("updates.banner.details"), action: open)
                            .buttonStyle(.lumenSecondary)
                        Button(L("updates.offer.later"), action: later)
                            .buttonStyle(.lumenGhost)
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityIdentifier("update-offer-banner")
    }
}

/// At the foot of the profiles (the lead, 7 November): the network guard does not work, so WebRTC
/// is off in the profiles that want it through their proxy. Not a sheet, nothing to answer: one
/// line, a button to Settings' WebRTC section, and × until the app starts again.
struct GuardNoticeBar: View {
    let notice: WebRTCProtectionNotice
    let open: () -> Void
    let hide: () -> Void

    static func text(_ notice: WebRTCProtectionNotice) -> String {
        switch notice {
        case .restartNeeded: return L("guardNotice.restartNeeded")
        case .notInstalled: return L("guardNotice.notInstalled")
        case .awaitingApproval: return L("guardNotice.awaitingApproval")
        case .off: return L("guardNotice.off")
        case .notAnswering: return L("guardNotice.notAnswering")
        }
    }

    var body: some View {
        LumenBanner(tone: .warning) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: notice == .restartNeeded ? "arrow.clockwise" : "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.warning)
                    .accessibilityHidden(true)
                Text(Self.text(notice))
                    .font(.lumenBody)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(L("guardNotice.open"), action: open)
                    .buttonStyle(.lumenGhost)
                    .fixedSize()
                Button(action: hide) { Image(systemName: "xmark") }
                    .buttonStyle(LumenIconButtonStyle(size: 26))
                    .help(L("guardNotice.hide"))
                    .accessibilityLabel(L("guardNotice.hide"))
            }
        }
        .accessibilityIdentifier("guard-notice")
    }
}

/// No profile yet: what the window is for, and the three ways a first profile comes — made here,
/// brought from another Mac or a backup (Import), or made for the proxies of a list pasted into
/// Proxies first (docs/ROADMAP.md §1.7: a person who has not seen the app makes a profile with a
/// proxy without being told where).
private struct EmptyProfilesView: View {
    let onNew: () -> Void
    let onGuide: () -> Void
    var onImport: () -> Void = {}
    /// Nil: the window has no Proxies section.
    var onProxies: (() -> Void)?

    var body: some View {
        LumenEmptyState(title: L("profiles.empty.title"), text: L("profiles.empty.subtitle")) {
            VStack(spacing: 0) {
                Button(action: onNew) { Label(L("profiles.action.new"), systemImage: "plus") }
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.firstProfile))
                    #endif
                    .buttonStyle(.lumenPrimary)
                HStack(spacing: 4) {
                    Button(L("profiles.menu.import"), action: onImport)
                        .buttonStyle(.lumenGhost)
                    if let onProxies {
                        Button(L("profiles.empty.proxies"), action: onProxies)
                            .buttonStyle(.lumenGhost)
                    }
                }
                .padding(.top, 10)
                Button(L("guide.title"), action: onGuide)
                    .buttonStyle(.lumenGhost)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.guide))
                    #endif
            }
        }
    }
}

/// Nothing the search and the chosen collection let through (the design's "Nothing found"): what
/// was searched for, and one button that shows every profile again.
private struct NoMatchesView: View {
    let query: String
    let tag: String?
    let onShowAll: () -> Void

    var body: some View {
        let emptyTag = query.isEmpty && tag != nil
        LumenEmptyState(title: L(emptyTag ? "tags.empty" : "profiles.noMatches"),
                        text: query.isEmpty ? L(emptyTag ? "tags.empty.help" : "profiles.noMatches.filter") : String(format: L("profiles.noMatches.query"), query),
                        small: true) {
            Button(L("profiles.showAll"), action: onShowAll)
                .buttonStyle(.lumenSecondary)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.resetEmptyTag))
                #endif
        }
        .accessibilityElement(children: .contain)
    }
}

/// A search field (the design's `search`): 32 pt, radius 10, 3.5 % white with a 6 % edge; focused,
/// a little lighter with a 16 % edge. Its magnifier, a clear button, and the shortcut that opens
/// the command palette (`shortcut`), when given.
struct LumenSearchField: View {
    @Binding var text: String
    let prompt: String
    var shortcut: String?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textTertiary)
            TextField(text: $text, prompt: Text(verbatim: "")) {
                Text(prompt)
            }
            .textFieldStyle(.plain)
            .font(.lumenBody)
            .foregroundStyle(Theme.textPrimary)
            .focused($focused)
            .overlay(alignment: .leading) {
                if text.isEmpty {
                    // Lumen's placeholder: macOS draws an unfocused field's prompt almost as bright as text.
                    Text(prompt)
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textTertiary)
                .help(L("profiles.search.clear"))
                .accessibilityLabel(L("profiles.search.clear"))
            } else if let shortcut {
                KeyCap(keys: shortcut, small: true)
                    .accessibilityHidden(true)
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, 8)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
            .fill(Color.white.opacity(focused ? 0.05 : 0.035)))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
            .strokeBorder(focused ? Theme.strongBorder : Theme.divider, lineWidth: 1))
        .animation(Theme.hoverAnimation, value: focused)
    }
}
