import AppKit
import BrowserCore
import ProjectWindows
import Foundation
import os

/// The child process of one profile: `Lumen --profile-session <uuid>`.
///
/// Started by the manager process (`ProfileProcess`, which explains why), and given its profile's
/// grant on its standard input — that profile's key and entry in the index, not the vault's master
/// key (`ProfileGrant`): the profile to run is in `argv`, the language, locale and time zone are in
/// `argv` and the environment where the system reads them at process start, and the key is the one
/// thing that must not be visible to other processes.
///
/// It then does what the manager used to do in-process: open the vault for that one profile, launch it
/// with its own `ProfileManager` (proxy lookup, decrypting the WebKit data, cookies, window), and
/// on the way out seal it. Quit, ⌘Q and the `SIGTERM` the manager sends all end up in the same
/// place, because sealing is the one thing that must not be skipped.
@MainActor
enum ProfileSessionHost {
    private static let log = Logger(subsystem: "PrivacyBrowser", category: "ProfileSession")
    private static var delegate: Delegate?
    private static var gateway: ProxyGateway?
    private static var homeLock: FileHandle?

    private static var startupBegan: TimeInterval?

    enum StartupStage: String {
        case frameworksLoaded, structuralCheckPassed, chromePrepared, nativeWindowReady, ownWindowReady
        case readyWithoutWindow, firstVisibleWebPageCommitted
    }
    private static var recordedFirstPage = false

    static func recordStartupStage(_ stage: StartupStage) {
        guard let startupBegan else { return }
        switch stage {
        case .frameworksLoaded: SupportSample.record(.frameworksLoaded)
        case .structuralCheckPassed: SupportSample.record(.structuralCheckPassed)
        case .chromePrepared: SupportSample.record(.chromePrepared)
        case .nativeWindowReady: SupportSample.record(.nativeWindowReady)
        case .ownWindowReady: SupportSample.record(.ownWindowReady)
        case .readyWithoutWindow: SupportSample.record(.readyWithoutWindow)
        case .firstVisibleWebPageCommitted: SupportSample.record(.firstVisibleWebPageCommitted)
        }
        let milliseconds = Int((ProcessInfo.processInfo.systemUptime - startupBegan) * 1000)
        log.notice("Profile startup stage=\(stage.rawValue, privacy: .public) elapsedMs=\(milliseconds)")
    }

    static func recordFirstPageCommit() {
        guard !recordedFirstPage else { return }
        recordedFirstPage = true
        recordStartupStage(.firstVisibleWebPageCommitted)
    }

    /// Tells the manager something. One line on standard output, prefixed so that Safari's own
    /// output on the same stream is not read as ours.
    static func send(_ event: ProfileEvent) {
        guard let data = ProfileChannel.encode(event, prefix: ProfileChannel.eventPrefix) else { return }
        try? FileHandle.standardOutput.write(contentsOf: data)
    }

    static func start(arguments: [String]) {
        startupBegan = ProcessInfo.processInfo.systemUptime
        // What this process says goes to the manager alone. With the manager gone (it crashed, or
        // was force-quit), saying it fails — and must not end this process with SIGPIPE before it
        // has sealed the profile's data (main.swift ignores the signal; this holds even if
        // something loaded later puts it back).
        _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
        guard let index = arguments.firstIndex(of: "--profile-session"),
              arguments.indices.contains(index + 1),
              let profileID = UUID(uuidString: arguments[index + 1]) else {
            FileHandle.standardError.write(Data("--profile-session needs a profile id\n".utf8))
            exit(2)
        }
        SupportSample.record(.childEntered)
        // Everything after the grant on this stream is commands from the manager. Read before
        // anything else happens, so that a manager that died meanwhile cannot leave this process
        // waiting with a window open.
        let grant: ProfileGrant
        do {
            grant = try ProfileGrant.read { count in try? FileHandle.standardInput.read(upToCount: count) }
        } catch {
            FileHandle.standardError.write(Data("--profile-session expects its profile's grant on stdin\n".utf8))
            exit(2)
        }
        guard grant.profileID == profileID else {
            FileHandle.standardError.write(Data("--profile-session was granted another profile\n".utf8))
            exit(2)
        }
        SupportSample.record(.grantRead)
        do {
            let folder = AppEnvironment.vaultDirectory.appendingPathComponent("profiles/\(profileID.uuidString)", isDirectory: true)
            guard let held = try SafariHomeAccess.claimHome(in: folder) else {
                SupportSample.record(.homeBusy)
                send(.error(String(format: L("profile.home.busy"), grant.summary.name)))
                exit(ProfileProcess.homeUnavailableStatus)
            }
            homeLock = held
            // A manager that died before the handoff has released the directory. Its late
            // helper must not start writing a home another manager may have prepared since.
            if let index = arguments.firstIndex(of: "--manager-pid") {
                guard arguments.indices.contains(index + 1), Int32(arguments[index + 1]) == getppid() else { exit(0) }
            }
        } catch {
            send(.error(error.localizedDescription))
            exit(ProfileProcess.homeUnavailableStatus)
        }
        // The route to the relay the manager runs for the profile's proxy — a share link's, an
        // OpenVPN connection (`LocalRelays`, `ProxyRoutes`) — right after the grant: this process
        // reaches the link's server or the VPN through it alone, and without it not at all.
        do {
            let launch = try ProxyRoutes.readLaunchRecord { count in try? FileHandle.standardInput.read(upToCount: count) }
            gateway = launch.gateway
            for (key, route) in launch.routes { ProxyRoutes.shared.add(route, for: key, id: UUID()) }
        } catch {
            FileHandle.standardError.write(Data("--profile-session expects the proxy routes after its grant\n".utf8))
            exit(2)
        }
        // The profile's own settings first: what this process may send, and through which proxy,
        // is decided before anything in it can send at all — before Safari's frameworks, which
        // start clients of their own as soon as they load, are even loaded (ProfileNetworkGuard).
        let repository: ProfileRepository
        var stored: ProfileConfiguration
        do {
            let vault = try MasterVault.open(in: AppEnvironment.vaultDirectory, grant: grant)
            repository = try ProfileRepository(vault: vault)
            // The index is the manager's: a saved change of the profile's settings is its to count.
            repository.onRevisionBump = { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { ProfileSessionHost.send(.configurationSaved) } }
            }
            stored = try repository.loadConfiguration(profileID)
            if let proxy = stored.proxy, let gateway { stored.proxy = gateway.transport(for: proxy) }
            // A proxy a relay carries is held to its relay's port (`ProxyRoutes`), never to the
            // link's server or the VPN server.
            try ProfileNetworkGuard.engage(profileID: profileID, proxy: stored.proxy,
                                           safeBrowsing: stored.safeBrowsingEnabled,
                                           protectsLocalNetwork: stored.blocksLocalNetwork)
            SupportSample.record(.networkConfigured)
        } catch {
            SupportSample.record(.launchFailed(.init(error)))
            log.error("Could not open the vault or hold \(profileID.uuidString, privacy: .public) to its proxy: \(String(describing: error), privacy: .private)")
            exit(3)
        }
        // Its home lock is already held, including while Safari loads its preferences.
        if let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] {
            // What Safari's chrome saves as its preferences is the profile's, in its home.
            SafariDefaults.keepInProfileHome(home)
        }
        // A web view that turns out not to be on the profile's data loads nothing (the guard's
        // second lock); the user is told why the page did not open.
        ProfileNetworkGuard.onWebViewOffProfile = {
            SupportSample.record(.offProfileStore)
            ProfileSessionHost.send(.error(L("network.webViewOffProfile")))
        }
        // Safari's services are refused to this process (ProfileNetworkGuard), and a view of
        // theirs that WebKit brings in (SafariPlatformSupport's completion list) asked for itself
        // again each time its service ended: in our own window, for ever. Its
        // stub is made here for every profile, not only where Safari's chrome is hosted.
        SafariChrome.stopRefusedServiceLoops()
        // The app's browsing settings as this process starts: its first window opens by them.
        if let json = ProcessInfo.processInfo.environment[ProfileProcess.browsingPreferencesVariable],
           let preferences = try? JSONDecoder().decode(BrowsingPreferences.self, from: Data(json.utf8)) {
            BrowsingPreferences.current = preferences
        }
        // Safari's own downloads folder, which its code names and saves to, is the settings' one:
        // set before Safari's frameworks load, as its other settings for a profile are, since some
        // of what they read they read as they load.
        HostedDownloads.nameFolderForSafari(BrowsingPreferences.current)
        // Before NSApplication exists: hosting Safari's chrome means this process has to *be* the
        // kind of application its chrome expects, starting with NSApp itself.
        if SafariChromeHost.prepareForChildProcess(configuration: stored) {
            log.notice("Safari's chrome is hosted in this process")
        }
        let delegate = Delegate(profileID: profileID, repository: repository)
        Self.delegate = delegate
        let application = NSApplication.shared
        application.delegate = delegate
        // A process started only to warm a profile up stays out of the Dock and out of ⌘-Tab: the
        // user asked for a warm-up, not for an app. It becomes an ordinary one the moment a window
        // of the profile is asked for. (Its robot then scrolls from its own script world rather
        // than with wheel events, which need a key window; the robot reports which it used.)
        application.setActivationPolicy(ProcessInfo.processInfo.environment["PB_WARM_UP_ONLY"] == "1" ? .accessory : .regular)
        application.run()
    }

    @MainActor
    private final class Delegate: NSObject, NSApplicationDelegate {
        private let profileID: UUID
        private let repository: ProfileRepository
        private var manager: ProfileManager?
        private var quitCoordinator: QuitCoordinator?
        private var terminationSource: DispatchSourceSignal?
        /// This process was started to warm the profile up and nothing else: it opens no window,
        /// and when the run ends it quits, which is what seals what the run collected.
        private let isForWarmUpOnly = ProcessInfo.processInfo.environment["PB_WARM_UP_ONLY"] == "1"
        /// A window of the profile has been opened (at launch, or asked for since).
        private var showedWindow = false
        /// Quitting has been asked for once: the last cookie count of a run comes back after the
        /// run is over and must not ask again, since quitting is what seals the profile's data.
        private var isQuitting = false
        /// The profile's session exists and commands can be acted on.
        private var isReady = false
        /// Commands that arrived before it did, in the order they came: the manager sends them as
        /// soon as this process exists, which is before the profile is launched inside it.
        private var pendingCommands: [ProfileCommand] = []

        init(profileID: UUID, repository: ProfileRepository) {
            self.profileID = profileID
            self.repository = repository
        }

        func applicationDidFinishLaunching(_ notification: Notification) {
            // The manager asks this process to quit with SIGTERM, whose default action would kill
            // it with the profile's data lying decrypted. Routed into the normal quit instead.
            signal(SIGTERM, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { Self.stopFromManager() } }
            source.resume()
            terminationSource = source

            ProfileChannel.readLines(from: FileHandle.standardInput, onEnd: {
                // The manager is gone (it quit or crashed): nothing can ask this process to seal the
                // profile's data any more, so it does now, the way quitting does.
                ProfileSessionHost.log.notice("The manager closed the channel: quitting, which seals the profile")
                Self.stopFromManager()
            }) { [weak self] line in
                guard let command = ProfileChannel.decode(ProfileCommand.self, from: line) else { return }
                self?.handle(command)
            }
            // A process without Safari's chrome has its default store closed here, before the
            // launch builds anything (with the chrome, that happened before its menu came up).
            ProfileNetworkGuard.takeOverDefaultStore()
            // Our own window (the simplified mode): no Safari menu bar comes with it,
            // so it gets ours — New Tab, Close Tab, Open Location… (OwnWindowMenu).
            if !SafariChromeHost.isHosting { OwnWindowMenu.install() }
            // What Safari's chrome needs and this macOS does not have is said where the user is
            // looking, not only in the log: a renamed method can be a feature gone quiet. Only while
            // the chrome is hosted: without it the profile's window itself says why, and a missing
            // structural piece is that reason (SimplifiedModeNotice) — not "some of Safari's window
            // may misbehave", when there is no Safari window.
            let missing = SafariChromeHost.isHosting ? SafariChrome.missingPieces() : []
            if !missing.isEmpty {
                // Which pieces (class and method names) is for the log, not for the person.
                ProfileSessionHost.log.error("This Safari lacks pieces of the chrome: \(missing.joined(separator: ", "), privacy: .private)")
                ProfileSessionHost.send(.error(L("safari.chrome.missingPieces")))
            }
            let manager = ProfileManager(repository: repository)
            manager.runsInProfileProcess = true
            manager.gatewayFromManager = ProfileSessionHost.gateway
            // The plan's camera right, as the parent decided it from the license and carried it here
            // (`PB_CAMERA_ALLOWED`): the manager gates this profile's camera by it (docs/CAMERA.md).
            manager.cameraAllowed = { ProfileProcess.cameraAllowedForThisProcess }
            manager.onError = { message in
                ProfileSessionHost.log.error("\(message, privacy: .private)")
                // Shown by the manager, which is where the user is looking.
                ProfileSessionHost.send(.error(message))
            }
            // The profile's last window closed: this process exists for that profile only, so
            // it quits — and quitting is what seals the data. Safari's windows count as the
            // profile's windows here (SafariChromeHost).
            manager.onReturnToProfiles = { MainActor.assumeIsolated { NSApp.terminate(nil) } }
            SafariChromeHost.onLastWindowClosed = { NSApp.terminate(nil) }
            // How the data was sealed, told to the manager before this process exits.
            manager.onSealed = { _, report in ProfileSessionHost.send(.sealed(report)) }
            // Cookies the launch put back: the manager keeps it in the profile's journal.
            manager.onCookiesRecovered = { _, report in ProfileSessionHost.send(.cookiesRecovered(report)) }
            // Where the proxy exits could not be found: the manager says so, where the user looks.
            manager.requestProxyTiming = { ProfileSessionHost.send(.requestProxyTiming) }
            manager.onProxyLocationUnknown = { _ in ProfileSessionHost.send(.proxyLocationUnknown) }
            // ... and when it is found after all, so that the app's warning goes.
            manager.onProxyLocationFound = { _ in ProfileSessionHost.send(.proxyLocationFound) }
            // Where it exits, when known: the country's flag on this process's Dock tile.
            // And in Safari's window, on the profile's chip (`SafariProfileMarker`).
            BrowserSession.onExitLocation = { _, location in
                DockIcon.showExit(country: location?.countryCode)
                SafariProfileMarker.exitChanged()
            }
            // A scenario's run log and its end, to the manager as they come.
            manager.onScenarioLine = { _, runID, line in ProfileSessionHost.send(.scenarioLine(runID: runID, line)) }
            manager.onScenarioEnded = { _, runID, outcome in ProfileSessionHost.send(.scenarioEnded(runID: runID, outcome)) }
            // What a recording sees, to the manager as it comes.
            manager.onRecorded = { _, event in ProfileSessionHost.send(.recorded(event)) }
            manager.onWarmUpProgress = { [weak self, weak manager] id in
                guard let robot = manager?.warmUpRobot(for: id) else { return }
                let status = robot.status
                ProfileSessionHost.send(.warmUp(status))
                // Warmed up and nothing has asked for a window: there is nothing left for this
                // process to do, and quitting is what seals the cookies the run collected.
                if let self, self.isForWarmUpOnly, !self.showedWindow, !status.isRunning, !self.isQuitting {
                    self.isQuitting = true
                    ProfileSessionHost.log.notice("The warm-up is over and this profile has no window: quitting")
                    NSApp.terminate(nil)
                }
            }
            self.manager = manager
            quitCoordinator = QuitCoordinator(
                hasActivity: { manager.hasActivity },
                lockForQuit: {
                    manager.prepareForQuit()
                    await manager.shutDown()
                },
                // The manager shows the profile as being encrypted, and Safari's windows go now,
                // not after the seal: a quit that keeps its window up for seconds looks like a hang.
                willSeal: {
                    ProfileSessionHost.send(.sealing)
                    SafariChromeHost.closeEveryWindow()
                },
                terminate: { NSApp.terminate(nil) })
            Task { @MainActor in
                do {
                    try await manager.launch(self.profileID, openingWindow: !self.isForWarmUpOnly)
                    // A launch that found a Lock or quit under way returns without the profile:
                    // this process is quitting, and has nothing to announce.
                    guard manager.isRunning(self.profileID) else { return }
                    self.showedWindow = !self.isForWarmUpOnly
                    self.isReady = true
                    let hostsChrome: Bool
                    if self.isForWarmUpOnly {
                        hostsChrome = SafariChromeHost.isHosting
                        ProfileSessionHost.recordStartupStage(.readyWithoutWindow)
                    } else {
                        hostsChrome = NSApp.windows.contains { ($0.isVisible || $0.isMiniaturized) && SafariChromeHost.isBrowserWindow($0) }
                        ProfileSessionHost.recordStartupStage(hostsChrome ? .nativeWindowReady : .ownWindowReady)
                    }
                    ProfileSessionHost.send(.running(hostsSafariChrome: hostsChrome))
                    ProfileSessionHost.send(.interfaceLanguage(code: Localization.languageCode, bundles: Localization.bundlesLanguage,
                                                               chrome: SafariChrome.chromeLanguage))
                    // Whatever the manager asked for while the profile was still starting.
                    let waiting = self.pendingCommands
                    self.pendingCommands = []
                    for command in waiting { self.handle(command) }
                } catch {
                    SupportSample.record(.launchFailed(.init(error)))
                    ProfileSessionHost.log.error("Launching \(self.profileID.uuidString, privacy: .public) failed: \(String(describing: error), privacy: .private)")
                    if !self.isQuitting, !(error is CancellationError) {
                        ProfileSessionHost.send(.error(errorText(error)))
                    }
                    NSApp.terminate(nil)
                }
            }
        }

        /// Safari can decline to forward terminate: to our delegate while a sheet is up. A Stop
        /// from outside the window must cancel unanswered dialogs so the usual quit can seal it.
        private static func stopFromManager() {
            if let modal = NSApp.modalWindow, modal.sheetParent == nil {
                NSApp.abortModal()
            }
            for window in NSApp.windows {
                if let sheet = window.attachedSheet {
                    window.endSheet(sheet, returnCode: .cancel)
                }
            }
            NSApp.terminate(nil)
        }

        /// What the manager asked for. Anything that needs the profile's session waits until it
        /// exists: a command can arrive while the launch is still running.
        private func handle(_ command: ProfileCommand) {
            // Only quitting can be done before the profile is launched; everything else needs its
            // session, and waits for it rather than being refused. (A warm-up asked for while the
            // profile was still starting used to be dropped, which looked like a warm-up that
            // simply did nothing.)
            if !isReady, !isImmediate(command) {
                pendingCommands.append(command)
                return
            }
            switch command {
            case .stop:
                Self.stopFromManager()
            case .supportWindows(let request): SupportSample.windows(request: request)
            case .capturePlacement(let request):
                ProfileSessionHost.send(.placement(request, manager?.session(for: profileID)?.projectWindow?.projectPlacement))
            case .restorePlacement(let placement):
                manager?.session(for: profileID)?.projectWindow?.restoreProjectPlacement(placement)
            case .activate:
                NSApp.activate(ignoringOtherApps: true)
                guard let session = manager?.session(for: profileID) else { return }
                if !showedWindow {
                    openWindow(of: session)
                } else if let window = session.projectWindow {
                    if window.isMiniaturized { window.deminiaturize(nil) }
                    window.makeKeyAndOrderFront(nil)
                } else {
                    session.bringToFront()
                }
            case .openWindow:
                NSApp.activate(ignoringOtherApps: true)
                guard let session = manager?.session(for: profileID) else { return }
                openWindow(of: session)
            case .openURL(let url):
                NSApp.activate(ignoringOtherApps: true)
                guard let session = manager?.session(for: profileID) else { return }
                openWindow(of: session, url: url)
            case .showLibrary(let section):
                guard let section = LibraryView.Section(rawValue: section) else { return }
                manager?.showLibrary(profileID, section: section)
            case .showPasswords:
                // The password window is the manager's own screen; from here the most it can do is
                // bring the profile forward so the two are not fighting over the front.
                NSApp.activate(ignoringOtherApps: true)
            case .importCookies(let cookies, let request):
                // Answered with the request's id: the manager matches the answer to its import by it.
                Task { @MainActor [weak self] in
                    guard let self, let manager = self.manager else {
                        ProfileSessionHost.send(.cookiesImported(nil, request: request))
                        return
                    }
                    let outcome = try? await manager.importCookies(cookies, into: self.profileID)
                    ProfileSessionHost.send(.cookiesImported(outcome, request: request))
                }
            case .exportCookies(let request):
                Task { @MainActor [weak self] in
                    guard let self, let store = self.manager?.session(for: self.profileID)?.dataStore?.httpCookieStore else {
                        ProfileSessionHost.send(.cookiesExported(nil, request: request))
                        return
                    }
                    ProfileSessionHost.send(.cookiesExported(await CookieStoreSync.exportableCookies(in: store), request: request))
                }
            case .stopWarmUp:
                manager?.stopWarmUp(profileID)
            case .runScenario(let request):
                // The run's window is one the person sees, and this process is then an app with a
                // Dock tile, as when a window is asked for (a profile started for a run has none).
                showedWindow = true
                if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
                if manager?.runScenario(profileID, name: request.name, source: request.source,
                                        parametersJSON: request.parametersJSON, runID: request.runID,
                                        inBackground: request.inBackground == true) != true {
                    ProfileSessionHost.send(.scenarioEnded(runID: request.runID, .failed("the profile could not start the run")))
                }
            case .stopScenario(let reason):
                manager?.stopScenario(profileID, reason: reason)
            case .startRecording:
                // What is recorded is what the person does in a window: a profile that has none (it
                // was started for a warm-up alone) gets one, and the process is then an app with a
                // Dock tile, as when a window is asked for.
                if !showedWindow, let session = manager?.session(for: profileID) {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(of: session)
                }
                showedWindow = true
                if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
                manager?.startRecording(profileID)
            case .stopRecording(let request):
                let id = profileID
                Task { @MainActor [weak manager] in
                    await manager?.stopRecording(id)
                    ProfileSessionHost.send(.recordingStopped(request: request))
                }
            case .webDriver(let call):
                // The session's window is one the person sees, as a scenario's is.
                showedWindow = true
                if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
                let profileID = profileID
                Task { @MainActor [weak manager] in
                    let answer = await manager?.webDriver(profileID, call)
                        ?? WebDriverAnswer(id: call.id, value: nil, error: .noSuchWindow("the profile is stopping"))
                    ProfileSessionHost.send(.webDriverAnswer(answer))
                }
            case .checkNetwork(let probe):
                Task { @MainActor in
                    ProfileSessionHost.send(.networkReport(await ProfileNetworkGuard.report(probe: probe)))
                }
            case .lastProxyTiming(let timing):
                manager?.session(for: profileID)?.safariConnection?.proxyTiming = timing
            case .connectionMeasurement(let location, let latency):
                manager?.session(for: profileID)?.safariConnection?.received(location, latency: latency)
            case .preferences(let preferences):
                BrowsingPreferences.current = preferences
                HostedDownloads.nameFolderForSafari(preferences)
                DockIcon.show(initials: preferences.dockInitials, of: profileName)
            case .webRTC(let message):
                // The launch inside this process waits for it (`ProfileManager.webRTCRelay`).
                ProfileManager.receiveWebRTC(message)
            case .closeWindows:
                SafariChromeHost.performCloseEveryWindow()
            case .checkKeychain(let probe):
                ProfileSessionHost.send(.keychainReport(KeychainCheck.run(probe)))
            case .lookAtWindow(let action):
                Task { @MainActor in
                    ProfileSessionHost.send(.windowLook(await WindowProbe.perform(action, session: self.manager?.session(for: self.profileID))))
                }
            case .lookAtHistory:
                Task { @MainActor in
                    ProfileSessionHost.send(.historyLook(await HistoryWindowReader.look()))
                }
            case .walkMenu(let from):
                SafariMenuWalk.start(from: from, session: manager?.session(for: profileID)) { line in
                    ProfileSessionHost.send(.menuWalk(line))
                }
            case .sweep(let from, let sub, let phases):
                SafariSweep.start(from: from, sub: sub, phases: phases, session: manager?.session(for: profileID)) { line in
                    ProfileSessionHost.send(.sweep(line))
                }
            case .startWarmUp(let plan):
                if manager?.startWarmUp(profileID, plan: plan) != true {
                    ProfileSessionHost.log.error("Warm-up of \(self.profileID.uuidString, privacy: .public) did not start")
                    let pages = plan.pages().pages.count
                    ProfileSessionHost.send(.warmUp(WarmUpStatus(phase: .stopped, visited: 0, total: pages)))
                    // Nothing else was asked of this process, so it has nothing left to do —
                    // unless a run is already going, which is one reason a second one is refused.
                    if isForWarmUpOnly, !showedWindow, !isQuitting,
                       manager?.warmUpStatus(of: profileID)?.isRunning != true {
                        isQuitting = true
                        NSApp.terminate(nil)
                    }
                }
            }
        }

        /// Whether a command can be acted on before the profile's session exists.
        private func isImmediate(_ command: ProfileCommand) -> Bool {
            switch command {
            case .stop, .preferences, .webRTC, .supportWindows: return true
            default: return false
            }
        }

        /// The profile's name, for its Dock icon.
        private var profileName: String {
            (try? repository.summary(for: profileID).name) ?? ""
        }

        /// A window of the profile. In Safari's chrome a window is Safari's to open, and it comes
        /// up with the profile's data like every other (`SafariChromeHost`). From here on this
        /// process has a window of its own, so a warm-up ending no longer quits it.
        private func openWindow(of session: BrowserSession, url: URL? = nil) {
            guard !isQuitting else { return } // this process is sealing its data and going
            let address = showedWindow ? url : (url ?? session.configuration.effectiveStartURL)
            showedWindow = true
            if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
            if !SafariChromeHost.open(session: session, url: address) {
                session.openWindow(url: address)
            }
            // Cookies its launch put back while it had no window (a warm-up's): said in this one.
            manager?.presentCookieRecovery(profileID)
        }

        /// Closing the window must not quit before the data is sealed; the quit path does that.
        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            quitCoordinator?.shouldTerminate(sender) ?? .terminateNow
        }
    }
}
