import AppKit
import BrowserCore
import Darwin
import Foundation
import OSLog

/// Settings → Diagnostics: a ZIP for support and a short report to paste into a message — what a
/// support person asks first, without what is the user's own.
///
/// In the ZIP: the short report (versions, macOS, this Mac's Safari and WebKit, the checks the app
/// makes of itself), the state (settings, and the profiles by number: running or not, the kind of
/// connection and what their settings are), the app's log of this run and, where the build can
/// read the system's log, the last half hour of Lumen's own log subsystems.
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
            var number: Int
            var state: String
            var configuration: ProfileConfiguration?
        }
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
        snapshot.profiles = model.profiles.enumerated().map { index, profile in
            let state = model.isBusy(profile.id) ? "starting or encrypting" : model.isRunning(profile.id) ? "running" : "stopped"
            return Snapshot.Profile(number: index + 1, state: state, configuration: try? model.configuration(for: profile.id))
        }
        snapshot.proxies = model.proxyList?.entries ?? []
        snapshot.settings = settings(model.settings)
        return snapshot
    }

    /// The profiles of `repository` (the self-test's), none running.
    static func snapshot(repository: ProfileRepository) -> Snapshot {
        var snapshot = Snapshot(vault: "unlocked", updates: "not asked", networkGuard: describeGuard())
        snapshot.profiles = repository.list().enumerated().map { index, profile in
            Snapshot.Profile(number: index + 1, state: "stopped", configuration: try? repository.loadConfiguration(profile.id))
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
            guard let c = profile.configuration else {
                entry["settings"] = "could not be read"
                return entry
            }
            entry["connection"] = c.proxy.map { $0.kind.rawValue } ?? (c.checkPrivateRelayAtLaunch ? "privateRelay" : "direct")
            if let proxy = c.proxy {
                let listed = snapshot.proxies.first { ProxyList.sameConnection($0.proxy, proxy) }
                entry["proxyLastCheck"] = listed?.lastCheck.map { $0.isAlive ? "working" : "not working" } ?? "not checked"
                entry["proxyHasCredentials"] = proxy.username != nil
            }
            entry["ephemeral"] = c.ephemeral
            entry["generation"] = c.deviceGeneration.id
            entry["userAgent"] = c.userAgent == nil ? (c.safariVersion.map { "Safari \($0)" } ?? "this Mac's Safari") : "typed"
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

    /// A Mac can be configured to record private log arguments. Export only the template of a
    /// message with a private or unclassified argument, even when the stored message includes it.
    nonisolated static func logMessage(format: String, rendered: @autoclosure () -> String) -> String {
        guard !format.isEmpty else { return "(message unavailable)" }
        guard format.contains("%") else { return format }
        let conversions = format.replacingOccurrences(of: "%%", with: "")
            .replacingOccurrences(of: "%{public}", with: "")
        return conversions.contains("%") ? format : rendered()
    }

    /// This process's most recent Lumen messages, bounded even in a long-running session.
    nonisolated static func appLog(limit: Int = 20_000) -> String {
        guard limit > 0 else { return "" }
        guard logReadLock.try() else { return "The previous log read is still busy.\n" }
        defer { logReadLock.unlock() }
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let predicate = NSPredicate(format: logPredicate)
            let entries = try store.getEntries(matching: predicate)
            var lines: [String] = []
            var next = 0
            for entry in entries {
                if Task.isCancelled { break }
                guard let log = entry as? OSLogEntryLog else { continue }
                let message = logMessage(format: log.formatString, rendered: log.composedMessage)
                let line = "\(log.date.formatted(.iso8601)) \(level(log.level)) \(log.subsystem) [\(log.category)] \(message)"
                if lines.count < limit {
                    lines.append(line)
                } else {
                    lines[next] = line
                    next = (next + 1) % limit
                }
            }
            return (lines[next...] + lines[..<next]).joined(separator: "\n") + "\n"
        } catch {
            return "This process's log could not be read: \(error.localizedDescription)\n"
        }
    }

    /// The system log also serves Safari and other WebKit apps. Request only Lumen's events,
    /// then serialize the same selected message fields as the current-process log.
    static func systemLog(minutes: Int) async -> String {
        guard !AppEnvironment.isSandboxed else {
            return "The App Sandbox allows the current process's log only. See this-run.txt.\n"
        }
        let raw = await run("/usr/bin/log", ["show", "--last", "\(minutes)m", "--style", "ndjson", "--predicate", logPredicate], timeout: 12)
        return await Task.detached(priority: .utility) {
            let lines = raw.split(separator: "\n").compactMap { line -> String? in
                guard let record = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let subsystem = record["subsystem"] as? String, ["PrivacyBrowser", "PrivacyBrowser.NetworkGuard"].contains(subsystem),
                      let format = record["formatString"] as? String else { return nil }
                let message = logMessage(format: format, rendered: record["eventMessage"] as? String ?? format)
                let time = record["timestamp"] as? String ?? ""
                let category = record["category"] as? String ?? ""
                return "\(time) \(subsystem) [\(category)] \(message)"
            }
            var text = lines.isEmpty ? "No recent Lumen log entries available.\n" : lines.joined(separator: "\n") + "\n"
            if raw.hasSuffix(truncatedOutput) { text += truncatedOutput }
            return text
        }.value
    }

    /// `--check-safari-chrome` in a process of its own (it loads Safari's frameworks, which this
    /// one must not): the private pieces Safari's hosted window relies on, present or not.
    static func safariChromeCheck() async -> String? {
        // From the profile's executable, as a profile's process runs Safari's code: never with the
        // app's own keychain (`ProfileExecutable`).
        guard !AppEnvironment.isSandboxed, let executable = try? ProfileExecutable.url() else { return nil }
        return await run(executable.path, ["--check-safari-chrome"], timeout: 12)
    }

    // MARK: The bundle

    /// The ZIP, as saved: the report, the state, the logs.
    static func bundle(_ snapshot: Snapshot, logMinutes: Int = 30) async throws -> Data {
        async let currentLog = beforeDeadline(.seconds(8)) { appLog() }
        async let recentLog = systemLog(minutes: logMinutes)
        async let chromeCheck = safariChromeCheck()
        let checks = await checks(snapshot)
        let report = shortReport(checks: checks)
        var entries = [
            StoredZip.Entry(path: "report.txt", data: Data(report.utf8)),
            StoredZip.Entry(path: "state.json", data: state(snapshot, checks: checks)),
            StoredZip.Entry(path: "logs/this-run.txt", data: Data((await currentLog ?? "Current-process log timed out.\n").utf8)),
            StoredZip.Entry(path: "logs/system-last-\(logMinutes)-minutes.txt", data: Data(await recentLog.utf8)),
        ]
        if let chrome = await chromeCheck {
            entries.append(StoredZip.Entry(path: "safari-chrome.txt", data: Data(chrome.utf8)))
        }
        entries.append(StoredZip.Entry(path: "README.txt", data: Data(readme.utf8)))
        return try await Task.detached(priority: .utility) { [entries] in try StoredZip.archive(entries) }.value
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

    report.txt      the version, macOS, this Mac's Safari and WebKit, and the app's checks of itself
    state.json      the settings, and the profiles by number: running or not, the kind of connection
                    and what their settings are
    logs/           Lumen's events for this run and recent events from its own log subsystems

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
