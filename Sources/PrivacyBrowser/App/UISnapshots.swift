import AppKit
import BrowserCore
import MachineCover
import SwiftUI
import UpdateProgress

/// `Lumen --render-ui-snapshots <folder>`: renders the app's screens with sample data
/// into PNG files, so the design can be reviewed from CI (no vault, no WebKit, no network).
///
/// Each screen is shown in a real window like the app's own (dark, title bar transparent over
/// full-size content) and captured with its AppKit controls. Pictures cannot show whether the
/// controls under the transparent title bar still take clicks, so that is checked too: a click is
/// posted onto the header's New Profile button, and one onto the sidebar's Lock button as the
/// control. Exit code 0 when every capture was written and both clicks arrived.
@MainActor
enum UISnapshots {
    #if DEBUG
    static func reviewNetworkGuard() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = L("guard.title")
        Theme.applyChrome(to: window)
        let host = NSHostingView(rootView: ScrollView {
            NetworkGuardSettingsView(embedded: true, networkGuard: NetworkGuard(previewing: .awaitingApproval))
                .padding(24)
        }.background(Theme.raised).environment(\.colorScheme, .dark))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(CGSize(width: 620, height: 540))
        window.minSize = CGSize(width: 500, height: 440)
        window.center()
        DispatchQueue.main.async {
            window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
        }
        let close = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            NSApp.terminate(nil)
        }
        withExtendedLifetime(close) { app.run() }
    }
    #endif

    static func start(arguments: [String]) {
        setvbuf(stdout, nil, _IOLBF, 0)
        guard let index = arguments.firstIndex(of: "--render-ui-snapshots"), arguments.indices.contains(index + 1) else {
            print("usage: Lumen --render-ui-snapshots <folder>")
            exit(2)
        }
        let folder = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        Localization.applyProcessLanguage()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // A run took 115 s in CI run 556, before the edge checks and the list's steps; with the
        // scenarios', warm-up's and restore's screens 240 s ended it at some 200 of 285 pictures.
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) {
            print("SNAPSHOTS TIMEOUT after 600 s")
            exit(3)
        }
        Task { @MainActor in
            let problems = arguments.contains("--vm-tools-update-preview")
                ? await vmToolsUpdatePreview(into: folder)
                : await run(into: folder)
            print("SNAPSHOTS \(problems == 0 ? "DONE" : "FAILED (\(problems))") in \(folder.path)")
            exit(problems == 0 ? 0 : 1)
        }
        app.run()
    }

    private static func vmToolsUpdatePreview(into folder: URL) async -> Int {
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch {
            print("Could not make snapshot folder: \(error)")
            return 1
        }
        var problems = 0
        let states: [(name: String, expanded: Bool?)] = [("hidden", nil), ("collapsed", false), ("expanded", true)]
        for (state, expanded) in states {
            let shot = Shot(name: "vm-tools-update-\(state)", size: CGSize(width: 1080, height: 660), edges: true) {
                VMToolsUpdateLayout {
                    ProfilesPreview(rows: Array(sampleRows().prefix(6)), virtualMachines: AnyView(EmptyView()))
                } notice: {
                    if let expanded {
                        VMToolsUpdateCard(installedVersion: VMGuestTools.version - 1, expanded: expanded,
                                          baseOpen: false, canOpen: true, details: {}, update: {}, dismiss: {})
                    }
                }
            }
            problems += await shot.capture(into: folder)
        }
        let current = VMGuestTools.version
        let machineStates: [(String, Int, Int, VMGuestStatus.ReportState?)] = [
            ("older", 20, 20, .current), ("restart", 20, current, .current),
            ("current", current, current, .current), ("delayed", 20, 20, .delayed),
            ("checking", 20, 20, .waiting), ("stopped", 20, 20, nil)
        ]
        for (name, active, installed, report) in machineStates {
            let guest = VMGuestStatus(text: "LUMEN_TOOLS_VERSION=\(active)\nLUMEN_TOOLS_INSTALLED=\(installed)\n")
            let state = report.map { VMCenter.Running(phase: .running, reportState: $0) }
            problems += await Shot(name: "vm-tools-machine-\(name)", size: CGSize(width: ProfilesScreen.inspectorWidth, height: 330), titled: false) {
                VMToolsStatusView(guest: guest, state: state,
                                  allowed: true, canStart: true, update: {}, restart: {})
                    .background(Theme.sidebar)
            }.capture(into: folder)
        }
        return problems
    }

    /// The Settings window, a picture per section; Updates three times: a release downloaded and
    /// ready, with its notes; up to date with automatic checks off; and a build without an update
    /// feed. Previews fetch nothing.
    /// A Mac signed out, and one on the Professional plan with two Macs — previews: nothing asked.
    private static func previewLicenses() -> (signedOut: LicenseModel, signedIn: LicenseModel, signedInWithKey: LicenseModel, keyWithEmail: LicenseModel) {
        let now = Date()
        let p = Entitlement(deviceID: "d1", machineID: "m", role: "owner", plan: "pro", status: .active, exportReason: nil,
                            limits: .init(profiles: 50, devices: 3, seats: 1), profilesOnOtherDevices: 12,
                            periodEndsAt: now.addingTimeInterval(28 * 86_400), issuedAt: now.addingTimeInterval(-3_600),
                            refreshAfter: now.addingTimeInterval(20 * 3_600), expiresAt: now.addingTimeInterval(95 * 3_600),
                            graceEndsAt: now.addingTimeInterval(167 * 3_600))
        var record = AccountRecord()
        record.deviceID = "d1"
        record.code = "B119"
        record.deviceToken = ServerToken("lmd_preview")
        record.lastSuccessAt = now.addingTimeInterval(-3_600)
        record.signedInWith = .email
        record.session = .init(sessionToken: ServerToken("lms_preview"), expiresAt: now.addingTimeInterval(20 * 86_400), idleTimeoutSeconds: 604_800)
        let devices = AccountDevices(devices: [
            AccountDevice(deviceID: "d1", code: "B119", label: "Studio", lastSeenAt: now, profileCount: 21, mine: true), // l10n: not text
            AccountDevice(deviceID: "d2", code: "3KQ9", label: "", lastSeenAt: now.addingTimeInterval(-3 * 86_400), profileCount: 9, mine: true),
            AccountDevice(deviceID: "p1", code: "K7Q2", lastSeenAt: now.addingTimeInterval(-7_200), profileCount: 2, mine: true, platform: "ios"),
        ], limit: 3, used: 2, unlinkAvailableAt: nil, unlinkCooldownSeconds: 604_800, offlineWorkSeconds: 604_800, phoneLimit: 3, phonesUsed: 1)
        let signedIn = LicenseModel(preview: record, state: LicenseState(mode: .full, entitlement: p, check: .valid(p), banners: [],
                                                                         allowedProfilesHere: 38, worksWithoutServerUntil: p.graceEndsAt, now: now),
                                    devices: devices)
        let signedOut = LicenseModel(preview: AccountRecord(), state: LicenseState(mode: .notSignedIn, entitlement: nil, check: nil,
                                                                                    banners: [.notSignedIn], allowedProfilesHere: 0,
                                                                                    worksWithoutServerUntil: nil, now: now))
        // The same Mac, its account a key's: no email, so Lumen warns itself (§17).
        var keyRecord = record
        keyRecord.signedInWith = .key
        keyRecord.session = nil
        let signedInWithKey = LicenseModel(preview: keyRecord, state: LicenseState(mode: .full, entitlement: p, check: .valid(p), banners: [],
                                                                                    allowedProfilesHere: 38, worksWithoutServerUntil: p.graceEndsAt,
                                                                                    now: now))
        // An email linked to the key's purchase (§11.1): a session for the account screen, letters too.
        var linkedRecord = keyRecord
        linkedRecord.emailLinked = true
        linkedRecord.session = record.session
        let keyWithEmail = LicenseModel(preview: linkedRecord, state: LicenseState(mode: .full, entitlement: p, check: .valid(p), banners: [],
                                                                                    allowedProfilesHere: 38, worksWithoutServerUntil: p.graceEndsAt,
                                                                                    now: now), devices: devices)
        return (signedOut, signedIn, signedInWithKey, keyWithEmail)
    }

    /// The setup screen's other way, a picture a step: where the vault is (with a restore that was
    /// not finished), the account's vaults — two to choose from and one a newer version wrote — the
    /// server's answers that are no list (sync not in the plan, a new device held, no vault), a
    /// server of one's own, the master password and a wrong one, the vault coming and a run cut
    /// short, and the vault here with a profile whose settings never reached the place.
    private static func restoreFlow(into folder: URL, model: AppModel) async -> Int {
        var problems = 0
        let made = Date(timeIntervalSince1970: 1_773_316_800)
        let now = Date()
        let first = RestoreModel.Candidate(vaultID: UUID(uuidString: "6F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F1")!, createdAt: made,
                                           changedAt: now.addingTimeInterval(-26 * 3_600), passwordChanged: true)
        let second = RestoreModel.Candidate(vaultID: UUID(uuidString: "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")!,
                                            createdAt: made.addingTimeInterval(190 * 86_400), changedAt: now.addingTimeInterval(-41 * 86_400))
        let newer = RestoreModel.Candidate(vaultID: UUID(uuidString: "11111111-2222-4333-8444-555555555555")!, createdAt: nil,
                                           changedAt: now.addingTimeInterval(-2 * 86_400), problem: L("restore.vault.newer"))
        let names = ["Work", "Shop 1", "Shop 2", "Shop 3", "Mail", "Ads", "Bank", "Travel", "News", "Forum", "Market", "Support"]
        let cut = errorText(CoreError.io("sync request failed: The network connection was lost."))
        let samples: [(name: String, sample: RestoreModel, height: CGFloat)] = [
            ("launch-restore-source",
             RestoreModel(sample: .source, unfinished: [VaultRestore.Unfinished(vaultID: first.vaultID, createdAt: made, bytes: 41_300_000)]), 860),
            ("launch-restore-account",
             RestoreModel(sample: .account, place: .account, account: .vaults([first, second, newer]), selected: first.vaultID), 900),
            ("launch-restore-not-in-plan", RestoreModel(sample: .account, place: .account, account: .state(.notInPlan)), 820),
            ("launch-restore-on-hold",
             RestoreModel(sample: .account, place: .account, account: .state(.onHold(until: now.addingTimeInterval(3 * 86_400)))), 780),
            ("launch-restore-no-vaults", RestoreModel(sample: .account, place: .account, account: .state(.noVaults)), 780),
            ("launch-restore-signed-out", RestoreModel(sample: .account, place: .account, account: .state(.signedOut)), 780),
            ("launch-restore-server", RestoreModel(sample: .server), 900),
            ("launch-restore-password", RestoreModel(sample: .password, place: .account, candidate: first), 900),
            ("launch-restore-wrong-password",
             RestoreModel(sample: .password, place: .folder(path: "/Volumes/NAS/lumen"), candidate: second, problem: L("restore.password.wrong")), 940),
            ("launch-restore-bringing",
             RestoreModel(sample: .bringing, place: .account, candidate: first, profileNames: names,
                          progress: VaultRestore.Progress(listed: 61, fetched: 21, bytes: 12_400_000, alreadyHere: 13), continued: true), 820),
            ("launch-restore-interrupted",
             RestoreModel(sample: .bringing, place: .account, candidate: first, profileNames: names, interrupted: cut), 820),
            ("launch-restore-done",
             RestoreModel(sample: .done, place: .account, summary: .init(profiles: 12, withoutSettings: ["Shop 3"], place: .account)), 900),
        ]
        for entry in samples {
            problems += await Shot(name: entry.name, size: CGSize(width: 1180, height: entry.height), edges: true) {
                LockBackdrop { SetupView(restoring: entry.sample).environmentObject(model) }
            }.capture(into: folder)
        }
        return problems
    }

    private static func settings(into folder: URL, model: AppModel) async -> Int {
        var problems = 0
        for section in SettingsSection.allCases where section != .updates {
            problems += await Shot(name: "settings-\(section.rawValue)", size: SettingsView.size, edges: true) {
                SettingsView(section: section).environmentObject(model)
            }.capture(into: folder)
        }
        // The search, with a setting's name typed: the pages that answer, each with the setting it
        // found, and that setting's row marked on its page (SettingsSearch).
        problems += await Shot(name: "settings-search", size: SettingsView.size, edges: true) {
            SettingsView(section: .behavior, search: L("settings.behavior.zoom")).environmentObject(model)
        }.capture(into: folder)
        // "OpenVPN" typed: Proxies, with Add a proxy, a link or OpenVPN marked.
        problems += await Shot(name: "settings-search-openvpn", size: SettingsView.size, edges: true) {
            SettingsView(section: .proxies, search: "OpenVPN").environmentObject(model) // l10n: not text
        }.capture(into: folder)
        // The command palette with the same typed: the single setting, and the page it is on.
        problems += await Shot(name: "palette-setting", size: CommandPaletteView.size, titled: false) {
            CommandPaletteView(commands: paletteSample(sampleRows()), query: L("settings.behavior.zoom"))
                .environment(\.appModelForCommands, model)
        }.capture(into: folder)
        // A Mac whose Safari runs a newer engine than profiles, on whatever runner this is.
        EngineWarning.standIn = EngineWarning.Facts(safari: "27.2", engine: "26.6.2", macOS: 26) // l10n: not text
        problems += await Shot(name: "settings-about-engines", size: SettingsView.size, edges: true) {
            SettingsView(section: .about).environmentObject(model)
        }.capture(into: folder)
        EngineWarning.standIn = nil
        let configuration = AppUpdater.Configuration(
            feed: URL(string: "https://updates.example/lumen/appcast.json")!, keys: [:], version: "0.1.0",
            build: BuildVersion("1")!, bundleIdentifier: "io.lumenbrowser.Lumen",
            app: URL(fileURLWithPath: "/Applications/Lumen.app"),
            staging: URL(fileURLWithPath: "/nonexistent/updates"))
        let item = AppcastItem(
            version: "0.2.0", build: "2", minimumSystemVersion: "14.0",
            url: URL(string: "https://updates.example/lumen/Lumen-0.2.0.zip")!, length: 48_210_944,
            sha256: String(repeating: "0", count: 64), keyID: "0123456789abcdef", edSignature: Data(count: 64),
            publishedAt: Date().addingTimeInterval(-2 * 3600),
            notes: "• Safari's chrome: the proxy hook holds on macOS 27.\n• Proxies: a proxy that stays silent after the connection is named as such.\n"
                + "• Files a newer version wrote are refused, never written over.")
        let ready = AppUpdater(preview: .ready(item), configuration: configuration)
        // The account (docs/LICENSING.md): the sign-in with an email and with a key, and Settings ›
        // Account with a plan running — the contract's texts word for word.
        let licenses = previewLicenses()
        problems += await Shot(name: "account-sign-in", size: CGSize(width: 560, height: 780), titled: false) {
            SignInFlow(license: licenses.signedOut, onFinished: {}).environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "account-sign-in-key", size: CGSize(width: 560, height: 780), titled: false) {
            SignInFlow(license: licenses.signedOut, onFinished: {}, method: .key,
                       keyText: "LMK-0123-4567-89AB-CDEF-GHJK-MNMT").environmentObject(model) // l10n: not text
        }.capture(into: folder)
        // The password right, the letter's code first (§5.2): sent a minute ago, two resends left, the
        // next one in a minute — the texts as v2026.11.04 has them.
        let sent = Date().addingTimeInterval(-60)
        let code = LoginCode(challenge: ServerToken("lmc_preview"), codeAttempts: 5, codeSentAt: sent, codeExpiresAt: sent.addingTimeInterval(900),
                             resendAvailableAt: Date().addingTimeInterval(60), resendsLeft: 2)
        problems += await Shot(name: "account-sign-in-code", size: CGSize(width: 560, height: 780), titled: false) {
            SignInFlow(license: licenses.signedOut, onFinished: {}, step: .code, loginCode: code).environmentObject(model)
        }.capture(into: folder)
        // Every banner of the license above the profiles (§8.5), as each reads: the period's end a
        // week and a day ahead (the owner: above all for an account with a key, which gets no
        // letters), grace, the period ended, not signed in, revoked, the clock, a trial.
        let now = Date()
        let shown: [(license: LicenseModel, banner: LicenseBanner)] = [
            (licenses.signedIn, .periodEnding(owner: true, endsAt: now.addingTimeInterval(7 * 86_400), final: false)),
            (licenses.signedInWithKey, .periodEnding(owner: true, endsAt: now.addingTimeInterval(7 * 86_400), final: false)),
            (licenses.signedIn, .periodEnding(owner: true, endsAt: now.addingTimeInterval(86_400), final: true)),
            (licenses.signedInWithKey, .periodEnding(owner: true, endsAt: now.addingTimeInterval(86_400), final: true)),
            (licenses.signedIn, .grace(outdated: false, lastSuccessAt: now.addingTimeInterval(-5 * 86_400), until: now.addingTimeInterval(2 * 86_400))),
            (licenses.signedIn, .periodEnded(owner: true, endedAt: now.addingTimeInterval(-86_400))),
            (licenses.signedOut, .notSignedIn),
            (licenses.signedOut, .deviceRevoked),
            (licenses.signedIn, .clockSkew(seconds: 11 * 60)),
            (licenses.signedIn, .trialStarted(until: now.addingTimeInterval(7 * 86_400))),
            // Export only after the grace, and without a document that checks (v2026.11.04's texts).
            (licenses.signedIn, .expired(outdated: false, lastSuccessAt: now.addingTimeInterval(-9 * 86_400))),
            (licenses.signedIn, .unverified),
            // The app's own (the owner, 3 November): renewals failing for two days, the document's
            // last two days ahead, then the grace.
            (licenses.signedIn, .renewalFailing(since: now.addingTimeInterval(-2 * 86_400), reason: .noAnswer, status: nil,
                                                until: now.addingTimeInterval(5 * 86_400))),
        ]
        // Pictures of five at most: a window no taller than CI's screen (run 594 cut the tenth).
        for (part, range) in [("license-banners", 0..<5), ("license-banners-2", 5..<10), ("license-banners-3", 10..<shown.count)] {
            problems += await Shot(name: part, size: CGSize(width: 1000, height: 560), edges: true) {
                ZStack(alignment: .topLeading) {
                    Theme.surface.ignoresSafeArea()
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(range), id: \.self) { index in
                            LicenseBannerView(license: shown[index].license, banner: shown[index].banner)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 56)
                }
                .environment(\.colorScheme, .dark)
                .environmentObject(model)
            }.capture(into: folder)
        }
        // Signed in, in the Settings window as the app shows it: a bare scroll view did not reach
        // the window's edges (CI run 585's edge check).
        problems += await Shot(name: "account-page", size: SettingsView.size, edges: true) {
            SettingsView(section: .account, previewLicense: licenses.signedIn).environmentObject(model)
        }.capture(into: folder)
        // A profile's Dock tile: its letters, and the flag of the country its proxy exits in.
        for (name, country) in [("dock-icon-flag", "DE" as String?), ("dock-icon-letters", nil)] {
            if let tiff = DockIcon.image(initials: 2, of: "North wind", country: country)?.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: folder.appendingPathComponent(name + ".png"))
            }
        }
        // Signed in with a key alone: the subscription's reminders, offered again here; the key not at
        // hand — the field that asks for it (`key.devices_need_key`); linking an email, a new key (§11.1).
        problems += await Shot(name: "account-page-key", size: SettingsView.size, edges: true) {
            SettingsView(section: .account, previewLicense: licenses.signedInWithKey).environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "account-page-key-email", size: SettingsView.size, edges: true) {
            SettingsView(section: .account, previewLicense: licenses.keyWithEmail).environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "sheet-email-link", size: CGSize(width: 500, height: 660), titled: false) {
            EmailLinkSheet(license: licenses.signedInWithKey, close: {}).environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "sheet-key-replace", size: CGSize(width: 500, height: 600), titled: false) {
            KeyReplaceSheet(license: licenses.signedInWithKey, label: "", close: {}).environmentObject(model)
        }.capture(into: folder)
        // The new key as it is shown once after a replacement — the server's test vector, not a key.
        if let shownKey = AccountKey(typed: "LMK-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZWB") { // l10n: not text
            problems += await Shot(name: "key-replaced", size: CGSize(width: 500, height: 220), titled: false) {
                VStack(alignment: .leading, spacing: 16) {
                    Text(L("contract.key.replaced"))
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    NewKeyView(key: shownKey)
                    Spacer(minLength: 0)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Theme.raised)
                .environment(\.colorScheme, .dark)
            }.capture(into: folder)
        }
        problems += await Shot(name: "settings-updates-ready", size: SettingsView.size, edges: true) {
            SettingsView(section: .updates, previewUpdater: ready).environmentObject(model)
        }.capture(into: folder)
        let upToDate = AppUpdater(preview: .upToDate(checkedAt: Date().addingTimeInterval(-25 * 60)), configuration: configuration,
                                  automaticChecks: false, installPolicy: .notifyOnly)
        problems += await Shot(name: "settings-updates-up-to-date", size: SettingsView.size, edges: true) {
            SettingsView(section: .updates, previewUpdater: upToDate).environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "settings-updates-unavailable", size: SettingsView.size, edges: true) {
            SettingsView(section: .updates).environmentObject(model)
        }.capture(into: folder)
        return problems
    }

    /// The room a sheet has in the narrowest Profiles window (`sheetFrame`), and a sheet's size there.
    static let narrowRoom = SheetRoomProvider.room(in: CGSize(width: ProfilesScreen.minimumWindowWidth, height: RootView.minimumHeight))

    static func narrow(_ size: CGSize) -> CGSize {
        CGSize(width: min(size.width, narrowRoom.width), height: min(size.height, narrowRoom.height))
    }

    private static func run(into folder: URL) async -> Int {
        var problems = 0
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            print("FAIL cannot create \(folder.path): \(error)")
            return 1
        }
        NSApp.activate(ignoringOtherApps: true)
        if ProcessInfo.processInfo.environment["PB_SNAPSHOTS_ONLY"] == "welcome" {
            return await welcome(into: folder)
        }
        // The update's windows alone, for a quick look (a scratch run of CI): PB_SNAPSHOTS_ONLY=updates.
        if ProcessInfo.processInfo.environment["PB_SNAPSHOTS_ONLY"] == "onboarding" {
            let license = previewLicenses().signedOut
            let model = AppModel(accountModel: license)
            var failures = await firstRun(into: folder, model: model)
            failures += await Shot(name: "webrtc-approval", size: CGSize(width: 600, height: 640), titled: false) {
                NetworkGuardSettingsView(networkGuard: NetworkGuard(previewing: .awaitingApproval))
            }.capture(into: folder)
            failures += await Shot(name: "webrtc-approval-switch", size: CGSize(width: 600, height: 300), titled: false) {
                NetworkGuardWalkthrough(step: .permission)
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.raised)
            }.capture(into: folder)
            failures += await Shot(name: "first-sign-in", size: CGSize(width: 1180, height: 820), edges: true) {
                LockBackdrop { SignInFlow(license: license, onFinished: {}, standalone: false).environmentObject(model) }
            }.capture(into: folder)
            return failures
        }
        if ProcessInfo.processInfo.environment["PB_SNAPSHOTS_ONLY"] == "country-backdrops" {
            return countryBackdrops(into: folder)
        }
        if ProcessInfo.processInfo.environment["PB_SNAPSHOTS_ONLY"] == "updates" { return await updateWindows(into: folder) }
        if ProcessInfo.processInfo.environment["PB_SNAPSHOTS_ONLY"] == "vm-tools" { return await guestToolsNotice(into: folder) }
        if ProcessInfo.processInfo.environment["PB_SNAPSHOTS_ONLY"] == "vm-onboarding" {
            return await machineOnboarding(into: folder)
        }
        if ProcessInfo.processInfo.environment["PB_SNAPSHOTS_ONLY"] == "vm-resources" {
            return await machineResources(into: folder)
        }
        if ProcessInfo.processInfo.environment["PB_SNAPSHOTS_ONLY"] == "vm-list-scale" {
            return await largeMachineList(into: folder)
        }
        if ProcessInfo.processInfo.environment["PB_SNAPSHOTS_ONLY"] == "vm-list" {
            var failures = await machinesList(into: folder)
            failures += await Shot(name: "vm-clipboard-setting", size: CGSize(width: 570, height: 110), titled: false) {
                EditorToggle(L("vm.editor.clipboard"), detail: L("vm.editor.clipboard.detail"), isOn: .constant(false))
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.surface)
            }.capture(into: folder)
            return failures
        }
        let rows = sampleRows()
        let clicks = ClickLog()
        var actions = ProfileActions()
        actions.newProfile = { clicks.newProfile += 1 }
        actions.lock = { clicks.lock += 1 }

        // The Profiles window, wide enough for every column.
        let profiles = Shot(name: "profiles", size: CGSize(width: 1180, height: 740), edges: true) {
            ProfilesPreview(rows: rows, sync: .synced(Date().addingTimeInterval(-4 * 60)), actions: actions)
        }
        problems += await profiles.capture(into: folder) { window in
            await clickTest(window, clicks: clicks)
        }
        problems += await Shot(name: "profiles-narrow", size: CGSize(width: ProfilesScreen.minimumWindowWidth, height: 620), edges: true) {
            ProfilesPreview(rows: rows, sync: .off, isWorking: true)
        }.capture(into: folder)
        problems += await Shot(name: "profiles-proxied", size: CGSize(width: 1180, height: 560), edges: true) {
            ProfilesPreview(rows: rows, filter: .proxied, sync: .attention(.failed))
        }.capture(into: folder)
        // The list by name (the Name column's title says so, with its arrow), and the sidebar's
        // "Proxy not working": the profiles whose proxy did not answer.
        problems += await Shot(name: "profiles-by-name", size: CGSize(width: 1180, height: 620), edges: true) {
            ProfilesPreview(rows: rows, order: .name)
        }.capture(into: folder)
        problems += await Shot(name: "profiles-proxy-failing", size: CGSize(width: 1180, height: 560), edges: true) {
            ProfilesPreview(rows: rows, filter: .proxyFailing)
        }.capture(into: folder)
        // Tags for a selection (the bar's "Tags…"): one to add, one of theirs marked to be removed.
        let tagged = [rows[1], rows[3], rows[6], rows[8]].map { ProfileTagsPanel.Profile(name: $0.name, tags: $0.tags) }
        problems += await Shot(name: "sheet-profile-tags", size: CGSize(width: 520, height: 400), titled: false) {
            ProfileTagsPanel(profiles: tagged, knownTags: ["ads", "clients", "DE", "mobile", "NL", "Q4 campaign", "warm-up"],
                             added: ["Q4 campaign"], removing: ["warm-up"])
                .environment(\.tagColors, sampleTagColors)
        }.capture(into: folder)
        // The inspector: one profile (Northwind), one whose settings cannot be read (R1: said there
        // too, and it does not start), several, and over the list in a window too narrow for both.
        let northwind = rows[1].id
        let inspected = inspectorSample()
        let info: (UUID) -> InspectorInfo = { $0 == northwind ? inspected : InspectorInfo() }
        // With the banner of a profile whose proxy does not work (Marketplace US), as the design has it.
        let banner = ProxyProblemBanner.Item(title: String(format: L("proxyProblem.title.notStarted"), rows[8].name),
                                             text: String(format: L("proxyProblem.subtitle.notStarted"), "us-dal.proxy.example:1080"), // l10n: not text
                                             notStarted: true, more: 0)
        problems += await Shot(name: "profiles-inspector", size: CGSize(width: 1400, height: 860), edges: true) {
            ProfilesPreview(rows: rows, sync: .synced(Date().addingTimeInterval(-4 * 60)), showsInspector: true,
                            selected: [northwind], inspectorInfo: info, proxyProblem: banner)
        }.capture(into: folder)
        // The control: the same inspector alone, in a window without a title bar. Drawn here and not
        // in the window above, the title bar's band is what hides it (CI run 555: the panel empty).
        problems += await Shot(name: "inspector-alone", size: CGSize(width: ProfilesScreen.inspectorWidth, height: 760), titled: false) {
            ProfileInspectorView(row: rows[1], info: inspected, actions: ProfileActions(), guardReady: true)
                .background(Theme.sidebar)
        }.capture(into: folder)
        // The whole inspector, taller than a window shows of it at once: its links and, at its end,
        // the WebDriver address. And with the automation API off: no address, a row that leads
        // to its settings.
        let whole = CGSize(width: ProfilesScreen.inspectorWidth, height: 1500)
        problems += await Shot(name: "inspector-whole", size: whole, titled: false) {
            ProfileInspectorView(row: rows[1], info: inspected, actions: ProfileActions(), guardReady: true)
                .background(Theme.sidebar)
        }.capture(into: folder)
        let apiOff: InspectorInfo = {
            var info = inspected
            info.webDriver = .apiOff
            return info
        }()
        problems += await Shot(name: "inspector-whole-api-off", size: whole, titled: false) {
            ProfileInspectorView(row: rows[1], info: apiOff, actions: ProfileActions(), guardReady: true)
                .background(Theme.sidebar)
        }.capture(into: folder)
        problems += await Shot(name: "profiles-inspector-unreadable", size: CGSize(width: 1400, height: 860), edges: true) {
            ProfilesPreview(rows: rows, showsInspector: true, selected: [rows[7].id])
        }.capture(into: folder)
        problems += await Shot(name: "profiles-inspector-several", size: CGSize(width: 1400, height: 860), edges: true) {
            ProfilesPreview(rows: rows, showsInspector: true, selected: [rows[1].id, rows[3].id, rows[5].id])
        }.capture(into: folder)
        problems += await Shot(name: "profiles-inspector-over", size: CGSize(width: 1180, height: 740), edges: true) {
            ProfilesPreview(rows: rows, showsInspector: true, selected: [northwind], inspectorInfo: info)
        }.capture(into: folder)
        // The narrowest window: no room for the compact list beside the inspector, which lies over
        // the list, opaque.
        problems += await Shot(name: "profiles-inspector-narrowest", size: CGSize(width: ProfilesScreen.minimumWindowWidth, height: 620), edges: true) {
            ProfilesPreview(rows: rows, showsInspector: true, selected: [northwind], inspectorInfo: info)
        }.capture(into: folder)
        // The list after a profile's window closed (the owner, 1 November: blank until scrolled up).
        problems += await listAfterReturn(into: folder)
        // The command palette (⌘K), as it opens and with something typed.
        let paletteCommands = paletteSample(rows)
        problems += await Shot(name: "palette", size: CommandPaletteView.size, titled: false) {
            CommandPaletteView(commands: paletteCommands)
        }.capture(into: folder)
        problems += await Shot(name: "palette-search", size: CommandPaletteView.size, titled: false) {
            CommandPaletteView(commands: paletteCommands, query: "north")
        }.capture(into: folder)
        // The app's help (HelpView), as the sidebar's Help, the scenario editor's Commands and the
        // automation settings open it: a page of steps and code, the commands' table, the requests'.
        for topic in [HelpTopic.scenarios, .commands, .api, .webdriver, .codes, .check] {
            problems += await Shot(name: "help-\(topic.rawValue)", size: CGSize(width: 1040, height: 760)) {
                HelpView(topic: .constant(topic))
            }.capture(into: folder)
        }
        // A profile's window that is not Safari's: what its chip's popover says, for a structural
        // piece missing and for the sandboxed build (SimplifiedModeNotice).
        problems += await Shot(name: "simplified-mode", size: CGSize(width: 360, height: 290), titled: false) {
            SimplifiedModeExplanation(reason: .missingPieces(["BrowserWindowController"]))
        }.capture(into: folder)
        problems += await Shot(name: "simplified-mode-sandboxed", size: CGSize(width: 360, height: 260), titled: false) {
            SimplifiedModeExplanation(reason: .sandboxed)
        }.capture(into: folder)
        // Whose window it is, in Safari's own window: the profile's chip as the end of Safari's
        // toolbar carries it, on a light toolbar and on a dark one (SafariProfileMarker).
        problems += await Shot(name: "safari-profile-marker", size: CGSize(width: 760, height: 104), titled: false) {
            SafariProfileMarkerPreview()
        }.capture(into: folder)
        // What sites see: before a snapshot, its differences, every signal, and Safari silent.
        func seen(comparedWithSafari: Bool = true) -> WhatSitesSee {
            let snapshot = WhatSitesSee(profileID: UUID(), manager: { nil }, launch: { _ in })
            let sample = whatSitesSeeSample()
            snapshot.show(SiteComparison.compare(profile: sample.profile, safari: comparedWithSafari ? sample.safari : nil),
                          comparedWithSafari: comparedWithSafari, takenAt: Date(timeIntervalSince1970: 1_793_000_000))
            return snapshot
        }
        // The profile's check: before it is run; with things to look at — one of them fixed and
        // waiting for a restart —; and all in order.
        func checked(_ findings: [ProfileCheck.Finding], fixed: Set<ProfileCheck.Fix> = []) -> (WhatSitesSee) -> ProfileCheckRun {
            { taken in
                let run = ProfileCheckRun(profileID: taken.profileID, snapshot: taken, environment: { nil })
                if !findings.isEmpty { run.show(findings, at: Date(timeIntervalSince1970: 1_793_000_000), fixesMade: fixed) }
                return run
            }
        }
        var inOrder = ProfileCheck.Facts(configuration: ProfileConfiguration(proxy: ProxySettings(kind: .socks5, host: "203.0.113.7", port: 1080)),
                                         hostSafariVersion: "26.6.2", webRTC: .throughProxy)
        inOrder.page = ProfileCheck.Page(timeZone: "Europe/Berlin", language: "de-DE",
                                         userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.6 Safari/605.1.15",
                                         screen: .init(width: 1512, height: 982), window: .init(width: 1280, height: 800))
        inOrder.exit = ProxyLocation(timeZoneIdentifier: "Europe/Berlin", countryCode: "DE", proxyEndpoint: "socks5://203.0.113.7:1080",
                                     exitIP: "203.0.113.7")
        inOrder.exitCoordinate = .init(latitude: 52.52, longitude: 13.40)
        inOrder.lookupAnswered = true
        inOrder.network = .init()
        var toLookAt = inOrder
        toLookAt.configuration.timeZoneIdentifier = "America/New_York"
        toLookAt.configuration.languageOverride = "ru-RU"
        toLookAt.configuration.geolocation = .fixed(latitude: 40.71, longitude: -74.0, accuracyMeters: 25)
        toLookAt.page?.timeZone = "America/New_York"
        toLookAt.page?.language = "ru-RU"
        toLookAt.page?.userAgent = inOrder.page?.userAgent?.replacingOccurrences(of: "Version/26.6", with: "Version/18.4")
        toLookAt.network = nil
        let checkedAt = Date(timeIntervalSince1970: 1_793_000_000)
        problems += await Shot(name: "profile-check-empty", size: WhatSitesSeeView.size, titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: seen(), check: checked([]))
        }.capture(into: folder)
        // While it runs — its second step — and a check that could not be made.
        func stopped(at step: ProfileCheckRun.Step) -> (WhatSitesSee) -> ProfileCheckRun {
            { taken in
                let run = ProfileCheckRun(profileID: taken.profileID, snapshot: taken, environment: { nil })
                run.show(step: step)
                return run
            }
        }
        problems += await Shot(name: "profile-check-running", size: WhatSitesSeeView.size, titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: seen(), check: stopped(at: .exit))
        }.capture(into: folder)
        problems += await Shot(name: "profile-check-failed", size: WhatSitesSeeView.size, titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: seen(), check: stopped(at: .failed(L("whatSites.error.profileSilent"))))
        }.capture(into: folder)
        problems += await Shot(name: "profile-check", size: WhatSitesSeeView.size, titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: seen(),
                             check: checked(ProfileCheck.findings(toLookAt, now: checkedAt), fixed: [.timeZoneFromConnection]), showProxy: {})
        }.capture(into: folder)
        problems += await Shot(name: "profile-check-ok", size: WhatSitesSeeView.size, titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: seen(), check: checked(ProfileCheck.findings(inOrder, now: checkedAt)))
        }.capture(into: folder)
        problems += await Shot(name: "narrow-profile-check", size: narrow(WhatSitesSeeView.size), titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: seen(),
                             check: checked(ProfileCheck.findings(toLookAt, now: checkedAt))).environment(\.sheetRoom, narrowRoom)
        }.capture(into: folder)
        problems += await Shot(name: "what-sites-see-empty", size: WhatSitesSeeView.size, titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: WhatSitesSee(profileID: UUID(), manager: { nil }, launch: { _ in }))
        }.capture(into: folder)
        problems += await Shot(name: "what-sites-see", size: WhatSitesSeeView.size, titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: seen())
        }.capture(into: folder)
        problems += await Shot(name: "what-sites-see-all", size: WhatSitesSeeView.size, titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: seen(), onlyDifferences: false)
        }.capture(into: folder)
        problems += await Shot(name: "what-sites-see-no-safari", size: WhatSitesSeeView.size, titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: seen(comparedWithSafari: false), onlyDifferences: false)
        }.capture(into: folder)
        problems += await Shot(name: "narrow-what-sites-see", size: narrow(WhatSitesSeeView.size), titled: false) {
            WhatSitesSeeView(name: "Northwind", snapshot: seen()).environment(\.sheetRoom, narrowRoom)
        }.capture(into: folder)
        // The same sheet shown for real, by a window of the narrowest Profiles window's size that
        // gives its sheets their room as RootView does: the sheet lies within the window. The
        // control, a window that does not, shows the sheet at the size it asks for, cut by the
        // window: the check can tell the two apart.
        for givesRoom in [true, false] {
            let name = givesRoom ? "narrow-window-sheet" : "narrow-window-sheet-control"
            problems += await Shot(name: name, size: CGSize(width: ProfilesScreen.minimumWindowWidth, height: RootView.minimumHeight)) {
                SheetHost(givesRoom: givesRoom) {
                    WhatSitesSeeView(name: "Northwind", snapshot: seen())
                }
            }.capture(into: folder) { window in
                await sheetFitTest(window, name: name, givesRoom: givesRoom, into: folder)
            }
        }
        // A tag chosen in the sidebar; the search also finds a profile by its tags and notes.
        problems += await Shot(name: "profiles-tag", size: CGSize(width: 1180, height: 560), edges: true) {
            ProfilesPreview(rows: rows, filter: .tag("ads"), sync: .off)
        }.capture(into: folder)
        problems += await Shot(name: "profiles-search-notes", size: CGSize(width: 1180, height: 520), edges: true) {
            ProfilesPreview(rows: rows, search: "renews", sync: .off)
        }.capture(into: folder)
        problems += await Shot(name: "profiles-empty", size: CGSize(width: 1180, height: 640), edges: true) {
            ProfilesPreview(rows: [], sync: .notYet)
        }.capture(into: folder)
        // The profile index missing, or unreadable, with the profiles' folders kept (never "no
        // profiles yet"); and profile folders a restored, older index does not list.
        let vaultPath = "~/Library/Application Support/Lumen"
        problems += await Shot(name: "profiles-index-missing", size: CGSize(width: 1180, height: 640), edges: true) {
            ProfilesPreview(rows: [], sync: .off, indexNotice: AppModel.IndexNotice(kind: .missing, folders: 12, vaultPath: vaultPath))
        }.capture(into: folder)
        problems += await Shot(name: "profiles-index-unreadable", size: CGSize(width: 1180, height: 640), edges: true) {
            ProfilesPreview(rows: [], sync: .off, indexNotice: AppModel.IndexNotice(kind: .unreadable, folders: 12, vaultPath: vaultPath))
        }.capture(into: folder)
        problems += await Shot(name: "profiles-index-unlisted", size: CGSize(width: 1180, height: 740), edges: true) {
            ProfilesPreview(rows: rows, sync: .off, indexNotice: AppModel.IndexNotice(kind: .unlisted, folders: 3, vaultPath: vaultPath))
        }.capture(into: folder)
        problems += await Shot(name: "profiles-index-taken-in", size: CGSize(width: 1180, height: 740), edges: true) {
            ProfilesPreview(rows: rows, sync: .off, indexNotice: AppModel.IndexNotice(kind: .takenIn, folders: 2, vaultPath: vaultPath))
        }.capture(into: folder)
        // Deleted profiles whose folders are kept (R3): one to bring back or remove, one brought back
        // (its old folder kept until removed), one whose folder cannot be read (the Finder only).
        problems += await Shot(name: "profiles-deleted-kept", size: CGSize(width: 1180, height: 900), edges: true) {
            ProfilesPreview(rows: rows, sync: .off, keptDeleted: [
                .init(id: UUID(), name: "Retail Audit", createdAt: Date().addingTimeInterval(-40 * 86_400)),
                .init(id: UUID(), name: "Fall Promo", createdAt: Date().addingTimeInterval(-90 * 86_400), broughtBack: true),
                .init(id: UUID(), name: nil, createdAt: nil)])
        }.capture(into: folder)
        // Several things to say at once (the owner and the designer, 1 November): the most important
        // shows, "2 more" opens the others in the same order — the index, the proxy, the kept folders.
        let threeAtOnce = ProxyProblemBanner.Item(title: String(format: L("proxyProblem.title.notStarted"), rows[8].name),
                                                  text: String(format: L("proxyProblem.subtitle.notStarted"), "us-dal.proxy.example:1080"), // l10n: not text
                                                  notStarted: true, more: 2)
        let keptOne: [ProfileRepository.KeptDeletedProfile] = [
            .init(id: UUID(), name: "Retail Audit", createdAt: Date().addingTimeInterval(-40 * 86_400))]
        let unlisted = AppModel.IndexNotice(kind: .unlisted, folders: 3, vaultPath: vaultPath)
        problems += await Shot(name: "profiles-banners", size: CGSize(width: 1180, height: 640), edges: true) {
            ProfilesPreview(rows: rows, sync: .off, indexNotice: unlisted, keptDeleted: keptOne, proxyProblem: threeAtOnce)
        }.capture(into: folder)
        problems += await Shot(name: "profiles-banners-open", size: CGSize(width: 1180, height: 900), edges: true) {
            ProfilesPreview(rows: rows, sync: .off, indexNotice: unlisted, keptDeleted: keptOne, proxyProblem: threeAtOnce,
                            bannersExpanded: true)
        }.capture(into: folder)
        // The network guard's notice at the foot (the lead, 7 November): the longest text, the
        // restart's, at the narrowest window, and one with the banners above it.
        problems += await Shot(name: "profiles-guard-restart", size: CGSize(width: ProfilesScreen.minimumWindowWidth, height: 620),
                               edges: true) {
            ProfilesPreview(rows: rows, sync: .off, guardNotice: .restartNeeded)
        }.capture(into: folder)
        problems += await Shot(name: "profiles-engines", size: CGSize(width: ProfilesScreen.minimumWindowWidth, height: 620), edges: true) {
            ProfilesPreview(rows: rows, sync: .off,
                            engineWarning: EngineWarning.Facts(safari: "27.2", engine: "26.6.2", macOS: 26)) // l10n: not text
        }.capture(into: folder)
        // After an update, the launch it made says which version runs now (the lead, 7 November).
        problems += await Shot(name: "profiles-updated", size: CGSize(width: ProfilesScreen.minimumWindowWidth, height: 620), edges: true) {
            ProfilesPreview(rows: rows, sync: .off, updatedTo: "0.1.5") // l10n: not text
        }.capture(into: folder)
        // A newer version is out and ready: the sidebar's row says so while it waits.
        problems += await Shot(name: "profiles-update-offer", size: CGSize(width: 1180, height: 740), edges: true) {
            ProfilesPreview(rows: rows, sync: .off, pendingUpdate: UpdateOffer(version: "0.1.9", stage: .ready)) // l10n: not text
        }.capture(into: folder)
        problems += await updateWindows(into: folder)
        problems += await Shot(name: "profiles-guard-banners", size: CGSize(width: 1180, height: 640), edges: true) {
            ProfilesPreview(rows: rows, sync: .off, indexNotice: unlisted, proxyProblem: threeAtOnce, guardNotice: .notInstalled)
        }.capture(into: folder)
        problems += await Shot(name: "profiles-no-matches", size: CGSize(width: 1180, height: 520), edges: true) {
            ProfilesPreview(rows: rows, search: "zzz", sync: .syncing)
        }.capture(into: folder)
        // The profile editor: one screen, a picture opened on each of its parts (sheets have no
        // title bar).
        let draft = sampleDraft()
        var newProfile = ProfileDraft()
        newProfile.name = String(format: L("editor.defaultName"), 8)
        var labelled = draft
        labelled.tags = ["ads", "US", "warm-up"]
        labelled.notes = "Bought 2026-10 from Example Networks, renews monthly. Two-factor on the phone in the drawer."
        labelled.avatarColor = 5
        labelled.avatarLetters = "NW"
        var directAllowed = newProfile
        directAllowed.name = "Local tools"
        directAllowed.localRequests = .allowed
        var withCookies = newProfile
        withCookies.cookieText = #"[{"domain":".example.org","name":"session","value":"a1b2c3","path":"/","secure":true,"expirationDate":4102444800},{"domain":"","name":"broken"}]"#
        withCookies.readCookieText()
        var namedVersion = draft
        namedVersion.safariVersion = SafariVersions.recent.last
        var location = draft
        location.geoMode = .fixed
        location.latitude = "52.52"
        location.longitude = "13.405"
        location.localeMode = .manual
        location.timeZone = "Europe/Berlin"
        location.language = "de-DE"
        var randomLocale = draft
        randomLocale.localeMode = .random
        randomLocale.timeZone = "Asia/Tokyo"
        randomLocale.language = "ja-JP"
        var ephemeral = draft
        ephemeral.ephemeral = true
        let editors: [(String, ProfileDraft, ProfileEditorForm.Topic, Bool, String?)] = [
            ("editor-profile-new", newProfile, .profile, true, nil),
            ("editor-profile-labelled", labelled, .profile, false, nil),
            ("editor-identity", draft, .identity, false, nil),
            ("editor-identity-safari-version", namedVersion, .identity, false, nil),
            ("editor-location", location, .location, false, nil),
            ("editor-location-random-mismatch", randomLocale, .location, false, nil),
            ("editor-privacy", draft, .privacy, false, nil),
            ("editor-privacy-direct-allowed", directAllowed, .privacy, false, nil),
            ("editor-data-ephemeral", ephemeral, .data, false, L("editor.proxy.error.kindUnknown")),
            ("editor-data-cookies-new", withCookies, .data, true, nil),
        ]
        for (name, sample, topic, isNew, error) in editors {
            problems += await Shot(name: name, size: ProfileEditorForm.size, titled: false) {
                EditorPreview(draft: sample, topic: topic, isNew: isNew, error: error)
            }.capture(into: folder)
        }
        // The versions of the settings a sync kept beside them (R4, R2), one of them unreadable.
        let now = Date()
        func version(_ file: String, _ origin: KeptSettings.Origin, _ device: String?, host: String?, changed: TimeInterval,
                     kept: TimeInterval) -> KeptSettings {
            KeptSettings(file: file, origin: origin, device: device, keptAt: now.addingTimeInterval(-kept),
                         configuration: ProfileConfiguration(proxy: host.map { ProxySettings(kind: .socks5, host: $0, port: 1080) },
                                                             settingsModifiedAt: now.addingTimeInterval(-changed)))
        }
        var unreadableVersion = version("config.bin.conflict-4", .unknown, nil, host: nil, changed: 0, kept: 9 * 86_400)
        unreadableVersion.configuration = nil
        let versions = [version("config.bin.conflict", .thisMac, "MacBook Pro", host: "de.gateway.example", changed: 3 * 86_400, kept: 2 * 86_400),
                        version("config.bin.conflict-2", .otherDevice, nil, host: "nl.gateway.example", changed: 86_400, kept: 3_600),
                        version("config.bin.conflict-3", .restored, "MacBook Pro", host: nil, changed: 30 * 86_400, kept: 600),
                        unreadableVersion]
        problems += await Shot(name: "editor-profile-versions", size: ProfileEditorForm.size, titled: false) {
            EditorPreview(draft: labelled, topic: .profile, isNew: false, error: nil, keptVersions: versions)
        }.capture(into: folder)
        // The editor in the narrowest Profiles window: no taller than the window has room for.
        problems += await Shot(name: "narrow-editor-location", size: narrow(ProfileEditorForm.size), titled: false) {
            EditorPreview(draft: location, topic: .location, isNew: false, error: nil).environment(\.sheetRoom, narrowRoom)
        }.capture(into: folder)
        // The window size, against a sample screen (a 16-inch MacBook Pro's, less menu bar and
        // Dock; a 13-inch's for the one that does not fit).
        var preset = draft
        preset.setWindowSize(.mac(screen: .pro14))
        var random = newProfile
        random.setWindowSize(.custom(width: 1284, height: 806))
        random.windowSizeIsRandom = true
        var tooLarge = draft
        tooLarge.setWindowSize(.mac(screen: .pro16))
        let windows: [(String, ProfileDraft, Bool, CGSize)] = [
            ("editor-window-preset", preset, false, CGSize(width: 1728, height: 1024)),
            ("editor-window-random", random, true, CGSize(width: 1728, height: 1024)),
            ("editor-window-too-large", tooLarge, false, CGSize(width: 1470, height: 862)),
        ]
        for (name, sample, isNew, visible) in windows {
            problems += await Shot(name: name, size: ProfileEditorForm.size, titled: false) {
                EditorPreview(draft: sample, topic: .window, isNew: isNew, visibleScreen: visible)
            }.capture(into: folder)
        }
        problems += await proxyFieldInEditor(into: folder, draft: draft)
        // The other sheets, as they open.
        let model = AppModel()
        if let northwind = sampleSummary(name: "Northwind", id: rows[1].id) {
            problems += await Shot(name: "sheet-passwords-locked", size: CGSize(width: 780, height: 620), titled: false) {
                PasswordListView(profile: northwind).environmentObject(model)
            }.capture(into: folder)
            problems += await Shot(name: "narrow-sheet-passwords-locked", size: narrow(CGSize(width: 780, height: 620)), titled: false) {
                PasswordListView(profile: northwind).environmentObject(model).environment(\.sheetRoom, narrowRoom)
            }.capture(into: folder)
            // A login with a one-time code, at a moment that does not move (RFC 6238's own secret
            // at second 44: the code is 287 082, with sixteen seconds left of thirty), and the
            // part of the editor a code is added in.
            let logins = [
                PasswordEntry(origin: "https://bank.example", username: "alice@example.com", password: "correct horse",
                              note: "Two-step sign-in turned on in November.", updatedAt: Date(timeIntervalSince1970: 1_760_000_000),
                              device: "MacBook Air",
                              totp: OneTimeCode(secret: Data("12345678901234567890".utf8), issuer: "Example Bank", account: "alice@example.com")),
                PasswordEntry(origin: "https://shop.example", username: "alice", password: "battery staple",
                              updatedAt: Date(timeIntervalSince1970: 1_760_000_000)),
            ]
            problems += await Shot(name: "sheet-passwords-code", size: CGSize(width: 780, height: 620), titled: false) {
                PasswordListView(profile: northwind, codeDate: Date(timeIntervalSince1970: 44), sample: logins).environmentObject(model)
            }.capture(into: folder)
            problems += await Shot(name: "sheet-passwords-code-editor", size: CGSize(width: 780, height: 620), titled: false) {
                PasswordListView(profile: northwind, sample: logins, sampleEditing: true).environmentObject(model)
            }.capture(into: folder)
            problems += await Shot(name: "sheet-cookie-import", size: CGSize(width: 680, height: 560), titled: false) {
                CookieImportView(profile: northwind).environmentObject(model)
            }.capture(into: folder)
            problems += await Shot(name: "sheet-cookie-export", size: CGSize(width: 480, height: 400), titled: false) {
                CookieExportView(profile: northwind).environmentObject(model)
            }.capture(into: folder)
            problems += await Shot(name: "sheet-profile-export", size: CGSize(width: 480, height: 420), titled: false) {
                ProfileExportView(profile: northwind).environmentObject(model)
            }.capture(into: folder)
            problems += await Shot(name: "sheet-profile-import", size: CGSize(width: 480, height: 300), titled: false) {
                ProfileImportView().environmentObject(model)
            }.capture(into: folder)
            // A profile's cookie snapshots, one of them all expired (its Restore greyed, with why),
            // and the notice a launch shows in the profile's window after putting cookies back.
            let jar = CookieImporter.read(Data(#"[{"domain":".example.org","name":"session","value":"a1","path":"/","secure":true,"expirationDate":4102444800},{"domain":".shop.example","name":"cart","value":"b2","path":"/","expirationDate":4102444800}]"#.utf8)).cookies
            let stale = CookieImporter.read(Data(#"[{"domain":".example.org","name":"old","value":"c3","path":"/","expirationDate":1700000000}]"#.utf8)).cookies
            let snapshotsNow = Date()
            let snapshots = [CookieSnapshot(takenAt: snapshotsNow.addingTimeInterval(-600), trigger: .periodic, cookies: jar),
                             CookieSnapshot(takenAt: snapshotsNow.addingTimeInterval(-26 * 3_600), trigger: .close, cookies: jar),
                             CookieSnapshot(takenAt: Date(timeIntervalSince1970: 1_699_000_000), trigger: .close, cookies: stale)]
            problems += await Shot(name: "sheet-cookie-snapshots", size: CGSize(width: 560, height: 480), titled: false) {
                CookieSnapshotsView(profile: northwind, sample: snapshots).environmentObject(model)
            }.capture(into: folder)
            problems += await Shot(name: "cookie-recovery-notice", size: CGSize(width: 420, height: 110), titled: false) {
                CookieRecoveryNotice.preview(CookieSnapshotKeeper.Report(restored: 41, refused: 0,
                                                                         snapshotTakenAt: snapshotsNow.addingTimeInterval(-3_600),
                                                                         cause: .uncleanEnd))
                    .padding(16)
            }.capture(into: folder)
            // Copies of a profile: how many, typed or stepped, and where their proxies come from.
            problems += await Shot(name: "sheet-duplicate", size: CGSize(width: 520, height: 520), titled: false) {
                DuplicateProfileView(profile: northwind).environmentObject(model)
            }.capture(into: folder)
        } else {
            print("FAIL could not make a sample profile summary")
            problems += 1
        }
        problems += await Shot(name: "sheet-sync", size: CGSize(width: 620, height: 640), titled: false) {
            SyncSettingsView().environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "sheet-automation", size: CGSize(width: 620, height: 640), titled: false) {
            AutomationSettingsView().environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "narrow-sheet-automation", size: narrow(CGSize(width: 620, height: 640)), titled: false) {
            AutomationSettingsView().environmentObject(model).environment(\.sheetRoom, narrowRoom)
        }.capture(into: folder)
        problems += await Shot(name: "sheet-change-password", size: CGSize(width: 480, height: 660), titled: false) {
            ChangePasswordView().environmentObject(model)
        }.capture(into: folder)
        problems += await settings(into: folder, model: model)
        // The choice of a profile's glyph: a section of signs, and one of emoji.
        var glyphDraft = sampleDraft()
        glyphDraft.avatarLetters = "₿"
        glyphDraft.avatarColor = 2
        let glyphOwner = UISnapshots.sampleRows()[1].id
        problems += await Shot(name: "avatar-glyphs-crypto", size: CGSize(width: 620, height: 440)) {
            AvatarGlyphPicker(draft: .constant(glyphDraft), avatarID: glyphOwner)
        }.capture(into: folder)
        problems += await Shot(name: "avatar-glyphs-faces", size: CGSize(width: 620, height: 440)) {
            AvatarGlyphPicker(draft: .constant(glyphDraft), avatarID: glyphOwner, sectionKey: "faces")
        }.capture(into: folder)
        // The Scenarios section (docs/AUTOMATION.md): the person's scenarios, the templates, a
        // template's form, a scenario's steps beside its code, a recording, the profiles of a run,
        // a run's table as it goes and once it has ended, the runs kept, and the first opening.

        problems += await warmUp(into: folder)
        // The scenario editor: a scenario chosen, its code with the commands beside it.
        let scenario = Scenario(name: L("scenarios.untitled"), source: L("scenarios.template"))
        let signIn = Scenario(name: L("scenarios.template.signin.title"),
                              source: ScenarioTemplate.template("signin")!.source(settings: ["LOGIN_URL": .text("https://shop.example/login"), "SIGNED_IN": .text("text=My orders")]) { L(ScenarioTemplate.wordKey($0)) },
                              folder: "Shop", templateID: "signin")
        let feed = Scenario(name: L("scenarios.template.feed.title"), source: ScenarioTemplate.template("feed")!.source(settings: ["PAGE_URL": .text("https://news.example/")]) { L(ScenarioTemplate.wordKey($0)) },
                            templateID: "feed")
        let scenarioProfiles = rows.prefix(8).enumerated().map { index, row in
            ScenarioProfile(id: row.id, name: row.name, tags: row.tags, avatar: row.avatar, isRunning: row.isRunning, values: index == 3 ? ["login"] : ["login", "password"])
        }
        let runStart = Date(timeIntervalSince1970: 1_792_921_000)
        var going = ScenarioBatch(scenarioID: signIn.id, scenarioName: signIn.name, entries: scenarioProfiles.map { ScenarioBatch.Entry(profileID: $0.id, name: $0.name) }, startedAt: runStart)
        going.entries[3].state = .skipped(reason: String(format: L("scenarios.run.skipped.values"), "password"))
        for index in 0..<3 { going.began(scenarioProfiles[index].id, at: runStart.addingTimeInterval(Double(index) * 9)) }
        going.ended(scenarioProfiles[0].id, .finished, at: runStart.addingTimeInterval(38), result: "\"signed in\"")
        going.began(scenarioProfiles[4].id, at: runStart.addingTimeInterval(40))
        var ended = going
        ended.ended(scenarioProfiles[1].id, .finished, at: runStart.addingTimeInterval(50), result: "\"signed in\"")
        ended.ended(scenarioProfiles[2].id, .failed(reason: "Error: timed out: text=My orders to be visible (line 17)", line: 17), at: runStart.addingTimeInterval(72),
                    log: ["    0.0  window: Safari's", "    0.1  goto https://shop.example/login", "    2.3  type 17 characters into input[type=\"email\"]",
                          "    4.4  type 14 characters into input[type=\"password\"]", "    7.0  press Enter", "    7.1  waitFor text=My orders visible",
                          "   37.1  timed out: text=My orders visible (line 17)", "   37.1  Failed: timed out: text=My orders visible (line 17)"])
        for index in 4..<scenarioProfiles.count {
            ended.began(scenarioProfiles[index].id, at: runStart.addingTimeInterval(Double(index) * 20))
            ended.ended(scenarioProfiles[index].id, .finished, at: runStart.addingTimeInterval(Double(index) * 20 + 41), result: "\"signed in\"")
        }
        var earlier = ScenarioBatch(scenarioID: feed.id, scenarioName: feed.name, entries: scenarioProfiles.prefix(4).map { ScenarioBatch.Entry(profileID: $0.id, name: $0.name) },
                                    startedAt: runStart.addingTimeInterval(-90_000))
        for profile in scenarioProfiles.prefix(4) {
            earlier.began(profile.id, at: earlier.startedAt)
            earlier.ended(profile.id, .finished, at: earlier.startedAt.addingTimeInterval(64), result: "5")
        }
        let scenarioSample = ScenariosSection.Sample(scenarios: [signIn, feed, scenario], profiles: scenarioProfiles, runs: [ended, earlier])
        func scenarioShot(_ name: String, _ change: (inout ScenariosSection.Sample) -> Void) async -> Int {
            var changed = scenarioSample
            change(&changed)
            let sample = changed
            return await Shot(name: name, size: CGSize(width: 1168, height: 800), titled: false) {
                ScenariosSection(sample: sample).background(Theme.surface).environmentObject(model)
            }.capture(into: folder)
        }
        problems += await scenarioShot("scenarios") { _ in }
        problems += await scenarioShot("scenarios-templates") { $0.tab = .templates }
        problems += await scenarioShot("scenarios-first-open") { $0.scenarios = []; $0.runs = [] }
        problems += await scenarioShot("scenarios-editor") { $0.place = .editor(signIn.id) }
        problems += await scenarioShot("scenarios-editor-steps") { $0.place = .editor(feed.id); $0.editorMode = .steps }
        problems += await scenarioShot("scenarios-run-going") { $0.runs = [going]; $0.place = .run(going.id) }
        problems += await scenarioShot("scenarios-run-ended") { $0.place = .run(ended.id) }
        problems += await scenarioShot("scenarios-run-log") { $0.place = .run(ended.id); $0.showsLog = true }
        problems += await scenarioShot("scenarios-runs") { $0.tab = .runs }
        problems += await Shot(name: "scenarios-template-form", size: CGSize(width: 900, height: 640), titled: false) {
            ScenarioTemplateForm(template: ScenarioTemplate.template("signin")!, taken: []) { _ in }.environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "scenarios-run-choose", size: CGSize(width: 880, height: 660), titled: false) {
            ScenarioRunChooser(scenario: signIn, profiles: scenarioProfiles) { _ in }.environmentObject(model)
        }.capture(into: folder)
        // A recording going on: its steps as they come, in place of the run's log.
        let recordedSteps = [
            RecordedStep(.goto, value: "https://shop.example/login"),
            RecordedStep(.fill, selector: "#email", value: "alice@example.com"),
            RecordedStep(.fill, selector: "input[name=\"password\"]", secret: true),
            RecordedStep(.click, selector: "text=Sign in"),
            RecordedStep(.load),
            RecordedStep(.click, selector: "[data-testid=\"orders\"]"),
        ]
        problems += await scenarioShot("scenarios-recording") { $0.place = .editor(scenario.id); $0.recording = recordedSteps }
        // Runs by the clock: two schedules, none yet, and the form one is added in.
        let clockProfiles = [(id: rows[0].id, name: "Personal"), (id: rows[1].id, name: "Northwind")]
        var daily = ScenarioSchedule(action: .scenario(scenario.id), profileID: rows[1].id, when: .daily(hour: 10, minute: 0), jitterMinutes: 15)
        daily.nextRunAt = Date(timeIntervalSince1970: 1_793_008_000)
        daily.lastRunAt = Date(timeIntervalSince1970: 1_792_921_000)
        daily.lastResult = .started
        var hourly = ScenarioSchedule(action: .warmUp, profileID: rows[0].id, when: .every(hours: 6), jitterMinutes: 30)
        hourly.nextRunAt = Date(timeIntervalSince1970: 1_793_015_000)
        hourly.lastResult = .missed
        // How the last run ended, once it has: one that failed says why (with the scenario's
        // line), one that finished in how long.
        var failing = ScenarioSchedule(action: .scenario(scenario.id), profileID: rows[0].id, when: .daily(hour: 2, minute: 30), jitterMinutes: 0)
        failing.nextRunAt = Date(timeIntervalSince1970: 1_793_020_000)
        failing.lastRunAt = Date(timeIntervalSince1970: 1_792_933_600)
        failing.lastResult = .started
        failing.lastEnd = ScenarioSchedule.End(kind: .failed, reason: "Error: no element matches #login (line 7)",
                                               endedAt: Date(timeIntervalSince1970: 1_792_933_631), duration: 31)
        var finished = ScenarioSchedule(action: .scenario(scenario.id), profileID: rows[1].id, when: .every(hours: 12), jitterMinutes: 20)
        finished.nextRunAt = Date(timeIntervalSince1970: 1_793_030_000)
        finished.lastRunAt = Date(timeIntervalSince1970: 1_792_986_800)
        finished.lastResult = .started
        finished.lastEnd = ScenarioSchedule.End(kind: .finished, endedAt: Date(timeIntervalSince1970: 1_792_986_995), duration: 195)
        problems += await Shot(name: "scenarios-schedule-ends", size: CGSize(width: 860, height: 760)) {
            ScenarioSchedulesPane(sample: .init(schedules: [failing, finished, daily], scenarios: [scenario], profiles: clockProfiles, editing: nil))
                .background(Theme.surface)
                .environmentObject(model)
        }.capture(into: folder)
        // A profile's own values for scenarios: the plain form, with a name the scenario reads offered empty.
        problems += await Shot(name: "scenarios-values", size: CGSize(width: 560, height: 380), titled: false) {
            ScenarioValuesSheet(profileID: rows[1].id, profileName: "Northwind", namesRead: ["login", "password", "city"],
                                sample: [ScenarioValues.Value(name: "login", value: "alice@northwind.example"),
                                         ScenarioValues.Value(name: "password", value: "correct horse battery")])
                .environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "scenarios-schedule", size: CGSize(width: 860, height: 760)) {
            ScenarioSchedulesPane(sample: .init(schedules: [daily, hourly], scenarios: [scenario], profiles: clockProfiles, editing: nil))
                .background(Theme.surface)
                .environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "scenarios-schedule-empty", size: CGSize(width: 860, height: 760)) {
            ScenarioSchedulesPane(sample: .init(schedules: [], scenarios: [scenario], profiles: clockProfiles, editing: nil))
                .background(Theme.surface)
                .environmentObject(model)
        }.capture(into: folder)
        problems += await Shot(name: "scenarios-schedule-form", size: CGSize(width: 860, height: 760)) {
            ScenarioSchedulesPane(sample: .init(schedules: [daily], scenarios: [scenario], profiles: clockProfiles,
                                                editing: ScenarioSchedule(action: .warmUp, profileID: rows[0].id,
                                                                          when: .daily(hour: 9, minute: 30), jitterMinutes: 15)))
                .background(Theme.surface)
                .environmentObject(model)
        }.capture(into: folder)
        problems += await proxyList(into: folder)
        problems += await machineCover(into: folder)
        problems += await machinesList(into: folder)
        problems += await guestToolsNotice(into: folder)
        // A real browser window of a running profile (WebKit, toolbar, tab strip, start page).
        problems += await browserWindows(into: folder)
        // The launch screen (the Profiles window before unlocking), also while the vault opens.
        let lockModel = AppModel()
        // The lock screen (the design's "Lock and first launch"), on its eclipses.
        problems += await Shot(name: "launch-unlock", size: CGSize(width: 1180, height: 740), edges: true) {
            LockBackdrop { UnlockView().environmentObject(lockModel) }
        }.capture(into: folder)
        problems += await Shot(name: "launch-setup", size: CGSize(width: 1180, height: 820), edges: true) {
            LockBackdrop { SetupView().environmentObject(lockModel) }
        }.capture(into: folder)
        // Unlocking with Touch ID turned on (Settings › Security), as a Mac with Touch ID shows it —
        // a stand-in state: nothing is kept and Touch ID is not asked. The lock screen with its
        // second action; the same after a restart, when the password is asked; the setting; and
        // the sheet that turns it on.
        let touchModel = AppModel()
        touchModel.touchIDAskedAtStart = true
        touchModel.touchID = TouchIDStatus(offered: true, sensor: .ready, decision: .touchID)
        problems += await Shot(name: "launch-unlock-touchid", size: CGSize(width: 1180, height: 780), edges: true) {
            LockBackdrop { UnlockView().environmentObject(touchModel) }
        }.capture(into: folder)
        let restartedModel = AppModel()
        restartedModel.touchIDAskedAtStart = true
        restartedModel.touchID = TouchIDStatus(offered: true, sensor: .ready, decision: .password(.restarted))
        problems += await Shot(name: "launch-unlock-touchid-restarted", size: CGSize(width: 1180, height: 780), edges: true) {
            LockBackdrop { UnlockView().environmentObject(restartedModel) }
        }.capture(into: folder)
        problems += await Shot(name: "settings-security-touchid", size: SettingsView.size, edges: true) {
            SettingsView(section: .security).environmentObject(touchModel)
        }.capture(into: folder)
        problems += await Shot(name: "sheet-touchid-on", size: CGSize(width: 480, height: 400), titled: false) {
            TouchIDTurnOnView().environmentObject(touchModel)
        }.capture(into: folder)
        // §10.1: a master password that is the license's key, refused under its field.
        let refusedModel = AppModel()
        refusedModel.masterPasswordRefusal = L("contract.master_password.same_as_key")
        problems += await Shot(name: "launch-setup-same-as-key", size: CGSize(width: 1180, height: 900), edges: true) {
            LockBackdrop { SetupView().environmentObject(refusedModel) }
        }.capture(into: folder)
        // "I already have a vault" (RestoreFlow): the steps of bringing a vault back from where a Mac
        // synced it, and what the Lumen server may answer — sample data, nothing asked of any server.
        problems += await restoreFlow(into: folder, model: lockModel)
        // The first launch's first screen with an account server: the sign-in, the interface's
        // language on it (FirstLaunchLanguagePicker).
        problems += await Shot(name: "launch-sign-in", size: CGSize(width: 1180, height: 820), edges: true) {
            LockBackdrop { SignInFlow(license: previewLicenses().signedOut, onFinished: {}, standalone: false).environmentObject(lockModel) }
        }.capture(into: folder)
        // While the password is checked the eclipses close in; once the vault opens they part.
        problems += await Shot(name: "launch-working", size: CGSize(width: 1180, height: 740), edges: true) {
            LockBackdrop(phase: .busy) {
                LockScreen(title: L("unlock.title"), subtitle: L("unlock.subtitle")) {
                    LockActionButton(title: L("unlock.action.unlock"), working: true, workingTitle: L("unlock.working")) {}
                        .padding(.top, 36)
                }
            }
        }.capture(into: folder)
        problems += await Shot(name: "launch-open", size: CGSize(width: 1180, height: 740), edges: true) {
            LockBackdrop(phase: .open) { VaultOpenView() }
        }.capture(into: folder)
        problems += await welcome(into: folder)
        problems += await firstRun(into: folder, model: lockModel)
        problems += await Shot(name: "app-icon", size: CGSize(width: 900, height: 640), titled: false) {
            AppIconSheet()
        }.capture(into: folder)
        problems += await Shot(name: "brand", size: CGSize(width: 900, height: 560), titled: false) {
            BrandSheet()
        }.capture(into: folder)
        // The design system ("Eclipse"): the black scale, text, states, every control, profile
        // letters, rows, and the light — what every window is built from.
        problems += await Shot(name: "design-system", size: CGSize(width: 1240, height: 980), titled: false) {
            DesignSystemSheet()
        }.capture(into: folder)
        problems += countryBackdrops(into: folder)
        problems += await Shot(name: "flags", size: CGSize(width: 900, height: 620), titled: false) {
            FlagSheet()
        }.capture(into: folder)
        return problems
    }

    /// Compare the actual list rows with the switch off and on. Plain rows above and
    /// below Singapore catch the oversized emoji, including in the compact layout.
    private static func countryBackdrops(into folder: URL) -> Int {
        let exits: [(ProfileExit, String?)] = [
            (.direct, "DE"), (.direct, nil), (.proxy(endpoint: "proxy.example", countryCode: "SG"), nil),
            (.unreadable, nil), (.direct, "EE"), (.proxy(endpoint: "proxy.example", countryCode: "NL"), nil),
            (.proxy(endpoint: "proxy.example", countryCode: nil), nil),
            (.direct, "KR"), (.proxy(endpoint: "proxy.example", countryCode: "BR"), nil), (.direct, "NZ")
        ]
        let rows = exits.enumerated().map { index, item in
            ProfileRowItem(id: UUID(), name: "Profile \(index + 1)", activity: .stopped, exit: item.0,
                           ephemeral: false, appearsAs: "Safari", lastUsed: nil, directCountry: item.1)
        }
        var problems = 0
        for density in AppearancePreferences.Density.allCases {
            let height = Int(density.rowHeight)
            func render(enabled: Bool) -> NSBitmapImageRep? {
                let view = VStack(spacing: 0) {
                    ForEach(rows) { row in
                        ProfileRow(row: row, columns: ProfileColumns(contentWidth: 960), actions: ProfileActions(),
                                   isSelected: row.id == rows[4].id, height: density.rowHeight, countryBackdrop: enabled)
                    }
                }
                .frame(width: 960)
                .background(Theme.backdrop)
                return ImageRenderer(content: view).cgImage.map(NSBitmapImageRep.init(cgImage:))
            }
            guard let on = render(enabled: true), let off = render(enabled: false),
                  on.pixelsHigh == rows.count * height, off.pixelsHigh == on.pixelsHigh else {
                print("FAIL country backdrops: unexpected row heights")
                return 1
            }
            let url = folder.appendingPathComponent("country-backdrops-\(density.rawValue).png")
            guard let png = on.representation(using: .png, properties: [:]) else { return 1 }
            do { try png.write(to: url) }
            catch { print("FAIL country backdrops: \(error)"); return 1 }
            for (index, row) in rows.enumerated() {
                let ys = (index * height + 2)..<((index + 1) * height - 2)
                func changedPixels(at x: Int) -> Int {
                    ys.filter { y in
                        guard let a = on.colorAt(x: x, y: y), let b = off.colorAt(x: x, y: y) else { return false }
                        return max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent),
                                   abs(a.blueComponent - b.blueComponent)) > 0.025
                    }.count
                }
                // Between the checkbox and avatar, every known exit should have its flag.
                let leading = changedPixels(at: 33)
                let code = row.exitCountryCode
                if code == nil ? leading != 0 : leading < height / 3 {
                    print("FAIL country backdrops: \(density.rawValue), row \(index + 1), \(leading) changed at the flag")
                    problems += 1
                }
                // Beyond the short profile name, a plain row or emoji flag must have no coloured streak.
                if !CountryFlag.isDrawn(code ?? ""), changedPixels(at: 174) != 0 {
                    print("FAIL country backdrops: \(density.rawValue), row \(index + 1) has a stretched flag")
                    problems += 1
                }
            }
        }
        if problems == 0 { print("PASS country backdrops: known exits, selected row and plain neighbours in both densities") }
        return problems
    }

    // MARK: The launch screen

    /// The launch screen (WelcomeSplash), still at chosen moments, in the run's language: a later
    /// launch's, settled; the first launch's, with its button; and the first launch's mid-way, the
    /// pen partway through the lettering.
    private static func welcome(into folder: URL) async -> Int {
        let greeting = WelcomeLettering.interfaceGreeting
        let settled = WelcomeTiming(duration: greeting.duration, reduced: false).settledAt + 0.5
        let writing = WelcomeTiming.penStart + greeting.duration * 0.6
        let size = CGSize(width: 1180, height: 740)
        var problems = 0
        problems += await Shot(name: "welcome", size: size, edges: true) {
            WelcomeSplash(greeting: greeting, firstLaunch: false, opening: {}, finished: {}, still: settled)
        }.capture(into: folder)
        problems += await Shot(name: "welcome-first", size: size, edges: true) {
            WelcomeSplash(greeting: greeting, firstLaunch: true, opening: {}, finished: {}, still: settled)
        }.capture(into: folder)
        problems += await Shot(name: "welcome-first-rising", size: size, edges: true) {
            WelcomeSplash(greeting: greeting, firstLaunch: true, opening: {}, finished: {}, still: writing)
        }.capture(into: folder)
        problems += await Shot(name: "welcome-first-small", size: CGSize(width: 900, height: 560), edges: true) {
            WelcomeSplash(greeting: greeting, firstLaunch: true, opening: {}, finished: {}, still: settled)
        }.capture(into: folder)
        problems += await Shot(name: "welcome-first-fallback", size: size, edges: true) {
            WelcomeSplash(greeting: greeting, firstLaunch: true, opening: {}, finished: {}, still: settled, fallbackGlass: true)
        }.capture(into: folder)
        return problems
    }

    // MARK: The first run's steps

    /// After the vault is made (FirstRun): the Touch ID offer — asked, on, not recognised — and the
    /// protection setup — to install, waiting in System Settings, done, the camera not in the plan,
    /// and inside a virtual machine; and the Profiles window with no profile yet and the guard missing.
    private static func firstRun(into folder: URL, model: AppModel) async -> Int {
        var problems = 0
        let size = CGSize(width: 1180, height: 820)
        let touchID: [(String, FirstRunTouchIDOutcome?)] = [
            ("firstrun-touchid", nil), ("firstrun-touchid-on", .on),
            ("firstrun-touchid-failed", .failed(L("firstRun.touchID.notRecognised"))),
        ]
        for (name, outcome) in touchID {
            problems += await Shot(name: name, size: size, edges: true) {
                LockBackdrop { FirstRunTouchIDView(done: {}, preview: outcome).environmentObject(model) }
            }.capture(into: folder)
        }
        let protection: [(String, FirstRunProtectionView.Preview)] = [
            ("firstrun-protection", .init(guardState: .notInstalled, cameraState: .notInstalled, cameraAllowed: true)),
            ("firstrun-protection-waiting", .init(guardState: .awaitingApproval, cameraState: .awaitingApproval, cameraAllowed: true)),
            ("firstrun-protection-done", .init(guardState: .ready, cameraState: .active, cameraAllowed: true)),
            ("firstrun-protection-no-camera-plan", .init(guardState: .notInstalled, cameraState: .notInstalled, cameraAllowed: false)),
            ("firstrun-protection-vm", .init(guardState: .notInstalled, cameraState: .notInstalled, cameraAllowed: true, virtualMachine: true)),
        ]
        for (name, preview) in protection {
            problems += await Shot(name: name, size: size, edges: true) {
                LockBackdrop { FirstRunProtectionView(done: {}, preview: preview).environmentObject(model) }
            }.capture(into: folder)
        }
        problems += await Shot(name: "profiles-empty-guard-reminder", size: CGSize(width: 1180, height: 640), edges: true) {
            ProfilesPreview(rows: [], sync: .notYet, guardNotice: .notInstalled)
        }.capture(into: folder)
        return problems
    }

    // MARK: One proxy, one line

    /// The editor's network tab with each way of choosing a proxy: a pasted line that was checked
    /// (it works, its type from the scheme); one without a scheme, not checked yet; a proxy of the
    /// list; a line that is not a proxy (said at once under the field); and one whose check found
    /// it silent after the connection. Nothing is checked here: the results are samples.
    private static func proxyFieldInEditor(into folder: URL, draft: ProfileDraft) async -> Int {
        let entries = sampleProxyEntries()
        var problems = 0
        var checked = draft
        if let proxy = checked.proxyLine.checkable {
            checked.proxyLine.check = ProxyLine.Check(proxy: proxy, result: sampleWorks(.socks5, "203.0.113.10", "DE", "Europe/Berlin",
                                                                                        "Berlin", [80, 84, 97], asn: "AS64500",
                                                                                        organization: "Example Networks"))
        }
        var saved = draft
        saved.proxyMode = .saved
        saved.choose(entries[0])
        var unknownKind = draft
        unknownKind.proxyLine = ProxyLine(text: "203.0.113.10:1080:nw-team:correct-horse")
        unknownKind.lastProxyLocation = nil
        var unreadable = draft
        unreadable.proxyLine = ProxyLine(text: "proxy.northwind.example:80800:nw-team:correct-horse")
        unreadable.lastProxyLocation = nil
        var silent = draft
        silent.proxyLine = ProxyLine(text: "198.51.100.40:8000")
        silent.lastProxyLocation = nil
        silent.proxyLocationLookupFailed = true
        if let proxy = silent.proxyLine.checkable {
            silent.proxyLine.check = ProxyLine.Check(proxy: proxy, result: sampleFailed(ProxyDiagnosis(verdict: .silent,
                                                                                                         connectedAddress: "198.51.100.40")))
        }
        let shots: [(String, ProfileDraft)] = [
            ("editor-network", checked),
            ("editor-network-unchecked", unknownKind),
            ("editor-network-saved", saved),
            ("editor-network-unreadable", unreadable),
            ("editor-network-silent", silent),
        ]
        for (name, sample) in shots {
            problems += await Shot(name: name, size: ProfileEditorForm.size, titled: false) {
                EditorPreview(draft: sample, topic: .connection, savedProxies: entries)
            }.capture(into: folder)
        }
        return problems
    }

    /// A check that found the proxy working, `checkedAt` 12 minutes ago.
    static func sampleWorks(_ kind: ProxySettings.Kind, _ ip: String, _ country: String, _ zone: String, _ city: String,
                            _ latencies: [Int], asn: String? = nil, organization: String? = nil,
                            udp: ProxyUDPSupport? = nil) -> ProxyCheckResult {
        var result = ProxyCheckResult(checkedAt: Date().addingTimeInterval(-12 * 60), exitIP: ip, countryCode: country,
                                      timeZoneIdentifier: zone,
                                      diagnosis: ProxyDiagnosis(verdict: .works, kinds: [kind], authentication: .accepted,
                                                                connectedAddress: ip, latencies: latencies,
                                                                latencyAttempts: latencies.count),
                                      city: city, asn: asn, organization: organization)
        result.diagnosis?.connectTimes = latencies
        if kind == .socks5 { result.diagnosis?.socksGreetingTimes = latencies }
        result.latencyMilliseconds = result.diagnosis?.medianLatency
        result.udp = udp
        return result
    }

    /// A check that found the proxy not working, as `diagnosis` says.
    static func sampleFailed(_ diagnosis: ProxyDiagnosis) -> ProxyCheckResult {
        var result = ProxyCheckResult.dead(diagnosis.verdict == .credentialsNeeded ? .needsCredentials : .noAnswer,
                                           at: Date().addingTimeInterval(-12 * 60))
        result.diagnosis = diagnosis
        return result
    }

    /// The sample list: working (one of them slow), each way of failing the list tells apart (silent
    /// after connecting, login rejected, host not found, a VPN's substitute DNS, refused, no
    /// connection), one whose type the first check is to find, and one given by PrivacyBrowser's
    /// service. Berlin first, the silent one fourth, the VPN's substitute DNS seventh, the
    /// service's last.
    static func sampleProxyEntries() -> [ProxyListEntry] {
        [
            ProxyListEntry(label: "Berlin 1", proxy: ProxySettings(kind: .socks5, host: "203.0.113.10", port: 1080,
                                                                   username: "northwind", password: "sample"),
                           lastCheck: sampleWorks(.socks5, "203.0.113.10", "DE", "Europe/Berlin", "Berlin", [80, 84, 97],
                                                  asn: "AS64500", organization: "Example Networks", udp: .supported)),
            ProxyListEntry(proxy: ProxySettings(kind: .httpConnect, host: "proxy.example.net", port: 3128),
                           lastCheck: sampleWorks(.httpConnect, "198.51.100.23", "NL", "Europe/Amsterdam", "Amsterdam", [138, 142, 160])),
            ProxyListEntry(label: "Tokyo", proxy: ProxySettings(kind: .httpConnect, host: "192.0.2.44", port: 8443, tlsToProxy: true),
                           lastCheck: sampleWorks(.httpConnect, "192.0.2.44", "JP", "Asia/Tokyo", "Tokyo", [1730])),
            ProxyListEntry(label: "Whitelisted", proxy: ProxySettings(kind: .httpConnect, host: "198.51.100.40", port: 8000),
                           lastCheck: sampleFailed(ProxyDiagnosis(verdict: .silent, connectedAddress: "198.51.100.40"))),
            ProxyListEntry(label: "Old provider", proxy: ProxySettings(kind: .socks5, host: "192.0.2.7", port: 1080,
                                                                     username: "olduser", password: "expired"),
                           lastCheck: sampleFailed(ProxyDiagnosis(verdict: .credentialsRejected, kinds: [.socks5],
                                                                  authentication: .rejected, answer: "SOCKS5 login refused (status 1)",
                                                                  connectedAddress: "192.0.2.7"))),
            ProxyListEntry(proxy: ProxySettings(kind: .socks5, host: "proxy.example.invalid", port: 1080),
                           lastCheck: sampleFailed(ProxyDiagnosis(verdict: .hostNotFound))),
            ProxyListEntry(proxy: ProxySettings(kind: .socks5, host: "gate.example.org", port: 1080),
                           lastCheck: sampleFailed(ProxyDiagnosis(verdict: .substituteDNS, connectedAddress: "198.18.0.91"))),
            ProxyListEntry(proxy: ProxySettings(kind: .socks5, host: "192.0.2.99", port: 1080),
                           lastCheck: sampleFailed(ProxyDiagnosis(verdict: .refused))),
            ProxyListEntry(proxy: ProxySettings(kind: .socks5, host: "198.51.100.77", port: 9000),
                           lastCheck: sampleFailed(ProxyDiagnosis(verdict: .connectTimeout))),
            ProxyListEntry(proxy: ProxySettings(kind: .socks5, host: "gw.example.com", port: 9000, username: "user-country-de",
                                                password: "sample"),
                           kindKnown: false),
            ProxyListEntry(label: "Service DE", proxy: ProxySettings(kind: .socks5, host: "de1.service.example", port: 1080,
                                                                   username: "pb-7f3a", password: "sample"),
                           addedAt: Date(timeIntervalSince1970: 1_790_000_000),
                           lastCheck: sampleWorks(.socks5, "203.0.113.30", "DE", "Europe/Berlin", "Frankfurt", [61, 64, 70]),
                           origin: .service),
        ]
    }

    // MARK: Proxy list

    /// The Proxies section with proxies as checks left them — working (one of them slow), each way
    /// of failing the list tells apart (silent after connecting, login rejected, host not found, a
    /// VPN's substitute DNS, refused, no connection), one whose type the first check is to find,
    /// one from PrivacyBrowser's service — from a temporary vault; its report on the silent one, on
    /// the one behind a VPN's substitute DNS, on the service's and on a working one; the Edit and
    /// Export sheets; and what a profile whose proxy did not work at its launch says. Nothing is
    /// checked here and nothing goes to the network.
    // MARK: The update's windows

    /// The update's windows (docs/UPDATES.md §7), every state, in this run's language, each as tall
    /// as its content: a release found (with profiles running; with notes of thirty lines; as one
    /// long paragraph; with none), checking, up to date, "Installing the update" — the download's
    /// bar, then checking, installing and restarting (the installer helper's window is this same
    /// view, with the words the app sends it), and after a Lumen opened meanwhile stepped aside —,
    /// a download that failed, an update that did not happen, and the new version's first launch.
    private static func updateWindows(into folder: URL) async -> Int {
        var problems = 0
        let model = AppModel()
        let russian = Localization.locale.language.languageCode?.identifier == "ru"
        let notes = russian
            ? "• Обновление больше не прерывается, если Lumen открыть во время установки.\n• Окно обновления показывает загрузку, проверку, установку и перезапуск.\n• Прокси, который молчит после подключения, называется так в списке."
            : "• An update is no longer cut short when Lumen is opened while it installs.\n• The update’s window shows the download, the check, the install and the restart.\n• A proxy that stays silent after connecting is named as such in the list."
        let longNotes = (1...30).map { index in
            russian ? "• Исправление \(index): профиль с прокси, который отвечает медленно, больше не считается неработающим, а его проверка повторяется через минуту."
                    : "• Fix \(index): a profile whose proxy answers slowly is no longer counted as failing, and its check is repeated a minute later."
        }.joined(separator: "\n")
        let paragraph = russian
            ? "В этом выпуске Lumen устанавливает обновления заметно: окно показывает загрузку, проверку, установку и перезапуск, а Lumen, открытый во время установки, ждёт её окончания и открывается сам уже в новой версии. Кроме того, исправлены несколько ошибок списка прокси и ускорен запуск профилей с большим количеством вкладок, а сообщения о неудачной установке теперь написаны понятным языком."
            : "In this release Lumen installs updates in plain sight: the window shows the download, the check, the install and the restart, and a Lumen opened during the install waits for it and opens by itself in the new version. Several fixes in the proxy list, profiles with many tabs start faster, and an install that did not happen is now said in plain words."
        func item(_ notes: String) -> AppcastItem {
            AppcastItem(version: "0.1.19", build: "19", minimumSystemVersion: "26.0",
                        url: URL(string: "https://updates.example/lumen/Lumen-0.1.19.zip")!, length: 48_210_944,
                        sha256: String(repeating: "0", count: 64), keyID: "0123456789abcdef", edSignature: Data(count: 64),
                        publishedAt: Date().addingTimeInterval(-2 * 3600), notes: notes)
        }
        let release = item(notes)
        let configuration = AppUpdater.Configuration(
            feed: URL(string: "https://updates.example/lumen/appcast.json")!, keys: [:], version: "0.1.18",
            build: BuildVersion("18")!, bundleIdentifier: "io.lumenbrowser.Lumen",
            app: URL(fileURLWithPath: "/Applications/Lumen.app"), staging: URL(fileURLWithPath: "/nonexistent/updates"))
        let texts = UpdateProgressTexts(AppUpdater.progressTexts)

        /// The window as the app makes it — as tall as its content, once that has laid out.
        func shot<V: View>(_ name: String, _ view: V) async -> Int {
            let size = await fitted(view)
            return await Shot(name: name, size: size) { view }.capture(into: folder)
        }

        problems += await shot("update-found", UpdateFoundPanel(item: release, update: {}, later: {}))
        problems += await shot("update-found-stopping",
                               UpdateFoundPanel(item: release, stops: [String(format: L("updates.stops.ownProcess"), "Shop DE"), // l10n: not text
                                                                       String(format: L("updates.stops.warmUp"), "Northwind")], // l10n: not text
                                                update: {}, later: {}))
        problems += await shot("update-found-long-notes", UpdateFoundPanel(item: item(longNotes), update: {}, later: {}))
        problems += await shot("update-found-paragraph", UpdateFoundPanel(item: item(paragraph), update: {}, later: {}))
        problems += await shot("update-found-no-notes", UpdateFoundPanel(item: item(""), update: {}, later: {}))
        problems += await shot("update-checking",
                               UpdaterStatePanel(updater: AppUpdater(preview: .checking, configuration: configuration)).environmentObject(model))
        problems += await shot("update-up-to-date",
                               UpdaterStatePanel(updater: AppUpdater(preview: .upToDate(checkedAt: Date()), configuration: configuration))
                                   .environmentObject(model))
        let downloading = UpdateDownloadProgress(received: 18_350_000, total: Int64(release.length), bytesPerSecond: 2_040_000)
        let stages: [(name: String, stage: UpdateProgressModel.Stage, reopened: Bool)] = [
            ("update-downloading", .downloading(fraction: downloading.fraction, detail: AppModel.downloadText(downloading)), false),
            ("update-checking-release", .step(.checking), false),
            ("update-installing", .step(.installing), false),
            ("update-restarting", .step(.relaunching), false),
            ("update-installing-reopened", .step(.installing), true),
        ]
        for entry in stages {
            let progress = UpdateProgressModel(version: release.version, stage: entry.stage, reopened: entry.reopened, cancel: { })
            problems += await shot(entry.name, UpdateProgressView(model: progress, texts: texts))
        }
        problems += await shot("update-failed", UpdateFailedPanel(release: release.version, reason: L("updates.error.network"), retry: {}, close: {}))
        problems += await shot("update-not-installed",
                               UpdateNoticePanel(text: String(format: L("updates.outcome.startedAgain"), release.version), canInstall: true,
                                                 install: {}, retry: {}, close: {}))
        problems += await shot("update-not-installed-check",
                               UpdateNoticePanel(text: String(format: L("updates.outcome.badRelease"), release.version), canInstall: false,
                                                 install: {}, retry: {}, close: {}))
        problems += await shot("update-installed",
                               UpdateInstalledPanel(update: InstalledUpdate(version: release.version, notes: notes), dismiss: {}, still: true))
        problems += await shot("update-installed-long-notes",
                               UpdateInstalledPanel(update: InstalledUpdate(version: release.version, notes: longNotes), dismiss: {}, still: true))
        return problems
    }

    /// The size a view takes as the update's windows give it (their width, its own height), once it
    /// has laid out — its notes measure themselves — in a window off screen.
    private static func fitted<V: View>(_ view: V) async -> CGSize {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: UpdateWindowLayout.width, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        let size = host.fittingSize
        window.orderOut(nil)
        return CGSize(width: UpdateWindowLayout.width, height: ceil(size.height))
    }

    // MARK: A virtual machine's start

    /// The cover over a profile's machine while its start puts the profile's settings in place
    /// (MachineCover; the helper shows it): in a MacBook Air 13″ window, at two steps — signing in,
    /// and the look — and with "Show the screen" offered after a minute. Still frames, the glint
    /// where design/prototypes/vm-cover.html's frames have it.
    private static func machineCover(into folder: URL) async -> Int {
        var problems = 0
        let texts = MachineCoverTexts(VMCenter.coverTexts)
        let shots: [(name: String, stage: VMSetupStage, offers: Bool, still: Double)] = [
            ("vm-cover-signin", .signin, false, 1.9), ("vm-cover-look", .look, false, 3.0), ("vm-cover-longer", .locale, true, 4.1),
        ]
        for shot in shots {
            let model = MachineCoverModel(name: "Vienna", texts: texts, stage: shot.stage, offersReveal: shot.offers) // l10n: not text
            problems += await Shot(name: shot.name, size: CGSize(width: 1280, height: 832), titled: false) {
                MachineCoverView(model: model, still: shot.still)
            }.capture(into: folder)
        }
        // The machine's window as the helper draws it: Lumen's bar over the screen (the cover here,
        // as at a start) — a machine through a proxy, its answer time and UDP; and one without a
        // proxy whose network does not work. The window's own buttons are drawn where they are.
        let proxied = VMProfile(name: "Vienna", proxy: ProxySettings(kind: .socks5, host: "at.proxy.example", port: 1080), // l10n: not text
                                timeZoneIdentifier: "Europe/Vienna", countryCode: "AT")
        let exit = sampleWorks(.socks5, "203.0.113.30", "AT", "Europe/Vienna", "Vienna", [42]) // l10n: not text
        let windows: [(name: String, bar: VMHelperRequest.WindowBar, ping: Int?, trouble: String?)] = [
            ("vm-window-bar", VMCenter.windowBar(for: proxied, exit: exit, udp: .throughProxy), 42, nil),
            ("vm-window-bar-direct", VMCenter.windowBar(for: VMProfile(name: "Vienna", proxy: nil), exit: nil, udp: .direct), nil, // l10n: not text
             L("vm.window.trouble")),
        ]
        for window in windows {
            let bar = MachineTitleBarModel(name: "Vienna", bar: window.bar, texts: VMCenter.helperTexts) // l10n: not text
            bar.latency = window.ping
            bar.bytesUp = 48_300_000
            bar.bytesDown = 912_000_000
            bar.trouble = window.trouble
            let cover = MachineCoverModel(name: "Vienna", texts: texts, stage: .look) // l10n: not text
            problems += await Shot(name: window.name, size: CGSize(width: 1280, height: 860), titled: false) {
                VStack(spacing: 0) {
                    MachineTitleBar(model: bar)
                        .frame(height: 28)
                        .overlay(alignment: .leading) {
                            HStack(spacing: 8) {
                                ForEach(0..<3, id: \.self) { _ in Circle().fill(Color.white.opacity(0.22)).frame(width: 12, height: 12) }
                            }
                            .padding(.leading, 12)
                        }
                    MachineCoverView(model: cover, still: 3.0)
                }
            }.capture(into: folder)
        }
        return problems
    }

    // MARK: The machines' list

    private static func guestToolsNotice(into folder: URL) async -> Int {
        let profile = VMProfile(name: "Mac 14") // l10n: not text
        let revision = VMGuestSettings(profile: profile).revision
        let status = VMGuestStatus(text: "LUMEN_TOOLS_VERSION=15\nLUMEN_READY_REVISION=\(revision)\nLUMEN_MACOS_VERSION=27.2.1\n")
        var failures = 0
        for expanded in [false, true] {
            let machine = VMListPreview.Sample(profile: profile, state: VMCenter.Running(phase: .running, reportState: .current),
                                               guest: status, disk: 6 * VMRequirements.gibibyte, expanded: expanded)
            failures += await Shot(name: expanded ? "vm-tools-expanded" : "vm-tools-collapsed",
                                   size: CGSize(width: 980, height: expanded ? 305 : 240), titled: false) {
                VMListPreview(samples: [machine, .init(profile: VMProfile(name: "Mac 15"))]) // l10n: not text
            }.capture(into: folder)
        }
        return failures
    }

    /// The virtual machines' rows as they say what happened (no vault, no machine): one running;
    /// one asleep; one whose proxy rejected its login at the start, said as the check found it;
    /// one not started onto a disk that is nearly full; one macOS refused for Apple's limit, in
    /// the interface's words (the system's go to the log); one shut down instead of kept as it
    /// was, for want of room for its state. Each a line with its action; the proxy's with what to
    /// do opened under «Подробнее».
    private static func machinesList(into folder: URL) async -> Int {
        let guest = VMGuestStatus(text: "LUMEN_TOOLS_VERSION=13\nLUMEN_MACOS_VERSION=26.1\nLUMEN_SAFARI_VERSION=26.1\n")
        func proxy(_ host: String) -> ProxySettings {
            ProxySettings(kind: .socks5, host: host, port: 1080, username: "lumen", password: "preview")
        }
        func machine(_ name: String, _ host: String, _ country: String, display: String = "macbook-air-13", memory: Int = 6,
                     instantWake: Bool = false) -> VMProfile {
            VMProfile(name: name, proxy: proxy(host), timeZoneIdentifier: "Europe/Berlin", countryCode: country, displayID: display,
                      memoryGB: memory, instantWake: instantWake)
        }
        let rejectedProxy = proxy("fr.proxy.example")
        let rejected = sampleFailed(ProxyDiagnosis(verdict: .credentialsRejected, kinds: [.socks5], authentication: .rejected,
                                                   connectedAddress: "203.0.113.41"))
        let gigabyte = VMRequirements.gibibyte
        let samples: [VMListPreview.Sample] = [
            .init(profile: machine("Shop DE", "de.proxy.example", "DE"), // l10n: not text
                  state: VMCenter.Running(phase: .running, bytesUp: 48_300_000, bytesDown: 912_000_000, connections: 14,
                                          udp: .throughProxy),
                  exit: sampleWorks(.socks5, "203.0.113.30", "DE", "Europe/Berlin", "Frankfurt", [61]), guest: guest,
                  disk: 6 * gigabyte + gigabyte / 5),
            .init(profile: machine("Ads US", "us.proxy.example", "US", display: "macbook-pro-14", memory: 8, instantWake: true), // l10n: not text
                  exit: sampleWorks(.socks5, "198.51.100.7", "US", "America/New_York", "New York", [140]), guest: guest,
                  disk: 4 * gigabyte, asleep: true),
            .init(profile: machine("Mail FR", "fr.proxy.example", "FR"), // l10n: not text
                  problem: VMCenter.proxyProblem(rejectedProxy, check: rejected), exit: rejected, guest: guest, disk: 5 * gigabyte,
                  expanded: true),
            .init(profile: machine("Bank UK", "uk.proxy.example", "GB", display: "imac-24"), // l10n: not text
                  problem: VMCenter.roomText(of: VMStartRoom.Problem.full(needed: VMStartRoom.floorBytes, free: gigabyte + gigabyte / 4)),
                  guest: guest, disk: 7 * gigabyte),
            .init(profile: machine("Forum PL", "pl.proxy.example", "PL"), // l10n: not text
                  problem: VMCenter.failureText(kind: .limit,
                                                message: "The maximum supported number of active virtual machines has been reached."), // l10n: not text
                  guest: guest, disk: 3 * gigabyte),
            .init(profile: machine("Travel ES", "es.proxy.example", "ES", memory: 8, instantWake: true), // l10n: not text
                  problem: VMCenter.notKeptText(kind: .noRoom, message: nil), guest: guest, disk: 9 * gigabyte),
        ]
        return await Shot(name: "vm-list-states", size: CGSize(width: 1040, height: 760), titled: false) {
            VMListPreview(samples: samples)
        }.capture(into: folder)
    }

    private static func machineResources(into folder: URL) async -> Int {
        let gb = VMRequirements.gibibyte
        let machine = VMResources(profile: VMProfile(name: "Mac", memoryGB: 8), hostCores: 10) // l10n: not text
        let cases: [(String, Int64, [Int], VMStartRoom.Estimate)] = [
            ("ready", 16 * gb, [], .init(free: 36 * gb, copyBytes: nil)),
            ("tight", 16 * gb, [6], .init(free: 14 * gb, copyBytes: 22 * gb)),
            ("unknown", 8 * gb, [4], .init(free: nil, copyBytes: nil))
        ]
        var failures = 0
        for (name, host, others, disk) in cases {
            let forecast = VMResources.Forecast(machine: machine, hostBytes: host, otherMemoryGB: others)
            failures += await Shot(name: "vm-resources-" + name, size: CGSize(width: ProfilesScreen.inspectorWidth, height: 480), titled: false) {
                VMResourceSection(forecast: forecast, disk: disk, refresh: {}, openStorage: {})
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(Theme.sidebar)
            }.capture(into: folder)
        }
        if let sample = VMGuestUsage("example 35 2147483648 536870912 104857600", request: "example") {
            failures += await Shot(name: "vm-guest-activity", size: CGSize(width: ProfilesScreen.inspectorWidth, height: 192), titled: false) {
                inspectorSection(L("vm.usage.title")) { VMGuestUsageFacts(result: sample) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(Theme.sidebar)
            }.capture(into: folder)
        } else { failures += 1 }
        return failures
    }

    private static func largeMachineList(into folder: URL) async -> Int {
        guard VMCenter.availability == .available else {
            print("FAIL VM list measurement requires a build with its VM helper")
            return 1
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-vm-list-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let vault = try MasterVault.create(in: root, password: "snapshots", iterations: 10_000)
            let profiles = (1...VMProfiles.maximumProfiles).map { VMProfile(name: "VM " + String($0), proxy: nil) }
            try VMProfiles(profiles: profiles).save(to: vault)
            let center = VMCenter(vault: vault, library: VMLibrary(vaultDirectory: root)) { print($0) }
            let license = LicenseModel(preview: AccountRecord(), state: nil, configuration: nil)
            let start = Date()
            return await Shot(name: "vm-list-200", size: CGSize(width: 980, height: 680), titled: false) {
                VirtualMachinesScreen(center: center, license: license, proxyList: nil, openAccount: {})
                    .background(Theme.surface)
            }.capture(into: folder) { window in
                print("VM list, first capture: " + String(format: "%.3f s", -start.timeIntervalSinceNow))
                guard let host = window.contentView, let scroll = Self.listScrollView(in: host) else { return 1 }
                Self.scrollToFoot(scroll)
                try? await Task.sleep(for: .milliseconds(350))
                return capture(window, name: "vm-list-200-end", into: folder)
            }
        } catch {
            print("FAIL VM list measurement: \(error)")
            return 1
        }
    }

    /// Focused review of the first-launch guide and selection in the two lists. The VM
    /// screen reads real profiles from a disposable vault; no guest is booted.
    private static func machineOnboarding(into folder: URL) async -> Int {
        let guide = MachineSetupGuide(texts: MachineSetupGuide.texts(localize: L))
        var problems = await Shot(name: "vm-setup-guide-full", size: CGSize(width: MachineSetupGuide.width, height: 1230), titled: false) {
            guide
        }.capture(into: folder)
        problems += await Shot(name: "vm-setup-guide-top", size: CGSize(width: MachineSetupGuide.width, height: 540), titled: false) {
            guide
        }.capture(into: folder) { window in
            @MainActor func scrollView(in view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
            }
            guard let host = window.contentView, let scroll = scrollView(in: host), let document = scroll.documentView,
                  document.bounds.height > scroll.contentSize.height else { print("FAIL guide does not scroll"); return 1 }
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: 0, y: document.bounds.height - clip.bounds.height))
            scroll.reflectScrolledClipView(clip)
            try? await Task.sleep(for: .milliseconds(300))
            guard scroll.documentVisibleRect.maxY >= document.bounds.maxY - 1 else { print("FAIL end of guide unreachable"); return 1 }
            return capture(window, name: "vm-setup-guide-end", into: folder)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-vm-inspector-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let vault = try MasterVault.create(in: root, password: "snapshots", iterations: 10_000)
            problems += try await profileEmoji(into: folder, vault: vault)
            let library = VMLibrary(root: root.appendingPathComponent("machines-preview"))
            let base = library.base
            try FileManager.default.createDirectory(at: base.directory, withIntermediateDirectories: true)
            for url in [base.disk, base.auxiliaryStorage, base.hardwareModel, base.machineIdentifier] { try Data().write(to: url) }
            try library.saveBaseInfo(.init(stage: .ready, version: "26.1", build: "preview", toolsVersion: VMGuestTools.version))
            let entry = sampleProxyEntries()[0]
            try ProxyList(entries: [entry]).save(to: vault)
            let proxies = ProxyListModel(vault: vault) { print("FAIL preview proxy list: \($0)") }
            let center = VMCenter(vault: vault, library: library) { print("FAIL preview VM list: \($0)") }
            var first = VMProfile(name: "Studio", proxy: entry.proxy, countryCode: "DE", memoryGB: 6)
            first.createdAt = Date().addingTimeInterval(-9 * 86400)
            first.lastLaunchedAt = Date().addingTimeInterval(-3600)
            first.notes = String(repeating: "Каталог для команды. Сначала проверить фотографии, затем обновить описания. ", count: 4) // l10n: not text
            for profile in [first, VMProfile(name: "Design"), VMProfile(name: "Archive")] { try center.save(profile) } // l10n: not text
            let license = LicenseModel(preview: AccountRecord(), state: nil, configuration: nil)
            for width in [ProfilesScreen.sidebarWidth + 1040, ProfilesScreen.minimumWindowWidth] {
                let size = CGSize(width: width, height: 700)
                problems += await Shot(name: "vm-selection-empty-\(Int(width))", size: size, edges: true) {
                    ProfilesPreview(rows: sampleRows(), section: .virtualMachines, virtualMachines: AnyView(
                        VirtualMachinesScreen(center: center, license: license, proxyList: proxies, openAccount: {})))
                }.capture(into: folder) { window in
                    window.makeKeyAndOrderFront(nil)
                    try? await Task.sleep(for: .milliseconds(200))
                    click(window, at: CGPoint(x: ProfilesScreen.sidebarWidth + 120, y: size.height - ProfilesScreen.headerTop - ProfilesScreen.headerHeight - 42))
                    try? await Task.sleep(for: .milliseconds(400))
                    var issues = capture(window, name: "vm-selection-\(Int(width))", into: folder)
                    if width > ProfilesScreen.minimumWindowWidth {
                        click(window, at: CGPoint(x: width - 50, y: size.height - ProfilesScreen.inspectorTop - 243))
                        try? await Task.sleep(for: .milliseconds(380))
                        issues += capture(window, name: "vm-note-expanded", into: folder)
                        click(window, at: CGPoint(x: ProfilesScreen.sidebarWidth + 120, y: size.height - 225))
                        try? await Task.sleep(for: .milliseconds(300))
                        issues += capture(window, name: "vm-selection-direct", into: folder)
                        click(window, at: CGPoint(x: width - 38, y: size.height - ProfilesScreen.inspectorTop - 34))
                        try? await Task.sleep(for: .milliseconds(300))
                        issues += capture(window, name: "vm-selection-closed", into: folder)
                    }
                    return issues
                }
            }
        } catch {
            print("FAIL VM inspector sample: \(error)")
            problems += 1
        }
        return problems
    }

    /// Exercise the same picker, draft and encrypted settings as profile creation. Some palette
    /// entries (flags, keycaps, joined emoji) contain several Unicode scalars in a single character.
    private static func profileEmoji(into folder: URL, vault: UnlockedVault) async throws -> Int {
        let repository = try ProfileRepository(vault: vault)
        var draft = ProfileDraft()
        draft.name = "Studio" // l10n: not text
        let profileID = UUID()
        let developer = "🧑‍💻"
        var problems = await Shot(name: "profile-emoji-picker", size: CGSize(width: 620, height: 440), titled: false) {
            AvatarGlyphPicker(draft: Binding(get: { draft }, set: { draft = $0 }), avatarID: profileID, sectionKey: "faces")
        }.capture(into: folder) { window in
            click(window, at: CGPoint(x: 526, y: 440 - 146))
            try? await Task.sleep(for: .milliseconds(250))
            guard draft.avatarLetters == developer else { print("FAIL choosing joined emoji"); return 1 }
            return 0
        }
        let profile = try repository.create(name: draft.name, configuration: draft.makeConfiguration())
        let saved = try repository.loadConfiguration(profile.id)
        guard saved.avatar?.letters == developer else { print("FAIL saving the chosen emoji"); return problems + 1 }

        var rows = sampleRows()
        for i in rows.indices { rows[i].name = String(format: L("editor.defaultName"), i + 1) }
        rows[0].avatar = .init(letters: "🦊")
        rows[1].avatar = .init(letters: "🇩🇪")
        rows[2].avatar = saved.avatar
        rows[3].avatar = .init(letters: "€")
        rows[4].avatar = .init(letters: "1️⃣")
        problems += await Shot(name: "profile-avatars", size: CGSize(width: 1450, height: 680), edges: true) {
            ProfilesPreview(rows: rows, showsInspector: true, selected: [rows[2].id])
        }.capture(into: folder)
        let choices = AvatarGlyphSection.all.flatMap(\.glyphs)
        for item in choices {
            draft.avatarLetters = item.glyph
            try repository.saveConfiguration(draft.makeConfiguration(), for: profile.id)
            let reread = try repository.loadConfiguration(profile.id)
            if ProfileAvatarStyle.glyph(for: profile.name, style: reread.avatar) != item.glyph {
                print("FAIL avatar round trip: \(item.name)")
                problems += 1
            }
        }
        if problems == 0 { print("PASS picker, creation and all \(choices.count) avatar choices") }
        return problems
    }

    private static func proxyList(into folder: URL) async -> Int {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-snapshots-proxies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let vault = try MasterVault.create(in: root, password: "snapshots", iterations: 10_000)
            let entries = sampleProxyEntries()
            let berlin = entries[0], silent = entries[3], substitute = entries[6], service = entries[entries.count - 1]
            try ProxyList(entries: entries).save(to: vault)
            let proxies = ProxyListModel(vault: vault) { print("FAIL sample proxy list: \($0)") }
            let counts = [ProxyList.identity(of: berlin.proxy): 3, ProxyList.identity(of: silent.proxy): 2,
                          ProxyList.identity(of: entries[1].proxy): 1]
            // The sample rows' profiles, with their glyphs' colours.
            let sample = sampleRows()
            func using(_ indices: [Int]) -> [ProxyProfileReference] {
                indices.map { ProxyProfileReference(id: sample[$0].id, name: sample[$0].name, avatar: sample[$0].avatar) }
            }
            let names = [ProxyList.identity(of: berlin.proxy): using([1, 2, 4]),
                         ProxyList.identity(of: silent.proxy): using([8, 6]),
                         ProxyList.identity(of: entries[1].proxy): using([3])]
            var problems = 0
            // The Profiles window's Proxies section with its inspector: wide, with a proxy that stays
            // silent selected; in the narrowest window, with one that works (the inspector over the list).
            let rows = sampleRows()
            func section(selecting ids: Set<UUID>) -> AnyView {
                AnyView(ProxyListPanel(proxies: proxies, profileCounts: counts, profilesUsing: names, selection: .constant(ids)))
            }
            problems += await Shot(name: "proxies", size: CGSize(width: 1400, height: 860), edges: true) {
                ProfilesPreview(rows: rows, section: .proxies, proxyCount: entries.count, proxies: section(selecting: [silent.id]))
            }.capture(into: folder)
            problems += await Shot(name: "proxies-substitute-dns", size: CGSize(width: 1400, height: 860), edges: true) {
                ProfilesPreview(rows: rows, section: .proxies, proxyCount: entries.count, proxies: section(selecting: [substitute.id]))
            }.capture(into: folder)
            problems += await Shot(name: "proxies-service", size: CGSize(width: 1400, height: 860), edges: true) {
                ProfilesPreview(rows: rows, section: .proxies, proxyCount: entries.count, proxies: section(selecting: [service.id]))
            }.capture(into: folder)
            problems += await Shot(name: "proxies-working", size: CGSize(width: 1400, height: 860), edges: true) {
                ProfilesPreview(rows: rows, section: .proxies, proxyCount: entries.count, proxies: section(selecting: [berlin.id]))
            }.capture(into: folder)
            problems += await Shot(name: "proxies-several", size: CGSize(width: 1400, height: 860), edges: true) {
                ProfilesPreview(rows: rows, section: .proxies, proxyCount: entries.count,
                                proxies: section(selecting: [berlin.id, silent.id, entries[1].id]))
            }.capture(into: folder)
            problems += await Shot(name: "proxies-narrow", size: CGSize(width: ProfilesScreen.minimumWindowWidth, height: 620), edges: true) {
                ProfilesPreview(rows: rows, section: .proxies, proxyCount: entries.count, proxies: section(selecting: [berlin.id]))
            }.capture(into: folder)
            // Only the proxies that did not answer: the silent one selected, with "Replace in
            // Profiles…" for the two profiles on it.
            let failing = AnyView(ProxyListPanel(proxies: proxies, profileCounts: counts, profilesUsing: names,
                                                 selection: .constant([silent.id]), filter: .failing))
            problems += await Shot(name: "proxies-failing", size: CGSize(width: 1400, height: 860), edges: true) {
                ProfilesPreview(rows: rows, section: .proxies, proxyCount: entries.count, proxies: failing)
            }.capture(into: folder)
            problems += await Shot(name: "sheet-proxy-edit", size: CGSize(width: 560, height: 400), titled: false) {
                ProxyEditView(proxies: proxies, entry: berlin, profileCount: 3)
            }.capture(into: folder)
            // Add: a line without a scheme, checked — the type the check found, where it exits.
            var added = ProxyLine(text: "198.51.100.23:3128:dave:correct-horse")
            if let proxy = added.checkable {
                added.check = ProxyLine.Check(proxy: proxy, result: sampleWorks(.httpConnect, "198.51.100.23", "NL", "Europe/Amsterdam",
                                                                                "Amsterdam", [138, 142, 160]))
            }
            let addLine = added
            problems += await Shot(name: "sheet-proxy-add", size: CGSize(width: 560, height: 680), titled: false) {
                ProxyEditView(proxies: proxies, entry: nil, profileCount: 0, line: addLine, onOpenVPN: { _ in })
            }.capture(into: folder)
            problems += await proxyAdding(into: folder, proxies: proxies, rows: rows)
            problems += await Shot(name: "sheet-proxy-add-unreadable", size: CGSize(width: 560, height: 380), titled: false) {
                ProxyEditView(proxies: proxies, entry: nil, profileCount: 0, line: ProxyLine(text: "1.2.3.4:1080:alice"))
            }.capture(into: folder)
            problems += await Shot(name: "sheet-proxy-export", size: CGSize(width: 500, height: 360), titled: false) {
                ProxyExportView(proxies: proxies, selection: [berlin.id, silent.id])
            }.capture(into: folder)
            let problem = ProxyProblem(profileID: UUID(), profileName: "Northwind", proxy: silent.proxy,
                                       diagnosis: ProxyDiagnosis(verdict: .silent, connectedAddress: "198.51.100.40"))
            problems += await Shot(name: "sheet-proxy-problem", size: CGSize(width: 580, height: 600), titled: false) {
                ProxyProblemPanel(problem: problem, more: 1, check: { nil }, close: {}, showInList: {})
            }.capture(into: folder)
            problems += await Shot(name: "narrow-sheet-proxy-problem", size: narrow(CGSize(width: 580, height: 600)), titled: false) {
                ProxyProblemPanel(problem: problem, more: 1, check: { nil }, close: {}, showInList: {})
                    .environment(\.sheetRoom, narrowRoom)
            }.capture(into: folder)
            return problems
        } catch {
            print("FAIL could not make the sample proxy list: \(error)")
            return 1
        }
    }

    // MARK: Adding: a proxy, a link, OpenVPN

    /// What Add offers (the owner did not find OpenVPN or the links in 0.1.18): its choices, as
    /// under the header's Add; Add's sheet empty (the field's example names every form) and with
    /// a VLESS link recognised; OpenVPN's sheet empty and with a file read; the empty list, which
    /// offers the same choices; the profile editor's connection with Add to List…, under New and
    /// under From the List with the list empty.
    private static func proxyAdding(into folder: URL, proxies: ProxyListModel, rows: [ProfileRowItem]) async -> Int {
        var problems = 0
        problems += await Shot(name: "proxies-add-choices", size: CGSize(width: 320, height: 300), titled: false) {
            ProxyAddChoicesView(choose: { _ in }, importList: {})
                .background(Theme.raised)
        }.capture(into: folder)
        problems += await Shot(name: "sheet-proxy-add-empty", size: CGSize(width: 560, height: 680), titled: false) {
            ProxyEditView(proxies: proxies, entry: nil, profileCount: 0, onOpenVPN: { _ in })
        }.capture(into: folder)
        let link = "vless://b831381d-6324-4d53-ad4f-8cda48b30811@nl1.example.com:443?encryption=none&flow=xtls-rprx-vision" // l10n: not text
            + "&security=reality&sni=www.example.com&pbk=SbVKOEMjK0sIlbwg4akyBg5mL5KZwwB-ed4eEE7YnRc&sid=6ba85179e30d4fc2&type=tcp#Amsterdam" // l10n: not text
        problems += await Shot(name: "sheet-proxy-add-link", size: CGSize(width: 560, height: 470), titled: false) {
            ProxyEditView(proxies: proxies, entry: nil, profileCount: 0, line: ProxyLine(text: link), choice: .link, onOpenVPN: { _ in })
        }.capture(into: folder)
        problems += await Shot(name: "sheet-openvpn-add", size: CGSize(width: 560, height: 420), titled: false) {
            OpenVPNImportView(proxies: proxies)
        }.capture(into: folder)
        // A provider's file, read as the sheet opens (dropped on Add's sheet, or opened in the Finder).
        let ovpnFolder = FileManager.default.temporaryDirectory.appendingPathComponent("pb-snapshots-ovpn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ovpnFolder) }
        let ovpn = ovpnFolder.appendingPathComponent("Amsterdam-UDP.ovpn")
        let certificate = "-----BEGIN CERTIFICATE-----\nMIIBszCCAVmgAwIBAgIUQ0E=\n-----END CERTIFICATE-----" // l10n: not text
        let configuration = ["client", "dev tun", "remote nl1.vpn.example.net 1194 udp", "remote nl2.vpn.example.net 443 tcp", // l10n: not text
                             "nobind", "persist-tun", "remote-cert-tls server", "cipher AES-256-GCM", "auth-user-pass", // l10n: not text
                             "<ca>", certificate, "</ca>"].joined(separator: "\n") // l10n: not text
        do {
            try FileManager.default.createDirectory(at: ovpnFolder, withIntermediateDirectories: true)
            try configuration.write(to: ovpn, atomically: true, encoding: .utf8)
            problems += await Shot(name: "sheet-openvpn-add-file", size: CGSize(width: 560, height: 560), titled: false) {
                OpenVPNImportView(proxies: proxies, file: ovpn)
            }.capture(into: folder)
            // Stressed: a long file name, many servers, many notices.
            let long = ovpnFolder.appendingPathComponent("Provider-Netherlands-Amsterdam-Mobile-4G-Rotating-Pool-UDP-1194-very-long-name.ovpn")
            let stressed = ["client", "dev tun"] + (1...12).map { "remote nl\($0).vpn.example.net 1194 udp" } // l10n: not text
                + ["nobind", "persist-tun", "persist-key", "resolv-retry infinite", "verb 3", "mute 20", "route-delay 2", // l10n: not text
                   "redirect-gateway def1", "user nobody", "group nogroup", "remote-cert-tls server", "auth-user-pass", // l10n: not text
                   "<ca>", certificate, "</ca>"] // l10n: not text
            try stressed.joined(separator: "\n").write(to: long, atomically: true, encoding: .utf8)
            problems += await Shot(name: "sheet-openvpn-add-long", size: CGSize(width: 560, height: 600), titled: false) {
                OpenVPNImportView(proxies: proxies, file: long)
            }.capture(into: folder)
        } catch {
            print("FAIL could not write the sample .ovpn: \(error)")
            problems += 1
        }
        // The empty list: a vault of its own, with no proxy.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-snapshots-proxies-empty-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let vault = try MasterVault.create(in: root, password: "snapshots", iterations: 10_000)
            let empty = ProxyListModel(vault: vault) { print("FAIL sample empty proxy list: \($0)") }
            problems += await Shot(name: "proxies-empty", size: CGSize(width: 1400, height: 860), edges: true) {
                ProfilesPreview(rows: rows, section: .proxies, proxyCount: 0,
                                proxies: AnyView(ProxyListPanel(proxies: empty, selection: .constant([]))))
            }.capture(into: folder)
            problems += await Shot(name: "proxies-empty-narrow", size: CGSize(width: ProfilesScreen.minimumWindowWidth, height: 760), edges: true) {
                ProfilesPreview(rows: rows, section: .proxies, proxyCount: 0,
                                proxies: AnyView(ProxyListPanel(proxies: empty, selection: .constant([]))))
            }.capture(into: folder)
        } catch {
            print("FAIL could not make the empty proxy list: \(error)")
            problems += 1
        }
        // The editor: New, empty (the field's example names the links), and From the List with
        // the list empty — Add to List… beside the connection's choice in both.
        var fresh = ProfileDraft()
        fresh.name = "Northwind"
        fresh.proxyMode = .new
        var savedEmpty = fresh
        savedEmpty.proxyMode = .saved
        for (name, sample) in [("editor-network-add", fresh), ("editor-network-saved-empty", savedEmpty)] {
            problems += await Shot(name: name, size: ProfileEditorForm.size, titled: false) {
                EditorPreview(draft: sample, topic: .connection, isNew: true)
            }.capture(into: folder)
        }
        return problems
    }

    // MARK: The list after a profile comes back

    /// The owner, 1 November: a profile's window closed and the Profiles window came back with
    /// "Profiles: 29" over a blank list, its rows there only once scrolled up. The same steps in a
    /// window of the app's: 29 profiles, none running, the list scrolled to its foot; the last one
    /// launched (its row goes up to Running, at the list's top, out of sight), its window over this
    /// one; stopped (sealing, still among Running), this window back in front; sealed (back among
    /// the others, Running gone). Where the list is scrolled to it must show rows, back in front
    /// and once sealed (`list-return-back.png`, `list-return.png`). The control takes the same
    /// steps with the list in its former shape (`lazyProfileListControl`): blank there, the steps
    /// leave that list as the owner saw it and the check sees it; rows there too, they do not here,
    /// and the check cannot tell — said, not passed.
    private static func listAfterReturn(into folder: URL) async -> Int {
        guard let list = await returnSteps(name: "list-return", lazy: false, into: folder) else { return 1 }
        var problems = 0
        for (moment, sight) in [("back in front", list.back), ("once sealed", list.sealed)] {
            if sight.showsRows {
                print("PASS list-return: \(moment), the list shows its rows where it is scrolled to — \(sight.said)")
            } else {
                print("FAIL list-return: \(moment), the list is blank where it is scrolled to — \(sight.said)")
                problems += 1
            }
        }
        guard let control = await returnSteps(name: "list-return-control", lazy: true, into: folder) else {
            print("FAIL list-return-control: its steps could not be taken — the check cannot tell")
            return problems + 1
        }
        if control.back.showsRows && control.sealed.showsRows {
            print("WARN list-return-control: the list's former shape shows its rows too (back in front: \(control.back.said); "
                + "once sealed: \(control.sealed.said)) — here the steps do not leave it blank, so the check cannot tell")
        } else {
            print("PASS list-return-control: the list's former shape is blank after the same steps (back in front: "
                + "\(control.back.said); once sealed: \(control.sealed.said)) — the check sees what the owner saw")
        }
        return problems
    }

    /// What the list's viewport showed: how far down it was scrolled, and the share of bright
    /// pixels — the rows' text — in its upper and lower halves.
    private struct ReturnSight {
        var scrolledDown: CGFloat
        var contentHeight: CGFloat
        var upper: Double
        var lower: Double

        /// Rows' names are 0.9–3 % of a band of the list in CI run 556's pictures of it; where only
        /// the window's black and its eclipses are drawn, 0 %.
        static let rowsShare = 0.0015
        var showsRows: Bool { upper >= Self.rowsShare && lower >= Self.rowsShare }
        var said: String {
            String(format: "bright %.2f %% above, %.2f %% below, scrolled %ld pt down of %ld", upper * 100, lower * 100,
                   Int(scrolledDown), Int(contentHeight))
        }
    }

    private struct ReturnSights {
        var back: ReturnSight
        var sealed: ReturnSight
    }

    /// 29 profiles, none running, each with a name in the rows' brightest text.
    private static func returnRows() -> [ProfileRowItem] {
        let mac = ProfileRowItem.appearsAs(DeviceGenerations.resolved(id: "macos-26"), hostSafariVersion: HostSafari.version)
        let countries: [String?] = ["DE", "NL", "US", "PT", nil, "FR", "PL"]
        let now = Date()
        return (1...29).map { n -> ProfileRowItem in
            let byte = UInt8(n)
            let exit: ProfileExit = countries[n % countries.count].map {
                .proxy(endpoint: "\($0.lowercased()).gateway.example:1080", countryCode: $0) // l10n: not text
            } ?? .direct
            return ProfileRowItem(id: UUID(uuid: (0x29, byte, 0x5E, 0x17, 0, byte, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, byte)),
                                  name: String(format: "Account %02d", n), activity: .stopped, exit: exit, // l10n: not text
                                  ephemeral: false, appearsAs: mac, lastUsed: now.addingTimeInterval(TimeInterval(-n * 3_600)))
        }
    }

    /// The steps in a window of the app's, the list as it is or (`lazy`) in its former shape; nil
    /// when they could not be taken, which is said.
    private static func returnSteps(name: String, lazy: Bool, into folder: URL) async -> ReturnSights? {
        let live = LiveRows(returnRows())
        guard let last = live.rows.last?.id else { return nil }
        let size = CGSize(width: 1180, height: 740)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 60, y: 60), size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        Theme.applyAppWindow(to: window)
        let host = NSHostingView(rootView: LiveProfilesPreview(live: live)
            .environment(\.colorScheme, .dark)
            .environment(\.lumenStillFrame, true)
            .environment(\.lazyProfileListControl, lazy)
            .environment(\.tagColors, sampleTagColors)
            .tint(Theme.accentFill))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(size)
        window.orderFrontRegardless()
        window.makeKey()
        defer {
            window.orderOut(nil)
            window.close()
        }
        try? await Task.sleep(nanoseconds: 900_000_000)
        guard let scroll = listScrollView(in: host) else {
            print("FAIL \(name): the list's scroll view was not found — the check cannot tell")
            return nil
        }
        scrollToFoot(scroll)
        try? await Task.sleep(nanoseconds: 500_000_000)
        guard scrolledDown(scroll) > 200 else {
            print("FAIL \(name): the list did not scroll down (\(Int(scrolledDown(scroll))) pt of \(Int(contentHeight(scroll)))) — the check cannot tell")
            return nil
        }
        // Launched: its row goes up to Running, at the list's top.
        live.set(last, .starting)
        try? await Task.sleep(nanoseconds: 400_000_000)
        // Its window comes over this one.
        let profileWindow = NSWindow(contentRect: window.frame.insetBy(dx: -20, dy: -20), styleMask: [.borderless],
                                     backing: .buffered, defer: false)
        profileWindow.isReleasedWhenClosed = false
        profileWindow.backgroundColor = .white
        profileWindow.orderFrontRegardless()
        live.set(last, .running)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        // Stopped: sealing, still among Running.
        live.set(last, .sealing)
        try? await Task.sleep(nanoseconds: 400_000_000)
        // Its window closes; this one comes back in front (AppModel.activateProfilesWindow).
        profileWindow.orderOut(nil)
        profileWindow.close()
        window.orderFrontRegardless()
        window.makeKey()
        try? await Task.sleep(nanoseconds: 900_000_000)
        guard let back = sight(of: host, scroll: scroll, name: "\(name)-back", into: folder) else { return nil }
        // Sealed: back among the others, Running gone.
        live.set(last, .stopped)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard let sealed = sight(of: host, scroll: scroll, name: name, into: folder) else { return nil }
        return ReturnSights(back: back, sealed: sealed)
    }

    /// The list's scroll view: of those in the window, the one with the tallest content.
    private static func listScrollView(in view: NSView) -> NSScrollView? {
        func all(_ view: NSView) -> [NSScrollView] {
            var found = view.subviews.flatMap(all)
            if let scroll = view as? NSScrollView { found.append(scroll) }
            return found
        }
        return all(view).max { contentHeight($0) < contentHeight($1) }
    }

    private static func contentHeight(_ scroll: NSScrollView) -> CGFloat {
        scroll.documentView?.frame.height ?? 0
    }

    /// How far from the top of its content the list is scrolled.
    private static func scrolledDown(_ scroll: NSScrollView) -> CGFloat {
        let clip = scroll.contentView.bounds
        guard let document = scroll.documentView else { return 0 }
        return document.isFlipped ? clip.minY : document.frame.height - clip.maxY
    }

    private static func scrollToFoot(_ scroll: NSScrollView) {
        guard let document = scroll.documentView else { return }
        let clip = scroll.contentView
        let y = document.isFlipped ? max(0, document.frame.height - clip.bounds.height) : 0
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    /// The window's picture now (`<name>.png`) and what the list's viewport shows in it, without
    /// the rows' left inset and the scroller.
    private static func sight(of host: NSView, scroll: NSScrollView, name: String, into folder: URL) -> ReturnSight? {
        host.layoutSubtreeIfNeeded()
        host.display()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            print("FAIL no bitmap for \(name)")
            return nil
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]),
           (try? data.write(to: folder.appendingPathComponent("\(name).png"))) != nil {
            print("WROTE \(name).png (\(rep.pixelsWide)×\(rep.pixelsHigh))")
        } else {
            print("FAIL could not write \(name).png")
            return nil
        }
        let frame = scroll.convert(scroll.bounds, to: host)
        let top = host.isFlipped ? frame.minY : host.bounds.height - frame.maxY
        let scale = CGFloat(rep.pixelsWide) / max(1, host.bounds.width)
        let x0 = Int((frame.minX + 24) * scale), x1 = Int((frame.maxX - 24) * scale)
        let y0 = Int((top + 8) * scale), y1 = Int((top + frame.height - 8) * scale)
        guard x1 - x0 > 100, y1 - y0 > 100 else {
            print("FAIL \(name): the list's viewport is \(Int(frame.width))×\(Int(frame.height)) pt — the check cannot tell")
            return nil
        }
        func share(_ from: Int, _ to: Int) -> Double {
            var bright = 0, all = 0
            for y in stride(from: from, to: to, by: 2) {
                for x in stride(from: x0, to: x1, by: 2) {
                    guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    all += 1
                    let luminance = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
                    if luminance > 0.6 { bright += 1 }
                }
            }
            return all == 0 ? 0 : Double(bright) / Double(all)
        }
        let middle = (y0 + y1) / 2
        return ReturnSight(scrolledDown: scrolledDown(scroll), contentHeight: contentHeight(scroll),
                           upper: share(y0, middle), lower: share(middle, y1))
    }

    // MARK: Click test

    /// Posts a click onto the New Profile button (in the band under the transparent title bar)
    /// and onto the Lock button (at the sidebar's foot) and reports whether each reached its action.
    private static func clickTest(_ window: NSWindow, clicks: ClickLog) async -> Int {
        window.makeKeyAndOrderFront(nil)
        try? await Task.sleep(nanoseconds: 300_000_000)
        // The content view runs under the title bar (full-size content): its top is the window's top.
        let height = window.contentView?.bounds.height ?? window.frame.height
        let width = window.contentView?.bounds.width ?? window.frame.width
        // New Profile: the header's last button, its right edge `headerTrailing` from the window's,
        // in the middle of the header's height (the layout's own numbers, `ProfilesScreen`).
        click(window, at: NSPoint(x: width - ProfilesScreen.headerTrailing - 30,
                                  y: height - ProfilesScreen.headerTop - ProfilesScreen.headerHeight / 2))
        // Lock: the sidebar's last row, from 12 pt to the Settings button, 14 pt above the bottom, 30 pt high.
        click(window, at: NSPoint(x: ProfilesScreen.sidebarWidth / 2, y: 14 + 15))
        try? await Task.sleep(nanoseconds: 600_000_000)
        var problems = 0
        for (name, count) in [("header New Profile (under the title bar)", clicks.newProfile), ("sidebar Lock", clicks.lock)] {
            if count == 1 {
                print("PASS click reached \(name)")
            } else {
                print("FAIL click on \(name) arrived \(count) times (window key: \(window.isKeyWindow))")
                problems += 1
            }
        }
        return problems
    }

    /// The sheet a window shows lies within the window, not cut by it: for the window that gives
    /// its sheets their room. For the control, which does not, the sheet is expected cut; one that
    /// fits there too means the check cannot tell, which is said. Writes `<name>-sheet.png`.
    private static func sheetFitTest(_ window: NSWindow, name: String, givesRoom: Bool, into folder: URL) async -> Int {
        var attached: NSWindow?
        for _ in 0..<50 where attached == nil {
            attached = window.attachedSheet
            if attached == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        guard let sheet = attached else {
            print("FAIL \(name): no sheet appeared on the window")
            return 1
        }
        // The sheet slides out of the title bar: its frame is final once that is over.
        try? await Task.sleep(nanoseconds: 800_000_000)
        let fits = window.frame.insetBy(dx: -0.5, dy: -0.5).contains(sheet.frame)
        let sizes = "window \(Int(window.frame.width))×\(Int(window.frame.height)), "
            + "sheet \(Int(sheet.frame.width))×\(Int(sheet.frame.height)) "
            + "at \(Int(sheet.frame.minX - window.frame.minX)), \(Int(window.frame.maxY - sheet.frame.maxY)) from the window's top left"
        var problems = 0
        if let frameView = sheet.contentView?.superview ?? sheet.contentView,
           let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]),
               (try? data.write(to: folder.appendingPathComponent("\(name)-sheet.png"))) != nil {
                print("WROTE \(name)-sheet.png (\(rep.pixelsWide)×\(rep.pixelsHigh))")
            } else {
                print("FAIL could not write \(name)-sheet.png")
                problems += 1
            }
        }
        if givesRoom {
            print("\(fits ? "PASS" : "FAIL") a sheet of the narrowest window lies within it: \(sizes)")
            problems += fits ? 0 : 1
        } else if fits {
            print("WARN \(name): the sheet fits without the room too, so the check cannot tell: \(sizes)")
        } else {
            print("PASS the control's sheet, at the size it asks for, is cut by the window: \(sizes)")
        }
        window.endSheet(sheet)
        sheet.orderOut(nil)
        return problems
    }

    private static func click(_ window: NSWindow, at point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil,
                                              eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    // MARK: Browser window

    /// Opens a real browser window of a running profile — ephemeral, through a SOCKS5 proxy whose
    /// last known exit is Germany, with a few bookmarks and visited pages — and captures it with
    /// its start page, then with three tabs. Nothing listens on the proxy's port, and nothing here
    /// is loaded from the network.
    private static func browserWindows(into folder: URL) async -> Int {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-snapshots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let repository = try ProfileRepository(vault: MasterVault.create(in: root, password: "snapshots", iterations: 10_000))
            let proxy = ProxySettings(kind: .socks5, host: "127.0.0.1", port: 9)
            let profile = try repository.create(name: "Northwind", configuration: ProfileConfiguration(
                proxy: proxy, ephemeral: true, matchProxyLocation: false))
            let key = try repository.profileKey(for: profile.id)
            let configuration = try repository.loadConfiguration(profile.id, key: key)
            let library = ProfileLibrary(
                history: try repository.historyStore(for: profile.id, key: key, policy: configuration.historyPolicy, persistent: false),
                bookmarks: try repository.bookmarkStore(for: profile.id, key: key),
                recordsHistory: true)
            let passwordSettings = ProfilePasswordSettings(repository: repository, profileID: profile.id, profileName: profile.name,
                                                           launchConfiguration: configuration)
            // As a launch with a proxy does (ProfileManager.launch).
            await ContentRules.prepare()
            let session = try BrowserSession(profileID: profile.id, profileName: profile.name, configuration: configuration,
                                             passwordVault: try repository.passwordVault(for: profile.id),
                                             passwordSettings: passwordSettings, library: library)
            defer { session.shutDown() }
            session.exitLocation = ProxyLocation(timeZoneIdentifier: "Europe/Berlin", countryCode: "DE",
                                                 proxyEndpoint: ProxyLocation.endpoint(of: proxy))
            let favourites = [("Northwind App", "https://app.northwind.example/"), ("Team Docs", "https://docs.northwind.example/"),
                              ("Mail", "https://mail.northwind.example/"), ("Calendar", "https://calendar.northwind.example/"),
                              ("Analytics", "https://analytics.northwind.example/"), ("Status", "https://status.northwind.example/")]
            for (title, address) in favourites {
                if let url = URL(string: address) { _ = library.addBookmark(title: title, url: url) }
            }
            let visited = [("Inbox — Mail", "https://mail.northwind.example/inbox"),
                           ("Q3 report — Team Docs", "https://docs.northwind.example/q3"),
                           ("Dashboard — Northwind", "https://app.northwind.example/dashboard")]
            for (title, address) in visited {
                if let url = URL(string: address) { library.recordVisit(url: url, title: title) }
            }
            let controller = session.openWindow(url: nil)
            guard let window = controller.window else {
                print("FAIL no browser window")
                return 1
            }
            var problems = 0
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            problems += capture(window, name: "browser-start", into: folder)
            for title in ["Northwind — Dashboard", "Q3 report — Team Docs"] {
                let tab = controller.addTab(url: nil, select: false, afterSelected: false)
                tab?.webView.loadHTMLString("<!doctype html><title>\(title)</title><body></body>", baseURL: nil)
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            problems += capture(window, name: "browser-tabs", into: folder)
            window.close()
            return problems
        } catch {
            print("FAIL browser window snapshot: \(error)")
            return 1
        }
    }

    /// Writes `window` as it is on screen (its frame view: title bar and toolbar included).
    static func capture(_ window: NSWindow, name: String, into folder: URL) -> Int {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            print("FAIL no bitmap for \(name)")
            return 1
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            print("FAIL could not encode \(name)")
            return 1
        }
        do {
            try data.write(to: folder.appendingPathComponent("\(name).png"))
            print("WROTE \(name).png (\(rep.pixelsWide)×\(rep.pixelsHigh))")
            return 0
        } catch {
            print("FAIL could not write \(name): \(error)")
            return 1
        }
    }

    /// A proxied profile whose last lookup found Germany, two minutes ago.
    static func sampleDraft() -> ProfileDraft {
        var draft = ProfileDraft()
        draft.name = "Northwind"
        draft.warnOnProxyIPChange = true
        let proxy = ProxySettings(kind: .socks5, host: "proxy.northwind.example", port: 1080, username: "nw-team",
                                  password: "correct-horse")
        draft.proxyMode = .new
        draft.proxyLine = ProxyLine(proxy: proxy)
        draft.lastProxyLocation = ProxyLocation(timeZoneIdentifier: "Europe/Berlin", countryCode: "DE",
                                                proxyEndpoint: ProxyLocation.endpoint(of: proxy),
                                                resolvedAt: Date().addingTimeInterval(-120))
        return draft
    }

    /// `ProfileSummary` has no public initialiser; a sample is decoded like a stored one.
    static func sampleSummary(name: String, id: UUID) -> ProfileSummary? {
        let json = #"{"id":"\#(id.uuidString)","name":"\#(name)","createdAt":0,"revision":1}"#
        return try? JSONDecoder().decode(ProfileSummary.self, from: Data(json.utf8))
    }

    final class ClickLog {
        var newProfile = 0
        var lock = 0
    }

    // MARK: Sample data

    /// A profile in this app's window and Safari, as a snapshot of each might read: the same
    /// engine, Safari's own interfaces missing, the window's bars of another height.
    static func whatSitesSeeSample() -> (profile: SiteSnapshot, safari: SiteSnapshot) {
        let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.1 Safari/605.1.15"
        let shared: [String: String] = [
            "probe.ua": ua, "probe.platform": "MacIntel", "probe.language": "de-DE", "probe.languages": "de-DE",
            "probe.hardwareConcurrency": "8", "probe.timeZone": "Europe/Berlin", "probe.tzOffset": "-60",
            "probe.screen": "1512x982", "probe.colorDepth": "30", "geometry.devicePixelRatio": "2",
            "geometry.screen": "1512x982x1512x944x0x38", "probe.webgl.renderer": "Apple GPU", "probe.fonts": "13",
            "headers.navigation.order": "Host,Upgrade-Insecure-Requests,Accept,User-Agent,Accept-Language,Priority,Accept-Encoding,Connection",
            "headers.navigation.user-agent": ua, "headers.navigation.accept-language": "de-DE,de;q=0.9",
            "tls.ja4": "t13d2014h2_a09f3c656075_e42f34c56612", "tls.alpn": "h2,http/1.1",
            "tls.supportedGroups": "0x11ec,0x001d,0x0017,0x0018,0x0019", "apis.quota": "1006632960",
            "apis.permission.geolocation": "prompt",
        ]
        var profile = shared, safari = shared
        profile["probe.safari"] = "undefined"
        safari["probe.safari"] = "[object SafariRemoteNotification]|pushNotification"
        profile["probe.features.window.ApplePaySetup"] = "undefined"
        safari["probe.features.window.ApplePaySetup"] = "function"
        profile["probe.windowOwnCount"] = "1029"
        safari["probe.windowOwnCount"] = "1044"
        profile["geometry.chrome"] = "0x80"
        safari["geometry.chrome"] = "0x87"
        profile["geometry.outer"] = "1470x919"
        safari["geometry.outer"] = "1280x800"
        safari["apis.voices"] = "184"
        return (SiteSnapshot(values: profile), SiteSnapshot(values: safari))
    }

    /// The palette's commands for the sample rows, as the Profiles window builds them.
    static func paletteSample(_ rows: [ProfileRowItem]) -> [CommandPaletteView.Command] {
        var commands = [CommandPaletteView.Command(id: "new", title: L("palette.newProfile"), symbol: "plus", shortcut: "⌘N", run: {})]
        for row in rows {
            let detail = row.paletteDetail
            let key = row.isRunning ? "palette.newWindow" : "palette.launch"
            commands.append(CommandPaletteView.Command(id: "row-\(row.id)", title: String(format: L(key), row.name),
                                                       detail: detail, symbol: row.isRunning ? "macwindow.badge.plus" : "play.circle",
                                                       group: .profiles, run: {}))
        }
        commands.append(CommandPaletteView.Command(id: "proxies", title: L("palette.proxies"), symbol: "network", run: {}))
        for section in SettingsSection.allCases.prefix(4) {
            commands.append(CommandPaletteView.Command(id: section.rawValue, title: String(format: L("palette.settings"), L(section.titleKey)),
                                                       symbol: section.symbol, group: .settings, run: {}))
        }
        return commands
    }

    /// What the inspector shows of the sample's Northwind: its settings, what it keeps, its proxy's
    /// last check.
    static func inspectorSample() -> InspectorInfo {
        let proxy = ProxySettings(kind: .socks5, host: "proxy.northwind.example", port: 1080) // l10n: not text
        var configuration = ProfileConfiguration(proxy: proxy)
        configuration.matchProxyLocation = true
        configuration.webRTCPolicy = .relayOnly
        configuration.lastProxyLocation = ProxyLocation(timeZoneIdentifier: "Europe/Berlin", countryCode: "DE", // l10n: not text
                                                        proxyEndpoint: ProxyLocation.endpoint(of: proxy), exitIP: "203.0.113.47")
        configuration.languageOverride = "de-DE" // l10n: not text
        configuration.windowSize = .custom(width: 1440, height: 900)
        configuration.tags = ["ads", "DE"] // l10n: not text
        var check = ProxyCheckResult(checkedAt: Date().addingTimeInterval(-40 * 60), exitIP: "203.0.113.47", countryCode: "DE",
                                     timeZoneIdentifier: "Europe/Berlin", latencyMilliseconds: 84,
                                     city: "Frankfurt am Main") // l10n: not text
        check.udp = .unsupported
        return InspectorInfo(details: ProfileDetails(configuration),
                             counts: ProfileCounts(logins: 6, bookmarks: 41, historyEntries: 271, syncedCookies: 1_284),
                             proxyCheck: check,
                             webDriver: .address("http://127.0.0.1:50777/wd/kT3vQ9mXw2LrB7sYp0Zc/6B0E3C1F-9A2D-4E7B-8C15-0D4F6A7B8C9D"))
    }

    /// The sample vault's tags' colours: some coloured, some not, as a person leaves them.
    static let sampleTagColors: TagColors = {
        var colors = TagColors()
        let chosen = Date(timeIntervalSince1970: 1_800_000_000)
        colors.set(0, for: "ads", at: chosen)
        colors.set(1, for: "clients", at: chosen)
        colors.set(2, for: "warm-up", at: chosen)
        colors.set(6, for: "Q4 campaign", at: chosen)
        return colors
    }()

    static func sampleRows() -> [ProfileRowItem] {
        func id(_ n: UInt8) -> UUID { UUID(uuid: (n, 0x1C, 0x5E, 0x17, 0, n, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, n)) }
        let mac = ProfileRowItem.appearsAs(DeviceGenerations.resolved(id: "macos-26"), hostSafariVersion: HostSafari.version)
        let now = Date()
        return [
            ProfileRowItem(id: id(1), name: "Personal", activity: .running, exit: .direct, ephemeral: false,
                           appearsAs: mac, lastUsed: now),
            ProfileRowItem(id: id(2), name: "Northwind", activity: .running,
                           exit: .proxy(endpoint: "proxy.northwind.example:1080", countryCode: "DE"), ephemeral: false,
                           appearsAs: mac, lastUsed: now, warmUp: WarmUpStatus(phase: .running, visited: 3, total: 12, cookies: 84),
                           tags: ["ads", "DE"], notes: "Renews monthly", avatar: ProfileAvatarStyle(color: 5, letters: "NW")),
            ProfileRowItem(id: id(3), name: "Launch Review", activity: .starting,
                           exit: .proxy(endpoint: "us-east.gateway.example:8080", countryCode: "US"), ephemeral: false,
                           appearsAs: mac, lastUsed: now.addingTimeInterval(-3_600)),
            ProfileRowItem(id: id(4), name: "Research", activity: .stopped,
                           exit: .proxy(endpoint: "nl.gateway.example:1080", countryCode: "NL"), ephemeral: false,
                           appearsAs: mac, lastUsed: now.addingTimeInterval(-86_400),
                           tags: ["warm-up", "Q4 campaign", "NL", "mobile"]),
            ProfileRowItem(id: id(5), name: "Travel", activity: .sealing,
                           exit: .proxy(endpoint: "lisbon.example:1080", countryCode: "PT"), ephemeral: false,
                           appearsAs: mac, lastUsed: now.addingTimeInterval(-60)),
            // Waiting for its turn in a selection's Launch, while "Launch Review" starts.
            ProfileRowItem(id: id(6), name: "Shopping", activity: .stopped, exit: .direct, ephemeral: true,
                           appearsAs: mac, lastUsed: now.addingTimeInterval(-3 * 86_400), launchQueued: true),
            // At its last launch no geolocation service answered through its proxy.
            ProfileRowItem(id: id(7), name: "Banking", activity: .stopped,
                           exit: .proxy(endpoint: "10.20.0.2:3128", countryCode: nil), ephemeral: false,
                           appearsAs: mac, lastUsed: nil, exitUnconfirmed: true, tags: ["ads"]),
            // Its settings could not be read: not "Direct", and it does not start (R1).
            ProfileRowItem(id: id(8), name: "Archive", activity: .stopped, exit: .unreadable, ephemeral: false,
                           appearsAs: "—", lastUsed: now.addingTimeInterval(-30 * 86_400)),
            // Its last launch failed, its proxy not answering: among "Need attention".
            ProfileRowItem(id: id(9), name: "Marketplace US", activity: .stopped,
                           exit: .proxy(endpoint: "us-dal.proxy.example:1080", countryCode: "US"), ephemeral: false,
                           appearsAs: mac, lastUsed: now.addingTimeInterval(-2 * 3_600), tags: ["clients"],
                           problem: "us-dal.proxy.example:1080", proxyFailed: true), // l10n: not text
        ]
    }
}

// MARK: - Capturing

/// One screen to capture: a SwiftUI view in a window of the app's style.
///
/// For design review, not a check of the app's windows: the window is this file's own, made here,
/// and `cacheDisplay` draws the content alone — not the title bar or a toolbar the window server
/// adds. A Settings window with a grey band at its top passed here (the owner, 2 November); the real
/// one is checked by `SettingsWindowCheck`.
@MainActor
/// The profile's chip of Safari's window on the two grounds Safari's toolbar has — light and dark,
/// with the Mac — for four profiles: a colour chosen and one from the id, a glyph chosen, a proxy
/// whose exit is known, one whose exit is not, and a direct connection; a name too long is cut.
private struct SafariProfileMarkerPreview: View {
    @MainActor private var samples: [BrowserChromeModel] { [
        BrowserChromeModel(profileName: "Northwind US", profileID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                           exit: .proxy(endpoint: "us-nyc.proxy.example:1080", countryCode: "US"), avatar: ProfileAvatarStyle(color: 0)),
        BrowserChromeModel(profileName: "Магазин 3", profileID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
                           exit: .proxy(endpoint: "de-ber.proxy.example:1080", countryCode: "DE"), avatar: ProfileAvatarStyle(color: 6, letters: "М3")),
        BrowserChromeModel(profileName: "Ads — Brand", profileID: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
                           exit: .proxy(endpoint: "proxy.example:8080", countryCode: nil), avatar: ProfileAvatarStyle(color: 1)),
        BrowserChromeModel(profileName: "A profile whose name is far too long for a toolbar", profileID: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!,
                           exit: .direct, avatar: ProfileAvatarStyle(color: 3)),
    ] }

    var body: some View {
        VStack(spacing: 0) {
            row(ground: Color(hex: 0xECECEE))
            row(ground: Color(hex: 0x29292B))
        }
    }

    /// A strip the height of Safari's toolbar, the chips where its trailing end has them.
    @MainActor private func row(ground: Color) -> some View {
        HStack(spacing: 14) {
            Spacer(minLength: 0)
            ForEach(samples, id: \.profileID) { model in
                SafariProfileMarkerView(model: model)
            }
        }
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(ground)
    }
}

extension UISnapshots {
    /// The Warm-up section in each of its states, "New warm-up", a run's report and a list of one's
    /// own: drawn from sample values, as the screen is a screen of values (`WarmUpScreen`).
    fileprivate static func warmUp(into folder: URL) async -> Int {
        var problems = 0
        func id(_ byte: UInt8) -> UUID { UUID(uuid: (0x57, byte, 0x5E, 0x17, 0, byte, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, byte)) }
        let now = Date()
        func visit(_ site: String, _ arrival: WarmUpSiteVisit.Arrival = .address, _ outcome: WarmUpSiteVisit.Outcome = .visited,
                   pages: Int = 2, seconds: Double = 84, cookies: Int = 0, detail: String? = nil) -> WarmUpSiteVisit {
            WarmUpSiteVisit(site: site, arrival: arrival, outcome: outcome, pages: pages, seconds: seconds, cookies: cookies, detail: detail)
        }
        let germanSites = [visit("google.de", .query, pages: 3, seconds: 100, cookies: 9), visit("idealo.de", .search, pages: 4, seconds: 171, cookies: 31),
                           visit("otto.de", pages: 3, seconds: 132, cookies: 28), visit("spiegel.de", .search, pages: 3, seconds: 125, cookies: 22),
                           visit("chefkoch.de", cookies: 19), visit("wetter.de", seconds: 72, cookies: 12), visit("tagesschau.de", .search, cookies: 11),
                           visit("kleinanzeigen.de", .address, .timedOut, pages: 0, seconds: 30), visit("amazon.de", .search, pages: 3, seconds: 146, cookies: 17),
                           visit("youtube.com", pages: 1, seconds: 58, cookies: 8), visit("zeit.de", seconds: 69, cookies: 14)]
        func run(_ ago: TimeInterval, _ result: WarmUpRunResult = .finished, sites: [WarmUpSiteVisit], planned: Int = 18, pages: Int = 41,
                 visited: Int = 198, other: Int = 14, country: String = "de", scheduled: Bool = false) -> WarmUpRun {
            WarmUpRun(startedAt: now.addingTimeInterval(-ago - 1_440), endedAt: now.addingTimeInterval(-ago), result: result, scheduled: scheduled,
                      templates: ["day", "shop"], intensity: .normal, countryCode: country, plannedSites: planned, pages: pages, searches: 3, consents: 5,
                      cookiesVisited: visited, cookiesOther: other, sites: sites)
        }
        let fine = run(600, sites: germanSites)
        let blocked = run(2_400, sites: [visit("weather.com", cookies: 14), visit("nytimes.com", .search, pages: 3, cookies: 21),
                                         visit("google.com", .query, .blocked, pages: 0, seconds: 3, detail: "google"),
                                         visit("walmart.com", .address, .blocked, pages: 0, seconds: 3, detail: "perimeterx"),
                                         visit("zillow.com", .address, .blocked, pages: 0, seconds: 4, detail: "perimeterx"),
                                         visit("yelp.com", .address, .blocked, pages: 0, seconds: 3, detail: "datadome"), visit("cnn.com", cookies: 23)],
                          planned: 16, pages: 23, visited: 58, other: 0, country: "us")
        let dead = run(3_300, .proxyNotAnswering, sites: [visit("weather.com", seconds: 96, cookies: 7),
                                                          visit("walmart.com", .address, .failed, pages: 0, seconds: 10),
                                                          visit("cnn.com", .address, .failed, pages: 0, seconds: 10)],
                       planned: 18, pages: 2, visited: 7, other: 0, country: "us")
        var status = WarmUpStatus(phase: .running, visited: 7, total: 20, cookies: 84, secondsRemaining: 540, currentHost: "spiegel.de")
        status.step = "read"
        status.siteNumber = 7
        status.siteCount = 18
        status.pagesRead = 14
        status.searchesTyped = 2
        status.consents = 3
        status.siteVisits = Array(germanSites.prefix(5))
        var typing = WarmUpStatus(phase: .running, visited: 2, total: 24, cookies: 19, secondsRemaining: 1_260, currentHost: "google.com")
        typing.step = "search"
        let template = WarmUpTemplate(name: "Shops DE", addresses: ["https://zalando.de/", "https://www.mediamarkt.de/", "https://lidl.de/", "https://dm.de/"],
                                      searches: ["sneaker sale", "drogerie angebote"])
        let profiles = [
            WarmUpProfileItem(id: id(1), name: "Northwind", tags: ["ads", "DE"], countryCode: "DE", state: .running(status), history: [run(86_400 * 3, sites: germanSites)]),
            WarmUpProfileItem(id: id(2), name: "Ads US 11", tags: ["ads"], countryCode: "US", state: .running(typing)),
            WarmUpProfileItem(id: id(3), name: "Ads US 12", tags: ["ads"], countryCode: "US", state: .waiting(next: true)),
            WarmUpProfileItem(id: id(4), name: "Berlin Shop 05", tags: ["shop"], countryCode: "DE", state: .waiting(next: false)),
            WarmUpProfileItem(id: id(5), name: "Marketplace US", tags: ["clients"], countryCode: "US", state: .attention(dead), history: [dead]),
            WarmUpProfileItem(id: id(6), name: "Ads US 07", tags: ["ads"], countryCode: "US", state: .partly(blocked), history: [blocked]),
            WarmUpProfileItem(id: id(7), name: "Research", countryCode: "NL", state: .never),
            WarmUpProfileItem(id: id(8), name: "Atlas", tags: ["clients"], countryCode: "GB", state: .never),
            WarmUpProfileItem(id: id(9), name: "Berlin Shop 04", tags: ["shop"], countryCode: "DE", state: .warmed(fine, fine.endedAt),
                              history: [fine, run(86_400 * 3, sites: germanSites, visited: 174), run(86_400 * 6, .stopped, sites: Array(germanSites.prefix(4)), pages: 9, visited: 61, other: 0)],
                              repeatHours: 24, nextRun: now.addingTimeInterval(18 * 3_600)),
            WarmUpProfileItem(id: id(10), name: "Personal", countryCode: nil, state: .warmed(nil, now.addingTimeInterval(-86_400))),
            WarmUpProfileItem(id: id(11), name: "Travel", countryCode: "PT", state: .warmed(nil, now.addingTimeInterval(-86_400 * 9))),
        ]
        let queue = WarmUpQueueSummary(done: 5, total: 21, atOnce: 4, secondsLeft: 6_000)
        let section = CGSize(width: 1208, height: 860)
        func screen(_ profiles: [WarmUpProfileItem], queue: WarmUpQueueSummary? = nil, tab: WarmUpScreen.Tab = .profiles, selected: UUID? = nil) -> some View {
            WarmUpScreen(profiles: profiles, queue: queue, templates: [template], tab: tab, selected: selected)
                .background(Theme.backdrop)
        }
        problems += await Shot(name: "warmup-section-live", size: section) { screen(profiles, queue: queue, selected: id(1)) }.capture(into: folder)
        problems += await Shot(name: "warmup-section-paused", size: section) {
            screen(profiles, queue: WarmUpQueueSummary(done: 5, total: 21, paused: true, atOnce: 2, automatic: false))
        }.capture(into: folder)
        let after = profiles.filter { !$0.isRunning && !$0.isWaiting }
        problems += await Shot(name: "warmup-section-warmed", size: section) {
            screen(after, queue: WarmUpQueueSummary(done: 21, total: 21, atOnce: 4, failed: 2), selected: id(9))
        }.capture(into: folder)
        problems += await Shot(name: "warmup-section-dead-proxy", size: section) { screen(after, selected: id(5)) }.capture(into: folder)
        problems += await Shot(name: "warmup-section-captcha", size: section) { screen(after, selected: id(6)) }.capture(into: folder)
        problems += await Shot(name: "warmup-section-narrow", size: CGSize(width: 700, height: 620)) { screen(profiles, queue: queue, selected: id(1)) }.capture(into: folder)
        problems += await Shot(name: "warmup-templates", size: section) { screen(profiles, tab: .templates) }.capture(into: folder)
        problems += await Shot(name: "warmup-history", size: section) { screen(profiles, tab: .history) }.capture(into: folder)
        problems += await Shot(name: "warmup-empty", size: section) {
            screen(profiles.map { item in
                var item = item
                item.state = .never
                item.history = []
                return item
            })
        }.capture(into: folder)
        problems += await Shot(name: "warmup-new-one", size: CGSize(width: 940, height: 680), titled: false) {
            WarmUpNewSheet(request: WarmUpNewRequest(profiles: [id(9)], templates: ["day", "shop"]), profiles: profiles, templates: [template], actions: WarmUpActions())
        }.capture(into: folder)
        problems += await Shot(name: "warmup-new-selection", size: CGSize(width: 940, height: 680), titled: false) {
            WarmUpNewSheet(request: WarmUpNewRequest(profiles: after.map(\.id), templates: ["day", "news", "shop"]), profiles: profiles, templates: [template],
                           actions: WarmUpActions())
        }.capture(into: folder)
        problems += await Shot(name: "warmup-new-nothing-chosen", size: CGSize(width: 940, height: 680), titled: false) {
            WarmUpNewSheet(request: WarmUpNewRequest(profiles: []), profiles: profiles, templates: [template], actions: WarmUpActions())
        }.capture(into: folder)
        problems += await Shot(name: "warmup-report", size: CGSize(width: 760, height: 620), titled: false) {
            WarmUpReportSheet(request: WarmUpReportRequest(profile: profiles[8], run: fine), templates: [template], again: {})
        }.capture(into: folder)
        problems += await Shot(name: "warmup-report-captcha", size: CGSize(width: 760, height: 620), titled: false) {
            WarmUpReportSheet(request: WarmUpReportRequest(profile: profiles[5], run: blocked), templates: [template], again: {})
        }.capture(into: folder)
        problems += await Shot(name: "warmup-report-dead-proxy", size: CGSize(width: 760, height: 620), titled: false) {
            WarmUpReportSheet(request: WarmUpReportRequest(profile: profiles[4], run: dead), templates: [template], again: {})
        }.capture(into: folder)
        problems += await Shot(name: "warmup-own-list", size: CGSize(width: 820, height: 620), titled: false) {
            WarmUpTemplateEditor(template: template, actions: WarmUpActions())
        }.capture(into: folder)
        problems += await Shot(name: "warmup-own-list-new", size: CGSize(width: 820, height: 620), titled: false) {
            WarmUpTemplateEditor(template: nil, actions: WarmUpActions())
        }.capture(into: folder)
        return problems
    }
}

private struct Shot {
    let name: String
    let size: CGSize
    var titled = true
    /// A window of the app's own (Profiles, Settings, the lock screen): hosted as the app hosts it —
    /// filling whatever the window gives, not forced to `size` — over a window background in a probe
    /// colour no screen uses. Where that colour, or nothing at all, shows along an edge, the content
    /// does not reach the window's edge there (`edgeProblems`): the owner's Settings window had a
    /// band of the system's grey at its foot (1 November), and a window background in the content's
    /// own tone had hidden it from every snapshot.
    var edges = false
    let content: () -> AnyView

    init<V: View>(name: String, size: CGSize, titled: Bool = true, edges: Bool = false,
                  @ViewBuilder content: @escaping () -> V) {
        self.name = name
        self.size = size
        self.titled = titled
        self.edges = edges
        self.content = { AnyView(content()) }
    }

    /// A colour no screen of the app uses.
    private static let probe = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)

    /// Shows the window, lets SwiftUI and AppKit settle, writes `<name>.png` (the whole window,
    /// title bar included) and returns the number of problems (`extra` runs before the window closes).
    @MainActor
    func capture(into folder: URL, extra: ((NSWindow) async -> Int)? = nil) async -> Int {
        let style: NSWindow.StyleMask = titled
            ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            : [.borderless]
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 60, y: 60), size: size),
                              styleMask: style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        Theme.applyChrome(to: window)
        window.backgroundColor = edges ? Self.probe : Theme.NS.backdrop
        // The state a window settles in: no entry animation is caught half-way.
        let root = edges ? AnyView(content().frame(maxWidth: .infinity, maxHeight: .infinity))
            : AnyView(content().frame(width: size.width, height: size.height))
        let host = NSHostingView(rootView: root
            .environment(\.colorScheme, .dark)
            .environment(\.lumenStillFrame, true)
            .environment(\.tagColors, UISnapshots.sampleTagColors)
            .tint(Theme.accentFill))
        // The window keeps the size it is given; the content does not set it.
        if edges { host.sizingOptions = [] }
        window.contentView = host
        window.setContentSize(size)
        window.orderFrontRegardless()
        try? await Task.sleep(nanoseconds: 900_000_000)
        host.layoutSubtreeIfNeeded()
        host.display()
        var problems = 0
        let frameView = window.contentView?.superview ?? host
        if let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            problems += write(rep, to: folder.appendingPathComponent("\(name).png"))
            if edges { problems += Self.edgeProblems(rep, name: name) }
        } else {
            print("FAIL no bitmap for \(name)")
            problems += 1
        }
        if let extra { problems += await extra(window) }
        window.orderOut(nil)
        window.close()
        return problems
    }

    /// Each edge of the picture, in a band of 3 pixels and without its corners (the window's
    /// rounding): any pixel there in the probe's colour, or not drawn at all, is the window's own
    /// background showing — the content stops short of that edge.
    private static func edgeProblems(_ rep: NSBitmapImageRep, name: String) -> Int {
        let width = rep.pixelsWide, height = rep.pixelsHigh
        let band = 3, corner = 16
        guard width > 2 * corner, height > 2 * corner else { return 0 }
        func showsWindow(_ x: Int, _ y: Int) -> Bool {
            guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return true }
            if color.alphaComponent < 0.98 { return true }
            return color.redComponent > 0.8 && color.greenComponent < 0.3 && color.blueComponent > 0.8
        }
        var found: [String] = []
        let across = corner..<(width - corner), down = corner..<(height - corner)
        let edges: [(String, [(Int, Int)])] = [
            ("top", across.flatMap { x in (0..<band).map { (x, $0) } }),
            ("bottom", across.flatMap { x in (0..<band).map { (x, height - 1 - $0) } }),
            ("left", down.flatMap { y in (0..<band).map { ($0, y) } }),
            ("right", down.flatMap { y in (0..<band).map { (width - 1 - $0, y) } }),
        ]
        for (edge, points) in edges {
            let showing = points.filter { showsWindow($0.0, $0.1) }.count
            if showing > 0 { found.append("\(edge) \(showing) px") }
        }
        guard found.isEmpty else {
            print("FAIL \(name): the window's own background shows at its edges — \(found.joined(separator: ", ")) (the content does not reach the window's edge)")
            return 1
        }
        print("PASS \(name): the content reaches every edge of its window")
        return 0
    }

    private func write(_ rep: NSBitmapImageRep, to url: URL) -> Int {
        guard let data = rep.representation(using: .png, properties: [:]) else {
            print("FAIL could not encode \(url.lastPathComponent)")
            return 1
        }
        do {
            try data.write(to: url)
            print("WROTE \(url.lastPathComponent) (\(rep.pixelsWide)×\(rep.pixelsHigh))")
            return 0
        } catch {
            print("FAIL could not write \(url.path): \(error)")
            return 1
        }
    }
}

/// A window's content that shows one sheet as the Profiles window shows its own: giving it its
/// room (`providesSheetRoom`, RootView's) or, as the control, not.
private struct SheetHost<Sheet: View>: View {
    let givesRoom: Bool
    @ViewBuilder let sheet: () -> Sheet
    @State private var showing = false

    var body: some View {
        let host = Color.clear
            .sheet(isPresented: $showing) { sheet() }
            // Shown once the window is on screen, as a sheet opened from it would be.
            .task {
                try? await Task.sleep(nanoseconds: 300_000_000)
                showing = true
            }
        if givesRoom {
            host.providesSheetRoom()
        } else {
            host
        }
    }
}

/// The editor's form with its draft and part held in state, as the sheet holds them.
private struct EditorPreview: View {
    @State var draft: ProfileDraft
    @State var topic: ProfileEditorForm.Topic
    var isNew = false
    var error: String?
    var savedProxies: [ProxyListEntry] = []
    var visibleScreen: CGSize? = CGSize(width: 1728, height: 1024)
    var keptVersions: [KeptSettings] = []

    var body: some View {
        // A saved profile's editor has its What Sites See button, as ProfileEditorView gives it.
        ProfileEditorForm(draft: $draft, topic: $topic, isNew: isNew, avatarID: UISnapshots.sampleRows()[1].id,
                          error: error, guardReady: false, savedProxies: savedProxies,
                          knownTags: ["ads", "DE", "US", "warm-up", "Q4 campaign"], visibleScreen: visibleScreen,
                          keptVersions: keptVersions, onWhatSitesSee: isNew ? nil : {})
    }
}

/// `ProfilesScreen` with its bindings held in state, as the window holds them.
private struct ProfilesPreview: View {
    let rows: [ProfileRowItem]
    @State var filter: ProfileFilter = .all
    @State var search = ""
    var sync: SyncLine = .off
    var isWorking = false
    var actions = ProfileActions()
    var section: ProfilesSection = .profiles
    var proxyCount: Int? = 9
    var proxies: AnyView?
    var virtualMachines: AnyView?
    var indexNotice: AppModel.IndexNotice?
    var keptDeleted: [ProfileRepository.KeptDeletedProfile] = []
    var showsInspector = false
    var selected: [UUID] = []
    var inspectorInfo: (UUID) -> InspectorInfo = { _ in InspectorInfo() }
    var proxyProblem: ProxyProblemBanner.Item?
    var bannersExpanded = false
    var guardNotice: WebRTCProtectionNotice?
    var engineWarning: EngineWarning.Facts?
    var updatedTo: String?
    var updateOffer: UpdateOffer?
    var pendingUpdate: UpdateOffer?
    var order: ProfileListOrder = .created

    var body: some View {
        ProfilesScreen(rows: rows, isWorking: isWorking, sync: sync, filter: $filter, search: $search, actions: actions,
                       section: .constant(section), proxyCount: proxyCount, proxies: proxies, virtualMachines: virtualMachines, indexNotice: indexNotice,
                       keptDeleted: keptDeleted, showsInspector: .constant(showsInspector), order: .constant(order),
                       inspectorInfo: inspectorInfo,
                       guardReady: true, initialSelection: selected, initialBannersExpanded: bannersExpanded,
                       proxyProblem: proxyProblem, guardNotice: guardNotice, engineWarning: engineWarning,
                       updateOffer: updateOffer, updatedTo: updatedTo, pendingUpdate: pendingUpdate)
    }
}

/// Rows that change while their window is shown, as the app's model changes them
/// (`UISnapshots.listAfterReturn`).
@MainActor
private final class LiveRows: ObservableObject {
    @Published var rows: [ProfileRowItem]

    init(_ rows: [ProfileRowItem]) {
        self.rows = rows
    }

    func set(_ id: UUID, _ activity: ProfileRowItem.Activity) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].activity = activity
    }
}

private struct LiveProfilesPreview: View {
    @ObservedObject var live: LiveRows
    @State private var filter: ProfileFilter = .all
    @State private var search = ""

    var body: some View {
        ProfilesScreen(rows: live.rows, filter: $filter, search: $search)
    }
}

// MARK: - Brand and flags sheets

/// The design system on one sheet (the design's "Palette and components").
private struct DesignSystemSheet: View {
    @State private var segment = 1
    @State private var on = true
    @State private var off = false
    @State private var text = "de-fra.proxy.example"
    @State private var wrong = "108000"

    var body: some View {
        HStack(alignment: .top, spacing: 40) {
            VStack(alignment: .leading, spacing: 22) {
                Text(verbatim: "Lumen").lumenPageTitle().foregroundStyle(Theme.textPrimary)
                part("Black scale") {
                    HStack(spacing: 8) {
                        ForEach(Array([Theme.backdrop, Theme.sidebar, Theme.card, Theme.raisedInset, Theme.field].enumerated()), id: \.offset) { _, color in
                            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(color)
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                                .frame(width: 56, height: 40)
                        }
                    }
                }
                part("Text") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "t1 Northwind · Хранилище заблокировано").foregroundStyle(Theme.textPrimary)
                        Text(verbatim: "t2 Пояснения, счётчики").foregroundStyle(Theme.textSecondary)
                        Text(verbatim: "t3 Подписи разделов, мета").foregroundStyle(Theme.textTertiary)
                        Text(verbatim: "t4 Только неактивное").foregroundStyle(Theme.textDisabled)
                    }
                    .font(.lumenBody)
                }
                part("States") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) { RunningDot(); Text(verbatim: "Работает").foregroundStyle(Theme.textPrimary) }
                        HStack(spacing: 8) { Text(verbatim: "Прогрев 4/12").foregroundStyle(Theme.textPrimary); LumenProgressBar(fraction: 0.33, width: 48) }
                        Text(verbatim: "Нужен логин").foregroundStyle(Theme.warning)
                        Text(verbatim: "Не запустился").foregroundStyle(Theme.danger)
                        Text(verbatim: "вчера").foregroundStyle(Theme.textTertiary)
                    }
                    .font(.lumenBody)
                }
                part("Light") {
                    ZStack {
                        Theme.backdrop
                        EclipseLight(place: .thumbnail)
                        Text(verbatim: "Хранилище заблокировано").font(.lumenSection).foregroundStyle(Theme.textPrimary)
                    }
                    .frame(width: 400, height: 230)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                }
            }
            VStack(alignment: .leading, spacing: 22) {
                part("Buttons") {
                    HStack(spacing: 10) {
                        Button {} label: { Label { Text(verbatim: "Новый профиль") } icon: { Image(systemName: "plus") } }
                            .buttonStyle(.lumenPrimary)
                        Button(String("Открыть список")) {}.buttonStyle(.lumenSecondary)
                        Button(String("Отмена")) {}.buttonStyle(.lumenGhost)
                        Button(String("Удалить…")) {}.buttonStyle(.lumenDestructive)
                        Button(String("Неактивна")) {}.buttonStyle(.lumenPrimary).disabled(true)
                    }
                }
                part("Switches, checkboxes, choices") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 18) {
                            Toggle(String("off"), isOn: $off).toggleStyle(LumenSwitchStyle(showsLabel: false))
                            Toggle(String("on"), isOn: $on).toggleStyle(LumenSwitchStyle(showsLabel: false))
                            Toggle(String("Только отличия"), isOn: $off).toggleStyle(.lumenCheckbox)
                            Toggle(String("Выбран"), isOn: $on).toggleStyle(.lumenCheckbox)
                        }
                        HStack(spacing: 18) {
                            LumenRadio(title: "Запускать и говорить почему", isOn: true) {} // l10n: not text
                            LumenRadio(title: "Не запускать", isOn: false) {} // l10n: not text
                        }
                        LumenSegmented(selection: $segment, options: [(0, "Без прокси"), (1, "Из списка"), (2, "Новый")])
                    }
                    .font(.lumenBody)
                    .foregroundStyle(Theme.textPrimary)
                }
                part("Fields") {
                    HStack(spacing: 10) {
                        TextField("", text: $text).lumenField().frame(width: 220)
                        TextField("", text: $wrong).lumenField(error: true).frame(width: 120)
                        KeyCap(keys: "⌘K", small: true)
                        KeyCap(keys: "⇧⌘T")
                    }
                }
                part("Profiles") {
                    HStack(spacing: 14) {
                        ProfileAvatar(name: "Личный", id: UUID(), size: 30, running: true)
                        ProfileAvatar(name: "Northwind", id: UUID(), size: 30)
                        ProfileAvatar(name: "QA", id: UUID(), size: 30, style: ProfileAvatarStyle(letters: "QA"))
                        ProfileAvatar(name: "Northwind", id: UUID(), size: 56, running: true)
                        TagChips(tags: ["Работа", "QA"])
                    }
                }
                part("Rows") {
                    VStack(spacing: 2) {
                        designRow("Northwind", detail: "Работа", state: "Прогрев 4/12", fill: .clear)
                        designRow("Atlas · клиент", detail: "выбрана", state: "Работает 38 мин", fill: Theme.rowSelected)
                        designRow("Исследование", detail: "наведение", state: "вчера", fill: Theme.rowHover)
                    }
                    .frame(width: 560)
                }
                part("Type") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "Хранилище заблокировано").lumenDisplayTitle()
                        Text(verbatim: "Профили").lumenPageTitle()
                        Text(verbatim: "Northwind").lumenHeadingTitle()
                        Text(verbatim: "Восстанавливать вкладки").font(.lumenRowTitle)
                        Text(verbatim: "Запущенные · подборки · сеть").lumenCaps()
                        Text(verbatim: "203.0.113.47 · de-fra.proxy.example:1080").font(.lumenMono).foregroundStyle(Theme.textSecondary)
                    }
                    .foregroundStyle(Theme.textPrimary)
                }
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.backdrop)
    }

    private func part<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: title).lumenCaps()
            content()
        }
    }

    private func designRow(_ name: String, detail: String, state: String, fill: Color) -> some View {
        HStack(spacing: 10) {
            ProfileAvatar(name: name, id: UUID(), size: 22)
            Text(verbatim: name).font(.lumenLabel).foregroundStyle(Theme.textPrimary)
            Text(verbatim: detail).font(.lumenSecondary).foregroundStyle(Theme.textTertiary)
            Spacer()
            Text(verbatim: state).font(.lumenBody).foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(fill))
    }
}

private struct BrandSheet: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            HStack(alignment: .bottom, spacing: 24) {
                ForEach([128, 64, 32, 24, 20, 16, 14] as [CGFloat], id: \.self) { size in
                    VStack(spacing: 8) {
                        LumenMark(size: size)
                        Text(verbatim: "\(Int(size))").font(.lumenCaption).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            HStack(alignment: .center, spacing: 28) {
                LumenBrandLockup.large
                LumenBrandLockup.sidebar
                ForEach([40, 24, 16] as [CGFloat], id: \.self) { size in LumenGlyph(size: size) }
            }
            HStack(alignment: .center, spacing: 28) {
                LumenLockup.large
                LumenLockup.sidebar
            }
            VStack(alignment: .leading, spacing: 12) {
                LumenWordmark(height: 40)
                LumenWordmark(height: 22)
                LumenWordmark(height: 11.2)
            }
            HStack(spacing: 24) {
                LumenLockup(markSize: 36, wordmarkHeight: 22, gap: 14, color: Theme.primaryText)
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: 0xF2F3F6)))
                LumenMark(size: 48).padding(16).background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: 0xF2F3F6)))
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.backdrop)
    }
}

/// The app icon as drawn for the .icns, at Dock and Finder sizes on dark and light backgrounds.
private struct AppIconSheet: View {
    private let sizes: [CGFloat] = [256, 128, 64, 32, 16]

    var body: some View {
        VStack(spacing: 0) {
            row(background: Color(hex: 0x0B0C0F))
            row(background: Color(hex: 0xECECEC))
        }
    }

    private func row(background: Color) -> some View {
        HStack(alignment: .bottom, spacing: 28) {
            ForEach(sizes, id: \.self) { size in
                if let image = AppIcon.image(pixels: Int(size * 2)) {
                    Image(nsImage: NSImage(cgImage: image, size: NSSize(width: size, height: size)))
                        .interpolation(.high)
                        .frame(width: size, height: size)
                }
            }
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(background)
    }
}

private struct FlagSheet: View {
    static let codes = ["DE", "NL", "PT", "FR", "IT", "ES", "GB", "US", "CH", "SE", "NO", "DK", "FI", "IS", "PL",
                        "UA", "RU", "AT", "BE", "IE", "CZ", "GR", "TR", "CN", "JP", "IN", "AR", "CL", "AE", "IL",
                        "LV", "LT", "EE", "HU", "RO", "BG", "LU", "TH", "CO", "BD", "KR", "BR", "CA", "MX", "AU",
                        "SK", "RS", "ZA", "SG", "XX"]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(160), alignment: .leading), count: 5), alignment: .leading, spacing: 10) {
                ForEach(Self.codes, id: \.self) { code in
                    HStack(spacing: 8) {
                        CountryFlag(code: code, size: 14)
                        Text(CountryNames.name(for: code)).font(.lumenBody).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    }
                }
            }
            HStack(spacing: 10) {
                ForEach(["DE", "NL", "PT", "US", "GB", "JP", "KR", "BR"], id: \.self) { code in
                    CountryFlag(code: code, size: 28)
                }
                ForEach(["DE", "NL", "PT", "US"], id: \.self) { code in
                    CountryFlag(code: code, size: 12)
                }
            }
            HStack(spacing: 24) {
                ExitLabel(exit: .proxy(endpoint: "proxy.example:1080", countryCode: "DE"))
                ExitLabel(exit: .proxy(endpoint: "10.20.0.2:3128", countryCode: nil))
                ExitLabel(exit: .direct)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.surface)
    }
}
