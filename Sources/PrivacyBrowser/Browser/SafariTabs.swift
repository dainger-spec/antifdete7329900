import AppKit
import BrowserCore
import ObjCExceptions
import os
import WebKit

/// The tabs of Safari's windows in a profile's process: read, so that a profile shown in Safari's
/// window leaves its tabs for its next start (Settings → Startup → Restore tabs, `OpenTabs`), and
/// opened again at that start; and a new tab on an address, as ⌘T and the address bar make one.
///
/// Until 15 November the setting worked only in a window of ours (the simplified mode): `BrowserSession` kept the tabs of its own windows and opened them again, while a profile
/// in Safari's window — every Mac profile — started on its start page whatever it had left open.
/// Safari's own way back to a session is its saved window state, which a profile's window does not
/// have (`SafariChrome.disableStateRestoration`: it would be written outside the profile's home),
/// so History › Reopen All Windows from Last Session is disabled there. The tabs are kept the
/// profile's way instead: their addresses alone, encrypted with the profile's key (`tabs.bin`).
///
/// What is Safari's here is private, so each step is tried and none is relied on:
///   * the tabs are the ones Safari hands out for every window
///     (`+[BrowserWindowController allBrowserTabViewItemsFromAllWindows]`, which a profile's first
///     window already needs);
///   * a tab's address is asked of the tab by the names Safari has for it, then of the tab's web
///     view; with neither, each window is read as the one page in front of it — the profile then
///     gets that page back, not its other tabs, and `source` says so;
///   * restoration assembles the strip using Safari's own New Tab at End, selects
///     the saved item once, and schedules page loads independently. The older
///     menu-by-menu path remains available when the native strip is unavailable.
@MainActor
enum SafariTabs {
    private static let log = Logger(subsystem: "PrivacyBrowser", category: "SafariTabs")

    /// One tab of Safari's, as it stands.
    struct Tab {
        let item: NSObject
        let window: NSWindow?
        let url: URL?
        let title: String?
        let isSelected: Bool
    }

    /// How the tabs' pages were last read — for the log and the self-test.
    private(set) static var source = "not read yet"

    /// Safari can sort even when its feature checks change. With no cluster manager
    /// the result is nil. AppKit accepts that as a reset and releases every live page.
    /// Its public setter requires an array. Forward every actual array, including []
    /// for deliberate removal. Limit the override to Safari's own controller.
    static let preserveTabsOnMissingArrangement: Bool = {
        let selector = #selector(setter: NSTabViewController.tabViewItems)
        guard let cls = NSClassFromString("BrowserWindowTabViewController") as? NSTabViewController.Type,
              let method = class_getInstanceMethod(cls, selector),
              let encoding = method_getTypeEncoding(method),
              String(cString: encoding).filter({ !$0.isNumber }) == "v@:@" else { return false }
        typealias Setter = @convention(c) (NSTabViewController, Selector, NSArray?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        let setItems: @convention(block) (NSTabViewController, NSArray?) -> Void = { controller, items in
            if items == nil {
                let count = controller.tabViewItems.count
                if count > 0 {
                    SupportSample.record(.missingTabArrangement(retained: count))
                    return
                }
            }
            original(controller, selector, items)
        }
        class_replaceMethod(cls, selector, imp_implementationWithBlock(setItems), encoding)
        return true
    }()

    /// Safari 27.2 can try to insert relative to a tab that AppKit no longer
    /// contains. Append at the controller's actual end in that case, using
    /// Safari's own implementation so it still installs and selects the new tab.
    static func keepInsertionInBounds() {
        let selector = #selector(NSTabViewController.insertTabViewItem(_:at:))
        guard let cls = NSClassFromString("BrowserWindowTabViewController") as? NSTabViewController.Type,
              let method = class_getInstanceMethod(cls, selector),
              let base = class_getInstanceMethod(NSTabViewController.self, selector),
              let encoding = method_getTypeEncoding(method),
              let expected = method_getTypeEncoding(base),
              strcmp(encoding, expected) == 0 else { return }
        typealias Insert = @convention(c) (NSTabViewController, Selector, NSTabViewItem, Int) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Insert.self)
        let insert: @convention(block) (NSTabViewController, NSTabViewItem, Int) -> Void = { controller, item, index in
            let count = controller.tabViewItems.count
            let position = 0...count ~= index ? index : count
            if position != index {
                SupportSample.record(.invalidInsertion(index: index, tabs: count))
                log.notice("Safari requested an invalid tab insertion index; inserting at the end of the attached strip")
            }
            original(controller, selector, item, position)
        }
        class_replaceMethod(cls, selector, imp_implementationWithBlock(insert), encoding)
    }

    // MARK: Reading

    /// Safari's names for a tab's address, in the order they are tried.
    private static let addressGetters = ["URL", "URLString", "expectedOrCurrentURL"]

    /// How a tab's page is read from a tab of a class: by one of Safari's names for its address,
    /// from its web view, or not at all.
    private enum Reading {
        case address(String)
        case webView
        case none
    }

    private static var readings: [String: Reading] = [:]
    /// Names that told no page for a tab whose page was in front of its window (`readingHolds`).
    private static var distrusted: Set<String> = []

    /// The tabs Safari hands out, of every window, in its order.
    private static func items() -> [NSObject] { listedItems() ?? [] }

    static func supportTabCount() -> Int? { listedItems()?.count }

    private static func listedItems() -> [NSObject]? {
        guard SafariChromeHost.isHosting, let windowClass: AnyObject = NSClassFromString("BrowserWindowController") else { return nil }
        let selector = NSSelectorFromString("allBrowserTabViewItemsFromAllWindows")
        guard windowClass.responds(to: selector) else { return nil }
        var found: [NSObject] = []
        if let exception = PBCatchException({
            found = (windowClass.perform(selector)?.takeUnretainedValue() as? [AnyObject] ?? []).compactMap { $0 as? NSObject }
        }) {
            log.error("Safari's list of tabs threw \(exception.name.rawValue, privacy: .public)")
            return nil
        }
        return found
    }

    /// Whether `item`'s class has a method `name` that takes nothing and returns an object: only
    /// such a method is called — its result read as an object, anything else would end the process.
    private static func returnsObject(_ item: NSObject, _ name: String) -> Bool {
        guard let method = class_getInstanceMethod(object_getClass(item), NSSelectorFromString(name)),
              method_getNumberOfArguments(method) == 2, let encoding = method_getTypeEncoding(method) else { return false }
        return String(cString: encoding).hasPrefix("@")
    }

    /// What `item`'s method `name` returns (checked by `returnsObject` first); nil when it throws.
    private static func object(_ item: NSObject, _ name: String) -> AnyObject? {
        guard returnsObject(item, name) else { return nil }
        var value: AnyObject?
        if let exception = PBCatchException({ value = item.perform(NSSelectorFromString(name))?.takeUnretainedValue() }) {
            log.error("A tab of Safari's threw \(exception.name.rawValue, privacy: .public) when asked for its page")
            return nil
        }
        return value
    }

    private static func reading(for item: NSObject) -> Reading {
        let className = NSStringFromClass(type(of: item))
        if let known = readings[className] { return known }
        let found: Reading
        if let name = addressGetters.first(where: { !distrusted.contains($0) && returnsObject(item, $0) }) {
            found = .address(name)
        } else if returnsObject(item, "currentWebView") || returnsObject(item, "webView")
                    || returnsObject(item, "currentBrowserViewController") {
            found = .webView
        } else {
            found = .none
        }
        readings[className] = found
        return found
    }

    /// A way of reading that tells no page for the tab in front of a window whose page is a web
    /// page does not tell this Safari's tabs' pages.
    private static func readingHolds(_ open: [Tab]) -> Bool {
        for tab in open where tab.isSelected && tab.url == nil {
            guard let window = tab.window, let front = SafariChromeHost.frontPage(in: window)?.url,
                  OpenTabs.isRestorable(front) else { continue }
            return false
        }
        return true
    }

    /// The next way of reading the tabs of `item`'s class, after one that did not hold. False when
    /// there is none left.
    private static func demote(_ item: NSObject) -> Bool {
        let className = NSStringFromClass(type(of: item))
        switch reading(for: item) {
        case .address(let name):
            distrusted.insert(name)
            readings[className] = nil
            return true
        case .webView:
            readings[className] = Reading.none
            return true
        case .none:
            return false
        }
    }

    static func webView(of item: NSObject) -> WKWebView? {
        for name in ["currentWebView", "webView"] {
            if let page = object(item, name) as? WKWebView { return page }
        }
        // Safari 26.0 exposes neither getter on BrowserTabViewItem. Its own current
        // controller owns the page. Do not load a dormant tab just to inspect it,
        // borrow the front page of another tab, or substitute a stale controller
        // when a newer Safari explicitly returned nil during a process swap.
        guard !returnsObject(item, "currentWebView"), !returnsObject(item, "webView"),
              let controller = object(item, "currentBrowserViewController") as? NSViewController,
              controller.isViewLoaded,
              let page = object(controller, "webView") as? WKWebView,
              page.configuration.websiteDataStore === ProfileNetworkGuard.session?.dataStore else { return nil }
        return page
    }

    /// The window can name its active tab even while AppKit is attaching the tab view.
    static func selectedItem(in window: NSWindow) -> NSObject? {
        guard SafariChromeHost.isBrowserWindow(window) else { return nil }
        let named = window.windowController.flatMap { object($0, "selectedTab") as? NSTabViewItem }
        let canLoad = NSSelectorFromString("loadURL:")
        if let strip = named?.tabView, strip.window === window,
           let selected = strip.selectedTabViewItem, selected.responds(to: canLoad) { return selected }
        if let attached = items().first(where: { object in
            guard let tab = object as? NSTabViewItem, let strip = tab.tabView else { return false }
            return strip.window === window && strip.selectedTabViewItem === tab
        }) { return attached }
        // A cold window may name its first tab before AppKit attaches it.
        if let named, named.tabView?.window == nil, named.responds(to: canLoad) { return named }
        return tabs().first { $0.window === window && $0.isSelected }?.item
    }

    /// A hidden tab view may still belong to a live page. Reading it must not create a new view.
    static func existingProfilePage(of tab: NSObject, in store: WKWebsiteDataStore) -> WKWebView? {
        guard let page = webView(of: tab), page.configuration.websiteDataStore === store else { return nil }
        return page
    }

    static func navigationController(in window: NSWindow) -> NSObject? {
        guard let tab = selectedItem(in: window) else { return nil }
        return object(tab, "currentBrowserViewController") as? NSObject
    }

    static func isNavigationController(_ controller: NSObject, in window: NSWindow) -> Bool {
        if navigationController(in: window) === controller { return true }
        guard let owner = window.windowController else { return false }
        return object(owner, "currentBrowserViewControllerForNavigationPurposes") as? NSObject === controller
    }

    /// On a newly opened tab Safari can already have a content controller while no WKWebView
    /// is in the window hierarchy yet. Let that controller construct its normal profile page.
    static func preparePage(in window: NSWindow) -> WKWebView? {
        guard let store = ProfileNetworkGuard.session?.dataStore,
              SafariChromeHost.isBrowserWindow(window), let owner = window.windowController else { return nil }
        let tab = selectedItem(in: window)
        // During a process swap the window and the tab can briefly name different controllers.
        let controllers = [tab.flatMap { object($0, "currentBrowserViewController") as? NSViewController },
                           object(owner, "currentBrowserViewControllerForNavigationPurposes") as? NSViewController]
        var tried: Set<ObjectIdentifier> = []
        for case let controller? in controllers where tried.insert(ObjectIdentifier(controller)).inserted {
            guard returnsObject(controller, "webView") else { continue }
            _ = PBCatchException { controller.loadViewIfNeeded() }
            if let page = object(controller, "webView") as? WKWebView,
               page.configuration.websiteDataStore === store { return page }
        }
        return tab.flatMap { existingProfilePage(of: $0, in: store) }
    }

    /// A new window or restored tab can display an address before its WebKit page is ready.
    /// Target the requested tab and use only the registered profile's data store.
    static func openingPage(in window: NSWindow, tab: NSObject?) -> WKWebView? {
        guard let store = ProfileNetworkGuard.session?.dataStore else { return nil }
        if let tab {
            // Background restores must stay in their own tab. The selected tab may
            // still report its old web view while the replacement is already visible.
            guard selectedItem(in: window) === tab else { return existingProfilePage(of: tab, in: store) }
        }
        if let page = SafariChromeHost.frontPage(in: window), page.configuration.websiteDataStore === store { return page }
        if let tab, let page = existingProfilePage(of: tab, in: store), page.window === window { return page }
        return preparePage(in: window)
    }

    private static var observedFailureDelegates: Set<ObjectIdentifier> = []

    /// Install this before WebKit caches the delegate's supported callbacks.
    /// Safari still receives the original callback and can show its own error page.
    static func observeStartupFailure(on delegate: AnyObject) {
        guard SafariChromeHost.isHosting, !(delegate is AnswersProfileChallenges),
              let cls = object_getClass(delegate),
              observedFailureDelegates.insert(ObjectIdentifier(cls)).inserted else { return }
        let selector = #selector(WKNavigationDelegate.webView(_:didFailProvisionalNavigation:withError:))
        typealias Failure = @convention(c) (AnyObject, Selector, WKWebView, WKNavigation?, NSError) -> Void
        var original: Failure?
        var encoding = "v@:@@@"
        if let method = class_getInstanceMethod(cls, selector) {
            guard method_getNumberOfArguments(method) == 5, let types = method_getTypeEncoding(method) else { return }
            let signature = String(cString: types).filter { !$0.isNumber }
            guard signature == encoding else { return }
            original = unsafeBitCast(method_getImplementation(method), to: Failure.self)
            encoding = String(cString: types)
        }
        let callback: @convention(block) (AnyObject, WKWebView, WKNavigation?, NSError) -> Void = { delegate, page, navigation, error in
            if Thread.isMainThread {
                let matched = page.window.flatMap { openings.object(forKey: $0) }?.matches(navigation, on: page) ?? false
                SupportSample.record(.provisionalFailure(window: page.window?.windowNumber, matched: matched, error: .init(error)))
            }
            if Thread.isMainThread, let window = page.window, let opening = openings.object(forKey: window) {
                log.notice("Startup navigation failure code=\(error.code) matched=\(opening.matches(navigation, on: page))")
                opening.recordFailure(of: navigation, on: page, error: error)
            }
            if Thread.isMainThread {
                SafariPageRetry.failed(navigation, on: page, error: error)
            }
            original?(delegate, selector, page, navigation, error)
        }
        class_replaceMethod(cls, selector, imp_implementationWithBlock(callback), encoding)
    }

    private(set) static var startupTransportRetries = 0

    // A newer startup or address edit supersedes only this window's pending work.
    private static let openings = NSMapTable<NSWindow, FirstPageDisplay>.weakToStrongObjects()

    static func openingAddress(in window: NSWindow) -> URL? {
        openings.object(forKey: window)?.address
    }

    // Once someone has acted in the window, an empty strip could be intentional.
    static func noteWindowInteraction(in window: NSWindow) {
        openings.object(forKey: window)?.interacted = true
    }

    private static func emptyStrip(in window: NSWindow) -> NSTabViewController? {
        guard let owner = window.windowController,
              let strip = object(owner, "tabViewController") as? NSTabViewController,
              strip.tabViewItems.isEmpty, SafariChromeHost.frontPage(in: window) == nil else { return nil }
        return strip
    }

    // File > New Tab may use the key window as a last resort. Only use it
    // for an empty strip when there is no other browser window to target.
    static func repairableEmptyStrip(in window: NSWindow) -> NSTabViewController? {
        guard window.isVisible, window.attachedSheet == nil, NSApp.modalWindow == nil,
              let strip = emptyStrip(in: window),
              !NSApp.windows.contains(where: { $0 !== window && ($0.isVisible || $0.isMiniaturized)
                  && SafariChromeHost.isBrowserWindow($0) }) else { return nil }
        return strip
    }

    static func cancelOpeningAddress(in window: NSWindow) {
        openings.removeObject(forKey: window)
    }

    /// A user explicitly requested another attempt. Stay in the selected tab,
    /// and never replay a download or send a request to a detached web view.
    static func retryPage(_ address: URL, in window: NSWindow) -> Bool {
        guard !isLeaving, openingAddress(in: window) == nil, window.isVisible,
              !HostedDownloads.shared.addresses.contains(address) else { return false }
        guard let tab = selectedItem(in: window) as? NSTabViewItem else {
            guard repairableEmptyStrip(in: window) != nil else { return false }
            startWebPage(address, in: window)
            return true
        }
        guard let page = openingPage(in: window, tab: tab), page.window === window,
              selectedItem(in: window) === tab, !page.isLoading else { return false }
        guard let navigation = startLoad(address, in: page) else { return false }
        if selectedItem(in: window) === tab, page.window === window {
            SafariPageRetry.watch(navigation, on: page, in: window, address: address)
        }
        return true
    }

    static func startWebPage(_ address: URL, in window: NSWindow, defaultHome: Bool = false,
                             restored: (item: NSTabViewItem, page: WKWebView, navigation: WKNavigation)? = nil) {
        // Some windows are still being constructed. Their first temporary
        // item is replaced before AppKit attaches the selected tab.
        let firstTab = restored.map { ObjectIdentifier($0.item) }
            ?? (window.isVisible ? selectedItem(in: window).map(ObjectIdentifier.init) : nil)
        SafariPageRetry.dismiss(in: window)
        let number = window.windowNumber
        SupportSample.record(.opening(window: number, restored: restored != nil))
        let display = FirstPageDisplay(address: address)
        openings.setObject(display, forKey: window)
        let requested = NSHashTable<WKWebView>.weakObjects()
        if let restored {
            requested.add(restored.page)
            display.track(restored.navigation, on: restored.page)
            if restored.page.window === window { display.attach(to: restored.page) }
        }
        let alreadyStarted = restored != nil
        Task { @MainActor [weak window] in
            defer {
                display.removeFromSuperview()
                if let window, openings.object(forKey: window) === display { cancelOpeningAddress(in: window) }
            }
            var lastAttachment: Attachment?
            var sawLoading = false
            var sawCommit = false
            var acceptedRequest = alreadyStarted
            var target = firstTab
            var emptySince: (strip: ObjectIdentifier, time: ContinuousClock.Instant)?
            var requestedReplacement = false
            var submittedHome: SubmittedHome?
            let attachmentDeadline = ContinuousClock.now.advanced(by: .seconds(10))
            var deadline = alreadyStarted ? ContinuousClock.now.advanced(by: .seconds(65)) : attachmentDeadline
            while ContinuousClock.now < deadline {
                guard !Task.isCancelled, !isLeaving, let window,
                      openings.object(forKey: window) === display else {
                    SupportSample.record(.superseded(window: number))
                    return
                }
                // The factory can return a window before Safari attaches the
                // selected tab. Don't submit a request to a transient view.
                guard window.isVisible || window.isMiniaturized else {
                    emptySince = nil
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                let selected = selectedItem(in: window)
                if let selected {
                    let id = ObjectIdentifier(selected)
                    if let target, id != target { SupportSample.record(.changedTab(window: number)); return }
                    target = id
                }
                // A missing selection alone is normal during attachment. Only
                // replace a vanished tab when the controller itself stays empty.
                // The only submitted request we can recreate is our built-in
                // search home, including a single saved tab at exactly that URL.
                // A click prevents automatic reconstruction, but is also how a
                // person focuses a window. Offer a choice if the strip stays
                // empty. Editing the address cancels this opening entirely.
                if selected == nil, !sawCommit,
                   let strip = repairableEmptyStrip(in: window),
                   (display.interacted && !display.cancelled) || (!display.interacted && !requestedReplacement && (!acceptedRequest ||
                       (submittedHome?.detached(from: strip) == true
                        && !display.transportRetryPending && !display.didRetryTransport))) {
                    let now = ContinuousClock.now
                    if let emptySince, emptySince.strip == ObjectIdentifier(strip) {
                        if now - emptySince.time >= .seconds(1) {
                            if display.interacted {
                                SafariPageRetry.offer(address, in: window)
                                return
                            }
                            requestedReplacement = true
                            if acceptedRequest {
                                SupportSample.record(.defaultHomeLost(window: number))
                                // Stop tracking the detached page before cancelling it.
                                // A late callback must never retry in the replacement.
                                display.forgetDetachedLoad()
                                submittedHome?.page?.stopLoading()
                                submittedHome = nil
                                guard openings.object(forKey: window) === display, !display.interacted,
                                      !isLeaving, selectedItem(in: window) == nil,
                                      repairableEmptyStrip(in: window) === strip else { return }
                                acceptedRequest = false
                                sawLoading = false
                            }
                            SupportSample.record(.emptyStripRecovery(window: number, hadSelection: target != nil, afterReturn: false))
                            target = nil
                            guard send(["newTabAtEndFromFileMenu:", "newTabFromFileMenu:"], to: window) else {
                                SupportSample.record(.recoveryRefused(window: number))
                                SafariPageRetry.offer(address, in: window)
                                return
                            }
                            // The normal startup loop checks the profile store,
                            // submits once and follows the replacement to first paint.
                            deadline = ContinuousClock.now.advanced(by: .seconds(10))
                        }
                    } else {
                        emptySince = (ObjectIdentifier(strip), now)
                        lastAttachment = Attachment(selected: false, tabs: 0, attached: false)
                        SupportSample.record(.attachment(window: number, selected: false, tabs: 0, profilePage: false))
                        SupportSample.windows()
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                    continue
                }
                emptySince = nil
                if requestedReplacement && display.interacted && !acceptedRequest {
                    if let selected, let page = openingPage(in: window, tab: selected),
                       page.window === window, !page.isLoading, page.backForwardList.currentItem == nil {
                        SafariPageRetry.offer(address, in: window)
                    }
                    return
                }
                if requestedReplacement && selected == nil {
                    try? await Task.sleep(for: .milliseconds(200))
                    continue
                }
                let candidate = selected != nil || target == nil ? openingPage(in: window, tab: selected) : nil
                let state = Attachment(selected: selected != nil, tabs: (selected as? NSTabViewItem)?.tabView?.numberOfTabViewItems,
                                       attached: candidate?.window === window)
                if lastAttachment != state {
                    SupportSample.record(.attachment(window: number, selected: state.selected, tabs: state.tabs, profilePage: state.attached))
                    // Preserve the empty window even if the user closes it before export.
                    // A missing selection can also be transient. Sample once, never per poll.
                    if lastAttachment == nil && !state.selected { SupportSample.windows() }
                    lastAttachment = state
                }
                if let page = candidate, page.window === window {
                    display.attach(to: page)
                    if display.transportFailed(on: page) {
                        // Safari may commit an error document at the same address.
                        // Do not treat that as a successful render of the request.
                        if !page.isLoading {
                            SupportSample.record(.loadStopped(window: number))
                            // A focus click is not a request to abandon the page.
                            // Edits cancel this opening; a different commit supersedes it.
                            if display.canOfferRetry(on: page) { SafariPageRetry.offer(address, in: window) }
                            return
                        }
                    } else if display.transportRetryPending {
                        // Safari may put its error document at the failed URL.
                        // Its history entry is not a success for the tracked load.
                        if let committed = page.backForwardList.currentItem,
                           OpenTabs.isRestorable(committed.url),
                           !WebAddress.isSameDocument(committed.url, address),
                           !WebAddress.isSameDocument(committed.initialURL, address) { return }
                        if display.canRetryTransport, !page.isLoading, window.attachedSheet == nil {
                            display.consumeTransportRetry()
                            startupTransportRetries += 1
                            SupportSample.record(.retry(window: number))
                            log.notice("Startup navigation: retrying once after a provisional connection failure")
                            guard let retry = startLoad(address, in: page) else {
                                SupportSample.record(.recoveryRefused(window: number))
                                SafariPageRetry.offer(address, in: window)
                                return
                            }
                            display.track(retry, on: page)
                            requested.add(page)
                        }
                    } else if let committed = page.backForwardList.currentItem?.url, OpenTabs.isRestorable(committed) {
                        if !sawCommit { SupportSample.record(.committed(window: number)); sawCommit = true }
                        if display.hasPainted(page, committed: committed) {
                            SupportSample.record(.frameConfirmed(window: number))
                            SupportSample.firstFrame()
                            return
                        }
                        deadline = min(deadline, ContinuousClock.now.advanced(by: .seconds(2)))
                    } else if page.isLoading {
                        if !sawLoading { SupportSample.record(.loading(window: number)); sawLoading = true }
                        if !acceptedRequest, page.url.map(OpenTabs.isRestorable) == true {
                            acceptedRequest = true
                            deadline = ContinuousClock.now.advanced(by: .seconds(65))
                        }
                    } else if !requested.contains(page), !display.didRetryTransport,
                              let navigation = startLoad(address, in: page) {
                        requested.add(page)
                        display.track(navigation, on: page)
                        if defaultHome, !acceptedRequest, !requestedReplacement {
                            submittedHome = SubmittedHome(window: window, selected: selected, page: page)
                        }
                        if !acceptedRequest {
                            // View attachment and the HTTP request have different deadlines.
                            // A pending network response can outlast the window's setup.
                            deadline = ContinuousClock.now.advanced(by: .seconds(65))
                        }
                        acceptedRequest = true
                    } else if acceptedRequest, ContinuousClock.now >= attachmentDeadline {
                        SupportSample.record(.loadStopped(window: number))
                        if display.canOfferRetry(on: page) {
                            SafariPageRetry.offer(address, in: window)
                        }
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            SupportSample.record(.deadline(window: number, accepted: acceptedRequest, committed: sawCommit))
            SupportSample.windows()
            if sawCommit, let window, let page = display.superview as? WKWebView {
                display.observeLateFrame(in: window, page: page)
                return
            }
            guard let window, openings.object(forKey: window) === display,
                  !Task.isCancelled, !isLeaving else { return }
            if !sawCommit, !display.cancelled, selectedItem(in: window) == nil,
               repairableEmptyStrip(in: window) != nil {
                SafariPageRetry.offer(address, in: window)
                return
            }
            if acceptedRequest {
                guard !display.cancelled, !sawCommit,
                      selectedItem(in: window).map(ObjectIdentifier.init) == target else { return }
                if let page = SafariChromeHost.frontPage(in: window) {
                    if page.isLoading {
                        display.watchLateFailure(in: window, page: page)
                    } else if display.canOfferRetry(on: page) {
                        SafariPageRetry.offer(address, in: window)
                    }
                } else if !display.interacted {
                    SafariPageRetry.offer(address, in: window)
                }
                return
            }
            if requestedReplacement {
                SupportSample.record(.recoveryRefused(window: number))
                if !display.interacted { SafariPageRetry.offer(address, in: window) }
                return
            }
            @MainActor func active() -> Bool {
                !Task.isCancelled && !isLeaving && window.isVisible && window.attachedSheet == nil
                    && openings.object(forKey: window) === display
            }
            guard active() else { return }
            let original = selectedItem(in: window)
            if original == nil, emptyStrip(in: window) != nil {
                if !display.interacted { SafariPageRetry.offer(address, in: window) }
                return
            }
            guard target == nil || original.map(ObjectIdentifier.init) == target,
                  ((original as? NSTabViewItem)?.tabView?.numberOfTabViewItems ?? 0) <= 1 else { return }
            let oldPage = openingPage(in: window, tab: original)
            @MainActor func stillEmpty() -> Bool {
                guard let oldPage else { return true }
                return oldPage.backForwardList.currentItem.map { OpenTabs.isRestorable($0.url) } != true
                    && !(oldPage.isLoading && oldPage.url.map(OpenTabs.isRestorable) == true)
            }
            guard stillEmpty() else { return }
            var expected = original
            let result = await openTabResult(address, in: window, recovering: true, while: { tab in
                if let tab { expected = tab }
                return active() && stillEmpty() && (tab == nil || selectedItem(in: window) === tab)
            })
            guard result == .refused || result == .unconfirmed, active(), stillEmpty(),
                  selectedItem(in: window) === expected else { return }
            if let page = SafariChromeHost.frontPage(in: window),
               page.isLoading || page.backForwardList.currentItem.map({ OpenTabs.isRestorable($0.url) }) == true { return }
            SupportSample.record(.recoveryRefused(window: number))
            SafariPageRetry.offer(address, in: window)
            log.error("Startup navigation: could not confirm the opening address after recovery")
        }
    }

    // Do not keep a discarded tab alive or touch a page moved to another window.
    @MainActor
    private struct SubmittedHome {
        weak var strip: NSTabViewController?
        weak var item: NSTabViewItem?
        weak var page: WKWebView?

        init?(window: NSWindow, selected: NSObject?, page: WKWebView) {
            guard let owner = window.windowController,
                  let strip = SafariTabs.object(owner, "tabViewController") as? NSTabViewController,
                  let item = selected as? NSTabViewItem, strip.tabViewItems.count == 1,
                  strip.tabViewItems.first === item else { return nil }
            self.strip = strip
            self.item = item
            self.page = page
        }

        func detached(from controller: NSTabViewController) -> Bool {
            strip === controller && item?.tabView == nil && page?.window == nil
        }
    }

    private struct Attachment: Equatable {
        let selected: Bool
        let tabs: Int?
        let attached: Bool
    }

    /// Cover only the page area. Safari's controls stay available while the selected
    /// profile view is attaching, loading its document and drawing its first frame.
    final class FirstPageDisplay: NSView {
        var interacted = false
        private var committedURL: URL?
        private var painted = false
        private var checking = false
        private var reportedFrameError = false
        private weak var requestPage: WKWebView?
        private var navigation: WKNavigation?
        private var retryAfter: ContinuousClock.Instant?
        private(set) var didRetryTransport = false
        private(set) var cancelled = false
        private var exhausted = false
        private var previousItem: WKBackForwardListItem?

        func canOfferRetry(on page: WKWebView) -> Bool {
            guard !cancelled else { return false }
            if requestPage !== page { return !interacted && page.backForwardList.currentItem == nil }
            return SafariPageRetry.stillRelevant(address, on: page, previous: previousItem)
        }

        func transportFailed(on page: WKWebView) -> Bool {
            exhausted && requestPage === page
        }

        func watchLateFailure(in window: NSWindow, page: WKWebView) {
            if let navigation, page === requestPage {
                SafariPageRetry.watch(navigation, on: page, in: window, address: address)
            }
        }

        var transportRetryPending: Bool { retryAfter != nil }

        var canRetryTransport: Bool {
            retryAfter.map { ContinuousClock.now >= $0 } == true
        }

        func track(_ navigation: WKNavigation?, on page: WKWebView) {
            cancelled = false
            exhausted = false
            self.navigation = navigation
            requestPage = page
            previousItem = page.backForwardList.currentItem
        }

        func forgetDetachedLoad() {
            navigation = nil
            requestPage = nil
            removeFromSuperview()
        }

        func matches(_ candidate: WKNavigation?, on page: WKWebView) -> Bool {
            page === requestPage && navigation != nil && candidate === navigation
        }

        func recordFailure(of failed: WKNavigation?, on page: WKWebView, error: NSError) {
            guard requestPage === page, retryAfter == nil, error.domain == NSURLErrorDomain else { return }
            // A WebKit process swap can replace the navigation object. An
            // exact failing URL can justify a manual action, never a replay.
            guard matches(failed, on: page) else {
                if navigation != nil && !cancelled && SafariPageRetry.isFailure(error, of: address) {
                    exhausted = true
                }
                return
            }
            switch error.code {
            case NSURLErrorCancelled:
                cancelled = true
            case NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                exhausted = true
            case NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut:
                if didRetryTransport {
                    exhausted = true
                } else {
                    retryAfter = ContinuousClock.now.advanced(by: .milliseconds(750))
                }
            default:
                break
            }
        }

        func consumeTransportRetry() {
            retryAfter = nil
            didRetryTransport = true
        }

        let address: URL

        init(address: URL) {
            self.address = address
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            autoresizingMask = [.width, .height]
            let indicator = NSProgressIndicator()
            indicator.style = .spinning
            indicator.controlSize = .small
            indicator.translatesAutoresizingMaskIntoConstraints = false
            addSubview(indicator)
            NSLayoutConstraint.activate([indicator.centerXAnchor.constraint(equalTo: centerXAnchor),
                                         indicator.centerYAnchor.constraint(equalTo: centerYAnchor)])
            indicator.startAnimation(nil)
        }

        required init?(coder: NSCoder) { return nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func attach(to page: WKWebView) {
            guard superview !== page else { return }
            removeFromSuperview()
            committedURL = nil
            painted = false
            checking = false
            frame = page.bounds
            page.addSubview(self, positioned: .above, relativeTo: nil)
        }

        // A background window can miss the two-second frame deadline even
        // though its document is healthy. Remove the cover on time and keep
        // one passive observation. Never navigate, prolong the cover or
        // report another document's frame against this opening.
        func observeLateFrame(in window: NSWindow, page: WKWebView) {
            guard let item = page.backForwardList.currentItem, item.url == committedURL,
                  let tab = SafariTabs.selectedItem(in: window) else { return }
            let until = ContinuousClock.now.advanced(by: .seconds(65))
            page.callAsyncJavaScript("""
                if (document.readyState === "loading") {
                    await new Promise(resolve => document.addEventListener("DOMContentLoaded", resolve, {once:true}));
                }
                return await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() =>
                    resolve(document.body ? location.href : null))));
                """, arguments: [:], in: nil, in: .defaultClient) { [weak window, weak page, weak tab] result in
                guard ContinuousClock.now < until, !SafariTabs.isLeaving, let window, let page, let tab,
                      SafariTabs.openingAddress(in: window) == nil, SafariTabs.selectedItem(in: window) === tab,
                      SafariChromeHost.frontPage(in: window) === page, page.backForwardList.currentItem === item,
                      let address = try? result.get() as? String,
                      WebAddress.isSameDocument(URL(string: address), item.url) else { return }
                SupportSample.record(.frameConfirmed(window: window.windowNumber))
                SupportSample.firstFrame()
            }
        }

        func hasPainted(_ page: WKWebView, committed: URL) -> Bool {
            if committedURL != committed {
                committedURL = committed
                painted = false
                checking = false
            }
            if painted { return true }
            guard !checking else { return false }
            checking = true
            // The second animation frame comes after the browser could draw the document.
            // Use an isolated world and let the enclosing startup deadline cover a stalled site.
            page.callAsyncJavaScript("""
                return await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() =>
                    resolve(document.body && document.readyState !== "loading" ? location.href : null))));
                """, arguments: [:], in: nil, in: .defaultClient) { [weak self, weak page] result in
                guard let self, let page, self.superview === page, self.committedURL == committed else { return }
                self.checking = false
                if case .failure(let error) = result, !self.reportedFrameError {
                    self.reportedFrameError = true
                    SupportSample.record(.frameCheckFailed(window: page.window?.windowNumber ?? -1, error: .init(error)))
                }
                guard let address = try? result.get() as? String else { return }
                self.painted = WebAddress.isSameDocument(URL(string: address), committed)
            }
            return false
        }
    }

    static func load(_ address: URL, in page: WKWebView, diagnose: Bool = false) -> Bool {
        startLoad(address, in: page, diagnose: diagnose) != nil
    }

    private static func startLoad(_ address: URL, in page: WKWebView, diagnose: Bool = false) -> WKNavigation? {
        guard page.configuration.websiteDataStore === ProfileNetworkGuard.session?.dataStore else {
            SupportSample.record(.offProfileStore)
            if diagnose { log.notice("Address recovery: rejected a web view outside the profile store") }
            return nil
        }
        var navigation: WKNavigation?
        let failure = PBCatchException { navigation = page.load(URLRequest(url: address)) }
        if let failure { SupportSample.exception(failure) }
        SupportSample.record(.submitted(window: page.window?.windowNumber ?? -1, accepted: failure == nil && navigation != nil, threw: failure != nil))
        if diagnose {
            if failure != nil { log.notice("Address recovery: WebKit threw while starting navigation") }
            else if navigation == nil { log.notice("Address recovery: WebKit returned no navigation") }
        }
        return failure == nil ? navigation : nil
    }

    /// The tab's page; nil for a tab without one, and for a tab left on an address that became a
    /// download (a link to a file opened in a tab of its own): that is no page to open again.
    static func address(of item: NSObject) -> URL? {
        guard let url = statedAddress(of: item), !HostedDownloads.shared.addresses.contains(url) else { return nil }
        return url
    }

    private static func statedAddress(of item: NSObject) -> URL? {
        switch reading(for: item) {
        case .address(let name):
            let value = object(item, name)
            if let url = value as? URL { return url }
            // A tab that fails to load keeps the address it was sent to, which its web view does not.
            if let text = value as? String, !text.isEmpty { return URL(string: text) }
            return nil
        case .webView:
            return webView(of: item)?.url
        case .none:
            return nil
        }
    }

    private static func window(of item: NSObject) -> NSWindow? {
        if let window = (item as? NSTabViewItem)?.tabView?.window { return window }
        if returnsObject(item, "browserWindowController"),
           let controller = object(item, "browserWindowController") as? NSWindowController { return controller.window }
        return webView(of: item)?.window
    }

    private static func isSelected(_ item: NSObject, in window: NSWindow?) -> Bool {
        if let tab = item as? NSTabViewItem, let tabView = tab.tabView { return tabView.selectedTabViewItem === tab }
        guard let window, let page = webView(of: item) else { return false }
        return SafariChromeHost.frontPage(in: window) === page
    }

    /// A window whose tabs are the profile's: one of Safari's browser windows that is on screen or
    /// in the Dock, and the person's — not the window of a scenario's run or a WebDriver session,
    /// whose pages are the run's (as a warm-up's window, in ours, is none of the profile's tabs).
    private static func isOpen(_ window: NSWindow) -> Bool {
        SafariChromeHost.isBrowserWindow(window) && (window.isVisible || window.isMiniaturized)
            && !SafariChromeHost.isAutomationWindow(window)
    }

    /// Every tab of Safari's open windows, window by window as Safari lists them, each window's in
    /// the order its tab bar has them. A tab whose window Safari does not tell is taken for a tab
    /// of the window of the tab listed before it.
    static func tabs(excluding closing: NSWindow? = nil) -> [Tab] {
        let listed = items()
        var windows: [NSWindow?] = listed.map(window(of:))
        var last: NSWindow?
        for index in windows.indices {
            if let window = windows[index] { last = window } else { windows[index] = last }
        }
        if let first = windows.compactMap({ $0 }).first {
            for index in windows.indices where windows[index] == nil { windows[index] = first }
        }
        var read: [Tab] = []
        for (item, window) in zip(listed, windows) {
            guard let window, window !== closing, isOpen(window) else { continue }
            let title = (item as? NSTabViewItem)?.label ?? webView(of: item)?.title
            read.append(Tab(item: item, window: window, url: address(of: item), title: title,
                            isSelected: isSelected(item, in: window)))
        }
        // Each window's tabs in its tab bar's order, where the tabs say which that is.
        func place(_ tab: Tab) -> Int? {
            guard let item = tab.item as? NSTabViewItem, let index = item.tabView?.indexOfTabViewItem(item), index != NSNotFound else { return nil }
            return index
        }
        if read.allSatisfy({ place($0) != nil }) {
            var order: [ObjectIdentifier: Int] = [:]
            for tab in read {
                guard let window = tab.window else { continue }
                if order[ObjectIdentifier(window)] == nil { order[ObjectIdentifier(window)] = order.count }
            }
            read.sort { first, second in
                let one = first.window.flatMap { order[ObjectIdentifier($0)] } ?? 0
                let two = second.window.flatMap { order[ObjectIdentifier($0)] } ?? 0
                return one != two ? one < two : (place(first) ?? 0) < (place(second) ?? 0)
            }
        }
        return read
    }

    enum Coverage {
        case complete, partial, legacy

        func canSave(_ filtered: OpenTabs, previouslyComplete: Bool) -> Bool {
            switch self {
            case .complete: return true
            case .partial: return false
            // Safari can report one foreground window containing only a blank
            // placeholder after losing its selection. Test the filtered pages.
            case .legacy: return !previouslyComplete && !filtered.windows.isEmpty
            }
        }
    }

    /// What Safari's open windows hold, as a start can open it again, and whether there was a
    /// window to read at all. Read from Safari's tabs; when this Safari's tabs tell no page, from
    /// the page in front of each window.
    static func snapshot(excluding closing: NSWindow? = nil) -> (windows: [OpenTabs.Window], looked: Bool, coverage: Coverage) {
        // Each reading starts again from Safari's first name for a tab's address: a name set aside
        // once — a tab group's tab in front on its way to its page, a moment before its address is
        // set — stayed set aside for the rest of the process, every name and then the web views in
        // turn, until no tab read any page and none was kept for the next start (the sweep with real
        // input, CI runs 44012019641 and 44016597696: after an hour of tab groups made and deleted,
        // "pages - - -" before ⌘Q, one tab after the relaunch; "A new tab of Safari's did not take
        // its address" 26 times). A name that does not hold is still set aside, for this reading.
        distrusted = []
        readings = [:]
        var open = tabs(excluding: closing)
        // A name of Safari's that does not tell the page in front is not the tab's address: the
        // next one, then the tab's web view, then the windows' pages in front.
        var tried = 0
        while tried < addressGetters.count + 1, let first = open.first, !readingHolds(open), demote(first.item) {
            open = tabs(excluding: closing)
            tried += 1
        }
        if let first = open.first, readingHolds(open) {
            var told = false
            switch reading(for: first.item) {
            case .address(let name):
                source = "Safari's tabs, by their -\(name)"
                told = true
            case .webView:
                // Told by the web views only where the tabs do hand out web views.
                source = "Safari's tabs, by their web views"
                told = open.contains { webView(of: $0.item) != nil }
            case .none:
                break
            }
            if told {
                var numbers: [ObjectIdentifier: Int] = [:]
                let seen = open.map { tab -> ObservedTab in
                    let key = tab.window.map { ObjectIdentifier($0) }
                    let number = key.flatMap { numbers[$0] } ?? numbers.count
                    if let key { numbers[key] = number }
                    let url = addressForSnapshot(tab)
                    if let url, OpenTabs.isRestorable(url) {
                        knownPages.setObject(url as NSURL, forKey: tab.item)
                    } else {
                        knownPages.removeObject(forKey: tab.item)
                    }
                    // A temporary submission must never become the indefinite
                    // knownPages fallback for a later blank tab.
                    let retained = pendingAddress(for: tab) ?? url
                    return ObservedTab(window: number, url: retained, isSelected: tab.isSelected)
                }
                let coverage = trackStrips(open, excluding: closing)
                return (OpenTabs.windows(of: seen), true, coverage)
            }
        }
        let windows = NSApp.windows.filter { $0 !== closing && isOpen($0) }
        source = "the page in front of each window (this Safari's tabs tell no page)"
        let seen = windows.enumerated().map { ObservedTab(window: $0.offset, url: SafariChromeHost.frontPage(in: $0.element)?.url, isSelected: true) }
        return (OpenTabs.windows(of: seen), !windows.isEmpty, .legacy)
    }

    // Compare only the native selection and count between full reads.
    // Defer the full read (including the window server) to the coalesced
    // save. Keep the periodic foreground read for moves and older Safari builds.
    private final class StripObservation {
        weak var view: NSTabView?
        let selected: ObjectIdentifier?
        let count: Int

        @MainActor init(_ view: NSTabView) {
            self.view = view
            selected = view.selectedTabViewItem.map(ObjectIdentifier.init)
            count = view.numberOfTabViewItems
        }

        @MainActor var changed: Bool {
            guard let view else { return true }
            return count != view.numberOfTabViewItems || selected != view.selectedTabViewItem.map(ObjectIdentifier.init)
        }
    }

    private static var observed: [ObjectIdentifier: StripObservation] = [:]

    /// A partial list, including the fallback that sees just the front page,
    /// must never replace a complete strip during background saving.
    private static func trackStrips(_ tabs: [Tab], excluding closing: NSWindow?) -> Coverage {
        observed.removeAll(keepingCapacity: true)
        let windows = NSApp.windows.filter { $0 !== closing && isOpen($0) }
        var complete = !windows.isEmpty
        let grouped = Dictionary(grouping: tabs, by: { $0.window.map(ObjectIdentifier.init) })
        for window in windows {
            let key = ObjectIdentifier(window)
            guard let own = grouped[key], let view = (own.first?.item as? NSTabViewItem)?.tabView else {
                complete = false
                continue
            }
            observed[key] = StripObservation(view)
            if own.count != view.numberOfTabViewItems || !own.contains(where: \.isSelected)
                || !own.allSatisfy({ ($0.item as? NSTabViewItem)?.tabView === view }) {
                complete = false
            }
        }
        if complete { return .complete }
        return tabs.contains(where: { $0.item is NSTabViewItem }) ? .partial : .legacy
    }

    // MARK: Keeping

    private static var timer: Timer?
    /// A start is opening the tabs the profile left: what is read meanwhile is only part of them.
    private(set) static var isReopening = false
    /// A start could not open every tab the profile left (this Safari makes no tab our way): what
    /// was kept stays as it is for the next start, rather than shrinking to what did open.
    private(set) static var reopenedInPart = false
    /// The profile's last window has closed, or every window is closing for a stop: what the
    /// profile leaves open has been read, and windows on their way out are not read again.
    private(set) static var isLeaving = false

    private static var readCompleteStrip = false
    private static var watching = false
    private static var lastFullRead = 0.0

    /// Safari does not reliably send a window update when only the selected tab
    /// changes. While active, cheaply check the known tab views. The full scan
    /// still runs every five seconds for reordering and older Safari versions.
    private static func watchSelection() {
        guard timer == nil, NSApp.isActive, ProfileNetworkGuard.session?.keepsTabs == true else { return }
        let poll = Timer(timeInterval: 0.3, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard !isLeaving, !isReopening, !reopenedInPart else { return }
                if ProcessInfo.processInfo.systemUptime - lastFullRead >= 5 || observed.values.contains(where: \.changed) {
                    ProfileNetworkGuard.session?.requestTabSave()
                }
            }
        }
        poll.tolerance = 0.08
        RunLoop.main.add(poll, forMode: .common)
        timer = poll
    }

    static func follow() {
        isLeaving = false
        readCompleteStrip = false
        knownPages.removeAllObjects()
        submissions.removeAllObjects()
        provisional.removeAllObjects()
        ProfileNetworkGuard.session?.requestTabSave()
        watchSelection()
        guard !watching else { return }
        watching = true
        let center = NotificationCenter.default
        _ = center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                timer?.invalidate()
                timer = nil
                ProfileNetworkGuard.session?.requestTabSave()
            }
        }
        _ = center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                watchSelection()
                ProfileNetworkGuard.session?.requestTabSave()
            }
        }
        _ = center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ProfileNetworkGuard.session?.requestTabSave() }
        }
    }

    #if DEBUG
    // The isolated close-button test can reproduce a strip already partly
    // dismantled when willClose arrives, independently of this Safari version.
    static var shortenFinalReadForCheck = false
    #endif
    private static weak var sampledCloseWindow: NSWindow?
    private static var beforeClose: OpenTabs?

    static func discardCloseSample() {
        sampledCloseWindow = nil
        beforeClose = nil
    }

    static func captureBeforeClose(_ window: NSWindow) {
        guard let tabs = note(), tabs.windows.count == 1 else { return }
        sampledCloseWindow = window
        beforeClose = tabs
    }

    /// Reads Safari's windows and tells the profile's session what they hold (`BrowserSession`),
    /// which a stop keeps for the next start. `closing`: a window on its way out — the last one's
    /// tabs are what the profile leaves (`isLast`), another one's are gone with it.
    ///
    /// Nothing is told while the setting is off (a stop then forgets what was kept), while a start
    /// is still opening tabs or could not open them all, or when there was no window to read. The
    /// last window may have let its tabs go by the time its closing is heard: read empty then,
    /// what was read a moment before stands. `leaving`: every window is about to be closed for a
    /// stop — read now, and not again as they go.
    @discardableResult
    static func note(closing: NSWindow? = nil, isLast: Bool = false, leaving: Bool = false) -> OpenTabs? {
        guard SafariChromeHost.isHosting, !isLeaving else { return nil }
        defer {
            if closing != nil || leaving { discardCloseSample() }
            if isLast || leaving {
                isLeaving = true
                timer?.invalidate()
                timer = nil
                observed.removeAll()
            }
        }
        guard !isReopening, !reopenedInPart, BrowsingPreferences.current.restoreTabs,
              let session = ProfileNetworkGuard.session else { return nil }
        // If the close notification sees no window, or only a partial strip,
        // finishSavingTabs still needs the complete sample from the button.
        let pressed = isLast && closing != nil && sampledCloseWindow === closing ? beforeClose : nil
        if let pressed { session.keepOpenTabs(pressed) }
        lastFullRead = ProcessInfo.processInfo.systemUptime
        let read = snapshot(excluding: isLast ? nil : closing)
        guard read.looked else { return nil }
        #if DEBUG
        let windows: [OpenTabs.Window]
        if isLast, shortenFinalReadForCheck, read.windows.count == 1, read.windows[0].tabs.count == 7 {
            windows = [.init(tabs: Array(read.windows[0].tabs.prefix(4)))]
            NSLog("Fixture simulated a late four-tab read")
        } else {
            windows = read.windows
        }
        #else
        let windows = read.windows
        #endif
        let tabs = OpenTabs(windows: windows)
        guard read.coverage.canSave(tabs, previouslyComplete: readCompleteStrip) else { return nil }
        if read.coverage == .complete { readCompleteStrip = true }
        if let pressed, pressed.windows[0].tabs.count > (tabs.windows.first?.tabs.count ?? 0) {
            return pressed
        }
        if isLast, tabs.windows.isEmpty { return nil }
        session.keepOpenTabs(tabs)
        if closing != nil, !isLast { session.requestTabSave() }
        return read.coverage == .complete ? tabs : nil
    }

    // MARK: Opening

    /// What the last of Safari's actions sent from here threw, if one did (the self-test reads it).
    private(set) static var lastException: String?

    /// One of Safari's menu actions sent to `window` as its menu item sends it — to the item's own
    /// target where the menu names one, else to whatever in the window's responder chain takes it
    /// — whichever window has the keyboard: a start's tabs are opened while the app may not be in
    /// front, when an action sent to nobody in particular finds no window to go to. False when
    /// nothing takes any of `names`.
    @discardableResult
    static func send(_ names: [String], to window: NSWindow) -> Bool {
        for selectorName in names {
            let action = NSSelectorFromString(selectorName)
            let item = NSApp.mainMenu.flatMap { menuItem(with: action, in: $0) }
            var named: AnyObject?
            if let own = item?.target, own.responds(to: action) { named = own }
            guard let target = named ?? responder(to: action, in: window, sender: item) else { continue }
            var taken = false
            if let exception = PBCatchException({ taken = NSApp.sendAction(action, to: target, from: item) }) {
                log.error("Safari's \(selectorName, privacy: .public) threw \(exception.name.rawValue, privacy: .public)")
                lastException = "\(exception.name.rawValue): \(LogRedaction.exceptionReason(exception.reason ?? ""))"
                continue
            }
            if taken { return true }
        }
        return false
    }

    /// What takes `action` in `window`, in the order AppKit asks: the first responder and those
    /// after it, the window, its delegate, its controller and document, the application and its
    /// delegate — each for itself, then for whom it names to take the action in its place; and,
    /// with none of them, whoever AppKit itself finds from the window that has the keyboard.
    private static func responder(to action: Selector, in window: NSWindow, sender: Any?) -> AnyObject? {
        var chain: [AnyObject] = []
        var next: NSResponder? = window.firstResponder
        while let responder = next, chain.count < 64 {
            chain.append(responder)
            next = responder.nextResponder
        }
        chain.append(window)
        if let delegate = window.delegate { chain.append(delegate) }
        if let controller = window.windowController {
            chain.append(controller)
            if let document = controller.document { chain.append(document as AnyObject) }
        }
        chain.append(NSApp)
        if let delegate = NSApp.delegate { chain.append(delegate) }
        for candidate in chain {
            if candidate.responds(to: action) { return candidate }
            if let responder = candidate as? NSResponder, let named = responder.supplementalTarget(forAction: action, sender: sender) {
                return named as AnyObject
            }
        }
        return NSApp.target(forAction: action, to: nil, from: sender).map { $0 as AnyObject }
    }

    private static func menuItem(with action: Selector, in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items {
            if item.action == action { return item }
            if let found = item.submenu.flatMap({ menuItem(with: action, in: $0) }) { return found }
        }
        return nil
    }

    /// A new tab of `window` on `address`, after its last one, as File › New Tab at End and the
    /// address bar make it. False when this Safari makes no tab that way, or the tab does not take
    /// the address.
    @discardableResult
    static func openTab(_ address: URL, in window: NSWindow, while shouldContinue: (NSObject?) -> Bool = { _ in true }) async -> Bool {
        await openTabResult(address, in: window, while: shouldContinue) == .started
    }

    enum TabLoad { case started, refused, cancelled, unconfirmed }

    static func openTabResult(_ address: URL, in window: NSWindow, recovering: Bool = false,
                              while shouldContinue: (NSObject?) -> Bool) async -> TabLoad {
        guard shouldContinue(nil) else { return .cancelled }
        let before = Set(items().map { ObjectIdentifier($0) })
        guard send(["newTabAtEndFromFileMenu:", "newTabFromFileMenu:"], to: window) else {
            log.error("Safari's window took no New Tab")
            return .refused
        }
        // Safari makes the tab as the action runs; a few turns of the run loop all the same.
        for _ in 0..<20 {
            guard !Task.isCancelled, shouldContinue(nil) else { return .cancelled }
            let selected = selectedItem(in: window)
            if let tab = items().last(where: { item in
                !before.contains(ObjectIdentifier(item)) && (item === selected || Self.window(of: item) === window)
            }) {
                return await send(tab, to: address, in: window, recovering: recovering, while: { shouldContinue(tab) })
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        log.error("Safari's New Tab made no tab")
        return .refused
    }

    /// Wait for the new tab's WebKit page. The URL on the tab item can change while the
    /// document still shows Favorites, even if the previous and requested paths share a host.
    private static func send(_ tab: NSObject, to address: URL, in window: NSWindow, recovering: Bool,
                             while shouldContinue: () -> Bool) async -> TabLoad {
        var submittedPage: WKWebView?
        var nativeRequested = false
        var initialURL: URL?
        for attempt in 0...8 {
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 150 : 400))
            guard !Task.isCancelled, shouldContinue() else { return .cancelled }
            guard let page = openingPage(in: window, tab: tab), !recovering || page.window === window else {
                if attempt == 0 { nativeRequested = SafariChrome.load(address, in: tab) }
                continue
            }
            if nativeRequested, page.isLoading {
                // The pending request was handed from Safari to the tab's newly attached view.
                submittedPage = page
            }
            // A provisional URL may already match on a view that has never loaded.
            if page.isLoading && page.url == address { return .started }
            let committed = page.backForwardList.currentItem?.url
            if let committed {
                if committed == address { return .started }
                if (submittedPage != nil || nativeRequested), committed != initialURL,
                   OpenTabs.isRestorable(committed) { return .started }
            }
            // Safari can swap views while navigating. Follow the tab without submitting
            // the request again once either path has accepted it.
            guard submittedPage == nil, !nativeRequested else { continue }
            initialURL = committed
            if load(address, in: page) {
                submittedPage = page
            } else if recovering, page.window === window, selectedItem(in: window) === tab, shouldContinue() {
                // WebKit refused the request outright. Use Safari's native navigation
                // in this same profile tab once, without opening another window.
                nativeRequested = SafariChrome.load(address, in: tab)
                if !nativeRequested { return .refused }
            }
        }
        if submittedPage?.isLoading == true { return .started }
        // Never resend a request WebKit accepted, even if the response was
        // a download, a redirect or a network failure without a history item.
        if submittedPage != nil || nativeRequested { return .unconfirmed }
        log.error("A new tab of Safari's did not take its address")
        return .refused
    }

    /// The tab of `window` that is `wanted` in its tab bar brought in front, by Window › Show Next
    /// Tab or Show Previous Tab, pressed as few times as it takes.
    private static func show(tab wanted: Int, in window: NSWindow) {
        let own = tabs().filter { $0.window === window }
        guard let current = own.firstIndex(where: \.isSelected) else { return }
        let steps = OpenTabs.selectionSteps(from: current, to: wanted, count: own.count)
        for _ in 0..<steps.presses {
            guard send([steps.forward ? "selectNextTab:" : "selectPreviousTab:"], to: window) else { return }
        }
    }

    // MARK: Restoring a saved strip

    /// An address still being opened belongs to the tab, not its position or title.
    /// A snapshot during loading must retain it. A closed tab drops out naturally.
    /// Never use the saved address as evidence of what page is actually on screen.
    // One temporarily unreadable item must not discard new tabs added since
    // the previous save. Only consult the address while that exact item is
    // still present. Closing a tab or leaving for an internal page forgets it.
    private static let knownPages = NSMapTable<NSObject, NSURL>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    private static let restoringAddresses = NSMapTable<NSObject, NSURL>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)

    // A new tab can still report Safari's start page after Return, especially
    // when the user immediately switches tabs. Keep an explicit submission on
    // that exact live item only. Never infer a URL from unsubmitted editor text.
    private final class Submission {
        let url: URL
        let initial: URL?
        let until = ContinuousClock.now.advanced(by: .seconds(15))
        init(_ url: URL, initial: URL?) { self.url = url; self.initial = initial }
    }

    private static let submissions = NSMapTable<NSObject, Submission>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)

    // A link, bookmark or native field action can bypass the Return handler.
    // Remember the first provisional web navigation on the view itself, even
    // if Safari briefly reports the start page again after switching tabs.
    private static let provisional = NSMapTable<WKWebView, Submission>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)

    static func navigationChanged(in page: WKWebView, from previous: URL?) {
        guard SafariChromeHost.isHosting, ProfileNetworkGuard.session?.keepsTabs == true,
              BrowsingPreferences.current.restoreTabs else { return }
        let prior = provisional.object(forKey: page)
        guard let url = page.url, OpenTabs.isRestorable(url) else {
            if let current = page.url, current != prior?.initial { provisional.removeObject(forKey: page) }
            return
        }
        guard url.user == nil, url.password == nil,
              (page.backForwardList.currentItem?.url).map(OpenTabs.isRestorable) != true else {
            provisional.removeObject(forKey: page)
            return
        }
        provisional.setObject(Submission(url, initial: prior?.initial ?? previous), forKey: page)
    }

    static func navigationCommitted(in page: WKWebView) {
        provisional.removeObject(forKey: page)
    }

    static func submitted(_ url: URL, in window: NSWindow) {
        guard ProfileNetworkGuard.session?.keepsTabs == true, BrowsingPreferences.current.restoreTabs,
              let item = selectedItem(in: window) else { return }
        submissions.removeObject(forKey: item)
        guard OpenTabs.isRestorable(url), url.user == nil, url.password == nil,
              !HostedDownloads.shared.addresses.contains(url) else { return }
        let initial = statedAddress(of: item) ?? webView(of: item)?.url
        guard initial.map(OpenTabs.isRestorable) != true,
              (webView(of: item)?.backForwardList.currentItem?.url).map(OpenTabs.isRestorable) != true else { return }
        submissions.setObject(Submission(url, initial: initial), forKey: item)
        ProfileNetworkGuard.session?.requestTabSave()
    }

    private static func pendingAddress(for tab: Tab) -> URL? {
        let submitted = submissions.object(forKey: tab.item)
        guard submitted != nil || provisional.count > 0 else { return nil }
        if tab.url.map(OpenTabs.isRestorable) == true {
            if submitted != nil, let page = webView(of: tab.item), page.backForwardList.currentItem?.url == tab.url {
                submissions.removeObject(forKey: tab.item)
            }
            return nil
        }
        let page = webView(of: tab.item)
        guard let pending = page.flatMap({ provisional.object(forKey: $0) }) ?? submitted else { return nil }
        let downloads = HostedDownloads.shared.addresses
        guard ContinuousClock.now < pending.until, !downloads.contains(pending.url),
              tab.url == nil || tab.url == pending.initial else {
            submissions.removeObject(forKey: tab.item)
            if let page { provisional.removeObject(forKey: page) }
            return nil
        }
        if let live = page?.url, OpenTabs.isRestorable(live) {
            if page?.backForwardList.currentItem?.url == live { submissions.removeObject(forKey: tab.item) }
            return downloads.contains(live) ? nil : live
        }
        if (page?.backForwardList.currentItem?.url).map(OpenTabs.isRestorable) == true {
            submissions.removeObject(forKey: tab.item)
            return nil
        }
        return pending.url
    }

    private static func addressForSnapshot(_ tab: Tab) -> URL? {
        let downloads = HostedDownloads.shared.addresses
        let saved = restoringAddresses.object(forKey: tab.item) as URL?
        if let url = tab.url, OpenTabs.isRestorable(url) {
            // Safari can publish a provisional URL, then briefly report no URL
            // when another tab is selected. Only retire the queued address once
            // WebKit has committed the page. A background read must not consume
            // the fallback needed by the next read.
            if saved != nil, webView(of: tab.item)?.backForwardList.currentItem?.url == url {
                restoringAddresses.removeObject(forKey: tab.item)
            }
            return url
        }
        if let address = statedAddress(of: tab.item), downloads.contains(address) {
            restoringAddresses.removeObject(forKey: tab.item)
            return nil
        }
        if let saved {
            guard !downloads.contains(saved) else {
                restoringAddresses.removeObject(forKey: tab.item)
                return nil
            }
            return saved
        }
        // Respect explicit non-web destinations, including the start page.
        guard tab.url == nil else { return tab.url }
        // The getter that worked for the foreground tab may still be empty
        // for a newly submitted background navigation.
        for name in addressGetters where !distrusted.contains(name) {
            let value = object(tab.item, name)
            let url = (value as? URL) ?? (value as? String).flatMap { URL(string: $0) }
            if let url, OpenTabs.isRestorable(url) { return downloads.contains(url) ? nil : url }
        }
        if let page = webView(of: tab.item), let url = page.url,
           OpenTabs.isRestorable(url), page.isLoading || page.backForwardList.currentItem?.url == url {
            return downloads.contains(url) ? nil : url
        }
        guard let known = knownPages.object(forKey: tab.item) as URL?, !downloads.contains(known) else { return nil }
        return known
    }

    private final class PendingPage {
        weak var item: NSTabViewItem?
        let address: URL

        @MainActor
        var selected: Bool {
            guard let item else { return false }
            return item.tabView?.selectedTabViewItem === item
        }

        init(_ item: NSTabViewItem, _ address: URL) {
            self.item = item
            self.address = address
        }
    }

    private struct Strip {
        let window: NSWindow
        let items: [NSTabViewItem]
        let saved: OpenTabs.Window
    }

    /// Safari attaches the web views on the following turns of the main loop.
    /// Once the strip has settled, select by item identity.
    /// Repeated Next Tab commands can coalesce and land on the wrong page.
    private static func assemble(_ saved: OpenTabs.Window, in window: NSWindow) -> Strip? {
        guard let first = selectedItem(in: window) as? NSTabViewItem,
              let strip = first.tabView, strip.numberOfTabViewItems == 1 else { return nil }
        var made = [first]
        for _ in saved.tabs.dropFirst() {
            guard send(["newTabAtEndFromFileMenu:", "newTabFromFileMenu:"], to: window),
                  strip.numberOfTabViewItems == made.count + 1 else { break }
            made.append(strip.tabViewItem(at: made.count))
        }
        for (item, address) in zip(made, saved.tabs) {
            restoringAddresses.setObject(address as NSURL, forKey: item)
        }
        return Strip(window: window, items: made, saved: saved)
    }

    /// A menu action can return while Safari is still selecting the new tabs.
    /// Wait as before unless the last selection and every profile page are in place.
    /// Reading existing views here must never create a page or start a request.
    private static func readyToSelect(_ strips: [Strip]) -> Bool {
        guard let store = ProfileNetworkGuard.session?.dataStore else { return false }
        return strips.allSatisfy { strip in
            guard strip.items.count == strip.saved.tabs.count, let last = strip.items.last,
                  let view = last.tabView, view.selectedTabViewItem === last else { return false }
            return strip.items.allSatisfy { item in
                item.tabView === view && existingProfilePage(of: item, in: store) != nil
            }
        }
    }

    /// Only the brief construction of the tab strip is hidden. Network delays
    /// never hold the window back. Older Safari versions keep the menu path.
    static func reopen(_ windows: [OpenTabs.Window], first: NSWindow) {
        guard let leading = windows.first, let address = leading.tabs.first else { return }
        let assemblyStarted = ContinuousClock.now
        #if DEBUG
        FirstTabPresentation.mark("assemble")
        #endif
        isReopening = true
        reopenedInPart = false
        guard let main = assemble(leading, in: first) else {
            first.ignoresMouseEvents = false
            first.alphaValue = 1
            startWebPage(address, in: first)
            reopenUsingMenus(windows, first: first)
            return
        }
        var strips = [main]
        for saved in windows.dropFirst() {
            guard let controller = SafariChromeHost.openForTabRestore(), let window = controller.window else { break }
            controller.showWindow(nil)
            SafariProfileMarker.mark(window)
            guard let strip = assemble(saved, in: window) else {
                if let address = saved.tabs.first { startWebPage(address, in: window) }
                window.ignoresMouseEvents = false
                window.alphaValue = 1
                break
            }
            strips.append(strip)
        }
        #if DEBUG
        FirstTabPresentation.mark("assembled")
        #endif
        reopenedInPart = strips.count != windows.count || strips.contains { $0.items.count != $0.saved.tabs.count }
        SupportSample.record(.tabsAssembled(windows: strips.count, tabs: strips.reduce(0) { $0 + $1.items.count },
                                              partial: reopenedInPart))
        let resumePreviews = reopenedInPart ? nil : SafariRestorePreviews.skipBlankPreviews(in: strips.map(\.window))
        Task { @MainActor in
            #if DEBUG
            FirstTabPresentation.mark("resumed")
            #endif
            if !readyToSelect(strips) {
                #if DEBUG
                FirstTabPresentation.mark("settling")
                #endif
                try? await Task.sleep(for: .milliseconds(160))
            }
            #if DEBUG
            FirstTabPresentation.mark("select")
            #endif
            var pages: [PendingPage] = []
            if !isLeaving {
                for strip in strips where isOpen(strip.window) {
                    if strip.items.indices.contains(strip.saved.selected) {
                        let item = strip.items[strip.saved.selected]
                        if let view = item.tabView {
                            _ = PBCatchException { view.selectTabViewItem(item) }
                            if view.selectedTabViewItem !== item { show(tab: strip.saved.selected, in: strip.window) }
                        }
                    }
                    for index in strip.saved.loadOrder(restoredCount: strip.items.count) {
                        pages.append(PendingPage(strip.items[index], strip.saved.tabs[index]))
                    }
                }
                // Safari 26 can leave the key window unset while ordering the
                // transparent windows. Restore their relative order before they
                // become interactive. Never activate over another app or take
                // the key from a window outside this restore.
                if strips.count > 1, isOpen(first) {
                    for (front, back) in zip(strips, strips.dropFirst()) where isOpen(front.window) && isOpen(back.window) {
                        back.window.order(.below, relativeTo: front.window.windowNumber)
                    }
                    if NSApp.isActive, NSApp.keyWindow == nil || strips.contains(where: { $0.window === NSApp.keyWindow }) {
                        first.makeKey()
                    }
                }
            }
            resumePreviews?()
            if !isLeaving {
                loadRestoredPages(pages, preparation: assemblyStarted.duration(to: .now))
            }
            for strip in strips {
                strip.window.ignoresMouseEvents = false
                strip.window.alphaValue = 1
                #if DEBUG
                FirstTabPresentation.shown(strip.window)
                #endif
            }
            isReopening = false
            ProfileNetworkGuard.session?.requestTabSave()
        }
    }

    /// Bound background navigations across all windows. Selection always has
    /// priority. No operation in this queue activates a tab or raises a window.
    private static func loadRestoredPages(_ pages: [PendingPage], preparation: Duration) {
        let loading = NSHashTable<WKWebView>.weakObjects()
        // Start the visible pages before revealing the windows. No network wait.
        var pending: [PendingPage] = []
        for entry in pages {
            if entry.selected { submit(entry, tracking: loading) }
            else { pending.append(entry) }
        }
        let first = pages.first(where: { $0.selected })?.item
        // Slow strip preparation is a signal that WebKit may also need time
        // to start its first process. This is a ceiling, never a fixed delay.
        // A commit releases the queue immediately and user selections bypass it.
        // With 135 tabs under CPU load, the first request took almost seven
        // seconds to reach loopback after a three-second assembly. Allow that
        // startup cost without extending the eight-second cap for a stalled site.
        let budget = min(Duration.seconds(8), max(.seconds(2), preparation * 3))
        let pacing = RestoredPagePacing(first: first.flatMap { webView(of: $0) } ?? loading.allObjects.first,
                                        maximumWait: budget)
        Task { @MainActor in
            while !pending.isEmpty && !isLeaving {
                try? await Task.sleep(for: .milliseconds(60))
                guard !isLeaving else { return }
                pending.removeAll { $0.item?.tabView == nil }
                if let chosen = pending.firstIndex(where: { $0.selected }) {
                    submit(pending.remove(at: chosen), tracking: loading)
                } else if !pending.isEmpty, pacing.allowsBackground(loading.allObjects) {
                    submit(pending.removeFirst(), tracking: loading)
                }
            }
        }
    }

    private static func submit(_ entry: PendingPage, tracking loading: NSHashTable<WKWebView>) {
        guard let item = entry.item, let window = item.tabView?.window, isOpen(window),
              canLoadRestoredAddress(entry, in: item) else { return }
        // Submit to the saved item before revealing the strip. A quick switch can
        // otherwise cancel the window's startup task before it submits anything,
        // after the selected item has already left the background queue.
        guard let store = ProfileNetworkGuard.session?.dataStore else { return }
        if let page = existingProfilePage(of: item, in: store) {
            if let live = page.url, OpenTabs.isRestorable(live),
               live != entry.address || page.isLoading || page.backForwardList.currentItem?.url == live { return }
            if let navigation = startLoad(entry.address, in: page) {
                loading.add(page)
                if entry.selected {
                    startWebPage(entry.address, in: window, restored: (item, page, navigation))
                    return
                }
            } else { _ = SafariChrome.load(entry.address, in: item) }
        } else {
            _ = SafariChrome.load(entry.address, in: item)
        }

        // Safari can accept a request just before replacing the selected tab's
        // provisional start page. Give the original item a chance to take its
        // address once its profile web view is attached, without moving focus.
        Task { @MainActor [weak item, weak window] in
            for _ in 0..<6 {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, !isLeaving, let item, let window, item.tabView?.window === window,
                      isOpen(window), canLoadRestoredAddress(entry, in: item) else { return }
                guard let page = existingProfilePage(of: item, in: store) else { continue }
                if page.url.map(OpenTabs.isRestorable) == true ||
                    (page.backForwardList.currentItem?.url).map(OpenTabs.isRestorable) == true { return }
                if page.isLoading { continue }
                if loading.allObjects.lazy.filter({ $0.isLoading }).prefix(3).count >= 3 { continue }
                if startLoad(entry.address, in: page) != nil { loading.add(page) }
            }
        }
    }

    private static func canLoadRestoredAddress(_ entry: PendingPage, in item: NSTabViewItem) -> Bool {
        guard restoringAddresses.object(forKey: item) as URL? == entry.address,
              AddressBarCommit.current?.initialTabID != ObjectIdentifier(item) else { return false }
        // The item can already report the saved address while its page is still blank.
        let stated = statedAddress(of: item)
        return stated == entry.address || stated.map(OpenTabs.isRestorable) != true
    }

    /// Opens what the profile left open, after its first window came up on the first of its
    /// pages: that window's other tabs, then the other windows with theirs, each with the tab that
    /// was shown in front; the first window ends in front, as it began. The windows are not read
    /// for keeping until every tab is there.
    private static func reopenUsingMenus(_ windows: [OpenTabs.Window], first: NSWindow) {
        guard let leading = windows.first, leading.tabs.count > 1 || windows.count > 1 else { return }
        isReopening = true
        Task { @MainActor in
            defer {
                isReopening = false
                ProfileNetworkGuard.session?.requestTabSave()
            }
            var opened = 1
            var complete = true
            for (index, kept) in windows.enumerated() {
                var window: NSWindow? = first
                if index > 0 {
                    let controller = SafariChrome.openWindow(address: kept.tabs.first)
                    controller?.showWindow(nil)
                    if let opened = controller?.window { SafariProfileMarker.mark(opened) }
                    window = controller?.window
                    if window != nil { opened += 1 }
                }
                guard let window else {
                    complete = false
                    break
                }
                var all = true
                for address in kept.tabs.dropFirst() {
                    guard await openTab(address, in: window) else {
                        all = false
                        break
                    }
                    opened += 1
                }
                guard all else {
                    complete = false
                    break
                }
                show(tab: kept.selected, in: window)
            }
            if windows.count > 1 { first.makeKeyAndOrderFront(nil) }
            let total = windows.reduce(0) { $0 + $1.tabs.count }
            if complete {
                log.notice("The profile's tabs are open again: \(opened) of \(total)")
            } else {
                reopenedInPart = true
                log.error("Not every tab the profile left could be opened in Safari's window: \(opened) of \(total)")
            }
        }
    }
}
