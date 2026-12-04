import AppKit
import BrowserCore
import ObjCExceptions
import os
import SwiftUI

/// Whose window this is, said in Safari's own window: the profile's name and colour.
///
/// With several profiles open, each in Safari's window, nothing in a window said which profile it
/// was — only the Dock icon's letters did (`DockIcon`) — and acting in the wrong profile is the
/// mistake a person with many accounts must not make (the owner, 15 November: yes to the name and
/// the colour in the window). Two things, neither of which a page can measure:
///
///   * a chip at the trailing end of Safari's toolbar (`SafariProfileMarkerView`): the profile's
///     glyph, its name and where it exits, on the profile's own colour — what a window of ours
///     shows in its toolbar (`ProfileChipView`). It is a titlebar accessory, which AppKit lays
///     beside the toolbar's items in the room the toolbar has: the toolbar's height, the window's
///     frame and the page's area stay as they are. That is checked, not assumed: the window's
///     frame, its content's area and the page's own frame are read before the chip goes in and
///     after, and a chip that changed any of them is taken out again and stays out for the run
///     (`droppedForGeometry`); the self-test compares what a page measures with and without it.
///   * the window's title, which Safari sets to the page's: it begins with the profile's name
///     (`ProfileWindowTitle`, as a window of ours is titled) wherever the system lists windows by
///     title — the Window menu, the Dock's menu, Mission Control. Safari's toolbar shows no title.
///
/// Nothing of it reaches a page: no script, no style, no change of the web view. `PB_PROFILE_MARKER=0`
/// in the app's environment leaves Safari's window as Safari draws it.
@MainActor
enum SafariProfileMarker {
    private static let log = Logger(subsystem: "PrivacyBrowser", category: "SafariProfileMarker")
    static let environmentVariable = "PB_PROFILE_MARKER"
    private static let identifier = NSUserInterfaceItemIdentifier("PBProfileMarker")

    /// Off for this process by its environment.
    static var isTurnedOff: Bool { ProcessInfo.processInfo.environment[environmentVariable] == "0" }

    private static var model: BrowserChromeModel?
    private static weak var session: BrowserSession?
    /// The windows that say whose they are, held weakly.
    private static let marked = NSHashTable<NSWindow>.weakObjects()
    private static var isWatching = false
    /// A chip changed what a page can measure on this Mac and was taken out: none is put in again
    /// in this run. The title stays.
    private(set) static var droppedForGeometry = false
    /// The self-test's comparison: the marker taken out of every window, and put back.
    private(set) static var isSuspended = false

    /// Starts saying whose windows these are: Safari's browser windows of this process, the ones
    /// opened from here and the ones Safari opens itself (a tab moved to a new window), as each
    /// comes to the front.
    static func install(session: BrowserSession) {
        guard !isTurnedOff else { return }
        if Self.session !== session {
            Self.session = session
            model = BrowserChromeModel(profileName: session.profileName, profileID: session.profileID,
                                       exit: whereItExits(session), avatar: session.configuration.avatar)
        }
        keepTitlesMarked()
        guard !isWatching else { return }
        isWatching = true
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] {
            _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let window = note.object as? NSWindow else { return }
                Task { @MainActor [weak window] in
                    if let window, window.isVisible, SafariChromeHost.isBrowserWindow(window) { mark(window) }
                }
            }
        }
    }

    private static func whereItExits(_ session: BrowserSession) -> ProfileExit {
        if session.configuration.checkPrivateRelayAtLaunch { return .privateRelay }
        guard let endpoint = session.safariConnection?.endpoint ?? session.configuration.proxy?.displayAddress else { return .direct }
        return .proxy(endpoint: endpoint, countryCode: session.exitLocation?.countryCode)
    }

    /// Where the profile exits became known after its window was up: the chip shows the flag.
    static func exitChanged() {
        guard let session, let model else { return }
        model.exit = whereItExits(session)
        // The chip is wider or narrower by a flag: its place in the toolbar follows.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                for window in marked.allObjects { fit(accessory(of: window)) }
            }
        }
    }

    /// Whether `window` says whose it is: by its title, and by the chip when it has one.
    static func state(of window: NSWindow) -> (title: Bool, chip: Bool) {
        let name = model?.profileName ?? ""
        let titled = !name.isEmpty && ProfileWindowTitle.marked(window.title, profile: name) == window.title
        return (titled, accessory(of: window) != nil)
    }

    // MARK: A window

    /// Makes `window`, one of Safari's browser windows, say whose it is: its title from now on,
    /// and the chip — put in again should Safari's own arranging of its toolbar have taken it out.
    /// For a window that is on screen: what is compared around the chip is the window as laid out.
    static func mark(_ window: NSWindow) {
        guard !isTurnedOff, !isSuspended, let model else { return }
        if !marked.contains(window) {
            // The title as this window's own class sets and says it (Safari's has its own).
            if let windowClass: AnyClass = object_getClass(window) { keepTitlesMarked(of: windowClass) }
            marked.add(window)
            // Through the title's setter, which puts the name before it; and the Window menu's item.
            let named = ProfileWindowTitle.marked(ProfileWindowTitle.unmarked(window.title, profile: model.profileName), profile: model.profileName)
            window.title = named
            if !window.isExcludedFromWindowsMenu { NSApp.changeWindowsItem(window, title: named, filename: false) }
        }
        guard !droppedForGeometry, accessory(of: window) == nil else { return }
        let before = geometry(of: window)
        let controller = ConnectionAccessory(model: model, info: session?.safariConnection, window: window)
        controller.identifier = identifier
        if let exception = PBCatchException({ window.addTitlebarAccessoryViewController(controller) }) {
            log.error("Safari's window took no chip: \(exception.name.rawValue, privacy: .public)")
            return
        }
        // What a page can measure is as it was, or the chip goes.
        if geometry(of: window) != before {
            remove(controller, from: window)
            droppedForGeometry = true
            log.error("The profile's chip changed the size of Safari's window or of its page: taken out, the title alone says whose window it is")
        }
    }

    private static func fit(_ controller: NSTitlebarAccessoryViewController?) {
        (controller as? ConnectionAccessory)?.fit()
    }

    private final class ChipArtwork: NSHostingView<SafariProfileMarkerView> {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private final class ConnectionButton: NSButton {
        override var focusRingMaskBounds: NSRect { bounds }

        override func drawFocusRingMask() {
            NSBezierPath(roundedRect: bounds, xRadius: Theme.controlRadius, yRadius: Theme.controlRadius).fill()
        }
    }

    /// Each window owns its popover. Moving a tab or narrowing one window leaves the others alone.
    private final class ConnectionAccessory: NSTitlebarAccessoryViewController, NSPopoverDelegate {
        let model: BrowserChromeModel
        let info: SafariConnectionInfo?
        let host: ChipArtwork
        let button = ConnectionButton()
        private var compact: Bool
        private let panel = NSPopover()
        private var panelWork: Task<Void, Never>?
        private var resizeObserver: NSObjectProtocol?
        private weak var browserWindow: NSWindow?

        init(model: BrowserChromeModel, info: SafariConnectionInfo?, window: NSWindow) {
            browserWindow = window
            self.model = model
            self.info = info
            compact = window.frame.width < 720
            host = ChipArtwork(rootView: SafariProfileMarkerView(model: model))
            super.init(nibName: nil, bundle: nil)
            layoutAttribute = .trailing
            view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: SafariProfileMarkerView.height))
            button.title = ""
            button.isBordered = false
            button.setButtonType(.momentaryChange)
            button.isEnabled = info != nil
            button.setAccessibilityIdentifier("LumenProfileConnection")
            button.target = self
            button.action = #selector(togglePanel)
            button.translatesAutoresizingMaskIntoConstraints = false
            host.translatesAutoresizingMaskIntoConstraints = false
            host.setAccessibilityElement(false)
            view.addSubview(button)
            button.addSubview(host)
            NSLayoutConstraint.activate([button.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                                         button.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 2),
                                         button.widthAnchor.constraint(equalTo: host.widthAnchor),
                                         button.heightAnchor.constraint(equalToConstant: SafariProfileMarkerView.height),
                                         host.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                                         host.centerYAnchor.constraint(equalTo: button.centerYAnchor)])
            resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
                Task { @MainActor in
                    if let window { self?.resize(for: window) }
                }
            }
            panel.delegate = self
            panel.behavior = .transient
            panel.appearance = Theme.chromeAppearance
            updateChip()
        }

        required init?(coder: NSCoder) { nil }

        deinit {
            panelWork?.cancel()
            if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
        }

        func resize(for window: NSWindow) {
            let narrow = window.frame.width < 720
            guard compact != narrow else { return }
            compact = narrow
            updateChip()
        }

        private func updateChip() {
            host.rootView = SafariProfileMarkerView(model: model, compact: compact, showsDisclosure: info != nil,
                                                   expanded: panel.isShown)
            button.setAccessibilityExpanded(panel.isShown)
            fit()
        }

        func fit() {
            let label = L("connection.title") + " · " + model.summary
            button.toolTip = label
            button.setAccessibilityLabel(label)
            let width = min(host.fittingSize.width, SafariProfileMarkerView.maximumWidth) + 12
            view.setFrameSize(NSSize(width: width, height: max(view.frame.height, SafariProfileMarkerView.height)))
        }

        @objc private func togglePanel() {
            if panel.isShown { panel.performClose(nil); return }
            guard let info, host.window != nil, let window = browserWindow else { return }
            let content = SafariConnectionPanel(info: info, profile: model, page: { [weak window] in
                window.flatMap { SafariChromeHost.frontPage(in: $0) }
            }, refresh: { [weak self] in
                guard let self, !info.checking else { return }
                self.panelWork?.cancel()
                self.panelWork = Task { await info.refresh() }
            })
                .onExitCommand { [weak self] in self?.panel.performClose(nil) }
            let controller = NSHostingController(rootView: content)
            panel.contentViewController = controller
            panel.contentSize = controller.view.fittingSize
            panel.animates = false
            panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if panel.isShown { panelWork = Task { await info.readTraffic() } }
        }

        func popoverDidShow(_ notification: Notification) {
            updateChip()
        }

        func popoverWillClose(_ notification: Notification) {
            panelWork?.cancel()
            panelWork = nil
        }

        func popoverDidClose(_ notification: Notification) {
            if !panel.isShown {
                panel.contentViewController = nil
                updateChip()
            }
        }

        override func viewWillDisappear() {
            panel.performClose(nil)
            super.viewWillDisappear()
        }

        var panelContent: NSView? { panel.isShown ? panel.contentViewController?.view : nil }
    }

    static func connectionPanelContent(of window: NSWindow) -> NSView? {
        (accessory(of: window) as? ConnectionAccessory)?.panelContent
    }

    private static func accessory(of window: NSWindow) -> NSTitlebarAccessoryViewController? {
        window.titlebarAccessoryViewControllers.first { $0.identifier == identifier }
    }

    private static func remove(_ controller: NSTitlebarAccessoryViewController, from window: NSWindow) {
        guard let index = window.titlebarAccessoryViewControllers.firstIndex(where: { $0 === controller }) else { return }
        window.removeTitlebarAccessoryViewController(at: index)
    }

    /// What a page can measure of `window`: its frame (outerWidth, outerHeight, screenX, screenY),
    /// the area its content has under the toolbar, and the frame of the page in front
    /// (innerWidth, innerHeight), in the window's coordinates.
    private static func geometry(of window: NSWindow) -> [NSRect] {
        window.layoutIfNeeded()
        var rects = [window.frame, window.contentLayoutRect, window.contentView?.frame ?? .zero]
        if let page = SafariChromeHost.frontPage(in: window) { rects.append(page.convert(page.bounds, to: nil)) }
        return rects
    }

    // MARK: The title

    private static var titlesKept = false

    /// Safari sets its window's title to the page's, at every page and every tab: whatever title a
    /// marked window is given begins with the profile's name. Every other window's title is as
    /// it is given.
    private static func keepTitlesMarked() {
        guard !titlesKept else { return }
        titlesKept = true
        keepTitlesMarked(of: NSWindow.self)
    }

    /// Methods whose implementation is already ours, by their address.
    private static var hookedTitleMethods: Set<UInt> = []

    /// The title's setter and getter as `windowClass` answers them. Safari's window has a title of
    /// its own making: on macOS 26 the setter of NSWindow alone never saw it (CI, 15 November: the
    /// chip in, the title the page's). So the methods the window's own class resolves to are
    /// covered — a marked window is given, and says, a title that begins with the profile's name —
    /// and the Window menu's item for it is told the same.
    private static func keepTitlesMarked(of windowClass: AnyClass) {
        let setter = NSSelectorFromString("setTitle:")
        if let method = class_getInstanceMethod(windowClass, setter), hookedTitleMethods.insert(UInt(bitPattern: method)).inserted {
            typealias Setter = @convention(c) (AnyObject, Selector, NSString?) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
            let replacement: @convention(block) (AnyObject, NSString?) -> Void = { receiver, title in
                guard let window = receiver as? NSWindow, !isSuspended, marked.contains(window), let name = model?.profileName else {
                    original(receiver, setter, title)
                    return
                }
                let named = ProfileWindowTitle.marked((title as String?) ?? "", profile: name)
                original(receiver, setter, named as NSString)
                if !window.isExcludedFromWindowsMenu { NSApp.changeWindowsItem(window, title: named, filename: false) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        let getter = NSSelectorFromString("title")
        if let method = class_getInstanceMethod(windowClass, getter), hookedTitleMethods.insert(UInt(bitPattern: method)).inserted {
            typealias Getter = @convention(c) (AnyObject, Selector) -> Unmanaged<NSString>?
            let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
            let replacement: @convention(block) (AnyObject) -> NSString? = { receiver in
                let title = original(receiver, getter)?.takeUnretainedValue()
                guard let window = receiver as? NSWindow, !isSuspended, marked.contains(window), let name = model?.profileName else { return title }
                return ProfileWindowTitle.marked((title as String?) ?? "", profile: name) as NSString
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
    }

    // MARK: The self-test's comparison

    /// Takes the marker out of every window — the chip, and the name before the title — or puts it
    /// back: what a page measures is compared between the two (`WindowProbe`). Sent by the
    /// self-test only, never by the app.
    static func suspend(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        if suspended {
            isSuspended = true
            let name = model?.profileName ?? ""
            for window in marked.allObjects {
                if let controller = accessory(of: window) { remove(controller, from: window) }
                let plain = ProfileWindowTitle.unmarked(window.title, profile: name)
                window.title = plain
                if !window.isExcludedFromWindowsMenu { NSApp.changeWindowsItem(window, title: plain, filename: false) }
            }
            marked.removeAllObjects()
        } else {
            isSuspended = false
            for window in NSApp.windows where SafariChromeHost.isBrowserWindow(window) && window.isVisible { mark(window) }
        }
    }
}
