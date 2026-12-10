import AppKit
import BrowserCore
import Darwin
import ObjCExceptions
import WebKit

/// The entire child → support boundary. Keep the payload typed. Never pass descriptions,
/// exception text, a request, a cookie, or the ProfileEvent itself to the journal.
enum SupportEvent: Codable, Sendable {
    case requested(build: Int, window: Bool)
    case launchReturnedWithoutSession
    case configuration(proxy: ProxySettings.Kind?, privateRelay: Bool, ephemeral: Bool, startPage: Bool)
    case proxyProbe(ProxyDiagnosis.Verdict)
    case proxyResponse(answered: Bool, authenticationRequired: Bool, locationKnown: Bool)
    case homePreparing, homeReady, archiveConflict, childStarted, childEntered, homeBusy, grantRead, networkConfigured
    case stores(created: Int, permissionsRepaired: Int, setAside: Int, failed: Int)
    case frameworksLoaded, structuralCheckPassed, chromePrepared, nativeWindowReady, ownWindowReady
    case readyWithoutWindow, firstVisibleWebPageCommitted
    case clustering(availabilityOverride: Bool, managerDisabled: Bool, sorterDisabled: Bool, policyDisabled: Bool?, preservesTabs: Bool?)
    case missingTabArrangement(retained: Int)
    case invalidInsertion(index: Int, tabs: Int)
    enum TabDecision: String, Codable, Sendable { case disabled, temporary, historyDisabled, absent, read }
    case tabsRead(decision: TabDecision, windows: Int, tabs: Int)
    case tabsReadFailed(Failure), tabsWriteFailed(Failure)
    case tabsStopped(success: Bool, retainedPrevious: Bool, windows: Int?, tabs: Int?)
    case tabsAssembled(windows: Int, tabs: Int, partial: Bool)
    case firstWindowInteraction
    case emptyStripRecovery(window: Int, hadSelection: Bool, afterReturn: Bool)
    case defaultHomeLost(window: Int)
    case opening(window: Int, restored: Bool)
    case attachment(window: Int, selected: Bool, tabs: Int?, profilePage: Bool)
    case submitted(window: Int, accepted: Bool, threw: Bool)
    case loading(window: Int), committed(window: Int), frameConfirmed(window: Int)
    case frameCheckFailed(window: Int, error: Failure)
    case changedTab(window: Int), superseded(window: Int), loadStopped(window: Int)
    case deadline(window: Int, accepted: Bool, committed: Bool), recoveryRefused(window: Int)
    case provisionalFailure(window: Int?, matched: Bool, error: Failure)
    case retry(window: Int), offProfileStore, missingNavigation
    case addressSubmitted(window: Int, selected: Bool, page: Bool)
    case addressStarted, addressRecovery, addressRefused, newTabAddress, openingEditPreserved
    case exception(kind: ExceptionKind, hint: ExceptionHint, frames: [Frame])
    // Several unrelated failures share the same translated sheet. Record the
    // requesting branch separately from presentation (a sheet may already be up).
    enum NoticeOrigin: String, Codable, Sendable {
        case addressNavigation, inspector, menuException, keyException, clickException, otherException
    }
    case unavailableRequested(origin: NoticeOrigin)
    case noticeShown, noticeSuppressed
    case launchFailed(Failure), profileReportedError
    case webRTCProbe(guardState: NetworkGuardState, udp: ProxyUDPSupport)
    case webRTCDecision(relay: Bool, silent: Bool, refusal: WebRTCRefusal?)
    case cookiesRestored(count: Int), sealing, sealed(forced: Bool, attempts: Int, pagesClosed: Int)
    case exited(status: Int32, signal: Bool)
    case transport(engaged: Bool, proxy: Bool, views: Int, offStore: Int, missingProxy: Int, trustChecks: Int, trustRefused: Int)
    case windows(request: UUID?, nativeCount: Int, listedTabs: Int?, visible: [Window])

    struct Failure: Codable, Sendable {
        enum Domain: String, Codable { case url, webKit, cfNetwork, posix, cocoa, other }
        struct Code: Codable, Sendable {
            let domain: Domain
            let code: Int
            init(_ error: NSError) {
                switch error.domain {
                case NSURLErrorDomain: domain = .url
                case WKError.errorDomain: domain = .webKit
                case "kCFErrorDomainCFNetwork": domain = .cfNetwork
                case NSPOSIXErrorDomain: domain = .posix
                case NSCocoaErrorDomain: domain = .cocoa
                default: domain = .other
                }
                code = error.code
            }
        }
        let error: Code
        let underlying: Code?
        init(_ source: Error) {
            let value = source as NSError
            error = Code(value)
            underlying = (value.userInfo[NSUnderlyingErrorKey] as? NSError).map(Code.init)
        }
    }

    enum ExceptionHint: String, Codable {
        case tabView, indexRange, missingNavigation, nilObject, unrecognizedSelector, constraint, other
        init(_ reason: String?) {
            let text = reason?.lowercased() ?? ""
            if text.contains("tabview") { self = .tabView }
            else if text.contains("index") && (text.contains("bound") || text.contains("range")) { self = .indexRange }
            else if text.contains("navigation") && text.contains("nil") { self = .missingNavigation }
            else if text.contains("nil") { self = .nilObject }
            else if text.contains("unrecognized selector") { self = .unrecognizedSelector }
            else if text.contains("constraint") { self = .constraint }
            else { self = .other }
        }
    }

    enum ExceptionKind: String, Codable {
        case NSInvalidArgumentException, NSRangeException, NSInternalInconsistencyException, NSGenericException, other
    }

    /// Module-relative offsets survive ASLR. Retain a recognizable Objective-C method
    /// when available. Revalidate on decode, including when reading an old journal.
    struct Frame: Codable, Sendable {
        enum Image: String, Codable {
            case Safari, SafariShared, SafariSharedUI, SafariPlatformSupport, SafariCore, WebKit, WebCore
            case AppKit, Foundation, CoreFoundation, Lumen, LumenProfile, other
        }
        struct Method: Codable, Sendable {
            private let name: String
            private static let pattern = try! NSRegularExpression(pattern:
                #"[+-]\[[A-Za-z_][A-Za-z0-9_.()]{0,90} [A-Za-z_][A-Za-z0-9_:]{0,160}\]"#)
            init?(_ symbol: String) {
                guard let match = Self.pattern.firstMatch(in: symbol, range: NSRange(symbol.startIndex..., in: symbol)),
                      let range = Range(match.range, in: symbol) else { return nil }
                name = String(symbol[range])
            }
            init(from decoder: Decoder) throws {
                let input = try decoder.singleValueContainer()
                guard let method = Method(try input.decode(String.self)) else {
                    throw DecodingError.dataCorruptedError(in: input, debugDescription: "Invalid method")
                }
                self = method
            }
            func encode(to encoder: Encoder) throws {
                var output = encoder.singleValueContainer()
                try output.encode(name)
            }
        }

        let image: Image
        let offset: UInt
        let method: Method?
        init?(_ address: NSNumber, symbol: String?) {
            let pc = address.uintValue
            var info = Dl_info()
            guard let pointer = UnsafeRawPointer(bitPattern: pc), dladdr(pointer, &info) != 0,
                  let base = info.dli_fbase, pc >= UInt(bitPattern: base), let path = info.dli_fname else { return nil }
            image = Image(rawValue: (String(cString: path) as NSString).lastPathComponent) ?? .other
            offset = pc - UInt(bitPattern: base)
            method = symbol.flatMap(Method.init)
        }
    }

    struct Window: Codable, Sendable {
        let number, width, height: Int
        let key, minimized, sheet, visiblePage: Bool
        // A WebKit view may exist and return a snapshot while AppKit considers
        // its window fully covered. Older journals lack this observation.
        let windowUnoccluded: Bool?
        let loading, hasDocument, profileStore: Bool?
        let progressPercent: Int?
        let webContentPID: Int32?
        @MainActor init(_ window: NSWindow) {
            number = window.windowNumber
            width = Int(exactly: window.frame.width.rounded()) ?? 0
            height = Int(exactly: window.frame.height.rounded()) ?? 0
            key = window.isKeyWindow
            minimized = window.isMiniaturized
            windowUnoccluded = window.occlusionState.contains(.visible)
            sheet = window.attachedSheet != nil
            let page = SafariChromeHost.frontPage(in: window)
            visiblePage = page != nil
            loading = page?.isLoading
            hasDocument = page.map { $0.backForwardList.currentItem != nil }
            profileStore = page.map { $0.configuration.websiteDataStore === ProfileNetworkGuard.session?.dataStore }
            progressPercent = page.flatMap { Int(exactly: (100 * $0.estimatedProgress).rounded()) }
            let pid = WebContentIdentity.pid(of: page)
            webContentPID = pid > 0 ? pid : nil
        }
    }

    var isIncident: Bool {
        switch self {
        case .missingTabArrangement, .defaultHomeLost, .emptyStripRecovery, .invalidInsertion, .offProfileStore, .missingNavigation, .exception, .unavailableRequested, .noticeShown, .addressRefused,
             .launchFailed, .profileReportedError, .provisionalFailure, .loadStopped, .deadline, .recoveryRefused,
             .homeBusy, .archiveConflict, .launchReturnedWithoutSession, .frameCheckFailed: return true
        case .tabsReadFailed, .tabsWriteFailed: return true
        case .tabsStopped(let success, _, _, _): return !success
        case .tabsAssembled(_, _, let partial): return partial
        case .submitted(_, let accepted, _): return !accepted
        case .stores(_, _, let setAside, let failed): return setAside > 0 || failed > 0
        case .proxyProbe(let verdict): return verdict != .works && verdict != .reachable
        case .proxyResponse(let answered, let auth, _): return !answered || auth
        case .exited(let status, let signal): return signal || status != 0
        default: return false
        }
    }
}

@MainActor
enum WebContentIdentity {
    static func pid(of view: WKWebView?) -> pid_t {
        let key = "_webProcessIdentifier"
        guard let view, view.responds(to: NSSelectorFromString(key)) else { return 0 }
        var result: pid_t = 0
        guard PBCatchException({ result = (view.value(forKey: key) as? NSNumber)?.int32Value ?? 0 }) == nil else { return 0 }
        return result
    }
}

/// A child uses the existing one-way event pipe. It never needs permission to write the
/// manager's files, and cannot choose a launch id, profile id, file name or log message.
struct SupportSample: Codable, Sendable {
    var at = Date()
    var uptime = ProcessInfo.processInfo.systemUptime
    let event: SupportEvent

    @MainActor private static var lastRefusal: (window: Int, threw: Bool, time: TimeInterval)?

    @MainActor static func exception(_ value: NSException) {
        guard SystemOpen.isProfileProcess else { return }
        let symbols = value.callStackSymbols
        let frames = value.callStackReturnAddresses.prefix(32).enumerated().compactMap { index, pc in
            SupportEvent.Frame(pc, symbol: symbols.indices.contains(index) ? symbols[index] : nil)
        }
        record(.exception(kind: .init(rawValue: value.name.rawValue) ?? .other, hint: .init(value.reason), frames: frames))
    }

    @MainActor static func record(_ event: SupportEvent) {
        guard SystemOpen.isProfileProcess else { return }
        // The existing attachment loop can see the same nil navigation every 200 ms.
        // Keep transitions and an occasional repeat, leaving room for the next failure.
        if case .submitted(let window, false, let threw) = event {
            let now = ProcessInfo.processInfo.systemUptime
            if let last = lastRefusal, last.window == window, last.threw == threw, now - last.time < 5 { return }
            lastRefusal = (window, threw, now)
        } else {
            switch event {
            case .submitted, .opening, .addressSubmitted: lastRefusal = nil
            default: break
            }
        }
        ProfileSessionHost.send(.support(SupportSample(event: event)))
    }

    @MainActor private static var sampledFirstFrame = false

    @MainActor static func firstFrame() {
        guard !sampledFirstFrame else { return }
        sampledFirstFrame = true
        windows()
    }

    @MainActor static func windows(request: UUID? = nil) {
        guard SystemOpen.isProfileProcess else { return }
        // A failing private getter must never turn a support request into another alert.
        _ = PBCatchException { collectWindows(request: request) }
    }

    @MainActor private static func collectWindows(request: UUID?) {
        let views = ProfileNetworkGuard.liveWebViews
        let proxy = !(ProfileNetworkGuard.proxies ?? []).isEmpty
        let trust = ServerTrust.tally.counts
        record(.transport(engaged: ProfileNetworkGuard.isEngaged, proxy: proxy, views: views.count,
                          offStore: views.filter { $0.configuration.websiteDataStore !== ProfileNetworkGuard.session?.dataStore }.count,
                          missingProxy: proxy ? views.filter { $0.configuration.websiteDataStore.proxyConfigurations.isEmpty }.count : 0,
                          trustChecks: trust.evaluated, trustRefused: trust.refused))
        let windows = NSApp.windows.filter { ($0.isVisible || $0.isMiniaturized) && SafariChromeHost.isBrowserWindow($0) }
        record(.windows(request: request, nativeCount: windows.count, listedTabs: SafariTabs.supportTabCount(),
                        visible: windows.prefix(16).map(SupportEvent.Window.init)))
    }
}

/// Only the manager writes. Two bounded generations cover recent sessions across exits,
/// even when unified logging is unavailable. All disk work runs off the browser/UI thread.
struct SupportRun: Sendable {
    let root: URL
    let profile: UUID
    let id = UUID()
    let start = ProcessInfo.processInfo.systemUptime

    struct Row: Codable, Sendable {
        let profile, run: UUID
        let pid: Int32
        let at: Date
        let elapsedMS: Int
        let event: SupportEvent
    }

    func record(_ event: SupportEvent, pid: Int32 = getpid()) {
        receive(SupportSample(event: event), pid: pid)
    }

    @discardableResult func receive(_ sample: SupportSample, pid: Int32) -> Row? {
        guard sample.uptime.isFinite, abs(sample.uptime - start) < 1e10 else { return nil }
        let row = Row(profile: profile, run: id, pid: pid, at: sample.at,
                      elapsedMS: Int((sample.uptime - start) * 1000), event: sample.event)
        Self.queue.async { Self.append(row, root: root) }
        return row
    }

    private static let queue = DispatchQueue(label: "Lumen.support.journal", qos: .utility)
    static let limit = 1_048_576
    static let horizon: TimeInterval = 48 * 3600
    private static let current = "recent.jsonl", previous = "previous.jsonl"
    static func directory(_ root: URL) -> URL { root.appendingPathComponent("Support.noindex", isDirectory: true) }

    /// Never follow a link, open a FIFO or export raw bytes, even if a journal was
    /// damaged or replaced. A directory lock serializes rotation across managers.
    private static func locked<T>(_ root: URL, create: Bool, body: (Int32) -> T) -> T? {
        let path = directory(root).path
        if create, mkdir(path, 0o700) == 0 {
            var folder = directory(root)
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try? folder.setResourceValues(flags)
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
        return body(fd)
    }

    private static func file(_ dir: Int32, _ name: String, writing: Bool) -> (FileHandle, stat)? {
        let flags = writing ? O_WRONLY | O_APPEND | O_CREAT : O_RDONLY
        let fd = openat(dir, name, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(),
              !writing || fchmod(fd, 0o600) == 0 else {
            close(fd)
            return nil
        }
        return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), info)
    }

    private static func append(_ row: Row, root: URL) {
        guard var data = try? JSONEncoder().encode(row), data.count < 16_384 else { return }
        data.append(10)
        locked(root, create: true) { dir in
            guard let (handle, info) = file(dir, current, writing: true) else { return }
            let now = Date().timeIntervalSince1970
            if let (_, old) = file(dir, previous, writing: false), now - Double(old.st_mtimespec.tv_sec) > horizon {
                _ = unlinkat(dir, previous, 0)
            }
            if now - Double(info.st_mtimespec.tv_sec) > horizon {
                guard ftruncate(handle.fileDescriptor, 0) == 0 else { return }
                try? handle.write(contentsOf: data)
            } else if info.st_size + Int64(data.count) > limit || now - Double(info.st_birthtimespec.tv_sec) > horizon / 2 {
                guard renameat(dir, current, dir, previous) == 0,
                      let (fresh, _) = file(dir, current, writing: true) else { return }
                try? fresh.write(contentsOf: data)
            } else {
                try? handle.write(contentsOf: data)
            }
        }
    }

    /// Keep live evidence independently of journal writes. A busy or unwritable
    /// directory must never make an older sample look like this export's answer.
    struct Capture: Sendable {
        let request = UUID()
        var targets: Set<UUID> = []
        var answers: [UUID: Row] = [:]
    }

    struct History: Sendable {
        var rows: [Row] = []
        var skipped = 0
        var rotated = false
        var available = false
    }

    static func history(root: URL, now: Date = Date()) async -> History {
        await withCheckedContinuation { continuation in
            queue.async {
                let result = locked(root, create: false) { dir in
                    var history = History()
                    for name in [previous, current] {
                        guard let (handle, info) = file(dir, name, writing: false), info.st_size <= limit,
                              let bytes = try? handle.read(upToCount: limit) else { continue }
                        history.available = true
                        if name == previous { history.rotated = true }
                        for line in bytes.split(separator: 10) {
                            guard line.count < 16_384, let row = try? JSONDecoder().decode(Row.self, from: Data(line)),
                                  row.at <= now.addingTimeInterval(60), now.timeIntervalSince(row.at) <= horizon else {
                                history.skipped += 1
                                continue
                            }
                            history.rows.append(row)
                        }
                    }
                    return history
                }
                continuation.resume(returning: result ?? History())
            }
        }
    }
}
