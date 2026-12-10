import AppKit
import BrowserCore
import Foundation
import os

/// One profile, in its own process.
///
/// WHY. Three things websites see are decided once, when a process starts, and cannot be changed
/// afterwards: the language list WebKit sends and reports (`AppleLanguages`, see
/// `WebContentLanguage` — in one process the first profile launched decides for every later one),
/// the time zone (`TZ`), and where Safari's own frameworks keep their state
/// (`CFFIXED_USER_HOME`, which is what lets this app host Safari's chrome at all —
/// `SafariChrome`, docs/SAFARI_PROCESS.md §9.1). A profile in its own process gets all three for
/// itself, natively, rather than through scripts patching what a page can see.
///
/// WHAT IS WHERE. The manager process keeps the profile list, the vault and the master password.
/// The child opens the same vault for its one profile: it is handed that profile's key and entry
/// in the index (`ProfileGrant`) over its standard input — not the vault's master key, so the
/// process that loads websites cannot decrypt any other profile, the proxy list, the settings or
/// the sync keys — never in `argv` (which any process of this user can read) and never in the
/// environment. It then runs the whole launch itself, with its own `ProfileManager`: the proxy
/// lookup, decrypting the WebKit data, the cookies, the window. Sealing happens where the data was
/// decrypted, in the child, on its way out. The index is the manager's alone: what would change
/// it in the child is sent to the manager (`ProfileEvent.configurationSaved`).
///
/// WHAT CROSSES. Everything the manager does to a running profile goes over `ProfileChannel`: its
/// windows, its library, its warm-up, cookies imported into it, the check of where its traffic
/// goes. Files both processes open (the password vault) are shared under a lock. The in-process
/// path stays as it was, for the sandboxed build and as the emergency switch (`isEnabled`).
@MainActor
final class ProfileProcess {
    /// The helper reported a home access error and exited before it opened the profile.
    static let homeUnavailableStatus: Int32 = EX_TEMPFAIL
    /// On by default in a build without the App Sandbox — the build that can host Safari's chrome,
    /// which needs a process of its own. `PB_PROFILE_PROCESS=0`, or `defaults write <bundle id>
    /// PBProfileProcess -bool NO`, is the emergency switch back to every profile in this one
    /// process (in our own windows); `=1` / `YES` asks for it in a sandboxed build, where it runs
    /// without Safari's chrome.
    static var isEnabled: Bool {
        if let value = ProcessInfo.processInfo.environment["PB_PROFILE_PROCESS"] { return value == "1" }
        if let stored = UserDefaults.standard.object(forKey: "PBProfileProcess") as? Bool { return stored }
        return !AppEnvironment.isSandboxed
    }

    let profileID: UUID
    let support: SupportRun
    final class WindowReply { var row: SupportRun.Row? }
    private var pendingWindowReplies: [UUID: WindowReply] = [:]

    func finishWindowSample(_ request: UUID) { pendingWindowReplies[request] = nil }

    /// Never wait for space in a stalled child's command pipe just to collect a report.
    func requestWindowSample(_ request: UUID) -> WindowReply {
        let reply = WindowReply()
        guard let commands else { return reply }
        pendingWindowReplies[request] = reply
        var item = pollfd(fd: commands.fileDescriptor, events: Int16(POLLOUT), revents: 0)
        if poll(&item, 1, 0) == 1, item.revents & Int16(POLLOUT) != 0 { send(.supportWindows(request)) }
        return reply
    }
    /// Running only for a warm-up, without a window, until asked for one (an update's confirmation
    /// lists what a quit would stop).
    private(set) var isForWarmUpOnly: Bool
    private let process: Process
    private let log = Logger(subsystem: "PrivacyBrowser", category: "ProfileProcess")
    /// Called on the main actor when the child has exited, however it exited. It must not hold
    /// this object (capture it weakly): it is let go once it has been called (`didExit`).
    var onExit: (@MainActor (Int32) async -> Void)?
    /// What the profile tells the manager (`ProfileChannel`). It must not hold this object either.
    var onEvent: (@MainActor (ProfileEvent) -> Void)?
    /// Open for as long as the child runs: the key first, then commands. Closed when it has exited.
    private var commands: FileHandle?

    var isRunning: Bool { process.isRunning }
    var processIdentifier: Int32 { process.processIdentifier }
    /// How the process ended, once it has: its exit status, or the signal that ended it (5, a trap).
    var terminationStatus: Int32? { process.isRunning ? nil : process.terminationStatus }

    private init(profileID: UUID, isForWarmUpOnly: Bool, process: Process, support: SupportRun) {
        self.support = support
        self.profileID = profileID
        self.isForWarmUpOnly = isForWarmUpOnly
        self.process = process
    }

    /// How many profile processes this app had to kill (`waitUntilExit`). Such a profile did not
    /// end through its own quit path, and an update is not installed at the end of a quit that had
    /// to do it (docs/UPDATES.md §3).
    private(set) static var forcedExits = 0

    /// Asks the profile to do something. Nothing happens if it has already gone.
    func send(_ command: ProfileCommand) {
        guard let commands, process.isRunning, let data = ProfileChannel.encode(command) else { return }
        if case .webRTC(let decision) = command {
            support.record(.webRTCDecision(relay: decision.relay != nil, silent: decision.silent == true, refusal: decision.refusal), pid: processIdentifier)
        }
        switch command {
        // A scenario's run, a recording and a WebDriver session have a window the person sees.
        case .activate, .openWindow, .openURL, .showLibrary, .showPasswords, .runScenario, .startRecording, .webDriver:
            isForWarmUpOnly = false
        default: break
        }
        do {
            try commands.write(contentsOf: data)
        } catch {
            log.error("Could not reach profile \(self.profileID.uuidString, privacy: .public): \(error.logKind, privacy: .public) \(String(describing: error), privacy: .private)")
        }
    }

    /// Starts the profile's process. `home` is the directory Safari's frameworks and the child's
    /// own Application Support lookups resolve into; `languages`, `locale` and `timeZone` are what
    /// websites are to see — the profile's own settings, else what its proxy location asks for, as
    /// far as it is known before the launch (the child looks the proxy up again, and a different
    /// answer applies at the next launch — the same limitation the single-process path has, only
    /// now it is per profile rather than per run).
    static func start(profileID: UUID,
                      executable: URL,
                      vaultRoot: URL,
                      grant: ProfileGrant,
                      home: URL,
                      languages: [String],
                      locale: String?,
                      timeZone: String?,
                      forWarmUpOnly: Bool = false,
                      proxyLookupCompleted: Bool = false,
                      preferences: BrowsingPreferences = BrowsingPreferences(),
                      menusInAppLanguage: Bool = false,
                      cameraAllowed: Bool = true,
                      systemCameraActive: Bool = false,
                      routes: [String: ProxyRoutes.Route] = [:], gateway: ProxyGateway? = nil, trace: SupportRun? = nil) throws -> ProfileProcess {
        let support = trace ?? SupportRun(root: vaultRoot, profile: profileID)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = executable
        var arguments = ["--profile-session", profileID.uuidString, "--manager-pid", String(getpid())]
        if !languages.isEmpty {
            // How CFPreferences reads a list from a command line: -AppleLanguages "(de-DE, en)".
            arguments += ["-AppleLanguages", "(\(languages.joined(separator: ", ")))"]
        }
        if let locale { arguments += ["-AppleLocale", locale] }
        process.arguments = arguments

        process.environment = try childEnvironment(inheriting: ProcessInfo.processInfo.environment, home: home,
                                                   vaultRoot: vaultRoot, timeZone: timeZone, forWarmUpOnly: forWarmUpOnly,
                                                   proxyLookupCompleted: proxyLookupCompleted,
                                                   preferences: preferences, menusInAppLanguage: menusInAppLanguage,
                                                   cameraAllowed: cameraAllowed,
                                                   systemCameraActive: systemCameraActive)

        let keyPipe = Pipe()
        process.standardInput = keyPipe
        // A command written in the moment between the child's exit and this process noticing it
        // fails, and is not a signal that ends the app (SIGPIPE, which the app ignores too: main).
        _ = fcntl(keyPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        // What the profile says back. Safari's own frameworks print on this stream too, so only
        // prefixed lines are ours and the rest is passed on to the log as it was.
        let eventPipe = Pipe()
        process.standardOutput = eventPipe
        var record = try grant.encoded()
        defer { ProfileGrant.erase(&record) }
        // Then the route to the relay of its proxy, when a relay carries it — a share link's, an
        // OpenVPN connection (`LocalRelays`, `ProxyRoutes`): its login, the profile's to use and no
        // other process's — on this stream for the same reasons. Always written, an empty one too,
        // so that the process reads exactly what is there.
        var routesRecord = try ProxyRoutes.encodeRecord(routes, gateway: gateway)
        defer { ProxyRoutes.erase(&routesRecord) }
        try process.run()
        let pid = process.processIdentifier
        support.record(.childStarted, pid: pid)

        // The profile's grant first: its key and its entry in the index, not the vault's master
        // key (`ProfileGrant`). Written after the fork so that it exists only in the two
        // processes' memory and the pipe buffer. A child that is already gone gets none, and its
        // exit is handled as any other.
        try? keyPipe.fileHandleForWriting.write(contentsOf: record)
        try? keyPipe.fileHandleForWriting.write(contentsOf: routesRecord)

        let child = ProfileProcess(profileID: profileID, isForWarmUpOnly: forWarmUpOnly, process: process, support: support)
        // The same pipe carries the commands after the grant; it stays open until the child exits.
        child.commands = keyPipe.fileHandleForWriting
        let events = eventPipe.fileHandleForReading
        ProfileChannel.readLines(from: events, onEnd: {
            // The child, and whatever inherited its output, closed it: nothing more comes.
            try? events.close()
        }) { [weak child] line in
            guard let event = ProfileChannel.decode(ProfileEvent.self, from: line, prefix: ProfileChannel.eventPrefix) else {
                FileHandle.standardError.write(Data((line + "\n").utf8))
                return
            }
            if case .support(let sample) = event {
                let row = support.receive(sample, pid: pid)
                if case .windows(let request?, _, _, _) = sample.event {
                    child?.pendingWindowReplies[request]?.row = row
                }
                return
            }
            child?.onEvent?(event)
        }
        // Called on one of Foundation's queues, not the main one. It holds the object until its
        // exit has been handled, and is then let go with everything else that held it (`didExit`).
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            let signaled = finished.terminationReason == .uncaughtSignal
            support.record(.exited(status: status, signal: signaled), pid: pid)
            // Every end of a profile's process in the log, however it ended and whoever notices it
            // after this: an exit nothing else wrote down (the owner's Mac, 2026-10-30) is then
            // still in the log, with its pid.
            Logger(subsystem: "PrivacyBrowser", category: "ProfileProcess")
                .notice("Profile \(profileID.uuidString, privacy: .public)'s process \(pid, privacy: .public) ended: \(signaled ? "signal" : "exit status", privacy: .public) \(status, privacy: .public)")
            Task { @MainActor in
                await child.onExit?(status)
                child.didExit()
            }
        }
        // Notice, not info: info lines are not kept, and which pid was which profile is the first
        // thing a log is read for.
        child.log.notice("Profile \(profileID.uuidString, privacy: .public) runs as pid \(pid, privacy: .public)")
        child.log.info("Profile \(profileID.uuidString, privacy: .public): home \(home.path, privacy: .private), languages \(languages.joined(separator: ","), privacy: .private), TZ \(timeZone ?? "(system)", privacy: .private)")
        return child
    }

    /// What a profile's process inherits from this one's environment, by name: what the system's
    /// own code expects of any process, and this app's switches that apply to a profile too.
    /// Everything else stays here — a shell's or CI's variables, debug switches, the self-test's
    /// own (`PB_SELFTEST_*`), `PB_PROFILE_PROCESS` — so that what a profile's process does does
    /// not depend on how the manager happened to be started.
    /// Set when Safari's menus in a profile's window are to be in the app's language.
    static let menusInAppLanguageVariable = "PB_MENUS_IN_APP_LANGUAGE"

    static let inheritedEnvironment: Set<String> = [
        "USER", "LOGNAME", "SHELL", "__CF_USER_TEXT_ENCODING", "COMMAND_MODE",
        "APP_SANDBOX_CONTAINER_ID", "PRIVACYBROWSER_LANG", "PB_SAFARI_CHROME", "PB_GEO_SERVICES_OFF",
        SafariProfileMarker.environmentVariable,
    ]

    /// Every name a profile's process can find in its environment (the self-test checks it).
    static let environmentNames = inheritedEnvironment.union([
        "HOME", "TMPDIR", "PATH", "CFFIXED_USER_HOME", "PRIVACYBROWSER_VAULT_DIR", "TZ", "__XPC_TZ", "PB_WARM_UP_ONLY",
        menusInAppLanguageVariable,
        browsingPreferencesVariable,
        proxyLookupCompletedVariable,
        cameraAllowedVariable,
        systemCameraActiveVariable,
    ])

    /// Whether the plan opens camera substitution (docs/CAMERA.md). The parent sets it from the
    /// license; the child's manager reads it back (`cameraAllowedForThisProcess`) to gate a profile's
    /// camera. Absent means allowed, so a path that does not set it (the self-test) is not blocked.
    static let cameraAllowedVariable = "PB_CAMERA_ALLOWED"

    /// Read in a profile's own process: its plan opens the camera unless the parent said otherwise.
    static var cameraAllowedForThisProcess: Bool {
        ProcessInfo.processInfo.environment[cameraAllowedVariable] != "0"
    }

    /// Whether the system virtual camera is installed and on (docs/CAMERA.md). A profile's own
    /// process has no access to the app group where that flag and the render config live, so the
    /// parent — which does — reads it (`SystemCamera.isActive`), writes the config, and passes the
    /// answer here. The child's shim gates the Mac-global device by it.
    static let systemCameraActiveVariable = "PB_SYSTEM_CAMERA_ACTIVE"

    /// Read in a profile's own process: whether the system camera is active, as the parent decided.
    static var systemCameraActiveForThisProcess: Bool {
        ProcessInfo.processInfo.environment[systemCameraActiveVariable] == "1"
    }

    /// The app's browsing settings as the process starts (`BrowsingPreferences`, JSON): its first
    /// window opens by them — its tabs restored, its zoom — before anything arrives on its channel.
    static let browsingPreferencesVariable = "PB_BROWSING"

    /// Set when the manager found where the profile's proxy exits for this very launch, moments
    /// before it started the process: the location is in the profile's settings already, and the
    /// process does not ask the geolocation services a second time (`ProfileManager.launch`).
    static let proxyLookupCompletedVariable = "PB_PROXY_LOOKUP_COMPLETED"

    /// The interface's language a profile's process is given: this process's own
    /// (`Localization.languageCode`) — or, the self-test choosing one for a profile's process, a
    /// language the app speaks in this process's `PRIVACYBROWSER_LANG` as it is now. Never anything
    /// of the profile's.
    static func interfaceLanguage(parent: [String: String]) -> String {
        if let asked = parent["PRIVACYBROWSER_LANG"]?.lowercased(), InterfaceLanguage.supported.contains(asked) { return asked }
        return Localization.languageCode
    }

    /// The environment of a profile's process, built from `inheritedEnvironment` and the profile.
    static func childEnvironment(inheriting parent: [String: String], home: URL, vaultRoot: URL,
                                 timeZone: String?, forWarmUpOnly: Bool, proxyLookupCompleted: Bool = false,
                                 preferences: BrowsingPreferences = BrowsingPreferences(),
                                 menusInAppLanguage: Bool = false,
                                 cameraAllowed: Bool = true,
                                 systemCameraActive: Bool = false) throws -> [String: String] {
        var environment = parent.filter { inheritedEnvironment.contains($0.key) }
        #if DEBUG
        if vaultRoot.lastPathComponent.hasPrefix("pb-address-bar-") {
            environment["LUMEN_TEST_TOPIC_AVAILABLE"] = parent["LUMEN_TEST_TOPIC_AVAILABLE"]
        }
        if vaultRoot.lastPathComponent.hasPrefix("pb-address-bar-") || parent["LUMEN_WATCH_FIRST_TABS"] == "1" {
            environment["LUMEN_TEST_TAB_CLUSTERING"] = parent["LUMEN_TEST_TAB_CLUSTERING"]
            environment["LUMEN_TEST_NATIVE_TAB_SORT"] = parent["LUMEN_TEST_NATIVE_TAB_SORT"]
        }
        if parent["LUMEN_WATCH_FIRST_TABS"] == "1" {
            environment["LUMEN_WATCH_FIRST_TABS"] = "1"
            for key in ["LUMEN_TEST_FAST_SWITCH", "LUMEN_TEST_DEFERRED_RETURN", "LUMEN_TEST_SELECTED", "LUMEN_TEST_COUNT"] {
                environment[key] = parent[key]
            }
            environment["LUMEN_TEST_NATIVE_PREVIEWS"] = parent["LUMEN_TEST_NATIVE_PREVIEWS"]
        }
        #endif
        // The interface's language, by name: the child's `-AppleLanguages` is the websites' list,
        // and the two never decide each other (`InterfaceLanguage`; the child fixes it first thing,
        // `Localization.pinInterfaceLanguage`).
        environment["PRIVACYBROWSER_LANG"] = interfaceLanguage(parent: parent)
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        // Safari's frameworks, and anything else asking for the user's home through Foundation,
        // land here; POSIX code reading HOME as well, and temporary files go into the home too, so
        // that they are sealed with it rather than left in this user's shared temporary folder
        // (`SafariHomeVault` removes them before sealing: they do not outlive the run).
        environment["CFFIXED_USER_HOME"] = home.path
        environment["HOME"] = home.path
        let temporary = SafariHomeVault.temporaryDirectory(inHome: home)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        environment["TMPDIR"] = temporary.path + "/"
        // ...which would take the vault with them, so it is named explicitly (AppEnvironment).
        environment["PRIVACYBROWSER_VAULT_DIR"] = vaultRoot.path
        if let timeZone {
            environment["TZ"] = timeZone
            // And for the WebKit processes the child starts (pages and workers run there): libxpc
            // hands an `__XPC_`-prefixed variable to the services it launches, without the prefix.
            environment["__XPC_TZ"] = timeZone
        }
        // Started to warm the profile up and nothing else: it opens no window of its own and
        // quits when the run ends, which is what seals what the run collected.
        if forWarmUpOnly { environment["PB_WARM_UP_ONLY"] = "1" }
        if proxyLookupCompleted { environment[proxyLookupCompletedVariable] = "1" }
        // Safari's menus and panel in the app's language (the profile's setting): the process pins
        // its bundles to the interface's language (`Localization.pinInterfaceLanguage`). Otherwise
        // they follow the websites' list on the command line, and with them the browser's own words
        // a page can read (`ProfileConfiguration.menusInAppLanguage`).
        if menusInAppLanguage { environment[menusInAppLanguageVariable] = "1" }
        // The plan's camera right, carried to the child so its own manager gates the profile's camera
        // the same way this process would (docs/CAMERA.md). Set only when withheld; absent means allowed.
        if !cameraAllowed { environment[cameraAllowedVariable] = "0" }
        // Whether the system camera is active, decided by the parent (which can read the app group).
        if systemCameraActive { environment[systemCameraActiveVariable] = "1" }
        if let json = try? JSONEncoder().encode(preferences) {
            environment[browsingPreferencesVariable] = String(decoding: json, as: UTF8.self)
        }
        return environment
    }

    /// The child has exited and its exit has been handled: its command pipe is closed, and nothing
    /// this object set up holds it any more, so that it goes — with its pipes' descriptors — once the
    /// manager lets it go. (Each run's object stayed, with two open descriptors, for as long as the
    /// app ran: after a hundred or so runs it could open no file.) The event pipe closes when the
    /// last of what the child said has been read (`start`). Events still arriving are passed on.
    private func didExit() {
        onExit = nil
        process.terminationHandler = nil
        try? commands?.close()
        commands = nil
    }

    /// Asks the child to quit, which is what seals its data. The command is the ordinary way and
    /// `SIGTERM` the fallback for a child that is not reading its input any more; both end up in
    /// the same quit path. `waitUntilExit` is how the manager knows the sealing finished.
    func terminate() {
        guard process.isRunning else { return }
        send(.stop)
        process.terminate()
    }

    /// Returns when the child has exited. After `seconds` it is killed outright: the data it was
    /// sealing is then re-sealed at the next unlock, as the single-process path does when a seal
    /// could not finish.
    func waitUntilExit(timeout seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if process.isRunning {
            log.error("Profile \(self.profileID.uuidString, privacy: .public) did not quit in \(Int(seconds), privacy: .public)s; killing it. Its data is sealed again at the next unlock")
            kill(process.processIdentifier, SIGKILL)
            Self.forcedExits += 1
            while process.isRunning {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    /// Brings the profile's windows forward: its process is a regular application, so this is the
    /// same as activating any other.
    func bringToFront() {
        NSRunningApplication(processIdentifier: process.processIdentifier)?
            .activate(options: [.activateAllWindows])
    }
}
