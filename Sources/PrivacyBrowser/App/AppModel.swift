import AppKit
import BrowserCore
import Combine
import Foundation
import os
import UpdateProgress

/// App-level state: vault lock state, profile list, and the profile manager.
@MainActor
final class AppModel: ObservableObject {
    enum Phase { case recovering, setup, locked, unlocked }

    @Published private(set) var phase: Phase
    @Published private(set) var profiles: [ProfileSummary] = []
    /// What the Profiles list shows about each profile beyond its summary (see `ProfileDetails`).
    @Published private(set) var details: [UUID: ProfileDetails] = [:]
    /// Each profile's details, kept while its stored settings are the same file
    /// (`profileDetails(of:)`); emptied at Lock.
    private let profileDetailsCache = ProfileSettingsCache<ProfileDetails>()
    @Published private(set) var moveRecoveryError: String?
    @Published private(set) var isWorking = false
    // A → B → A starts a new visit to A. Neither the previous result nor its
    // alerts belong to this visit. Renewing a moved folder bookmark stays on A.
    private struct SyncSelection: Equatable {
        let visit: UUID
        let connection: UUID?
    }
    private var syncVisit = UUID()
    private var syncSelection: SyncSelection {
        SyncSelection(visit: syncVisit, connection: syncTarget == .account ? license.syncConnectionID : nil)
    }
    // Launches wait even for an old exchange while it finishes local writes.
    @Published private var runningSync: SyncSelection?
    private var isSyncing: Bool { runningSync != nil }
    var isFinishingPreviousSync: Bool { isSyncing && runningSync != syncSelection }
    @Published var errorMessage: String? {
        didSet {
            if errorMessage == nil {
                errorTitle = nil
                archiveRecoveryProfile = nil
            }
        }
    }
    @Published private(set) var archiveRecoveryProfile: UUID?
    /// What the alert of `errorMessage` is titled: what happened ("Update not installed"), when
    /// whoever raised it said so (`showError(_:title:)`); nil — and the generic «Error» — when it did
    /// not, or when messages of different titles are shown together.
    @Published private(set) var errorTitle: String?
    /// The error alert's title.
    var errorAlertTitle: String { errorTitle ?? L("common.error") }
    /// Why the master password just typed is not accepted (§10.1): it is the account's password or
    /// the license's key. Shown under its field, on the setup screen and in "Change master password";
    /// cleared as the password changes.
    @Published var masterPasswordRefusal: String?
    /// After an unlock (§10.1, later): the master password is the account's password or the license's
    /// key, typed in this session. Said, not refused — the data is already locked with it — with the
    /// action to change it beside the text.
    @Published var masterPasswordWarning: String?
    /// A profile whose password manager should open (from "Passwords…" in a browser window).
    @Published var passwordsRequest: ProfileSummary?
    /// Profiles that were started with a proxy that does not work, and what the probe found
    /// (`ProfileManager.onProxyProblem`): the Profiles window says it in words, with Check.
    @Published var proxyProblems: [ProxyProblem] = []
    @Published var tagBatch: ProfileTagBatch?
    struct RenamedTag: Equatable {
        let id: UUID
        let source: String
        let target: String
    }
    @Published private(set) var renamedTag: RenamedTag?
    @Published var tagProgress: TagProgress?
    var canChangeTags: Bool { phase == .unlocked && lockTask == nil && repository != nil }
    /// The vault's tag colours for every view.
    @Published private(set) var tagColors = TagColors()
    /// `labels.bin` is a newer version's: shown as none, and no choice is written over it.
    private var tagColorsRefused = false
    /// The scenarios of the automation editor (`scenarios.bin`): this Mac's.
    @Published private(set) var scenarios = ScenarioLibrary()
    /// `scenarios.bin` is a newer version's: shown as none, and nothing is written over it.
    private var scenariosRefused = false
    /// `scenarios.bin` did not open at this unlock (a newer version's, or unreadable): `scenarios`
    /// is empty, not the library — no schedule is dropped for a scenario that is not in it.
    private var scenariosUnread = false
    /// Each profile's own values for scenarios (`scenario-values.bin`): what `params` holds in a
    /// run on it that the editor or a schedule starts. This Mac's.
    @Published private(set) var scenarioValues = ScenarioValues()
    /// Runs of a scenario on many profiles, and the runs kept (`ScenarioBatchCoordinator`).
    private(set) lazy var scenarioBatches = ScenarioBatchCoordinator(model: self)
    /// Counted up to show the Scenarios section of the Profiles window (File › Scenarios).
    @Published var scenariosRequested = 0
    /// The profiles selected in the list for a scenario: chosen already in the next run's chooser.
    @Published var scenarioProfilesRequest: [UUID] = []
    /// `scenario-values.bin` is a newer version's, or does not open: shown as none, and nothing
    /// is written over it.
    @Published private(set) var scenarioValuesRefused = false
    /// The last unlock attempt failed with a wrong password (the unlock screen then shows which
    /// vault it tried).
    @Published private(set) var unlockFailed = false
    /// Unlocking with Touch ID, as the lock screen and Settings › Security show it (AppModel+TouchID).
    @Published var touchID = TouchIDStatus()
    /// What the lock screen says of Touch ID under the password's field: why it did not unlock, or
    /// why it was turned off.
    @Published var touchIDNote: String?
    /// Touch ID did not recognise the finger on this showing of the lock screen: the master
    /// password is typed, and Touch ID is offered again after it.
    @Published var touchIDSpent = false
    /// Touch ID was asked by itself once in this run of the app (at its start): after a Lock it is a
    /// button, not a question that follows the click.
    var touchIDAskedAtStart = false
    /// Where `startOver()` moved the previous vault (shown on the setup screen).
    @Published private(set) var movedAsideVault: URL?

    func returnInstructions(for backup: URL) -> String {
        String(format: L("setup.movedAside"), Self.displayPath(backup), root.standardizedFileURL.lastPathComponent)
    }
    /// The vault's profile index not read as it should be, or profile folders on disk that it does
    /// not list: said in the Profiles window with the vault's folder and what to do (nil: all is well).
    @Published private(set) var indexNotice: IndexNotice?
    /// Deleted profiles whose folders are kept (R3): deleted on another device, or their folder put
    /// back from a backup. The Profiles window asks what to do with each: bring it back, or remove it.
    @Published private(set) var keptDeletedProfiles: [ProfileRepository.KeptDeletedProfile] = []

    struct IndexNotice: Equatable {
        enum Kind: Equatable {
            /// No `index.bin`, and profile folders there.
            case missing
            /// An `index.bin` that could not be read: kept, never written over.
            case unreadable
            /// The index was read, and profile folders are there that it neither lists nor
            /// records as deleted (an older index put back, or one made anew while it was missing).
            case unlisted
            /// Profiles put back into the index from the key copies in their own folders, at this
            /// unlock: the index was missing, or an older one was put back (`folders`: how many).
            case takenIn
        }
        let kind: Kind
        /// The profile folders kept: all of them (missing, unreadable), or those not listed.
        let folders: Int
        let vaultPath: String
    }
    private(set) var projects: [WorkspaceProject] = []
    @Published private(set) var deviceSettings = DeviceSettings() {
        didSet {
            if !deviceSettings.sameProjectLibrary(as: oldValue) { projects = (try? deviceSettings.projects()) ?? [] }
        }
    }
    @Published private(set) var savedFilters: [SavedProfileFilter] = []
    /// `settings.bin` could not be read at unlock (and is not a newer version's): the defaults are
    /// shown, and at the first change the file is moved aside (`settings.bin.unreadable`), never
    /// written over — it holds the sync target, the server's token and the automation token.
    private var deviceSettingsUnreadable = false
    /// The app's own settings (Settings…, ⌘,).
    let settings = AppSettings()
    /// The Proxies section is asked for from outside the Profiles window (Settings → Proxies).
    @Published var proxiesRequest = false
    /// Add, asked for from outside the Proxies section (Settings › Proxies' Add…, a `.ovpn` opened
    /// with Lumen in the Finder): the section takes it as it shows, once the vault is open.
    @Published var proxyAddRequest: ProxyAddRequest?
    /// File › New Profile (⌘N): the Profiles window opens its editor for a new one.
    @Published var newProfileRequest = false
    /// The command palette (⌘K) is open in the Profiles window.
    @Published var showingPalette = false
    /// The Help window's topic (`HelpView`): what opens the window may choose it — the scenario
    /// editor's Commands, the automation settings.
    @Published var helpTopic: HelpTopic = .start
    /// A section of Settings to show when it next appears (the command palette).
    @Published var settingsSection: SettingsSection?
    /// With `settingsSection`, set before it: a setting on that page to mark, by its row's title
    /// (the palette's "Settings: Page zoom").
    var settingsReveal: String?
    /// The network guard's notice at the foot of the profiles was closed: not again until the app
    /// starts again (kept nowhere but here).
    @Published var guardNoticeHidden = false
    /// The first run's steps still to show after the vault was made, before the profiles: the
    /// Touch ID offer and the system extensions' setup (`FirstRun`, `planFirstRun`).
    @Published var firstRunSteps: [FirstRunStep] = []
    /// Safari on this Mac runs a newer engine than profiles, and OK was not yet pressed for this
    /// pair of versions (`EngineWarning`).
    @Published private(set) var engineWarning: EngineWarning.Facts?

    /// The version an update installed at the last quit: the profiles' window says it once.
    @Published private(set) var updatedTo: String?
    /// A newer version the updater found (`AppUpdater.state`), said in the Profiles window and not
    /// only in Settings › Updates (the owner, 11 November: a release was out and nothing said so).
    /// Nil when there is none, or once the person put it away for this version, until the app
    /// starts again.
    @Published private(set) var updateOffer: UpdateOffer?
    /// The release waiting — found, downloading or ready — whatever was said of it: the sidebar's
    /// row stays while there is one (`UpdateSidebarRow`).
    @Published private(set) var pendingUpdate: UpdateOffer?
    var updateOfferPutAway: String?
    private var updaterObservation: AnyCancellable?
    private var phaseObservation: AnyCancellable?
    /// The update's window (`UpdateWindowView`): what it shows; nil while it is closed.
    @Published var updateWindowMode: UpdateWindowMode?
    /// After "Update and Restart": the download's and the checks' progress the window shows.
    @Published var updateProgress: UpdateProgressModel?
    let updateWindow = UpdateWindowController()
    /// The release the window opened by itself for in this run: once each.
    var updateWindowOpenedFor: String?
    /// Found while the vault was locked: offered once it opens (a window over the password's field
    /// would take the keyboard from it).
    var updateToOffer: AppcastItem?

    /// "Later" on the offer: not said again for this version in this run.
    func updateOfferSeen() {
        updateOfferPutAway = updateOffer?.version
        updateOffer = nil
    }

    private func offer(for state: UpdateState) -> UpdateOffer? {
        offer(for: state, putAway: updateOfferPutAway)
    }

    private func offer(for state: UpdateState, putAway: String?) -> UpdateOffer? {
        let offer: UpdateOffer?
        switch state {
        case .available(let item): offer = UpdateOffer(version: item.version, stage: .available)
        case .downloading(let item): offer = UpdateOffer(version: item.version, stage: .downloading)
        case .ready(let item): offer = UpdateOffer(version: item.version, stage: .ready)
        case .blocked(let item, _): offer = UpdateOffer(version: item.version, stage: .blocked)
        case .idle, .upToDate, .checking, .failed: offer = nil
        }
        return offer?.version == putAway ? nil : offer
    }

    func updatedNoticeSeen() {
        updatedTo = nil
    }

    func engineWarningSeen() {
        if let engineWarning { EngineWarning.markSeen(engineWarning) }
        engineWarning = nil
    }
    /// This quit has recorded the profiles to reopen (a quit locks in more than one round).
    private var recordedProfilesToReopen = false
    private var accountListCache = HTTPSyncTransport.ListCache()

    private(set) var repository: ProfileRepository?
    /// The open vault's profiles, for `AccountSwitchScenario`'s measurements (a check only).
    var repositoryForChecks: ProfileRepository? { repository }
    private(set) var manager: ProfileManager?
    /// The warm-up queue and schedule of this unlock (`WarmUpCoordinator`).
    private(set) var warmUps: WarmUpCoordinator?
    /// The proxy list of the unlocked vault (`ProxyListModel`); nil while locked.
    private(set) var proxyList: ProxyListModel?
    /// The virtual machines of the unlocked vault (`VMCenter`, docs/VM.md); nil while locked, and
    /// in a build that carries none.
    private(set) var virtualMachines: VMCenter?
    private var managerObservation: AnyCancellable?
    private var launchWindowObservation: AnyCancellable?
    private var lockTask: Task<Void, Never>?
    private var explicitLockPending = false
    /// The app's updater; nil in a build without an update feed (`AppUpdater.Configuration.main`),
    /// and until the app's window first appears (`startUpdates`).
    @Published private(set) var updater: AppUpdater?
    private var updatesStarted = false
    /// "Install Now" is stopping the profiles and checking the quit (`installUpdateNow`).
    @Published private(set) var isInstallingUpdate = false
    /// Profile processes this app had killed before the quit under way began (`ProfileProcess.forcedExits`).
    private var forcedExitsBeforeQuit: Int?

    /// The main Profiles window (SwiftUI `Window` scene), captured via `WindowReader`. Brought
    /// back to the front when a profile's windows all close, and on dock reopen.
    weak var profilesWindow: NSWindow?

    /// See `AppEnvironment.vaultDirectory` (inside the container when sandboxed).
    let root: URL
    /// This Mac's license (`LicenseModel`, the server's docs/CONTRACT.md §8): read from
    /// `account.json` before the vault is unlocked, and decided here every minute.
    let license: LicenseModel
    /// The first launch's sign-in and this Mac's connection are done — or this build has no account
    /// server: the master password's screen comes next (§10.1, the owner's order).
    @Published var accountStepDone: Bool
    /// The master password's screen is the first this run shows (no sign-in before it): the
    /// interface's language is offered on it (`FirstLaunchLanguagePicker`).
    let setupIsFirstScreen: Bool
    /// The launch screen of this start of the app (WelcomeSplash), decided as the app starts
    /// (`WelcomeLaunch`); nil: none — not the app a person opened, the setting off, or the app's own
    /// restart.
    let welcome: WelcomeLaunch.Decision?
    /// The launch screen has opened into the window (or its window was closed): it is not shown
    /// again while this process runs, whatever window opens.
    @Published var welcomeFinished = false
    private var licenseObservation: AnyCancellable?

    init(accountModel: LicenseModel? = nil) {
        _engineWarning = Published(initialValue: EngineWarning.unseen(EngineWarning.current))
        // Before the vault is looked for: a vault a sandboxed build of this app left in its
        // container is this build's to use (an unsandboxed build hosts Safari's chrome).
        AppEnvironment.adoptSandboxedDataIfNeeded()
        root = AppEnvironment.vaultDirectory
        AppEnvironment.removeStandaloneSafariHome(in: root)
        // Partial plaintext an unseal that did not finish left (R8): no profile runs yet.
        AppEnvironment.removeUnsealLeftovers(vault: root)
        // A camera's video an earlier run left in plaintext for its preview (`CameraPreview`).
        CameraPreview.removeLeftovers()
        // Verify interrupted transfers before offering either setup or unlock.
        let firstPhase: Phase = VaultRestore.needsMoveRecovery(in: root)
            ? .recovering : (MasterVault.exists(in: root) ? .locked : .setup)
        phase = firstPhase
        welcome = WelcomeLaunch.decide(firstLaunch: firstPhase == .setup)
        license = accountModel ?? LicenseModel(root: root)
        let accountDone = !license.isConfigured || license.record.isSignedIn
        accountStepDone = accountDone
        // The master password's screen is this run's first: no sign-in comes before it.
        setupIsFirstScreen = firstPhase == .setup && accountDone
        // No profile's page is handed to Quick Look, Services or another app (`HandOffs`).
        HandOffs.closeForWebViews()
        // Profiles in processes of their own get changed browsing settings at once.
        settings.onBrowsingChange = { [weak self] preferences in self?.manager?.sendPreferences(preferences) }
        // The license counts this Mac's profiles (sent with each refresh, §6.2; the limit, §8.4) and
        // asks for an update when the server sent what this version cannot judge (§9.4).
        license.profilesHere = { [weak self] in self?.profiles ?? [] }
        // The windows that show the license redraw with it.
        licenseObservation = license.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        license.onAppOutdated = { [weak self] in Task { await self?.updater?.checkNow() } }
        // The subscription's reminders for an account with a key alone (ExpiryNotifications): offered
        // right after a key connected this Mac, or at the first warning — then, not over the lock.
        license.onActivatedWithKey = { [weak self] in
            guard let self else { return }
            ExpiryNotifications.update(at: .activatedWithKey, license: self.license)
        }
        license.onStateChanged = { [weak self] in
            guard let self, self.phase == .unlocked else { return }
            // A plan without automation any more: every run stops after its current step.
            if !self.license.allowsAutomation, let manager = self.manager {
                for (id, run) in manager.scenarioRuns where run.isRunning { manager.stopScenario(id, reason: .rightsEnded) }
            }
            ExpiryNotifications.update(at: .stateChanged, license: self.license)
        }
        license.start()
        refreshTouchID()
        if firstPhase == .recovering { resumeVaultMove() }
    }

    func resumeVaultMove() {
        guard phase != .unlocked, !isWorking else { return }
        phase = .recovering
        moveRecoveryError = nil
        isWorking = true
        let root = root
        Task { @MainActor in
            defer { isWorking = false }
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try VaultRestore.recoverInterruptedMove(in: root)
                }.value
                phase = MasterVault.exists(in: root) ? .locked : .setup
                refreshTouchID()
            } catch {
                moveRecoveryError = (error as? VaultRestore.Problem) == .damagedStaging
                    ? L("restore.recovery.changed") : L("restore.recovery.failed")
                Logger(subsystem: "PrivacyBrowser", category: "Vault").error("Could not finish vault transfer: \(error.logKind, privacy: .public)")
            }
        }
    }

    /// Settings → Proxies → the list: the Profiles window shows its Proxies section.
    func showProxyList() {
        guard proxyList != nil else { return }
        activateProfilesWindow()
        proxiesRequest = true
    }

    /// The Proxies section with Add's choices open (`request.choice` nil) or its sheet; a locked
    /// vault first asks for its password, and the section shows once it is open.
    func requestProxyAdd(_ request: ProxyAddRequest) {
        proxyAddRequest = request
        activateProfilesWindow()
    }

    var hasRunningProfiles: Bool { manager?.hasRunningProfiles ?? false }

    /// Brings the Profiles window to the front (e.g. after closing a profile, or on dock reopen).
    func activateProfilesWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = profilesWindow {
            window.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: Vault

    func createVault(password: String) async {
        guard phase != .recovering, !isWorking else { return }
        // §10.1, the owner's decision: the account's password, typed in this session, is not
        // accepted as the master password — compared directly, never used to open anything; nor is
        // the license's key, which goes to the server at every activation.
        if let refusal = refusalOfMasterPassword(password) {
            masterPasswordRefusal = refusal
            return
        }
        masterPasswordRefusal = nil
        let root = root
        await perform {
            // Argon2id (64 MiB, 3 passes) takes a fraction of a second; keep it off the main thread.
            let vault = try await Task.detached(priority: .userInitiated) {
                try MasterVault.create(in: root, password: password)
            }.value
            try self.didUnlock(vault)
            self.license.forgetComparisons()
            // The first run goes on: Touch ID and the system extensions, offered once (`FirstRun`).
            self.planFirstRun()
        }
    }

    /// A vault brought back from its sync location (`RestoreModel`, `VaultRestore`) and moved into
    /// place is this Mac's vault: it opens, as an unlock opens one — with the place it came from as
    /// this Mac's sync target, kept in its `settings.bin`. `warning`: its master password is the
    /// account's password or the license's key (§10.1, later) — said, as after an unlock.
    func adoptRestoredVault(_ vault: UnlockedVault, warning: String?) {
        guard phase == .setup, !isWorking else { return }
        do {
            try didUnlock(vault)
            masterPasswordWarning = warning
            masterPasswordRefusal = nil
            license.forgetComparisons()
            planFirstRun()
        } catch {
            showError(errorText(error))
        }
    }

    /// §10.1: a new master password that is the account's password (typed in this session) or the
    /// license's key (typed in this session, or kept in the vault) — the refusal's text; nil when it
    /// is neither. Compared in memory only; nothing is derived from either, nothing is tried with them.
    /// And one too short or too weak (`MasterPasswordStrength`, APP-06), which the screens already
    /// keep from being sent: held here too, for a new password only — unlocking takes any.
    func refusalOfMasterPassword(_ password: String) -> String? {
        if license.isAccountPassword(password) { return L("contract.master_password.same_as_account") }
        if license.isLicenseKey(password) { return L("contract.master_password.same_as_key") }
        if !MasterPasswordStrength.isAcceptable(password) { return L("setup.refusal.weak") }
        return nil
    }

    func unlock(password: String) async {
        // One Return press can arrive twice (field submit + default button): never try "" or a
        // second attempt while one is running — that attempt would report a wrong password.
        guard phase != .recovering, !password.isEmpty, !isWorking else { return }
        let root = root
        unlockFailed = false
        await perform {
            let vault: UnlockedVault
            do {
                vault = try await Task.detached(priority: .userInitiated) {
                    let vault = try MasterVault.unlock(in: root, password: password)
                    // A vault from before Argon2id gets it now, with the password that just opened
                    // it. A failure leaves the old header in place (the write is atomic).
                    let log = Logger(subsystem: "PrivacyBrowser", category: "Vault")
                    do {
                        if try vault.upgradeKDFIfNeeded(password: password) {
                            log.notice("Vault key derivation upgraded from PBKDF2 to Argon2id")
                        }
                    } catch {
                        log.error("Vault key derivation upgrade failed: \(error.logKind, privacy: .public) \(String(describing: error), privacy: .private)")
                    }
                    return vault
                }.value
            } catch CoreError.wrongPassword {
                // UnlockView already shows the retry hint and returns focus to the field.
                // A second, modal error interrupts typing and can outlive the failed attempt.
                self.unlockFailed = true
                return
            }
            try self.didUnlock(vault)
            // With Touch ID unlocking on: the days start anew from this typing of the password.
            self.touchIDAfterPasswordUnlock(vault)
            // §10.1 later: the account's password and the master password typed in one session are
            // the same — the data is already locked with it, so it is said, not refused; the same for
            // the license's key (typed in this session, or kept in the vault just opened).
            if self.license.isAccountPassword(password) {
                self.masterPasswordWarning = L("contract.master_password.same_as_account_existing")
            } else if self.license.isLicenseKey(password) {
                self.masterPasswordWarning = L("contract.master_password.same_as_key")
            }
            self.license.forgetComparisons()
        }
    }

    /// Unlock with Touch ID (`TouchIDUnlock`, `BiometricUnlock`): offered while the rule allows it —
    /// turned on, the master password typed since this Mac started and within the days, the same
    /// master password and fingerprints. Touch ID's own question is asked; the key it releases
    /// opens the vault exactly as the password does. Cancelled, it changes nothing: the password's
    /// field is right there. Not recognised, or the key gone: said under the field, and the
    /// password is typed.
    func unlockWithTouchID() async {
        guard phase == .locked, !isWorking else { return }
        refreshTouchID()
        guard touchID.unlocksNow, !touchIDSpent, let record = BiometricUnlock.load(in: root) else { return }
        touchIDNote = nil
        unlockFailed = false
        isWorking = true
        defer { isWorking = false }
        switch await TouchIDUnlock.open(root: root, record: record, reason: L("touchid.reason"), cancelTitle: L("touchid.prompt.cancel")) {
        case .vault(let vault):
            do {
                try didUnlock(vault)
                license.forgetComparisons()
            } catch {
                showError(errorText(error))
            }
        case .cancelled:
            break
        case .keyGone, .recordRefused:
            // What was kept no longer opens the vault: it goes, and is turned on again in Settings.
            forgetTouchID()
            touchIDNote = L("touchid.ended.fingerprintsChanged")
        case .failed:
            touchIDSpent = true
            touchIDNote = L("touchid.failed")
        }
        refreshTouchID()
    }

    /// For the unlock screen after a wrong password: when the vault this build opens was created
    /// (from its plaintext header). A sandboxed `.app`, an unsandboxed build (`swift run`,
    /// `SANDBOX=0`) and a build with another bundle id each open their own vault folder, so a
    /// password set in one of them is "wrong" in another.
    var vaultCreatedDescription: String {
        guard let header = try? MasterVault.readHeader(in: root) else { return "?" }
        return header.createdAt.shown(date: .abbreviated, time: .shortened)
    }

    /// The lock screen's footer: the day the vault was made ("12 March 2026"); nil when its
    /// header cannot be read.
    var vaultCreatedDay: String? {
        (try? MasterVault.readHeader(in: root)).map { $0.createdAt.shown(date: .long, time: .omitted) }
    }

    /// The vault folder, with the real home directory shown as `~` (inside the App Sandbox
    /// `homeDirectoryForCurrentUser` is the container, so the passwd entry is used instead).
    var vaultPathDescription: String {
        Self.displayPath(root)
    }

    /// True when the vault was not created in the app: the app uses Argon2id (or, before it,
    /// `KDFParameters.recommendedIterations` of PBKDF2); the self-test and the CI migration check use
    /// PBKDF2 with far fewer (`--selftest-write-vault` creates one with the password "migration-check").
    var vaultLooksLikeTestVault: Bool {
        guard let header = try? MasterVault.readHeader(in: root) else { return false }
        return !header.kdf.isMemoryHard && header.kdf.iterations < KDFParameters.recommendedIterations
    }

    /// The way out when the master password is unknown: the current vault folder is moved aside
    /// (not deleted — renaming it back restores it) and the setup screen creates a new vault.
    func startOver() {
        guard phase == .locked, !isWorking else { return }
        do {
            let backup = try MasterVault.moveAside(root)
            movedAsideVault = backup
            unlockFailed = false
            phase = .setup
            // The vault set aside is not opened with Touch ID if it is put back: its key goes.
            forgetTouchID()
        } catch {
            showError(errorText(error))
        }
    }

    /// `indexNotice` from the repository as it is now: a sync can have put a missing index back.
    private func updateIndexNotice() {
        guard let repository else {
            indexNotice = nil
            return
        }
        let unlisted = repository.unlistedProfileFolders().count
        let notice: IndexNotice?
        switch repository.indexState {
        case .unreadable(let folders):
            notice = IndexNotice(kind: .unreadable, folders: folders, vaultPath: vaultPathDescription)
        case .missing:
            notice = unlisted > 0 ? IndexNotice(kind: .missing, folders: unlisted, vaultPath: vaultPathDescription) : nil
        case .read:
            let takenIn = repository.takenInFromKeyCopies.count
            notice = unlisted > 0 ? IndexNotice(kind: .unlisted, folders: unlisted, vaultPath: vaultPathDescription)
                : takenIn > 0 ? IndexNotice(kind: .takenIn, folders: takenIn, vaultPath: vaultPathDescription) : nil
        }
        if notice != indexNotice { indexNotice = notice }
    }

    /// A new profile is refused while the index cannot be read (the repository refuses it as well):
    /// said in words, pointing at the notice that says how to restore it.
    private func refuseWhileTheIndexIsUnreadable(_ repository: ProfileRepository) throws {
        if case .unreadable = repository.indexState { throw DraftProblem(L("index.unreadable.cannotCreate")) }
    }

    /// The vault's folder in the Finder (the Profiles window's notice about the index).
    func revealVaultFolder() {
        SystemOpen.revealInFinder([root])
    }

    /// A kept deleted profile's folder (R3), in the Finder: the one that cannot be read is not
    /// removed by the app, so this is where the person sees it.
    func revealProfileFolder(_ id: UUID) {
        guard let repository else { return }
        SystemOpen.revealInFinder([repository.directory(for: id)])
    }

    private static func displayPath(_ url: URL) -> String {
        let path = url.path
        if let home = getpwuid(getuid())?.pointee.pw_dir.map({ String(cString: $0) }), path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    /// This app's Settings window, from outside SwiftUI's views (a profile's ⌘, arrives over its
    /// channel): the app menu's Settings… item — SwiftUI's own, ⌘, — is chosen as a click would.
    /// The private `showSettingsWindow:` action this used did nothing on macOS 26 (the owner's Mac,
    /// 31 October: the Profiles window came forward, Settings did not open).
    static func openSettingsWindow() {
        NSApp.activate(ignoringOtherApps: true)
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu,
              let index = appMenu.items.firstIndex(where: { $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command })
        else { return }
        appMenu.performActionForItem(at: index)
    }

    private func didUnlock(_ vault: UnlockedVault) throws {
        // The index read, or found missing or unreadable — then nothing is swept, and the Profiles
        // window says so (`indexNotice`); with it read, only the folders of profiles it records as
        // deleted go (ProfileRepository.openedAtUnlock, which the tests run as well).
        let repository = try ProfileRepository.openedAtUnlock(vault: vault)
        // Partial plaintext an unseal that did not finish left (R8) — while the vault was locked,
        // no profile ran; none is started again before this.
        AppEnvironment.removeUnsealLeftovers(vault: vault.root)
        switch repository.indexState {
        case .read:
            break
        case .missing(let folders):
            Logger(subsystem: "PrivacyBrowser", category: "Vault")
                .error("The profile index is missing: \(Int(folders), privacy: .public) profile folders kept, none deleted")
        case .unreadable(let folders):
            Logger(subsystem: "PrivacyBrowser", category: "Vault")
                .error("The profile index could not be read: \(Int(folders), privacy: .public) profile folders kept, none deleted, the index not written over")
        }
        let manager = ProfileManager(repository: repository)
        // The license decides whether a profile opens (§8): here, before its process starts.
        manager.launchGate = { [weak self] id in self?.license.refusalToOpen(id) }
        // Scenario automation is the plan's (docs/AUTOMATION.md): asked before each command.
        manager.scenariosAllowed = { [weak self] in self?.license.allowsAutomation ?? false }
        // Camera substitution is the plan's (docs/CAMERA.md): a profile's camera is neutralised at
        // launch when the plan does not open it (pro and team), in this process and in the child.
        manager.cameraAllowed = { [weak self] in self?.license.allowsCamera ?? false }
        // The system camera asks macOS where it stands — and replaces the copy an earlier version of
        // the app installed — now, before a profile starts, not at the first one's launch.
        _ = SystemCamera.shared
        license.vaultOpened(vault)
        ExpiryNotifications.update(at: .stateChanged, license: license)
        manager.onError = { [weak self] message in self?.showError(message) }
        manager.onReturnToProfiles = { [weak self] in
            self?.activateProfilesWindow()
            self?.refresh()
        }
        manager.onPlacement = { [weak self] id, request, placement in
            self?.receiveProjectWindow(.profile(id), request: request, placement: placement)
        }
        manager.onWindowResult = { [weak self, weak manager] id, up in
            guard let manager, self?.manager === manager else { return }
            self?.projectRuns.windowResult(id, up: up)
            guard self?.launchSelection?.states[id] == .unconfirmed else { return }
            self?.launchSelection?.finish(id, window: up, running: false)
            self?.updateLaunchWindows(manager.runningProfileIDs)
        }
        manager.onConfigurationChanged = { [weak self] _ in self?.refresh() }
        // Cookies a launch put back from their snapshot (docs/COOKIE_RECOVERY.md): in the profile's
        // journal, with the time of the snapshot they came from.
        manager.onCookiesRecovered = { [weak self] id, report in
            self?.recordInJournal(.cookiesRecovered, detail: report.snapshotTakenAt.shown(date: .abbreviated, time: .shortened), for: id)
        }
        // ⌘, in a profile's window: this app's Settings, in front.
        manager.onShowSettings = { Self.openSettingsWindow() }
        manager.onShowPasswords = { [weak self] id in
            guard let self, let summary = self.profiles.first(where: { $0.id == id }) else { return }
            self.activateProfilesWindow()
            self.passwordsRequest = summary
        }
        launchWindowObservation = manager.$runningProfileIDs.sink { [weak self] running in
            self?.updateLaunchWindows(running)
        }
        managerObservation = manager.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        self.repository = repository
        self.manager = manager
        // Queued and scheduled warm-ups start the way the warm-up screen does (startWarmUp).
        let warmUps = WarmUpCoordinator(manager: manager, repository: repository) { [weak self] plan, id in
            await self?.startWarmUp(plan, for: id, quiet: true) ?? false
        }
        warmUps.userTemplates = { [weak self] in self?.warmUpTemplates() ?? [] }
        warmUps.forwardChanges(to: self)
        // The profile's journal says it was warmed, and the inspector of a profile it has shown
        // reads its last warm-up again.
        warmUps.onRecorded = { [weak self] id in
            guard let self else { return }
            let pages = (try? repository.warmUpRecord(for: id))?.pages
            self.recordInJournal(.warmedUp, detail: pages.map(String.init) ?? "", for: id)
        }
        self.warmUps = warmUps
        warmUps.begin()
        // Scenarios and warm-ups by the clock, while the vault is open.
        let schedules = ScenarioScheduleCoordinator(vault: vault, actions: .init(
            allowsAutomation: { [weak self] in self?.allowsAutomation ?? false },
            profiles: { [weak self] in
                // Only an index that was read says a profile is gone (`ProfileRepository.IndexState`):
                // with it missing or unreadable the list is empty, and every schedule keeps its profile.
                guard let self, let repository = self.repository, repository.indexState == .read else {
                    return Set(self?.scenarioSchedules.schedules.map(\.profileID) ?? [])
                }
                return Set(self.profiles.map(\.id))
            },
            scenario: { [weak self] in self?.scenarios.scenario($0) },
            scenarios: { [weak self] in
                // Nor does a library that did not open say a scenario is gone (`scenariosUnread`).
                guard let self, !self.scenariosUnread else {
                    return Set((self?.scenarioSchedules.schedules ?? []).compactMap { schedule -> UUID? in
                        if case let .scenario(id) = schedule.action { return id }
                        return nil
                    })
                }
                return Set(self.scenarios.scenarios.map(\.id))
            },
            isBusy: { [weak self] id in
                guard let self else { return true }
                return self.isBusy(id) || self.scenarioRun(of: id)?.isRunning == true || self.recordingProfile == id
                    || self.automationServer?.webDriver?.hasSession(id) == true
            },
            // A schedule's run: in front, but without the keyboard or the app's activation.
            runScenario: { [weak self] scenario, id, run in
                await self?.runScenario(scenario, on: id, inBackground: true, runID: run) ?? false
            },
            warmUp: { [weak self] id in
                guard let self, let warmUps = self.warmUps else { return false }
                warmUps.enqueue([id]) { self.warmUpPlan(for: $0).plan }
                return true
            }))
        schedules.onChange = { [weak self] in self?.scenarioSchedules = $0 }
        scenarioSchedules = schedules.schedules
        scenarioSchedulesRefused = schedules.isRefused
        scheduleCoordinator = schedules
        schedules.begin()
        let proxyList = ProxyListModel(vault: vault) { [weak self] message in self?.showError(message) }
        // The proxies typed into profiles before there was a list are in it from now on (once).
        proxyList.takeIn(profileProxies: repository.profileProxies())
        proxyList.onEntryChanged = { [weak self] entry, previous in self?.followProxyEntry(entry, previous: previous) }
        proxyList.onIPChanged = { [weak self] entry, report in
            guard let self else { return }
            let identity = ProxyList.identity(of: entry.proxy)
            for profile in self.profiles where self.details[profile.id]?.proxyIdentity == identity {
                self.recordInJournal(.ipChanged, detail: report.after ?? "", for: profile.id)
            }
        }
        self.proxyList = proxyList
        if VMCenter.isOffered {
            let machines = VMCenter(vault: vault, library: VMLibrary(vaultDirectory: root)) { [weak self] message in
                self?.showError(message)
            }
            // The team plan's: without it nothing is set up and no machine starts (the model
            // refuses, not only the section's buttons).
            machines.isAllowed = { [weak self] in self?.license.allowsVirtualMachines ?? false }
            machines.onPlacement = { [weak self] id, request, placement in
                self?.receiveProjectWindow(.machine(id), request: request, placement: placement)
            }
            machines.onProjectActivity = { [weak self, weak machines] in
                guard let self, let machines, self.virtualMachines === machines else { return }
                self.projectRuns.observe(machines)
            }
            virtualMachines = machines
        }
        manager.lastProxyTiming = { [weak proxyList] proxy in
            ProxyTiming(proxyList?.list.entry(for: proxy)?.lastCheck)
        }
        manager.onProxyProblem = { [weak self] id, proxy, diagnosis in
            self?.reportProxyProblem(of: id, proxy: proxy, diagnosis: diagnosis)
        }
        manager.refusesFailingProxy = { [weak self] in self?.settings.proxyFailure == .doNotLaunch }
        manager.confirmProxyLaunch = { [weak self] warning in
            guard self?.canStartSelection == true else { return false }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = warning.title
            alert.informativeText = warning.message + "\n\n" + L("launch.proxyPreflight.keepProxy")
            alert.addButton(withTitle: L("common.cancel")).keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: L("launch.proxyPreflight.open")).keyEquivalent = ""
            NSApp.activate(ignoringOtherApps: true)
            return alert.runModal() == .alertSecondButtonReturn
        }
        loadTagColors(from: vault)
        loadScenarios(from: vault)
        loadScenarioValues(from: vault)
        scenarioBatches.load(from: vault)
        // How a run ended, for the schedule that started it (its row says so).
        manager.onScenarioEnded = { [weak self] _, run, outcome in self?.scheduleCoordinator?.runEnded(run, outcome) }
        manager.onProxyLaunchRefused = { [weak self] id, proxy, diagnosis in
            self?.reportProxyProblem(of: id, proxy: proxy, diagnosis: diagnosis, notStarted: true)
        }
        do {
            var protectionFailed = false
            deviceSettings = try DeviceSettings.loadAtUnlock(from: vault) { protectionFailed = true }
            deviceSettingsUnreadable = false
            if protectionFailed {
                showError(L("settings.device.protectionFailed"), title: L("settings.device.protectionFailed.title"))
            }
            do { savedFilters = try deviceSettings.savedFilters() }
            catch {
                savedFilters = []
                showError(L("collection.unreadable"))
            }
        } catch {
            savedFilters = []
            deviceSettings = DeviceSettings()
            // A newer version's settings are neither shown nor saved over (the save refuses):
            // said once, rather than showing defaults as if they were this device's settings.
            // Settings that could not be read are said too, and kept (`deviceSettingsUnreadable`).
            if case CoreError.newerFormat = error {
                showError(errorText(error))
            } else {
                deviceSettingsUnreadable = true
                Logger(subsystem: "PrivacyBrowser", category: "Vault").error("settings.bin could not be read: \(error.logKind, privacy: .public); kept, the defaults shown")
                showError(L("settings.device.unreadable"), title: L("settings.device.unreadable.title"))
            }
        }
        restartAutomation()
        phase = .unlocked
        refresh()
        // What earlier versions left in the account's com.apple.Safari.plist is taken out, once.
        if !AppEnvironment.isLocalPreview {
            SafariAccountPreferences.removeOnce { repository.list().compactMap { try? repository.loadConfiguration($0.id) } }
        }
        // A quit that was not finished (an update refused at Install Now) recorded what ran then;
        // the next quit records afresh.
        recordedProfilesToReopen = false
        Task {
            await manager.recoverUnsealedProfiles()
            guard self.manager === manager, self.canStartSelection else { return }
            await self.reopenProfilesFromLastQuit()
        }
    }

    /// Settings → Startup: the profiles that had a window when the app last quit start again —
    /// those that still exist. The list is used once.
    private func reopenProfilesFromLastQuit() async {
        let recorded = deviceSettings.reopenAtUnlock ?? []
        if !recorded.isEmpty { try? updateDeviceSettings { $0.reopenAtUnlock = nil } }
        if let project = projects.first(where: { $0.id == deviceSettings.startupProjectID }) {
            projectRuns.last = project.id
            runProject(project, retrying: false)
            if settings.startup == .reopenProfiles {
                let members = Set(project.entries.map(\.id))
                let others = StartupReopen.toLaunch(recorded: recorded, existing: profiles.map(\.id))
                    .filter { !members.contains(.profile($0)) }
                launchProfiles(others.filter { !isRunning($0) })
            }
            return
        }
        guard settings.startup == .reopenProfiles else { return }
        let current = manager
        for id in StartupReopen.toLaunch(recorded: recorded, existing: profiles.map(\.id)) {
            guard manager === current, canStartSelection else { return }
            await launch(id)
        }
    }

    /// At the start of a quit: the profiles with a window now are kept for the next unlock when the
    /// settings ask to reopen them; otherwise nothing is kept.
    private func recordProfilesToReopen() {
        guard !recordedProfilesToReopen, let manager, repository != nil else { return }
        recordedProfilesToReopen = true
        let open = settings.startup == .reopenProfiles ? StartupReopen.toRecord(manager.activity()) : []
        guard open != (deviceSettings.reopenAtUnlock ?? []) else { return }
        try? updateDeviceSettings { $0.reopenAtUnlock = open.isEmpty ? nil : open }
    }

    /// Lock (and Quit): waits for launches and seals under way, then stops and seals every
    /// running profile. A second call — Lock clicked twice, or ⌘Q during Lock — waits for the
    /// same lock instead of starting another or returning before the data is sealed.
    ///
    /// `forQuit`: the process exits afterwards, so a profile whose data store WebKit still holds
    /// after every seal attempt is force-sealed instead of left decrypted (also when the quit
    /// joins a Lock already under way). See `WebDataStoreVault.forceSealWhenStoreStaysInUse`.
    func lock(forQuit: Bool = false, mayExtendSave: @escaping @MainActor () -> Bool = { false }) async {
        guard phase != .recovering else { return }
        // What the first run had left to offer is offered no more: the lock screen comes.
        firstRunSteps = []
        if forQuit {
            recordProfilesToReopen()
            manager?.prepareForQuit()
            forcedExitsBeforeQuit = forcedExitsBeforeQuit ?? ProfileProcess.forcedExits
        }
        // An explicit or automatic lock joining a quit keeps the normal bound.
        if !forQuit { explicitLockPending = true }
        if let lockTask {
            await lockTask.value
            return
        }
        let task = Task { @MainActor in
            await self.performLock(mayExtendSave: mayExtendSave)
            // Cleared by the lock itself, before anyone awaiting it resumes: a waiter that finds
            // `hasActivity` still true would wait (or quit) again.
            self.explicitLockPending = false
            self.lockTask = nil
        }
        lockTask = task
        await task.value
    }

    /// Lock or Quit must wait: a lock is under way, or a profile is running, launching or sealing.
    var hasActivity: Bool {
        lockTask != nil || (manager?.hasActivity ?? false) || (virtualMachines?.hasRunning ?? false)
    }

    private func performLock(mayExtendSave: @escaping @MainActor () -> Bool) async {
        accountListCache = HTTPSyncTransport.ListCache()
        projectRuns.clear()
        launchSelection = nil
        launchWorker = nil
        stopFailures = [:]
        tagProgress = nil
        tagBatch = nil
        renamedTag = nil
        license.vaultLocked()
        // First: no script may start a profile while they are being stopped and sealed.
        automationServer?.stop()
        automationServer = nil
        automationState = .stopped
        // Before the profiles stop: nothing waiting in the warm-up queue may launch one again,
        // nor a run on many profiles start its next (it would change a proxy's IP for a launch
        // that cannot happen, and write the profile down as one that did not start).
        warmUps?.shutDown()
        warmUps = nil
        scenarioBatches.shutDown()
        scheduleCoordinator?.shutDown()
        scheduleCoordinator = nil
        scenarioSchedules = ScenarioSchedules()
        recordingProfile = nil
        recordingScenario = nil
        recorded = ScenarioRecording()
        await manager?.shutDown()
        // The machines' macOS is shut down, as a Mac's is, before the vault that holds their
        // profiles — and their proxies' passwords — is locked.
        await virtualMachines?.stopAll { !self.explicitLockPending && mayExtendSave() }
        virtualMachines = nil
        proxyList?.stopChecking()
        proxyList = nil
        proxyProblems = []
        tagColors = TagColors()
        tagColorsRefused = false
        scenarios = ScenarioLibrary()
        scenariosRefused = false
        scenariosUnread = false
        scenarioValues = ScenarioValues()
        scenarioValuesRefused = false
        scenarioBatches.reset()
        scenarioProfilesRequest = []
        launchWindowObservation = nil
        managerObservation = nil
        manager = nil
        repository = nil
        profiles = []
        details = [:]
        profileDetailsCache.removeAll()
        syncVisit = UUID()
        deviceSettings = DeviceSettings()
        savedFilters = []
        deviceSettingsUnreadable = false
        phase = MasterVault.exists(in: root) ? .locked : .setup
        // The lock screen offers Touch ID as the rule stands now (AppModel+TouchID).
        touchIDSpent = false
        touchIDNote = nil
        refreshTouchID()
        // The camera preview's window, its copy of a video in plaintext and its decoded image go
        // with the vault (the editor went with the profiles).
        CameraPreviewWindowController.closeIfOpen()
        CameraPreview.discardAll()
    }

    /// Changes the master password: the vault's key is wrapped anew under it, and nothing else
    /// changes — a copy of `vault.json` from before still opens the vault with the old password,
    /// the data saved after the change included (docs/ARCHITECTURE.md, Changing the master
    /// password). With sync set up, the new header goes to the sync location right away, so that a
    /// new device joins with the new password and not the old; out of reach, it goes at the next
    /// sync, and the person is told so. True when the password was changed, whatever was said
    /// after: the sheet closes on it, not on there being no message.
    @discardableResult
    func changePassword(current: String, new: String) async -> Bool {
        guard let repository else { return false }
        // §10.1: the new master password is held to the rule a first one is.
        if let refusal = refusalOfMasterPassword(new) {
            masterPasswordRefusal = refusal
            return false
        }
        masterPasswordRefusal = nil
        let vault = repository.vault
        let target = deviceSettings.syncTarget
        var changed = false
        await perform {
            // The count of changes the sync location's header has, when it can be read: this change
            // is then the newest there (another Mac may have changed the password since this one synced).
            let there = await self.passwordRevisionThere(target, repository: repository)
            try await Task.detached(priority: .userInitiated) {
                try vault.changePassword(current: current, new: new, atLeast: there)
            }.value
            changed = true
        }
        // A new master password ends unlocking with Touch ID: it is turned on again with the new one.
        if changed { forgetTouchID() }
        if changed, let target { await publishPasswordChange(target, repository: repository) }
        return changed
    }

    private func passwordRevisionThere(_ target: DeviceSettings.SyncTarget?, repository: ProfileRepository) async -> Int? {
        guard let target, !isSyncing else { return nil }
        // Through the account, as a sync: after a renewal of this run (CONTRACT §16.1).
        if target == .account { _ = await license.renewForSync() }
        var folder: URL?
        defer { folder?.stopAccessingSecurityScopedResource() }
        do {
            let (transport, scoped, _) = try syncTransport(for: target, vaultID: repository.vault.vaultID)
            folder = scoped
            return try await SyncEngine(repository: repository, transport: transport).passwordRevisionThere()
        } catch {
            return nil
        }
    }

    /// The header of a change of the master password made here, to the sync location (header only:
    /// no profile's files, so not held back by running profiles).
    private func publishPasswordChange(_ target: DeviceSettings.SyncTarget, repository: ProfileRepository) async {
        if target == .account { _ = await license.renewForSync() }
        var folder: URL?
        defer { folder?.stopAccessingSecurityScopedResource() }
        do {
            let (transport, scoped, _) = try syncTransport(for: target, vaultID: repository.vault.vaultID)
            folder = scoped
            if try await SyncEngine(repository: repository, transport: transport).publishVaultHeader() != .published {
                showError(L("changepw.sync.notThere"), title: L("changepw.sync.title"))
            }
        } catch {
            showError(String(format: L("changepw.sync.later"), errorText(error)), title: L("changepw.sync.title"))
        }
    }

    // MARK: Profiles

    func refresh() {
        profiles = repository?.list() ?? []
        // The license tells the server the real number with its renewals (the owner, 3 November).
        // With sync set up, also the tokens of the profiles that are in the sync vault: such a profile
        // on a Mac and an iPhone is then one place of the license's (CONTRACT §6.2).
        if let repository {
            let tokens = deviceSettings.syncTarget == nil ? nil : SyncProfileToken.tokens(in: repository)
            license.profilesKnown(count: profiles.count, tokens: tokens)
        }
        updateIndexNotice()
        let kept = repository?.keptDeletedProfiles() ?? []
        if kept != keptDeletedProfiles { keptDeletedProfiles = kept }
        details = profileDetails(of: profiles)
    }

    /// The details of `profiles` (`ProfileDetails`), each profile's settings read only when they
    /// changed since they were last read (`ProfileSettingsCache`: the same `config.bin` file is not
    /// decrypted and decoded again). `refresh` runs on the main thread after every launch, stop,
    /// edit and save, and read every profile's settings each time — a camera's image or video
    /// inside them included. Settings that do not read give no details, as before. `profiles`: the
    /// whole list (the details of a profile not in it are let go).
    func profileDetails(of profiles: [ProfileSummary]) -> [UUID: ProfileDetails] {
        guard let repository else { return [:] }
        var details: [UUID: ProfileDetails] = [:]
        for profile in profiles {
            if let found = try? profileDetailsCache.value(of: profile.id, in: repository, { ProfileDetails($0) }) {
                details[profile.id] = found
            }
        }
        profileDetailsCache.keep(only: Set(profiles.map(\.id)))
        return details
    }

    /// The new profile's id.
    @discardableResult
    func createProfile(name: String, configuration: ProfileConfiguration) throws -> UUID {
        guard let repository else { throw CoreError.vaultNotFound }
        try refuseWhileTheIndexIsUnreadable(repository)
        if let refusal = license.refusalToCreate() { throw refusal }
        let summary = try repository.create(name: name, configuration: configuration)
        refresh()
        return summary.id
    }

    /// Where the copies of a profile get their proxies (`duplicateProfile`).
    enum CopyProxies: Hashable {
        /// The original's.
        case same
        /// The list's, one each in turn (`ProfileClone.proxies`), of a country when one is given.
        case fromList(country: String?)
        /// None: direct.
        case none
    }

    /// Makes `count` copies of profile `id` (`ProfileClone`): its settings, nothing of its data,
    /// each with its proxy as `proxies` says. Returns the profiles made and, when it stopped
    /// before the last (the plan's limit, a write that failed), why.
    func duplicateProfile(_ id: UUID, count: Int, proxies: CopyProxies) -> (made: [UUID], problem: String?) {
        guard let repository else { return ([], nil) }
        var made: [UUID] = []
        // The list is read again once, at the end: it was before each copy, and every profile's
        // settings with it, in one call on the main thread.
        defer { if !made.isEmpty { refresh() } }
        do {
            try refuseWhileTheIndexIsUnreadable(repository)
            let original = try repository.loadConfiguration(id)
            let originalName = try repository.summary(for: id).name
            let count = min(max(count, 1), ProfileClone.maximumCopies)
            let names = ProfileClone.names(for: originalName, count: count, taken: profiles.map(\.name))
            let chosen: [ProxySettings?]
            switch proxies {
            case .same:
                chosen = Array(repeating: original.proxy, count: count)
            case .none:
                chosen = Array(repeating: nil, count: count)
            case .fromList(let country):
                let used = Set(details.values.compactMap(\.proxyIdentity))
                let picked = ProfileClone.proxies(from: proxyList?.entries ?? [], count: count, country: country, used: used)
                guard !picked.isEmpty else { return ([], L("duplicate.error.noProxies")) }
                chosen = picked.map(\.proxy)
            }
            for (name, proxy) in zip(names, chosen) {
                // The plan's limit counts the profiles made so far: those listed, and the copies.
                if let refusal = license.refusalToCreate(adding: made.count) { return (made, refusal.text) }
                let summary = try repository.create(name: name, configuration: ProfileClone.configuration(from: original, proxy: proxy))
                made.append(summary.id)
                recordInJournal(.copied, detail: originalName, for: summary.id)
            }
            return (made, nil)
        } catch {
            return (made, errorText(error))
        }
    }

    func configuration(for id: UUID) throws -> ProfileConfiguration {
        guard let repository else { throw CoreError.vaultNotFound }
        return try repository.loadConfiguration(id)
    }

    /// A fix of the profile's check (`ProfileCheck.Fix`): the settings changed as an edit changes
    /// them, taken at the profile's next start. False when the fix had nothing to change.
    @discardableResult
    func applyCheckFix(_ fix: ProfileCheck.Fix, to id: UUID, exit: ProfileCheck.Coordinate?) throws -> Bool {
        guard let repository else { throw CoreError.vaultNotFound }
        let stored = try repository.loadConfiguration(id)
        let changed = ProfileCheck.applying(fix, to: stored, exit: exit)
        guard changed != stored else { return false }
        try updateProfile(id, name: repository.summary(for: id).name, configuration: changed)
        return true
    }

    /// Brings a kept deleted profile back as a new profile (`ProfileTransfer.bringBack`), off the
    /// main thread: everything it carries is re-encrypted. The old folder stays, marked brought back.
    func bringBackDeletedProfile(_ id: UUID) async {
        guard let repository else { return }
        if let refusal = license.refusalToCreate() {
            errorMessage = refusal.text
            return
        }
        await perform {
            _ = try await Task.detached(priority: .userInitiated) { try ProfileTransfer.bringBack(id, in: repository) }.value
        }
        refresh()
    }

    /// Removes a kept deleted profile's folder for good, once the person said so (refused for one
    /// that cannot be read).
    func removeDeletedProfileForGood(_ id: UUID) {
        guard let repository else { return }
        do {
            try repository.removeKeptDeletedProfile(id)
        } catch {
            showError(errorText(error))
        }
        refresh()
    }

    /// The files in a profile's folder set aside as unreadable: its deletion's confirmation names them.
    func unreadableFiles(for id: UUID) -> [String] {
        repository?.unreadableFiles(for: id) ?? []
    }

    /// What the inspector counts of each profile it has shown (`ProfileRepository.counts`): read
    /// when a profile is inspected, off the main thread, and only read — nothing is written, moved
    /// aside or taken in.
    @Published private(set) var inspectorCounts: [UUID: ProfileCounts] = [:]

    func loadInspectorCounts(for id: UUID) {
        guard let repository, let details = details[id] else { return }
        let historyPolicy = details.historyPolicy
        let cookies = details.syncsCookies
        Task.detached(priority: .utility) {
            let counts = repository.counts(for: id, historyPolicy: historyPolicy, cookies: cookies)
            await MainActor.run { self.inspectorCounts[id] = counts }
        }
    }

    /// The versions of the profile's settings kept beside them (R4, R2).
    func keptSettings(for id: UUID) -> [KeptSettings] {
        repository?.keptSettings(for: id) ?? []
    }

    /// The person chose a kept version for the profile's settings (`ProfileRepository.useKeptSettings`).
    func useKeptSettings(_ file: String, for id: UUID) throws {
        guard let repository else { return }
        try repository.useKeptSettings(file, for: id)
        refresh()
    }

    /// The person removed a kept version, having looked at it; one that does not open is refused.
    func removeKeptSettings(_ file: String, for id: UUID) throws {
        guard let repository else { return }
        try repository.removeKeptSettings(file, for: id)
    }

    /// Changes take effect the next time the profile is launched.
    func updateProfile(_ id: UUID, name: String, configuration: ProfileConfiguration, originalTags: [String]? = nil) throws {
        guard let repository else { throw CoreError.vaultNotFound }
        // The settings this edit is of. Settings that cannot be read stop the save (R1): the form
        // was opened without them, and saved, the profile would start without its proxy.
        let stored = try repository.loadConfiguration(id)
        // Another proxy: the location its check found in the editor, not the old proxy's.
        var draft = configuration
        if let originalTags, stored.tags != originalTags {
            if draft.tags == originalTags { draft.tags = stored.tags }
            else if draft.tags != stored.tags { throw TagEditConflict(current: stored.tags, draft: draft.tags) }
        }
        let saved = draft.savingEditorEdit(over: stored)
        try repository.saveConfiguration(saved, for: id)
        if saved.proxy != stored.proxy {
            let entry = saved.proxy.flatMap { proxyList?.list.entry(for: $0) }
            recordInJournal(.proxyChanged, detail: entry?.displayName ?? saved.proxy?.displayAddress ?? L("journal.proxy.none"), for: id)
        }
        // Cookie sync off: the synced cookies go, here and (at the next sync) on the other devices.
        if !saved.syncsCookies { try repository.clearSyncedCookies(for: id) }
        // Cookie snapshots off (or the profile made ephemeral): no copy of its cookies is kept. A run
        // of it under way stops copying at its next look (`CookieSnapshotKeeper.snapshot`).
        if !saved.keepsCookieSnapshots, stored.keepsCookieSnapshots { try repository.removeCookieSnapshots(for: id) }
        if try repository.summary(for: id).name != name {
            try repository.rename(id, to: name)
        }
        refresh()
    }

    // MARK: Profile export and import (ProfileTransfer)

    /// Writes the profile to `url`, encrypted with `password`. A running profile is stopped first,
    /// and anything a crash left unsealed is sealed: the export must hold the profile whole.
    func exportProfile(_ id: UUID, to url: URL, password: String) async throws -> ProfileTransfer.Manifest {
        guard let manager else { throw CoreError.vaultNotFound }
        return try await manager.exportProfile(id, to: url, password: password)
    }

    func recoverProfileArchive(_ id: UUID) async {
        var restored = false
        await perform(for: id) {
            guard let manager, lockTask == nil else { throw CoreError.vaultNotFound }
            guard !isSyncing else { throw DraftProblem(L("restorePoints.waitForSync")) }
            try await manager.restoreProfileArchive(id)
            restored = self.manager === manager && lockTask == nil
        }
        if restored { await launch(id) }
    }

    /// What a profile export holds, opened with its password (nothing is imported).
    func readProfileExport(_ url: URL, password: String) async throws -> ProfileTransfer.Manifest {
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try ProfileTransfer.manifest(of: url, password: password)
        }.value
    }

    /// Imports a profile export as a new profile named `name`.
    func importProfile(from url: URL, password: String, name: String?) async throws -> ProfileSummary {
        guard let repository else { throw CoreError.vaultNotFound }
        try refuseWhileTheIndexIsUnreadable(repository)
        if let refusal = license.refusalToCreate() { throw refusal }
        let summary = try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try ProfileTransfer.importProfile(from: url, password: password, into: repository, name: name)
        }.value
        refresh()
        return summary
    }

    func profileTemplates() throws -> [ProfileTemplate] {
        guard repository != nil else { throw CoreError.vaultNotFound }
        guard !deviceSettingsUnreadable else { throw DraftProblem(L("template.unreadable")) }
        do { return try deviceSettings.profileTemplates() }
        catch { throw DraftProblem(L("template.unreadable")) }
    }

    func saveTemplate(_ value: ProfileTemplate) throws {
        _ = try profileTemplates()
        try updateDeviceSettings { try $0.saveTemplate(value) }
    }

    func removeTemplate(_ id: UUID) throws {
        _ = try profileTemplates()
        try updateDeviceSettings { try $0.removeTemplate(id) }
    }

    func setStartupProject(_ project: WorkspaceProject, enabled: Bool) throws {
        guard canStartSelection, projects.contains(project) else { throw DeviceSettings.ProjectError.changed }
        try updateDeviceSettings { settings in
            if enabled { settings.startupProjectID = project.id }
            else if settings.startupProjectID == project.id { settings.startupProjectID = nil }
        }
    }

    func saveProject(_ project: WorkspaceProject, replacing old: WorkspaceProject?) throws {
        guard canStartSelection, repository != nil else { throw DeviceSettings.ProjectError.changed }
        try updateDeviceSettings { try $0.saveProject(project, replacing: old) }
        if old?.entries.map(\.id) != project.entries.map(\.id) { projectRuns.remove(project.id) }
    }

    func removeProject(_ project: WorkspaceProject) throws {
        guard canStartSelection, repository != nil else { throw DeviceSettings.ProjectError.changed }
        try updateDeviceSettings { try $0.removeProject(project) }
        projectRuns.remove(project.id)
    }

    func saveFilter(_ rule: SavedProfileFilter) throws {
        guard repository != nil else { throw CoreError.vaultNotFound }
        try updateDeviceSettings { try $0.saveFilter(rule) }
        savedFilters = try deviceSettings.savedFilters()
    }

    func removeFilter(_ id: UUID) throws {
        guard repository != nil else { throw CoreError.vaultNotFound }
        try updateDeviceSettings { try $0.removeFilter(id) }
        savedFilters = try deviceSettings.savedFilters()
    }

    func setPinned(_ pinned: Bool, profiles ids: [UUID]) {
        guard let repository else { return }
        let available = Set(repository.list().map(\.id))
        let selected = ids.filter(available.contains)
        guard !selected.isEmpty else { return }
        do {
            try updateDeviceSettings { $0.setPinned(pinned, profiles: selected) }
        } catch { showError(errorText(error)) }
    }

    /// The Profiles window's Delete, once the person confirmed it (one profile, or each of several):
    /// the only caller of the one path that deletes a profile's data.
    func deleteProfile(_ id: UUID) async {
        await perform(for: id) { try await self.manager?.deleteBecauseThePersonAsked(id) }
        refresh()
        forgetScenarioValues(ofDeleted: id)
    }

    func launch(_ id: UUID, openingWindow: Bool = true, onFailure: ((String) -> Void)? = nil) async {
        // A launch reads the files sync replaces (settings, synced cookies): after the sync.
        guard let owner = manager else { return }
        while isSyncing {
            guard manager === owner, lockTask == nil, !Task.isCancelled else { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard manager === owner, lockTask == nil, !Task.isCancelled else { return }
        await changeIPBeforeLaunch(id)
        guard manager === owner, lockTask == nil, !Task.isCancelled else { return }
        let wasRunning = isRunning(id)
        await perform(for: id, onFailure: onFailure) {
            try await owner.launch(id, openingWindow: openingWindow, allowProxyConfirmation: openingWindow)
        }
        guard manager === owner else { return }
        if !wasRunning, isRunning(id) { recordInJournal(.launched, for: id) }
        refresh()
    }

    // MARK: The profile's journal and restore points

    /// Adds an event to the profile's journal (`ProfileJournal`); the inspector of a profile it has
    /// shown reads it again. A journal that cannot be written is only logged: it tells, it holds
    /// nothing the profile needs.
    func recordInJournal(_ kind: ProfileJournal.Kind, detail: String = "", for id: UUID) {
        guard let repository else { return }
        do {
            try repository.record(kind, detail: detail, for: id)
        } catch {
            Logger(subsystem: "PrivacyBrowser", category: "Journal").error("Could not add to the journal of \(id.uuidString, privacy: .public): \(error.logKind, privacy: .public)")
        }
        if inspectorCounts[id] != nil { loadInspectorCounts(for: id) }
    }

    func journal(for id: UUID) -> ProfileJournal {
        (try? repository?.journal(for: id)) ?? ProfileJournal()
    }

    func restorePoints(for id: UUID) -> [RestorePoint] {
        repository?.restorePoints(for: id) ?? []
    }

    /// Makes a restore point of a stopped profile. Nil when made, otherwise what to tell the person.
    func createRestorePoint(_ id: UUID, name: String) async -> String? {
        guard !isSyncing else { return L("restorePoints.waitForSync") }
        guard let manager else { return L("restorePoints.error.locked") }
        do {
            let point = try await manager.createRestorePoint(id, name: name)
            recordInJournal(.restorePointMade, detail: point.name, for: id)
            return nil
        } catch {
            return restorePointProblem(error)
        }
    }

    enum RestoreOutcome {
        case restored(previous: RestorePoint)
        case failed(String)
    }

    /// Return the exact point created by this transaction. Several automatic
    /// points may have the same name, timestamp and size.
    func restore(_ id: UUID, to point: RestorePoint) async -> RestoreOutcome {
        guard !isSyncing else { return .failed(L("restorePoints.waitForSync")) }
        guard let manager else { return .failed(L("restorePoints.error.locked")) }
        do {
            let previous = try await manager.restore(id, to: point.id)
            recordInJournal(.restored, detail: point.name.isEmpty ? point.createdAt.shown(date: .abbreviated, time: .standard) : point.name, for: id)
            refresh()
            return .restored(previous: previous)
        } catch {
            return .failed(restorePointProblem(error))
        }
    }

    /// Removes a point, as its confirmation asks. Nil when done.
    func removeRestorePoint(_ point: RestorePoint, of id: UUID) -> String? {
        guard let repository else { return L("restorePoints.error.locked") }
        do {
            try repository.removeRestorePoint(point.id, for: id)
            if inspectorCounts[id] != nil { loadInspectorCounts(for: id) }
            return nil
        } catch {
            return restorePointProblem(error)
        }
    }

    private func restorePointProblem(_ error: Error) -> String {
        switch error {
        case ProfileManager.RestorePointRefusal.inUse: return L("restorePoints.error.inUse")
        case ProfileManager.RestorePointRefusal.unsealed: return L("restorePoints.error.unsealed")
        default: return errorText(error)
        }
    }

    /// Profiles whose proxy is getting a new IP before they start (the row says so).
    @Published private(set) var changingIPBeforeLaunch: Set<UUID> = []
    let projectRuns = ProjectRuns()
    @Published var launchSelection: LaunchQueue.Selection? {
        didSet { if let launchSelection { projectRuns.observe(launchSelection) } }
    }
    // Keep every failed stop available after the transient alert is dismissed.
    @Published var stopFailures: [UUID: String] = [:]
    var launchWorker: UUID?
    #if DEBUG
    var selectionWindowTimeout: Double = 120
    #else
    let selectionWindowTimeout: Double = 120
    #endif
    var canStartSelection: Bool { phase == .unlocked && lockTask == nil && manager != nil }

    /// A profile on a proxy that changes its IP at each launch (`ProxyListEntry.changesIPOnLaunch`)
    /// gets a new one first — unless another running profile is on that proxy, whose pages would
    /// lose their IP mid-session (`ProxyIPChange.mayChange`). A change the provider refused is
    /// said; the profile starts all the same, with the IP the proxy has.
    private func changeIPBeforeLaunch(_ id: UUID) async {
        guard let proxyList, let manager, !manager.isRunning(id), !manager.busyProfileIDs.contains(id),
              let identity = details[id]?.proxyIdentity,
              let entry = proxyList.list.entries.first(where: { ProxyList.identity(of: $0.proxy) == identity }) else { return }
        let running = manager.runningProfileIDs.compactMap { details[$0]?.proxyIdentity }
        guard ProxyIPChange.mayChange(entry, runningProxies: running) else { return }
        changingIPBeforeLaunch.insert(id)
        defer { changingIPBeforeLaunch.remove(id) }
        guard let report = await proxyList.changeIP(entry.id), !report.accepted else { return }
        let name = profiles.first { $0.id == id }?.name ?? ""
        showError(String(format: L("proxies.ipChange.launchFailed"), name, report.reason.isEmpty ? L("proxies.ipChange.noReason") : report.reason))
    }

    func stop(_ id: UUID) async {
        guard let manager, manager.isRunning(id) else { return }
        await perform(for: id) {
            try await manager.stop(id)
            if self.manager === manager { self.stopFailures.removeValue(forKey: id) }
        }
    }

    func isRunning(_ id: UUID) -> Bool { manager?.runningProfileIDs.contains(id) ?? false }
    /// A sync is replacing the profiles' files (the sidebar says so).
    var isSyncInProgress: Bool { isSyncing }
    func isBusy(_ id: UUID) -> Bool { manager?.busyProfileIDs.contains(id) ?? false }

    func passwordVault(for id: UUID) throws -> PasswordVault {
        guard let manager else { throw CoreError.vaultNotFound }
        return try manager.passwordVault(for: id)
    }

    // MARK: Cookie import

    /// Reads a cookie export chosen in the file panel (a security-scoped URL), off the main thread.
    func readCookieFile(_ url: URL) async -> CookieImportReport {
        await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return CookieImporter.read(contentsOf: url)
        }.value
    }

    /// Imports cookies into a profile: now if it runs, else at its next launch.
    func importCookies(_ cookies: [ImportedCookie], into id: UUID) async throws -> ProfileManager.CookieImportOutcome {
        guard let manager else { throw CoreError.vaultNotFound }
        let outcome = try await manager.importCookies(cookies, into: id)
        switch outcome {
        case .applied(let stored, _): recordInJournal(.cookiesImported, detail: String(stored), for: id)
        case .queued: recordInJournal(.cookiesImported, detail: String(cookies.count), for: id)
        }
        return outcome
    }

    /// The profile's cookie snapshots, newest first (docs/COOKIE_RECOVERY.md); nil when they could
    /// not be read — the next copy moves the file aside, a newer version's is left as it is.
    func cookieSnapshots(for id: UUID) -> [CookieSnapshot]? {
        guard let repository else { return [] }
        return (try? repository.cookieSnapshots(for: id))?.newestFirst
    }

    /// Puts back the cookies of `snapshot` the person chose, still valid now
    /// (`CookieRecovery.manualRestore`): they replace the profile's cookies of the same name, domain
    /// and path, and leave the others. At once when it runs, else at its next launch, before its first
    /// page — as an import, which it is: Lumen's own change, copied at once, and with cookie sync on
    /// recorded as a change of now.
    func restoreCookies(from snapshot: CookieSnapshot, into id: UUID) async throws -> ProfileManager.CookieImportOutcome {
        guard let manager else { throw CoreError.vaultNotFound }
        let outcome = try await manager.importCookies(CookieRecovery.manualRestore(from: snapshot, now: Date()), into: id)
        recordInJournal(.cookiesRestored, detail: snapshot.takenAt.shown(date: .abbreviated, time: .shortened), for: id)
        return outcome
    }

    /// Every cookie of a profile, for an export (`ProfileManager.exportCookies`).
    func exportCookies(of id: UUID) async throws -> [ImportedCookie] {
        guard let manager else { throw CoreError.vaultNotFound }
        return try await manager.exportCookies(of: id)
    }

    // MARK: Session warm-up

    /// The profile's last warm-up plan, or a new one — and whether a saved plan could not be read
    /// (R1b): the warm-up screen says so, and the file is moved aside at the next save, never
    /// written over. A newer version's plan is not said here: saving over it is refused, and said.
    func warmUpPlan(for id: UUID) -> (plan: WarmUpPlan, unreadable: Bool) {
        guard let repository else { return (WarmUpPlan(), false) }
        do {
            return (try repository.warmUpPlan(for: id) ?? WarmUpPlan(), false)
        } catch {
            if case CoreError.newerFormat = error { return (WarmUpPlan(), false) }
            return (WarmUpPlan(), true)
        }
    }

    /// Remembers `plan` for the profile and starts it, launching the profile first when it is
    /// stopped. False when it did not start (the launch failed, and said why).
    ///
    /// `quiet`: a run of the queue — what goes wrong is kept in the profile's warm-up history and
    /// shown in the Warm-up section, among the others, not in an alert for each profile.
    func startWarmUp(_ plan: WarmUpPlan, for id: UUID, quiet: Bool = false) async -> Bool {
        guard let repository, let manager else { return false }
        // The person's traffic setting, whoever started the run.
        var plan = plan
        plan.trafficSaving = WarmUpCoordinator.trafficSaving?.rawValue
        do {
            try repository.saveWarmUpPlan(plan, for: id)
        } catch {
            if !quiet { showError(named(String(format: L("warmup.error.planNotSaved"), errorText(error)), for: id)) }
        }
        // Starting or being encrypted (a launch or a stop under way): let that finish first.
        while manager.busyProfileIDs.contains(id) { try? await Task.sleep(nanoseconds: 100_000_000) }
        // A profile that is not running is started for the warm-up alone: no window of its own
        // appears, the robot browses in one the user never sees, and when the run ends the profile
        // stops and seals again. This is what "warm up without a window in my face" means.
        if !manager.isRunning(id) {
            if quiet {
                while isSyncing { try? await Task.sleep(nanoseconds: 100_000_000) }
                await changeIPBeforeLaunch(id)
                try? await manager.launch(id, openingWindow: false)
                if isRunning(id) { recordInJournal(.launched, for: id) }
                refresh()
            } else {
                await launch(id, openingWindow: false)
            }
        }
        // The manager of this unlock: a Lock while the profile started ends it.
        guard let current = self.manager, current === manager, current.isRunning(id) else { return false }
        guard current.startWarmUp(id, plan: plan) else {
            let name = profiles.first { $0.id == id }?.name ?? ""
            if !quiet { showError(String(format: L("warmup.error.notStarted"), name)) }
            return false
        }
        return true
    }

    // MARK: Warm-up templates of the person's own

    /// The person's own lists (`warmup-templates.bin`); none when the vault's cannot be read.
    func warmUpTemplates() -> [WarmUpTemplate] {
        guard let vault = repository?.vault else { return [] }
        return (try? WarmUpTemplates.load(from: vault))?.templates ?? []
    }

    /// Keeps a list (new, or in place of the one with its id or its name); false when it could not
    /// be kept — said.
    @discardableResult
    func saveWarmUpTemplate(_ template: WarmUpTemplate) -> Bool {
        guard let vault = repository?.vault else { return false }
        do {
            var stored = try WarmUpTemplates.load(from: vault)
            guard stored.save(template) else {
                showError(String(format: L("warmup.templates.full"), WarmUpTemplates.maximumCount))
                return false
            }
            try stored.save(to: vault)
            objectWillChange.send()
            return true
        } catch {
            showError(String(format: L("warmup.templates.saveFailed"), errorText(error)))
            return false
        }
    }

    func deleteWarmUpTemplate(_ id: UUID) {
        guard let vault = repository?.vault else { return }
        do {
            var stored = try WarmUpTemplates.load(from: vault)
            stored.remove(id)
            try stored.save(to: vault)
            objectWillChange.send()
        } catch {
            showError(String(format: L("warmup.templates.deleteFailed"), errorText(error)))
        }
    }

    /// Puts profiles into the warm-up queue with a choice of templates: each gets a plan of its own,
    /// for the country its proxy exits in. The choice is kept as each profile's plan when its turn
    /// comes (`startWarmUp`).
    func warmUp(_ ids: [UUID], with choice: WarmUpChoice) {
        guard let warmUps else { return }
        let templates = warmUpTemplates()
        let details = self.details
        warmUps.enqueue(ids) { id in
            choice.plan(countryCode: details[id]?.exitCountryCode, templates: templates) ?? WarmUpPlan()
        }
    }

    /// Stops the profile's warm-up; the profile keeps running.
    func stopWarmUp(_ id: UUID) {
        manager?.stopWarmUp(id)
    }

    /// Whether `password` is the master password (asked before saved passwords are shown).
    func verifyMasterPassword(_ password: String) async -> Bool {
        guard let vault = repository?.vault else { return false }
        return await Task.detached(priority: .userInitiated) { vault.verifyPassword(password) }.value
    }

    /// The sites a profile never saves passwords for ("Never for This Website").
    func neverSavedSites(for id: UUID) -> [String] {
        (try? repository?.loadConfiguration(id).passwordNeverSaveSites) ?? []
    }

    /// Removes a site from that list: the browser offers to save passwords there again.
    func removeNeverSavedSite(_ site: String, for id: UUID) throws {
        guard let repository else { return }
        var configuration = try repository.loadConfiguration(id)
        guard configuration.passwordNeverSaveSites.contains(site) else { return }
        configuration.passwordNeverSaveSites.removeAll { $0 == site }
        configuration.settingsModifiedAt = Date()
        try repository.saveConfiguration(configuration, for: id)
    }

    // MARK: Sync (optional)

    /// Where this device syncs to; device-local, stored encrypted in `settings.bin`.
    var syncTarget: DeviceSettings.SyncTarget? { deviceSettings.syncTarget }
    var lastSyncStatus: DeviceSettings.SyncStatus? {
        deviceSettings.syncStatus(registrationID: license.record.deviceID)
    }

    /// The open vault's ID — the one its header and the sync location name it by. Shown where this
    /// Mac syncs to a server of one's own, which lists no vaults: a Mac without a vault is asked
    /// for it to bring this one back (`RestoreModel.chooseServer`). Not a secret.
    var syncVaultID: UUID? { repository?.vault.vaultID }

    /// LOCAL-ONLY transport: a folder (NAS, external disk). Stored as a security-scoped
    /// bookmark so the App Sandbox grants access again after relaunch.
    func setSyncFolder(_ folder: URL) {
        do {
            let bookmark = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            try updateDeviceSettings { $0.syncTarget = .folder(bookmark: bookmark, path: folder.path) }
            // With sync a renewal carries the synced profiles' tokens, without it none: the license is told.
            refresh()
        } catch {
            showError(String(format: L("sync.error.rememberFolder"), errorText(error)))
        }
    }

    /// SERVER-READY transport: a server implementing docs/SYNC_SERVER_API.md (none is included).
    func setSyncServer(baseURL: String, token: String) {
        do {
            guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespaces)) else {
                throw CoreError.invalidConfiguration("not a URL")
            }
            try HTTPSyncTransport.validate(url)
            try HTTPSyncTransport.validateToken(token)
            try updateDeviceSettings { $0.syncTarget = .server(baseURL: url, token: token) }
            // With sync a renewal carries the synced profiles' tokens, without it none: the license is told.
            refresh()
        } catch {
            showError(errorText(error))
        }
    }

    /// Sync through the Lumen account (`AccountSync`): the account server, with this Mac's device token;
    /// nothing to type. Offered while this Mac is signed in (`accountSyncOffered`).
    func setSyncThroughAccount() {
        guard accountSyncOffered else { return }
        do {
            try updateDeviceSettings { $0.syncTarget = .account }
            // With sync a renewal carries the synced profiles' tokens, without it none: the license is told.
            refresh()
        } catch {
            showError(errorText(error))
        }
    }

    /// "Lumen account" is offered among the places to sync to: this Mac is signed in to an account
    /// (`AccountSync.isOffered`).
    var accountSyncOffered: Bool {
        license.isConfigured && AccountSync.isOffered(signedIn: license.record.isSignedIn, entitlement: license.state?.entitlement)
    }

    func clearSyncTarget() {
        do {
            try updateDeviceSettings { $0.syncTarget = nil }
            // With sync a renewal carries the synced profiles' tokens, without it none: the license is told.
            refresh()
        } catch {
            showError(errorText(error))
        }
    }

    /// Only allowed while no profile is running, because incoming changes replace files on disk.
    func syncNow() async {
        await runSync(resolve: syncTransport, renew: { [license] again in
            _ = await license.renewForSync(again: again)
        })
    }

    typealias ResolvedSync = (transport: SyncTransport, scopedFolder: URL?, destination: DeviceSettings.SyncTarget)

    // The local integration fixture supplies a disposable destination and renewal.
    // Real and simulated exchanges go through the same selection and retry checks.
    func runSync(resolve: (DeviceSettings.SyncTarget, UUID) throws -> ResolvedSync,
                 renew: (Bool) async -> Void) async {
        guard let repository, let manager, let target = deviceSettings.syncTarget, !isSyncing else { return }
        guard !manager.hasRunningProfiles else {
            showError(L("sync.error.profilesRunning"))
            return
        }
        // Through the account, a device the server holds back is not asked again before its time (§16.1).
        if target == .account, let held = lastSyncStatus?.heldUntil, held > Date() {
            showError(AccountSyncText.onHold(held))
            return
        }
        isWorking = true
        defer { isWorking = false }
        let selection = syncSelection
        runningSync = selection
        defer { runningSync = nil }
        func stillCurrent() -> Bool {
            self.repository === repository && self.syncSelection == selection
        }
        // A profile still starting or being encrypted reads and writes its synced cookies: after it.
        await manager.waitWhileBusy()
        guard stillCurrent() else { return }
        guard !manager.hasRunningProfiles else {
            showError(L("sync.error.profilesRunning"))
            return
        }
        // Through the account: after a renewal of this run reached the server, this Mac still signed
        // in (CONTRACT §16.1); `syncTransport` refuses before.
        if target == .account { await renew(false) }
        // Unlock, destination and open profiles may have changed across the awaits.
        guard stillCurrent() else { return }
        guard !manager.hasRunningProfiles else {
            showError(L("sync.error.profilesRunning"))
            return
        }
        let labels = repository.vault.root.appendingPathComponent("labels.bin")
        let initialLabels = BrowserCore.FileLock.stamp(of: labels)
        var scopedFolder: URL?
        defer {
            scopedFolder?.stopAccessingSecurityScopedResource()
            // A partial run can change local files even when its destination
            // is no longer selected. Refresh only the vault that ran it.
            if self.repository === repository {
                if BrowserCore.FileLock.stamp(of: labels) != initialLabels { loadTagColors(from: repository.vault) }
                refresh()
            }
        }
        let status: DeviceSettings.SyncStatus
        // Resolving a moved folder can renew its bookmark before the first await.
        // Bind the result to that exact destination, including failures after renewal.
        var resultTarget = target
        do {
            let (base, folder, resolved) = try resolve(target, repository.vault.vaultID)
            scopedFolder = folder
            resultTarget = resolved
            let transport: SyncTransport
            if target == .account {
                guard let server = base as? ServerGenerationTransport else {
                    throw CoreError.invalidConfiguration("Missing account sync transport")
                }
                transport = AccountExchange(server: server) { [weak self, weak repository] in
                    guard let self, let repository else { return false }
                    return self.repository === repository && self.syncSelection == selection
                }
            } else {
                transport = base
            }
            let report: SyncReport
            do {
                report = try await SyncEngine(repository: repository, transport: transport).sync()
            } catch {
                // The server's data changed under the run (§16.2): nothing more was written, and the
                // next run starts over from the list — this one, at once, once. Nothing is said.
                guard (error as? SyncServerRefusal)?.isGenerationChanged == true else { throw error }
                guard stillCurrent() else { return }
                report = try await SyncEngine(repository: repository, transport: transport).sync()
            }
            guard stillCurrent() else { return }
            // A profile deleted on another device: nothing of it is deleted here. Its folder stays
            // for the person to bring back or remove (R3); WebKit's store of it outside the vault —
            // there only if sealing it failed at the unlock — stays as well. Profile data goes only
            // by the person's own Delete (`ProfileManager.deleteBecauseThePersonAsked`).
            for copy in report.unreadable {
                showError(Self.unreadableCopyText(copy, name: (try? repository.summary(for: copy.profileID))?.name))
            }
            // Settings put back from a backup, older than the server's (R2), and versions to go
            // through (R4): said, by the profile's name.
            func name(_ id: UUID) -> String { (try? repository.summary(for: id))?.name ?? id.uuidString }
            for id in report.restoredSettings { showError(String(format: L("sync.versions.restored"), name(id))) }
            for id in report.settingsVersionsToReview {
                showError(String(format: L("sync.versions.review"), name(id), repository.keptSettings(for: id).count))
            }
            // Objects the server refused for the plan's space or their size wait; the rest synced (§16.1).
            if !report.deferredOverQuota.isEmpty { showError(L("sync.account.overQuota")) }
            if !report.deferredTooLarge.isEmpty {
                Logger(subsystem: "PrivacyBrowser", category: "Sync")
                    .notice("Sync: \(report.deferredTooLarge.count, privacy: .public) object(s) larger than the server takes, deferred")
                for text in Self.tooLargeTexts(report, name: name) { showError(text) }
            }
            status = DeviceSettings.SyncStatus(report: report)
        } catch {
            guard stillCurrent() else {
                // A pause belongs to the connection even if its destination is
                // temporarily hidden. Never carry a late pause across a reconnect.
                if target == .account, self.repository === repository,
                   selection.connection == license.syncConnectionID,
                   case .onHold(let until?) = AccountSync.outcome(of: error), until > Date() {
                    let hold = DeviceSettings.SyncStatus(error: AccountSyncText.onHold(until), heldUntil: until)
                    do {
                        try updateDeviceSettings { $0.rememberAccountHold(hold, registrationID: license.record.deviceID) }
                    } catch {
                        deviceSettings.rememberAccountHold(hold, registrationID: license.record.deviceID)
                        showError(String(format: L("sync.status.saveFailed"), errorText(error)))
                    }
                }
                return
            }
            guard let failure = await syncFailure(error, target: resultTarget, renew: renew, stillCurrent: stillCurrent) else { return }
            status = failure
        }
        if stillCurrent() {
            do {
                try updateDeviceSettings { $0.recordSync(status, for: resultTarget, registrationID: license.record.deviceID) }
            } catch {
                // Show the actual result even when this Mac cannot persist its history.
                deviceSettings.recordSync(status, for: resultTarget, registrationID: license.record.deviceID)
                showError(String(format: L("sync.status.saveFailed"), errorText(error)))
            }
        }
    }

    /// What is said of the objects the server refused for their size (`SyncReport.tooLargeByProfile`):
    /// the profiles whose settings wait, by name, and why — the camera's image and video are kept in
    /// them (the editor keeps the two under `CameraSubstitution.maxMediaBytes` now; a profile saved
    /// before may hold more), and what to do; any other file of a profile, by its name; and anything
    /// else (the index, the tags' colours) as before.
    static func tooLargeTexts(_ report: SyncReport, name: (UUID) -> String) -> [String] {
        let byProfile = report.tooLargeByProfile
        var texts: [String] = []
        let settings = byProfile.filter { $0.files.contains("config.bin") }.map { String(format: L("sync.tooLarge.name"), name($0.profileID)) }
        if !settings.isEmpty {
            var listed = settings.prefix(5).joined(separator: ", ")
            if settings.count > 5 { listed += " " + String(format: L("sync.tooLarge.more"), settings.count - 5) }
            texts.append(String(format: L("sync.tooLarge.settings"), listed, CameraSubstitution.maxMediaBytes / (1024 * 1024)))
        }
        for entry in byProfile {
            let others = entry.files.filter { $0 != "config.bin" }
            if !others.isEmpty { texts.append(String(format: L("sync.tooLarge.files"), others.joined(separator: ", "), name(entry.profileID))) }
        }
        if byProfile.reduce(0, { $0 + $1.files.count }) < report.deferredTooLarge.count { texts.append(L("sync.account.tooLarge")) }
        return texts
    }

    /// A sync that failed: said, and its status to keep. Through the
    /// account the server's refusals are states, each in its own words (CONTRACT §16.1); nothing on this
    /// Mac is changed by any of them.
    private func syncFailure(_ error: Error, target: DeviceSettings.SyncTarget,
                             renew: (Bool) async -> Void, stillCurrent: () -> Bool) async -> DeviceSettings.SyncStatus? {
        guard target == .account else {
            let message = errorText(error)
            showError(String(format: L("sync.error.failed"), message))
            return DeviceSettings.SyncStatus(error: message)
        }
        let outcome = AccountSync.outcome(of: error)
        switch outcome {
        case .generationChanged:
            // Both attempts saw the destination change. Offer a fresh comparison.
            return DeviceSettings.SyncStatus(error: L("sync.status.changedAgain"))
        case .unauthorized:
            // The token is no longer the server's: the renewal says why — `device_revoked` signs this
            // Mac out (§9.4), and the status says so.
            await renew(true)
            guard stillCurrent() else { return nil }
        case .onHold(let until):
            let text = AccountSyncText.onHold(until)
            showError(text)
            return DeviceSettings.SyncStatus(error: text, heldUntil: until)
        default:
            break
        }
        let message = AccountSyncText.text(outcome, error: error, signedIn: license.record.isSignedIn)
        showError(String(format: L("sync.error.failed"), message))
        return DeviceSettings.SyncStatus(error: message)
    }

    // MARK: Scenarios

    /// `scenarios.bin` as it is. One that does not open is kept and said once; the next save moves
    /// it aside as `scenarios.bin.unreadable`, never over it. A newer version's is said, and nothing
    /// is written over it.
    private func loadScenarios(from vault: UnlockedVault) {
        do {
            scenarios = try ScenarioLibrary.load(from: vault)
            scenariosRefused = false
            scenariosUnread = false
        } catch {
            scenarios = ScenarioLibrary()
            scenariosUnread = true
            if case CoreError.newerFormat = error {
                scenariosRefused = true
                showError(errorText(error))
            } else {
                Logger(subsystem: "PrivacyBrowser", category: "Vault")
                    .error("scenarios.bin could not be read: \(error.logKind, privacy: .public); kept, moved aside at the next save")
                showError(L("scenarios.unreadable"))
            }
        }
    }

    /// Saves `scenario` (added, or its edit), or removes it with `remove`. False when it was not written.
    @discardableResult
    func saveScenario(_ scenario: Scenario, remove: Bool = false) -> Bool {
        guard let repository else { return false }
        guard !scenariosRefused else {
            showError(L("scenarios.newer"))
            return false
        }
        var next = scenarios
        if remove { next.remove(scenario.id) } else { next.put(scenario) }
        do {
            try next.save(to: repository.vault)
            scenarios = next
            return true
        } catch {
            showError(errorText(error))
            return false
        }
    }

    /// Whether this plan has scenario automation.
    var allowsAutomation: Bool { license.allowsAutomation }

    /// Whether this plan has camera substitution (docs/CAMERA.md): the editor shows the camera
    /// settings only then, and a profile's camera is applied only then.
    var allowsCamera: Bool { license.allowsCamera }

    /// The last run of a scenario on profile `id`, if any.
    func scenarioRun(of id: UUID) -> ProfileManager.ScenarioRunState? { manager?.scenarioRuns[id] }

    /// Runs `scenario` on profile `id`, starting the profile first when it is not running. False
    /// when the plan has no automation, the profile did not start, or a run of it is going.
    /// `inBackground`: a schedule's run, which must not take the keyboard from what the person is
    /// doing (`SafariChromeHost.openScenarioPage`). The run's `params` are the profile's own
    /// values (`scenarioValues`) that the scenario's text names — none it reads otherwise: the same
    /// scenario on another profile has that one's.
    func runScenario(_ scenario: Scenario, on id: UUID, inBackground: Bool = false, runID: UUID = UUID()) async -> Bool {
        guard license.allowsAutomation, manager != nil else { return false }
        // A stopped profile is started without a window of its own: the run opens the one it acts
        // in. With the profile's as well there were two, one of them empty (the owner, 10 November).
        if !isRunning(id) { await launch(id, openingWindow: false) }
        guard let manager, isRunning(id) else { return false }
        return manager.runScenario(id, name: scenario.name, source: scenario.source,
                                   parametersJSON: scenarioValues.parametersJSON(for: id, readBy: scenario.source), runID: runID,
                                   inBackground: inBackground)
    }

    // MARK: A profile's values for scenarios

    /// `scenario-values.bin` as it is. One that does not open is kept and said once; a save moves
    /// it aside as `scenario-values.bin.unreadable`, never over it. A newer version's is said, and
    /// nothing is written over it.
    private func loadScenarioValues(from vault: UnlockedVault) {
        do {
            scenarioValues = try ScenarioValues.load(from: vault)
            scenarioValuesRefused = false
        } catch {
            scenarioValues = ScenarioValues()
            if case CoreError.newerFormat = error {
                scenarioValuesRefused = true
                showError(errorText(error))
            } else {
                Logger(subsystem: "PrivacyBrowser", category: "Vault")
                    .error("scenario-values.bin could not be read: \(error.logKind, privacy: .public); kept, moved aside at the next save")
                showError(L("scenarios.values.unreadable"))
            }
        }
    }

    /// Puts `values` in place of profile `id`'s own. False when they were not written.
    @discardableResult
    func saveScenarioValues(_ values: [ScenarioValues.Value], for id: UUID) -> Bool {
        guard let repository else { return false }
        guard !scenarioValuesRefused else {
            showError(L("scenarios.values.newer"))
            return false
        }
        var next = scenarioValues
        next.set(values, for: id)
        guard next != scenarioValues else { return true }
        do {
            try next.save(to: repository.vault)
            scenarioValues = next
            return true
        } catch {
            showError(errorText(error))
            return false
        }
    }

    /// A profile the person deleted takes its values with it: a password kept for a profile that
    /// is gone is of no use to anyone but a thief. Only when the list was read and says the
    /// profile is gone (a deletion that failed keeps them).
    private func forgetScenarioValues(ofDeleted id: UUID) {
        guard let repository, repository.indexState == .read, !profiles.contains(where: { $0.id == id }),
              !scenarioValuesRefused, !scenarioValues.values(of: id).isEmpty else { return }
        var next = scenarioValues
        next.set([], for: id)
        do {
            try next.save(to: repository.vault)
            scenarioValues = next
        } catch {
            Logger(subsystem: "PrivacyBrowser", category: "Vault")
                .error("scenario-values.bin could not be written: \(error.logKind, privacy: .public)")
        }
    }

    func stopScenario(on id: UUID) {
        manager?.stopScenario(id)
    }

    // MARK: Recording a scenario

    /// The profile a scenario is being recorded in, and what has been recorded so far.
    private var stoppingRecording = false
    @Published private(set) var recordingProfile: UUID?
    @Published private(set) var recorded = ScenarioRecording()
    /// The scenario the recording is for: its steps go there when it ends, whichever scenario the
    /// editor shows by then — its window may have been closed and opened again meanwhile.
    @Published private(set) var recordingScenario: UUID?

    /// Begins recording what the person does in profile `id`'s window, for `scenario`, starting
    /// the profile first when it is not running. False when the plan has no automation, a
    /// recording is going already, or the profile did not start.
    func startRecording(on id: UUID, for scenario: UUID? = nil) async -> Bool {
        guard license.allowsAutomation, manager != nil, recordingProfile == nil, !stoppingRecording else { return false }
        if !isRunning(id) { await launch(id) }
        guard let manager, isRunning(id) else { return false }
        recorded = ScenarioRecording()
        manager.onRecorded = { [weak self] profile, event in
            guard let self, self.recordingProfile == profile else { return }
            switch event {
            case let .loaded(address): _ = self.recorded.loaded(address)
            case let .acted(step): _ = self.recorded.acted(step)
            }
        }
        // Set before the recording begins: a profile run in this process says its first page —
        // the one in front — as it begins, and what is said of another profile is dropped above.
        recordingProfile = id
        recordingScenario = scenario
        guard manager.startRecording(id) else {
            recordingProfile = nil
            recordingScenario = nil
            return false
        }
        return true
    }

    /// Ends the recording; its steps are the caller's to put into the scenario it was for
    /// (`recordingScenario`, read before this).
    @discardableResult
    func stopRecording() async -> [RecordedStep] {
        guard !stoppingRecording, let id = recordingProfile else { return [] }
        stoppingRecording = true
        defer { stoppingRecording = false }
        await manager?.stopRecording(id)
        guard recordingProfile == id else { return [] }
        recordingProfile = nil
        recordingScenario = nil
        return recorded.steps
    }

    // MARK: By the clock

    /// This Mac's schedules (`ScenarioScheduleCoordinator` runs them).
    @Published private(set) var scenarioSchedules = ScenarioSchedules()
    /// Their file is a newer version's or does not open: none is shown and none can be saved.
    @Published private(set) var scenarioSchedulesRefused = false
    private var scheduleCoordinator: ScenarioScheduleCoordinator?

    /// Adds, changes or removes a schedule. False when it could not be written.
    @discardableResult
    func saveSchedule(_ schedule: ScenarioSchedule, remove: Bool = false) -> Bool {
        guard let scheduleCoordinator, scheduleCoordinator.save(schedule, remove: remove) else {
            showError(L("schedule.error.save"))
            return false
        }
        return true
    }

    // MARK: Tags' colours

    /// `labels.bin` as it is. One that does not open is kept as it is and said once; the next
    /// choice of a colour moves it aside as `labels.bin.unreadable` (`TagColors.edit`), never over
    /// it. A newer version's is said, and no choice is written over it.
    private func loadTagColors(from vault: UnlockedVault) {
        do {
            tagColors = try TagColors.load(from: vault)
            tagColorsRefused = false
        } catch {
            tagColors = TagColors()
            if case CoreError.newerFormat = error {
                tagColorsRefused = true
                showError(errorText(error))
            } else {
                Logger(subsystem: "PrivacyBrowser", category: "Vault")
                    .error("labels.bin could not be read: \(error.logKind, privacy: .public); kept, moved aside at the next choice")
                showError(L("tags.colors.unreadable"))
            }
        }
    }

    var pendingTagRename: ProfileTagRename? { try? deviceSettings.pendingTagRename() }

    func tagMembers(_ tag: String) -> Set<UUID> {
        Set(details.compactMap { ProfileTags.contains($0.value.tags, tag) ? $0.key : nil })
    }

    private func renameInventory(_ repository: ProfileRepository) throws -> [UUID: [String]] {
        try refuseWhileTheIndexIsUnreadable(repository)
        guard !deviceSettingsUnreadable else { throw ProfileTagRename.Issue.unavailable }
        refresh()
        guard profiles.count == details.count else { throw ProfileTagRename.Issue.unavailable }
        return details.mapValues(\.tags)
    }

    func beginTagRename(_ source: String, to target: String, expected: Set<UUID>) throws {
        guard let repository, canChangeTags, tagProgress == nil else { throw DraftProblem(L("tags.batch.busy")) }
        guard !isSyncing else { throw DraftProblem(L("tags.rename.sync")) }
        let tags = try renameInventory(repository)
        let request = try ProfileTagRename(source: source, target: target, profiles: profiles, tags: tags,
                                           settings: deviceSettings, colors: TagColors.load(from: repository.vault))
        guard Set(request.ids) == expected else { throw ProfileTagRename.Issue.changed }
        try updateDeviceSettings { try $0.beginTagRename(request) }
        tagBatch = nil
        resumeTagRename()
    }

    func forgetTagRename(_ id: UUID) {
        guard tagProgress == nil, canChangeTags else { return }
        do { try updateDeviceSettings { try $0.forgetTagRename(id) } }
        catch { showError(tagRenameError(error)) }
    }

    func resumeTagRename() {
        guard let request = pendingTagRename, tagProgress == nil, canChangeTags else { return }
        guard !isSyncing else { showError(L("tags.rename.sync")); return }
        let ids = request.ids
        var progress = TagProgress(total: ids.count)
        tagProgress = progress
        Task { @MainActor in
            guard let repository, tagProgress?.run == progress.run else { return }
            defer {
                if tagProgress?.run == progress.run {
                    tagProgress = nil
                    loadTagColors(from: repository.vault)
                    refresh()
                }
            }
            do {
                var deadline = ContinuousClock.now.advanced(by: .milliseconds(18))
                for id in ids {
                    guard tagProgress?.run == progress.run, canChangeTags else { return }
                    guard !isSyncing else { throw DraftProblem(L("tags.rename.sync")) }
                    try request.apply(id, in: repository)
                    progress.done += 1
                    if ContinuousClock.now >= deadline && progress.done < ids.count {
                        tagProgress = progress
                        try await Task.sleep(for: .milliseconds(1))
                        deadline = ContinuousClock.now.advanced(by: .milliseconds(18))
                    }
                }
                let tags = try renameInventory(repository)
                try updateDeviceSettings { try request.finish(tags: tags, settings: &$0, vault: repository.vault) }
                savedFilters = try deviceSettings.savedFilters()
                renamedTag = RenamedTag(id: request.id, source: request.source, target: request.target)
            } catch {
                if tagProgress?.run == progress.run { showError(tagRenameError(error)) }
            }
        }
    }

    func tagRenameError(_ error: Error) -> String {
        guard let issue = error as? ProfileTagRename.Issue else { return errorText(error) }
        switch issue {
        case .invalid: return L("tags.rename.invalid")
        case .occupied: return L("tags.rename.occupied")
        case .changed: return L("tags.rename.changed")
        case .unavailable: return L("tags.rename.unavailable")
        }
    }

    /// Gives `tag` a colour of the palette, or takes its colour away (nil), for the whole vault.
    func setTagColor(_ color: Int?, for tag: String) {
        guard let repository else { return }
        guard !tagColorsRefused else {
            showError(L("tags.colors.newer"))
            return
        }
        do {
            tagColors = try TagColors.edit(color, for: tag, in: repository.vault)
        } catch is TagColors.EditConflict {
            loadTagColors(from: repository.vault)
            showError(L("tags.colors.changed"))
        } catch {
            showError(errorText(error))
        }
    }

    /// A profile file that did not open on this Mac, as a sync left it (`SyncReport.unreadable`):
    /// the server's copy taken and this one kept beside it, or nothing there to take.
    static func unreadableCopyText(_ copy: SyncReport.UnreadableCopy, name: String?) -> String {
        let profile = name ?? copy.profileID.uuidString
        let path = "profiles/\(copy.profileID.uuidString)/\(copy.file)"
        let settings = copy.file == "config.bin"
        if let kept = copy.keptAs {
            return settings ? String(format: L("sync.unreadable.settings.taken"), profile, kept)
                : String(format: L("sync.unreadable.file.taken"), profile, copy.file, kept)
        }
        return settings ? String(format: L("sync.unreadable.settings.none"), profile, path)
            : String(format: L("sync.unreadable.file.none"), profile, copy.file, path)
    }

    /// The sync location's transport, and the folder whose security scope it opened (to be closed
    /// once done).
    private func syncTransport(for target: DeviceSettings.SyncTarget, vaultID: UUID) throws
        -> ResolvedSync {
        switch target {
        case let .folder(bookmark, _):
            var stale = false
            let folder = try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &stale)
            let scoped = folder.startAccessingSecurityScopedResource() ? folder : nil
            var destination = target
            if stale, deviceSettings.syncTarget == target, repository?.vault.vaultID == vaultID {
                do {
                    let renewed = try folder.bookmarkData(options: .withSecurityScope,
                                                          includingResourceValuesForKeys: nil, relativeTo: nil)
                    try updateDeviceSettings(renewingFolder: true) { $0.renewFolderBookmark(for: target, bookmark: renewed, path: folder.path) }
                    destination = .folder(bookmark: renewed, path: folder.path)
                } catch {
                    // The resolved directory is usable for this run. Retry renewal next time.
                    showError(String(format: L("sync.error.rememberFolder"), errorText(error)))
                }
            }
            return (LocalDirectorySyncTransport(directory: folder), scoped, destination)
        case let .server(baseURL, token):
            return (try HTTPSyncTransport(configuration: .init(baseURL: baseURL, vaultID: vaultID, bearerToken: token)), nil, target)
        case .account:
            // The account server and this Mac's device token (CONTRACT §16.1), once a renewal of this
            // run reached the server with this Mac signed in. A development build's own server on this
            // Mac may be plain HTTP, as its license's is (`AccountConfiguration`).
            guard let configuration = license.configuration, let token = license.record.deviceToken, !token.isEmpty else {
                throw AccountSyncUnavailable(reason: .notSignedIn)
            }
            guard license.renewedForSync else { throw AccountSyncUnavailable(reason: .notChecked) }
            return (try AccountSync.transport(server: configuration.serverURL, deviceToken: token, vaultID: vaultID,
                                              allowInsecureLocalhost: configuration.source == .environment,
                                              session: AccountSyncText.session, listCache: accountListCache), nil, target)
        }
    }

    #if DEBUG
    /// A second synthetic directory in the SettingsCheck process uses the same
    /// registered Mac and the ordinary account transport.
    func localReviewTransport() throws -> SyncTransport {
        guard Bundle.main.bundleIdentifier == "io.lumenbrowser.SettingsCheck",
              license.configuration?.serverURL.host == "127.0.0.1", let repository else {
            throw AccountSyncUnavailable(reason: .notSignedIn)
        }
        return try syncTransport(for: .account, vaultID: repository.vault.vaultID).transport
    }
    #endif

    // MARK: Automation API (optional)

    /// Whether the local automation API listens, and where (`AutomationServer`).
    @Published private(set) var automationState: AutomationServer.State = .stopped
    private var automationServer: AutomationServer?

    /// The API's settings: off, with a token of its own, until set (`ensureAutomationSettings`).
    var automationSettings: AutomationSettings? { deviceSettings.automation }

    /// Makes and saves the API's settings (off, a new token) the first time they are shown, so
    /// that the token shown is the one kept.
    func ensureAutomationSettings() {
        guard deviceSettings.automation == nil else { return }
        try? updateDeviceSettings { $0.automation = AutomationSettings() }
    }

    func setAutomation(enabled: Bool, port: Int) {
        var settings = deviceSettings.automation ?? AutomationSettings()
        settings.isEnabled = enabled
        settings.port = port
        saveAutomation(settings)
    }

    /// What a profile's inspector says of WebDriver: the address a client (Selenium) is given for
    /// it while the API listens, else what stands in the way. Nil in a build without the API.
    func webDriverInfo(for id: UUID) -> InspectorInfo.WebDriver? {
        guard AutomationServer.isAvailable else { return nil }
        guard allowsAutomation else { return .notInPlan }
        switch automationState {
        case let .listening(port):
            guard let token = automationSettings?.token else { return .apiOff }
            return .address(WebDriverRoute.address(port: port, masterToken: token, profile: id))
        // On, but it does not listen (its port is taken, say): not "turn the API on".
        case .failed: return .apiFailed
        case .stopped: return .apiOff
        }
    }

    /// The API listens and the plan has it: every profile has a WebDriver address (`webDriverInfo`).
    var webDriverReady: Bool {
        guard AutomationServer.isAvailable, allowsAutomation, automationSettings?.token != nil else { return false }
        if case .listening = automationState { return true }
        return false
    }

    /// A new token: scripts holding the old one are refused from now on.
    func renewAutomationToken() {
        var settings = deviceSettings.automation ?? AutomationSettings()
        settings.token = AutomationSettings.newToken()
        saveAutomation(settings)
    }

    private func saveAutomation(_ settings: AutomationSettings) {
        do {
            try updateDeviceSettings { $0.automation = settings }
        } catch {
            showError(String(format: L("automation.error.save"), errorText(error)))
            return
        }
        restartAutomation()
    }

    /// Listens with the saved settings when the API is on (and the vault unlocked), else not.
    private func restartAutomation() {
        // The listener goes, and with it the WebDriver sessions it knew: their windows are closed
        // and the profiles they started are stopped, since no client can reach them any more.
        if let sessions = automationServer?.webDriver {
            Task { @MainActor in await sessions.endAll() }
        }
        automationServer?.stop()
        automationServer = nil
        guard let settings = deviceSettings.automation, settings.isEnabled, let manager, let repository else {
            automationState = .stopped
            return
        }
        let handler = AutomationHandler(manager: manager, repository: repository)
        let server = AutomationServer(settings: settings, handler: handler)
        handler.allowsAutomation = { [weak self, weak server] in
            guard let self, let server, self.automationServer === server, case .listening = server.state,
                  self.lockTask == nil else { return false }
            return self.license.allowsAutomation
        }
        handler.waitForSync = { [weak self, weak handler] in
            while self?.isSyncing == true, handler?.allowsAutomation() == true {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        handler.onChange = { [weak self] in self?.refresh() }
        handler.createProfile = { [weak self] name, configuration in
            guard let self, self.repository != nil else { return nil }
            return try self.createProfile(name: name, configuration: configuration)
        }
        handler.savedScenario = { [weak self] name in
            let matching = self?.scenarios.scenarios.filter { $0.name == name } ?? []
            return matching.count == 1 ? matching[0] : nil
        }
        // A saved scenario run through the API has the profile's own values that it names, under the request's.
        handler.profileParameters = { [weak self] id, scenario, given in
            self?.scenarioValues.parametersJSON(for: id, readBy: scenario.source, over: given) ?? given
        }
        // WebDriver, on the same listener: a session starts a profile as the API's start does.
        let webDriver = WebDriverService(manager: manager, repository: repository)
        webDriver.allowsAutomation = handler.allowsAutomation
        webDriver.onChange = { [weak self] in self?.refresh() }
        webDriver.launch = { [weak handler, weak manager] id in
            guard let handler, let manager else { return "the vault is locked" }
            await handler.waitForSync()
            guard handler.allowsAutomation() else { return "automation access has ended" }
            do {
                // Without a window of its own: the session opens the one it acts in.
                try await manager.launch(id, openingWindow: false)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        webDriver.stop = { [weak self] id in await self?.stop(id) }
        handler.hasWebDriverSession = { [weak webDriver] id in webDriver?.hasSession(id) ?? false }
        server.webDriver = webDriver
        server.onStateChange = { [weak self] state in self?.automationState = state }
        automationServer = server
        server.start()
    }

    private func updateDeviceSettings(renewingFolder: Bool = false, _ change: (inout DeviceSettings) throws -> Void) throws {
        guard let vault = repository?.vault else { return }
        var updated = deviceSettings
        try change(&updated)
        if deviceSettingsUnreadable {
            // Kept beside, not written over (`deviceSettingsUnreadable`).
            try DeviceSettings.moveUnreadableAside(in: vault)
            deviceSettingsUnreadable = false
        }
        try updated.save(to: vault)
        if !renewingFolder && updated.syncTarget != deviceSettings.syncTarget { syncVisit = UUID() }
        deviceSettings = updated
    }

    // MARK: Updates (docs/UPDATES.md)

    /// Once, when the app's window first appears — never in the self-test, the snapshots or a
    /// profile's own process: the updater of a build with a feed, its automatic checks when they
    /// are on, and what became of the last update — the new version's welcome, or, when it was not
    /// installed, why, in the interface's words (`UpdateOutcome.kind`), never the installer's.
    func startUpdates() {
        guard !updatesStarted else { return }
        updatesStarted = true
        guard let configuration = AppUpdater.Configuration.main() else { return }
        let updater = AppUpdater(configuration: configuration)
        self.updater = updater
        // @Published emits before the value changes: the state itself is what is read.
        updaterObservation = updater.$state.sink { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                // While a check runs, what was offered stays.
                if case .checking = state { return }
                let offer = self.offer(for: state)
                if self.updateOffer != offer { self.updateOffer = offer }
                let pending = self.offer(for: state, putAway: nil)
                if self.pendingUpdate != pending { self.pendingUpdate = pending }
                self.offerUpdateWindow(for: state)
            }
        }
        phaseObservation = $phase.sink { [weak self] phase in
            guard phase == .unlocked else { return }
            Task { @MainActor in
                guard let self, let item = self.updateToOffer else { return }
                self.updateToOffer = nil
                if let state = self.updater?.state, state.item == item { self.offerUpdateWindow(for: state) }
            }
        }
        updater.start()
        let log = Logger(subsystem: "PrivacyBrowser", category: "Updates")
        switch updater.notice {
        case .outcome(let outcome)?:
            log.notice("Last update: \(outcome.result.rawValue, privacy: .public) (\(outcome.kind.rawValue, privacy: .public)): \(outcome.detail, privacy: .private)")
            if outcome.result == .installed {
                // Over the lock screen, once the launch screen (if any) has gone; without the keyboard.
                let installed = InstalledUpdate(version: outcome.version, notes: updater.installedItem?.notes ?? "")
                Task { @MainActor [weak self] in
                    while let self, self.welcome != nil, !self.welcomeFinished { try? await Task.sleep(nanoseconds: 200_000_000) }
                    self?.showUpdateWindow(.installed(installed), focus: false)
                }
            } else {
                showUpdateWindow(.failed(outcome.kind, version: outcome.version), focus: false)
            }
        case .deferred(.gate)?:
            showUpdateWindow(.notice(UpdateNoticeText.deferred("")), focus: false)
        case .deferred(.insufficientSpace)?:
            showUpdateWindow(.notice(L("updates.notice.insufficientSpace")), focus: false)
        case .deferred(.installer)?:
            showUpdateWindow(.notice(L("updates.notice.installerDidNotStart")), focus: false)
        case nil:
            break
        }
    }

    /// The check at the end of the quit under way, with what that quit had to kill.
    private func updateGate(forcedExitsBefore: Int?) -> UpdateGate.Verdict {
        UpdateGate.check(vaultRoot: root, hasActivity: hasActivity,
                         forcedExits: ProfileProcess.forcedExits - (forcedExitsBefore ?? ProfileProcess.forcedExits))
    }

    /// At the end of a quit that sealed every profile (`QuitCoordinator`): the gate, then the
    /// installer — whose window shows the install, and which opens the new version. Whatever stops
    /// it is said at the next launch; the app quits either way.
    func installUpdateAtQuit() async {
        guard let updater, updater.isReady else { return }
        switch await updater.installAtQuit(gate: updateGate(forcedExitsBefore: forcedExitsBeforeQuit)) {
        case .started, .nothingReady: break
        case .refused(let reasons): updater.rememberNotInstalled(.gate, reasons: reasons.joined(separator: "; "))
        case .blocked: break // the Updates sheet says where the app has to be
        case .insufficientSpace: updater.rememberNotInstalled(.insufficientSpace, reasons: "")
        case .failed(let reason): updater.rememberNotInstalled(.installer, reasons: reason)
        }
    }

    /// The quit path, asked for here — every profile stopped and sealed (the vault locked) — then
    /// the gate, and the installer, which restarts Lumen. The update's window shows "Checking" the
    /// while; the installer's own window, in the same place, takes over. If the gate does not pass,
    /// the app does not quit: it stays locked, says why in the window, and keeps the update.
    func installUpdateNow() async {
        guard let updater, updater.isReady, !isInstallingUpdate, case .ready(let item) = updater.state else { return }
        isInstallingUpdate = true
        defer { isInstallingUpdate = false }
        if updateProgress == nil { updateProgress = UpdateProgressModel(version: item.version, stage: .step(.checking)) }
        updateProgress?.cancel = nil
        updateProgress?.stage = .step(.checking)
        showUpdateWindow(.installing, focus: true)
        let before = ProfileProcess.forcedExits
        await lock(forQuit: true)
        let log = Logger(subsystem: "PrivacyBrowser", category: "Updates")
        switch await updater.installAtQuit(gate: updateGate(forcedExitsBefore: before)) {
        case .started:
            NSApp.terminate(nil)
        case .refused(let reasons):
            log.notice("Install Now: the quit's gate did not pass: \(reasons.joined(separator: "; "), privacy: .private)")
            updateProgress = nil
            showUpdateWindow(.notice(L("updates.now.notStopped")), focus: true)
        case .blocked:
            updateProgress = nil
            showUpdateWindow(.updater, focus: true)
        case .insufficientSpace:
            updateProgress = nil
            showUpdateWindow(.notice(L("updates.notice.insufficientSpace")), focus: true)
        case .failed(let reason):
            log.error("Install Now: the installer did not start: \(reason, privacy: .private)")
            updateProgress = nil
            showUpdateWindow(.notice(L("updates.now.installerDidNotStart")), focus: true)
        case .nothingReady:
            updateProgress = nil
            showUpdateWindow(.updater, focus: true)
        }
    }

    /// "Update and Restart": the download, with its bar, if the release is not here yet — Cancel
    /// stops it —, then `installUpdateNow`. The person does nothing more: Lumen quits, the
    /// installer swaps it and opens the new version.
    func updateAndRestart() async {
        guard let updater, !isInstallingUpdate, let item = updater.state.item else { return }
        let progress = UpdateProgressModel(version: item.version,
                                           stage: .downloading(fraction: nil, detail: L("updates.progress.estimating")),
                                           cancel: { [weak updater] in updater?.cancelDownload() })
        updateProgress = progress
        showUpdateWindow(.installing, focus: true)
        let ticker = Task { @MainActor [weak updater] in
            while !Task.isCancelled {
                if let shown = updater?.downloadProgress {
                    progress.stage = shown.phase == .checking ? .step(.checking)
                        : .downloading(fraction: shown.fraction, detail: Self.downloadText(shown))
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        if case .available = updater.state {
            await updater.download()
        } else {
            while case .downloading = updater.state { try? await Task.sleep(nanoseconds: 200_000_000) }
        }
        ticker.cancel()
        guard case .ready = updater.state else {
            // Cancelled, or failed: the window says what the updater has (found again, or the failure with Try Again).
            updateProgress = nil
            if updateWindowMode == .installing { updateWindowMode = .updater }
            updateWindow.update(closable: true, floating: false)
            return
        }
        await installUpdateNow()
    }

    static func downloadText(_ progress: UpdateDownloadProgress) -> String {
        let size = { (bytes: Int64) in bytes.formatted(.byteCount(style: .file).locale(Localization.locale)) }
        let amount = String(format: L("updates.progress.downloaded"), size(progress.received), size(progress.total))
        switch progress.phase {
        case .checking: return L("updates.progress.checking")
        case .retrying: return amount + " · " + L("updates.progress.retrying")
        case .stalled: return amount + " · " + L("updates.progress.waiting")
        case .downloading: break
        }
        guard let speed = progress.bytesPerSecond, let left = progress.remaining else {
            return progress.received == progress.total ? amount : amount + " · " + L("updates.progress.estimating")
        }
        let rate = String(format: L("updates.progress.speed"), size(max(1, Int64(speed.rounded()))))
        let rounded = left < 60 ? max(5, (left / 5).rounded(.up) * 5) : (left / 60).rounded(.up) * 60
        let time = Duration.seconds(rounded).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(Localization.locale))
        return amount + " · " + rate + " · " + String(format: L("updates.progress.remaining"), time)
    }

    /// The app menu's Check for Updates…, and the palette's: the update's window, a check in it.
    func checkForUpdatesInWindow() {
        showUpdateWindow(.updater, focus: true)
        Task { await updater?.checkNow() }
    }

    /// Opens the update's window at `mode`. `focus`: brought to the front with the keyboard; else
    /// shown without taking it — from the lock screen's password field, say.
    func showUpdateWindow(_ mode: UpdateWindowMode, focus: Bool) {
        updateWindowMode = mode
        updateWindow.show(model: self, focus: focus)
        updateWindow.update(closable: mode != .installing, floating: mode == .installing)
    }

    /// "Later", "Close": the window goes; a release put away is not offered by itself again in this run.
    func closeUpdateWindow(later: Bool = false) {
        if later { updateOfferSeen() }
        updateWindow.close()
        updateWindowMode = nil
    }

    /// The window closed by its own button.
    func updateWindowClosed() {
        if updateWindowMode != .installing { updateWindowMode = nil }
    }

    /// A release found: the update's window opens by itself, once a run for it — when it is
    /// downloaded (or, "only tell me", found), the person not told already, nothing else in the
    /// window, and the vault open (else at the unlock).
    private func offerUpdateWindow(for state: UpdateState) {
        let item: AppcastItem
        switch state {
        case .ready(let ready): item = ready
        case .available(let found) where updater?.installPolicy == .notifyOnly: item = found
        default: return
        }
        guard updateWindowOpenedFor != item.version, updateOfferPutAway != item.version, updateWindowMode == nil else { return }
        guard phase == .unlocked else {
            updateToOffer = item
            return
        }
        updateWindowOpenedFor = item.version
        showUpdateWindow(.updater, focus: false)
    }

    /// What a quit would stop now, one line per profile, for Install Now's confirmation.
    func updateStopsList() -> [String] {
        guard let manager else { return [] }
        let names = Dictionary(profiles.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return manager.activity().map { entry in
            let name = names[entry.id] ?? entry.id.uuidString
            switch entry.activity {
            case .window(ownProcess: true): return String(format: L("updates.stops.ownProcess"), name)
            case .window(ownProcess: false): return String(format: L("updates.stops.window"), name)
            case .warmUpOnly: return String(format: L("updates.stops.warmUp"), name)
            case .busy: return String(format: L("updates.stops.busy"), name)
            }
        }.sorted()
    }

    // MARK: Helpers

    /// Shows `message` in the error alert. What arrives while it is up is shown with it (a launch
    /// can report several things at once: an exit-IP change, a new time zone, a language note),
    /// not instead of it; a message already shown is not repeated, and the latest few are kept.
    /// `title`: what happened, as the alert's title (`errorAlertTitle`); kept while what is shown
    /// with it has the same one.
    func showError(_ message: String, title: String? = nil) {
        var shown = errorMessage?.components(separatedBy: "\n\n") ?? []
        guard !shown.contains(message) else { return }
        let alone = shown.isEmpty
        shown.append(message)
        let shownTitle = alone || errorTitle == title ? title : nil
        errorMessage = shown.suffix(5).joined(separator: "\n\n")
        errorTitle = shownTitle
    }

    /// `id`: the profile the work is on — what goes wrong is then said with its name
    /// (`named(_:for:)`): with thirty profiles starting at once, "the profile doesn't open" alone
    /// does not say which.
    private func perform(for id: UUID? = nil, onFailure: ((String) -> Void)? = nil, _ work: () async throws -> Void) async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await work()
        } catch {
            var text = errorText(error)
            if case WebDataStoreVault.VaultError.uncertainRemoval = error, let id,
               onFailure == nil, archiveRecoveryProfile == nil {
                archiveRecoveryProfile = id
                text = L("webdata.recovery.explanation")
            }
            if let onFailure { onFailure(text) }
            else { showError(id.map { named(text, for: $0) } ?? text) }
        }
    }

    /// What went wrong with profile `id`, said with its name (`profileErrorText(_:naming:)`); as it is for
    /// a profile that is no longer listed.
    func named(_ text: String, for id: UUID) -> String {
        guard let name = profiles.first(where: { $0.id == id })?.name else { return text }
        return Self.profileErrorText(text, naming: name)
    }

    /// `text` with the profile's name before it — "“Shop 14”: …" — unless it names the profile
    /// already, in quotes, as the core's errors about a profile's files do.
    static func profileErrorText(_ text: String, naming name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !text.contains("“\(trimmed)”"), !text.contains("«\(trimmed)»") else { return text }
        return String(format: L("profiles.error.named"), trimmed, text)
    }
}

/// What the Profiles list shows about a profile beyond its summary, read from its encrypted
/// configuration when the list refreshes (one small decryption per profile).
struct ProfileDetails: Equatable {
    var checksPrivateRelay: Bool
    /// "host:port" of its proxy; nil when it connects directly.
    var proxyEndpoint: String?
    /// Which proxy of the list it uses (`ProxyList.identity(of:)`): the Proxies section counts them.
    var proxyIdentity: String?
    /// Where the proxy was last seen exiting (ISO 3166-1 alpha-2), when a lookup found it.
    var exitCountryCode: String?
    var ephemeral: Bool
    var deviceGeneration: DeviceGeneration
    /// The Safari version its settings pin (`ProfileConfiguration.safariVersion`); nil: this Mac's.
    var safariVersion: String?
    /// The person's own tags and notes, and how the glyph looks.
    var tags: [String]
    var notes: String
    var avatar: ProfileAvatarStyle?
    // What the inspector says of how it reaches the web and how sites see it.
    /// "SOCKS5", "HTTP", "HTTPS": the proxy's kind, as the proxy list names it.
    var proxyKind: String?
    /// A SOCKS5 proxy: the kind that can carry UDP, so WebRTC through the app's relay.
    var proxyCarriesUDP: Bool
    /// The address sites saw it come from at its last launch through its proxy, when known.
    var exitIP: String?
    var timeZone: String
    /// The WebRTC choice stored; what it amounts to with a proxy depends on the gate at launch
    /// (`ProfileConfiguration.webRTCRouting`), which the inspector says as the editor does.
    var webRTCChoice: WebRTCPolicy
    /// The choice as the editor shows it, Automatic included, and what of the proxy decides what it
    /// comes to (`WebRTCGate.outlook`): its kind, and whether some sites bypass it.
    var webRTCMode: WebRTCMode
    var proxyKindValue: ProxySettings.Kind?
    var proxyBypassesSites: Bool
    /// It would carry WebRTC through its SOCKS5 proxy if the network guard worked
    /// (`WebRTCProtectionNotice`): the profiles window says when the guard does not.
    var wantsNetworkGuard: Bool
    var languages: String
    var window: String
    var syncsCookies: Bool
    /// It keeps snapshots of its cookies (docs/COOKIE_RECOVERY.md).
    var keepsCookieSnapshots: Bool
    var historyPolicy: HistoryStore.Policy
    /// Its time zone and language follow where its proxy comes out (`matchProxyLocation`).
    var followsProxyLocation: Bool

    init(_ configuration: ProfileConfiguration) {
        checksPrivateRelay = configuration.checkPrivateRelayAtLaunch
        followsProxyLocation = configuration.needsProxyLocation
        proxyEndpoint = configuration.proxy.map { "\($0.host):\($0.port)" }
        proxyIdentity = configuration.proxy.map(ProxyList.identity(of:))
        exitCountryCode = configuration.rememberedProxyLocation?.countryCode
        ephemeral = configuration.ephemeral
        deviceGeneration = configuration.deviceGeneration
        safariVersion = configuration.safariVersion
        tags = configuration.tags
        notes = configuration.notes
        avatar = configuration.avatar
        proxyKind = configuration.proxy.map { ProxyReport.kindName($0.kind, tls: $0.tlsToProxy) }
        proxyCarriesUDP = configuration.proxy?.kind == .socks5
        exitIP = configuration.rememberedProxyLocation?.exitIP
        if let zone = configuration.timeZoneIdentifier {
            timeZone = zone
        } else if configuration.needsProxyLocation {
            let direct = configuration.proxy == nil
            timeZone = configuration.rememberedProxyLocation.map {
                String(format: L(direct ? "inspector.timeZone.fromExit" : "inspector.timeZone.fromProxy"), $0.timeZoneIdentifier)
            } ?? L(direct ? "inspector.fromExit" : "inspector.fromProxy")
        } else {
            timeZone = L("inspector.asThisMac")
        }
        webRTCChoice = configuration.webRTCPolicy
        webRTCMode = configuration.webRTCMode
        proxyKindValue = configuration.proxy?.kind
        proxyBypassesSites = !(configuration.proxy?.excludedDomains.isEmpty ?? true)
        wantsNetworkGuard = WebRTCProtectionNotice.wants(proxyKind: configuration.proxy?.kind, webRTC: configuration.webRTCLaunchPolicy)
        // Nil: the connection's — its proxy's country when the profile follows it — else this Mac's.
        languages = configuration.languageOverride
            ?? (configuration.needsProxyLocation
                ? L(configuration.proxy == nil ? "inspector.languages.fromExit" : "inspector.languages.fromProxy")
                : L("inspector.asThisMac"))
        window = configuration.windowSize.map { "\($0.frame.width) × \($0.frame.height)" } ?? L("editor.window.app")
        syncsCookies = configuration.syncsCookies
        keepsCookieSnapshots = configuration.keepsCookieSnapshots
        historyPolicy = configuration.historyPolicy
    }
}
