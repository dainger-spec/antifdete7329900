import AppKit
import BrowserCore
import ObjCExceptions
import WebKit

/// Typing into the address bar of a profile's window as a person types: one key press at a time,
/// each a key-down and a key-up sent to the window, as AppKit hands a key to a window
/// (`WindowProbeAction.typeInAddressBar`). What it says: what the field holds afterwards, every
/// Objective-C exception thrown while it typed — its name, its reason as the log has it, and the
/// frames of the throw — and how many of them came out of a key press or reached the run loop.
///
/// A customer's address bar, in Safari's window of a profile, put up "This Safari feature is not
/// available in a profile" at every key, so that nothing could be typed (0.1.17 or earlier,
/// macOS 26): an exception at every key press, which the run loop caught and the window then
/// announced. This is how the self-test (and `--address-bar-check`) types, so that it sees what
/// that customer saw, on each search engine a profile can have. Sent by the self-test only.
@MainActor
enum AddressBarTyping {
    struct Thrown: Codable, Equatable {
        var name: String
        var reason: String
        var frames: [String]
    }

    struct Report: Codable, Equatable {
        var typed = ""
        /// What the field's editor held once the typing was over.
        var field = ""
        /// Whether the window was the key window while it typed (a runner's process may not be the
        /// active app: the key presses are then sent to the window, which is where AppKit sends them).
        var windowWasKey = false
        /// Exceptions that came out of a key press (caught here, around the window's sendEvent:).
        var outOfKeyPresses = 0
        /// Exceptions the run loop caught while it typed (`ExceptionLog.reported`): a timer or a
        /// block the typing scheduled.
        var caughtByRunLoop = 0
        /// Every exception thrown while it typed, caught or not, by whomever.
        var thrown: [Thrown] = []
        /// Exceptions Safari's text callbacks raised that were caught where the text system called
        /// them, so that the key press went on (`SafariTypingGuard`).
        var caughtByTypingGuard = 0
        /// Notices the window put up while it typed (`SafariChrome.noticesPresented`).
        var notices = 0
        /// The windows that were up, other than before the typing, once it was over: Safari's
        /// completion list is one (whether the typing reached the completions at all).
        var windowsWhileTyping: [String] = []
        /// Safari's classes on the typing's way, by name (completions, cloud tabs, suggestions): what a
        /// stub would name.
        var completionClasses: [String] = []
        /// The search providers Safari's chrome has here, as they describe themselves.
        var providers = ""
        /// Accessibility reads made after each key press, as an app that watches every key through
        /// the accessibility API makes them (`AccessibilitySweep`), and those that raised: element's
        /// class, attribute, parameter — with a range inside the text.
        var accessibilityReads = 0
        var accessibilityExceptions: [String] = []
        /// The same, for a range past the text's end (a client that asked with a stale range).
        var accessibilityPastEndExceptions: [String] = []

        var json: String {
            guard let data = try? JSONEncoder().encode(self) else { return "{}" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// Text that starts with this is composed as an input method composes it instead (marked text,
    /// then the composed text inserted), in the field editor, rather than typed key by key.
    static let composedPrefix = "ime:"

    /// A selected Safari tab whose page is not exposed by the visible view hierarchy (0.1.31).
    /// Hold that state until WebKit has actually rendered each response from the local fixture.
    static func checkColdTab(in window: NSWindow, field: NSTextField, base: URL, waitForTimeout: Bool) async -> (Bool, String) {
        guard base.scheme == "http", base.host == "127.0.0.1" || base.host == "address.selftest.invalid",
              base.user == nil, base.password == nil else { return (false, "unexpected fixture address") }
        guard let page = SafariChromeHost.frontPage(in: window), let store = ProfileNetworkGuard.session?.dataStore,
              page.configuration.websiteDataStore === store else { return (false, "no visible profile page at startup") }
        func rendered(_ url: URL, in other: NSWindow? = nil, attempts: Int = 100) async -> Bool {
            for _ in 0..<attempts {
                let target: WKWebView? = if let other { SafariChromeHost.frontPage(in: other) } else { page }
                if let page = target, page.configuration.websiteDataStore === store,
                   page.url == url, page.title == "PB proxied " + url.path + (url.query.map { "?" + $0 } ?? ""),
                   let body = try? await page.evaluateJavaScript("document.body.innerText") as? String,
                   body.contains("PB-PROXY-OK") { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return false
        }
        guard await rendered(base.appendingPathComponent("lumen-cold-start")) else { return (false, "startup document missing") }
        guard hasSingleStartupTab(in: window, page: page) else {
            return (false, "startup must render in the original, selected Safari tab without a notice or extra window")
        }
        let disconnected = base.appendingPathComponent("lumen-startup-disconnect")
        let lateDisconnection = disconnected.appending(queryItems: [
            URLQueryItem(name: waitForTimeout ? "timeout" : "late", value: "1")
        ])
        let priorRetries = SafariTabs.startupTransportRetries
        guard let reconnecting = SafariChrome.openWindow(address: lateDisconnection),
              let reconnectingWindow = reconnecting.window else {
            return (false, "no Safari window for the interrupted startup connection")
        }
        reconnecting.showWindow(nil)
        let reconnected = await rendered(lateDisconnection, in: reconnectingWindow,
                                         attempts: waitForTimeout ? 780 : 170)
        reconnectingWindow.close()
        guard reconnected, SafariTabs.startupTransportRetries == priorRetries + 1 else {
            return (false, "startup did not render after exactly one transport retry (rendered \(reconnected), retries \(SafariTabs.startupTransportRetries - priorRetries))")
        }
        if waitForTimeout { return (true, "a startup request that never got response headers recovered after its deadline") }
        let unavailable = disconnected.appending(queryItems: [URLQueryItem(name: "stay", value: "1")])
        func retryButton(in window: NSWindow) -> NSButton? {
            func find(_ view: NSView) -> NSButton? {
                if let button = view as? NSButton, button.identifier?.rawValue == "LumenRetryPage" { return button }
                for child in view.subviews {
                    if let button = find(child) { return button }
                }
                return nil
            }
            return window.contentView.flatMap(find)
        }
        let retriesBeforeOutage = SafariTabs.startupTransportRetries
        guard let stayingOffline = SafariChrome.openWindow(address: unavailable),
              let offlineWindow = stayingOffline.window else {
            return (false, "no Safari window for the continued startup outage")
        }
        stayingOffline.showWindow(nil)
        // Focusing the window must not suppress a manual recovery action.
        SafariTabs.noteWindowInteraction(in: offlineWindow)
        for _ in 0..<40 {
            if SafariTabs.startupTransportRetries > retriesBeforeOutage { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        defer { if offlineWindow.isVisible { offlineWindow.close() } }
        func waitForRetry() async -> NSButton? {
            for _ in 0..<120 {
                if let button = retryButton(in: offlineWindow), button.window === offlineWindow { return button }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return nil
        }
        guard let outageRecovery = await waitForRetry() else {
            let active = SafariTabs.openingAddress(in: offlineWindow) != nil
            let loading = SafariChromeHost.frontPage(in: offlineWindow)?.isLoading == true
            return (false, "continued outage left no recovery action (opening=\(active), loading=\(loading))")
        }
        try? await Task.sleep(for: .seconds(2))
        guard SafariTabs.startupTransportRetries == retriesBeforeOutage + 1 else {
            return (false, "continued startup outage did not stop after one retry")
        }
        outageRecovery.performClick(nil)
        guard let nextRetry = await waitForRetry(), nextRetry !== outageRecovery,
              SafariTabs.startupTransportRetries == retriesBeforeOutage + 1 else {
            return (false, "a second outage lost the retry button or repeated the automatic request")
        }
        // A late failure cannot attach a stale action to a different page
        // opened via e.g. a bookmark, bypassing address-bar handling.
        let successor = base.appendingPathComponent("lumen-retry-successor")
        guard let offlinePage = SafariChromeHost.frontPage(in: offlineWindow) else {
            return (false, "no page for the superseded failure")
        }
        nextRetry.performClick(nil)
        let lost = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost,
                           userInfo: [NSURLErrorFailingURLErrorKey: unavailable])
        SafariPageRetry.failed(nil, on: offlinePage, error: lost)
        guard offlinePage.load(URLRequest(url: successor)) != nil, await rendered(successor, in: offlineWindow) else {
            return (false, "a new page did not supersede the failed request")
        }
        try? await Task.sleep(for: .milliseconds(600))
        guard retryButton(in: offlineWindow) == nil else {
            return (false, "obsolete retry offered on a different document")
        }
        offlineWindow.close()

        // Reproduce both conditions from the report. Hiding the page alone is insufficient:
        // a healthy native loadURL: can still start the request and mask a broken fallback.
        let selector = NSSelectorFromString("loadURL:")
        guard let tab = SafariTabs.tabs().first(where: { $0.window === window && $0.isSelected })?.item,
              let method = class_getInstanceMethod(Swift.type(of: tab), selector),
              method_getNumberOfArguments(method) == 3, let encoding = method_getTypeEncoding(method),
              String(cString: encoding).hasPrefix("v"),
              let addressType = method_copyArgumentType(method, 2) else { return (false, "no native tab loader for the fixture") }
        defer { free(addressType) }
        guard String(cString: addressType).hasPrefix("@") else { return (false, "incompatible native tab loader") }
        typealias Load = @convention(c) (NSObject, Selector, NSURL) -> Void
        let original = method_getImplementation(method)
        let native = unsafeBitCast(original, to: Load.self)
        let missingNavigation = base.appendingPathComponent("lumen-missing-navigation")
        let blocked = base.appendingPathComponent("lumen-retry-start")
        var allowRetry = false
        var blockedNativeLoads = 0
        var nativeReplays = 0
        weak var refusingNativeTab: NSObject?
        let ignoreFixture: @convention(block) (NSObject, NSURL) -> Void = { item, url in
            if url as URL == blocked && !allowRetry { blockedNativeLoads += 1; return }
            if item === refusingNativeTab, url.path == "/lumen-recovery-window" { return }
            if url as URL == missingNavigation { nativeReplays += 1; return }
            if url.host == base.host,
               item === tab || url.path?.hasPrefix("/lumen-restore-") == true
                || ["/lumen-delayed-start", "/lumen-replaced-empty-tab", "/lumen-replaced-startup-tab", "/lumen-replaced-busy-strip", "/lumen-edited-start"].contains(url.path ?? "") { return }
            native(item, selector, url)
        }
        let replacement = imp_implementationWithBlock(ignoreFixture)
        method_setImplementation(method, replacement)
        defer {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }
        let notices = SafariChrome.noticesPresented
        for search in [true, false] {
            if !search {
                // The next Return must recover even after the previous search has expired.
                try? await Task.sleep(for: .seconds(AddressBarCommit.freshness + 0.1))
            }
            let url = search ? base.appendingPathComponent("search").appending(queryItems: [.init(name: "q", value: "cold")])
                             : base.appendingPathComponent("lumen-cold-address")
            let text = search ? "cold" : url.absoluteString
            guard window.makeFirstResponder(field), let editor = AddressBarCommit.addressBarEditor(in: window) else {
                return (false, "no address field editor")
            }
            editor.string = text
            page.isHidden = true
            defer { page.isHidden = false }
            guard SafariChromeHost.frontPage(in: window) == nil else { return (false, "fixture still exposes a visible page") }
            AddressBarCommit.dispatchReturn(in: window, modifiers: [], providers: nil) {
                if search {
                    AddressBarCommit.confirmSearch(url, text: text, in: window)
                    // A view that reopens the previous document during a process swap must
                    // not be mistaken for having started the confirmed search.
                    _ = page.reload()
                    NSException(name: .invalidArgumentException, reason: "Controlled unavailable navigation", userInfo: nil).raise()
                } else {
                    // Safari may put the last committed address back into the editor after Return.
                    // This is a field update from the browser, without a second user edit.
                    editor.string = page.url?.absoluteString ?? ""
                }
            }
            guard await rendered(url), AddressBarCommit.current?.rescued == url else {
                return (false, "no recovered \(search ? "search" : "address") document")
            }
            page.isHidden = false
            guard SafariChromeHost.frontPage(in: window) === page, SafariChrome.noticesPresented == notices else {
                return (false, "navigation left the active tab or displayed a notice")
            }
        }
        // Use the same Safari selector seen in the customer stacks. It
        // declines the process swap while the original tab stays selected.
        let registerSwap = NSSelectorFromString("addNavigationNeedingNewProcess:")
        guard window.makeFirstResponder(field), let editor = AddressBarCommit.addressBarEditor(in: window),
              let navigationController = SafariTabs.navigationController(in: window),
              navigationController.responds(to: registerSwap) else { return (false, "missing Safari process-swap fixture") }
        editor.string = missingNavigation.absoluteString
        AddressBarCommit.dispatchReturn(in: window, modifiers: [], providers: nil) {
            _ = navigationController.perform(registerSwap, with: nil)
        }
        guard AddressBarCommit.current?.nativeNavigationRefused == true,
              await rendered(missingNavigation), nativeReplays == 0,
              SafariChrome.noticesPresented == notices else {
            return (false, "Safari process-swap refusal replayed the native load or did not recover")
        }
        let first = base.appendingPathComponent("lumen-restore-window")
        let next = base.appendingPathComponent("lumen-restore-tab")
        guard let controller = SafariChrome.openWindow(address: first), let other = controller.window else {
            return (false, "no second window for the restored pages")
        }
        controller.showWindow(nil)
        defer { other.close() }
        guard await rendered(first, in: other) else { return (false, "restored window did not render the first address") }
        guard await openWithStaleTabIndex(next, in: other), await rendered(next, in: other) else {
            return (false, "additional tab with a stale insertion index did not render its own address")
        }
        guard await rendered(missingNavigation), SafariChrome.noticesPresented == notices else {
            return (false, "opening the other window changed the original tab or displayed a notice")
        }
        window.makeKeyAndOrderFront(nil)
        guard window.makeFirstResponder(field), let editor = AddressBarCommit.addressBarEditor(in: window),
              SafariTabs.selectedItem(in: window) === tab else { return (false, "original tab lost its address editor") }
        let abandoned = base.appendingPathComponent("lumen-abandoned-address")
        editor.string = abandoned.absoluteString
        AddressBarCommit.dispatchReturn(in: window, modifiers: [], providers: nil) {
            NSException(name: .invalidArgumentException, reason: "Controlled interrupted navigation", userInfo: nil).raise()
        }
        guard let pending = AddressBarCommit.current,
              SafariTabs.send(["newTabAtEndFromFileMenu:", "newTabFromFileMenu:"], to: window) else {
            return (false, "could not switch away from a pending address")
        }
        try? await Task.sleep(for: .seconds(2.8))
        guard let selected = SafariTabs.selectedItem(in: window), selected !== tab, pending.rescued == nil,
              page.url == missingNavigation,
              SafariChromeHost.frontPage(in: window)?.url != abandoned, SafariChrome.noticesPresented == notices else {
            return (false, "a pending address survived switching tabs or raised a notice")
        }
        let slow = base.appendingPathComponent("lumen-delayed-start")
        let loadSelector = #selector(WKWebView.load(_:))
        guard let loadMethod = class_getInstanceMethod(WKWebView.self, loadSelector) else {
            return (false, "no web view loader for the delayed startup fixture")
        }
        typealias LoadRequest = @convention(c) (WKWebView, Selector, NSURLRequest) -> Unmanaged<WKNavigation>?
        let loadImplementation = method_getImplementation(loadMethod)
        let loadRequest = unsafeBitCast(loadImplementation, to: LoadRequest.self)
        let acceptAfter = ProcessInfo.processInfo.systemUptime + 2.6
        let recovered = base.appendingPathComponent("lumen-replaced-empty-tab")
        let multi = base.appendingPathComponent("lumen-replaced-busy-strip")
        let startupRetry = base.appendingPathComponent("lumen-replaced-startup-tab")
        weak var refusingView: WKWebView?
        let separate = base.appendingPathComponent("lumen-recovery-window")
        var refusedPages = Set<ObjectIdentifier>()
        let abandonedStart = base.appendingPathComponent("lumen-edited-start")
        let refusedStart = base.appendingPathComponent("lumen-refused-window")
        weak var stalledStartPage: WKWebView?
        var refusedStartViews = Set<ObjectIdentifier>()
        var startupRefused = Set<ObjectIdentifier>()
        var refused = 0
        var refusedWhileBusy = false
        var deferred = 0
        let delay: @convention(block) (WKWebView, NSURLRequest) -> Unmanaged<WKNavigation>? = { view, request in
            if request.url == blocked && !allowRetry { return nil }
            if request.url == recovered || request.url == multi, view === refusingView {
                refused += 1
                if request.url == multi, view.isLoading { refusedWhileBusy = true }
                return nil
            }
            if request.url == separate, view.window === other {
                refusedPages.insert(ObjectIdentifier(view))
                return nil
            }
            if request.url == abandonedStart { return nil }
            if request.url == refusedStart {
                let id = ObjectIdentifier(view)
                if refusedStartViews.count < 2 || refusedStartViews.contains(id) {
                    refusedStartViews.insert(id)
                    return nil
                }
            }
            if request.url == startupRetry {
                let candidate = ObjectIdentifier(view)
                if startupRefused.isEmpty || startupRefused.contains(candidate) {
                    stalledStartPage = view
                    startupRefused.insert(candidate)
                    return nil
                }
            }
            if request.url == slow, ProcessInfo.processInfo.systemUptime < acceptAfter {
                deferred += 1
                return nil
            }
            return loadRequest(view, loadSelector, request)
        }
        let delayedLoad = imp_implementationWithBlock(delay)
        method_setImplementation(loadMethod, delayedLoad)
        defer {
            method_setImplementation(loadMethod, loadImplementation)
            imp_removeBlock(delayedLoad)
        }
        guard let delayedController = SafariChrome.openWindow(address: nil), let delayedWindow = delayedController.window else {
            return (false, "no window for the delayed startup fixture")
        }
        defer { delayedWindow.close() }
        delayedWindow.orderOut(nil)
        SafariTabs.startWebPage(slow, in: delayedWindow)
        try? await Task.sleep(for: .milliseconds(300))
        guard deferred == 0 else { return (false, "the startup request ran before its Safari window was shown") }
        delayedController.showWindow(nil)
        func showsLoadingCover() -> Bool {
            SafariChromeHost.frontPage(in: delayedWindow)?.subviews.contains { $0 is SafariTabs.FirstPageDisplay } == true
        }
        for _ in 0..<20 {
            if showsLoadingCover() { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard showsLoadingCover() else { return (false, "the opening page showed without its loading cover") }
        guard await rendered(slow, in: delayedWindow), deferred > 0 else {
            return (false, "startup did not render after WebKit was initially unable to navigate")
        }
        for _ in 0..<30 {
            if !showsLoadingCover() { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !showsLoadingCover() else { return (false, "the loading cover stayed over the rendered page") }
        guard let emptyController = SafariChrome.openWindow(address: URL(string: "about:blank")),
              let empty = emptyController.window else { return (false, "no window for the unusable tab fixture") }
        defer { empty.close() }
        emptyController.showWindow(nil)
        empty.makeKeyAndOrderFront(nil)
        for _ in 0..<20 {
            refusingView = SafariTabs.openingPage(in: empty, tab: SafariTabs.selectedItem(in: empty))
            if refusingView != nil { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let originalTab = SafariTabs.selectedItem(in: empty), refusingView != nil else {
            return (false, "the unusable tab fixture has no profile page")
        }
        // Safari can expose the address in its chrome while WebKit still
        // shows a blank page. Simulate a reported URL without a history entry.
        guard let emptyPage = refusingView,
              showPendingAddress(recovered, on: emptyPage, in: empty) else {
            return (false, "the unusable tab fixture did not report its uncommitted address")
        }
        guard await rendered(recovered, in: empty), refused > 0,
              SafariTabs.selectedItem(in: empty) !== originalTab, SafariChrome.noticesPresented == notices else {
            return (false, "a new profile tab did not recover the address from the unusable tab")
        }
        other.makeKeyAndOrderFront(nil)
        guard let oldPage = SafariChromeHost.frontPage(in: other), oldPage.url == next,
              let oldTab = SafariTabs.selectedItem(in: other) else { return (false, "missing original restored tab") }
        refusingView = oldPage
        let before = refused
        guard showPendingAddress(multi, on: oldPage, in: other, afterReturn: true) else {
            return (false, "Safari reporting an address after Return was mistaken for a load")
        }
        // Reproduce the 0.1.46 early exit. The old document still reports
        // loading while every attempt to start the new request is refused.
        // Keep a real image request pending. Forcing isLoading on a completed
        // document also changes LinkPresentation, which can fetch the old URL
        // in an independent view just to extract metadata.
        guard oldPage.isLoading, oldPage.url == next else { return (false, "the previous document was not busy") }
        let didRender = await rendered(multi, in: other, attempts: 145)
        guard refusedWhileBusy, didRender, refused > before,
              SafariTabs.selectedItem(in: other) !== oldTab, oldPage.backForwardList.currentItem?.url == next,
              SafariTabs.tabs().contains(where: { $0.window === other && $0.url == first }),
              SafariChrome.noticesPresented == notices else {
            let intent = AddressBarCommit.current
            return (false, "multi-tab recovery failed (started=\(intent?.navigationStarted == true), edited=\(intent?.editedAfterSubmit == true), rescued=\(intent?.rescued == multi), refusals=\(refused - before), switched=\(SafariTabs.selectedItem(in: other) !== oldTab), notices=\(SafariChrome.noticesPresented - notices))")
        }
        // Refuse the original tab's native navigation and both web views' direct
        // loads. Only the replacement tab's native load can reach the server.
        guard let keptPage = SafariChromeHost.frontPage(in: other) else { return (false, "missing recovered page") }
        refusingNativeTab = SafariTabs.selectedItem(in: other)
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        other.makeKeyAndOrderFront(nil)
        guard let addressField = WindowProbe.addressField(in: other), other.makeFirstResponder(addressField),
              let editor = AddressBarCommit.addressBarEditor(in: other) else {
            return (false, "no address editor for same-window recovery")
        }
        editor.string = separate.absoluteString
        AddressBarCommit.dispatchReturn(in: other, modifiers: [], providers: nil) {
            // Safari clears the field without starting a navigation.
            editor.string = ""
        }
        let recoveredInPlace = await rendered(separate, in: other, attempts: 180)
        guard recoveredInPlace, refusedPages.count == 2,
              !NSApp.windows.contains(where: { !existing.contains(ObjectIdentifier($0)) && SafariChromeHost.isBrowserWindow($0) }),
              keptPage.backForwardList.currentItem?.url == multi, SafariChrome.noticesPresented == notices else {
            return (false, "same-window address recovery failed (rendered=\(recoveredInPlace), refused pages=\(refusedPages.count), original retained=\(keptPage.backForwardList.currentItem?.url == multi), notices=\(SafariChrome.noticesPresented - notices))")
        }
        guard let editing = SafariChrome.openWindow(address: abandonedStart), let editingWindow = editing.window else {
            return (false, "missing startup edit window")
        }
        defer { editingWindow.close() }
        editing.showWindow(nil)
        editingWindow.makeKeyAndOrderFront(nil)
        guard let field = WindowProbe.addressField(in: editingWindow), editingWindow.makeFirstResponder(field),
              let editingTab = SafariTabs.selectedItem(in: editingWindow),
              let input = AddressBarCommit.addressBarEditor(in: editingWindow) else {
            return (false, "missing startup editor")
        }
        input.string = "new"
        for event in keyEvents("z", in: editingWindow) { editingWindow.sendEvent(event) }
        guard input.string.contains("z") else { return (false, "startup edit was not delivered") }

        let loading = #selector(getter: WKWebView.isLoading)
        guard let getter = class_getInstanceMethod(Swift.type(of: oldPage), loading) else {
            return (false, "missing WebKit loading getter")
        }
        typealias IsLoading = @convention(c) (WKWebView, Selector) -> Bool
        let saved = method_getImplementation(getter)
        let originalLoading = unsafeBitCast(saved, to: IsLoading.self)
        let busyStart: @convention(block) (WKWebView) -> Bool = { view in
            view === stalledStartPage || originalLoading(view, loading)
        }
        let startupOverride = imp_implementationWithBlock(busyStart)
        method_setImplementation(getter, startupOverride)
        defer {
            method_setImplementation(getter, saved)
            imp_removeBlock(startupOverride)
        }
        guard let startupController = SafariChrome.openWindow(address: startupRetry),
              let startupWindow = startupController.window else { return (false, "no window for the startup retry fixture") }
        defer { startupWindow.close() }
        startupController.showWindow(nil)
        guard await rendered(startupRetry, in: startupWindow, attempts: 150), !startupRefused.isEmpty,
              SafariChrome.noticesPresented == notices else { return (false, "startup did not recover in a new profile tab") }
        guard SafariTabs.selectedItem(in: editingWindow) === editingTab else {
            return (false, "startup replaced the tab after a newer edit")
        }
        guard let broken = SafariChrome.openWindow(address: refusedStart), let brokenWindow = broken.window else {
            return (false, "missing startup refusal window")
        }
        defer { brokenWindow.close() }
        broken.showWindow(nil)
        let beforeRetry = Set(NSApp.windows.map(ObjectIdentifier.init))
        guard await rendered(refusedStart, in: brokenWindow, attempts: 200), refusedStartViews.count == 2,
              !NSApp.windows.contains(where: { !beforeRetry.contains(ObjectIdentifier($0)) && SafariChromeHost.isBrowserWindow($0) }),
              SafariChrome.noticesPresented == notices else {
            return (false, "startup recovery did not render in the same window")
        }
        guard let retryController = SafariChrome.openWindow(address: blocked), let retryWindow = retryController.window else {
            return (false, "missing recovery window")
        }
        defer { retryWindow.close() }
        retryController.showWindow(nil)
        let originalWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        for _ in 0..<200 {
            if retryButton(in: retryWindow) != nil { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let button = retryButton(in: retryWindow), !button.isHiddenOrHasHiddenAncestor,
              button.window === retryWindow, button.isEnabled, blockedNativeLoads == 1,
              let retryTab = SafariTabs.selectedItem(in: retryWindow), retryWindow.attachedSheet == nil else {
            return (false, "native acceptance without navigation left no usable retry")
        }
        allowRetry = true
        button.performClick(nil)
        guard await rendered(blocked, in: retryWindow), SafariTabs.selectedItem(in: retryWindow) === retryTab,
              retryButton(in: retryWindow) == nil, SafariChrome.noticesPresented == notices,
              !NSApp.windows.contains(where: { !originalWindows.contains(ObjectIdentifier($0)) && SafariChromeHost.isBrowserWindow($0) }) else {
            return (false, "manual retry failed to render in the same profile tab")
        }
        return (true, "startup and address recovery stayed in the same window. New edits and existing pages survived")
    }

    static func hasSingleStartupTab(in window: NSWindow, page: WKWebView) -> Bool {
        startupTabIssue(in: window, page: page) == nil
    }

    static func startupTabIssue(in window: NSWindow, page: WKWebView) -> String? {
        let visible = NSApp.windows.filter { ($0.isVisible || $0.isMiniaturized) && SafariChromeHost.isBrowserWindow($0) }
        guard visible.count == 1, visible.first === window else { return "native windows=\(visible.count)" }
        guard page.window === window else { return "page detached" }
        guard window.attachedSheet == nil, NSApp.modalWindow == nil else { return "modal window" }
        guard SafariChrome.noticesPresented == 0 else { return "prior notice" }
        guard let item = SafariTabs.selectedItem(in: window) as? NSTabViewItem else { return "no selected item" }
        guard let strip = item.tabView else { return "no tab view" }
        guard strip.window === window else { return "tab view detached" }
        guard strip.numberOfTabViewItems == 1 else { return "tabs=\(strip.numberOfTabViewItems)" }
        guard strip.selectedTabViewItem === item else { return "selection mismatch" }
        guard let selected = SafariTabs.webView(of: item) else { return "selected item has no web view" }
        guard selected === page else { return "selected and visible pages differ" }
        return nil
    }

    private static func showPendingAddress(_ address: URL, on page: WKWebView, in window: NSWindow,
                                           afterReturn: Bool = false) -> Bool {
        if afterReturn { AddressBarCommit.confirmSearch(address, text: "multiple tabs", in: window) }
        let selector = #selector(getter: WKWebView.url)
        guard let method = class_getInstanceMethod(Swift.type(of: page), selector) else { return false }
        typealias ReadURL = @convention(c) (WKWebView, Selector) -> Unmanaged<NSURL>?
        let implementation = method_getImplementation(method)
        let original = unsafeBitCast(implementation, to: ReadURL.self)
        let pending = address as NSURL
        let read: @convention(block) (WKWebView) -> Unmanaged<NSURL>? = { view in
            view === page ? Unmanaged.passUnretained(pending) : original(view, selector)
        }
        let replacement = imp_implementationWithBlock(read)
        if afterReturn { page.willChangeValue(forKey: "URL") }
        method_setImplementation(method, replacement)
        defer {
            method_setImplementation(method, implementation)
            imp_removeBlock(replacement)
        }
        if afterReturn {
            page.didChangeValue(forKey: "URL")
            return page.url == address && AddressBarCommit.current?.navigationStarted == false
        }
        AddressBarCommit.confirmSearch(address, text: "replacement fixture", in: window)
        guard let intent = AddressBarCommit.current else { return false }
        return intent.pageURL == address && intent.initialItem.map { !OpenTabs.isRestorable($0.url) } ?? true
    }

    /// Supply an index left over from a tab that is no longer in the controller's list.
    private static func openWithStaleTabIndex(_ address: URL, in window: NSWindow) async -> Bool {
        let selector = #selector(NSTabViewController.insertTabViewItem(_:at:))
        guard let owner = NSClassFromString("BrowserWindowTabViewController") as? NSTabViewController.Type,
              let method = class_getInstanceMethod(owner, selector) else { return false }
        typealias Insert = @convention(c) (NSTabViewController, Selector, NSTabViewItem, Int) -> Void
        let implementation = method_getImplementation(method)
        let native = unsafeBitCast(implementation, to: Insert.self)
        var suppliedStaleIndex = false
        let inject: @convention(block) (NSTabViewController, NSTabViewItem, Int) -> Void = { controller, item, index in
            let shouldInject = !suppliedStaleIndex && controller.viewIfLoaded?.window === window
            if shouldInject { suppliedStaleIndex = true }
            native(controller, selector, item, shouldInject ? NSNotFound : index)
        }
        let replacement = imp_implementationWithBlock(inject)
        method_setImplementation(method, replacement)
        defer {
            method_setImplementation(method, implementation)
            imp_removeBlock(replacement)
        }
        return await SafariTabs.openTab(address, in: window) && suppliedStaleIndex
    }

    /// Exercise the fallback in a real profile even on a Mac where Safari's search service works.
    static func checkRecovery(in window: NSWindow, field: NSTextField) async -> (Bool, String) {
        guard let page = SafariChromeHost.frontPage(in: window) else { return (false, "no page") }
        let (clicked, clickDetail) = await clickWebSearch("lumenaqa", in: window, field: field)
        let (earlyClick, earlyDetail) = await clickWebSearch("lumenearlyqa", in: window, field: field, interruptNativeClick: true)
        let fixture = URL(string: "http://recovery.selftest.invalid/")!
        page.loadHTMLString("<title>Pending image</title><img src='/pb-geo.json?delay=12'>", baseURL: fixture)
        for _ in 0..<100 {
            if page.title == "Pending image", page.isLoading { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard page.title == "Pending image", page.isLoading else { return (false, "the earlier page was not loading") }

        func failedReturn(_ path: String, stopLoading: Bool = false) -> Bool {
            window.makeFirstResponder(field)
            guard let editor = AddressBarCommit.addressBarEditor(in: window) else { return false }
            editor.string = fixture.appendingPathComponent(path).absoluteString
            let before = AddressBarCommit.returns
            let escaped = PBCatchException {
                AddressBarCommit.dispatchReturn(in: window, modifiers: [], providers: SafariChrome.searchProviders) {
                    if stopLoading { page.stopLoading() }
                    NSException(name: NSExceptionName("PBAddressBarCheck"), reason: "Controlled search failure", userInfo: nil).raise()
                }
            }
            return escaped == nil && AddressBarCommit.returns == before + 1
        }
        let notices = SafariChrome.noticesPresented
        let before = AddressBarCommit.rescues.count
        guard failedReturn("after-stop", stopLoading: true) else { return (false, "first Return was not caught") }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let first = SafariChromeHost.frontPage(in: window)?.url?.lastPathComponent ?? ""
        guard failedReturn("superseded"), failedReturn("latest") else { return (false, "successive Returns were not caught") }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let last = SafariChromeHost.frontPage(in: window)?.url?.lastPathComponent ?? ""
        let rescues = AddressBarCommit.rescues.dropFirst(before)
        let query = "lumen confirmed search"
        guard let results = WebAddress.searchURL(for: query, engine: .google) else { return (false, "no search URL") }
        window.makeFirstResponder(nil)
        AddressBarCommit.confirmSearch(results, text: query, in: window)
        try? await Task.sleep(nanoseconds: 3_500_000_000)
        let silent = SafariChromeHost.frontPage(in: window)?.url == results && AddressBarCommit.current?.rescued == results
        let methods = AddressBarCommit.searchMethods(of: ChangedSearchController.self)
        let compatibility = Dictionary(uniqueKeysWithValues: methods.map { (NSStringFromSelector(method_getName($0.0)), $0.1) })
        let earlier = compatibility["_performWebSearchWithSearchString:windowPolicy:richSearchSuggestionEntityIDURLParameter:"]
        let later = compatibility["_searchWebForString:withWindowPolicy:richSearchSuggestionEntityIDURLParameter:"]
        let compatible = compatibility.count == 2 && earlier == .void && (later == .boolean || later == .char)
        let provider = await checkUnavailableSearch(in: window, field: field, providers: nil, words: "lumen missing provider")
        let template = await checkUnavailableSearch(in: window, field: field, providers: NSObject(), words: "lumen missing template")
        let edited = await checkEditAfterSubmit(in: window, field: field)
        let attached = await checkLatePage(configuration: page.configuration, url: fixture.appendingPathComponent("late-page"))
        let address = await checkDroppedAddress("http://address.selftest.invalid/from-field?q=test",
            expected: URL(string: "http://address.selftest.invalid/from-field?q=test")!, title: "PB proxied /from-field?q=test", in: window, field: field)
        let domain = await checkDroppedAddress("example.com", expected: URL(string: "https://example.com/")!, in: window, field: field)
        let focus = checkTypingNotice(in: window, field: field)
        let passed = address && domain && focus && clicked && earlyClick && silent && compatible && provider && template && edited && attached && first == "after-stop" && last == "latest" && rescues.count == 2
            && !rescues.contains { $0.hasSuffix("/superseded") } && SafariChrome.noticesPresented == notices
        return (passed, "dropped address loaded through proxy: \(address); dropped bare domain opened as HTTPS: \(domain); typing notice check: \(focus); click: \(clickDetail); interrupted native click: \(earlyDetail); silent search recovered: \(silent); inherited search signature: \(compatible); search without provider: \(provider); search without template: \(template); newer edit preserved: \(edited); late tab: \(attached); after stopping the earlier load: \(first); after two Returns: \(last); rescues: \(rescues.joined(separator: ", "))")
    }

    /// Safari accepts Return without loading anything. The page served by the test proxy must
    /// actually appear, including the original path and query.
    private static func checkDroppedAddress(_ input: String, expected: URL, title: String? = nil, in window: NSWindow, field: NSTextField) async -> Bool {
        guard window.makeFirstResponder(field), let editor = AddressBarCommit.addressBarEditor(in: window) else { return false }
        editor.string = input
        let before = AddressBarCommit.rescues.count
        AddressBarCommit.dispatchReturn(in: window, modifiers: [], providers: SafariChrome.searchProviders) {}
        for _ in 0..<120 {
            if let page = SafariChromeHost.frontPage(in: window), page.url == expected, title == nil || page.title == title {
                return WebAddress.isSameDocument(AddressBarCommit.current?.rescued, expected) && AddressBarCommit.rescues.count == before + 1
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    private class OlderSearchController: NSObject {
        @objc(_performWebSearchWithSearchString:windowPolicy:richSearchSuggestionEntityIDURLParameter:)
        func performSearch(_ query: NSString, policy: Int, detail: NSObject?) {}

        @objc(_searchWebForString:withWindowPolicy:richSearchSuggestionEntityIDURLParameter:)
        func search(_ query: NSString, policy: Int, detail: NSObject?) -> Bool { true }
    }

    private final class ChangedSearchController: OlderSearchController {
        @objc(_searchWebForString:withWindowPolicy:punchoutDetails:)
        func searchVariant(_ query: NSString, policy: Double, detail: NSObject?) {}
    }

    /// Safari declined the key before it could construct a search or tell its window controller.
    private static func checkUnavailableSearch(in window: NSWindow, field: NSTextField, providers: NSObject?, words: String) async -> Bool {
        guard window.makeFirstResponder(field), let editor = AddressBarCommit.addressBarEditor(in: window),
              let expected = WebAddress.searchURL(for: words, engine: .google) else { return false }
        let before = AddressBarCommit.rescues.count
        editor.string = words
        AddressBarCommit.dispatchReturn(in: window, modifiers: [], providers: providers) {}
        for _ in 0..<90 {
            if SafariChromeHost.frontPage(in: window)?.url == expected {
                return AddressBarCommit.current?.rescued == expected && AddressBarCommit.rescues.count == before + 1
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let intent = AddressBarCommit.current
        let detail = "missing provider check: editor still has the query=\(AddressBarCommit.addressBarEditor(in: window)?.string == words), "
            + "original tab=\(intent?.page === SafariChromeHost.frontPage(in: window)), "
            + "navigation observed=\(intent?.navigationStarted == true), recovery=\(intent?.rescued != nil), "
            + "unavailable=\(intent?.unavailableSearchComponent ?? "none")"
        FileHandle.standardError.write(Data((detail + "\n").utf8))
        return false
    }

    /// Begin editing again while the previous search is waiting for its fallback.
    private static func checkEditAfterSubmit(in window: NSWindow, field: NSTextField) async -> Bool {
        guard window.makeFirstResponder(field), let editor = AddressBarCommit.addressBarEditor(in: window) else { return false }
        editor.string = "change this search"
        AddressBarCommit.dispatchReturn(in: window, modifiers: [], providers: nil) {}
        guard let pending = AddressBarCommit.current else { return false }
        for event in keyEvents("z", in: window) { window.sendEvent(event) }
        try? await Task.sleep(nanoseconds: 2_900_000_000)
        return pending.editedAfterSubmit && pending.rescued == nil
    }

    /// The recovery sees the search window first and its web view one layout later.
    private static func checkLatePage(configuration: WKWebViewConfiguration, url: URL) async -> Bool {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        let page = WKWebView(frame: .zero, configuration: configuration)
        let notices = SafariChrome.noticesPresented
        AddressBarCommit.confirmSearch(url, text: "late page", in: window)
        let event = ExceptionLog.EventContext(type: .keyDown, window: window, responder: nil)
        let exception = NSException(name: .init("PBAddressBarCheck"), reason: "Controlled search failure", userInfo: nil)
        ExceptionLog.onCaughtInRunLoop?(exception, event)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        window.contentView = page
        for _ in 0..<40 {
            if page.url == url { return SafariChrome.noticesPresented == notices }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    /// AppKit reports a typing failure and the field loses focus before Lumen decides whether
    /// to put up the generic notice. An unrelated click must still produce its normal message.
    private static func checkTypingNotice(in window: NSWindow, field: NSTextField) -> Bool {
        guard let handle = ExceptionLog.onCaughtInRunLoop, window.makeFirstResponder(field),
              let editor = AddressBarCommit.addressBarEditor(in: window) else { return false }
        let original = SafariChrome.presentNotice
        var notices: [String] = []
        SafariChrome.presentNotice = { title, text in notices.append(title + " " + text) }
        defer { SafariChrome.presentNotice = original }
        let key = ExceptionLog.EventContext(type: .keyDown, window: window, responder: editor)
        window.makeFirstResponder(nil)
        let exception = NSException(name: .init("PBAddressBarCheck"), reason: "Controlled typing failure", userInfo: nil)
        handle(exception, key)
        let typingWasQuiet = notices.isEmpty
        let click = ExceptionLog.EventContext(type: .leftMouseDown, window: window, responder: window.firstResponder)
        handle(exception, click)
        return typingWasQuiet && notices == [L("safari.unavailable.title") + " " + L("safari.unavailable.action")]
    }

    private static func clickWebSearch(_ query: String, in window: NSWindow, field: NSTextField, interruptNativeClick: Bool = false) async -> (Bool, String) {
        let notices = SafariChrome.noticesPresented
        let typing = await type(query, into: field, in: window, leaveText: true)
        guard typing.field == query else { return (false, "field after typing: " + typing.field) }
        func label(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) == query { return field }
            return view.subviews.lazy.compactMap { label(in: $0) }.first
        }
        func searchRow() -> (NSWindow, NSTextField)? {
            for popup in NSApp.windows where popup.isVisible && String(describing: Swift.type(of: popup)).contains("CompletionListWindow") {
                if let content = popup.contentView, let row = label(in: content) { return (popup, row) }
            }
            return nil
        }
        var row = searchRow()
        for _ in 0..<30 where row == nil {
            try? await Task.sleep(nanoseconds: 100_000_000)
            row = searchRow()
        }
        guard let (popup, label) = row else { return (false, "no completion row matching the typed query") }
        let point = label.convert(NSPoint(x: label.bounds.midX, y: label.bounds.midY), to: nil)
        func post(_ kind: NSEvent.EventType, at location: NSPoint, time: TimeInterval) -> Bool {
            guard let event = NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [], timestamp: time,
                windowNumber: popup.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseUp ? 0 : 1) else { return false }
            NSApp.postEvent(event, atStart: false)
            return true
        }
        let searches = AddressBarCommit.searchesDone
        if interruptNativeClick {
            // Releasing outside must cancel the press. The same popup should still accept a fresh click.
            let outside = NSPoint(x: -12, y: -12)
            let start = ProcessInfo.processInfo.systemUptime
            guard post(.leftMouseDown, at: point, time: start), post(.leftMouseDragged, at: outside, time: start + 0.001),
                  post(.leftMouseUp, at: outside, time: start + 0.002) else { return (false, "no drag events") }
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard popup.isVisible, AddressBarCommit.searchesDone == searches, SafariChrome.noticesPresented == notices else {
                return (false, "releasing outside the search row did not cancel the click")
            }
        }
        let down = ProcessInfo.processInfo.systemUptime
        let up = down + 0.001
        var faults = 0
        // Interrupt just this test gesture at the popup window, before Safari can interpret it.
        // Going through reportException uses the same path to the sheet as a native failure.
        let selector = #selector(NSWindow.sendEvent(_:))
        let cls: AnyClass = Swift.type(of: popup)
        guard let method = class_getInstanceMethod(cls, selector) else { return (false, "no window event handler") }
        let previous = method_getImplementation(method)
        var replacement: IMP?
        if interruptNativeClick {
            typealias Send = @convention(c) (NSWindow, Selector, NSEvent) -> Void
            let send = unsafeBitCast(previous, to: Send.self)
            let block: @convention(block) (NSWindow, NSEvent) -> Void = { target, event in
                if target === popup && event.type == .leftMouseDown && abs(event.timestamp - down) < 0.000_001 {
                    faults += 1
                    NSApp.reportException(NSException(name: .init("PBAddressBarCheck"), reason: "Controlled failure before the native search action", userInfo: nil))
                    return
                }
                if target === popup && event.type == .leftMouseUp && abs(event.timestamp - up) < 0.000_001 { return }
                send(target, selector, event)
            }
            let installed = imp_implementationWithBlock(block)
            class_replaceMethod(cls, selector, installed, method_getTypeEncoding(method))
            replacement = installed
        }
        defer {
            if let replacement {
                class_replaceMethod(cls, selector, previous, method_getTypeEncoding(method))
                imp_removeBlock(replacement)
            }
        }
        guard post(.leftMouseDown, at: point, time: down), post(.leftMouseUp, at: point, time: up) else { return (false, "no mouse event") }
        for _ in 0..<60 {
            if !popup.isVisible, let page = SafariChromeHost.frontPage(in: window), !page.isLoading, let url = page.url,
               AddressBarIntent.isResultsHost(url.host ?? "", of: .google),
               URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "q", value: query)) == true,
               AddressBarCommit.current?.confirmedSearch == url,
               AddressBarCommit.searchesDone == searches + 1, SafariChrome.noticesPresented == notices, faults == 0 {
                return (true, interruptNativeClick ? "drag cancelled, chosen query opened once before the native failure" : "the chosen query opened once")
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let sheet = window.attachedSheet ?? NSApp.windows.first { $0.sheetParent != nil }
        func containsText(_ view: NSView, _ text: String) -> Bool {
            (view as? NSTextField)?.stringValue == text || view.subviews.contains { containsText($0, text) }
        }
        let exact = sheet?.contentView.map { containsText($0, L("safari.unavailable.title")) && containsText($0, L("safari.unavailable.action")) } ?? false
        if exact, let sheet { sheet.sheetParent?.endSheet(sheet) }
        let detail = "clicked query did not finish; native failures reached: \(faults), screenshot notice: \(exact), notices: \(SafariChrome.noticesPresented - notices)"
        FileHandle.standardError.write(Data((detail + "\n").utf8))
        return (false, detail)
    }

    /// `leaveText`: the field is left editing with what was typed in it (a Return comes next).
    static func type(_ given: String, into field: NSTextField, in window: NSWindow, leaveText: Bool = false) async -> Report {
        var report = Report()
        let composing = given.hasPrefix(composedPrefix)
        let text = composing ? String(given.dropFirst(composedPrefix.count)) : given
        report.typed = text
        window.makeFirstResponder(field)
        if let editor = field.currentEditor() as? NSTextView {
            editor.selectAll(nil)
        }
        var thrown: [Thrown] = []
        let previous = ExceptionLog.onThrown
        ExceptionLog.onThrown = { name, reason, frames in
            previous?(name, reason, frames)
            thrown.append(Thrown(name: name, reason: reason, frames: Array(frames.prefix(40))))
        }
        let reportedBefore = ExceptionLog.reported
        let noticesBefore = SafariChrome.noticesPresented
        let guardBefore = SafariTypingGuard.caught
        report.windowWasKey = window.isKeyWindow
        let windowsBefore = Set(NSApp.windows.filter(\.isVisible).map { ObjectIdentifier($0) })
        if composing, let editor = field.currentEditor() as? NSTextView {
            // As an input method composes: the marked text grows a character at a time, then the
            // whole is inserted in its place.
            var marked = ""
            for character in text {
                marked.append(character)
                let current = marked
                let caught = PBCatchException {
                    editor.setMarkedText(current, selectedRange: NSRange(location: (current as NSString).length, length: 0),
                                         replacementRange: NSRange(location: NSNotFound, length: 0))
                }
                if caught != nil { report.outOfKeyPresses += 1 }
                try? await Task.sleep(nanoseconds: 180_000_000)
                sweep(field, in: window, into: &report)
            }
            let caught = PBCatchException { editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
            if caught != nil { report.outOfKeyPresses += 1 }
        }
        for character in text where !composing {
            for event in keyEvents(character, in: window) {
                let caught = PBCatchException { window.sendEvent(event) }
                if caught != nil { report.outOfKeyPresses += 1 }
            }
            // As a person types: what a key press schedules (the completions) runs before the next.
            try? await Task.sleep(nanoseconds: 180_000_000)
            sweep(field, in: window, into: &report)
        }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        for shown in NSApp.windows where shown.isVisible && !windowsBefore.contains(ObjectIdentifier(shown)) {
            var name = String(describing: Swift.type(of: shown))
            if let content = shown.contentViewController { name += " " + String(describing: Swift.type(of: content)) }
            report.windowsWhileTyping.append(name)
        }
        ExceptionLog.onThrown = previous
        report.thrown = thrown
        report.caughtByRunLoop = ExceptionLog.reported - reportedBefore
        report.notices = SafariChrome.noticesPresented - noticesBefore
        report.field = (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
        report.providers = SafariChrome.searchProvidersDescription()
        let words = ["Completion", "CloudTab", "SharedWithYou", "TopHit", "Suggestion", "UnifiedField"]
        report.completionClasses = Array(SafariTypingGuard.classesOfSafarisImages()
            .filter { name in words.contains { name.contains($0) } }.sorted().prefix(300))
        report.caughtByTypingGuard = SafariTypingGuard.caught - guardBefore
        // The field left as it was found: empty, and not editing.
        if !leaveText {
            _ = PBCatchException {
                (field.currentEditor() as? NSTextView)?.string = ""
                window.makeFirstResponder(nil)
            }
        }
        return report
    }

    // MARK: Return

    /// What a Return in the address bar did (`enter`).
    struct Entered: Codable, Equatable {
        var typing = Report()
        var firstCompletion = false
        /// What the field held when Return was pressed: after the Down arrow, the row chosen.
        var fieldAtReturn = ""
        var pageBefore = ""
        var pageAfter = ""
        /// Every address the window's front page took after Return, in order.
        var pagesSeen: [String] = []
        /// Another page came in front (a tab switched to, a new web view).
        var frontPageChanged = false
        var tabsBefore = 0
        var tabsAfter = 0
        /// Exceptions out of the Down arrow's and the Return's key events, caught here.
        var outOfKeyPresses = 0
        var thrown: [Thrown] = []
        var caughtByTypingGuard = 0
        var caughtByRunLoop = 0
        var notices = 0
        /// The Return was taken for the address bar's (`AddressBarCommit`).
        var returnSeen = false
        /// Where Safari's code threw after Return, and what this process loaded itself.
        var thrownAfterReturn: [String] = []
        var rescues: [String] = []
        /// The frames that started the page Return loaded: Safari's commit path, by name.
        var navigationFrames: [String] = []
        /// The commit's methods guarded in this Safari (`SafariTypingGuard.commitMethods`).
        var commitMethods: [String] = []
        /// The search went to the profile's engine by the profile's process, Safari's having another.
        var searchedWithProfilesEngine = false

        var json: String {
            guard let data = try? JSONEncoder().encode(self) else { return "{}" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private final class Pages {
        var seen: [String] = []
        func add(_ page: WKWebView?) {
            let address = page?.url?.absoluteString ?? "none"
            if seen.last != address { seen.append(address) }
        }
    }

    /// Types `given` as `type` does, then — with `firstCompletion`, after the Down arrow — presses
    /// Return, a key-down and a key-up sent to the window as AppKit sends a key, and watches the
    /// window's front tab for four seconds.
    static func enter(_ given: String, firstCompletion: Bool, into field: NSTextField, in window: NSWindow) async -> Entered {
        var entered = Entered()
        entered.firstCompletion = firstCompletion
        let pageBefore = SafariChromeHost.frontPage(in: window)
        entered.pageBefore = pageBefore?.url?.absoluteString ?? ""
        entered.tabsBefore = SafariTabs.tabs().filter { $0.window === window }.count
        entered.typing = await type(given, into: field, in: window, leaveText: true)
        var thrown: [Thrown] = []
        let previous = ExceptionLog.onThrown
        ExceptionLog.onThrown = { name, reason, frames in
            previous?(name, reason, frames)
            thrown.append(Thrown(name: name, reason: reason, frames: Array(frames.prefix(40))))
        }
        let reportedBefore = ExceptionLog.reported
        let noticesBefore = SafariChrome.noticesPresented
        let guardBefore = SafariTypingGuard.caught
        let returnsBefore = AddressBarCommit.returns
        let rescuesBefore = AddressBarCommit.rescues.count
        let thrownBefore = AddressBarCommit.thrownAfterReturn.count
        let searchesBefore = AddressBarCommit.searchesDone
        if firstCompletion {
            for event in keyEvents(code: 125, characters: "\u{F701}", modifiers: [.numericPad, .function], in: window) {
                if PBCatchException({ window.sendEvent(event) }) != nil { entered.outOfKeyPresses += 1 }
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        entered.fieldAtReturn = (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
        let pages = Pages()
        var observations: [NSKeyValueObservation] = []
        if let pageBefore {
            observations.append(pageBefore.observe(\.url, options: [.new]) { page, _ in pages.add(page) })
        }
        for event in keyEvents(code: 36, characters: "\r", modifiers: [], in: window) {
            if PBCatchException({ window.sendEvent(event) }) != nil { entered.outOfKeyPresses += 1 }
        }
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            pages.add(SafariChromeHost.frontPage(in: window))
        }
        observations.removeAll()
        let front = SafariChromeHost.frontPage(in: window)
        entered.pageAfter = front?.url?.absoluteString ?? ""
        entered.frontPageChanged = front !== pageBefore
        entered.pagesSeen = pages.seen
        entered.tabsAfter = SafariTabs.tabs().filter { $0.window === window }.count
        ExceptionLog.onThrown = previous
        entered.thrown = thrown
        entered.caughtByRunLoop = ExceptionLog.reported - reportedBefore
        entered.notices = SafariChrome.noticesPresented - noticesBefore
        entered.caughtByTypingGuard = SafariTypingGuard.caught - guardBefore
        entered.returnSeen = AddressBarCommit.returns > returnsBefore
        entered.rescues = Array(AddressBarCommit.rescues.dropFirst(rescuesBefore))
        entered.thrownAfterReturn = Array(AddressBarCommit.thrownAfterReturn.dropFirst(thrownBefore))
        entered.navigationFrames = AddressBarCommit.lastNavigationFrames
        entered.commitMethods = SafariTypingGuard.commitMethods
        entered.searchedWithProfilesEngine = AddressBarCommit.searchesDone > searchesBefore
        return entered
    }

    /// A key-down and a key-up of the key with this code (Return, an arrow).
    #if DEBUG
    static func sendReturn(in window: NSWindow) -> Bool {
        let events = keyEvents(code: 36, characters: "\r", modifiers: [], in: window)
        guard events.count == 2 else { return false }
        let before = AddressBarCommit.returns
        for event in events {
            if PBCatchException({ window.sendEvent(event) }) != nil { return false }
        }
        return AddressBarCommit.returns == before + 1
    }
    #endif

    static func keyEvents(code: UInt16, characters: String, modifiers: NSEvent.ModifierFlags, in window: NSWindow) -> [NSEvent] {
        [NSEvent.EventType.keyDown, .keyUp].compactMap { type in
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters,
                             isARepeat: false, keyCode: code)
        }
    }

    /// The accessibility of the address bar and of Safari's completion list, read after a key press.
    private static func sweep(_ field: NSTextField, in window: NSWindow, into report: inout Report) {
        var elements: [NSObject] = [field]
        if let cell = field.cell { elements.append(cell) }
        if let editor = field.currentEditor() as? NSTextView { elements.append(editor) }
        for shown in NSApp.windows where shown.isVisible && shown !== window
            && String(describing: Swift.type(of: shown)).contains("Completion") {
            if let content = shown.contentView { elements += AccessibilitySweep.views(under: content, limit: 80) }
        }
        let typedSoFar = (field.currentEditor() as? NSTextView)?.string ?? ""
        let length = (typedSoFar as NSString).length
        let center = window.convertPoint(toScreen: field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil))
        let result = AccessibilitySweep.read(elements, textLength: length, point: center)
        report.accessibilityReads += result.reads
        for line in result.failures where !report.accessibilityExceptions.contains(line) { report.accessibilityExceptions.append(line) }
        for line in result.pastEnd where !report.accessibilityPastEndExceptions.contains(line) {
            report.accessibilityPastEndExceptions.append(line)
        }
    }

    /// A key-down and a key-up of the key that types `character` on this Mac's keyboard layout.
    static func keyEvents(_ character: Character, in window: NSWindow) -> [NSEvent] {
        let key = PageInput.key(typing: character)
        let characters = key?.characters ?? String(character)
        let ignoring = key?.charactersIgnoringModifiers ?? String(character)
        let code = key?.code ?? 0
        let modifiers = key?.modifiers ?? []
        var events: [NSEvent] = []
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, characters: characters, charactersIgnoringModifiers: ignoring,
                                            isARepeat: false, keyCode: code) {
                events.append(event)
            }
        }
        return events
    }
}

/// What an app that acts on every key press through the accessibility API — a keyboard-layout
/// switcher, a grammar checker, a text expander, a password manager — reads of the focused field
/// after each key: every attribute of each element, and every parameterized attribute with the
/// parameters such a client gives (a range of the text, an index, a line, a point). Called
/// in-process, each read inside an Objective-C @try, through the runtime: the informal
/// NSAccessibility methods, which the accessibility server calls when such an app asks.
@MainActor
enum AccessibilitySweep {
    struct Result {
        var reads = 0
        var failures: [String] = []
        var pastEnd: [String] = []
    }

    static func views(under root: NSView, limit: Int) -> [NSObject] {
        var found: [NSObject] = []
        var queue: [NSView] = [root]
        while !queue.isEmpty, found.count < limit {
            let view = queue.removeFirst()
            found.append(view)
            queue += view.subviews
        }
        return found
    }

    static func read(_ elements: [NSObject], textLength length: Int, point: NSPoint) -> Result {
        var result = Result()
        let names = NSSelectorFromString("accessibilityAttributeNames")
        let value = NSSelectorFromString("accessibilityAttributeValue:")
        let parameterizedNames = NSSelectorFromString("accessibilityParameterizedAttributeNames")
        let parameterized = NSSelectorFromString("accessibilityAttributeValue:forParameter:")
        for element in elements {
            let kind = String(describing: Swift.type(of: element))
            func record(_ exception: NSException, _ what: String, pastEnd: Bool) {
                let line = kind + " " + what + ": " + exception.name.rawValue
                if pastEnd {
                    result.pastEnd.append(line)
                } else {
                    result.failures.append(line)
                }
            }
            var attributes: [String] = []
            if element.responds(to: names) {
                if let thrown = PBCatchException({ attributes = element.perform(names)?.takeUnretainedValue() as? [String] ?? [] }) {
                    record(thrown, "accessibilityAttributeNames", pastEnd: false)
                }
            }
            for attribute in attributes where element.responds(to: value) {
                result.reads += 1
                if let thrown = PBCatchException({ _ = element.perform(value, with: attribute as NSString) }) {
                    record(thrown, attribute, pastEnd: false)
                }
            }
            var parameterizedAttributes: [String] = []
            if element.responds(to: parameterizedNames) {
                if let thrown = PBCatchException({
                    parameterizedAttributes = element.perform(parameterizedNames)?.takeUnretainedValue() as? [String] ?? []
                }) {
                    record(thrown, "accessibilityParameterizedAttributeNames", pastEnd: false)
                }
            }
            for attribute in parameterizedAttributes where element.responds(to: parameterized) {
                for (parameter, label, pastEnd) in parameters(for: attribute, length: length, point: point) {
                    result.reads += 1
                    if let thrown = PBCatchException({ _ = element.perform(parameterized, with: attribute as NSString, with: parameter) }) {
                        record(thrown, attribute + " " + label, pastEnd: pastEnd)
                    }
                }
            }
        }
        return result
    }

    /// The parameters a client asks a parameterized attribute with: a range, an index or a line
    /// inside the text and one just past it, or a point on the field.
    private static func parameters(for attribute: String, length: Int, point: NSPoint) -> [(NSObject, String, Bool)] {
        if attribute.hasSuffix("ForRange") {
            let whole = NSRange(location: 0, length: length)
            let last = NSRange(location: max(length - 1, 0), length: length > 0 ? 1 : 0)
            let past = NSRange(location: length, length: 1)
            return [(NSValue(range: whole), "{0,\(length)}", false), (NSValue(range: last), "{\(last.location),\(last.length)}", false),
                    (NSValue(range: past), "{\(length),1}", true)]
        }
        if attribute.hasSuffix("ForIndex") || attribute.hasSuffix("ForLine") {
            return [(NSNumber(value: 0), "0", false), (NSNumber(value: length), "\(length)", false), (NSNumber(value: length + 1), "\(length + 1)", true)]
        }
        if attribute.hasSuffix("ForPosition") || attribute.hasSuffix("ForScreenPoint") || attribute.hasSuffix("ForPoint") {
            return [(NSValue(point: point), "the field's middle", false)]
        }
        return []
    }
}
