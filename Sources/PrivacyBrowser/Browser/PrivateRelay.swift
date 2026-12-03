import BrowserCore
import Foundation
import ObjCExceptions
import WebKit

/// WebKit reports the main document's last load. An IP check can take a different route.
enum PagePrivateRelay: Equatable {
    case unavailable, loading, unconfirmed, reported

    @MainActor
    static func read(_ page: WKWebView?) -> Self {
        guard let page else { return .unavailable }
        guard !page.isLoading else { return .loading }
        guard let url = page.url, let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil,
              page.backForwardList.currentItem?.url == url else { return .unavailable }
        var reported: Bool?
        guard PBCatchException({ reported = WebKitPreferences.bool(page, "_wasPrivateRelayed") }) == nil,
              let reported else { return .unavailable }
        return reported ? .reported : .unconfirmed
    }

    var label: String {
        switch self {
        case .unavailable: return L("connection.noData")
        case .loading: return L("connection.privateRelay.loading")
        case .unconfirmed: return L("connection.privateRelay.unconfirmed")
        case .reported: return L("connection.privateRelay.reported")
        }
    }
}

/// These WebKit preferences request system routing for eligible loads. macOS can
/// still consider a destination ineligible, even with every failure policy set.
@MainActor
enum PrivateRelay {
    enum Failure: LocalizedError {
        case unsupported, unconfirmed, unreachable

        var errorDescription: String? {
            switch self {
            case .unsupported: return L("privateRelay.error.unsupported")
            case .unconfirmed: return L("privateRelay.error.unconfirmed")
            case .unreachable: return L("privateRelay.error.unreachable")
            }
        }
    }

    /// Preserve the existing page policy, including Safari's HTTPS and tracking settings.
    @discardableResult
    static func request(in preferences: WKWebpagePreferences) -> Bool {
        let get = NSSelectorFromString("_networkConnectionIntegrityPolicy")
        let set = NSSelectorFromString("_setNetworkConnectionIntegrityPolicy:")
        guard let getter = class_getInstanceMethod(type(of: preferences), get),
              let setter = class_getInstanceMethod(type(of: preferences), set),
              method_getNumberOfArguments(getter) == 2, method_getNumberOfArguments(setter) == 3 else { return false }
        let resultType = method_copyReturnType(getter)
        let argumentType = method_copyArgumentType(setter, 2)
        defer { free(resultType); free(argumentType) }
        guard String(cString: resultType) == "Q", let argumentType, String(cString: argumentType) == "Q" else { return false }
        typealias Get = @convention(c) (NSObject, Selector) -> UInt
        typealias Set = @convention(c) (NSObject, Selector, UInt) -> Void
        let read = unsafeBitCast(method_getImplementation(getter), to: Get.self)
        let write = unsafeBitCast(method_getImplementation(setter), to: Set.self)
        // _WKWebsiteNetworkConnectionIntegrityPolicy in WKWebpagePreferencesPrivate.h.
        let enabled: UInt = 1 << 0
        let failClosed: UInt = 1 << 4
        let failClosedForAllHosts: UInt = 1 << 9
        let strictFailClosed: UInt = 1 << 10
        var requested = enabled | failClosed
        if #available(macOS 26, *) { requested |= failClosedForAllHosts | strictFailClosed }
        var applied = false
        let exception = PBCatchException {
            guard WebKitPreferences.setBool(preferences, "_setAllowPrivacyProxy:", true) else { return }
            write(preferences, set, read(preferences, get) | requested)
            applied = WebKitPreferences.bool(preferences, "_allowPrivacyProxy") == true
                && read(preferences, get) & requested == requested
        }
        return exception == nil && applied
    }

    /// Use the same store, process and page preferences as the tabs about to open.
    /// A separate URLSession could take another route. Never infer relay use from the IP.
    static func check(session: BrowserSession) async throws -> ProxyGeoLookup.Result {
        guard session.configuration.proxy == nil, let store = session.dataStore else { throw Failure.unsupported }
        let configuration = session.makeWebViewConfiguration()
        guard request(in: configuration.defaultWebpagePreferences) else { throw Failure.unsupported }
        let page = WKWebView(frame: .zero, configuration: configuration)
        guard page.configuration.websiteDataStore === store else { throw Failure.unsupported }
        let check = RelayNavigation()
        page.navigationDelegate = check
        defer {
            page.navigationDelegate = nil
            page.stopLoading()
        }
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let deadline = start + .seconds(12)
        let probe = URLRequest(url: check.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        guard page.load(probe) != nil else { throw Failure.unreachable }
        while !check.finished || page.isLoading {
            if let failure = check.failure { throw failure }
            guard ContinuousClock.now < deadline else { throw Failure.unreachable }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        if let failure = check.failure { throw failure }
        guard check.receivedResponse, page.url == check.url else { throw Failure.unreachable }
        switch PagePrivateRelay.read(page) {
        case .reported: break
        case .unconfirmed: throw Failure.unconfirmed
        case .loading, .unavailable: throw Failure.unsupported
        }
        var result = ProxyGeoLookup.Result()
        result.answered = true
        let elapsed = start.duration(to: .now).components
        result.latency = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        // Location is optional. Only show the IP returned by this same verified document.
        if let json = try? await page.callAsyncJavaScript("return document.body.innerText", contentWorld: .defaultClient) as? String {
            result.location = ProxyLocation.parse(Data(json.utf8), timeZoneKeyPath: ["timezone"],
                                                 countryKeyPath: ["country"], proxyEndpoint: "private-relay")
        }
        try Task.checkCancellation()
        return result
    }
}

@MainActor
private final class RelayNavigation: NSObject, WKNavigationDelegate {
    let url = URL(string: "https://lumenbrowser.io/check-info?relay=\(UUID().uuidString)")!
    private(set) var finished = false
    private(set) var receivedResponse = false
    private(set) var failure: PrivateRelay.Failure?

    private func fail(_ reason: PrivateRelay.Failure = .unreachable) {
        if failure == nil { failure = reason }
        finished = true
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        guard action.targetFrame?.isMainFrame == true, action.request.url == url else {
            fail()
            decisionHandler(.cancel, preferences)
            return
        }
        guard PrivateRelay.request(in: preferences) else {
            fail(.unsupported)
            decisionHandler(.cancel, preferences)
            return
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard response.isForMainFrame, let http = response.response as? HTTPURLResponse,
              http.url == url, http.statusCode == 200, http.mimeType == "application/json" else {
            fail()
            decisionHandler(.cancel)
            return
        }
        receivedResponse = true
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }
}
