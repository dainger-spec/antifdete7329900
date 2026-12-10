import AppKit
import BrowserCore
import Darwin
import Foundation
import OSLog

/// Settings → Diagnostics: a ZIP for support and a short report to paste into a message — what a
/// support person asks first, without what is the user's own.
///
/// The ZIP adds the bounded per-launch journal, live window state, host and network facts,
/// scoped logs and a manifest of partial or unavailable evidence. See SupportTrace and SupportReport.
/// Never in it: a profile's name, tags or notes, a proxy's address or credentials, passwords,
/// cookies, history, addresses visited, request or response bodies. The log keeps the user's data
/// private as it is written (`privacy: .private`, checked by scripts/check_log_privacy.py), and
/// the self-test searches a bundle's bytes for what must not be there. Nothing is sent: the ZIP
/// goes where the person saves it.
@MainActor
enum Diagnostics {
    /// One check the app makes of itself; `passed` nil: a fact, not a check.
    struct Check: Equatable {
        var passed: Bool?
        var text: String
    }

    /// What the report and the state are made from, gathered once.
    struct Snapshot {
        struct Profile {
            var id: UUID
            var pid: Int32?
            var number: Int
            var state: String
            var configuration: ProfileConfiguration?
        }
        var browsing = BrowsingPreferences()
        var root = AppEnvironment.vaultDirectory
        var profiles: [Profile] = []
        var proxies: [ProxyListEntry] = []
        var vault: String
        var updates: String
        var networkGuard: String
        var settings: [String: Any] = [:]
    }

    // MARK: What is gathered

    /// The app as it is now.
    static func snapshot(model: AppModel) -> Snapshot {
        let vault = vaultState(model)
        var snapshot = Snapshot(vault: vault, updates: describe(model.updater?.state), networkGuard: describeGuard())
        snapshot.root = model.repository?.root ?? AppEnvironment.vaultDirectory
        snapshot.profiles = model.profiles.enumerated().map { index, profile in
            let state = model.isBusy(profile.id) ? "starting or encrypting" : model.isRunning(profile.id) ? "running" : "stopped"
            return Snapshot.Profile(id: profile.id, pid: model.manager?.processIdentifier(of: profile.id), number: index + 1, state: state, configuration: try? model.configuration(for: profile.id))
        }
        snapshot.proxies = model.proxyList?.entries ?? []
        snapshot.browsing = model.settings.browsing
        snapshot.settings = settings(model.settings)
        return snapshot
    }

    /// The profiles of `repository` (the self-test's), none running.
    static func snapshot(repository: ProfileRepository) -> Snapshot {
        var snapshot = Snapshot(vault: "unlocked", updates: "not asked", networkGuard: describeGuard())
        snapshot.root = repository.root
        snapshot.profiles = repository.list().enumerated().map { index, profile in
            Snapshot.Profile(id: profile.id, pid: nil, number: index + 1, state: "stopped", configuration: try? repository.loadConfiguration(profile.id))
        }
        return snapshot
    }

    private static func vaultState(_ model: AppModel) -> String {
        let vault: String
        switch model.phase {
        case .recovering: vault = "recovering"
        case .setup: vault = "not set up"
        case .locked: vault = "locked"
        case .unlocked: vault = "unlocked"
        }
        return vault
    }

    /// The short report needs only counts and fixed status labels. Avoid
    /// loading every profile's configuration just to display a preview.
    private struct Facts {
        let vault: String
        let profiles: Int
        let running: Int
        let proxies: Int
        let working: Int
        let networkGuard: String
        let updates: String
    }

    static func preview(model: AppModel) async -> String {
        let proxies = model.proxyList?.entries ?? []
        let facts = Facts(vault: vaultState(model), profiles: model.profiles.count,
                          running: model.profiles.filter { !model.isBusy($0.id) && model.isRunning($0.id) }.count,
                          proxies: proxies.count, working: proxies.filter { $0.lastCheck?.isAlive == true }.count,
                          networkGuard: describeGuard(), updates: describe(model.updater?.state))
        return shortReport(checks: await checks(facts))
    }

    static func checks(_ snapshot: Snapshot) async -> [Check] {
        await checks(Facts(vault: snapshot.vault, profiles: snapshot.profiles.count,
                           running: snapshot.profiles.filter { $0.state == "running" }.count,
                           proxies: snapshot.proxies.count, working: snapshot.proxies.filter { $0.lastCheck?.isAlive == true }.count,
                           networkGuard: snapshot.networkGuard, updates: snapshot.updates))
    }

    private static func checks(_ snapshot: Facts) async -> [Check] {
        let ready: Void? = await beforeDeadline(.seconds(2)) { await ContentRules.prepare() }
        var checks: [Check] = [
            Check(passed: ready == nil ? nil : ContentRules.proxiedProfileRules != nil, text: ready == nil ? "Proxy rule status unavailable before export" : "Rule list of profiles with a proxy compiled (pings, dns-prefetch, this Mac)"),
            Check(passed: ready == nil ? nil : ContentRules.localNetworkRules != nil, text: ready == nil ? "Local rule status unavailable before export" : "Rule list of profiles that protect their local requests compiled"),
            Check(passed: nil, text: "Vault: \(snapshot.vault); profiles: \(snapshot.profiles), running: \(snapshot.running)"),
        ]
        checks.append(Check(passed: nil, text: "Proxies in the list: \(snapshot.proxies), working at their last check: \(snapshot.working)"))
        checks.append(Check(passed: nil, text: "Network guard (WebRTC through SOCKS5 proxies): \(snapshot.networkGuard)"))
        checks.append(Check(passed: nil, text: "Updates: \(snapshot.updates)"))
        checks.append(Check(passed: nil, text: "Profiles in processes of their own: \(ProfileProcess.isEnabled ? "on" : "off")"))
        return checks
    }

    /// Version, macOS, this Mac's Safari and WebKit, and the checks, as text to paste.
    static func shortReport(checks: [Check]) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
        let safariLine: String
        if HostSafari.declared.sharesEngine {
            safariLine = "Safari \(HostSafari.version), WebKit \(WebKitBuild.version)"
        } else {
            safariLine = "Safari \(HostSafari.app?.version ?? "?") with its own WebKit (\(HostSafari.app?.build ?? "?")); "
                + "profiles run WebKit \(WebKitBuild.version) and name Safari \(HostSafari.version)"
        }
        var lines = [
            "Lumen \(version), \(AppEnvironment.isSandboxed ? "App Sandbox" : "without the App Sandbox")",
            "macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(machine), \(ProcessInfo.processInfo.activeProcessorCount) cores",
            safariLine,
            "",
        ]
        for check in checks {
            let mark = check.passed.map { $0 ? "✓" : "✗" } ?? "·"
            lines.append("\(mark) \(check.text)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The settings, and each profile by number: what its settings are, never what is its own.
    static func state(_ snapshot: Snapshot, checks: [Check]) -> Data {
        let profiles: [[String: Any]] = snapshot.profiles.map { profile in
            var entry: [String: Any] = ["number": profile.number, "state": profile.state]
            entry["pid"] = profile.pid
            guard let c = profile.configuration else {
                entry["settings"] = "could not be read"
                return entry
            }
            entry["restoreTabsForProfile"] = snapshot.browsing.keepsSession(for: c)
            entry["connection"] = c.proxy.map { $0.kind.rawValue } ?? (c.checkPrivateRelayAtLaunch ? "privateRelay" : "direct")
            if let proxy = c.proxy {
                let listed = snapshot.proxies.first { ProxyList.sameConnection($0.proxy, proxy) }
                entry["proxyLastCheck"] = listed?.lastCheck.map { $0.isAlive ? "working" : "not working" } ?? "not checked"
                if let check = listed?.lastCheck {
                    entry["proxyCheckedAt"] = check.checkedAt.formatted(.iso8601)
                    entry["proxyVerdict"] = check.diagnosis?.verdict.rawValue
                    entry["proxyFailure"] = check.failure?.rawValue
                    entry["proxyTimingMS"] = check.proxyTimingMilliseconds
                    entry["proxyUDP"] = check.udp?.rawValue
                }
                entry["proxyHasCredentials"] = proxy.username != nil
            }
            entry["ephemeral"] = c.ephemeral
            entry["generation"] = c.deviceGeneration.id
            let version = c.safariVersion.map { value in
                value.range(of: #"^[0-9]{1,4}(\.[0-9]{1,5}){0,4}$"#, options: .regularExpression) != nil ? "Safari \(value)" : "custom"
            }
            entry["userAgent"] = c.userAgent == nil ? (version ?? "this Mac's Safari") : "typed"
            entry["windowSize"] = describe(c.windowSize)
            entry["localRequests"] = c.localRequests.rawValue
            entry["timeZoneAndLanguage"] = c.effectiveLocaleSource.rawValue
            entry["webRTC"] = c.webRTCRouting == .silent ? "silent" : c.effectiveWebRTCPolicy.rawValue
            entry["webRTCChoice"] = c.webRTCMode.rawValue
            entry["searchEngine"] = (c.searchEngine ?? .standard).rawValue
            entry["history"] = c.historyEnabled
            entry["syncCookies"] = c.syncsCookies
            entry["cookieSnapshots"] = c.keepsCookieSnapshots
            entry["tags"] = c.tags.count
            entry["hasNotes"] = !c.notes.isEmpty
            return entry
        }
        let object: [String: Any] = [
            "checks": checks.map { ["passed": $0.passed.map { $0 ? "yes" : "no" } ?? "fact", "text": $0.text] },
            "settings": snapshot.settings,
            "profiles": profiles,
            "proxyList": ["count": snapshot.proxies.count,
                          "typeUnknown": snapshot.proxies.filter { !$0.kindKnown }.count,
                          "working": snapshot.proxies.filter { $0.lastCheck?.isAlive == true }.count],
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
    }

    nonisolated private static let logReadLock = NSLock()
    nonisolated private static let logPredicate = #"subsystem == "PrivacyBrowser" OR subsystem == "PrivacyBrowser.NetworkGuard""#

    // Some old public messages include bundle paths or interpolated exception text.
    // Strip the entire line if it contains an address, local path or credential. Keep
    // system stack frames, but never export free-form exception reasons from OSLog.
    nonisolated private static let sensitive = try! NSRegularExpression(pattern:
        #"(?i)(?:/Users/|/private/|/var/folders/|/Volumes/|/home/|~/|[a-z][\w+.-]*://|\b(?:authorization|cookie|password|passwd|set-cookie|token)\s*[:=]|\b(?:lmd_|lms_|LM[KPN]-)\w+|\b[\w.+-]+@[\w.-]+\.[a-z]+|(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.]))"#)

    nonisolated static func logMessage(format: String, category: String = "", rendered: @autoclosure () -> String) -> String {
        if category == "Exception", format.contains("):") || format.contains("in full:") {
            return "(exception text withheld; see stack and profile timeline)"
        }
        let message = publicMessage(format: format, rendered: rendered())
        guard sensitive.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) == nil else {
            return "(message with private data withheld)"
        }
        return message
    }

    /// Even on Macs configured to keep private arguments, only render explicitly public fields.
    nonisolated private static func publicMessage(format: String, rendered: @autoclosure () -> String) -> String {
        guard !format.isEmpty else { return "(message unavailable)" }
        guard format.contains("%") else { return format }
        let conversions = format.replacingOccurrences(of: "%%", with: "")
            .replacingOccurrences(of: "%{public}", with: "")
        return conversions.contains("%") ? format : rendered()
    }

    // A store snapshot may end before the most recent incident. Check that
    // this export's boundary reached the store, without logging any user data.
    nonisolated private static func currentLog(since launch: Date?) async -> SupportReport.Payload {
        let boundary = UUID()
        Logger(subsystem: "PrivacyBrowser", category: "SupportExport").notice("Collecting support log \(boundary.uuidString, privacy: .public)")
        let end = ContinuousClock.now.advanced(by: .seconds(8))
        var best = SupportReport.Payload("logs/this-run.txt", text: "Current-process log timed out.\n", status: "unavailable")
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(150)) }
            let remaining = ContinuousClock.now.duration(to: end)
            guard remaining > .zero, !Task.isCancelled,
                  let sample = await beforeDeadline(remaining, operation: { appLog(since: launch, boundary: boundary) }) else { break }
            if sample.status == "ok" { return sample }
            if best.status == "unavailable" || sample.status != "unavailable" { best = sample }
            if sample.status == "partial-size-limit" { break }
        }
        return best
    }

    nonisolated private static func appLog(since launch: Date?, boundary: UUID) -> SupportReport.Payload {
        let path = "logs/this-run.txt"
        let limit = 20_000
        guard logReadLock.try() else { return .init(path, text: "The previous log read is still busy.\n", status: "unavailable") }
        defer { logReadLock.unlock() }
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let predicate = NSPredicate(format: logPredicate)
            let position = launch.map { store.position(date: $0.addingTimeInterval(-1)) }
            let entries = try store.getEntries(at: position, matching: predicate)
            var reachedBoundary = false
            var truncated = false
            var lines: [String] = []
            var next = 0
            for entry in entries {
                if Task.isCancelled { break }
                guard let log = entry as? OSLogEntryLog else { continue }
                if log.category == "SupportExport" {
                    if log.composedMessage.contains(boundary.uuidString) { reachedBoundary = true }
                    continue
                }
                let message = logMessage(format: log.formatString, category: log.category, rendered: log.composedMessage)
                let line = "\(log.date.formatted(.iso8601)) pid=\(log.processIdentifier) \(level(log.level)) \(log.subsystem) [\(log.category)] \(message)"
                if lines.count < limit {
                    lines.append(line)
                } else {
                    truncated = true
                    lines[next] = line
                    next = (next + 1) % limit
                }
            }
            guard !lines.isEmpty else { return .init(path, text: "No current-process entries available.\n", status: "unavailable") }
            let status = !reachedBoundary ? "partial-recent-unconfirmed" : (truncated ? "partial-size-limit" : "ok")
            return .init(path, text: (lines[next...] + lines[..<next]).joined(separator: "\n") + "\n", status: status)
        } catch {
            return .init(path, text: "This process's log could not be read (code \((error as NSError).code))\n", status: "unavailable")
        }
    }

    struct LogSections: Sendable {
        let system: SupportReport.Payload
        let current: [String]

        func supplement(_ primary: SupportReport.Payload) -> SupportReport.Payload {
            guard ["unavailable", "partial-recent-unconfirmed"].contains(primary.status), !current.isEmpty else { return primary }
            let reason = String(decoding: primary.data, as: UTF8.self)
            return .init(primary.path, text: reason + "Partial current-process entries from the recent system log. Entries may overlap.\n"
                         + current.suffix(20_000).joined(separator: "\n") + "\n", status: "partial-system-log")
        }
    }

    /// The system log also serves Safari and other WebKit apps. Request only Lumen's events,
    /// then serialize the same selected message fields as the current-process log.
    private static func systemLog(minutes: Int, failures: Bool = false, since launch: Date? = nil) async -> LogSections {
        let path = failures ? "logs/failures-6h.txt" : "logs/system-last-\(minutes)-minutes.txt"
        guard !AppEnvironment.isSandboxed else {
            return .init(system: .init(path, text: "System log unavailable in App Sandbox. See this-run.txt.\n", status: "sandbox"), current: [])
        }
        let filter = failures ? "(\(logPredicate)) AND (messageType == error OR messageType == fault)" : logPredicate
        let raw = await run("/usr/bin/log", ["show", "--last", "\(minutes)m", "--style", "ndjson", "--predicate", filter], timeout: 12)
        return await Task.detached(priority: .utility) {
            systemSections(raw, path: path, pid: getpid(), since: launch)
        }.value
    }

    // Only reuse already permitted, redacted records. Require both PID and
    // launch time so a recycled PID cannot pull another run into this file.
    nonisolated static func systemSections(_ raw: String, path: String, pid owner: Int32, since launch: Date?) -> LogSections {
        let date = DateFormatter() // l10n: not text — macOS log show
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        var current: [String] = []
        let lines = raw.split(separator: "\n").compactMap { line -> String? in
            guard let record = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let subsystem = record["subsystem"] as? String, ["PrivacyBrowser", "PrivacyBrowser.NetworkGuard"].contains(subsystem),
                  let format = record["formatString"] as? String else { return nil }
            let message = logMessage(format: format, category: record["category"] as? String ?? "", rendered: record["eventMessage"] as? String ?? format)
            let time = record["timestamp"] as? String ?? ""
            let category = record["category"] as? String ?? ""
            let pid = record["processID"] as? Int ?? 0
            let level = record["messageType"] as? String ?? ""
            guard category != "SupportExport" else { return nil }
            let line = "\(time) pid=\(pid) \(level) \(subsystem) [\(category)] \(message)"
            if pid == owner, let launch, let at = date.date(from: time), at >= launch { current.append(line) }
            return line
        }
        var text = lines.isEmpty ? "No readable matching Lumen log entries.\n" : lines.joined(separator: "\n") + "\n"
        var status = lines.isEmpty ? "empty-or-unavailable" : "ok"
        if raw.hasSuffix(truncatedOutput) { text += truncatedOutput; status = "partial-time-or-size-limit" }
        if raw.contains("/usr/bin/log ended with") || raw.hasPrefix("/usr/bin/log did not start") { status = "command-failed" }
        return LogSections(system: .init(path, text: text, status: status), current: current)
    }

    /// `--check-safari-chrome` in a process of its own (it loads Safari's frameworks, which this
    /// one must not): the private pieces Safari's hosted window relies on, present or not.
    static func safariChromeCheck() async -> SupportReport.Payload {
        let path = "safari-chrome.txt"
        guard !AppEnvironment.isSandboxed, let executable = try? ProfileExecutable.url() else {
            return .init(path, text: "No isolated helper available.\n", status: "unavailable")
        }
        let raw = await run(executable.path, ["--check-safari-chrome", "--support-capabilities"], timeout: 12)
        // The helper also loads system frameworks. Discard their stderr, paths and free-form errors.
        let lines = raw.split(separator: "\n").filter { line in
            ["PRESENT ", "absent ", "MISSING ", "INCOMPATIBLE ", "CAPABILITY isolatedPageClustering=",
             "SAFARI-CHROME OK", "SAFARI-CHROME MISSING"].contains(where: line.hasPrefix)
        }
        let passed = lines.contains { $0.hasPrefix("SAFARI-CHROME OK") }
        let status = raw.hasSuffix(truncatedOutput) ? "partial-time-or-size-limit" : passed ? "ok" : "failed-or-incomplete"
        return .init(path, text: lines.joined(separator: "\n") + "\n", status: status)
    }

    // MARK: The bundle

    static func bundle(_ snapshot: Snapshot, logMinutes: Int = 30, manager: ProfileManager? = nil) async throws -> Data {
        let started = Date()
        let screens = NSScreen.screens.map { ["width": Int($0.frame.width), "height": Int($0.frame.height),
                                             "scalePercent": Int($0.backingScaleFactor * 100)] }
        let root = snapshot.root
        let pids = snapshot.profiles.compactMap(\.pid)
        let numbers = Dictionary(uniqueKeysWithValues: snapshot.profiles.map { ($0.id, $0.number) })
        let launch = ProcessInfo.startTime(of: getpid())
        async let primary = currentLog(since: launch)
        async let recentLog = systemLog(minutes: logMinutes, since: launch)
        async let failures = systemLog(minutes: 360, failures: true)
        async let chrome = safariChromeCheck()
        async let guardState = GuardDiagnosis.supportCounters()
        async let checksTask = checks(snapshot)
        let capture = await manager?.sampleSupportWindows() ?? SupportRun.Capture()
        let history = await SupportRun.history(root: root)
        async let frameworkSignals = SupportReport.frameworkEvents(history)
        async let tabSignals = SupportReport.frameworkEvents(history, kind: .tabs)
        async let layoutSignals = SupportReport.frameworkEvents(history, kind: .startup)
        let checks = await checksTask
        let recent = await recentLog
        let current = recent.supplement(await primary)
        let entries: [SupportReport.Payload] = [
            .init("report.txt", text: shortReport(checks: checks)),
            .init("state.json", state(snapshot, checks: checks)),
            .init("README.txt", text: readme),
            await chrome, try await guardState,
            current, await frameworkSignals, await layoutSignals, recent.system, await failures.system
        ]
        let tabs = await tabSignals
        return try await Task.detached(priority: .utility) {
            var sections = try SupportReport.timeline(history, numbers: numbers, capture: capture, tabEvents: tabs.data)
            sections.append(tabs)
            sections.append(try SupportReport.system(root: root, screens: screens, processes: pids))
            sections.append(try SupportReport.network())
            sections.append(try SupportReport.crashes(history: history))
            return try SupportReport.archive(sections + entries, started: started)
        }.value
    }

    /// Some Apple APIs do not return promptly on cancellation. Let the report finish with the
    /// available sections even if such a read is still inside the system log daemon.
    nonisolated static func beforeDeadline<T: Sendable>(_ duration: Duration, operation: @escaping @Sendable () async -> T) async -> T? {
        let (stream, result) = AsyncStream<T>.makeStream()
        let reader = Task.detached(priority: .utility) {
            result.yield(await operation())
            result.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: duration)
            result.finish()
        }
        defer { reader.cancel(); timer.cancel() }
        for await value in stream { return value }
        return nil
    }

    /// "Lumen-Diagnostics-2026-10-30-1015.zip".
    static func suggestedFileName(at date: Date = Date()) -> String {
        let formatter = DateFormatter() // l10n: not text — a file name, in a fixed format
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "Lumen-Diagnostics-\(formatter.string(from: date)).zip"
    }

    static let readme = """
    Lumen diagnostics, for support.

    Start with summary.txt and manifest.json. Missing data is unknown, never proof of success.
    report.txt and state.json describe this Mac, app checks and numbered profiles at export.
    tabsRead reports whether a local session existed and how many pages were read.
    tabsAssembled counts native items before navigation. tabsStopped reports the final write.
    A retained previous file means no replacement was requested. It may be absent.
    state/launches.json groups observations by run. Match the run, profile number, PID and
    elapsed milliseconds in logs/profile-timeline.jsonl. A locked or removed profile can have
    no number. The journal covers up to 48 hours, less under load. Older builds have no trace.
    state/windows.json includes recent native window samples. A missing reply can mean a busy,
    exiting or unresponsive process. Samples describe layout and loading, never screen pixels.
    Identical repeated WebKit refusals are sampled at five-second intervals.
    A submitted request can still fail. A commit is a document in history. frameConfirmed is a
    document readiness and animation frame signal, not a guarantee of visible content.
    safari-chrome.txt checks compatibility in a temporary home. Its clustering capability can
    differ from a profile's policy. See the clustering event for overrides actually installed.
    state/system.json and state/network.json describe resources, displays and network settings
    at export. Cached proxy checks in state.json can predate the launch. Check proxyProbe,
    provisionalFailure, webRTCProbe and webRTCDecision in the timeline. UDP alone does not
    prove a WebRTC connection. state/network-guard.json contains aggregate filter counters.
    state/crashes.json contains selected fields of matching LumenProfile crash reports only.
    logs/startup-layout-30m.jsonl groups WebKit main-frame starts, commits, failures and
    first non-empty layouts by launch and temporary page number for the first 90 seconds.
    A layout does not guarantee visibility. Missing OS log entries are inconclusive.
    logs/tab-events-30m.jsonl records Safari tab count mismatches and WebKit page closures.
    A page can close normally. Check the same run and time in the timeline.
    logs/framework-signals-30m.jsonl contains only timestamps, categories and known error
    signals from Safari, WebKit and network subsystems in matching profile processes.
    These can also occur in successful sessions. Apple message bodies are excluded.
    logs/ also contains Lumen's current log and recent system entries from its own subsystems.
    Manifest statuses and byte counts describe each payload. Logs may be limited by macOS.

    Not in it: profiles' names, tags and notes, proxies' addresses and credentials, passwords,
    cookies, history, addresses visited, request and response bodies. In the logs, what is the
    user's is omitted from the message. Nothing was sent: send this file to support yourself.

    """

    // MARK: Helpers

    private static func settings(_ settings: AppSettings) -> [String: Any] {
        [
            "startup": settings.startup.rawValue,
            "confirmQuit": settings.confirmQuit,
            "newProfiles": ["fromTheConnection": settings.newProfileMatchesConnection,
                            "searchEngine": settings.newProfileSearchEngine.rawValue,
                            "randomWindowSize": settings.newProfileRandomWindowSize,
                            "blockLocalRequests": settings.newProfileBlocksLocalRequests,
                            "webRTCAutomatic": settings.newProfileWebRTCAutomatic],
            "proxyFailure": settings.proxyFailure.rawValue,
            "browsing": ["passwordAutoFill": settings.browsing.passwordAutoFill,
                         "newTabsNextToCurrent": settings.browsing.newTabsNextToCurrent,
                         "warnClosingTabs": settings.browsing.warnClosingTabs,
                         "pageZoom": settings.browsing.pageZoom,
                         "downloadFolder": settings.browsing.downloadFolder == nil ? "Downloads" : "another folder",
                         "askWhereToSave": settings.browsing.askWhereToSave,
                         "dockInitials": settings.browsing.dockInitials,
                         "restoreTabs": settings.browsing.restoreTabs],
            "profilesInOwnProcesses": ProfileProcess.isEnabled,
        ]
    }

    /// Do not interpolate a transport error, feed string or local path into
    /// the report. The updater itself keeps the actionable message on screen.
    static func describe(_ state: UpdateState?) -> String {
        switch state {
        case nil: return "not available"
        case .idle?: return "not asked yet"
        case .upToDate?: return "up to date"
        case .checking?: return "checking"
        case .available?: return "update available"
        case .downloading?: return "downloading"
        case .ready?: return "ready to install"
        case .blocked(_, .translocated)?: return "blocked (translocated)"
        case .blocked(_, .notWritable)?: return "blocked (not writable)"
        case .failed?: return "last check or download failed"
        }
    }

    /// The installed guard's state (`NetworkGuardState`), and what stopped the last attempt to
    /// install it, if anything did.
    @MainActor private static func describeGuard() -> String {
        let shared = NetworkGuard.shared
        var text = shared.checking ? "checking" : shared.installedState.rawValue
        switch shared.problem {
        case nil: break
        case .other?: text += "; last attempt failed"
        case let problem?: text += "; last attempt: \(problem)"
        }
        return text
    }

    private static func describe(_ size: WindowSize?) -> String {
        switch size {
        case nil: return "as it is"
        case let .mac(screen)?: return screen.rawValue
        case let .custom(width, height)?: return "\(width)x\(height)"
        }
    }

    nonisolated private static func level(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .debug: return "debug"
        case .info: return "info"
        case .notice: return "notice"
        case .error: return "error"
        case .fault: return "fault"
        default: return "-"
        }
    }

    /// "arm64", "x86_64".
    private static var machine: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// A tool's output (at most 20 MB), or why there is none.
    nonisolated private static let truncatedOutput = "(Diagnostic output incomplete: time or size limit reached.)\n"

    nonisolated static func run(_ path: String, _ arguments: [String], timeout: TimeInterval) async -> String {
        await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            do {
                try process.run()
            } catch {
                return "\(path) did not start: \(error.localizedDescription)\n"
            }
            let deadline = DispatchTime.now() + timeout
            let limit = 20 * 1024 * 1024
            let descriptor = output.fileHandleForReading.fileDescriptor
            var pollFD = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            var data = Data()
            var eof = false
            while DispatchTime.now() < deadline && data.count < limit {
                if eof {
                    if !process.isRunning {
                        let text = String(decoding: data, as: UTF8.self)
                        return text + (process.terminationStatus == 0 ? "" : "\n(\(path) ended with \(process.terminationStatus))\n")
                    }
                    usleep(20_000)
                    continue
                }
                let available = poll(&pollFD, 1, 50)
                if available == 0 || (available < 0 && errno == EINTR) { continue }
                if available < 0 { break }
                let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                if count < 0 { break }
                if count == 0 { eof = true; continue }
                data.append(contentsOf: buffer.prefix(min(count, limit - data.count)))
            }
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            return String(decoding: data, as: UTF8.self) + "\n" + truncatedOutput
        }.value
    }
}
