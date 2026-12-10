import AppKit
import BrowserCore
import os
import WebKit

/// One running profile: its isolated `WKWebsiteDataStore`, its decrypted library (history,
/// bookmarks), and all of its windows and tabs.
///
/// ISOLATION MODEL (native WebKit, macOS 14+):
///   * Persistent profiles use `WKWebsiteDataStore(forIdentifier: profileID)`. WebKit keeps
///     cookies, localStorage/sessionStorage, IndexedDB, Cache API, service workers, the HTTP
///     disk cache, HSTS state, and credentials for that store separately from every other
///     store, and serves it through a separate network *session*.
///   * Ephemeral profiles use `WKWebsiteDataStore.nonPersistent()` (in-memory only).
///   * Every web view of this profile — every tab of every window, and `window.open` popups,
///     which WebKit creates from the opener's configuration — uses this data store.
///
/// PLATFORM LIMITATIONS:
///   * All profiles share one WebKit networking process (separate sessions inside it). This
///     is session isolation, not OS-level process/user isolation.
///   * FINGERPRINTING: the host machine's fingerprintable surface (fonts, screen size and
///     colour depth, GPU / WebGL renderer and parameters, canvas and audio rasterisation,
///     `hardwareConcurrency`, languages, TLS/HTTP2 fingerprint) is identical across all
///     profiles, because WKWebView has no public API to change it. A site that fingerprints
///     the device can link profiles to each other even though their storage and IP differ.
@MainActor
final class BrowserSession {
    let profileID: UUID
    let profileName: String
    let configuration: ProfileConfiguration
    let passwordVault: PasswordVault
    let passwordSettings: ProfilePasswordSettings
    let library: ProfileLibrary
    var onAllWindowsClosed: (() -> Void)?
    var safariConnection: SafariConnectionInfo?
    /// The search engine the address bar searches with now: the profile's setting as it is saved,
    /// so a change made while the profile runs applies to the next search (ProfileManager reads
    /// it from the vault); the launch's own setting until it is given that.
    lazy var searchEngine: () -> SearchEngine = { [configuration] in configuration.searchEngine ?? .standard }
    /// Where this run's proxy exits (the launch's lookup, or what was remembered for the proxy),
    /// shown in its windows' chrome; set again when a lookup finishes after launch.
    var exitLocation: ProxyLocation? {
        didSet {
            windows.forEach { $0.exitLocationDidChange() }
            Self.onExitLocation?(profileID, exitLocation)
        }
    }
    /// Told each time a session's exit location is set: a profile's own process puts the country's
    /// flag on its Dock tile (`DockIcon`, ProfileSessionHost). Unset in the app's process, whose
    /// one tile is every profile's.
    static var onExitLocation: ((UUID, ProxyLocation?) -> Void)?

    private(set) var dataStore: WKWebsiteDataStore?
    /// The pages' camera is drawn by the script, or refused by it ("No camera"): the engine itself
    /// is never asked for the camera on their behalf, so a request that reaches it is refused
    /// (`BrowserTab`, the app's own window).
    private let cameraIsTheScripts: Bool
    private let userContentController: WKUserContentController
    /// Receives the AutoFill script's messages (registered in its own content world only).
    private let passwordHandler = PasswordAutoFillHandler()
    private var windows: [BrowserWindowController] = []
    private var libraryWindow: LibraryWindowController?
    private var isClosing = false

    /// Throws when the profile's proxy cannot be applied — before any data store exists, so a
    /// profile with a broken proxy never starts on a direct connection (fail-closed).
    init(profileID: UUID, profileName: String, configuration: ProfileConfiguration,
         passwordVault: PasswordVault, passwordSettings: ProfilePasswordSettings, library: ProfileLibrary,
         systemCameraActive: Bool = false) throws {
        let proxies = try ProxyConfigurationFactory.make(configuration.proxy)
        // Without the proxied profile's rule list a page's dns-prefetch would be resolved by this Mac,
        // and without the local-network list a page could reach this Mac and its network: a profile
        // that needs one does not start without it (fail-closed), as with a proxy that cannot be
        // applied. (`ContentRules.prepare` comes first wherever a profile is launched.)
        if let missing = ContentRules.missingList(for: configuration) {
            throw CoreError.invalidConfiguration(missing)
        }
        self.profileID = profileID
        self.profileName = profileName
        self.configuration = configuration
        self.passwordVault = passwordVault
        self.passwordSettings = passwordSettings
        self.library = library
        cameraIsTheScripts = PrivacyScripts.scriptHasCamera(for: configuration, systemCameraActive: systemCameraActive)

        // `.nonPersistent()` needs WebKit initialized but does not initialize it, and an ephemeral
        // profile can be the first WebKit use after unlock (see `ensureWebKitInitialized`).
        WebDataStoreVault.ensureWebKitInitialized()
        // No template web view here, in the manager's process: measured (CI run 383, one self-test
        // variant without it, one without the per-store worker preferences below), a template made
        // in this process kept a stopped profile's session alive — its session cookies came back
        // at the profile's next launch. A profile's own process makes one when it starts
        // (`ProfileNetworkGuard.engage`); it runs one profile, once.
        let store: WKWebsiteDataStore = configuration.ephemeral
            ? .nonPersistent()
            : WebDataStoreVault.makeStore(for: profileID)
        // Applies to all network loads of this data store. Empty only when no proxy is configured.
        store.proxyConfigurations = proxies
        self.dataStore = store
        // Said plainly in the log, because this one line tells apart the two ways a profile can
        // end up loading pages as this Mac: a store built without its proxy (this says 0), and a
        // store built with it that something later replaced (SafariChromeHost reports that).
        Logger(subsystem: "PrivacyBrowser", category: "BrowserSession")
            .notice("Profile \(profileName, privacy: .private): has a proxy=\(configuration.proxy != nil, privacy: .public) store proxies=\(store.proxyConfigurations.count, privacy: .public)")
        // Routed through BehaviorSets so a profile's device generation selects its script bundle.
        // With the system camera active, the shim gates the Mac-global device per profile. Whether it
        // is active, and writing what the extension should draw, both need the shared app group — which
        // a profile's own process cannot reach — so the caller does it in the app's own process and
        // passes the flag here (`ProfileManager`, docs/CAMERA.md).
        self.userContentController = BehaviorSets.makeUserContentController(for: configuration,
                                                                            systemCameraActive: systemCameraActive)
        // Loads WebKit would otherwise make outside the proxy, and to this Mac and its network
        // (see ContentRules).
        for list in ContentRules.lists(for: configuration) {
            userContentController.add(list)
        }
        self.profileScripts = userContentController.userScripts
        self.autoFillScript = PasswordAutoFill.script(testHooks: CommandLine.arguments.contains("--self-test"))
        self.storeChallenges = StoreChallenges(policy: ProfileChallengePolicy(
            hasProxy: configuration.proxy != nil,
            proxyCredential: ProxyConfigurationFactory.credential(for: configuration.proxy)))
        passwordHandler.session = self
        PasswordAutoFill.install(in: userContentController, handler: passwordHandler, script: autoFillScript)
        if configuration.proxy != nil {
            // The challenges of loads no page is behind (a service worker's) come to the store's
            // own delegate; without one they get the system's default handling (`ServerTrust`).
            let setDelegate = NSSelectorFromString("set_delegate:")
            if store.responds(to: setDelegate) { store.perform(setDelegate, with: storeChallenges) }
        }
        // A service worker of this profile has the profile's preferences, not those of whichever
        // web view the process built first (`ProfileNetworkGuard.ensureWorkerTemplate`).
        let workerPreferences = WKPreferences()
        applyPrivacyPreferences(to: workerPreferences)
        let override = NSSelectorFromString("_setServiceWorkerOverridePreferences:")
        Self.workerPreferencesApplied = store.responds(to: override)
        if store.responds(to: override) { store.perform(override, with: workerPreferences) }
    }

    /// The scripts every page of this profile gets (the privacy scripts of its device generation),
    /// and AutoFill's: kept, so that what Safari's chrome takes out of a controller can be put back.
    private let profileScripts: [WKUserScript]
    private let autoFillScript: WKUserScript
    /// The data store's delegate (`StoreChallenges`); the store holds it weakly.
    private let storeChallenges: StoreChallenges
    /// Whether this WebKit let a profile's service workers have the profile's preferences.
    private(set) static var workerPreferencesApplied: Bool?

    var windowCount: Int { windows.count }

    /// The profile's browser windows (self-test hook).
    var windowControllers: [BrowserWindowController] { windows }

    var tabContext: BrowserTabContext {
        BrowserTabContext(profileName: profileName, userAgent: configuration.userAgent(hostSafariVersion: HostSafari.version),
                          passwordVault: passwordVault, passwordSettings: passwordSettings, library: library,
                          hasProxy: configuration.proxy != nil,
                          proxyCredential: ProxyConfigurationFactory.credential(for: configuration.proxy),
                          refusesCamera: cameraIsTheScripts)
    }

    /// Applies this profile to a `WKWebViewConfiguration` that something else built — in a
    /// profile's own process, every web view goes through here (`ProfileNetworkGuard`), Safari's
    /// chrome's above all: the profile's data store, which carries its proxy since the proxy is
    /// set on the store; the profile's privacy preferences (WebRTC, Safe Browsing and the rest of
    /// `applyPrivacyPreferences`), which Safari's own configuration has the other way round; and,
    /// into that configuration's content controller, the profile's scripts, its rule list
    /// and its AutoFill.
    ///
    /// The data store is replaced even when this session has none any more (it is shutting
    /// down): a configuration that kept the store it came with would load as this Mac.
    ///
    /// Safari's content controller is kept rather than replaced with ours: it holds the scripts
    /// Safari injects into every page it shows, and the point of hosting its chrome is that pages
    /// see what they would see in Safari. Ours are added to it. AutoFill is installed the same way
    /// it is installed in our own web views — its message handlers cannot be copied from one
    /// controller to another (WebKit has no API that lists them), so they are installed again
    /// here, which is why this is a method of the session and not a copy loop somewhere else.
    func applyProfile(to webConfiguration: WKWebViewConfiguration) {
        webConfiguration.websiteDataStore = dataStore ?? ProfileNetworkGuard.closedStore
        if configuration.checkPrivateRelayAtLaunch {
            PrivateRelay.request(in: webConfiguration.defaultWebpagePreferences)
        }
        // Safari's chrome brings its own controller where it has one; where not, ours (`webPageNamespace`).
        giveWebPageNamespace(to: webConfiguration)
        applyPrivacyPreferences(to: webConfiguration.preferences)
        applyContent(to: webConfiguration.userContentController)
    }

    /// The profile's scripts, its rule list and its AutoFill, into a content controller
    /// something else made (a configuration's, or one a navigation brings: `ProfileNetworkGuard`).
    func applyContent(to controller: WKUserContentController) {
        // Our own controller already has all of it (`makeWebViewConfiguration`); a second copy of
        // the privacy scripts would patch what they patched once already, which a page can see.
        guard controller !== userContentController else { return }
        // Safari reuses a configuration's controller across the web views of a tab; everything
        // below would otherwise be injected again on each of them.
        guard appliedControllers.add(controller) else { return }
        // AutoFill's script is installed below, with its handlers.
        for script in profileScripts {
            controller.addUserScript(script)
        }
        for list in ContentRules.lists(for: configuration) {
            controller.add(list)
        }
        PasswordAutoFill.install(in: controller, handler: passwordHandler, script: autoFillScript)
        // The recorder's, once a recording has been made in this profile (`startRecording`).
        if recorder.isInstalled { recorder.install(in: controller) }
        Logger(subsystem: "PrivacyBrowser", category: "BrowserSession")
            .notice("Profile scripts and AutoFill installed into a content controller of Safari's chrome")
    }

    // MARK: Recording a scenario

    /// Watches what a person does in this profile's pages for a scenario (`ScenarioRecorder`).
    let recorder = ScenarioRecorder()

    /// The pages a person can be acting in: our own tabs', and the ones Safari's chrome made.
    private var livePages: [WKWebView] {
        var pages = windows.flatMap { $0.tabs.map(\.webView) }
        for page in ProfileNetworkGuard.liveWebViews where !pages.contains(where: { $0 === page }) { pages.append(page) }
        return pages
    }

    /// Begins a recording: the recorder's script and handler go into every content controller of
    /// the profile at the first one (and into each made after), and the pages shown are told to watch.
    func startRecording(onEvent: @escaping (ScenarioRecorder.Event) -> Void) {
        recorder.onEvent = onEvent
        if !recorder.isInstalled {
            recorder.install(in: userContentController)
            for controller in appliedControllers.all.compactMap({ $0 as? WKUserContentController }) { recorder.install(in: controller) }
        }
        recorder.start(pages: livePages)
    }

    func stopRecording() async {
        await recorder.stop(pages: livePages)
    }

    /// Puts back into `controller` — one the profile was applied to, which something has just
    /// emptied of scripts or rule lists — whatever of the profile's is no longer there. The
    /// message handlers stay where they are through such a wipe, so only scripts and the blocker
    /// come back. (Our own controller is emptied only when the session closes, and stays so.)
    func restoreContent(in controller: WKUserContentController) {
        guard controller !== userContentController, appliedControllers.contains(controller) else { return }
        let present = Set(controller.userScripts.map(\.source))
        var restored = 0
        for script in profileScripts + [autoFillScript] + (recorder.isInstalled ? [ScenarioRecorder.script] : [])
        where !present.contains(script.source) {
            controller.addUserScript(script)
            restored += 1
        }
        for list in ContentRules.lists(for: configuration) {
            controller.add(list)
        }
        Self.contentRestorations += 1
        Logger(subsystem: "PrivacyBrowser", category: "BrowserSession")
            .notice("A content controller of Safari's chrome was emptied: \(restored, privacy: .public) of the profile's scripts and its rule lists put back")
    }

    /// How many times `restoreContent` ran in this process (the self-test).
    private(set) static var contentRestorations = 0

    /// The preferences that decide what a page of this profile can reach outside its proxy, or
    /// what this Mac's own services are asked on its behalf. One place, for our own web views and
    /// for the ones Safari's chrome builds, so that neither can have them the other way round.
    ///
    ///   * WebRTC opens its sockets outside the data store's proxy: off in the engine, as Lockdown
    ///     Mode does, whenever the profile's WebRTC is off (with a proxy whose WebRTC the gate did
    ///     not allow, and the network guard not holding the process: `webRTCRouting`). No RTC
    ///     interface in any frame, nothing for a page to reach before the shim runs; the shim's
    ///     removal stays as the fallback for a WebKit without this preference. WebRTC that must not
    ///     connect but may stay in the pages (`WebRTCRouting.silent`: no proxy, or the guard holding
    ///     the process) keeps the engine's on, and the shim gives it no ICE server.
    ///   * Safe Browsing lookups are made by a system service, outside the proxy: per profile,
    ///     off by default. Safari's own configuration has it on.
    ///   * With a proxy, the features whose traffic does not go through the data store's proxy
    ///     at all (`featuresOffWithAProxy`). A Safari user can have them off as well (Private Click
    ///     Measurement in Safari's Advanced settings, the rest as Lockdown Mode does).
    ///   * As Safari: pages see the system's fonts only, not the ones the user installed.
    ///   * As Safari: the WebKit features whose default follows the SDK the executable declares
    ///     (`SafariEngineFeatures`).
    func applyPrivacyPreferences(to preferences: WKPreferences) {
        SafariEngineFeatures.apply(to: preferences)
        preferences.isFraudulentWebsiteWarningEnabled = configuration.safeBrowsingEnabled
        // There is no public switch for installed fonts; this is the WKPreferences property Safari
        // turns off, set only when this WebKit has it.
        WebKitPreferences.setBool(preferences, "_setShouldAllowUserInstalledFonts:", false)
        if configuration.effectiveWebRTCPolicy == .disabled {
            WebKitPreferences.setBool(preferences, "_setPeerConnectionEnabled:", false)
        }
        if configuration.proxy != nil {
            for key in Self.featuresOffWithAProxy { WebKitFeatures.set(preferences, key, false) }
            // A page's dns-prefetch is resolved by this Mac, outside the proxy: before WebKit 7621
            // through this switch, which the content rules do not reach (`ContentRules`).
            WebKitPreferences.setBool(preferences, "_setDNSPrefetchingEnabled:", false)
        }
    }

    /// The WebKit features whose traffic does not go through the data store's proxy, and are off
    /// in every web view of a profile with a proxy (`ProfileNetworkGuard` pins them there):
    ///   * WebTransport: QUIC, which an HTTP or SOCKS5 proxy cannot carry.
    ///   * Private Click Measurement: attribution reports sent later, outside the page's session.
    ///   * Web Authentication and Digital Credentials: passkeys are the user's own iCloud Keychain,
    ///     the same in every profile and in Safari, and their checks are made by system services.
    ///   * Web archives loaded on a store of their own: WebKit moves such a page to a fresh
    ///     ephemeral store — one without the profile's proxy — for whatever the archive lacks.
    nonisolated static let featuresOffWithAProxy: Set<String> = [
        "WebTransportEnabled", "PrivateClickMeasurementEnabled", "WebAuthenticationEnabled",
        "DigitalCredentialsEnabled", "LoadWebArchiveWithEphemeralStorageEnabled",
    ]

    /// Content controllers this profile has already been applied to, held weakly.
    private let appliedControllers = WeakSet()

    /// A set that does not keep what it remembers alive, so that a controller Safari released is
    /// not applied to a second time by mistake and is not kept in memory either.
    private final class WeakSet {
        private let table = NSHashTable<AnyObject>.weakObjects()
        func contains(_ object: AnyObject) -> Bool { table.contains(object) }
        var all: [AnyObject] { table.allObjects }
        /// True when `object` was not in the set and has been added.
        func add(_ object: AnyObject) -> Bool {
            guard !table.contains(object) else { return false }
            table.add(object)
            return true
        }
    }

    /// `window.browser` in every page, as Safari gives it (the Mac's Safari 27.0.1 and 27.2;
    /// claude/measure-canvas-browser, 8 November): WebKit's own WebPageNamespace —
    /// `runtime.sendMessage` and `runtime.connect`, for pages to reach an extension — which WebKit
    /// puts in the main world of every frame of a web view whose configuration has an extension
    /// controller, with no extension loaded. Measured: the object, its runtime, the property and
    /// what sendMessage does are Safari's own. One per profile's process, no extension in it ever,
    /// and kept nowhere (a non-persistent controller configuration).
    /// (macOS 15.4's API; the package builds for less, every Mac the app runs on has it.)
    private lazy var webPageNamespace: AnyObject? = {
        if #available(macOS 15.4, *) { return WKWebExtensionController(configuration: .nonPersistent()) }
        return nil
    }()

    /// Puts `webPageNamespace` on `webConfiguration` unless it has a controller of its own.
    private func giveWebPageNamespace(to webConfiguration: WKWebViewConfiguration) {
        guard #available(macOS 15.4, *), webConfiguration.webExtensionController == nil,
              let controller = webPageNamespace as? WKWebExtensionController else { return }
        webConfiguration.webExtensionController = controller
    }

    func makeWebViewConfiguration() -> WKWebViewConfiguration {
        let webConfiguration = WKWebViewConfiguration()
        if configuration.checkPrivateRelayAtLaunch {
            PrivateRelay.request(in: webConfiguration.defaultWebpagePreferences)
        }
        giveWebPageNamespace(to: webConfiguration)
        // Never the default store: it has no proxy (a session that is shutting down has no store).
        webConfiguration.websiteDataStore = dataStore ?? ProfileNetworkGuard.closedStore
        webConfiguration.userContentController = userContentController
        // Popups only in response to a user gesture.
        webConfiguration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // As Safari: the Fullscreen API is available (a WKWebView has it off by default, which a
        // page sees as document.fullscreenEnabled === undefined).
        webConfiguration.preferences.isElementFullscreenEnabled = true
        applyPrivacyPreferences(to: webConfiguration.preferences)
        // Apple Pay's interfaces, as a profile in Safari's window has them from Safari's own code:
        // WebKit's `ApplePayEnabled`, off for an app that is not
        // Safari. Their calls then answer as Safari's do on the same Mac — no card: false, a session
        // without a gesture refused (payments check, full run 17: "on-page", all six Apple Pay and
        // Payment Request calls as Safari's). Push stays off here: two of its calls answer otherwise.
        WebKitPreferences.setBool(webConfiguration.preferences, "_setApplePayEnabled:", true)
        return webConfiguration
    }

    // MARK: Windows

    @discardableResult
    func openWindow(url: URL?) -> BrowserWindowController {
        let controller = BrowserWindowController(session: self)
        windows.append(controller)
        controller.showWindow(nil)
        controller.addTab(url: url)
        return controller
    }

    /// The profile's first windows at a start: the tabs it left open last time (`tabs`, Settings →
    /// Startup → restore tabs), window by window with the tab that was shown; without them, one
    /// window on the start page.
    func openFirstWindows(restoring tabs: OpenTabs?) {
        tabWriter?.opening(tabs)
        #if DEBUG
        if ProcessInfo.processInfo.environment["LUMEN_WATCH_FIRST_TABS"] == "1" {
            FirstTabPresentation.watch()
        }
        #endif
        let startURL = configuration.effectiveStartURL
        let defaultHome = configuration.startURL == nil && startURL == SearchEngine.google.homeURL
        if SafariChromeHost.open(session: self, url: startURL, restoring: tabs, defaultHome: defaultHome) { return }
        guard let tabs, !tabs.windows.isEmpty else {
            openWindow(url: startURL)
            return
        }
        // The first saved window was nearest the front. Place the others
        // behind it without briefly giving each one the keyboard.
        var previous: NSWindow?
        for saved in tabs.windows {
            let controller = BrowserWindowController(session: self)
            windows.append(controller)
            controller.restoreTabs(saved)
            if let previous, previous.isVisible, let window = controller.window {
                window.order(.below, relativeTo: previous.windowNumber)
            } else {
                controller.showWindow(nil)
            }
            previous = controller.window
            #if DEBUG
            FirstTabPresentation.shown(controller.window)
            #endif
        }
    }

    /// The windows as the profile left them, for its next start: the last one the user closed, or
    /// every one open when the profile was stopped. Nil until a window was read.
    private(set) var lastOpenTabs: OpenTabs?

    private var tabWriter: OpenTabsAutosave?

    func startSavingTabs(writer: OpenTabsAutosave) {
        tabWriter = writer
    }

    var keepsTabs: Bool {
        tabWriter != nil && BrowsingPreferences.current.keepsSession(for: configuration)
    }

    /// A warm-up has no user windows. Never turn an absent window into an
    /// instruction to forget a previous run's tabs.
    func requestTabSave() {
        guard !isClosing, keepsTabs else { return }
        tabWriter?.request { [weak self] in
            guard let self, !self.isClosing, self.keepsTabs else { return nil }
            if self.hasVisibleWindow { return self.ownWindowTabs() }
            guard ProfileNetworkGuard.session === self else { return nil }
            return SafariTabs.note()
        }
    }

    func finishSavingTabs() async -> Bool {
        defer { tabWriter = nil }
        guard let tabWriter else { return true }
        let final = keepsTabs ? lastOpenTabs : OpenTabs(windows: [])
        let success = await tabWriter.finish(with: final)
        SupportSample.record(.tabsStopped(success: success, retainedPrevious: final == nil,
                                          windows: final?.windows.count, tabs: final?.pageCount))
        return success
    }

    private func ownWindowTabs() -> OpenTabs? {
        // AppKit can omit minimized or hidden windows. Preserve their relative
        // order behind the known windows. A closing controller has torn down
        // its tabs but can still be in the array until the next run-loop turn.
        let owned = windows.filter { !$0.isForWarmUp && $0.closedTabs == nil }
        let ordered = orderedUserWindows.filter { $0.closedTabs == nil }
        let shown = ordered + owned.filter { !ordered.contains($0) }
        guard !shown.isEmpty else { return nil }
        return OpenTabs(windows: shown.map(\.openTabs))
    }

    /// In Safari's window the tabs are Safari's, read as they stand (`SafariTabs`): what its
    /// windows hold now is what the profile leaves open, should it stop now.
    func keepOpenTabs(_ tabs: OpenTabs) {
        guard !isClosing else { return }
        lastOpenTabs = tabs
    }

    /// A window for the warm-up robot: a real window with a real tab, because WebKit only loads,
    /// scrolls and runs scripts for content that is in one, but placed far off every screen so the
    /// user never sees it and it never takes focus. Closed when the run ends.
    ///
    /// Not an off-screen `WKWebView` without a window: WebKit suspends rendering and throttles
    /// timers for a view that is in no window, and a warm-up that does not render is not a warm-up
    /// — the sites it visits are exactly the ones that measure it.
    @discardableResult
    /// `blocking`: a rule list for that window's tab alone (a warm-up sparing traffic,
    /// `WarmUpTrafficSaving`): the tab gets a content controller of its own, with everything of the
    /// profile in it (`applyContent`) and the list besides, so the person's tabs load as before.
    func openOffscreenWindow(blocking list: WKContentRuleList? = nil) -> BrowserWindowController {
        let controller = BrowserWindowController(session: self)
        controller.isForWarmUp = true
        windows.append(controller)
        if let window = controller.window {
            // Not moved off screen: AppKit pulls an ordinary window back onto a screen when it is
            // ordered front, which is why the warm-up was visible. Fully transparent instead,
            // taking no clicks (a person's clicks go through it to the window below) and in no
            // window list. Not at the lowest level, below the desktop: there the system takes it
            // for covered, its pages are "hidden" (timers and drawing slowed, which a site can
            // tell) and most pointer moves never reach them (claude/measure-automation-input,
            // rounds 6 and 7, macOS 26 and 27). At the floating level, ordered front, it is
            // shown — `document.visibilityState` "visible" — even with a window over it, as for
            // a page someone is reading.
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.level = .floating
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior.insert([.transient, .ignoresCycle, .fullScreenNone])
            window.orderFront(nil)
        }
        var configuration: WKWebViewConfiguration?
        if let list {
            let own = makeWebViewConfiguration()
            let content = WKUserContentController()
            own.userContentController = content
            applyContent(to: content)
            content.add(list)
            configuration = own
        }
        controller.addTab(url: URL(string: "about:blank"), configuration: configuration)
        return controller
    }

    /// Opens `url` in a new tab of this profile's frontmost window (or a new window).
    func openInNewTab(_ url: URL) {
        if let controller = frontmostWindow {
            controller.addTab(url: url)
            controller.window?.makeKeyAndOrderFront(nil)
        } else {
            openWindow(url: url)
        }
    }

    private var orderedUserWindows: [BrowserWindowController] {
        NSApp.orderedWindows.compactMap { $0.windowController as? BrowserWindowController }
            .filter { !$0.isForWarmUp && windows.contains($0) }
    }

    /// The profile's window nearest the front. Never the warm-up's own window, which the user
    /// cannot see: a new tab, or bringing the profile forward, has no business going there.
    var frontmostWindow: BrowserWindowController? {
        orderedUserWindows.first ?? windows.last { !$0.isForWarmUp }
    }

    /// The window `tab` is in, the warm-up's own included.
    func window(of tab: BrowserTab) -> BrowserWindowController? {
        windows.first { controller in controller.tabs.contains { $0 === tab } }
    }

    /// A window of this profile that the user can see. False while it is only being warmed up.
    var hasVisibleWindow: Bool { windows.contains { !$0.isForWarmUp } }

    /// The tab showing `webView`, in any window of this profile.
    func tab(for webView: WKWebView) -> BrowserTab? {
        for controller in windows {
            if let tab = controller.tabs.first(where: { $0.webView === webView }) { return tab }
        }
        return nil
    }

    func windowDidClose(_ controller: BrowserWindowController) {
        windows.removeAll { $0 === controller }
        // The warm-up's own window is none of the user's: its closing is not the profile's last
        // window closing, and a profile that is only being warmed up has not lost a window at all.
        // (Without this, a warm-up ending would have quit a profile the user was browsing in.)
        guard !isClosing, !controller.isForWarmUp else { return }
        if hasVisibleWindow { requestTabSave(); return }
        // The last window: what the profile leaves open is what it had in it.
        if let closed = controller.closedTabs { lastOpenTabs = OpenTabs(windows: [closed]) }
        onAllWindowsClosed?()
    }

    var projectWindow: NSWindow? {
        (NSApp.orderedWindows + NSApp.windows).first {
            ($0.isVisible || $0.isMiniaturized) && SafariChromeHost.isBrowserWindow($0)
                && !SafariChromeHost.isAutomationWindow($0)
        } ?? frontmostWindow?.window
    }

    func bringToFront() {
        let window = frontmostWindow?.window
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Library window

    func showLibrary(_ section: LibraryView.Section, from controller: BrowserWindowController? = nil) {
        if libraryWindow == nil {
            libraryWindow = LibraryWindowController(session: self) { [weak self] url in
                self?.openFromLibrary(url)
            } onClose: { [weak self] in
                self?.libraryWindow = nil
            }
        }
        libraryWindow?.show(section)
    }

    /// A page chosen in the library: in Safari's window when the profile is shown in Safari's, else
    /// in a tab of ours.
    private func openFromLibrary(_ url: URL) {
        if windows.isEmpty, SafariChromeHost.open(session: self, url: url) { return }
        openInNewTab(url)
    }

    // MARK: Shutdown

    /// Closes every window, writes pending history, and drops this session's reference to the
    /// data store so that WebKit can release the store's network session (precondition for
    /// sealing it).
    func shutDown() {
        guard !isClosing else { return } // idempotent: window-close stop and lock/quit can both call this
        isClosing = true
        let libraryWin = libraryWindow
        libraryWindow = nil
        // Snapshot and clear first so any re-entrant `windowDidClose` sees an empty list.
        // `tearDown()` nils each window's delegate, so `close()` here never calls back into us.
        let toClose = windows
        if let tabs = ownWindowTabs() { lastOpenTabs = tabs }
        else if let closed = toClose.compactMap(\.closedTabs).last { lastOpenTabs = OpenTabs(windows: [closed]) }
        windows.removeAll()
        libraryWin?.window?.delegate = nil
        libraryWin?.close()
        for controller in toClose {
            controller.tearDown()
            controller.close()
        }
        library.flush()
        userContentController.removeAllUserScripts()
        // The controller holds its handlers strongly.
        userContentController.removeAllScriptMessageHandlers()
        // Nothing of this session left on the store WebKit may keep a while longer.
        if let store = dataStore {
            for name in ["set_delegate:", "_setServiceWorkerOverridePreferences:"] where store.responds(to: NSSelectorFromString(name)) {
                store.perform(NSSelectorFromString(name), with: nil)
            }
        }
        dataStore = nil
    }
}

/// The WebKit this app runs on, by its build (`CFBundleVersion` of WebKit.framework, as
/// "21622.1.22.118.4"): what WebKit does outside a proxy differs between versions, and the
/// self-test and the network report say which one they saw.
enum WebKitBuild {
    static let version: String = Bundle(identifier: "com.apple.WebKit")?.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
}

/// WebKit preferences with no public API (`WKPreferencesPrivate.h`). Each is applied
/// only when this WebKit implements the selector, so a WebKit without it is left as it is.
enum WebKitPreferences {
    @discardableResult
    static func setBool(_ object: NSObject, _ setter: String, _ value: Bool) -> Bool {
        let selector = NSSelectorFromString(setter)
        guard object.responds(to: selector), let method = class_getInstanceMethod(type(of: object), selector) else { return false }
        typealias Setter = @convention(c) (NSObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(object, selector, value)
        return true
    }

    static func bool(_ object: NSObject, _ getter: String) -> Bool? {
        let selector = NSSelectorFromString(getter)
        guard object.responds(to: selector), let method = class_getInstanceMethod(type(of: object), selector) else { return nil }
        typealias Getter = @convention(c) (NSObject, Selector) -> Bool
        return unsafeBitCast(method_getImplementation(method), to: Getter.self)(object, selector)
    }
}

/// WebKit's feature switches (`_WKFeature`, the list behind Safari's Feature Flags settings), by
/// key — "WebTransportEnabled", "PrivateClickMeasurementEnabled". Private API, looked up at run
/// time: a WebKit without the list, or without a feature in it, is left as it is, and `applied`
/// says which keys were found, for the network report.
@MainActor
enum WebKitFeatures {
    /// Key → whether this WebKit has that feature, for every key `set` was asked about.
    private(set) static var applied: [String: Bool] = [:]

    /// Sets `key` through the one setter named, when this WebKit has both (the network report
    /// tries each way in turn: `ProfileNetworkGuard.pinBypasses`).
    static func set(_ preferences: WKPreferences, _ key: String, _ enabled: Bool, through setter: String) -> Bool {
        let selector = NSSelectorFromString(setter)
        guard let feature = features[key], let method = class_getInstanceMethod(WKPreferences.self, selector) else { return false }
        typealias Setter = @convention(c) (NSObject, Selector, Bool, AnyObject) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(preferences, selector, enabled, feature)
        return true
    }

    @discardableResult
    static func set(_ preferences: WKPreferences, _ key: String, _ enabled: Bool) -> Bool {
        guard let feature = features[key] else {
            applied[key] = false
            return false
        }
        // -_setEnabled:forFeature: since 2023; the older WebKit split them in two lists.
        for setter in ["_setEnabled:forFeature:", "_setEnabled:forExperimentalFeature:", "_setEnabled:forInternalDebugFeature:"] {
            let selector = NSSelectorFromString(setter)
            guard let method = class_getInstanceMethod(WKPreferences.self, selector) else { continue }
            typealias Setter = @convention(c) (NSObject, Selector, Bool, AnyObject) -> Void
            unsafeBitCast(method_getImplementation(method), to: Setter.self)(preferences, selector, enabled, feature)
            applied[key] = true
            return true
        }
        applied[key] = false
        return false
    }

    /// Every feature this WebKit lists, by key, with its default in this process — which follows
    /// the SDK the executable declares, or every behavior once they are all on (`SDKBehaviors`).
    static func defaults() -> [String: Bool] {
        var byKey: [String: Bool] = [:]
        let selector = NSSelectorFromString("defaultValue")
        for (key, feature) in features {
            guard let object = feature as? NSObject, object.responds(to: selector),
                  let value = object.value(forKey: "defaultValue") as? NSNumber else { continue }
            byKey[key] = value.boolValue
        }
        return byKey
    }

    /// Whether `key` is on in `preferences`, or nil when this WebKit cannot say.
    static func isEnabled(_ preferences: WKPreferences, _ key: String) -> Bool? {
        guard let feature = features[key] else { return nil }
        for getter in ["_isEnabledForFeature:", "_isEnabledForExperimentalFeature:", "_isEnabledForInternalDebugFeature:"] {
            let selector = NSSelectorFromString(getter)
            guard let method = class_getInstanceMethod(WKPreferences.self, selector) else { continue }
            typealias Getter = @convention(c) (NSObject, Selector, AnyObject) -> Bool
            return unsafeBitCast(method_getImplementation(method), to: Getter.self)(preferences, selector, feature)
        }
        return nil
    }

    /// Every feature this WebKit lists, by key.
    private static let features: [String: AnyObject] = {
        var byKey: [String: AnyObject] = [:]
        let preferencesClass: AnyObject = WKPreferences.self
        for list in ["_features", "_experimentalFeatures", "_internalDebugFeatures"] {
            let selector = NSSelectorFromString(list)
            guard preferencesClass.responds(to: selector),
                  let items = preferencesClass.perform(selector)?.takeUnretainedValue() as? [NSObject] else { continue }
            for item in items where item.responds(to: NSSelectorFromString("key")) {
                if let key = item.value(forKey: "key") as? String, byKey[key] == nil { byKey[key] = item }
            }
        }
        return byKey
    }()
}

/// Starting WebKit processes takes variable time. Even when the visible request
/// is submitted first, a background process can overtake it on a large restore.
/// Wait for a committed page, with a deadline so an unavailable site cannot
/// stall the strip. Explicit selections and presentation never wait here.
@MainActor
final class RestoredPagePacing {
    private weak var first: WKWebView?
    private let deadline: ContinuousClock.Instant

    init(first: WKWebView?, maximumWait: Duration = .seconds(1)) {
        self.first = first
        deadline = ContinuousClock.now.advanced(by: maximumWait)
        #if DEBUG
        FirstTabPresentation.mark("foregroundSubmitted")
        #endif
    }

    func allowsBackground<S: Sequence>(_ pages: S) -> Bool where S.Element == WKWebView {
        if let first {
            let committed = (first.backForwardList.currentItem?.url).map(OpenTabs.isRestorable) == true
            guard committed || ContinuousClock.now >= deadline else { return false }
            // Later navigation in that tab should not pause the queue again.
            self.first = nil
            #if DEBUG
            FirstTabPresentation.mark(committed ? "frontCommitted" : "frontDeadline")
            #endif
        }
        return pages.lazy.filter { $0.isLoading }.prefix(3).count < 3
    }
}
