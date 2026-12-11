import AppKit
import BrowserCore
import ObjCExceptions
import os
import WebKit

/// Return in Safari's address bar of a profile: what the person asked for happens, whatever
/// Safari's code throws on the way.
///
/// A customer on macOS 27.2.1 typed "google" and pressed Return: the field showed the committed
/// search, the page under it stayed empty, and the window said "This Safari feature is not
/// available in a profile". The notice does not identify the failing method. The field action,
/// search provider, history and selected completion all run before a request reaches WebKit.
///
/// So the Return key's event in an address bar is watched (`-[NSWindow sendEvent:]`, where every
/// key reaches a window): what the field holds then is the person's intent. The event itself is
/// handled inside an Objective-C @try; the commit's own methods are too (`SafariTypingGuard`'s
/// commit methods), and the run loop's catch is told first. If Safari's code threw anywhere on the
/// way and no page started loading in the window's front tab, the profile's process loads it
/// itself: the typed address, or a search with the profile's engine (`AddressBarIntent`), in the
/// front tab — through the tab as the address bar does, then in its web view. Nothing fails
/// silently: every throw is written down with the method it came out of, every load done here as
/// well, and should even that load not happen, the window says so.
@MainActor
enum AddressBarCommit {
    private static let log = Logger(subsystem: "PrivacyBrowser", category: "SafariChrome")
    private static var isInstalled = false
    private static var recognizesNativeSearch = false

    /// Return pressed in an address bar, while it is being done.
    final class Intent {
        let typed: String
        let at = Date()
        let beganUptime = ProcessInfo.processInfo.systemUptime
        weak var window: NSWindow?
        weak var page: WKWebView?
        let pageURL: URL?
        let initialItem: WKBackForwardListItem?
        /// A previous search still loading in this tab can roll back to its earlier URL.
        var previousNavigationURLs: Set<URL> = []
        var editedAfterSubmit = false
        var initialTabID: ObjectIdentifier?
        /// WebKit began loading the submitted navigation.
        var navigationStarted = false
        var nativeNavigationRefused = false
        /// Where Safari's code threw since Return: "-[Class selector] Name", "the run loop", ...
        var thrownIn: [String] = []
        var providersToCheck: NSObject?
        var unavailableSearchComponent: String?
        var submittedWebsite: URL?
        var confirmedSearch: URL?
        var searchEventTimestamp: TimeInterval?
        var rescued: URL?
        var settled = false
        var observations: [NSKeyValueObservation] = []

        @MainActor init(typed: String, window: NSWindow, page: WKWebView?, pageURL: URL?) {
            self.typed = typed
            self.window = window
            self.page = page
            self.pageURL = pageURL
            initialItem = page?.backForwardList.currentItem
        }
    }

    /// The Return being done now, for `freshness` seconds.
    private(set) static var current: Intent?
    private static var dispatchingReturn: Intent?
    static let freshness: TimeInterval = 4

    // What the address bar check reads.
    private(set) static var returns = 0
    /// "where Safari threw → what was loaded here" of every load done here.
    private(set) static var rescues: [String] = []
    /// Where Safari's code threw after a Return, every time.
    private(set) static var thrownAfterReturn: [String] = []
    /// The frames that started the last page a Return loaded (Safari's commit path, by name).
    private(set) static var lastNavigationFrames: [String] = []

    /// The Return key: Return and the keypad's Enter.
    nonisolated static let returnKeyCodes: Set<UInt16> = [36, 76]

    static func install() {
        guard !isInstalled else { return }
        isInstalled = true
        guardMissingNavigation()
        watchReturn()
        protectOpeningEdit()
        AddressBarSearchClick.install()
        _ = NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let editor = note.object as? NSTextView, let window = editor.window,
                      addressBarEditor(in: window) === editor, let event = NSApp.currentEvent,
                      [.keyDown, .leftMouseDown, .leftMouseUp].contains(event.type) else { return }
                editedDuringOpening(editor, in: window)
                guard let intent = current, intent.window === window, event.timestamp > intent.beganUptime,
                      !intent.settled || intent.rescued != nil else { return }
                intent.editedAfterSubmit = true
            }
        }
        searchWithTheProfilesEngine()
        SafariTypingGuard.onCaught = { key, name in
            let caughtAt = Date()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { AddressBarCommit.noteThrow("-[\(key)] \(name)", at: caughtAt) }
            }
        }
    }

    // Safari can publish the first provisional URL on a coalescing timer after
    // the user has already typed. Safari replaces the editor and selects all
    // the new text. The next key then erases everything typed so far.
    private final class OpeningEdit {
        weak var editor: NSTextView?
        weak var tab: NSObject?
        let address: URL
        var deferred = false

        init(_ editor: NSTextView, _ tab: NSObject, _ address: URL) {
            self.editor = editor
            self.tab = tab
            self.address = address
        }
    }

    private static var canProtectOpeningEdit = false
    private static let openingEdits = NSMapTable<NSWindow, OpeningEdit>.weakToStrongObjects()

    private static func editedDuringOpening(_ editor: NSTextView, in window: NSWindow) {
        SafariPageRetry.dismiss(in: window)
        guard let address = SafariTabs.openingAddress(in: window) else { return }
        if canProtectOpeningEdit, let tab = SafariTabs.selectedItem(in: window) {
            openingEdits.setObject(OpeningEdit(editor, tab, address), forKey: window)
        }
        SafariTabs.cancelOpeningAddress(in: window)
    }

    #if DEBUG
    private(set) static var preservedOpeningUpdates = 0
    private(set) static var cancelledOpeningEdits = 0
    #endif

    private static let refreshField = NSSelectorFromString("updateUnifiedFieldTextSoon")

    private static func endOpeningEdit(in window: NSWindow) {
        let deferred = openingEdits.object(forKey: window)?.deferred == true
        openingEdits.removeObject(forKey: window)
        // Ask Safari to read its current tab again on cancellation. Never replay
        // a stored address, which could now belong to a different page.
        if deferred, let controller = window.windowController, controller.responds(to: refreshField) {
            _ = controller.perform(refreshField)
        }
    }

    // With the first request still provisional Safari can interpret Escape as
    // Stop, leaving the only tab empty. Cancel the edit through Safari itself.
    // A subsequent Escape outside this edit retains its ordinary meaning.
    private static func cancelOpeningEdit(_ editor: NSTextView, in window: NSWindow) -> Bool {
        guard let edit = openingEdits.object(forKey: window), edit.editor === editor,
              let tab = edit.tab, SafariTabs.selectedItem(in: window) === tab,
              let page = SafariChromeHost.frontPage(in: window), page.isLoading,
              let controller = window.windowController else { return false }
        guard let field = editor.delegate as? NSTextField else { return false }
        let abort = NSSelectorFromString("_abortUnifiedFieldCompletion")
        let currentURL = NSSelectorFromString("_unifiedFieldURL")
        let reflect = NSSelectorFromString("setReflectedURL:")
        guard method(type(of: controller), abort, "v@:") != nil,
              method(type(of: controller), currentURL, "@@:") != nil,
              method(type(of: field), reflect, "v@:@") != nil else { return false }
        openingEdits.removeObject(forKey: window)
        if let exception = PBCatchException({
            _ = controller.perform(abort)
            _ = field.abortEditing()
            window.makeFirstResponder(page)
            guard SafariTabs.selectedItem(in: window) === tab, SafariChromeHost.frontPage(in: window) === page,
                  field.currentEditor() == nil else { return }
            // Safari can keep treating the cancelled text as a draft even
            // after the page commits. Reflect only the live address agreed
            // on by Safari and WebKit. Never display the cached opening URL.
            if let url = page.url, url == edit.address,
               controller.perform(currentURL)?.takeUnretainedValue() as? URL == url {
                _ = field.perform(reflect, with: url as NSURL)
            }
            _ = controller.perform(refreshField)
        }) {
            // The field has already started cancelling. Forwarding the same
            // Escape now could stop the navigation.
            SupportSample.exception(exception)
            return true
        }
        #if DEBUG
        cancelledOpeningEdits += 1
        #endif
        return true
    }

    private static func method(_ owner: AnyClass, _ selector: Selector, _ signature: String) -> Method? {
        guard let method = class_getInstanceMethod(owner, selector), let types = method_getTypeEncoding(method),
              String(cString: types).filter({ !$0.isNumber }) == signature else { return nil }
        return method
    }

    private enum FieldUpdate {
        case tab(AnyObject?, AnyObject?)
        case selection
    }

    private static func deferOpeningUpdate(_ object: NSObject, selecting: Bool, update: FieldUpdate) -> Bool {
        guard openingEdits.count > 0, let controller = object as? NSWindowController,
              let window = controller.window, let edit = openingEdits.object(forKey: window),
              let editor = edit.editor else { return false }
        guard !selecting, let tab = edit.tab, addressBarEditor(in: window) === editor,
              SafariTabs.selectedItem(in: window) === tab else {
            openingEdits.removeObject(forKey: window)
            return false
        }
        let matches: Bool
        switch update {
        case .tab(let item, let value):
            matches = item === tab && (value as? URL) == edit.address
        case .selection:
            // Safari 26 supplies only the selection-change flag. Read the
            // controller's live URL and allow the refresh if it is unknown.
            var address: URL?
            if let exception = PBCatchException({
                address = controller.perform(NSSelectorFromString("_unifiedFieldURL"))?.takeUnretainedValue() as? URL
            }) {
                SupportSample.exception(exception)
            }
            matches = address == edit.address
        }
        guard matches else {
            openingEdits.removeObject(forKey: window)
            return false
        }
        #if DEBUG
        preservedOpeningUpdates += 1
        #endif
        if !edit.deferred { SupportSample.record(.openingEditPreserved) }
        edit.deferred = true
        return true
    }

    private static func protectOpeningEdit() {
        guard let owner = NSClassFromString("BrowserWindowController"),
              method(owner, refreshField, "v@:") != nil else { return }
        let update = NSSelectorFromString("_updateUnifiedFieldTextNowForTab:url:isSelectingNewTab:")
        let legacy = NSSelectorFromString("_updateUnifiedFieldTextNowIsSelectingNewTab:")
        if let callback = method(owner, update, "B@:@@B") {
            typealias Update = @convention(c) (NSObject, Selector, AnyObject?, AnyObject?, Bool) -> Bool
            let original = unsafeBitCast(method_getImplementation(callback), to: Update.self)
            let replacement: @convention(block) (NSObject, AnyObject?, AnyObject?, Bool) -> Bool = { object, item, value, selecting in
                if Thread.isMainThread, MainActor.assumeIsolated({
                    deferOpeningUpdate(object, selecting: selecting, update: .tab(item, value))
                }) { return false }
                return original(object, update, item, value, selecting)
            }
            class_replaceMethod(owner, update, imp_implementationWithBlock(replacement), method_getTypeEncoding(callback))
        } else if class_getInstanceMethod(owner, update) == nil,
                  let callback = method(owner, legacy, "B@:B"),
                  method(owner, NSSelectorFromString("_unifiedFieldURL"), "@@:") != nil {
            typealias Update = @convention(c) (NSObject, Selector, Bool) -> Bool
            let original = unsafeBitCast(method_getImplementation(callback), to: Update.self)
            let replacement: @convention(block) (NSObject, Bool) -> Bool = { object, selecting in
                if Thread.isMainThread, MainActor.assumeIsolated({
                    deferOpeningUpdate(object, selecting: selecting, update: .selection)
                }) { return false }
                return original(object, legacy, selecting)
            }
            class_replaceMethod(owner, legacy, imp_implementationWithBlock(replacement), method_getTypeEncoding(callback))
        } else { return }
        // BrowserWindow can consume Escape before NSWindow.sendEvent.
        _ = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            else { return event }
            let handled = MainActor.assumeIsolated {
                guard let window = event.window, openingEdits.object(forKey: window) != nil,
                      let editor = addressBarEditor(in: window), !editor.hasMarkedText() else { return false }
                if cancelOpeningEdit(editor, in: window) { return true }
                endOpeningEdit(in: window)
                return false
            }
            return handled ? nil : event
        }
        _ = NotificationCenter.default.addObserver(forName: NSText.didEndEditingNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                // AppKit can detach the field editor before posting this notification.
                guard let editor = note.object as? NSTextView, openingEdits.count > 0 else { return }
                for case let window as NSWindow in openingEdits.keyEnumerator().allObjects
                    where openingEdits.object(forKey: window)?.editor === editor {
                    endOpeningEdit(in: window)
                }
            }
        }
        canProtectOpeningEdit = true
    }

    /// Safari may receive no WKNavigation when WebKit has not started a request.
    /// Skip registering the missing object and record the refusal on the matching submission.
    /// Recovery can then use the profile's WebKit view without calling the failed Safari loader again.
    private static func guardMissingNavigation() {
        let selector = NSSelectorFromString("addNavigationNeedingNewProcess:")
        guard let controller = NSClassFromString("BrowserViewController"),
              let method = class_getInstanceMethod(controller, selector),
              method_getNumberOfArguments(method) == 3,
              let argument = method_copyArgumentType(method, 2) else { return }
        defer { free(argument) }
        let result = method_copyReturnType(method)
        defer { free(result) }
        guard String(cString: argument) == "@", String(cString: result) == "v",
              let encoding = method_getTypeEncoding(method) else { return }

        typealias Register = @convention(c) (NSObject, Selector, WKNavigation?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Register.self)
        let replacement: @convention(block) (NSObject, WKNavigation?) -> Void = { object, navigation in
            guard let navigation else {
                log.notice("Safari requested a process swap without a navigation")
                if Thread.isMainThread {
                    MainActor.assumeIsolated { noteMissingNavigation(for: object) }
                }
                return
            }
            original(object, selector, navigation)
        }
        class_replaceMethod(controller, selector, imp_implementationWithBlock(replacement), encoding)
    }

    private static func noteMissingNavigation(for controller: NSObject) {
        SupportSample.record(.missingNavigation)
        guard let intent = current, let window = intent.window,
              intent.rescued == nil, !intent.navigationStarted, !intent.editedAfterSubmit,
              intent.submittedWebsite != nil || intent.confirmedSearch != nil,
              Date().timeIntervalSince(intent.at) < freshness,
              SafariTabs.isNavigationController(controller, in: window) else { return }
        intent.nativeNavigationRefused = true
        if intent.settled {
            intent.settled = false
            settleLater(intent)
        }
    }

    /// `-[NSWindow sendEvent:]`: a Return pressed in an address bar starts an intent, and the event
    /// is handled inside an Objective-C @try. Every other event goes through untouched.
    private static func watchReturn() {
        typealias SendEvent = @convention(c) (NSWindow, Selector, NSEvent) -> Void
        let selector = #selector(NSWindow.sendEvent(_:))
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else {
            log.error("No -[NSWindow sendEvent:]: Return in the address bar is not watched")
            return
        }
        let original = unsafeBitCast(method_getImplementation(method), to: SendEvent.self)
        let replacement: @convention(block) (NSWindow, NSEvent) -> Void = { window, event in
            guard event.type == .keyDown, Thread.isMainThread else {
                original(window, selector, event)
                return
            }
            MainActor.assumeIsolated {
                if !AddressBarCommit.returnKeyCodes.contains(event.keyCode) {
                    guard let editor = addressBarEditor(in: window) else { original(window, selector, event); return }
                    let intent = current
                    let before = editor.string
                    original(window, selector, event)
                    if editor.string != before || editor.hasMarkedText() {
                        editedDuringOpening(editor, in: window)
                        if intent?.window === window { intent?.editedAfterSubmit = true }
                    }
                    return
                }
                AddressBarCommit.dispatchReturn(in: window, modifiers: event.modifierFlags, providers: SafariChrome.searchProviders) { original(window, selector, event) }
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    static func dispatchReturn(in window: NSWindow, modifiers: NSEvent.ModifierFlags, providers: NSObject?, action: () -> Void) {
        guard SafariChromeHost.isHosting, let editor = addressBarEditor(in: window), !editor.hasMarkedText() else {
            action()
            return
        }
        let intent = begin(typed: editor.string, in: window)
        if modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
           !intent.typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let website = AddressBarIntent.website(typed: intent.typed) {
                intent.submittedWebsite = website
                SafariTabs.submitted(website, in: window)
                if intent.page == nil { _ = SafariTabs.preparePage(in: window) }
            } else if !recognizesNativeSearch || !SafariChrome.searchObserverReady {
                intent.unavailableSearchComponent = "unavailable Safari search handler"
            } else if let providers {
                intent.providersToCheck = providers
            } else {
                intent.unavailableSearchComponent = "no Safari search template"
            }
        }
        returns += 1
        let previous = dispatchingReturn
        dispatchingReturn = intent
        defer { dispatchingReturn = previous }
        if let exception = PBCatchException(action) {
            SupportSample.exception(exception)
            if current === intent {
                noteThrow("the Return key's event (-[NSWindow sendEvent:]) \(exception.name.rawValue)")
            }
        }
        settleLater(intent)
    }

    // MARK: The profile's engine

    /// Confirmed searches handed to the WebKit view in the current Safari tab.
    private(set) static var searchesDone = 0

    private static func searchWithTheProfilesEngine() {
        guard let cls = NSClassFromString("BrowserWindowController") else { return }
        let methods = searchMethods(of: cls)
        for (method, result) in methods { wrapSearch(method, on: cls, result: result) }
        recognizesNativeSearch = !methods.isEmpty
        if !recognizesNativeSearch { log.notice("No compatible current-window search method in this Safari") }
    }

    enum SearchResult: String {
        case void = "v", object = "@", boolean = "B", char = "c"
    }

    private typealias Pointer = UnsafeRawPointer?

    /// These entry points carry the actual query for a web search. Earlier suggestion selection
    /// can also open a bookmark, switch tabs or navigate to a top hit; it remains Safari's.
    private static func wrapSearch(_ method: Method, on cls: AnyClass, result: SearchResult) {
        let selector = method_getName(method)
        let implementation = method_getImplementation(method)
        let replacement: IMP
        switch result {
        case .void:
            typealias Search = @convention(c) (Pointer, Selector, Pointer, Int, Pointer) -> Void
            let original = unsafeBitCast(implementation, to: Search.self)
            let block: @convention(block) (Pointer, Pointer, Int, Pointer) -> Void = { receiver, text, policy, details in
                if !openCurrentTabSearch(receiver, text, policy) { original(receiver, selector, text, policy, details) }
            }
            replacement = imp_implementationWithBlock(block)
        case .boolean, .char:
            typealias Search = @convention(c) (Pointer, Selector, Pointer, Int, Pointer) -> UInt8
            let original = unsafeBitCast(implementation, to: Search.self)
            let block: @convention(block) (Pointer, Pointer, Int, Pointer) -> UInt8 = { receiver, text, policy, details in
                openCurrentTabSearch(receiver, text, policy) ? 1 : original(receiver, selector, text, policy, details)
            }
            replacement = imp_implementationWithBlock(block)
        case .object:
            typealias Search = @convention(c) (Pointer, Selector, Pointer, Int, Pointer) -> Pointer
            let original = unsafeBitCast(implementation, to: Search.self)
            let block: @convention(block) (Pointer, Pointer, Int, Pointer) -> Pointer = { receiver, text, policy, details in
                openCurrentTabSearch(receiver, text, policy) ? nil : original(receiver, selector, text, policy, details)
            }
            replacement = imp_implementationWithBlock(block)
        }
        class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method))
    }

    private nonisolated static func openCurrentTabSearch(_ receiver: Pointer, _ query: Pointer, _ policy: Int) -> Bool {
        guard policy == 0, Thread.isMainThread, let receiver, let query else { return false }
        return MainActor.assumeIsolated {
            guard let controller = Unmanaged<AnyObject>.fromOpaque(receiver).takeUnretainedValue() as? NSWindowController,
                  let window = controller.window,
                  let text = Unmanaged<AnyObject>.fromOpaque(query).takeUnretainedValue() as? String else { return false }
            return openSearch(text, in: window)
        }
    }

    @discardableResult
    static func openSearch(_ text: String, in window: NSWindow, eventTimestamp: TimeInterval? = nil) -> Bool {
        guard let url = SafariChrome.addressBarSearchURL(for: text) else { return false }
        confirmSearch(url, text: text, in: window, eventTimestamp: eventTimestamp)
        // This is a confirmed search, with the destination already resolved.
        // Safari's private loader can request a process swap before it has a
        // navigation object. Load through the profile's WebKit view instead.
        // If the view is still attaching, confirmSearch has armed recovery.
        let tab = SafariTabs.selectedItem(in: window)
        _ = startProfilePage(url, in: window, tab: tab)
        searchesDone += 1
        return true
    }

    /// Safari 26.6.2 and 27 use different final arguments. Resolve every effective implementation
    /// with the measured calling convention, even when both spellings exist or one is inherited.
    static func searchMethods(of cls: AnyClass) -> [(Method, SearchResult)] {
        var found: [(Method, SearchResult)] = []
        var seen: Set<String> = []
        var current: AnyClass? = cls
        while let owner = current, owner != NSObject.self {
            current = class_getSuperclass(owner)
            var count: UInt32 = 0
            guard let methods = class_copyMethodList(owner, &count) else { continue }
            defer { free(methods) }
            for i in 0..<Int(count) {
                let method = methods[i]
                let name = NSStringFromSelector(method_getName(method))
                let search = name.hasPrefix("_performWebSearchWithSearchString:windowPolicy:") || name.hasPrefix("_searchWebForString:withWindowPolicy:")
                guard search, seen.insert(name).inserted,
                      method_getNumberOfArguments(method) == 5 else { continue }
                // Do not look past an incompatible override to the superclass's implementation.
                let result = method_copyReturnType(method)
                defer { free(result) }
                let answer = String(cString: result)
                let inputs = (2..<5).compactMap { index -> String? in
                    guard let raw = method_copyArgumentType(method, UInt32(index)) else { return nil }
                    defer { free(raw) }
                    return String(cString: raw)
                }
                guard let result = SearchResult(rawValue: answer), inputs.count == 3, inputs[0] == "@",
                      ["q", "Q", "l", "L", "i", "I"].contains(inputs[1]), inputs[2] == "@" else {
                    log.notice("Unsupported Safari search signature for \(name, privacy: .private)")
                    continue
                }
                found.append((method, result))
            }
        }
        return found
    }

    #if DEBUG
    private(set) static var newTabAddresses = 0
    #endif

    // Safari can defer Return until its completion list is ready. Committing
    // Favorites cancels that action. Switching first can instead apply it to
    // the new selection. Send an unambiguous literal address to the original
    // new tab synchronously, through Safari's own tab loader. Never schedule
    // another request or change selection later.
    static func submitFieldCommand(_ candidate: AnyObject?) -> Bool {
        guard SafariChromeHost.isHosting,
              let editor = candidate as? NSTextView, let window = editor.window,
              addressBarEditor(in: window) === editor, !editor.hasMarkedText() else { return false }
        if let event = NSApp.currentEvent, event.type == .keyDown,
           !event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty { return false }
        openingEdits.removeObject(forKey: window)
        guard let website = AddressBarIntent.website(typed: editor.string) else { return false }
        if let intent = dispatchingReturn {
            guard intent.window === window, intent.submittedWebsite == website else { return false }
        } else {
            // A direct field command can bypass the window's key event.
            SafariTabs.submitted(website, in: window)
        }
        guard editor.selectedRange().length == 0, editor.string == website.absoluteString,
              OpenTabs.isRestorable(website), website.user == nil, website.password == nil,
              let tab = SafariTabs.selectedItem(in: window) as? NSTabViewItem,
              tab.tabView?.selectedTabViewItem === tab, tab.tabView?.window === window,
              let store = ProfileNetworkGuard.session?.dataStore,
              let page = SafariTabs.existingProfilePage(of: tab, in: store),
              page.url?.scheme == "favorites", page.backForwardList.backList.isEmpty,
              page.backForwardList.forwardList.isEmpty,
              page.backForwardList.currentItem.map({ $0.url.scheme == "favorites" }) ?? true,
              let field = editor.delegate as? NSTextField, noSelectedCompletion(field, editor),
              SafariTabs.selectedItem(in: window) === tab, editor.string == website.absoluteString,
              SafariChrome.load(website, in: tab) else { return false }
        #if DEBUG
        newTabAddresses += 1
        #endif
        SupportSample.record(.newTabAddress)
        // The tab has already accepted the action. A focus error must never
        // pass Return back to Safari for a second submission.
        if let error = PBCatchException({
            if window.firstResponder === editor, page.window === window { window.makeFirstResponder(page) }
        }) { SupportSample.exception(error) }
        return true
    }

    // Preserve selected suggestions, searches and unknown Safari versions.
    private static func noSelectedCompletion(_ field: NSTextField, _ editor: NSTextView) -> Bool {
        let selector = NSSelectorFromString("anyCompletionListItemIsSelectedForFieldEditor:")
        guard let method = class_getInstanceMethod(type(of: field), selector),
              let types = method_getTypeEncoding(method),
              String(cString: types).filter({ !$0.isNumber }) == "B@:@" else { return false }
        typealias Selected = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        return !unsafeBitCast(method_getImplementation(method), to: Selected.self)(field, selector, editor)
    }

    /// The field editor of Safari's address bar, when it is `window`'s first responder.
    static func addressBarEditor(in window: NSWindow) -> NSTextView? {
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSTextField,
              String(describing: type(of: field)).contains("UnifiedField") else { return nil }
        return editor
    }

    /// A confirmed current-tab search can also come from choosing a suggestion with the mouse.
    static func confirmSearch(_ url: URL, text: String, in window: NSWindow, eventTimestamp: TimeInterval? = nil) {
        let intent: Intent
        if let keyboard = dispatchingReturn, current === keyboard, keyboard.window === window {
            intent = keyboard
        } else {
            intent = begin(typed: text, in: window)
            settleLater(intent)
        }
        intent.confirmedSearch = url
        SafariTabs.submitted(url, in: window)
        intent.previousNavigationURLs.remove(url)
        intent.searchEventTimestamp = eventTimestamp ?? NSApp.currentEvent?.timestamp
    }

    private static func begin(typed: String, in window: NSWindow) -> Intent {
        SafariPageRetry.dismiss(in: window)
        openingEdits.removeObject(forKey: window)
        SafariTabs.cancelOpeningAddress(in: window)
        let visible = SafariChromeHost.frontPage(in: window)
        let tab = SafariTabs.selectedItem(in: window)
        var page = visible
        if visible == nil, let tab, let store = ProfileNetworkGuard.session?.dataStore {
            page = SafariTabs.existingProfilePage(of: tab, in: store)
        }
        let intent = Intent(typed: typed, window: window, page: page,
                            pageURL: page?.url ?? tab.flatMap { SafariTabs.address(of: $0) })
        SupportSample.record(.addressSubmitted(window: window.windowNumber, selected: tab != nil, page: page != nil))
        intent.initialTabID = tab.map(ObjectIdentifier.init)
        if let previous = current, previous.window === window, previous.rescued != nil || previous.confirmedSearch != nil, let page = intent.page,
           page === previous.page, page.isLoading || (previous.rescued != nil && Date().timeIntervalSince(previous.at) < freshness) {
            intent.previousNavigationURLs = Set([previous.pageURL, previous.rescued, previous.confirmedSearch, page.url].compactMap { $0 })
            if let requested = AddressBarIntent.destination(typed: typed, engine: SafariChrome.profileSearchEngine) {
                intent.previousNavigationURLs.remove(requested)
            }
        }
        current?.observations.removeAll()
        current = intent
        if let page = intent.page {
            let started: @MainActor (URL?) -> Void = { [weak intent] url in
                guard let intent, current === intent, !intent.navigationStarted,
                      representsNewNavigation(url, for: intent) else { return }
                intent.navigationStarted = true
                // The commit's own frames, by name: the path from Return to a page loading.
                AddressBarCommit.lastNavigationFrames = Array(Thread.callStackSymbols.dropFirst(2).prefix(36).map { line in
                    line.split(separator: " ", omittingEmptySubsequences: true).dropFirst().filter { !$0.hasPrefix("0x") }.joined(separator: " ")
                })
            }
            intent.observations = [
                page.observe(\.url, options: [.old, .new]) { page, change in
                    guard let url = change.newValue ?? nil, url != (change.oldValue ?? nil) else { return }
                    // Safari publishes provisional addresses even on tabs that cannot load.
                    MainActor.assumeIsolated { if page.isLoading { started(url) } }
                },
                page.observe(\.isLoading, options: [.old, .new]) { page, change in
                    // Cancelling or finishing the previous page is not the start of this request.
                    guard change.oldValue == false, change.newValue == true else { return }
                    MainActor.assumeIsolated { started(page.url) }
                },
            ]
        }
        return intent
    }

    /// Safari's code threw somewhere: written down for the Return being done, if there is one.
    static func noteThrow(_ place: String, at caughtAt: Date = Date()) {
        guard let intent = current, caughtAt >= intent.at, caughtAt.timeIntervalSince(intent.at) < freshness else { return }
        intent.thrownIn.append(place)
        thrownAfterReturn.append(place)
        log.error("Safari's code threw after Return in the address bar: \(place, privacy: .public)")
        if intent.settled, !intent.navigationStarted, intent.rescued == nil {
            // Thrown after the Return was looked at (a block it scheduled): looked at again.
            intent.settled = false
            settleLater(intent)
        }
    }

    /// The run loop caught an exception: true when it is the Return being done that it belongs to,
    /// which then does what was asked itself — the window says nothing of it.
    static func takesCaughtException(_ exception: NSException, event: ExceptionLog.EventContext) -> Bool {
        guard let intent = current, event.at >= intent.at, event.at.timeIntervalSince(intent.at) < freshness else { return false }
        if event.type == .leftMouseDown || event.type == .leftMouseUp {
            // The clicked search row belongs to a separate completion window. Match the actual
            // event; a later click on an unrelated command must still report its own failure.
            guard let timestamp = event.timestamp, timestamp == intent.searchEventTimestamp else { return false }
        } else if let window = event.window, window !== intent.window {
            return false
        }
        noteThrow("the run loop \(exception.name.rawValue)", at: event.at)
        return true
    }

    private static func settleLater(_ intent: Intent) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            MainActor.assumeIsolated { AddressBarCommit.settle(intent, last: false) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            MainActor.assumeIsolated { AddressBarCommit.settle(intent, last: true) }
        }
    }

    /// Whether a page started loading in the intent's window since Return.
    private static func started(_ intent: Intent) -> Bool {
        if intent.navigationStarted || intent.editedAfterSubmit { return true }
        guard let window = intent.window else { return false }
        if let original = intent.initialTabID,
           let selected = SafariTabs.selectedItem(in: window),
           ObjectIdentifier(selected) != original { return true }
        return hasNavigation(SafariChromeHost.frontPage(in: window), for: intent)
            || hasNavigation(intent.page, for: intent)
    }

    private static func hasNavigation(_ front: WKWebView?, for intent: Intent) -> Bool {
        guard let front else { return false }
        if front.isLoading, representsNewNavigation(front.url, for: intent) { return true }
        // A changed URL alone can be a provisional address. A completed fast
        // navigation has a history entry, even when we missed its loading edge.
        guard let item = front.backForwardList.currentItem, item !== intent.initialItem else { return false }
        if let search = intent.confirmedSearch,
           WebAddress.isSameDocument(item.initialURL, search) { return true }
        return representsNewNavigation(item.url, for: intent)
    }

    private static func representsNewNavigation(_ url: URL?, for intent: Intent) -> Bool {
        guard let url, OpenTabs.isRestorable(url) else { return false }
        // A different URL can appear while Safari reattaches its old page.
        // Only this query, or its committed redirect, can complete a confirmed search.
        if let search = intent.confirmedSearch { return WebAddress.isSameDocument(url, search) }
        if WebAddress.isSameDocument(url, intent.submittedWebsite) { return true }
        // Showing or reloading the previous document while Safari replaces the
        // page must not consume a Return for a different address or search.
        return !WebAddress.isSameDocument(url, intent.pageURL)
            && !WebAddress.isSameDocument(url, intent.initialItem?.url)
            && !intent.previousNavigationURLs.contains { WebAddress.isSameDocument($0, url) }
    }

    private static func settle(_ intent: Intent, last: Bool) {
        guard current === intent, !intent.settled, intent.rescued == nil else { return }
        if started(intent) {
            SupportSample.record(.addressStarted)
            intent.settled = true
            intent.observations = []
            if !intent.thrownIn.isEmpty {
                log.notice("After Return Safari's code threw (\(intent.thrownIn.joined(separator: "; "), privacy: .public)), and a page started loading all the same")
            }
            return
        }
        // A native commit can consume the key without either starting a navigation or throwing.
        // Give completions their full grace period unless Safari reported an explicit refusal.
        if intent.thrownIn.isEmpty {
            guard last || intent.nativeNavigationRefused else { return }
            intent.settled = true
            // A working search or bookmark already navigated. Only ask the private provider
            // about its template when a plain Return left the tab without any navigation.
            if intent.confirmedSearch == nil, let providers = intent.providersToCheck,
               !SafariChrome.hasSearchTemplate(in: providers) {
                intent.unavailableSearchComponent = "no Safari search template"
            }
            guard intent.submittedWebsite != nil || intent.confirmedSearch != nil || intent.unavailableSearchComponent != nil,
                  let window = intent.window, window.attachedSheet == nil else { return }
            guard !intent.editedAfterSubmit else { return }
            if let editor = addressBarEditor(in: window) {
                // Safari can put the tab's last committed address back into the field
                // after Return, even when the previous intent has expired. A newer
                // user edit was already checked above.
                let restoredAddress = WebAddress.isSameDocument(AddressBarIntent.website(typed: editor.string), intent.pageURL)
                // Safari can also shorten or clear an explicitly submitted URL.
                // The destination is already known. Only a real edit or marked
                // text cancels it. Keep the text comparison for inferred searches.
                if editor.hasMarkedText() ||
                    (intent.confirmedSearch == nil && intent.submittedWebsite == nil && editor.string != intent.typed && !restoredAddress
                        && intent.previousNavigationURLs.isEmpty) { return }
            }
        }
        intent.settled = true
        rescue(intent)
    }

    /// Loads what the field held at Return in the front tab of its window.
    private static func rescue(_ intent: Intent) {
        SupportSample.record(.addressRecovery)
        guard let window = intent.window, window.isVisible || window.isMiniaturized else { return }
        let place = intent.thrownIn.first ?? intent.unavailableSearchComponent
            ?? (intent.nativeNavigationRefused ? "Safari did not create a navigation for its process swap" : nil)
            ?? (intent.confirmedSearch != nil ? "a confirmed search did not start" : "a typed website did not open")
        guard let url = intent.confirmedSearch ?? intent.submittedWebsite ?? AddressBarIntent.destination(typed: intent.typed, engine: SafariChrome.profileSearchEngine) else {
            log.error("Safari's code threw after Return in an empty address bar (\(place, privacy: .public)): nothing to load")
            return
        }
        intent.rescued = url
        let shown = url.host ?? url.scheme ?? "?"
        log.error("Recovering an address-bar navigation (\(place, privacy: .public)) to \(shown, privacy: .private)")
        rescues.append("\(place) → \(url.absoluteString)")
        let tab = SafariTabs.selectedItem(in: window)
        // An empty window can still vend its detached controller's WebKit
        // view. A request there would have nowhere visible to render.
        if tab == nil, SafariTabs.repairableEmptyStrip(in: window) != nil {
            loadInPage(url, for: intent, place: place)
            return
        }
        if let original = intent.initialTabID, tab.map(ObjectIdentifier.init) != original {
            loadInPage(url, for: intent, place: place)
            return
        }
        if !intent.thrownIn.isEmpty || SafariChromeHost.frontPage(in: window) == nil,
           startProfilePage(url, in: window, tab: tab) { return }
        if intent.confirmedSearch == nil, !intent.nativeNavigationRefused,
           let tab, SafariChrome.load(url, in: tab) {
            // Safari's own tab took it: if it does not start loading, its web view is told directly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                MainActor.assumeIsolated {
                    guard current === intent, !started(intent) else { return }
                    loadInPage(url, for: intent, place: place)
                }
            }
            return
        }
        loadInPage(url, for: intent, place: place)
    }

    private static func loadInPage(_ url: URL, for intent: Intent, place: String) {
        Task { @MainActor in
            for attempt in 0...24 {
                guard !SafariTabs.isLeaving, current === intent, let window = intent.window, window.isVisible || window.isMiniaturized,
                      !started(intent) else { return }
                let selected = SafariTabs.selectedItem(in: window)
                if selected == nil, intent.initialTabID == nil, intent.page == nil,
                   SafariTabs.repairableEmptyStrip(in: window) != nil { break }
                if intent.initialTabID == nil || selected.map(ObjectIdentifier.init) == intent.initialTabID {
                    if startProfilePage(url, in: window, tab: selected, diagnose: attempt == 24) { return }
                } else if attempt == 24 {
                    log.notice("Address recovery: the original tab is no longer attached")
                }
                // The start tab may still be attaching its web view.
                if attempt < 24 {
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            guard let window = intent.window, window.isVisible, window.attachedSheet == nil,
                  !started(intent) else { return }
            // A broken selected tab may have history or neighbouring tabs.
            // Preserve them all. A stale loading flag on the original document
            // must not veto recovery after every attempt refused the new request.
            let selected = SafariTabs.selectedItem(in: window)
            let empty = selected == nil && intent.initialTabID == nil && intent.page == nil
                && SafariTabs.repairableEmptyStrip(in: window) != nil
            let page = empty ? nil : SafariTabs.openingPage(in: window, tab: selected)
            guard !hasNavigation(page, for: intent), !started(intent) else { return }
            if page?.isLoading == true || intent.page?.isLoading == true {
                log.notice("Safari still reports loading without evidence of the submitted navigation. Retrying separately")
            }
            var offeredTab: NSObject?
            if selected != nil || empty {
                if empty {
                    SupportSample.record(.emptyStripRecovery(window: window.windowNumber, hadSelection: false, afterReturn: true))
                }
                log.notice("Retrying the address in a new Safari tab in the same window")
                let result = await SafariTabs.openTabResult(url, in: window, recovering: true, while: { tab in
                    if let tab { offeredTab = tab }
                    return current === intent && !intent.editedAfterSubmit && !intent.navigationStarted && !SafariTabs.isLeaving
                        && !hasNavigation(page, for: intent) && !hasNavigation(intent.page, for: intent)
                        && window.isVisible && window.attachedSheet == nil
                        && (tab == nil || SafariTabs.selectedItem(in: window) === tab)
                })
                switch result {
                case .started, .cancelled: return
                case .unconfirmed:
                    log.notice("Safari accepted the replacement request without confirming its destination. Avoiding replay")
                    break
                case .refused: break
                }
            }
            guard current === intent, !intent.editedAfterSubmit, !intent.navigationStarted, !SafariTabs.isLeaving,
                  window.isVisible, window.attachedSheet == nil else { return }
            guard !hasNavigation(page, for: intent), !hasNavigation(intent.page, for: intent) else { return }
            if let offeredTab {
                guard SafariTabs.selectedItem(in: window) === offeredTab else { return }
            } else {
                guard !started(intent), SafariTabs.selectedItem(in: window) === selected else { return }
            }
            failedToLoad(place, address: url, in: window)
        }
    }

    private static func startProfilePage(_ url: URL, in window: NSWindow, tab: NSObject?, diagnose: Bool = false) -> Bool {
        guard let page = SafariTabs.openingPage(in: window, tab: tab), page.window === window else {
            if diagnose { log.notice("Address recovery: no web view belonging to this profile was available") }
            return false
        }
        return SafariTabs.load(url, in: page, diagnose: diagnose)
    }

    /// Nothing could load what was asked: the window says so, never silence.
    private static func failedToLoad(_ place: String, address: URL, in window: NSWindow) {
        SupportSample.record(.addressRefused)
        log.error("Address-bar recovery could not start a load in the selected tab (\(place, privacy: .public))")
        SafariPageRetry.offer(address, in: window)
    }
}
