import AppKit
import BrowserCore
import WebKit

/// A failed request belongs to one Safari window and selection. Never send it
/// automatically just because the user selected another tab or a view appeared.
@MainActor
final class SafariPageRetry: NSVisualEffectView {
    private let destination: URL
    private let selection: ObjectIdentifier?
    private let document: WKBackForwardListItem?
    private let message = NSTextField(wrappingLabelWithString: L("safari.page.failed"))

    /// Manual retries and slow requests can finish after the startup cover is
    /// gone. Keep no web view, tab, or navigation alive on their behalf.
    @MainActor
    private final class Pending {
        let started = ContinuousClock.now
        weak var navigation: WKNavigation?
        weak var page: WKWebView?
        weak var tab: NSObject?
        let address: URL
        let previousItem: WKBackForwardListItem?

        init(_ navigation: WKNavigation, _ page: WKWebView, _ tab: NSObject, _ address: URL) {
            self.navigation = navigation
            self.page = page
            self.tab = tab
            self.address = address
            previousItem = page.backForwardList.currentItem
        }
    }

    private static let pending = NSMapTable<NSWindow, Pending>.weakToStrongObjects()

    static func watch(_ navigation: WKNavigation, on page: WKWebView, in window: NSWindow, address: URL) {
        guard let tab = SafariTabs.selectedItem(in: window) else { return }
        pending.setObject(Pending(navigation, page, tab, address), forKey: window)
    }

    static func isFailure(_ error: NSError, of address: URL) -> Bool {
        guard isNetworkFailure(error) else { return false }
        if let failed = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
            return failed == address
        }
        return error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String == address.absoluteString
    }

    // Safari can keep the previous document or commit its own error page.
    // A different commit (e.g. Back or a bookmark) supersedes the action.
    static func stillRelevant(_ address: URL, on page: WKWebView, previous: WKBackForwardListItem?) -> Bool {
        guard let current = page.backForwardList.currentItem else { return previous == nil }
        return current === previous || current.url == address || current.initialURL == address
    }

    private static func isNetworkFailure(_ error: NSError) -> Bool {
        error.domain == NSURLErrorDomain &&
            [NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut,
             NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed].contains(error.code)
    }

    static func failed(_ navigation: WKNavigation?, on page: WKWebView, error: NSError) {
        guard let window = page.window, let request = pending.object(forKey: window),
              request.page === page else { return }
        let swapped = ContinuousClock.now - request.started < .seconds(65) && isFailure(error, of: request.address)
        guard (navigation != nil && request.navigation === navigation) || swapped else { return }
        guard isNetworkFailure(error) else {
            pending.removeObject(forKey: window)
            return
        }
        // Let Safari finish processing the failure before inspecting the page.
        Task { @MainActor [weak window] in
            for _ in 0..<50 {
                try? await Task.sleep(for: .milliseconds(100))
                guard let window, pending.object(forKey: window) === request, let tab = request.tab,
                      SafariTabs.selectedItem(in: window) === tab, let page = request.page,
                      page.window === window, !SafariTabs.isLeaving else { return }
                if !page.isLoading {
                    guard stillRelevant(request.address, on: page, previous: request.previousItem) else {
                        pending.removeObject(forKey: window)
                        return
                    }
                    offer(request.address, in: window)
                    return
                }
            }
        }
    }

    static func dismiss(in window: NSWindow) {
        pending.removeObject(forKey: window)
        window.contentView?.subviews.compactMap { $0 as? SafariPageRetry }.forEach { $0.removeFromSuperview() }
    }

    static func offer(_ address: URL, in window: NSWindow) {
        guard !SafariTabs.isLeaving, let content = window.contentView,
              SafariChromeHost.isBrowserWindow(window), OpenTabs.isRestorable(address),
              !HostedDownloads.shared.addresses.contains(address) else { return }
        dismiss(in: window)
        let banner = SafariPageRetry(address, in: window)
        content.addSubview(banner, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            banner.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            banner.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -24),
            banner.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24)
        ])
        // Safari does not consistently notify the host about selection changes.
        Task { @MainActor [weak banner] in
            while banner?.window != nil {
                try? await Task.sleep(for: .milliseconds(300))
                guard let banner, let window = banner.window else { return }
                if !banner.isCurrent(in: window) {
                    banner.removeFromSuperview()
                    return
                }
            }
        }
    }

    private init(_ url: URL, in window: NSWindow) {
        destination = url
        selection = SafariTabs.selectedItem(in: window).map(ObjectIdentifier.init)
        document = SafariChromeHost.frontPage(in: window)?.backForwardList.currentItem
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        let retry = NSButton(title: L("safari.page.retry"), target: self, action: #selector(tryAgain))
        retry.identifier = NSUserInterfaceItemIdentifier("LumenRetryPage")
        let close = NSButton(title: L("common.close"), target: self, action: #selector(closeBanner))
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: L("common.close"))
        close.imagePosition = .imageOnly
        close.isBordered = false
        let stack = NSStackView(views: [message, retry, close])
        stack.setVisibilityPriority(.mustHold, for: retry)
        stack.setVisibilityPriority(.mustHold, for: close)
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        ])
    }

    required init?(coder: NSCoder) { nil }

    private func isCurrent(in window: NSWindow) -> Bool {
        guard !SafariTabs.isLeaving, window.isVisible || window.isMiniaturized,
              SafariTabs.selectedItem(in: window).map(ObjectIdentifier.init) == selection else { return false }
        let page = SafariChromeHost.frontPage(in: window)
        return page?.backForwardList.currentItem === document && page?.isLoading != true
    }

    @objc private func closeBanner() { removeFromSuperview() }

    @objc private func tryAgain() {
        guard let window, isCurrent(in: window), window.attachedSheet == nil else {
            removeFromSuperview()
            return
        }
        if SafariTabs.retryPage(destination, in: window) {
            removeFromSuperview()
        } else {
            message.stringValue = L("safari.page.stillUnavailable")
        }
    }
}
