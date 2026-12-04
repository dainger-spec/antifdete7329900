import AppKit
import BrowserCore
import CryptoKit
import Foundation
import Network
import os

/// Why a profile does not open or is not made: the license's rule, said as a rule and not as a
/// fault (the owner, 1 November: "это правило, а не поломка").
struct LicenseRefusal: LocalizedError, Equatable {
    let text: String
    var errorDescription: String? { text }
}

/// The license of this Mac, as the app's windows see it (the server's `docs/CONTRACT.md` §8–§11):
/// decided here, from the signed document in `account.json` and this Mac's own time — every minute,
/// before a profile opens or is made, and after each word from the server. The server is asked only
/// to refresh the document (§9.1), to sign in and out, and for the account screen; never to open a
/// profile (§1).
@MainActor
final class LicenseModel: ObservableObject {
    /// The account server of this build; nil — no licensing in this build (a development build
    /// without a server): profiles open as before.
    let configuration: AccountConfiguration?
    // A normal renewal keeps the same connection. Disconnecting and connecting
    // again invalidates outstanding sync work, even on the very same Mac.
    private(set) var syncConnectionID = UUID() {
        didSet { renewedThisRun = false }
    }
    @Published private(set) var record: AccountRecord {
        didSet {
            if oldValue.isSignedIn != record.isSignedIn || oldValue.deviceID != record.deviceID {
                syncConnectionID = UUID()
            }
        }
    }

    private func connected(_ next: AccountRecord) {
        syncConnectionID = UUID()
        record = next
    }

    #if DEBUG
    func reconnectPreviewForCheck(as registration: String? = nil) {
        precondition(isPreview)
        var next = record
        if let registration { next.deviceID = registration }
        connected(next)
    }
    #endif
    var teamProjectsURL: URL? {
        guard let entitlement = state?.entitlement, entitlement.limits.seats > 1,
              let page = configuration?.site("/account/team"),
              var components = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return nil }
        components.fragment = "projects"
        return components.url
    }

    /// Nil when licensing is off in this build.
    @Published private(set) var state: LicenseState?
    /// A conversation with the server is under way (sign-in, activation, refresh, sign-out).
    @Published private(set) var isWorking = false
    /// The last refresh's outcome, for the account screen ("Права проверены…", the retry).
    @Published private(set) var lastRefresh: LicenseClient.Refresh?
    /// The last refresh moved the paid period on (`account.payment_received`), until it is seen.
    @Published var paymentReceived: Entitlement?
    /// `account.json` could not be read (a newer version's, or damaged): this Mac is treated as not
    /// signed in, and the file is never written over (`AccountFile`).
    @Published private(set) var fileProblem: String?
    @Published private(set) var deviceStorageNeedsAttention = false

    /// After an email and a password: the session, until this Mac is activated with it.
    private(set) var pendingSession: AccountSession?
    private var pendingKey: AccountKey?
    /// The screen that supplied the pending credential. The Profiles and Settings windows
    /// can each show sign-in. A reply also belongs to one attempt within that screen.
    private var signInFlow: UUID?
    private var signInRevision = UUID()
    private var activating = false
    /// The key of an account without an email: in memory from the sign-in until the vault keeps it
    /// (`AccountKeyVault`), and while the vault is unlocked; never anywhere else. Not kept ("don't
    /// remember the key", §10.1): only from the sign-in until its request is answered.
    private(set) var key: AccountKey?
    /// The account's password, as an HMAC under a key made for this once, until the master
    /// password's step compares it (§10.1, the owner's decision): never the password itself, never on
    /// disk; forgotten after the comparison.
    private var passwordEcho: (key: SymmetricKey, code: Data)?
    /// The key typed in this session, the same way (`AccountKeyEcho`): the master password must not be
    /// the key either (§10.1) — even when the key itself is not kept and was forgotten after its request.
    private var keyEcho: AccountKeyEcho?
    /// The choice on the key's screen (§10.1): keep the key in the vault — the default — or ask for it
    /// each time it is needed. Written to `account.json` (`rememberKey`) when the key connects this Mac.
    private var rememberTypedKey = true
    /// The vault while it is unlocked: where a kept key is written, replaced or removed.
    private weak var openVault: UnlockedVault?

    /// Asked to check for an update when the server sent what this app cannot judge (§9.4).
    var onAppOutdated: (() -> Void)?
    /// The number of profiles on this Mac (sent with each refresh, §6.2), and their creation times.
    var profilesHere: () -> [ProfileSummary] = { [] }

    private let file: AccountFile
    private let log = Logger(subsystem: "PrivacyBrowser", category: "License")
    private var timer: Timer?
    private var pathMonitor: NWPathMonitor?
    private var observers: [NSObjectProtocol] = []
    private var failures = 0
    private var nextRetry: Date?
    private var lastActiveRefresh = Date.distantPast
    private var savedFloor: Date?
    /// The effective time's floor as it moves (§8.3): kept out of `record`, so that the minute's
    /// tick redraws nothing; written with it to `account.json`.
    private var floor: EffectiveClock?
    /// A renewal is under way: what asks for one says so (Check Now, Refresh) — it said nothing.
    @Published private(set) var refreshing = false
    /// A renewal of this run reached the server and left this Mac signed in: sync through the account
    /// waits for one (`renewForSync`, CONTRACT §16.1).
    private var renewedThisRun = false
    /// A renewal asked while another was out, for what only a new one can say (the number of
    /// profiles, a person's click): made right after it.
    private var renewAgain: RenewalReason?
    /// How many profiles the open vault holds, in this run; nil while it is not open.
    private var knownProfileCount: Int?
    /// The number the last renewal that reached the server carried.
    private var sentProfileCount: Int?
    /// The tokens of this Mac's synced profiles (`SyncProfileToken`; CONTRACT §6.2) as the open
    /// vault has them, and as the server was last told; nil without sync.
    private var knownProfileTokens: [String]?
    private var sentProfileTokens: [String]?
    /// The server refused a renewal for its tokens in this run: none are sent until the app starts again.
    private var tokensRefusedByServer = false
    /// The server refused a renewal with the label (HTTP 400): left out until the app starts again.
    private var labelRefusedByServer = false
    /// Several changes to the profiles in a row are one renewal.
    private var profilesRenewal: Task<Void, Never>?
    /// The decision changed (mode, banners, document, limit): the subscription's reminders follow it
    /// (`ExpiryNotifications`, set by the app's model; never for the self-test's licenses).
    var onStateChanged: (() -> Void)?
    /// A key has just connected this Mac.
    var onActivatedWithKey: (() -> Void)?

    init(root: URL, configuration: AccountConfiguration? = .main, deviceCredentials: (any DeviceCredentialStore)? = DeviceKeychain()) {
        self.configuration = configuration
        file = AccountFile(directory: root, credentials: deviceCredentials)
        do {
            record = try file.load() ?? AccountRecord()
        } catch {
            record = AccountRecord()
            fileProblem = String(describing: error)
            log.error("account.json could not be read: \(error.logKind, privacy: .public)")
        }
        savedFloor = record.floorTime
        floor = record.clock
        // An account.json of before the security audit (APP-11) holds the session's token in the clear:
        // it is written again at once without it. The token stays in memory, and goes into the vault
        // when it opens (`restoreSession`).
        restoreDeviceCredential()
        if record.session?.sessionToken != nil || record.hasRetiredDeviceCredentials ||
            (deviceCredentials != nil && record.format == 1 && record.deviceToken != nil) { save() }
        recompute()
    }

    /// The UI's snapshots: a license shown as `state` says, its Macs as `devices` — nothing read,
    /// written or asked of any server.
    init(preview record: AccountRecord, state: LicenseState?, devices: AccountDevices? = nil,
         configuration: AccountConfiguration? = AccountConfiguration(serverURL: URL(string: "https://account.invalid")!,
                                                                    siteURL: URL(string: "https://site.invalid")!, keys: [:], source: .environment)) {
        self.configuration = configuration
        file = AccountFile(directory: FileManager.default.temporaryDirectory.appendingPathComponent("lumen-preview-\(UUID().uuidString)"))
        self.record = record
        self.state = state
        previewDevices = devices
        isPreview = true
    }

    /// A snapshot's: never decided again, never saved, never asks.
    private var isPreview = false
    private var previewDevices: AccountDevices?

    var isConfigured: Bool { configuration != nil }

    /// Made once: one session for the account server, this Mac's id computed once per run.
    private lazy var client: LicenseClient? = {
        guard let configuration, let machineID = MachineIdentity.machineID else { return nil }
        let info = Bundle.main.infoDictionary ?? [:]
        return LicenseClient(transport: AccountHTTP(base: configuration.serverURL), keys: configuration.keys, machineID: machineID,
                             appVersion: AccountAPI.appVersion(version: info["CFBundleShortVersionString"] as? String ?? "0",
                                                               build: info["CFBundleVersion"] as? String ?? "0"))
    }()

    // MARK: The decision

    /// The effective time now (§8.3); the floor moves with it, and is saved when it grew by more
    /// than a minute.
    private func effectiveNow() -> Date {
        let wall = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        guard var clock = floor else { return wall }
        let t = clock.now(wall: wall, uptime: uptime)
        floor = clock
        if savedFloor.map({ t.timeIntervalSince($0) > 60 }) ?? true { save() }
        return t
    }

    /// The mode, the banners, the limit — from `account.json` and the effective time.
    func recompute() {
        guard !isPreview else { return }
        guard let configuration, let machineID = MachineIdentity.machineID else {
            state = nil
            return
        }
        let new = LicenseState.of(record, keys: configuration.keys, machineID: machineID, at: effectiveNow())
        // Published only when something shown changed: the minute's tick alone redraws nothing.
        guard let state, new.mode == state.mode, new.banners == state.banners, new.entitlement == state.entitlement,
              new.check == state.check, new.allowedProfilesHere == state.allowedProfilesHere,
              new.worksWithoutServerUntil == state.worksWithoutServerUntil else {
            state = new
            onStateChanged?()
            return
        }
    }

    var mode: LicenseMode? { state?.mode }

    /// Scenario automation (docs/AUTOMATION.md): the plan's `automation` feature, in a mode that
    /// works. Licensing off (a development build): allowed, as every profile opens.
    var allowsAutomation: Bool {
        guard isConfigured else { return true }
        recompute()
        guard let state, state.mode.allowsWork, let entitlement = state.entitlement else { return false }
        return entitlement.allowsAutomation
    }

    /// Camera substitution (docs/CAMERA.md): the plan's `camera` feature (pro and team), in a mode
    /// that works. Licensing off (a development build): allowed, as every profile opens.
    var allowsCamera: Bool {
        guard isConfigured else { return true }
        recompute()
        guard let state, state.mode.allowsWork, let entitlement = state.entitlement else { return false }
        return entitlement.allowsCamera
    }

    /// Virtual machines (docs/VM.md): the team plan's (or the plan's `virtual_machines` feature), in
    /// a mode that works. Licensing off (a development build): allowed, as every profile opens.
    var allowsVirtualMachines: Bool {
        guard isConfigured else { return true }
        recompute()
        guard let state, state.mode.allowsWork, let entitlement = state.entitlement else { return false }
        return entitlement.allowsVirtualMachines
    }

    /// A profile of this Mac may open fully: a working mode, and among the first by creation time
    /// when there are more than the plan allows here (§8.4). Licensing off: every profile.
    func refusalToOpen(_ id: UUID) -> LicenseRefusal? {
        recompute()
        guard let state else { return nil }
        guard state.mode.allowsWork else { return LicenseRefusal(text: Self.exportOnlyRefusal(state)) }
        let profiles = profilesHere().map { (id: $0.id, createdAt: $0.createdAt) }
        if !LicenseDecision.fullyOpen(profiles, allowed: state.allowedProfilesHere).contains(id) {
            return LicenseRefusal(text: L("license.refusal.overLimit"))
        }
        return nil
    }

    /// A new profile may be made here: a working mode and room under the limit (§8.4). `adding`:
    /// profiles made since the list was last read, counted with it (copies made in one go).
    func refusalToCreate(adding: Int = 0) -> LicenseRefusal? {
        recompute()
        guard let state else { return nil }
        guard state.mode.allowsWork else { return LicenseRefusal(text: Self.exportOnlyRefusal(state)) }
        let here = profilesHere().count + adding
        guard let p = state.entitlement else { return LicenseRefusal(text: L("license.refusal.notChecked")) }
        guard here < state.allowedProfilesHere else { return LicenseRefusal(text: LicenseText.limitProfiles(p)) }
        return nil
    }

    /// Whether a profile opens only for export (the row's mark, §8.4).
    func isExportOnly(_ id: UUID) -> Bool {
        exportOnlyTest()(id)
    }

    /// `isExportOnly`, for many profiles asked about at once: the answer for each id, from the
    /// state and the profiles as they are now. The profiles that open fully are found once
    /// (`LicenseDecision.fullyOpen` sorts them all) — the Profiles window asks about every row
    /// each time it is drawn, and found them again for each. What this returns is for that one
    /// drawing: it is not kept, so a change of the rights or of the profiles is never missed.
    func exportOnlyTest() -> (UUID) -> Bool {
        guard let state else { return { _ in false } }
        guard state.mode.allowsWork else { return { _ in true } }
        let profiles = profilesHere().map { (id: $0.id, createdAt: $0.createdAt) }
        let open = LicenseDecision.fullyOpen(profiles, allowed: state.allowedProfilesHere)
        return { !open.contains($0) }
    }

    private static func exportOnlyRefusal(_ state: LicenseState) -> String {
        switch state.mode {
        case .notSignedIn: return L("license.refusal.notSignedIn")
        default: return L("license.refusal.exportOnly")
        }
    }

    // MARK: Running

    /// Why a renewal is asked — said in the log, so that a renewal not asked, one that failed and one
    /// that went through are told apart (the owner, 3 November: the app's log said nothing at all).
    enum RenewalReason: String {
        case launch, unlocked, profiles, timer, network, wake, active, retry, manual, sync
    }

    /// Starts the minute's decision, the renewals and their retries. Once, from the app's own process.
    /// A signed-in Mac renews at once, at each start, whatever the document says (the owner,
    /// 3 November); then when the document asks for it (looked at every minute), after a wake and
    /// when the network comes back, when the vault opens and when the number of profiles changes.
    func start() {
        guard isConfigured, timer == nil else { return }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.refreshIfDue(.network) }
        }
        monitor.start(queue: DispatchQueue(label: "PrivacyBrowser.License.path"))
        pathMonitor = monitor
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshIfDue(.wake) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameActive() }
        })
        recompute()
        guard let state, RefreshSchedule.refreshAtLaunch(mode: state.mode, entitlement: state.entitlement, at: state.now) else {
            log.notice("License: not signed in at the start; no renewal")
            return
        }
        if let p = state.entitlement {
            log.notice("License: signed in at the start; the document works \(Int(Self.hours(until: p.expiresAt)), privacy: .public) h more and asks to be renewed in \(Int(Self.hours(until: p.refreshAfter)), privacy: .public) h; renewing now")
        } else {
            log.notice("License: signed in at the start, with no document that checks; renewing now")
        }
        Task { await refresh(because: .launch) }
    }

    private func tick() {
        retryDeviceStorage()
        recompute()
        if let retry = nextRetry {
            // After a failure, the retries' own times (1, 5, 15, 30, 60 minutes, then every hour).
            if Date() >= retry { Task { await refresh(because: .retry) } }
        } else {
            refreshIfDue(.timer)
        }
    }

    private func refreshIfDue(_ reason: RenewalReason) {
        recompute()
        // The time now, not the state's: `state` is published again only when something shown
        // changes, and its `now` stays where that happened. Compared with it, a document's refresh
        // time never came while the app ran — measured on 3 November, before this: 17 minutes with
        // a document due after 2, and not one renewal; by the code, not before the document expired.
        guard let state, state.mode != .notSignedIn,
              RefreshSchedule.refreshDue(entitlement: state.entitlement, at: effectiveNow()) else { return }
        Task { await refresh(because: reason) }
    }

    private func becameActive() {
        retryDeviceStorage()
        recompute()
        guard let state, Date().timeIntervalSince(lastActiveRefresh) >= 60,
              RefreshSchedule.refreshWhenActive(mode: state.mode, entitlement: state.entitlement, at: effectiveNow()) else { return }
        lastActiveRefresh = Date()
        Task { await refresh(because: .active) }
    }

    /// The open vault holds `count` profiles — at the unlock and after each change. Kept for the next
    /// start (a renewal before the vault is opened says the last number known), and told to the
    /// server when it is not the number it was last told.
    ///
    /// `tokens`: the tokens of those of them that are in the sync vault, nil without sync — a
    /// profile that sync has on a Mac and an iPhone then takes one place of the license's, not two
    /// (CONTRACT §6.2, §8.4). Kept and told the same way.
    func profilesKnown(count: Int, tokens: [String]? = nil) {
        let first = knownProfileCount == nil
        knownProfileCount = count
        knownProfileTokens = tokens
        if record.profileCount != count || record.profileTokens != tokens {
            record.profileCount = count
            record.profileTokens = tokens
            save()
        }
        guard record.isSignedIn, sentProfileCount != count || sentProfileTokens != tokens else { return }
        profilesRenewal?.cancel()
        let reason: RenewalReason = first ? .unlocked : .profiles
        profilesRenewal = Task { [weak self] in
            // Several changes in a row — an import, a few profiles made at once — are one renewal.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.refresh(because: reason)
        }
    }

    /// The label a renewal carries: the one the activation's answer named this Mac by
    /// (`device.label`), and none when it named none — an absent field leaves the server's label as
    /// it is, where an empty one would remove it (CONTRACT §6.2). Never a name of the app's own (§1:
    /// the server cannot tell this Mac's name from a label someone typed). None either once the
    /// server refused it in this run.
    private var renewalLabel: String? {
        guard !labelRefusedByServer else { return nil }
        return record.label
    }

    /// Hours from now until `date` — negative once it has passed — for the log.
    private static func hours(until date: Date) -> Double { date.timeIntervalSinceNow / 3_600 }

    /// `POST /v1/device/entitlement` now: the account screen's "Обновить статус", the banners'
    /// "Проверить сейчас", a return from the payment page.
    func refresh() async {
        await refresh(because: .manual)
    }

    /// A renewal (§6.2) with this Mac's number of profiles — the open vault's, or the last known
    /// before it is opened — its version and its label; said in the app's log when it is asked and
    /// when it ends, a failure as an error with why.
    func refresh(because reason: RenewalReason) async {
        guard !isPreview, let client, record.isSignedIn else { return }
        guard restoreDeviceCredential() else { return }
        guard !refreshing else {
            if reason == .profiles || reason == .unlocked || reason == .manual { renewAgain = reason }
            return
        }
        refreshing = true
        let count = knownProfileCount ?? record.profileCount ?? 0
        if knownProfileCount != nil {
            log.notice("License renewal: asked (\(reason.rawValue, privacy: .public)), \(Int(count), privacy: .public) profile(s) in the open vault")
        } else {
            log.notice("License renewal: asked (\(reason.rawValue, privacy: .public)), \(Int(count), privacy: .public) profile(s) as last known, the vault not open")
        }
        let before = state?.entitlement
        // The synced profiles' tokens: the open vault's, or the last known before it is opened.
        let tokens = tokensRefusedByServer ? nil : (knownProfileCount != nil ? knownProfileTokens : record.profileTokens)
        if let tokens {
            log.notice("License renewal: with the tokens of \(Int(tokens.count), privacy: .public) synced profile(s)")
        }
        let requestedConnection = syncConnectionID
        let requestedDevice = record.deviceToken
        let requestedID = record.deviceID
        let report = await client.refreshReport(record, profileCount: count, label: renewalLabel, profileTokens: tokens, wall: Date(),
                                                uptime: ProcessInfo.processInfo.systemUptime)
        // The user may have disconnected or activated another device while the request was in flight.
        guard syncConnectionID == requestedConnection, record.deviceID == requestedID, record.deviceToken == requestedDevice else {
            refreshing = false
            renewAgain = nil
            if record.isSignedIn { await refresh(because: .launch) }
            return
        }
        if report.tokensRefused, !tokensRefusedByServer {
            tokensRefusedByServer = true
            log.error("License renewal: the server refused the synced profiles' tokens (HTTP 400, profileTokens) and took the renewal without them; every profile of this Mac is counted, no tokens until the app starts again")
        }
        if report.labelRefused, !labelRefusedByServer {
            labelRefusedByServer = true
            log.notice("License renewal: the server refused the label (HTTP 400) and took the renewal without it; no label until the app starts again")
        }
        let result = report.result
        switch result {
        case .unreachable, .notSignedIn:
            // Nothing came: the record stays as it is now — with whatever changed here meanwhile.
            break
        default:
            // The app's own notes made while the request was out (a banner closed, a session dropped,
            // an email learned, the profiles counted) are kept: the answer is about the document.
            // Signed out by the server, its session goes as `signOut(because:)` says.
            var merged = report.record
            merged.periodEndingClosed = record.periodEndingClosed
            merged.trialNoticeClosedFor = record.trialNoticeClosedFor
            merged.profileCount = record.profileCount
            merged.profileTokens = record.profileTokens
            if case .signedOut = result {} else {
                merged.session = record.session
                merged.emailLinked = record.emailLinked
                merged.label = record.label
            }
            record = merged
        }
        // Only an accepted document moves the floor to the server's time; otherwise it stays where
        // this Mac's own clock brought it.
        if case .accepted = result { floor = record.clock }
        lastRefresh = result
        switch result {
        case .accepted(let paid):
            failures = 0
            nextRetry = nil
            renewedThisRun = true
            sentProfileCount = count
            // What was asked with — refused or not: the same tokens are not a reason to ask again.
            sentProfileTokens = knownProfileCount != nil ? knownProfileTokens : record.profileTokens
            record.renewalFailure = nil
            save()
            savedFloor = record.floorTime
            recompute()
            if paid, let after = state?.entitlement, after.periodEndsAt != before?.periodEndsAt { paymentReceived = after }
            if let p = state?.entitlement {
                log.notice("License renewal: done (\(reason.rawValue, privacy: .public)); the document works \(Int(Self.hours(until: p.expiresAt)), privacy: .public) h more and asks to be renewed in \(Int(Self.hours(until: p.refreshAfter)), privacy: .public) h")
            }
        case .unreachable(let retryAfter):
            failures += 1
            let delay = max(RefreshSchedule.retryDelay(afterFailures: failures), TimeInterval(retryAfter ?? 0))
            nextRetry = Date().addingTimeInterval(delay)
            let failure = report.failure ?? .noAnswer(kind: "unknown")
            let now = Date()
            record.renewalFailure = AccountRecord.RenewalFailure(since: record.renewalFailure?.since ?? now, lastAt: now,
                                                                 reason: failure.reason, status: failure.status)
            save()
            if let p = state?.entitlement {
                log.error("License renewal failed (\(reason.rawValue, privacy: .public)): \(failure.logKind, privacy: .public); retry in \(Int(delay), privacy: .public) s; the document works \(Int(Self.hours(until: p.expiresAt)), privacy: .public) h more, and this Mac \(Int(Self.hours(until: LicenseDecision.graceDate(p))), privacy: .public) h in all without the server")
            } else {
                log.error("License renewal failed (\(reason.rawValue, privacy: .public)): \(failure.logKind, privacy: .public); retry in \(Int(delay), privacy: .public) s; no document that checks")
            }
        case .signedOut(let why):
            nextRetry = nil
            save()
            forgetKey()
            // The key kept in the vault goes with the sign-in: now while the vault is open, else at
            // its next unlock (`vaultOpened`).
            if let openVault { removeKeptKey(from: openVault) }
            log.notice("License renewal: signed out by the server (\(why.rawValue, privacy: .public))")
        case .appOutdated:
            failures = 0
            nextRetry = nil
            renewedThisRun = true
            save()
            log.notice("License renewal: the server sent a document this version cannot judge; an update is asked for")
            onAppOutdated?()
        case .notSignedIn:
            break
        }
        refreshing = false
        recompute()
        if let again = renewAgain {
            renewAgain = nil
            await refresh(because: again)
        }
    }

    /// Sync through the account may go (CONTRACT §16.1): a renewal of this run reached the server, and
    /// this Mac is still signed in. Before the first sync after the launch the app renews: a token the
    /// server no longer knows (`device_revoked`, `machine_mismatch` — the app's files copied to another
    /// Mac) is gone by then (§9.4), and nothing syncs in its name.
    var renewedForSync: Bool { renewedThisRun && record.isSignedIn }

    /// Renews now when no renewal of this run has reached the server — or `again`, after the sync
    /// server refused the token (`401`: the renewal says why) — and waits for it, or for the one
    /// already out. Returns `renewedForSync`.
    func renewForSync(again: Bool = false) async -> Bool {
        if again || !renewedThisRun {
            await refresh(because: .sync)
            while refreshing { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        return renewedForSync
    }

    /// The vaults this Mac's account keeps on the Lumen server (CONTRACT §16.1), asked with the
    /// device's token: what a Mac without a vault asks before it brings one back (`RestoreModel`).
    /// After a renewal of this run, as a sync (`renewForSync`): a token the server no longer knows is
    /// gone by then. Nothing is changed by asking.
    func syncVaults() async -> AccountVaults.State {
        guard !isPreview, let client else { return .unreachable }
        guard await renewForSync(), let token = record.deviceToken, !token.isEmpty else {
            return record.isSignedIn ? .unreachable : .signedOut
        }
        let state = AccountVaults.state(of: await client.syncVaults(deviceToken: token))
        // The server does not know the token: the renewal says why, and signs this Mac out when it
        // was unlinked (§9.4) — as after a sync the server refused with `401`.
        if state == .signedOut { _ = await renewForSync(again: true) }
        return state
    }

    // MARK: Signing in

    /// What the password gave.
    enum SignInResult: Equatable {
        /// A session: on to the activation.
        case signedIn
        /// The password is right; the server sent a code to the account's address first (§5.2).
        case code(LoginCode)
        case failed(AccountFailure)
    }

    /// `POST /v1/auth/login` (§5.2). The session is kept for the activation that follows; the
    /// password goes no further than the request and the comparison of §10.1. `robotToken`: the robot
    /// check's, after the server asked for one (§5.5) — good for this one request.
    func signIn(email: String, password: String, robotToken: String? = nil, flow: UUID? = nil) async -> SignInResult {
        guard let client else { return .failed(.unreachable) }
        guard !isWorking else { return .failed(.requestInProgress) }
        beginSignIn(flow)
        let revision = signInRevision
        isWorking = true
        defer { isWorking = false }
        let result = await client.login(email: email.trimmingCharacters(in: .whitespacesAndNewlines), password: password, robotToken: robotToken)
        guard revision == signInRevision, !Task.isCancelled else { return .failed(.signInEnded) }
        switch result {
        case .success(.session(let session)):
            pendingSession = session
            rememberForComparison(password)
            return .signedIn
        case .success(.code(let code)):
            // The password was right: §10.1's comparison holds it as for a session.
            pendingSession = nil
            rememberForComparison(password)
            return .code(code)
        case .failure(let failure):
            return .failed(failure)
        }
    }

    /// `POST /v1/auth/login/confirm`: the letter's code with the attempt's challenge (§5.2); its
    /// session kept for the activation.
    func confirmLogin(email: String, code: String, challenge: ServerToken?, flow: UUID? = nil) async -> AccountFailure? {
        guard let client else { return .unreachable }
        guard flow == signInFlow else { return .signInEnded }
        guard !isWorking else { return .requestInProgress }
        let revision = signInRevision
        isWorking = true
        defer { isWorking = false }
        let digits = code.filter { !$0.isWhitespace }
        let result = await client.confirmLogin(email: email.trimmingCharacters(in: .whitespacesAndNewlines), code: digits, challenge: challenge)
        guard revision == signInRevision, !Task.isCancelled else { return .signInEnded }
        switch result {
        case .success(let session):
            pendingSession = session
            return nil
        case .failure(let failure):
            return failure
        }
    }

    /// `POST /v1/auth/login/resend`: the same code once more, by the attempt's challenge (§5.2).
    func resendLoginCode(_ code: LoginCode, flow: UUID? = nil) async -> Result<LoginCode, AccountFailure> {
        guard let client else { return .failure(.unreachable) }
        guard flow == signInFlow else { return .failure(.signInEnded) }
        guard !isWorking else { return .failure(.requestInProgress) }
        let revision = signInRevision
        guard let challenge = code.challenge else { return .failure(.server(AccountServerError(status: 400, code: "login_expired"))) }
        isWorking = true
        defer { isWorking = false }
        let result = await client.resendLoginCode(challenge)
        guard revision == signInRevision, !Task.isCancelled else { return .failure(.signInEnded) }
        return result
    }

    /// A key typed in: checked here before anything is sent, then kept in memory for the activation.
    /// `remember`: the vault keeps it after the activation (§10.1); false — forgotten right after it.
    @discardableResult
    func useKey(_ key: AccountKey, remember: Bool = true, flow: UUID? = nil) -> Bool {
        guard !isWorking else { return false }
        beginSignIn(flow)
        pendingKey = key
        rememberTypedKey = remember
        keyEcho = AccountKeyEcho(key)
        return true
    }

    private func beginSignIn(_ flow: UUID?) {
        signInFlow = flow
        signInRevision = UUID()
        pendingKey = nil
        pendingSession = nil
        forgetComparisons()
    }

    /// What the activation gave, for its screen.
    struct ActivationOutcome {
        var entitlement: Entitlement
        var trial: Bool
        var clockSkew: TimeInterval?
    }

    /// `POST /v1/devices/activate` (§6.1) with the session or the key just given. On success the
    /// device and document are in `account.json`, its token in the Keychain; the key goes to the vault as soon
    /// as there is one (`vaultOpened`).
    func activate(label: String, flow: UUID? = nil) async -> Result<ActivationOutcome, AccountFailure> {
        guard let client else { return .failure(.unreachable) }
        guard flow == signInFlow else { return .failure(.signInEnded) }
        guard !isWorking else { return .failure(.requestInProgress) }
        let revision = signInRevision
        let credential: AccountAPI.Credential
        if let session = pendingSession {
            credential = .session(session.token)
        } else if let pendingKey {
            credential = .key(pendingKey)
        } else {
            return .failure(.server(AccountServerError(status: 401, code: "unauthorized")))
        }
        isWorking = true
        activating = true
        defer {
            activating = false
            isWorking = false
        }
        let trimmed = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        let count = profilesHere().count
        let result = await client.activate(credential, label: trimmed, profileCount: count, record: record,
                                           session: pendingSession, wall: Date(), uptime: ProcessInfo.processInfo.systemUptime)
        switch result {
        case .success(let activation):
            // The label is the one the answer named this Mac by (`LicenseClient.activate`), sent
            // again with each renewal: what the server keeps, not what was typed here.
            connected(activation.record)
            record.renewalFailure = nil
            sentProfileCount = count
            // The activation carries no tokens, and what an account before this one refused says
            // nothing of this one: the first renewal tells them.
            sentProfileTokens = nil
            tokensRefusedByServer = false
            labelRefusedByServer = false
            if knownProfileCount != nil, knownProfileTokens != nil {
                Task { [weak self] in await self?.refresh(because: .profiles) }
            }
            if case .key(let activatedKey) = credential {
                record.rememberKey = rememberTypedKey ? nil : false
                key = rememberTypedKey ? activatedKey : nil
            } else {
                key = nil
            }
            pendingKey = nil
            signInFlow = nil
            floor = record.clock
            save()
            savedFloor = record.floorTime
            failures = 0
            nextRetry = nil
            pendingSession = nil
            // The vault may have locked or changed while the server was answering.
            if let openVault { vaultOpened(openVault) }
            recompute()
            if case .key = credential { onActivatedWithKey?() }
            return .success(ActivationOutcome(entitlement: activation.entitlement, trial: activation.trialStarted, clockSkew: activation.clockSkew))
        case .failure(let failure):
            if revision != signInRevision { beginSignIn(nil) }
            if case .document(let check) = failure, check.meansAppOutdated { onAppOutdated?() }
            return .failure(failure)
        }
    }

    /// The person left the sign-in: nothing of it stays.
    func cancelSignIn(flow: UUID? = nil) {
        guard flow == signInFlow else { return }
        if activating {
            // The server may already have connected the Mac. Accept its confirmation even
            // if the window closed. On failure the abandoned credentials are discarded.
            signInRevision = UUID()
        } else {
            beginSignIn(nil)
        }
    }

    // MARK: The vault

    /// The vault was created or unlocked: a key signed in with is kept in it now; a key kept there
    /// before is read for the account screen. "Don't remember the key" (§10.1): no copy is kept, and
    /// one kept before goes now. Not signed in with a key (any more): a key kept there goes now too —
    /// this Mac signed out while the vault was locked (Settings opens without it), or the server
    /// signed it out; the key stayed in the vault for good (audit 3, #29). Not while `account.json`
    /// could not be read: nothing is known then of how this Mac is signed in.
    func vaultOpened(_ vault: UnlockedVault) {
        openVault = vault
        if fileProblem != nil && !record.isSignedIn { return }
        restoreSession(from: vault)
        guard record.isSignedIn, record.signedInWith == .key else {
            if fileProblem == nil { removeKeptKey(from: vault) }
            return
        }
        do {
            if !record.keepsKey {
                try AccountKeyVault.remove(from: vault)
            } else if let key {
                try AccountKeyVault.save(key, to: vault)
            } else {
                key = try AccountKeyVault.load(from: vault)
            }
        } catch {
            log.error("The account's key could not be kept in the vault: \(error.logKind, privacy: .public)")
        }
    }

    /// The session's token and the vault, as the vault opens (the security audit of 12 November 2026,
    /// APP-11): `account.json` keeps no token, so one held in memory — a sign-in made before the vault
    /// opened, or a token read from an `account.json` of before — goes into the vault now; otherwise the
    /// token the vault kept is read back, when it is of the session `account.json` names (the same end).
    /// A session that ended takes its copy out of the vault.
    private func restoreSession(from vault: UnlockedVault) {
        do {
            if let token = record.session?.sessionToken, !token.isEmpty {
                try AccountSessionVault.save(token, expiresAt: record.session?.expiresAt, to: vault)
                return
            }
            guard record.isSignedIn, record.session != nil, let kept = try AccountSessionVault.load(from: vault),
                  Self.sameInstant(kept.expiresAt, record.session?.expiresAt) else {
                try AccountSessionVault.remove(from: vault)
                return
            }
            record.session?.sessionToken = kept.token
        } catch {
            log.error("The account's session could not be read from the vault: \(error.logKind, privacy: .public)")
        }
    }

    private static func sameInstant(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return abs(a.timeIntervalSince(b)) < 1
        default: return false
        }
    }

    /// The vault was locked: the key is no longer held.
    func vaultLocked() {
        openVault = nil
        if let signInFlow { cancelSignIn(flow: signInFlow) }
        // The number of profiles is known again when the vault opens; until then, the last one.
        knownProfileCount = nil
        if record.signedInWith == .key { key = nil }
    }

    private func forgetKey() { key = nil }

    /// The key kept in `vault` goes: this Mac is no longer signed in with it.
    private func removeKeptKey(from vault: UnlockedVault) {
        do {
            try AccountKeyVault.remove(from: vault)
        } catch {
            log.error("The account's key could not be removed from the vault: \(error.logKind, privacy: .public)")
        }
    }

    /// `404 key_not_found` for the key the vault kept: it was replaced — by support, or on another
    /// Mac — so it goes from the vault, and the key is asked for anew (§10.1, §11.1). A key typed for
    /// one request is only told to be wrong.
    private func keptKeyNotFound(_ failure: AccountFailure, usedKeptKey: Bool) {
        guard usedKeptKey, case .server(let error) = failure, error.code == "key_not_found" else { return }
        key = nil
        if let openVault {
            do {
                try AccountKeyVault.remove(from: openVault)
            } catch {
                log.error("The replaced key could not be removed from the vault: \(error.logKind, privacy: .public)")
            }
        }
        log.notice("The key kept in the vault is no longer the license's (key_not_found): removed, to be asked for anew")
    }

    /// `emailLinked` of the key's view of its license (§11.1): kept for the texts shown offline.
    private func noteEmailLinked(_ linked: Bool?) {
        guard let linked, record.emailLinked != linked else { return }
        record.emailLinked = linked
        save()
    }

    /// No email is linked to this Mac's purchase: no letter will remind of the period's end (§11.1).
    var hasNoEmail: Bool { record.signedInWith == .key && record.emailLinked != true }

    var renewalPath: String {
        if hasNoEmail { return "/key" }
        return state?.entitlement?.plan == "custom" ? "/account" : "/pricing"
    }

    /// The key is kept in the vault, and the vault is open: no field for it is needed.
    var keyAtHand: Bool { key != nil && record.keepsKey }

    /// A key typed for one request needs no vault; a kept key is replaced in the vault, which then
    /// must be open (else the old key would stay there).
    var vaultNeededForKeyReplacement: Bool { record.keepsKey && openVault == nil }

    // MARK: §10.1 — the master password is neither the account's password nor the license's key

    private func rememberForComparison(_ password: String) {
        let key = SymmetricKey(size: .bits256)
        passwordEcho = (key, Data(HMAC<SHA256>.authenticationCode(for: Data(password.utf8), using: key)))
    }

    /// Whether `candidate` is the account's password typed in this session: compared directly, as
    /// the HMAC of both under the same key made for this once (§10.1). Never a key derived from it,
    /// never an attempt to open the vault with it (the owner's rule).
    func isAccountPassword(_ candidate: String) -> Bool {
        guard let echo = passwordEcho else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(echo.code, authenticating: Data(candidate.utf8), using: echo.key)
    }

    /// Whether `candidate` is the license's key (§10.1): the key typed in this session (its echo), or
    /// the key held now — kept in the vault and read from it at the unlock. Read as a key is read (§18)
    /// and compared in canonical form, in memory; never anything made of the master password but this
    /// comparison, never a try to open the vault with the key.
    func isLicenseKey(_ candidate: String) -> Bool {
        if keyEcho?.matches(candidate) == true { return true }
        return key?.isTyped(as: candidate) == true
    }

    /// After the master password's step: the comparisons are done, the echoes go.
    func forgetComparisons() {
        passwordEcho = nil
        keyEcho = nil
    }

    // MARK: Signing out, devices

    /// `DELETE /v1/device` (§6.3): this Mac leaves the license whatever the server says — the key
    /// goes from the vault (now, or at its next unlock while it is locked: `vaultOpened`), the
    /// profiles stay — except under the unlink cooldown: then nothing changes, and the account
    /// screen says until when (`signout.cooldown`).
    func signOut() async -> LicenseClient.SignOut? {
        guard let client else { return nil }
        guard !isWorking else { return nil }
        isWorking = true
        defer { isWorking = false }
        let leaving = record
        let (updated, outcome) = await client.signOut(leaving)
        guard record.deviceID == leaving.deviceID, record.deviceToken == leaving.deviceToken else { return nil }
        if case .cooldown = outcome {
            log.notice("Signing out of the account on this Mac waits for the license's unlink cooldown")
            return outcome
        }
        record = updated
        save()
        if let openVault { removeKeptKey(from: openVault) }
        key = nil
        beginSignIn(nil)
        // What this account's server was told and refused is not the next one's.
        sentProfileCount = nil
        sentProfileTokens = nil
        tokensRefusedByServer = false
        labelRefusedByServer = false
        let confirmed = outcome == .signedOut(confirmed: true)
        log.notice("Signed out of the account on this Mac (server confirmed: \(confirmed, privacy: .public))")
        recompute()
        return outcome
    }

    /// How the account screen asks for the license's Macs: the session, or the key — the one kept;
    /// a key account with an email linked may have a session too (§11.1).
    var deviceCredential: AccountAPI.Credential? {
        if record.signedInWith == .key, let key { return .key(key) }
        return validSession.map { .session($0) }
    }

    /// The session stored for the account screen, while it has not expired.
    var validSession: ServerToken? {
        guard let token = record.session?.sessionToken, !token.isEmpty else { return nil }
        if let expires = record.session?.expiresAt, expires <= Date() { return nil }
        return token
    }

    /// The license's Macs. `typedKey`: a key typed for this request alone — not kept, forgotten by the
    /// caller after it (§10.1: the key not remembered, or the vault locked).
    func devices(typedKey: AccountKey? = nil) async -> Result<AccountDevices, AccountFailure> {
        if isPreview { return previewDevices.map { .success($0) } ?? .failure(.unreachable) }
        guard let client, let credential = typedKey.map({ AccountAPI.Credential.key($0) }) ?? deviceCredential else {
            return .failure(.server(AccountServerError(status: 401, code: "unauthorized")))
        }
        let result = await client.devices(credential)
        switch result {
        case .success(let list):
            if case .key = credential { noteEmailLinked(list.emailLinked) }
        case .failure(let failure):
            if case .server(let error) = failure, error.code == "unauthorized" { dropSession() }
            if case .key = credential { keptKeyNotFound(failure, usedKeptKey: typedKey == nil) }
        }
        return result
    }

    func unlink(_ device: AccountDevice, typedKey: AccountKey? = nil) async -> Result<Void, AccountFailure> {
        guard let client, let credential = typedKey.map({ AccountAPI.Credential.key($0) }) ?? deviceCredential else {
            return .failure(.server(AccountServerError(status: 401, code: "unauthorized")))
        }
        let result = await client.unlink(deviceID: device.deviceID, credential)
        if case .failure(let failure) = result {
            if case .server(let error) = failure, error.code == "unauthorized" { dropSession() }
            if case .key = credential { keptKeyNotFound(failure, usedKeptKey: typedKey == nil) }
        }
        return result
    }

    // MARK: A purchase without registration: an email, a new key (§11.1)

    /// No key to send: neither kept nor typed.
    private static let noKey = AccountFailure.server(AccountServerError(status: 400, code: "invalid_key"))

    /// `POST /v1/anonymous/email`: an email to link, proved with the key — kept, or typed for this —
    /// and the purchase code, which the app asks for each time and never keeps.
    func linkEmail(typedKey: AccountKey?, purchaseCode: PurchaseCode, email: String, password: String) async -> Result<AccountAPI.CodeSent, AccountFailure> {
        guard let client else { return .failure(.unreachable) }
        guard let key = typedKey ?? key else { return .failure(Self.noKey) }
        guard !isWorking else { return .failure(.requestInProgress) }
        isWorking = true
        defer { isWorking = false }
        let result = await client.linkEmail(key: key, purchaseCode: purchaseCode, email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                                            password: password, locale: Localization.languageCode == "ru" ? "ru" : "en")
        if case .failure(let failure) = result { keptKeyNotFound(failure, usedKeptKey: typedKey == nil) }
        return result
    }

    /// `POST /v1/anonymous/email/confirm`: the six digits from the letter. The email is then linked —
    /// a way to recover access, nothing reissued: the key works on, and this Mac stays connected by it
    /// (`via` stays the key's). The session is kept for the account screen (§4.2).
    func confirmEmail(typedKey: AccountKey?, email: String, code: String) async -> AccountFailure? {
        guard let client else { return .unreachable }
        guard let key = typedKey ?? key else { return Self.noKey }
        guard !isWorking else { return .requestInProgress }
        isWorking = true
        defer { isWorking = false }
        switch await client.confirmEmail(key: key, email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                                         code: code.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case .success(let session):
            record.session = AccountRecord.Session(sessionToken: session.token, expiresAt: session.expiresAt, idleTimeoutSeconds: session.idleTimeoutSeconds)
            record.emailLinked = true
            save()
            log.notice("An email was linked to this Mac's purchase")
            return nil
        case .failure(let failure):
            if case .server(let error) = failure, error.code == "email_already_linked" { noteEmailLinked(true) }
            keptKeyNotFound(failure, usedKeptKey: typedKey == nil)
            return failure
        }
    }

    /// What a key's replacement did.
    struct KeyReplacement {
        /// The new key: shown once (`key.replaced`); kept nowhere else unless the vault keeps it.
        var key: AccountKey
        /// The vault keeps it instead of the old one (§10.1).
        var kept: Bool
        /// Nil: this Mac is connected again with it. Else why not — it is unlinked with every Mac of
        /// the license, and asks for the new key at its next refresh (§9.4).
        var reconnection: AccountFailure?
    }

    /// Replaces the license's key (§11.1): the old one stops working at once and every Mac of the
    /// license is unlinked, this one too — so this Mac is connected again right away with the new key,
    /// which the vault keeps instead of the old one when the key is remembered. `label`: this Mac's, as
    /// the license's list showed it; an activation sends only what the person typed (§1).
    func replaceKey(_ proof: AccountAPI.KeyReplacementProof, label: String) async -> Result<KeyReplacement, AccountFailure> {
        guard let client else { return .failure(.unreachable) }
        guard !isWorking else { return .failure(.requestInProgress) }
        isWorking = true
        defer { isWorking = false }
        let newKey: AccountKey
        switch await client.replaceKey(proof) {
        case .success(let value):
            newKey = value
        case .failure(let failure):
            if case .purchase(let used, _) = proof { keptKeyNotFound(failure, usedKeptKey: used == key) }
            return .failure(failure)
        }
        // The old key works no more: it is not held, and not kept.
        key = nil
        var kept = false
        if record.keepsKey, let vault = openVault {
            do {
                try AccountKeyVault.save(newKey, to: vault)
                kept = true
            } catch {
                log.error("The new key could not be kept in the vault: \(error.logKind, privacy: .public)")
            }
        }
        keyEcho = AccountKeyEcho(newKey)
        log.notice("The license's key was replaced; this Mac connects again with the new one")
        // Replaced with the key and the purchase code, a linked email is unlinked and its sessions
        // closed (v2026.11.04, F3): this Mac's session goes now — whether or not it connects again
        // below — and whether an email is linked is asked again (an older server kept it; the
        // license's view says which).
        if case .purchase = proof {
            record.session = nil
            record.emailLinked = nil
            save()
        }
        // Every Mac of the license is unlinked (§11.1): this one is connected again, with the new key.
        let emailLinked = record.emailLinked
        let session = record.session
        let result = await client.activate(.key(newKey), label: String(label.prefix(64)), profileCount: profilesHere().count, record: record,
                                           wall: Date(), uptime: ProcessInfo.processInfo.systemUptime)
        var reconnection: AccountFailure?
        switch result {
        case .success(let activation):
            connected(activation.record)
            record.emailLinked = emailLinked
            record.session = session
            floor = record.clock
            save()
            savedFloor = record.floorTime
            failures = 0
            nextRetry = nil
        case .failure(let failure):
            reconnection = failure
        }
        if kept { key = newKey }
        recompute()
        return .success(KeyReplacement(key: newKey, kept: kept, reconnection: reconnection))
    }

    /// For "Lost your key?" (`key.no_reset`): how long after a payment the key can be fetched again on
    /// the site — from the server alone (§17.1); nil when it did not answer.
    func keyRetrievalSeconds() async -> Int? {
        guard !isPreview, let client else { return nil }
        return try? await client.keyRetrievalSeconds().get()
    }

    /// Unlinks another Mac while this one is being connected (`device_limit_reached`, §10.6): with
    /// the session or the key just given — this Mac has neither stored yet.
    func unlinkDuringActivation(_ device: AccountDevice, flow: UUID? = nil) async -> Result<Void, AccountFailure> {
        guard let client else { return .failure(.unreachable) }
        guard flow == signInFlow else { return .failure(.signInEnded) }
        guard !isWorking else { return .failure(.requestInProgress) }
        let credential: AccountAPI.Credential
        if let session = pendingSession {
            credential = .session(session.token)
        } else if let pendingKey {
            credential = .key(pendingKey)
        } else {
            return .failure(.server(AccountServerError(status: 401, code: "unauthorized")))
        }
        isWorking = true
        defer { isWorking = false }
        return await client.unlink(deviceID: device.deviceID, credential)
    }

    /// `401 unauthorized` on the account screen: the session's token goes, its idle time stays for
    /// `account.no_session` (§4.2).
    private func dropSession() {
        record.session?.sessionToken = nil
        record.session?.expiresAt = nil
        save()
    }

    /// The period-end warning closed (§8.5 item 10): for this end of the period, at the level it
    /// was shown — the week's comes back for the last day, the last day's does not.
    func closePeriodEnding(endsAt: Date, final: Bool) {
        record.periodEndingClosed = AccountRecord.PeriodEndingClosed(endsAt: endsAt, final: final)
        save()
        recompute()
    }

    /// The trial's banner closed (`trial.started` shows until then, §8.5).
    func closeTrialNotice() {
        record.trialNoticeClosedFor = state?.entitlement?.licenseID
        save()
        recompute()
    }

    // MARK: Saving

    @discardableResult
    private func restoreDeviceCredential() -> Bool {
        guard record.deviceToken == nil, record.deviceTokenReference != nil else { return true }
        do {
            try file.restoreDeviceToken(in: &record)
            deviceStorageNeedsAttention = false
            return true
        } catch {
            deviceStorageNeedsAttention = true
            return false
        }
    }

    private func retryDeviceStorage() {
        guard deviceStorageNeedsAttention, restoreDeviceCredential() else { return }
        save()
    }

    private func save() {
        guard !isPreview else { return }
        var written = record
        if let floor { written.clock = floor }
        // The session's token is never written in the clear (APP-11): only its dates, for
        // `account.no_session`; the token itself is kept in the vault (`AccountSessionVault`).
        written.session?.sessionToken = nil
        do {
            try file.save(written)
            savedFloor = written.floorTime
            fileProblem = nil
            deviceStorageNeedsAttention = record.deviceTokenReference != nil && record.deviceToken == nil
        } catch {
            fileProblem = String(describing: error)
            deviceStorageNeedsAttention = true
            log.error("account.json could not be written: \(error.logKind, privacy: .public)")
            return
        }
        guard let openVault else { return }
        do {
            if let token = record.session?.sessionToken, !token.isEmpty {
                try AccountSessionVault.save(token, expiresAt: record.session?.expiresAt, to: openVault)
            } else {
                try AccountSessionVault.remove(from: openVault)
            }
        } catch {
            log.error("The account's session could not be kept in the vault: \(error.logKind, privacy: .public)")
        }
    }
}

