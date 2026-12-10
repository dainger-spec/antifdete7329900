import AppKit
import BrowserCore
import Foundation
import ObjCExceptions
import WebKit

/// What the self-test does to a profile's window from inside the profile's own process, and what
/// the window then shows (`ProfileCommand.lookAtWindow`). The window's controls are pressed the way
/// VoiceOver presses them — the accessibility element found by its identifier is told to press —
/// so a control that is not in the window, or hidden, cannot be pressed; a menu's shortcut goes
/// through the menu bar as the key would; a search is typed into the address bar's field editor
/// and ended with Return. Sent by the self-test only, never by the app.
enum WindowProbeAction: Codable, Equatable {
    case describe
    case describeBrowser
    #if DEBUG
    /// Observe restoration without activating the window. Optionally select or close a test tab.
    case clickFixtureClose(shortRead: Bool)
    case appendLocalTab(String, checkSubmission: Bool, native: Bool)
    case checkFocus(minimize: Bool)
    case tabLayout(select: Int?, close: Bool, measure: Bool = false)
    enum EditStep: String, Codable { case begin, otherWindow, check }
    case restoreInput(EditStep)
    #endif
    /// The control whose accessibility identifier this is.
    case press(String)
    /// ⌘ and this key, through the menu bar.
    case shortcut(String)
    case safariPreferences
    /// Typed into the window's address bar, then Return.
    case search(String)
    /// A picture of the window's content as it is drawn now (PNG, base64), for a person to look at.
    case picture
    /// The same profile window including its native Safari toolbar, for design review.
    case safariWindowPicture
    /// Every editing and browsing action a person takes in a browser window, done as the key
    /// presses it, and what came of it, one line each in `detail` (`WindowAudit`). `withoutMenu`:
    /// with the menu bar emptied first, as a process had none before d4cb4ed (0.1.4) — the control.
    case audit(withoutMenu: Bool)
    /// A new tab on this address, after the window's last one: in Safari's window as File › New Tab
    /// at End and the address bar make one (`SafariTabs.openTab`), in ours as ⌘T and the address do.
    case openTab(String)
    /// File > Close Tab with another tab open.
    case closeSelectedTab
    /// The profile's downloads as View › Show Downloads lists them, in `detail`; found when the
    /// menu bar's item is routed to that list (`HostedDownloads`).
    case downloads
    /// The page in front goes to this address, as a link on it would send it (the web view's own
    /// load): a link to a file, say.
    case go(String)
    /// What the page in front measures of its window and screen, in `detail`, with the window's
    /// title and whether it carries the profile's chip (`SafariProfileMarker`).
    case measure
    /// The profile's name and colour taken out of Safari's windows (false) or put back (true): what
    /// a page measures is compared between the two.
    case marker(Bool)
    case connectionPanel(width: Int, picture: Bool)
    case refreshConnection
    case delayedConnectionRefresh(afterHeaders: Bool, leaveOpen: Bool, run: String)
    /// Typed into the window's address bar one key press at a time, as a person types, and nothing
    /// pressed after: what the field holds then and every exception thrown meanwhile, as JSON in
    /// `detail` (`AddressBarTyping`).
    case typeInAddressBar(String)
    /// Typed into the window's address bar as `typeInAddressBar` types, then — with `firstCompletion`,
    /// after the Down arrow, as a person picks the completion list's first row — a real Return,
    /// key-down and key-up, sent to the window: what the field held, what the front tab went to, and
    /// what was thrown and done on the way, as JSON in `detail` (`AddressBarTyping.Entered`).
    case enterInAddressBar(String, firstCompletion: Bool)
    case addressBarRecovery
    case coldTabNavigation(String, waitForTimeout: Bool)
    case googleStartupPage
    #if DEBUG
    case firstGoogleSearch(String)
    case checkNewTabButton
    case earlyEntry(URL, reopening: Bool)
    #endif
    /// Safari's stores in the profile's home as they stand, opened read-only, the files there and
    /// where Safari's path getters pointed, as JSON in `detail` (`SafariStores.Report`).
    case safariStores
}

#if DEBUG
/// Observe inside the disposable profile, before the parent can poll the window.
/// Keep the earliest visible sample, either from a window notification or
/// immediately after showing the strip. This measures state before compositing.
@MainActor
final class FirstTabPresentation: NSObject {
    private static var current: FirstTabPresentation?
    private var samples: [ObjectIdentifier: [Int]] = [:]
    private var reading = false
    private var times: [String: TimeInterval] = [:]
    static var milestones: [String: TimeInterval]? { current?.times }

    static func mark(_ name: String) {
        guard let current, current.times[name] == nil else { return }
        current.times[name] = ProcessInfo.processInfo.systemUptime
    }
    static var layouts: [[Int]] { current.map { Array($0.samples.values) } ?? [] }

    static func watch() {
        let center = NotificationCenter.default
        if let current { center.removeObserver(current) }
        let observer = FirstTabPresentation()
        current = observer
        mark("open")
        for event in [NSWindow.didChangeOcclusionStateNotification,
                      NSWindow.didBecomeKeyNotification, NSWindow.didUpdateNotification] {
            center.addObserver(observer, selector: #selector(record(_:)), name: event, object: nil)
        }
    }

    // The parent can stop the profile before AppKit posts its first update.
    static func shown(_ window: NSWindow?) { current?.sample(window) }

    @objc private func record(_ event: Notification) { sample(event.object as? NSWindow) }

    private func sample(_ candidate: NSWindow?) {
        guard !reading, let window = candidate, window.isVisible,
              !window.isMiniaturized, window.alphaValue > 0 else { return }
        let id = ObjectIdentifier(window)
        guard samples[id] == nil else { return }
        reading = true
        defer { reading = false }
        if let controller = window.windowController as? BrowserWindowController {
            Self.mark("visible")
            samples[id] = [controller.tabCount, controller.selectedTabIndex]
        } else if SafariChromeHost.isBrowserWindow(window) {
            Self.mark("visible")
            let tabs = SafariTabs.tabs().filter { $0.window === window }
            samples[id] = [tabs.count, tabs.firstIndex(where: \.isSelected) ?? -1]
        }
    }
}
#endif

struct WindowLook: Codable, Equatable {
    #if DEBUG
    var firstTabLayouts: [[Int]]?
    var tabProcesses: [pid_t]?
    var tabMilestones: [String: TimeInterval]?
    #endif
    var action = ""
    /// The action found what it acts on (the control, the menu item, the address bar).
    var found = false
    var detail = ""
    var hostsSafariChrome = false
    /// In our window: its tabs and the selected one.
    var tabs = -1
    var selected = -1
    var urls: [String] = []
    /// In Safari's window: how its tabs' pages were read (`SafariTabs.source`).
    var tabsSource = ""
    /// The window's title, and whether the window says whose it is: by its title, by the chip in
    /// its toolbar (`SafariProfileMarker`).
    var windowTitle = ""
    var windowMenuTitle: String?
    var titleNamesProfile = false
    var hasProfileChip = false
    /// The accessibility identifiers of the window's controls that are shown.
    var controls: [String] = []
    var hasAttachedSheet: Bool?
    /// The menu bar's items with a ⌘ shortcut: "⌘T New Tab".
    var menuItems: [String] = []
    var panelProxyMilliseconds: Int?
    var picture: String?
}

@MainActor
enum WindowProbe {
    #if DEBUG
    // In a disposable fixture, hold the first Favorites policy decision until
    // Return and the switch. Safari can then commit its real start document
    // after submission, regardless of how fast this Mac normally draws it.
    private static var holdingStartPage = false
    private static var resumeStartPage: (() -> Void)?

    nonisolated static func holdStartPage(_ asked: AnyObject?, resume: @escaping () -> Void) -> Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated {
            guard holdingStartPage, resumeStartPage == nil,
                  let action = asked as? WKNavigationAction, action.request.url?.scheme == "favorites" else { return false }
            resumeStartPage = resume
            return true
        }
    }
    #endif

    // Only explicit startup checks use this in-memory sample. A committed
    // URL and a populated DOM can coexist with a white view. Never save or export pixels.
    private static func hasPaintedContent(_ page: WKWebView) async -> Bool {
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 240
        guard let image = try? await page.takeSnapshot(configuration: config),
              let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data) else { return false }
        var levels = Set<Int>()
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                levels.insert(Int((c.redComponent + c.greenComponent + c.blueComponent) * 10))
                if levels.count > 4 { return true }
            }
        }
        return false
    }

    #if DEBUG
    /// Reproduce the first action from two support stacks. Posting the down/up
    /// pair exercises AppKit tracking, Safari's toolbar action and the run loop.
    /// Sending the File menu action directly misses this failure path.
    private static func checkNewTabButton(in window: NSWindow, store: WKWebsiteDataStore) async -> (Bool, String) {
        func button(in view: NSView) -> NSButton? {
            if let button = view as? NSButton { return button }
            for child in view.subviews {
                if let result = button(in: child) { return result }
            }
            return nil
        }
        guard let page = SafariChromeHost.frontPage(in: window), page.configuration.websiteDataStore === store,
              AddressBarTyping.hasSingleStartupTab(in: window, page: page),
              let original = SafariTabs.selectedItem(in: window) as? NSTabViewItem, let strip = original.tabView,
              let address = page.backForwardList.currentItem?.url,
              let item = window.toolbar?.items.first(where: { $0.itemIdentifier.rawValue == "NewTabToolbarIdentifier" }),
              let view = item.view, let plus = button(in: view), plus.window === window, plus.isEnabled
        else { return (false, "missing first tab or native New Tab button") }
        window.makeKeyAndOrderFront(nil)
        let point = plus.convert(NSPoint(x: plus.bounds.midX, y: plus.bounds.midY), to: nil)
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0)
            else { return (false, "could not create toolbar gesture") }
            NSApp.postEvent(event, atStart: false)
        }
        for _ in 0..<100 {
            if strip.numberOfTabViewItems == 2, let selected = strip.selectedTabViewItem, selected !== original { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard strip.numberOfTabViewItems == 2, strip.tabViewItems.contains(original),
              let selected = strip.selectedTabViewItem, selected !== original,
              SafariTabs.selectedItem(in: window) === selected, SafariChrome.noticesPresented == 0
        else { return (false, "New Tab failed to select a second tab without a notice") }
        strip.selectTabViewItem(original)
        for _ in 0..<100 {
            if SafariChromeHost.frontPage(in: window) === page, page.backForwardList.currentItem?.url == address,
               (try? await page.evaluateJavaScript("!!document.body.innerText.trim()") as? Bool) == true,
               await hasPaintedContent(page), SafariChromeHost.frontPage(in: window) === page,
               strip.numberOfTabViewItems == 2, SafariTabs.selectedItem(in: window) === original,
               SafariChrome.noticesPresented == 0, window.attachedSheet == nil, NSApp.modalWindow == nil {
                return (true, "New Tab preserved the rendered first page")
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return (false, "first page unavailable after the toolbar click")
    }

    /// Exercise the exact late Safari callback even on machines where its timer
    /// usually fires before the first key. Escape and leaving the field must
    /// expose the real page address again. Never open the typed search.
    private static func checkEarlyCancel(_ start: URL, in window: NSWindow, field: NSTextField) async -> (Bool, String) {
        let update = NSSelectorFromString("_updateUnifiedFieldTextNowForTab:url:isSelectingNewTab:")
        guard let controller = window.windowController, let item = SafariTabs.selectedItem(in: window),
              let page = SafariChromeHost.frontPage(in: window) else { return (false, "missing native update callback") }
        let query = "swift"
        let typed = await AddressBarTyping.type(query, into: field, in: window, leaveText: true)
        guard typed.notices == 0, let editor = field.currentEditor() as? NSTextView,
              editor.string == query, page.isLoading else { return (false, "lost early search input") }
        let selection = editor.selectedRange()
        let count = AddressBarCommit.preservedOpeningUpdates
        let legacy = NSSelectorFromString("_updateUnifiedFieldTextNowIsSelectingNewTab:")
        if let method = class_getInstanceMethod(type(of: controller), update),
           let types = method_getTypeEncoding(method), String(cString: types).filter({ !$0.isNumber }) == "B@:@@B" {
            typealias Update = @convention(c) (NSObject, Selector, AnyObject?, AnyObject?, Bool) -> Bool
            let refresh = unsafeBitCast(method_getImplementation(method), to: Update.self)
            _ = refresh(controller, update, item, start as NSURL, false)
        } else if let method = class_getInstanceMethod(type(of: controller), legacy),
                  let types = method_getTypeEncoding(method), String(cString: types).filter({ !$0.isNumber }) == "B@:B" {
            typealias Update = @convention(c) (NSObject, Selector, Bool) -> Bool
            let refresh = unsafeBitCast(method_getImplementation(method), to: Update.self)
            _ = refresh(controller, legacy, false)
        } else { return (false, "missing native update callback") }
        guard AddressBarCommit.preservedOpeningUpdates == count + 1, editor.string == query,
              field.currentEditor() === editor, editor.selectedRange() == selection else {
            return (false, "late update changed the search or selection")
        }
        let cancellations = AddressBarCommit.cancelledOpeningEdits
        for event in AddressBarTyping.keyEvents(code: 53, characters: "\u{1b}", modifiers: [], in: window) {
            NSApp.postEvent(event, atStart: false)
        }
        var rendered = false
        for _ in 0..<200 {
            if page.backForwardList.currentItem?.url == start, !page.isLoading,
               !page.subviews.contains(where: { $0 is SafariTabs.FirstPageDisplay }),
               (try? await page.evaluateJavaScript("document.body.innerText") as? String) == "original",
               await hasPaintedContent(page) {
                rendered = true
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard AddressBarCommit.cancelledOpeningEdits == cancellations + 1 else {
            return (false, "Escape did not reach the provisional edit")
        }
        guard rendered else {
            let body = try? await page.evaluateJavaScript("document.body.innerText") as? String
            let covered = page.subviews.contains { $0 is SafariTabs.FirstPageDisplay }
            return (false, "cancelled edit did not render (original=\(body == "original"), committed=\(page.backForwardList.currentItem?.url == start), busy=\(page.isLoading), covered=\(covered), painted=\(await hasPaintedContent(page)))")
        }
        guard page.backForwardList.currentItem?.url == start, SafariChromeHost.frontPage(in: window) === page,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              SafariTabs.selectedItem(in: window) === item, AddressBarTyping.hasSingleStartupTab(in: window, page: page)
        else { return (false, "cancelled edit changed the window or selected page") }
        if let popup = NSClassFromString("CompletionListWindow"),
           NSApp.windows.contains(where: { $0.isVisible && $0.isKind(of: popup) }) {
            return (false, "Escape left the completion window open")
        }
        guard window.makeFirstResponder(field), let current = field.currentEditor() as? NSTextView
        else { return (false, "could not focus the address after Escape") }
        guard current.string.contains(start.lastPathComponent)
        else { return (false, "after Escape the editor had length \(current.string.count), query retained=\(current.string == query)") }
        return (true, "early search protected and cancelled")
    }
    #endif

    private static func checkLocalInspector(button: NSButton, settings: NSWindow, session: BrowserSession) async -> Bool {
        guard let page = await SafariChromeHost.openScenarioPage(session: session)?.webView,
              let browser = page.window else { return false }
        settings.makeKeyAndOrderFront(nil)
        button.performClick(nil)
        defer {
            if button.state == .on {
                settings.makeKeyAndOrderFront(nil)
                button.performClick(nil)
            }
        }
        guard page.configuration.preferences.responds(to: NSSelectorFromString("_developerExtrasEnabled")),
              page.configuration.preferences.value(forKey: "_developerExtrasEnabled") as? Bool == true,
              let command = NSApp.mainMenu?.items.compactMap({ $0.submenu?.items.first { $0.target === ProfileWebInspector.shared } }).first,
              let menu = command.menu,
              page.responds(to: NSSelectorFromString("_inspector")),
              let inspector = page.perform(NSSelectorFromString("_inspector"))?.takeUnretainedValue() as? NSObject,
              inspector.responds(to: NSSelectorFromString("isVisible")),
              inspector.responds(to: NSSelectorFromString("isConnected")) else { return false }
        browser.makeKeyAndOrderFront(nil)
        page.loadHTMLString("<title>Loading</title><p>Local page</p><script>document.title='Inspector check'</script>", baseURL: nil)
        let loaded = Date().addingTimeInterval(4)
        while page.title != "Inspector check", Date() < loaded { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard page.title == "Inspector check" else { return false }
        let remoteInspection = page.isInspectable
        menu.performActionForItem(at: menu.index(of: command))
        let deadline = Date().addingTimeInterval(6)
        func connected() -> Bool {
            inspector.value(forKey: "visible") as? Bool == true && inspector.value(forKey: "connected") as? Bool == true
        }
        while !connected(), Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
        let opened = connected() && page.isInspectable == remoteInspection
        settings.makeKeyAndOrderFront(nil)
        button.performClick(nil)
        let closing = Date().addingTimeInterval(3)
        while inspector.value(forKey: "visible") as? Bool == true, Date() < closing {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return opened && inspector.value(forKey: "visible") as? Bool == false && NSApp.mainMenu?.items.contains(where: { $0.submenu === menu }) != true
    }

    /// Drive the native menu and toolbar in a disposable release-check profile. An empty
    /// preferences window has a title and a toolbar too, so also inspect the pane's content.
    private static func checkPreferences(from browser: NSWindow, session: BrowserSession?) async -> (Bool, String) {
        guard let menu = NSApp.mainMenu?.items.first?.submenu,
              let index = menu.items.firstIndex(where: { $0.action == NSSelectorFromString("showPreferences:") })
        else { return (false, "the Settings menu item is missing") }
        let caught = ExceptionLog.reported
        if let error = PBCatchException({ menu.performActionForItem(at: index) }) {
            return (false, "opening Settings raised " + error.name.rawValue)
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0 !== browser && $0.toolbar != nil && !SafariChromeHost.isBrowserWindow($0) }),
              let toolbar = window.toolbar else { return (false, "the native Settings window is missing") }
        func hasControl(_ view: NSView) -> Bool {
            guard !view.isHiddenOrHasHiddenAncestor, !view.visibleRect.isEmpty else { return false }
            if view is NSButton || view is NSTableView || view is NSSegmentedControl { return true }
            return view.subviews.contains(where: hasControl)
        }
        func buttons(in view: NSView, action: Selector) -> [NSButton] {
            guard !view.isHiddenOrHasHiddenAncestor else { return [] }
            if let button = view as? NSButton, button.action == action { return [button] }
            return view.subviews.flatMap { buttons(in: $0, action: action) }
        }
        func developerSwitch(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.target === ProfileWebInspector.shared { return button }
            return view.subviews.lazy.compactMap(developerSwitch).first
        }
        var testedInspector = false
        var checked: [String] = []
        var failures: [String] = []
        for pane in toolbar.items {
            guard let action = pane.action else { continue }
            var selected = false
            let error = PBCatchException { selected = NSApp.sendAction(action, to: pane.target, from: pane) }
            try? await Task.sleep(nanoseconds: 150_000_000)
            let label = pane.label
            if let error {
                failures.append(label + " raised " + error.name.rawValue)
            } else if !selected || window.attachedSheet != nil || window.title != label || window.contentView.map(hasControl) != true {
                failures.append(label + " is empty or still shows " + window.title)
            } else {
                if let content = window.contentView {
                    let contactControls = ["editMyCard:", "toggleAutoFillAddressFields:"].flatMap {
                        buttons(in: content, action: NSSelectorFromString($0))
                    }
                    if contactControls.contains(where: { $0.isEnabled || $0.toolTip?.isEmpty != false }) {
                        failures.append(label + ": contact AutoFill offered the Mac’s address book")
                    }
                    let layouts = buttons(in: content, action: NSSelectorFromString("selectTabLayout:"))
                    if !layouts.isEmpty {
                        guard let current = layouts.first(where: { $0.state == .on }),
                              let other = layouts.first(where: { $0 !== current && $0.isEnabled }) else {
                            failures.append(label + ": no alternate tab layout")
                            continue
                        }
                        let change = PBCatchException { other.performClick(nil) }
                        let switched = other.state == .on
                        let restore = PBCatchException { current.performClick(nil) }
                        if change != nil || restore != nil || !switched || current.state != .on {
                            let reason = change?.reason ?? restore?.reason ?? "selection did not change"
                            failures.append(label + ": could not switch and restore the tab layout (" + reason + ")")
                        }
                    }
                }
                if let content = window.contentView, let button = developerSwitch(in: content), let session {
                    testedInspector = await checkLocalInspector(button: button, settings: window, session: session)
                }
                checked.append(label)
            }
        }
        if testedInspector {
            checked.append("local Web Inspector connected to the tab and closed")
        } else {
            failures.append("local Web Inspector did not connect and close")
        }
        if checked.isEmpty { failures.append("no selectable Settings pane displayed its controls") }
        if ExceptionLog.reported != caught { failures.append("a run-loop exception was reported") }
        window.performClose(nil)
        if !browser.isVisible { failures.append("closing Settings also closed the browser window") }
        return (failures.isEmpty, (checked + failures).joined(separator: "; "))
    }

    #if DEBUG
    private static weak var editingWindow: NSWindow?
    private static var draft = ""

    /// Only explicit fixture actions change focus. Polls read the current editor
    /// without focusing it or putting lost text back.
    private static func checkRestoreInput(_ step: WindowProbeAction.EditStep, session: BrowserSession?) async -> WindowLook {
        var result = WindowLook()
        guard FirstTabPresentation.milestones != nil else { return result }
        let native = SafariChromeHost.isHosting
        let controllers = session?.windowControllers ?? []
        let windows = native ? NSApp.windows.filter { SafariChromeHost.isBrowserWindow($0) }
                             : controllers.compactMap(\.window)
        let visible = windows.filter { $0.isVisible && !$0.isMiniaturized && $0.alphaValue > 0 }
        let safariTabs = native ? SafariTabs.tabs() : []
        let urls = native ? safariTabs.map(\.url) : controllers.flatMap { $0.tabs.map(\.url) }
        result.tabs = urls.count
        result.urls = urls.compactMap { $0?.host == "127.0.0.1" ? $0?.absoluteString : nil }
        if step != .check {
            // The fixture selected the last tab of the first window before typing.
            let target = visible.first { window in
                if step == .otherWindow { return window !== editingWindow }
                if let controller = window.windowController as? BrowserWindowController {
                    return controller.selectedTabIndex == controller.tabCount - 1
                }
                return safariTabs.last(where: { $0.window === window })?.isSelected == true
            }
            guard let target, let field = addressField(in: target) else {
                result.detail = "No target address field"
                return result
            }
            editingWindow = target
            draft = step == .begin ? "zqx" : "xqz"
            // Model a click into this app once, even when the test was started
            // from a different foreground application. Never reactivate on polls.
            target.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            for _ in 0..<50 where !target.isKeyWindow { try? await Task.sleep(for: .milliseconds(20)) }
            guard target.isKeyWindow else {
                result.detail = "Could not activate the fixture window before typing"
                return result
            }
            target.makeFirstResponder(field)
            guard let editor = field.currentEditor() as? NSTextView else {
                result.detail = "No field editor"
                return result
            }
            editor.selectAll(nil)
            for letter in draft {
                for event in AddressBarTyping.keyEvents(letter, in: target) {
                    if PBCatchException({ target.sendEvent(event) }) != nil {
                        result.detail = "Address key event threw"
                        return result
                    }
                }
            }
        }
        guard let target = editingWindow, target.isKeyWindow else {
            result.detail = "Another window took focus"
            return result
        }
        guard let editor = addressField(in: target)?.currentEditor() as? NSTextView,
              target.firstResponder === editor else {
            result.detail = "Address field lost keyboard focus"
            return result
        }
        guard editor.string == draft, editor.selectedRange() == NSRange(location: draft.utf16.count, length: 0) else {
            result.detail = "Address draft or caret changed"
            return result
        }
        if step != .check {
            FirstTabPresentation.mark(step == .begin ? "typed" : "typedOther")
            result.tabMilestones = FirstTabPresentation.milestones
        }
        result.found = true
        return result
    }
    #endif

    static func perform(_ action: WindowProbeAction, session: BrowserSession?) async -> WindowLook {
        var look = WindowLook()
        let controller = session?.windowControllers.first { $0.window?.isVisible == true }
        let window: NSWindow?
        if case .describeBrowser = action, SafariChromeHost.isHosting {
            window = session?.projectWindow.flatMap { $0.isVisible ? $0 : nil }
        } else {
            window = controller?.window ?? NSApp.windows.first { $0.isVisible && $0.canBecomeKey && !($0 is NSPanel) }
        }
        switch action {
        #if DEBUG
        case .tabLayout, .restoreInput, .checkFocus, .firstGoogleSearch: break
        #endif
        case .googleStartupPage: break
        default:
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        switch action {
        #if DEBUG
        case .checkNewTabButton:
            if let window, let store = session?.dataStore {
                (look.found, look.detail) = await checkNewTabButton(in: window, store: store)
            }
        case .earlyEntry(let start, let reopening):
            look.action = "Check the first tab during a delayed response"
            look.detail = "missing native window or profile store"
            guard let window, SafariChromeHost.isBrowserWindow(window), let store = session?.dataStore,
                  start.scheme == "http", ["127.0.0.1", "address.selftest.invalid"].contains(start.host ?? ""),
                  ["/lumen-early-start/", "/lumen-early-cancel/", "/lumen-early-late/"].contains(where: start.path.hasPrefix),
                  UUID(uuidString: start.lastPathComponent) != nil else { break }
            if start.path.hasPrefix("/lumen-early-late/") {
                look.detail = "delayed document was not visible in a single profile tab"
                for _ in 0..<200 {
                    if let page = SafariChromeHost.frontPage(in: window), page.configuration.websiteDataStore === store,
                       page.backForwardList.currentItem?.url == start, !page.isLoading,
                       !page.subviews.contains(where: { $0 is SafariTabs.FirstPageDisplay }),
                       (try? await page.evaluateJavaScript("document.body.innerText") as? String) == "late",
                       await hasPaintedContent(page), AddressBarTyping.hasSingleStartupTab(in: window, page: page) {
                        look.found = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                break
            }
            let target = start.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("lumen-early-choice").appendingPathComponent(start.lastPathComponent)
            var original: NSObject?
            if !reopening {
                for _ in 0..<200 {
                    if let page = SafariChromeHost.frontPage(in: window), page.configuration.websiteDataStore === store,
                       page.isLoading, page.subviews.contains(where: { $0 is SafariTabs.FirstPageDisplay }),
                       AddressBarTyping.hasSingleStartupTab(in: window, page: page) {
                        original = SafariTabs.selectedItem(in: window)
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                look.detail = "first page was not pending in one attached tab"
                guard original != nil, let field = addressField(in: window) else { break }
                if start.path.hasPrefix("/lumen-early-cancel/") {
                    (look.found, look.detail) = await checkEarlyCancel(start, in: window, field: field)
                    break
                }
                let expected = target.absoluteString
                let typed = await AddressBarTyping.type(expected, into: field, in: window, leaveText: true)
                let actual = (field.currentEditor() as? NSTextView)?.string ?? ""
                let prefix = zip(actual, expected).prefix { $0 == $1 }.count
                look.detail = "early input differed (length=\(actual.count), expected=\(expected.count), prefix=\(prefix), firstDropped=\(actual == String(expected.dropFirst())))"
                guard actual == expected else { break }
                look.detail = "early Return failed or raised a notice"
                guard typed.notices == 0, typed.caughtByRunLoop == 0, typed.outOfKeyPresses == 0,
                      AddressBarTyping.sendReturn(in: window) else { break }
                // Let the late start response and any deferred Safari actions settle.
                try? await Task.sleep(for: .seconds(3))
            }
            look.detail = "the submitted document did not stay visible in the original tab"
            for _ in 0..<100 {
                if let page = SafariChromeHost.frontPage(in: window), page.configuration.websiteDataStore === store,
                   window.attachedSheet == nil, NSApp.modalWindow == nil,
                   page.backForwardList.currentItem?.url == target,
                   !page.subviews.contains(where: { $0 is SafariTabs.FirstPageDisplay }),
                   (try? await page.evaluateJavaScript("document.body.innerText") as? String) == (reopening ? "reopened" : "interrupted"),
                   await hasPaintedContent(page), SafariChromeHost.frontPage(in: window) === page,
                   (reopening || SafariTabs.selectedItem(in: window) === original),
                   AddressBarTyping.hasSingleStartupTab(in: window, page: page) {
                    look.found = true
                    look.detail = reopening ? "reopened" : "interrupted"
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        case .firstGoogleSearch(let query):
            look.action = "First search after startup"
            look.detail = "no rendered search document"
            guard let window, let store = session?.dataStore else { break }
            let deadline = ContinuousClock.now.advanced(by: .seconds(25))
            while ContinuousClock.now < deadline {
                if let page = SafariChromeHost.frontPage(in: window),
                   page.configuration.websiteDataStore === store,
                   let url = page.backForwardList.currentItem?.url {
                    let matches = url.scheme == "https" && AddressBarIntent.isResultsHost(url.host ?? "", of: .google)
                        && url.path == "/search"
                        && URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                            .contains(URLQueryItem(name: "q", value: query)) == true
                    // Classify redirects without returning the address, query string or page text.
                    let kind: String
                    if url.host == "consent.google.com" { kind = "consent" }
                    else if let host = url.host, host == "google.com" || host.hasSuffix(".google.com") {
                        if url.path.hasPrefix("/sorry/") { kind = "challenge" }
                        else if url.path == "/search" { kind = "search" }
                        else if url.path == "/" { kind = "home" }
                        else { kind = "other Google page" }
                    } else { kind = "other destination" }
                    let content = try? await page.evaluateJavaScript(
                        "document.readyState !== 'loading' && !!document.body?.innerText.trim()") as? Bool
                    let painted = await hasPaintedContent(page)
                    look.detail = "destination=\(kind) requested=\(matches) content=\(content == true) painted=\(painted) sheet=\(window.attachedSheet != nil)"
                    if matches, content == true, painted,
                       page.backForwardList.currentItem?.url == url, SafariChromeHost.frontPage(in: window) === page,
                       window.attachedSheet == nil, NSApp.modalWindow == nil,
                       AddressBarTyping.hasSingleStartupTab(in: window, page: page) {
                        look.found = true
                        break
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        case .clickFixtureClose(let shortRead):
            SafariTabs.shortenFinalReadForCheck = shortRead
            guard let window, let button = window.standardWindowButton(.closeButton), button.isEnabled else { return look }
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
                else { return look }
                NSApp.postEvent(event, atStart: false)
            }
            look.found = true
            return look
        case .appendLocalTab(let address, let checkSubmission, let native):
            let env = ProcessInfo.processInfo.environment
            let keyboard = env["LUMEN_TEST_FAST_SWITCH"] == "1"
            guard let window, let url = URL(string: address), url.host == "127.0.0.1", url.scheme == "http" else { return look }
            let last = Int(url.lastPathComponent) == (Int(env["LUMEN_TEST_COUNT"] ?? "") ?? 0) - 1
            let switchTo = keyboard && last ? Int(env["LUMEN_TEST_SELECTED"] ?? "") : nil
            let simulate = keyboard && last && env["LUMEN_TEST_DEFERRED_RETURN"] == "1"
            holdingStartPage = simulate
            defer {
                holdingStartPage = false
                let resume = resumeStartPage
                resumeStartPage = nil
                resume?()
            }
            guard SafariTabs.send(["newTabAtEndFromFileMenu:", "newTabFromFileMenu:"], to: window) else { return look }
            try? await Task.sleep(for: .milliseconds(100))
            if simulate {
                for _ in 0..<100 where resumeStartPage == nil { try? await Task.sleep(for: .milliseconds(20)) }
                guard resumeStartPage != nil else { look.detail = "no held start page"; return look }
            }
            guard let field = addressField(in: window), window.makeFirstResponder(field),
                  let editor = field.currentEditor() as? NSTextView else { return look }
            editor.selectAll(nil)
            editor.insertText(address, replacementRange: editor.selectedRange())
            let before = SafariTabs.selectedItem(in: window) as? NSTabViewItem
            let handled = AddressBarCommit.newTabAddresses
            if checkSubmission {
                // Read at the point where the early close sample would be taken.
                // Text in an editor alone must not become a saved page.
                let before = OpenTabs(windows: SafariTabs.snapshot().windows)
                guard !before.windows.flatMap(\.tabs).contains(url) else { return look }
                if native {
                    editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                } else {
                    AddressBarCommit.dispatchReturn(in: window, modifiers: [], providers: SafariChrome.searchProviders) {
                        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                    }
                }
                let after = OpenTabs(windows: SafariTabs.snapshot().windows)
                guard after.windows.first?.tabs.last == url else { return look }
            } else if keyboard {
                guard AddressBarTyping.sendReturn(in: window) else { return look }
            } else {
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            }
            if let switchTo {
                guard let strip = before?.tabView, strip.tabViewItems.indices.contains(switchTo) else { return look }
                strip.selectTabViewItem(at: switchTo)
            }
            let immediate = AddressBarCommit.newTabAddresses == handled + 1
            look.detail = "held=\(simulate) submittedToOriginalTab=\(immediate)"
            if simulate && !immediate { return look }
            look.found = true
            return look
        case .checkFocus(let minimize):
            let own = session?.windowControllers.compactMap { $0.window } ?? []
            let browsers = NSApp.windows.filter {
                (own.contains($0) || (SafariChromeHost.isBrowserWindow($0) && !SafariChromeHost.isAutomationWindow($0)))
                    && ($0.isVisible || $0.isMiniaturized)
            }
            guard browsers.count == 1, let browser = browsers.first else { return look }
            if minimize { browser.miniaturize(nil) }
            look.detail = String(browser.windowNumber)
            look.found = minimize ? browser.isMiniaturized : (browser.isKeyWindow && !browser.isMiniaturized)
            return look
        case .restoreInput(let step):
            return await checkRestoreInput(step, session: session)
        case .tabLayout(let select, let close, let measure):
            var committedAt: TimeInterval?
            var usage = rusage()
            if getrusage(RUSAGE_SELF, &usage) == 0 {
                let cpu = (usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000
                    + Int(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
                look.action = "profile_peak_rss_mib=\(usage.ru_maxrss / 1048576) profile_cpu_ms=\(cpu)"
            }
            look.hostsSafariChrome = SafariChromeHost.isHosting
            func visible(_ window: NSWindow?) -> Bool {
                guard let window else { return false }
                return window.isVisible && !window.isMiniaturized && window.alphaValue > 0
            }
            if let controller = session?.frontmostWindow {
                guard visible(controller.window) else { return look }
                FirstTabPresentation.shown(controller.window)
                if let select { controller.selectTab(at: select) }
                if close && controller.tabCount > 1 { controller.closeSelectedTab() }
                look.found = true
                look.tabs = controller.tabCount
                look.selected = controller.selectedTabIndex
                if measure { look.tabProcesses = controller.tabs.map { TabRestoreMemory.pid(of: $0.webView) } }
                look.urls = controller.tabs.map { $0.url?.absoluteString ?? "" }
                look.detail = controller.selectedTab?.url?.absoluteString ?? ""
                look.windowTitle = controller.selectedTab?.webView.title ?? ""
            } else if SafariChromeHost.isHosting {
                let all = SafariTabs.tabs()
                let front = NSApp.keyWindow ?? all.first?.window
                let own = all.filter { $0.window === front }
                if measure, let store = session?.dataStore {
                    look.tabProcesses = own.map { TabRestoreMemory.pid(of: SafariTabs.existingProfilePage(of: $0.item, in: store)) }
                }
                guard visible(front), !own.isEmpty else { return look }
                FirstTabPresentation.shown(front)
                if let select, own.indices.contains(select), let item = own[select].item as? NSTabViewItem {
                    item.tabView?.selectTabViewItem(item)
                }
                if close, own.count > 1, let front {
                    _ = SafariTabs.send(["closeCurrentTab:"], to: front)
                }
                look.found = true
                let page = front.flatMap { SafariChromeHost.frontPage(in: $0) }
                look.detail = page?.url?.absoluteString ?? ""
                look.windowTitle = page?.title ?? ""
                look.tabs = own.count
                look.selected = own.firstIndex(where: \.isSelected) ?? -1
                look.urls = own.map { $0.url?.absoluteString ?? "" }
                if ProcessInfo.processInfo.environment["LUMEN_TEST_FAST_SWITCH"] == "1",
                   own.allSatisfy({ tab in
                       guard let address = tab.url, OpenTabs.isRestorable(address) else { return false }
                       return SafariTabs.webView(of: tab.item)?.backForwardList.currentItem?.url == address
                   }) {
                    committedAt = ProcessInfo.processInfo.systemUptime
                }
            }
            // Reading Safari's strip can service AppKit events. Report the
            // first visible layout and its timings from the same observation.
            var times = FirstTabPresentation.milestones ?? [:]
            times["allCommitted"] = committedAt
            look.tabMilestones = times.isEmpty ? nil : times
            look.firstTabLayouts = FirstTabPresentation.layouts
            return look
        #endif
        case .safariPreferences:
            look.action = "Safari Settings"
            if let window { (look.found, look.detail) = await checkPreferences(from: window, session: session) }
        case .describe, .describeBrowser:
            look.action = "describe"
            look.found = window != nil
            look.hasAttachedSheet = NSApp.windows.contains { $0.attachedSheet != nil }
        case .press(let identifier):
            look.action = "press \(identifier)"
            if let window, let element = element(identifier, in: window) {
                // An AppKit button is clicked as a click clicks it; anything else is pressed as
                // VoiceOver presses it.
                if let button = element as? NSButton, button.isEnabled {
                    button.performClick(nil)
                    look.found = true
                } else {
                    look.found = press(element)
                }
                look.detail = String(describing: type(of: element))
            }
        case .shortcut(let key):
            look.action = "⌘\(key.uppercased())"
            guard let window, let character = key.first, let stroke = PageInput.commandKey(for: character) else { break }
            let deadline = ContinuousClock.now + .seconds(2)
            while (!window.isKeyWindow || !NSApp.isActive) && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard window.isKeyWindow, NSApp.isActive else {
                look.detail = "window did not receive keyboard focus"
                break
            }
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           characters: key, charactersIgnoringModifiers: key,
                                           isARepeat: false, keyCode: stroke.code) {
                look.found = NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
            }
        case .safariWindowPicture:
            look.action = "Safari window picture"
            if let window, SafariChromeHost.isBrowserWindow(window) {
                look.picture = await pictureOfConnection(window)
                look.found = look.picture != nil
            }
        case .picture:
            look.action = "picture"
            if let view = window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                look.picture = rep.representation(using: .png, properties: [:])?.base64EncodedString()
                look.found = look.picture != nil
            }
        case .audit(let withoutMenu):
            look.action = "audit" + (withoutMenu ? " without a menu bar" : "")
            if let window {
                let before = ExceptionLog.reported
                look.detail = await WindowAudit.run(window, controller: controller, withoutMenu: withoutMenu,
                                                    addressField: addressField(in: window))
                // An exception an action threw, which the run loop caught and lived through: named,
                // so the self-test says which action threw what (CI 758 lost it in a crash).
                if ExceptionLog.reported > before {
                    let thrown = ExceptionLog.loggedLines(containing: "caught by the run loop").suffix(ExceptionLog.reported - before)
                    look.detail += thrown.map { "\nexception during the actions: \($0.prefix(300))" }.joined()
                }
                look.found = true
            }
        case .openTab(let address):
            look.action = "open a tab"
            if let window, let url = URL(string: address) {
                if SafariChromeHost.isHosting, SafariChromeHost.isBrowserWindow(window) {
                    look.found = await SafariTabs.openTab(url, in: window)
                } else if let controller {
                    controller.addTab(url: url)
                    look.found = true
                }
            }
        case .go(let address):
            look.action = "go"
            if let window, let url = URL(string: address) {
                let page = controller?.selectedTab?.webView ?? (SafariChromeHost.isBrowserWindow(window) ? SafariChromeHost.frontPage(in: window) : nil)
                if let page {
                    _ = page.load(URLRequest(url: url))
                    look.found = true
                }
            }
        case .closeSelectedTab:
            if let window, SafariChromeHost.isBrowserWindow(window),
               SafariTabs.tabs().filter({ $0.window === window }).count > 1 {
                look.found = SafariTabs.send(["closeCurrentTab:"], to: window)
            }
        case .downloads:
            look.action = "downloads"
            if SafariChromeHost.isHosting {
                look.found = HostedDownloads.shared.isRouted
                look.detail = HostedDownloads.shared.listText() + "\n" + HostedDownloads.counts.text
            } else {
                look.found = controller != nil
                look.detail = BrowserTab.finishedDownloads.map(\.lastPathComponent).joined(separator: "\n")
            }
        case .measure:
            look.action = "measure"
            if let window, let page = controller?.selectedTab?.webView
                ?? (SafariChromeHost.isBrowserWindow(window) ? SafariChromeHost.frontPage(in: window) : nil) {
                look.detail = await measured(by: page)
                look.found = !look.detail.hasPrefix("error")
            }
        case .refreshConnection:
            guard let info = session?.safariConnection else { break }
            let previous = ProxyGeoLookup.services
            defer { ProxyGeoLookup.services = previous }
            let startup = info.location?.exitIP == "203.0.113.27" && info.milliseconds != nil
            ProxyGeoLookup.services = [.init(url: URL(string: "http://geo.selftest.invalid/pb-geo.json?country=US&ip=203.0.113.28")!,
                                             timeZoneKeyPath: ["timezone"], countryKeyPath: ["country"])]
            await info.refresh()
            let refreshed = info.location?.exitIP == "203.0.113.28" && session?.exitLocation?.countryCode == "US" && info.milliseconds != nil
            ProxyGeoLookup.services = []
            await info.refresh()
            look.found = startup && refreshed && info.lastCheckFailed && info.location?.exitIP == "203.0.113.28" && !info.checking
            look.detail = "startup sample \(startup), manual refresh \(refreshed), failure shown \(info.lastCheckFailed)"
        case .delayedConnectionRefresh(let afterHeaders, let leaveOpen, let run):
            if let window, let info = session?.safariConnection {
                (look.found, look.detail) = await delayedConnectionRefresh(in: window, info: info, afterHeaders: afterHeaders, leaveOpen: leaveOpen, run: run)
            }
        case .connectionPanel(let width, let picture):
            look.action = "Safari connection panel"
            if let window, SafariChromeHost.isBrowserWindow(window) {
                // Sample while the panel is visible. The subsequent rapid open/close
                // checks may finish before the manager replies to the last opening.
                var displayed: Int?
                (look.found, look.detail, look.picture) = await connectionPanel(in: window, width: width, picture: picture) {
                    displayed = session?.safariConnection?.proxyTiming?.milliseconds
                }
                look.panelProxyMilliseconds = displayed
            }
        case .marker(let shown):
            look.action = shown ? "the profile's marker back" : "the profile's marker out"
            if SafariChromeHost.isHosting {
                SafariProfileMarker.suspend(!shown)
                look.found = true
            }
        case .typeInAddressBar(let text):
            look.action = "type in the address bar"
            if let window, let field = addressField(in: window) {
                look.detail = await AddressBarTyping.type(text, into: field, in: window).json
                look.found = true
            }
        case .enterInAddressBar(let text, let firstCompletion):
            look.action = "Return in the address bar"
            if let window, let field = addressField(in: window) {
                look.detail = await AddressBarTyping.enter(text, firstCompletion: firstCompletion, into: field, in: window).json
                look.found = true
            }
        case .addressBarRecovery:
            look.action = "address bar recovery"
            if let window, let field = addressField(in: window) {
                (look.found, look.detail) = await AddressBarTyping.checkRecovery(in: window, field: field)
            }
        case .coldTabNavigation(let fixture, let waitForTimeout):
            if let window, let field = addressField(in: window), let base = URL(string: fixture) {
                (look.found, look.detail) = await AddressBarTyping.checkColdTab(in: window, field: field, base: base, waitForTimeout: waitForTimeout)
            }
        case .googleStartupPage:
            look.action = "Google at startup"
            look.detail = "the initial Safari page did not render"
            guard let window, SafariChromeHost.isBrowserWindow(window), let store = session?.dataStore else { break }
            let deadline = ContinuousClock.now.advanced(by: .seconds(25))
            while ContinuousClock.now < deadline {
                if let page = SafariChromeHost.frontPage(in: window),
                   page.configuration.websiteDataStore === store {
                    let committed = page.backForwardList.currentItem?.url
                    let markup = try? await page.evaluateJavaScript(
                        "document.readyState !== 'loading' && document.body?.childElementCount > 0") as? Bool
                    let hasCover = page.subviews.contains { $0 is SafariTabs.FirstPageDisplay }
                    let hasDialog = window.attachedSheet != nil || NSApp.modalWindow != nil
                    look.detail = "host=\(committed?.host ?? "none") content=\(markup == true) cover=\(hasCover) dialog=\(hasDialog)"
                    if let host = committed?.host, committed?.scheme == "https",
                       (host == "google.com" || host.hasSuffix(".google.com")),
                       markup == true, !hasCover, !hasDialog,
                       AddressBarTyping.hasSingleStartupTab(in: window, page: page) {
                        if await hasPaintedContent(page), SafariChromeHost.frontPage(in: window) === page,
                           window.attachedSheet == nil, NSApp.modalWindow == nil,
                           AddressBarTyping.hasSingleStartupTab(in: window, page: page) {
                            look.found = true
                            break
                        }
                        look.detail = "Google committed but no stable painted page was observed"
                    } else if let issue = AddressBarTyping.startupTabIssue(in: window, page: page) {
                        let painted = await hasPaintedContent(page)
                        look.detail += " tab=\(issue) painted=\(painted)"
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        case .safariStores:
            look.action = "Safari's stores"
            let report = SafariStores.report()
            look.found = !report.home.isEmpty
            look.detail = (try? JSONEncoder().encode(report)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        case .search(let text):
            look.action = "search"
            if let window, let field = addressField(in: window) {
                window.makeFirstResponder(field)
                if let editor = field.currentEditor() as? NSTextView {
                    editor.selectAll(nil)
                    editor.insertText(text, replacementRange: editor.selectedRange())
                    editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                    look.found = true
                }
                look.detail = String(describing: type(of: field))
                    + (SafariChromeHost.isHosting ? ", Safari's engine \(SafariChrome.searchEngineInUse); search keys: \(searchKeys())" : "")
            }
        }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        look.hostsSafariChrome = SafariChromeHost.isHosting
        if let controller {
            look.tabs = controller.tabCount
            look.selected = controller.selectedTabIndex
            look.urls = controller.tabs.map { $0.url?.absoluteString ?? "" }
        } else if SafariChromeHost.isHosting, let window, SafariChromeHost.isBrowserWindow(window) {
            // Safari's window: its tabs as Safari hands them out, and how their pages were read.
            _ = SafariTabs.snapshot()
            let own = SafariTabs.tabs().filter { $0.window === window }
            look.tabs = own.count
            look.selected = own.firstIndex(where: \.isSelected) ?? -1
            look.urls = own.map { $0.url?.absoluteString ?? "" }
            look.tabsSource = SafariTabs.source
        }
        if let window {
            look.controls = identifiers(in: window)
            look.windowTitle = window.title
            look.windowMenuTitle = NSApp.windowsMenu?.items.first { $0.target === window }?.title
            if SafariChromeHost.isHosting, SafariChromeHost.isBrowserWindow(window) {
                let state = SafariProfileMarker.state(of: window)
                look.titleNamesProfile = state.title
                look.hasProfileChip = state.chip
            }
        }
        look.menuItems = menuShortcuts(NSApp.mainMenu)
        return look
    }

    /// Use the drawn toolbar control, then dismiss the popover and measure the same tab.
    private static func connectionPanel(in window: NSWindow, width: Int, picture: Bool, onDisplay: () -> Void) async -> (Bool, String, String?) {
        let original = window.frame
        defer { window.setFrame(original, display: true) }
        var frame = original
        frame.size.width = CGFloat(width)
        if let screen = window.screen { frame.origin.x = min(max(frame.minX, screen.visibleFrame.minX), screen.visibleFrame.maxX - frame.width) }
        window.setFrame(frame, display: true)
        try? await Task.sleep(for: .milliseconds(250))
        guard let chip = window.titlebarAccessoryViewControllers.first(where: { $0.identifier?.rawValue == "PBProfileMarker" })?.view,
              let page = SafariChromeHost.frontPage(in: window) else { return (false, "no chip or page", nil) }
        let before = await measured(by: page)
        let url = page.url
        guard let button = chip.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "LumenProfileConnection" }),
              button.isEnabled, !button.isAccessibilityExpanded(),
              chip.hitTest(chip.convert(NSPoint(x: button.frame.midX, y: button.frame.midY), to: chip.superview)) === button else {
            return (false, "the toolbar button does not receive clicks", nil)
        }
        button.performClick(nil)
        let deadline = ContinuousClock.now + .seconds(3)
        while SafariProfileMarker.connectionPanelContent(of: window)?.window == nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let panel = SafariProfileMarker.connectionPanelContent(of: window)?.window else {
            return (false, "click did not open the panel, toolbar width " + String(Int(chip.frame.width)), nil)
        }
        try? await Task.sleep(for: .milliseconds(420))
        let fits = window.screen?.visibleFrame.insetBy(dx: -1, dy: -1).contains(panel.frame) == true
        let announcedOpen = button.isAccessibilityExpanded()
        let open = await measured(by: page)
        onDisplay()
        let image = picture ? await pictureOfConnection(window) : nil
        button.performClick(nil)
        let closing = ContinuousClock.now + .seconds(2)
        while SafariProfileMarker.connectionPanelContent(of: window)?.window != nil && ContinuousClock.now < closing {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let closed = SafariProfileMarker.connectionPanelContent(of: window)?.window == nil && !button.isAccessibilityExpanded()
        let after = await measured(by: page)
        let compact = chip.frame.width < 90
        let buttonFits = button.frame.width <= SafariProfileMarkerView.maximumWidth + 1 &&
            chip.bounds.insetBy(dx: -1, dy: -1).contains(button.frame)
        var repetitions = 0
        func waitForPanel(shown: Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while (SafariProfileMarker.connectionPanelContent(of: window)?.window != nil) != shown {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return true
        }
        for _ in 0..<3 {
            button.performClick(nil)
            guard await waitForPanel(shown: true) else { break }
            button.performClick(nil)
            guard await waitForPanel(shown: false) else { break }
            repetitions += 1
        }
        // The fixture page came from the local HTTP proxy. Its ordinary proxy must
        // never count as Private Relay, including when WebKit lacks the getter.
        let relay = PagePrivateRelay.read(page)
        guard relay == .unconfirmed || relay == .unavailable else {
            return (false, "unexpected Private Relay state on local proxy fixture: \(relay)", image)
        }
        let good = buttonFits && fits && announcedOpen && closed && repetitions == 3 && compact == (width < 720) && !before.hasPrefix("error") && before == open && open == after && page.url == url
        return (good, "window \(Int(window.frame.width)), chip \(Int(chip.frame.width)), button fits \(buttonFits), panel fits \(fits), closed \(closed), repeats \(repetitions), same page geometry \(before == open && open == after)", image)
    }

    /// Press the actual SwiftUI button, dismiss while the local service is waiting, then retry.
    private static func delayedConnectionRefresh(in window: NSWindow, info: SafariConnectionInfo, afterHeaders: Bool, leaveOpen: Bool, run: String) async -> (Bool, String) {
        guard let chip = window.titlebarAccessoryViewControllers.first(where: { $0.identifier?.rawValue == "PBProfileMarker" })?.view,
              let button = chip.subviews.compactMap({ $0 as? NSButton }).first,
              let page = SafariChromeHost.frontPage(in: window) else { return (false, "no profile button or page") }
        let services = ProxyGeoLookup.services
        var pendingAtStop = false
        defer {
            ProxyGeoLookup.services = services
            if !pendingAtStop, SafariProfileMarker.connectionPanelContent(of: window)?.window != nil { button.performClick(nil) }
        }
        func service(_ query: String) -> ProxyGeoLookup.Service {
            .init(url: URL(string: "http://geo.selftest.invalid/pb-geo.json?" + query)!, timeZoneKeyPath: ["timezone"], countryKeyPath: ["country"])
        }
        func wait(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(35))
            }
            return true
        }
        func openAndPress() async -> Bool {
            button.performClick(nil)
            guard await wait({ SafariProfileMarker.connectionPanelContent(of: window)?.window != nil }),
                  let content = SafariProfileMarker.connectionPanelContent(of: window), let panel = content.window else { return false }
            try? await Task.sleep(for: .milliseconds(180))
            content.layoutSubtreeIfNeeded()
            if let control = element("LumenRefreshConnection", in: panel), press(control) { return true }
            // The SwiftUI accessibility node is not exposed on every macOS. The
            // 28-point button is at the trailing edge of the panel's header.
            let y = content.isFlipped ? content.bounds.minY + 38 : content.bounds.maxY - 38
            let point = content.convert(NSPoint(x: content.bounds.maxX - 30, y: y), to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                     pressure: kind == .leftMouseDown ? 1 : 0) else { return false }
                NSApp.postEvent(event, atStart: false)
            }
            return true
        }

        let lastIP = info.location?.exitIP
        let wasFailed = info.lastCheckFailed
        let hold = afterHeaders ? "body" : "headers"
        let action = leaveOpen ? "stop" : "dismiss"
        ProxyGeoLookup.services = [service("hold=\(hold)&delay=8&ip=203.0.113.29&action=\(action)&run=\(run)")]
        guard await openAndPress(), await wait({ info.checking }) else { return (false, "refresh did not start") }
        let responsive = await measured(by: page)
        try? await Task.sleep(for: .milliseconds(200))
        guard info.checking, !responsive.hasPrefix("error") else { return (false, "expected a pending request and a responsive page") }
        if leaveOpen {
            pendingAtStop = true
            return (true, "profile will stop with an open panel and a pending request")
        }
        button.performClick(nil)
        guard await wait({ !info.checking && SafariProfileMarker.connectionPanelContent(of: window)?.window == nil }) else {
            return (false, "dismissed the panel but its delayed refresh is still running")
        }
        let kept = lastIP != nil && info.location?.exitIP == lastIP && wasFailed == info.lastCheckFailed
        ProxyGeoLookup.services = [service("country=FR&ip=203.0.113.30")]
        let started = Date()
        let retried = await openAndPress()
        let finished = await wait {
            !info.checking && info.location?.exitIP == "203.0.113.30" && (info.location?.resolvedAt ?? .distantPast) >= started && !info.lastCheckFailed
        }
        return (kept && retried && finished, "previous sample kept \(kept), retry succeeded \(finished), page \(responsive)")
    }

    /// The window server includes the attached popover in this single-window capture.
    private static func pictureOfConnection(_ browser: NSWindow) async -> String? {
        let number = browser.windowNumber
        return await Task.detached { () -> String? in
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: file) }
            let tool = Process()
            tool.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            tool.arguments = ["-x", "-o", "-l", String(number), file.path]
            tool.standardInput = FileHandle.nullDevice
            tool.standardError = FileHandle.nullDevice
            do { try tool.run() } catch { return nil }
            tool.waitUntilExit()
            guard tool.terminationStatus == 0 else { return nil }
            return try? Data(contentsOf: file).base64EncodedString()
        }.value
    }

    /// Everything a page can measure of its window and its screen, as the page in front measures
    /// it: one line, the same for the same window.
    private static func measured(by page: WKWebView) async -> String {
        let script = """
        [window.outerWidth, window.outerHeight, window.innerWidth, window.innerHeight, window.outerHeight - window.innerHeight,
         window.screenX, window.screenY, screen.width, screen.height, screen.availWidth, screen.availHeight, window.devicePixelRatio,
         document.documentElement.clientWidth, document.documentElement.clientHeight,
         window.visualViewport ? window.visualViewport.width : -1, window.visualViewport ? window.visualViewport.height : -1].join(' ')
        """
        return await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            page.evaluateJavaScript(script) { value, error in
                continuation.resume(returning: (value as? String) ?? "error: \(error.map { String(describing: $0) } ?? "no value")")
            }
        }
    }

    // The accessibility tree through the Objective-C runtime: AppKit's views, SwiftUI's nodes and
    // plain elements all answer these, whatever Swift makes of the protocol's optional members.
    private static func send(_ object: Any, _ name: String) -> Any? {
        guard let object = object as? NSObject else { return nil }
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue()
    }

    private static func children(of object: Any) -> [Any] { send(object, "accessibilityChildren") as? [Any] ?? [] }
    private static func identifier(of object: Any) -> String? { send(object, "accessibilityIdentifier") as? String }

    private static func press(_ object: Any) -> Bool {
        guard let object = object as? NSObject else { return false }
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard object.responds(to: selector), let method = class_getInstanceMethod(type(of: object), selector) else { return false }
        typealias Press = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(method_getImplementation(method), to: Press.self)(object, selector)
    }

    /// Every control under the window's content: its views (an AppKit control's identifier is its
    /// view's), and inside a SwiftUI hosting view the accessibility nodes SwiftUI makes for its
    /// buttons — each with whether something above it is hidden (a hidden view's buttons are not
    /// there for a person).
    private static func walk(_ root: Any, hidden: Bool = false, depth: Int = 0, _ visit: (Any, Bool) -> Bool) -> Bool {
        guard depth < 60 else { return false }
        var hidden = hidden
        if let view = root as? NSView { hidden = hidden || view.isHidden }
        if visit(root, hidden) { return true }
        if let view = root as? NSView {
            for subview in view.subviews where walk(subview, hidden: hidden, depth: depth + 1, visit) { return true }
            if String(describing: type(of: view)).contains("HostingView") {
                for child in children(of: view) where walk(child, hidden: hidden, depth: depth + 1, visit) { return true }
            }
        } else {
            for child in children(of: root) where walk(child, hidden: hidden, depth: depth + 1, visit) { return true }
        }
        return false
    }

    private static func element(_ identifier: String, in window: NSWindow) -> Any? {
        var found: Any?
        guard let content = window.contentView else { return nil }
        _ = walk(content) { element, hidden in
            guard !hidden, Self.identifier(of: element) == identifier else { return false }
            found = element
            return true
        }
        return found
    }

    private static func identifiers(in window: NSWindow) -> [String] {
        var names: [String] = []
        guard let content = window.contentView else { return [] }
        _ = walk(content) { element, hidden in
            if !hidden, let id = Self.identifier(of: element), !id.isEmpty { names.append(id) }
            return names.count > 300
        }
        return names
    }

    /// The window's address bar: ours by name, Safari's as the first editable text field of its
    /// toolbar (its unified field).
    static func addressField(in window: NSWindow) -> NSTextField? {
        if let controller = window.windowController as? BrowserWindowController { return controller.addressBar }
        var field: NSTextField?
        func search(_ view: NSView) {
            for subview in view.subviews where field == nil {
                if let text = subview as? NSTextField, text.isEditable, !text.isHiddenOrHasHiddenAncestor {
                    field = text
                    return
                }
                search(subview)
            }
        }
        if let frameView = window.contentView?.superview { search(frameView) }
        return field
    }

    /// The preferences this process reads with "Search" in their name, and what they say.
    private static func searchKeys() -> String {
        var found: [String] = []
        for (key, value) in UserDefaults.standard.dictionaryRepresentation() where key.localizedCaseInsensitiveContains("search") {
            found.append("\(key)=\(String(describing: value).prefix(60))")
        }
        let domain = "com.apple.Safari" as CFString
        for key in (CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] ?? [])
        where key.localizedCaseInsensitiveContains("search") {
            found.append("Safari:\(key)=\(String(describing: CFPreferencesCopyAppValue(key as CFString, domain)).prefix(60))")
        }
        return found.sorted().joined(separator: "; ")
    }

    private static func menuShortcuts(_ menu: NSMenu?) -> [String] {
        guard let menu else { return [] }
        var items: [String] = []
        for item in menu.items {
            if !item.keyEquivalent.isEmpty, item.keyEquivalentModifierMask.contains(.command) {
                let shift = item.keyEquivalentModifierMask.contains(.shift) ? "⇧" : ""
                items.append("\(shift)⌘\(item.keyEquivalent.uppercased()) \(item.title)")
            }
            items += menuShortcuts(item.submenu)
        }
        return items
    }
}
