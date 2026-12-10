import AppKit
import BrowserCore
import os
import WebKit

/// Safari's chrome as the window of a profile, in the profile's own process.
///
/// `SafariChrome` can host Safari's window in any process; this is the piece that gives that
/// window a profile's content. Safari's chrome builds its web views itself, and they are built
/// with the profile's data — its store, which carries its proxy, its preferences and its
/// scripts — through Safari's configuration factories, patched here, and through the initializer
/// every web view goes through (`ProfileNetworkGuard`, which also makes sure that a web view
/// either path misses loads nothing rather than loading as this Mac). The frame is Safari's,
/// everything behind it is the profile's.
///
/// Only in a per-profile child process (`ProfileSessionHost`): hosting Safari's chrome needs
/// `NSApp` to be Safari's own application object and the process to have a home of its own, and
/// neither is true of the process that shows the profile list. `PB_SAFARI_CHROME=0` turns it off
/// and the profile opens our own window instead, which is also what happens on a macOS where the
/// private frameworks no longer load.
@MainActor
enum SafariChromeHost {
    private static let log = Logger(subsystem: "PrivacyBrowser", category: "SafariChromeHost")
    private static var isPrepared = false
    static var isTurnedOff: Bool { ProcessInfo.processInfo.environment["PB_SAFARI_CHROME"] == "0" }
    /// This process hosts Safari's chrome: its windows are Safari's own.
    static var isHosting: Bool { isPrepared }

    /// Why a profile's window is the app's own rather than Safari's — which is a simplified mode:
    /// without Safari's frameworks hosting the window, the profile is plain WebKit to a site. The
    /// window says so, with this (`SimplifiedModeNotice`), never only the log.
    enum OwnWindowReason: Equatable {
        /// A build with the App Sandbox: Safari's chrome cannot be hosted in it.
        case sandboxed
        /// `PB_SAFARI_CHROME=0`.
        case turnedOff
        /// Profiles run in the app's own process (`ProfileProcess.isEnabled` off): Safari's chrome
        /// is hosted only in a profile's own process.
        case notInProfileProcess
        /// Safari's private frameworks did not load on this macOS.
        case frameworksDidNotLoad
        /// This Safari lacks pieces without which its chrome is not hosted (by name).
        case missingPieces([String])
        /// The process could not make Safari's application object its `NSApp`.
        case notSafarisApplication
        /// Everything was prepared, and Safari's window factory gave no window.
        case windowDidNotOpen
    }

    /// What went wrong in this process, preparing Safari's chrome or opening its window: the
    /// reason a profile's window here is ours. Nil while nothing has.
    private(set) static var failure: OwnWindowReason?

    /// Why a profile's window, opened in this process, is ours: what failed here, then what this
    /// process is (a sandboxed build, the chrome turned off, a profile not in a process of its own).
    static func reasonForOwnWindow() -> OwnWindowReason {
        if let failure { return failure }
        if AppEnvironment.isSandboxed { return .sandboxed }
        if isTurnedOff { return .turnedOff }
        return .notInProfileProcess
    }

    /// Loads Safari's frameworks and makes this process the kind of process its chrome expects,
    /// with Safari's own services set the way `configuration` needs them. Must run before anything
    /// touches `NSApplication.shared`, and after `ProfileNetworkGuard.engage` — the frameworks
    /// start their own clients as soon as they load. False when the chrome is not available, and
    /// then nothing about this process has been changed but the frameworks being loaded.
    @discardableResult
    static func prepareForChildProcess(configuration: ProfileConfiguration) -> Bool {
        guard !isPrepared else { return true }
        guard !isTurnedOff else {
            failure = .turnedOff
            return false
        }
        // Before the frameworks load: some of what they read, they read as they load.
        SafariChrome.configureSafarisOwnServices(for: configuration)
        // Safari's stores in the profile's home — every folder they go in, writable, and none Safari
        // could not open — before any of Safari's code looks for them (`SafariStores`).
        SafariStores.prepare()
        if let stores = SafariStores.preparation {
            SupportSample.record(.stores(created: stores.made.count, permissionsRepaired: stores.madeWritable.count,
                                         setAside: stores.setAside.count, failed: stores.failed.count))
        }
        guard SafariChrome.load() else {
            failure = .frameworksDidNotLoad
            return false
        }
        ProfileSessionHost.recordStartupStage(.frameworksLoaded)
        // Before any of Safari's code runs: its own folders are the profile's (SafariPaths).
        if let realHome = SafariPaths.realHome, let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] {
            SafariPaths.redirectGetters(from: realHome, to: home)
        }
        // And Safari's own defaults are the profile's domain, where the standard defaults are.
        SafariDefaults.keepSafarisOwnInProfileHome()
        let structural = SafariChrome.missingStructuralPieces()
        guard structural.isEmpty else {
            log.error("This Safari lacks what its chrome needs here (\(structural.joined(separator: ", "), privacy: .public)): our own window instead")
            failure = .missingPieces(structural)
            return false
        }
        ProfileSessionHost.recordStartupStage(.structuralCheckPassed)
        // On macOS 27 SwiftUICore reads this undocumented preference when choosing AppKit's
        // toolbar design. Register it only in the profile process so Safari builds the modern
        // controls while WebKit retains the release SDK's network behavior.
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 {
            UserDefaults.standard.register(defaults: ["com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck": true])
        }
        #if DEBUG
        AddressBarCheck.simulateAvailableTabClusteringIfRequested()
        #endif
        guard SafariChrome.installApplication() else {
            log.error("NSApp is not Safari's application object: Safari's chrome is not hosted here")
            failure = .notSafarisApplication
            return false
        }
        // NSApp exists now, and nothing of Safari's has run yet: WebKit's default store is closed
        // before the menu brings up the rest of Safari's application.
        ProfileNetworkGuard.takeOverDefaultStore()
        SafariChrome.prepare()
        SafariTabs.keepInsertionInBounds()
        SafariChrome.installMainMenu()
        giveSafarisWebViewsTheProfilesData()
        isPrepared = true
        ProfileSessionHost.recordStartupStage(.chromePrepared)
        return true
    }

    /// Every web view Safari's chrome makes for page content is built from a configuration from
    /// one factory. Patched so that the configuration stays Safari's — its process pool, its
    /// content controller — while the data store in it is the profile's, its privacy preferences
    /// are the profile's, and the profile's scripts are added to it.
    ///
    /// This is the whole point, and it replaces trying to put a web view of ours into Safari's
    /// tab: the chrome navigates, opens tabs, keeps history and shows its start page exactly as
    /// Safari does, and the pages it loads do so with the profile's cookies, storage and proxy.
    private static func giveSafarisWebViewsTheProfilesData() {
        guard let cls = NSClassFromString("WebKitPreferencesManager") else {
            log.notice("No WebKitPreferencesManager: Safari's web views get the profile's data from their initializer only")
            return
        }
        func configure(_ result: Unmanaged<AnyObject>?) -> Unmanaged<AnyObject>? {
            if let configuration = result?.takeUnretainedValue() as? WKWebViewConfiguration {
                ProfileNetworkGuard.give(configuration, builtBy: "A configuration factory of Safari's")
            }
            return result
        }

        var patched: [String] = []
        for factory in SafariChrome.ConfigurationFactory.allCases {
            let method: Method
            switch factory.lookup(in: cls) {
            case .absent: continue
            case .incompatible:
                log.error("Skipping incompatible Safari factory \(factory.rawValue, privacy: .public)")
                continue
            case .compatible(let found): method = found
            }
            let selector = method_getName(method)
            let imp = method_getImplementation(method)
            let replacement: IMP
            if factory == .jit {
                typealias Original = @convention(c) (AnyObject, Selector, UInt, OpaquePointer?, ObjCBool) -> Unmanaged<AnyObject>?
                let original = unsafeBitCast(imp, to: Original.self)
                let block: @convention(block) (AnyObject, UInt, OpaquePointer?, ObjCBool) -> Unmanaged<AnyObject>? = { receiver, mode, profile, flag in
                    configure(original(receiver, selector, mode, profile, flag))
                }
                replacement = imp_implementationWithBlock(block)
            } else {
                typealias Original = @convention(c) (AnyObject, Selector, UInt, OpaquePointer?, OpaquePointer?) -> Unmanaged<AnyObject>?
                let original = unsafeBitCast(imp, to: Original.self)
                let block: @convention(block) (AnyObject, UInt, OpaquePointer?, OpaquePointer?) -> Unmanaged<AnyObject>? = { receiver, mode, profile, argument in
                    configure(original(receiver, selector, mode, profile, argument))
                }
                replacement = imp_implementationWithBlock(block)
            }
            // If Safari moves the method to a superclass, install the override only on this class.
            class_replaceMethod(object_getClass(cls), selector, replacement, method_getTypeEncoding(method))
            patched.append(factory.rawValue)
        }
        if patched.isEmpty {
            // Which is what a macOS that renamed them looks like: the web views are then given the
            // profile's data by the initializer alone (ProfileNetworkGuard), whose report counts
            // them, and this line says to go and find the new names (docs/SAFARI_PROCESS.md).
            log.error("No compatible Safari configuration factory; using the web view initializer")
        } else {
            log.notice("Safari's configuration factories patched: \(patched.joined(separator: ", "), privacy: .public)")
        }
    }

    /// Safari can order a one-tab window on screen inside its window factory,
    /// before the caller gets the controller. Observe only the synchronous
    /// creation interval. AppKit lays out the new window while it is still
    /// hidden. The rest of the restore then owns its visibility until selection.
    @MainActor
    private final class RestoringWindow: NSObject {
        private let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        private var held: [(window: NSWindow, alpha: CGFloat, ignoresMouse: Bool)] = []

        func open() -> NSWindowController? {
            let center = NotificationCenter.default
            for event in [NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                          NSWindow.didUpdateNotification] {
                center.addObserver(self, selector: #selector(layout(_:)), name: event, object: nil)
            }
            let controller = SafariChrome.openWindow(address: nil)
            let target = controller?.window
            center.removeObserver(self)
            // An exception, an unsupported window or a different window created
            // during layout must never leave a window invisible or unclickable.
            let browser = target.flatMap { SafariChromeHost.isBrowserWindow($0) ? $0 : nil }
            for entry in held where entry.window !== browser {
                entry.window.ignoresMouseEvents = entry.ignoresMouse
                entry.window.alphaValue = entry.alpha
            }
            guard let browser else { return nil }
            #if DEBUG
            // Also sample the factory result when no visibility notification
            // arrived. A visible one-tab strip here is already too early.
            FirstTabPresentation.shown(browser)
            #endif
            // Keep the previous fallback for systems without early layout.
            browser.ignoresMouseEvents = true
            browser.alphaValue = 0
            return controller
        }

        @objc private func layout(_ event: Notification) {
            guard let window = event.object as? NSWindow, !existing.contains(ObjectIdentifier(window)),
                  !held.contains(where: { $0.window === window }), SafariChromeHost.isBrowserWindow(window) else { return }
            #if DEBUG
            FirstTabPresentation.shown(window)
            if !window.isVisible { FirstTabPresentation.mark("hiddenBeforeOrder") }
            #endif
            held.append((window, window.alphaValue, window.ignoresMouseEvents))
            window.ignoresMouseEvents = true
            window.alphaValue = 0
        }
    }

    static func openForTabRestore() -> NSWindowController? { RestoringWindow().open() }

    /// Opens Safari's window for `session` and lets Safari build the profile's web view in its
    /// tab. False when the chrome is not hosted here, and the caller opens our own window as before.

    /// `restoring`: the tabs the profile left open at its last stop (Settings → Startup → Restore
    /// tabs). A single page opens normally. For a saved strip, SafariTabs prepares
    /// the window and selects the previous tab before showing it.
    static func open(session: BrowserSession, url: URL?, restoring tabs: OpenTabs? = nil, defaultHome: Bool = false) -> Bool {
        guard isPrepared else { return false }
        watchWindows()
        // Registered before the window exists: Safari builds the first web view while opening it,
        // and that web view must already get the profile's data store.
        ProfileNetworkGuard.register(session: session)
        let kept = tabs?.windows ?? []
        let restoringStrip = kept.count > 1 || (kept.first?.tabs.count ?? 0) > 1
        let address = restoringStrip ? nil : (kept.first?.tabs.first ?? url ?? session.configuration.startURL)
        let opened = restoringStrip ? openForTabRestore()
            : SafariChrome.openWindow(address: address, defaultHome: defaultHome && address == url)
        guard let controller = opened, let window = controller.window,
              isBrowserWindow(window) else {
            log.error("Safari's chrome did not open a window for \(session.profileName, privacy: .private); using ours")
            failure = .windowDidNotOpen
            return false
        }
        // The first window opens where the user last left one of the profile's (`SavedWindowFrame`);
        // the first time, or once its window size was changed in the editor, at that size. One
        // Safari opens later (⌘N) is Safari's.
        let size = session.configuration.windowSize
        savedFrameSize = size
        if let saved = SavedWindowFrame.read(for: size), let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            window.setFrame(SavedWindowFrame.fitted(saved, in: visible), display: false)
        } else if let size {
            WindowSizing.apply(size, to: window)
        }
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        // Whose window it is: the profile's name and colour, once the window is laid out
        // (`SafariProfileMarker`, which compares the window around its chip).
        SafariProfileMarker.install(session: session)
        SafariProfileMarker.mark(window)
        // Safari's history items act on the profile's own history (`HistoryMenuRoute`).
        HistoryMenuRoute.install(session: session)
        // View › Show Downloads lists the profile's downloads (`HostedDownloads`).
        HostedDownloads.routeMenu()
        // The keys of the items routed here are theirs, where a menu's delegate answers for its keys.
        if let bar = NSApp.mainMenu { SafariWindowGuard.guardMenuKeys(in: bar) }
        // What the windows hold is the profile's to open again at its next start (`SafariTabs`).
        SafariTabs.follow()
        if restoringStrip { SafariTabs.reopen(kept, first: window) }
        log.notice("A profile runs in Safari's chrome")
        return true
    }

    // MARK: A scenario's run in Safari's window

    /// A window of Safari's of its own for a scenario's run (docs/AUTOMATION.md), opened as the
    /// profile's windows are, on an empty page: the run acts on its tab's web view and goes to
    /// addresses through the tab, as the address bar does. A run in a window of ours was not
    /// Safari (the owner, 10 November). Nil when the chrome is not hosted here, or its window gives
    /// no web view within a few seconds: the run then says so.
    ///
    /// `inBackground`: a run nobody asked for just now (a schedule's): the window is put in front
    /// without being made key and without activating the app, so whatever the person is typing
    /// into keeps the keyboard. A run started from the app (Run) brings it forward as before.
    ///
    /// `forWebDriver`: a WebDriver session's page, in a new window that is the session's alone —
    /// neither the window a run had before nor one the next run takes, so a run and a session on
    /// the same profile never act on the same page, and the session's end closes no run's window.
    static func openScenarioPage(session: BrowserSession, inBackground: Bool = false,
                                 forWebDriver: Bool = false) async -> (webView: WKWebView, navigate: (URL) -> Void)? {
        guard isPrepared, let blank = URL(string: "about:blank") else { return nil }
        // The window of the run before, while it is open: a window for each run left as many
        // windows — and web processes — as there were runs (a script calling the API in a loop).
        // Whatever tab a person chose in it since, its page is the one acted on, and addresses go
        // to that page itself.
        if !forWebDriver, let window = scenarioWindow, window.isVisible, let webView = pageWebView(in: window) {
            if inBackground {
                window.orderFrontRegardless()
            } else {
                window.makeKeyAndOrderFront(nil)
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
            log.notice("A scenario's run has the window of the run before")
            return (webView, navigation(tab: nil, webView: webView))
        }
        watchWindows()
        ProfileNetworkGuard.register(session: session)
        guard let controller = SafariChrome.openWindow(address: blank) else {
            log.error("Safari's chrome did not open a window for a scenario's run")
            return nil
        }
        let tab = SafariChrome.newestTab()
        if let window = controller.window { automationWindows.add(window) }
        if let window = controller.window, let size = session.configuration.windowSize {
            WindowSizing.apply(size, to: window)
        }
        if inBackground {
            // Seen (WebKit does not throttle a window in sight), but not key and the app not active.
            controller.window?.orderFrontRegardless()
        } else {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        HistoryMenuRoute.install(session: session)
        HostedDownloads.routeMenu()
        // A run's window says whose it is too (`SafariProfileMarker`).
        SafariProfileMarker.install(session: session)
        if let window = controller.window { SafariProfileMarker.mark(window) }
        // Safari builds the tab's web view as it loads the page.
        for _ in 0..<60 {
            if let webView = pageWebView(in: controller.window) {
                if forWebDriver {
                    log.notice("A WebDriver session has a window of Safari's of its own")
                } else {
                    log.notice("A scenario's run has a window of Safari's")
                    scenarioWindow = controller.window
                }
                return (webView, navigation(tab: tab, webView: webView))
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        log.error("Safari's window for a scenario's run has no web view")
        return nil
    }

    /// The window the last run opened, for the next one (`openScenarioPage`).
    private static weak var scenarioWindow: NSWindow?
    /// The windows opened for a scenario's run or a WebDriver session: their pages are the run's,
    /// not tabs the profile leaves open for its next start (`SafariTabs`).
    private static let automationWindows = NSHashTable<NSWindow>.weakObjects()

    static func isAutomationWindow(_ window: NSWindow) -> Bool { automationWindows.contains(window) }

    /// How a run goes to an address in Safari's window: through the tab (`loadURL:`), as the
    /// address bar does, so that the chrome's own bookkeeping follows. The tab is the newest one
    /// Safari names, taken for the window's: if the web view has not started for the address half
    /// a second later — it was not this window's tab — the address is loaded in the web view
    /// itself. Without a tab, in the web view at once.
    private static func navigation(tab: NSObject?, webView: WKWebView) -> (URL) -> Void {
        { [weak webView, weak tab] address in
            guard let webView else { return }
            guard let tab, SafariChrome.load(address, in: tab) else {
                _ = webView.load(URLRequest(url: address))
                return
            }
            let before = webView.url
            // The address the page is already at tells nothing by not changing.
            guard before != address else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak webView] in
                MainActor.assumeIsolated {
                    guard let webView, !webView.isLoading, webView.url == before else { return }
                    log.error("Safari's tab did not take a run's address in its web view: loaded in the web view itself")
                    _ = webView.load(URLRequest(url: address))
                }
            }
        }
    }

    /// The page in front of `window`, one of Safari's browser windows: the web view of the tab shown.
    static func frontPage(in window: NSWindow) -> WKWebView? { pageWebView(in: window) }

    /// The largest web view shown in `window`: its tab's page.
    private static func pageWebView(in window: NSWindow?) -> WKWebView? {
        func webViews(_ view: NSView) -> [WKWebView] {
            if let webView = view as? WKWebView { return webView.isHiddenOrHasHiddenAncestor ? [] : [webView] }
            return view.subviews.flatMap(webViews)
        }
        guard let content = window?.contentView else { return nil }
        return webViews(content).max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }

    // MARK: Safari's windows as the profile's windows

    /// The last of Safari's browser windows has closed: the profile's process quits, which seals
    /// its data — as closing a profile's last window of ours does (`BrowserSession`). Without this
    /// the profile went on running with no window, until stopped from the Profiles window.
    static var onLastWindowClosed: (() -> Void)?
    private static var isWatchingWindows = false
    private static var sawWindowInteraction = false
    private static var isClosingEveryWindow = false
    /// Windows whose closing is not the profile's last window closing (`closeKeepingProfile`).
    private static let closingKeepsProfile = NSHashTable<NSWindow>.weakObjects()

    /// Closes `window` as its close button does, but its being the last of Safari's windows does not
    /// quit the profile: a WebDriver session's window, closed as the session ends. A profile the
    /// session found running — out of sight, say — stays as it was (docs/AUTOMATION.md, "WebDriver");
    /// one the session started is stopped by the session's end, which seals its data.
    static func closeKeepingProfile(_ window: NSWindow) {
        closingKeepsProfile.add(window)
        window.performClose(nil)
    }

    private static func watchWindows() {
        guard !isWatchingWindows else { return }
        isWatchingWindows = true
        // Safari can detach tabs before willClose. Sample while the strip is
        // still intact, without intercepting the click or committing a close.
        // A cancelled click leaves normal autosaving and later edits intact.
        _ = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
            MainActor.assumeIsolated {
                // One timing marker per profile process. This lets support order
                // tab loss and notices relative to the first observed interaction.
                // Never retain the event, its type, key, location or target.
                if let window = event.window { SafariTabs.noteWindowInteraction(in: window) }
                if !sawWindowInteraction, let window = event.window, isBrowserWindow(window) {
                    sawWindowInteraction = true
                    SupportSample.record(.firstWindowInteraction)
                }
                // The next interaction invalidates a cancelled press. AppKit
                // can pump the main queue while tracking the close button.
                SafariTabs.discardCloseSample()
                guard event.type == .leftMouseDown, let window = event.window, isBrowserWindow(window),
                      let button = window.standardWindowButton(.closeButton), button.isEnabled,
                      button.bounds.contains(button.convert(event.locationInWindow, from: nil)),
                      ProfileNetworkGuard.session?.keepsTabs == true else { return }
                SafariTabs.captureBeforeClose(window)
            }
            return event
        }
        _ = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            guard let closing = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                // Where it was, for the profile's next first window — closed by the user, or by a
                // stop or a quit before the seal.
                if isBrowserWindow(closing) { SavedWindowFrame.save(closing.frame, for: savedFrameSize) }
                guard !isClosingEveryWindow, isBrowserWindow(closing), !closingKeepsProfile.contains(closing) else { return }
                let others = NSApp.windows.filter { $0 !== closing && ($0.isVisible || $0.isMiniaturized) && isBrowserWindow($0) }
                if others.isEmpty {
                    // The last window's tabs are what the profile leaves open (`SafariTabs`).
                    SafariTabs.note(closing: closing, isLast: true)
                    log.notice("Safari's last window of this profile closed: the profile quits")
                    onLastWindowClosed?()
                } else {
                    // Its tabs are gone with it: the windows left are read without it.
                    SafariTabs.note(closing: closing)
                }
            }
        }
    }

    /// The profile's window size the frames of this run are saved under.
    private static var savedFrameSize: WindowSize?

    /// A browser window of Safari's: its controller is Safari's `BrowserWindowController` (ours,
    /// of the same name, lives in this module and is named with it).
    static func isBrowserWindow(_ window: NSWindow) -> Bool {
        guard let safariController = NSClassFromString("BrowserWindowController") else { return false }
        return window.windowController?.isKind(of: safariController) == true
    }

    /// Closes every browser window of Safari's as its close button does (`performClose:`): Safari
    /// keeps such a window's pages for reopening it, and the last one closing quits the process
    /// (`onLastWindowClosed`). What `ProfileCommand.closeWindows` asks; the self-test's way of
    /// ending a profile as a person does.
    static func performCloseEveryWindow() {
        for window in NSApp.windows where isBrowserWindow(window) && window.isVisible {
            window.performClose(nil)
        }
    }

    /// Closes every browser window of Safari's, as a quit or a stop does before the profile's data
    /// is sealed: the windows go when the user quits, rather than staying up through the seal.
    static func closeEveryWindow() {
        // Stopped with windows open: what the profile leaves open is all of them, read while they
        // are still there.
        SafariTabs.note(leaving: true)
        isClosingEveryWindow = true
        defer { isClosingEveryWindow = false }
        for window in NSApp.windows where isBrowserWindow(window) && window.isVisible {
            window.close()
        }
    }
}

/// The profile's history is the profile's encrypted library (`ProfileLibrary`), whatever window
/// the pages were in: what a page of Safari's chrome visits goes there too, as a tab of ours
/// records it — committed loads and same-document navigations, with their titles. Safari keeps its
/// own history besides, in the profile's home (sealed with it), for its own menus; the library is
/// what the Library window shows, what syncs and what an export carries.
@MainActor
enum HostedPageHistory {
    private static let followed = NSMapTable<WKWebView, Follower>.weakToStrongObjects()

    private final class Follower {
        var observations: [NSKeyValueObservation] = []
        var lastRecorded: URL?
    }

    /// Records `webView`'s visits from now on. Our own tabs record theirs themselves, and are left
    /// alone; so are pages that are not web addresses (Safari's start page, a file).
    static func follow(_ webView: WKWebView) {
        guard followed.object(forKey: webView) == nil else { return }
        let follower = Follower()
        // A visit is the committed page: its address is then the back-forward list's current item.
        // The address changes when a load starts — the list still holds the page before — and again
        // only when it changes after (a redirect, a same-document navigation): a load without either
        // was never recorded (the account switch check, run 677: none of 8 visits in the history).
        // So whatever follows a commit — the address, the title, the end of the load — tries again.
        let attempt: @MainActor (WKWebView) -> Void = { webView in
            guard let url = webView.url, isRecorded(webView, url),
                  webView.backForwardList.currentItem?.url == url, url != follower.lastRecorded else { return }
            SafariTabs.navigationCommitted(in: webView)
            follower.lastRecorded = url
            if webView.window?.isVisible == true { ProfileSessionHost.recordFirstPageCommit() }
            ProfileNetworkGuard.session?.library.recordVisit(url: url, title: webView.title)
        }
        follower.observations = [
            webView.observe(\.url, options: [.old, .new]) { webView, change in
                MainActor.assumeIsolated {
                    SafariTabs.navigationChanged(in: webView, from: change.oldValue ?? nil)
                    attempt(webView)
                    ProfileNetworkGuard.session?.requestTabSave()
                }
            },
            webView.observe(\.isLoading, options: [.new]) { webView, _ in
                MainActor.assumeIsolated { attempt(webView) }
            },
            webView.observe(\.title, options: [.new]) { webView, _ in
                MainActor.assumeIsolated {
                    attempt(webView)
                    guard let url = webView.url, isRecorded(webView, url) else { return }
                    ProfileNetworkGuard.session?.library.updateTitle(url: url, title: webView.title)
                }
            },
        ]
        followed.setObject(follower, forKey: webView)
    }

    private static func isRecorded(_ webView: WKWebView, _ url: URL) -> Bool {
        !(webView.navigationDelegate is BrowserTab) && ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }
}

/// Where a profile's first window opens: where the user last left a window of it, as Safari does —
/// kept in the profile's own defaults (in its home, sealed with it, beside Safari's own sidebar and
/// toolbar state). The profile's window size is used the first time, and again once it has been
/// changed in the editor: a frame is kept with the size it was saved under. Up to 1 November the
/// window size was put on every launch, over what the user had made of the window (the owner's
/// Mac, 31 October: moved and resized, it came back at the profile's size, centred).
enum SavedWindowFrame {
    static let frameKey = "PBProfileWindowFrame"
    static let sizeKey = "PBProfileWindowFrameSize"

    /// The window size a frame is kept with, as text: "none" for a profile without one.
    nonisolated static func marker(_ size: WindowSize?) -> String {
        guard let size else { return "none" }
        return "\(size.frame.width)x\(size.frame.height)"
    }

    /// The frame kept for `size`, or nil — none kept, or kept under another window size.
    static func read(for size: WindowSize?, in defaults: UserDefaults = .standard) -> NSRect? {
        guard defaults.string(forKey: sizeKey) == marker(size), let text = defaults.string(forKey: frameKey) else { return nil }
        let frame = NSRectFromString(text)
        return frame.width >= 200 && frame.height >= 150 ? frame : nil
    }

    static func save(_ frame: NSRect, for size: WindowSize?, in defaults: UserDefaults = .standard) {
        defaults.set(NSStringFromRect(frame), forKey: frameKey)
        defaults.set(marker(size), forKey: sizeKey)
    }

    /// `frame` on the screen whose visible area is `visible`: never larger than it (a page could
    /// measure that), moved in where it would hang outside.
    nonisolated static func fitted(_ frame: NSRect, in visible: NSRect) -> NSRect {
        let width = min(frame.width, visible.width), height = min(frame.height, visible.height)
        let x = min(max(frame.minX, visible.minX), visible.maxX - width)
        let y = min(max(frame.minY, visible.minY), visible.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }
}
