import AppKit
import BrowserCore
import Darwin
import SystemConfiguration

/// Values from the Mac are deliberately projected into small, known schemas. Never
/// include raw scutil, ps, log show, .ips, environment, screen captures or profile files.
enum SupportReport {
    typealias Object = [String: Any]
    static func json(_ value: Any, compact: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: compact ? [.sortedKeys] : [.prettyPrinted, .sortedKeys])
    }

    struct Payload {
        let path: String
        let data: Data
        var status = "ok"
        init(_ path: String, _ data: Data, status: String = "ok") {
            self.path = path
            self.data = data
            self.status = status
        }
        init(_ path: String, text: String, status: String = "ok") {
            self.init(path, Data(text.utf8), status: status)
        }
    }

    /// Each section has its own budget. JSON is always complete or explicitly omitted.
    /// For large text logs keep the newest lines. The manifest describes all payload files.
    static func archive(_ sections: [Payload], started: Date) throws -> Data {
        let budget = 16 * 1024 * 1024
        var remaining = budget
        var entries: [StoredZip.Entry] = []
        var index: [Object] = []
        for section in sections {
            var data = section.data
            var status = section.status
            let limit = min(remaining, 4 * 1024 * 1024)
            if data.count > limit {
                if section.path.hasSuffix(".json") {
                    status = "omitted-size-limit"
                    data = Data()
                } else {
                    let tail = data.suffix(limit)
                    data = tail.firstIndex(of: 10).map { Data(tail.suffix(from: $0 + 1)) } ?? Data()
                    status = "partial-size-limit"
                }
            }
            if status != "omitted-size-limit" { entries.append(.init(path: section.path, data: data)) }
            remaining -= data.count
            index.append(["path": section.path, "bytes": data.count, "sourceBytes": section.data.count, "status": status])
        }
        let manifest: Object = ["schemaVersion": 2, "startedAt": started.formatted(.iso8601),
                                "completedAt": Date().formatted(.iso8601), "payloadLimitBytes": budget,
                                "payloadBytes": budget - remaining, "entries": index,
                                "timelineHours": 48, "automaticUpload": false]
        entries.append(.init(path: "manifest.json", data: try json(manifest)))
        return try StoredZip.archive(entries)
    }

    /// The same number as state.json, even if the list was reordered. A removed or
    /// locked profile has no number. Run ids distinguish simultaneous and repeated launches.
    static func timeline(_ history: SupportRun.History, numbers: [UUID: Int], capture: SupportRun.Capture,
                         tabEvents: Data = Data()) throws -> [Payload] {
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let encoder = JSONEncoder()
        var lines = Data()
        var sessions: [UUID: Object] = [:]
        var order: [UUID] = []
        var observations: [String] = []
        var snapshots: [Object] = []
        var rows = history.rows.filter { row in
            if case .windows(let request?, _, _, _) = row.event, request == capture.request,
               capture.answers[row.profile] != nil { return false }
            return true
        }
        rows.append(contentsOf: capture.answers.values)
        var currentSamples: [Object] = []
        for row in rows.sorted(by: { $0.at < $1.at }) {
            let event = try JSONSerialization.jsonObject(with: encoder.encode(row.event)) as? Object ?? [:]
            let name = event.keys.first ?? "unknown"
            let number: Any = numbers[row.profile].map { $0 as Any } ?? NSNull()
            let time = clock.string(from: row.at)
            var item: Object = ["at": time, "elapsedMS": row.elapsedMS, "run": row.run.uuidString,
                                "profile": number, "pid": row.pid, "event": name, "details": event[name] ?? [:]]
            if sessions[row.run] == nil {
                order.append(row.run)
                sessions[row.run] = ["run": row.run.uuidString, "profile": number, "firstObserved": time]
            }
            var session = sessions[row.run] ?? [:]
            session["lastObserved"] = time
            session["lastEvent"] = name
            switch row.event {
            case .tabsRead, .tabsReadFailed, .tabsWriteFailed, .tabsStopped, .tabsAssembled,
                 .requested, .configuration, .clustering, .transport, .stores, .proxyProbe, .proxyResponse, .webRTCDecision, .webRTCProbe, .exited:
                session[name] = event[name]
            case .childStarted: session["childPID"] = row.pid
            case .nativeWindowReady, .ownWindowReady, .readyWithoutWindow: session["windowStage"] = name
            case .firstWindowInteraction:
                if session["firstWindowInteractionAt"] == nil { session["firstWindowInteractionAt"] = time }
            case .unavailableRequested(let origin): session["lastUnavailableOrigin"] = origin.rawValue
            case .attachment:
                if session["firstAttachment"] == nil { session["firstAttachment"] = event[name] }
                session["lastOpeningObservation"] = name
            case .opening, .submitted, .loading, .committed, .frameConfirmed, .deadline, .recoveryRefused,
                 .loadStopped, .changedTab, .superseded, .retry: session["lastOpeningObservation"] = name
            case .windows(let request, _, _, _):
                if request == capture.request, capture.answers[row.profile] != nil { currentSamples.append(item) }
                else { snapshots.append(item) }
                session["lastWindowSample"] = time
            default: break
            }
            if row.event.isIncident {
                item["inspect"] = true
                session["lastIncident"] = name
                var details = event[name] as? Object ?? [:]
                details["frames"] = nil // Full stack in the timeline. Keep the exception kind and hint visible here.
                let detail = String(decoding: try json(details, compact: true), as: UTF8.self)
                observations.append("\(time)  profile \(numbers[row.profile].map(String.init) ?? "?")  run \(row.run.uuidString)  +\(row.elapsedMS) ms  \(name) \(detail.prefix(360))")
            }
            sessions[row.run] = session
            lines.append(try json(item, compact: true))
            lines.append(10)
        }
        let live: [Object] = capture.targets.map {
            ["profile": numbers[$0] as Any? ?? NSNull(), "answered": capture.answers[$0] != nil,
             "run": capture.answers[$0]?.run.uuidString as Any? ?? NSNull()]
        }
        let missed = capture.targets.subtracting(capture.answers.keys).count
        let older = snapshots.suffix(max(0, 64 - currentSamples.count))
        let state: Object = ["request": capture.request.uuidString, "liveRequests": live,
                             "recentSamples": Array(older) + currentSamples,
                             "olderSamplesOmitted": snapshots.count - older.count]
        let runs: Object = ["historyAvailable": history.available, "rotated": history.rotated, "expiredOrInvalidRows": history.skipped,
                            "launches": order.reversed().compactMap { sessions[$0] }]
        let latest = order.suffix(12).reversed().compactMap { id -> String? in
            guard let session = sessions[id] else { return nil }
            let profile = (session["profile"] as? Int).map(String.init) ?? "?"
            let stage = session["windowStage"] as? String ?? "window stage unknown"
            let page = session["lastOpeningObservation"] as? String ?? "no opening observation"
            let incident = session["lastIncident"] as? String ?? "none recorded"
            let first = session["firstObserved"] as? String ?? "?"
            let origin = (session["lastUnavailableOrigin"] as? String).map { "  last unavailable request = " + $0 } ?? ""
            return "\(first)  Profile \(profile)  \(id.uuidString)  \(stage)  \(page)  last flagged event = \(incident)\(origin)"
        }.joined(separator: "\n")
        let losses = tabEvents.split(separator: 10).compactMap { line -> String? in
            guard let item = try? JSONSerialization.jsonObject(with: Data(line)) as? Object,
                  item["event"] as? String == "selectedTabLost", let run = item["run"] as? String,
                  let id = UUID(uuidString: run), let session = sessions[id],
                  let at = item["at"] as? String, let previous = item["previousCount"] as? Int else { return nil }
            let profile = (session["profile"] as? Int).map(String.init) ?? "?"
            return "\(at)  profile \(profile)  run \(id.uuidString)  Safari lost the selected tab (tab count \(previous) to 0)."
        }
        let alerts = losses.isEmpty ? "" : """
        Safari reported a missing selection and an empty tab strip in the runs below. Later launches may have recovered.
        Check logs/tab-events-30m.jsonl for nearby WebKit page closures. A closure alone can be normal.
        \(losses.suffix(12).reversed().joined(separator: "\n"))


        """
        let header = """
        Recent launches, newest first (time of first recorded event)
        \(latest)

        \(alerts)Recent observations worth inspecting, newest first (up to 50). A retry, cancellation,
        closed window or an interrupted launch can be intentional. These are clues, not diagnoses.
        Match run and elapsedMS in logs/profile-timeline.jsonl. Check state/launches.json for
        the subsequent result, and state/windows.json for a live reply or a missing sample.
        \(order.count) launches observed. \(observations.count) events flagged. \(history.skipped) expired or invalid records.
        \(history.available ? "" : "No readable recent journal. Earlier versions did not record one.")
        \(missed) running processes did not return a snapshot in time.

        """
        let status = !history.available ? "unavailable" : history.skipped > 0 || history.rotated ? "limited-history" : "ok"
        return [
            Payload("summary.txt", text: header + observations.suffix(50).reversed().joined(separator: "\n") + "\n"),
            Payload("state/launches.json", try json(runs), status: status),
            Payload("state/windows.json", try json(state), status: missed > 0 ? "partial-no-reply" : "ok"),
            Payload("logs/profile-timeline.jsonl", lines, status: status)
        ]
    }

    static func system(root: URL, screens: [[String: Int]], processes: [Int32]) throws -> Payload {
        let info = ProcessInfo.processInfo
        var result: Object = ["macOS": info.operatingSystemVersionString, "uptimeSeconds": Int(info.systemUptime),
                              "physicalMiB": info.physicalMemory >> 20, "activeCPUs": info.activeProcessorCount,
                              "thermalState": info.thermalState.rawValue, "lowPower": info.isLowPowerModeEnabled,
                              "screens": screens, "sandbox": AppEnvironment.isSandboxed]
        for key in ["hw.model", "machdep.cpu.brand_string", "kern.osversion"] {
            var buffer = [CChar](repeating: 0, count: 128)
            var size = buffer.count
            if sysctlbyname(key, &buffer, &size, nil, 0) == 0, size > 0, size <= buffer.count {
                result[key] = String(decoding: buffer.prefix(size).prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
        }
        var pressure: Int32 = 0
        var size = MemoryLayout.size(ofValue: pressure)
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0) == 0 {
            result["memoryPressureLevel"] = pressure
        }
        if let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
            result["availableDiskMiB"] = free >> 20
        }
        result["processes"] = ([getpid()] + processes).map { pid -> Object in
            var entry: Object = ["pid": pid, "manager": pid == getpid()]
            if let usage = ScaleCheck.processUsage(of: pid) {
                entry["footprintMiB"] = usage.ri_phys_footprint >> 20
                entry["userCPUMs"] = usage.ri_user_time / 1_000_000
                entry["systemCPUMs"] = usage.ri_system_time / 1_000_000
            }
            return entry
        }
        return Payload("state/system.json", try json(result))
    }

    static func network() throws -> Payload {
        guard let store = SCDynamicStoreCreate(nil, "Lumen support" as CFString, nil, nil) else {
            return Payload("state/network.json", try json(["available": false]), status: "unavailable")
        }
        func read(_ key: String) -> Object? {
            SCDynamicStoreCopyValue(store, ("State:/Network/Global/" + key) as CFString) as? Object
        }
        var result: Object = [:]
        for family in ["IPv4", "IPv6"] {
            var route: Object = ["configurationPresent": read(family) != nil]
            if let value = read(family) {
                route["hasRouter"] = value["Router"] != nil
                if let interface = value["PrimaryInterface"] as? String {
                    route["interfaceKind"] = ["utun", "ipsec", "ppp", "en", "bridge", "lo"].first(where: interface.hasPrefix) ?? "other"
                }
            }
            result[family] = route
        }
        if let dns = read("DNS") {
            result["globalDNSServerCount"] = (dns["ServerAddresses"] as? [String])?.count ?? 0
        }
        if let proxies = SCDynamicStoreCopyProxies(nil) as? Object {
            let keys = ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
            result["systemProxyFlags"] = Dictionary(uniqueKeysWithValues: keys.map { ($0, (proxies[$0] as? NSNumber)?.boolValue == true) })
        }
        return Payload("state/network.json", try json(result))
    }
}

extension SupportReport {
    /// A crash report can contain environment, paths, URLs and register contents. Require
    /// the profile executable, pid AND launch time. Extract only numeric offsets, a known
    /// image, exception family and termination code. No raw crash dump leaves this reader.
    static func crashes(history: SupportRun.History, folder: URL? = nil) throws -> Payload {
        let path = "state/crashes.json"
        let directory = folder ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        let starts = history.rows.filter { if case .childStarted = $0.event { return true }; return false }
        guard !starts.isEmpty else {
            return Payload(path, try json(["matched": [] as [Object]]), status: "no-recorded-child")
        }
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return Payload(path, try json(["matched": [] as [Object]]), status: "unavailable")
        }
        let candidates = files.filter { $0.lastPathComponent.hasPrefix("LumenProfile-") && $0.pathExtension == "ips" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        var matched: [Object] = []
        var unreadable = 0
        let date = DateFormatter() // l10n: not text — the system crash reporter's fixed timestamp
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSS Z"
        for url in candidates.prefix(24) {
            guard let attrs = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  attrs.isRegularFile == true, attrs.isSymbolicLink != true, (attrs.fileSize ?? Int.max) < 4_194_304,
                  let data = try? Data(contentsOf: url), let newline = data.firstIndex(of: 10),
                  let body = try? JSONSerialization.jsonObject(with: data.suffix(from: newline + 1)) as? Object else {
                unreadable += 1
                continue
            }
            guard body["procName"] as? String == "LumenProfile", let pid = body["pid"] as? Int,
                  let launch = date.date(from: body["procLaunch"] as? String ?? ""),
                  let row = starts.first(where: { $0.pid == pid && abs($0.at.timeIntervalSince(launch)) < 5 }) else { continue }
            let kind = (body["exception"] as? Object)?["type"] as? String ?? ""
            let known = ["EXC_BAD_ACCESS", "EXC_BREAKPOINT", "EXC_CRASH", "EXC_RESOURCE", "EXC_BAD_INSTRUCTION", "EXC_GUARD"]
            var crash: Object = ["run": row.run.uuidString, "pid": pid, "exception": known.contains(kind) ? kind : "other"]
            crash["terminationCode"] = (body["termination"] as? Object)?["code"] as? Int
            if let images = body["usedImages"] as? [Object], let threads = body["threads"] as? [Object],
               let fault = body["faultingThread"] as? Int, threads.indices.contains(fault),
               let frames = threads[fault]["frames"] as? [Object] {
                crash["frames"] = frames.prefix(48).compactMap { frame -> Object? in
                    guard let index = frame["imageIndex"] as? Int, images.indices.contains(index),
                          let offset = frame["imageOffset"] as? Int else { return nil }
                    let name = images[index]["name"] as? String ?? ""
                    return ["image": (SupportEvent.Frame.Image(rawValue: name) ?? .other).rawValue, "offset": offset]
                }
            }
            matched.append(crash)
        }
        let result: Object = ["matched": matched, "unreadable": unreadable, "olderFilesOmitted": max(0, candidates.count - 24)]
        return Payload(path, try json(result), status: unreadable > 0 || candidates.count > 24 ? "limited" : "ok")
    }
}

extension SupportReport {
    enum FrameworkLog: String {
        case errors = "framework-signals", tabs = "tab-events", startup = "startup-layout"
    }

    // Only WebKit's main frame describes the page. A failed subframe can
    // follow a successful first layout in the same millisecond.
    private static func startupSignal(format: String, message: String) -> (event: String, page: UInt64)? {
        let event: String
        let key: String
        if format.contains("firing first visually non-empty layout milestone") {
            event = "firstNonEmptyLayout"
            key = "pageID="
        } else {
            key = "webPageID="
            if format.contains("webpageproxy::constructor") { event = "created" }
            else if format.contains("webpageproxy::close:") { event = "closed" }
            else if format.contains("webpageproxy::didstartprovisionalloadforframe:") { event = "started" }
            else if format.contains("webpageproxy::didcommitloadforframe:") { event = "committed" }
            else if format.contains("webpageproxy::didfailprovisionalloadforframe:") { event = "failedBeforeCommit" }
            else if format.contains("webpageproxy::didfailloadforframe:") { event = "failedAfterCommit" }
            else { return nil }
        }
        if event != "created", event != "closed" {
            guard let main = message.range(of: "isMainFrame="),
                  message[main.upperBound...].prefix(while: { $0.isNumber }) == "1" else { return nil }
        }
        guard let id = message.range(of: key),
              let page = UInt64(message[id.upperBound...].prefix(while: { $0.isNumber })), page > 0 else { return nil }
        return (event, page)
    }

    /// Never copy Apple's free-form messages. Limit the query to recent child PIDs,
    /// then require the executable, time interval and subsystem to match. Keep a small
    /// vocabulary of signals. Framework errors can occur during successful browsing.
    static func frameworkEvents(_ history: SupportRun.History, kind: FrameworkLog = .errors) async -> Payload {
        let path = "logs/\(kind.rawValue)-30m.jsonl"
        guard !AppEnvironment.isSandboxed else { return Payload(path, Data(), status: "sandbox") }
        var exits: [UUID: Date] = [:]
        var starts: [SupportRun.Row] = []
        for row in history.rows {
            switch row.event {
            case .childStarted: starts.append(row)
            case .exited: exits[row.run] = row.at
            default: break
            }
        }
        let cutoff = Date().addingTimeInterval(-1800)
        let recent = starts.filter { $0.pid > 1 && (exits[$0.run] ?? Date()) >= cutoff }
        let targets = recent.suffix(48)
        guard !targets.isEmpty else { return Payload(path, Data(), status: "no-recorded-child") }
        let pids = targets.map { "processID == \($0.pid)" }.joined(separator: " OR ")
        // Keep this query separate. A busy WebKit error stream can exhaust the
        // byte budget, and WebPageProxy::close is normally logged at default level.
        let filter: String
        switch kind {
        case .startup:
            filter = """
            (\(pids)) AND subsystem == "com.apple.WebKit" AND
            (eventMessage CONTAINS "WebPageProxy::constructor" OR eventMessage CONTAINS "WebPageProxy::close:" OR
             eventMessage CONTAINS "first visually non-empty layout milestone" OR
             eventMessage CONTAINS "WebPageProxy::didStartProvisionalLoadForFrame:" OR
             eventMessage CONTAINS "WebPageProxy::didCommitLoadForFrame:" OR
             eventMessage CONTAINS "WebPageProxy::didFailProvisionalLoadForFrame:" OR
             eventMessage CONTAINS "WebPageProxy::didFailLoadForFrame:")
            """
        case .tabs:
            filter = """
            (\(pids)) AND ((subsystem == "com.apple.Safari" AND eventMessage CONTAINS "Found mismatched tabs")
              OR (subsystem == "com.apple.WebKit" AND eventMessage CONTAINS "WebPageProxy::close:"))
            """
        case .errors:
            filter = """
            (\(pids)) AND (messageType == error OR messageType == fault) AND
            (subsystem BEGINSWITH "com.apple.WebKit" OR subsystem BEGINSWITH "com.apple.Safari" OR
             subsystem == "com.apple.CFNetwork" OR subsystem == "com.apple.network")
            """
        }
        let raw = await Diagnostics.run("/usr/bin/log", ["show", "--last", "30m", "--style", "ndjson", "--predicate", filter], timeout: 10)
        let lines = frameworkLines(raw, starts: Array(targets), exits: exits, kind: kind)
        var status = lines.isEmpty ? "empty-or-unavailable" : "ok"
        if targets.count < recent.count || raw.contains("Diagnostic output incomplete") { status = "partial-time-or-size-limit" }
        if raw.contains("/usr/bin/log ended with") || raw.hasPrefix("/usr/bin/log did not start") { status = "command-failed" }
        return Payload(path, lines, status: status)
    }

    static func frameworkLines(_ raw: String, starts: [SupportRun.Row], exits: [UUID: Date], kind: FrameworkLog = .errors) -> Data {
        let date = DateFormatter() // l10n: not text — macOS log show
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        let categories = Set(["Tabs", "GenerativeIntelligence", "TabGroup", "TabSnapshots", "Reader", "PrivacyProxy",
                              "PageLoading", "WebKit2Callbacks", "Sandbox", "Keychain", "OfflineSearchSuggestions",
                              "Process", "ProcessSwapping", "Loading", "Navigation", "Network", "IPC", "GPU", "WebRTC",
                              "ResourceLoadStatistics", "Bindings", "Connection", "DNS", "TLS", "Default"])
        let hints = ["crash", "terminate", "unresponsive", "timeout", "timed out", "provisional", "navigation",
                     "sandbox", "denied", "certificate", "connection refused", "invalidated", "disconnect", "out of memory"]
        var pages: [UUID: [UInt64: Int]] = [:]
        var lines = Data()
        for line in raw.split(separator: "\n") {
            guard let r = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object,
                  let pid = r["processID"] as? Int, let time = date.date(from: r["timestamp"] as? String ?? ""),
                  let binary = (r["processImagePath"] as? NSString)?.lastPathComponent,
                  // The binaries share a Mach-O UUID. Unified logging can resolve a
                  // child's image to the manager or the original SwiftPM product.
                  ["LumenProfile", "Lumen", "PrivacyBrowser"].contains(binary),
                  let start = starts.last(where: { $0.pid == pid && time >= $0.at.addingTimeInterval(-0.5)
                      && time <= (exits[$0.run] ?? .distantFuture) }),
                  let subsystem = r["subsystem"] as? String,
                  let family = ["com.apple.WebKit", "com.apple.Safari", "com.apple.CFNetwork", "com.apple.network"]
                    .first(where: subsystem.hasPrefix) else { continue }
            let category = r["category"] as? String ?? ""
            let format = (r["formatString"] as? String ?? "").lowercased()
            var item: Object = ["run": start.run.uuidString, "pid": pid, "at": time.formatted(.iso8601),
                                "msFromChildStart": Int(time.timeIntervalSince(start.at) * 1000),
                                "subsystem": family, "category": categories.contains(category) ? category : "other",
                                "fault": r["messageType"] as? String == "Fault", "signals": hints.filter(format.contains)]
            if kind == .startup {
                guard subsystem == "com.apple.WebKit", time.timeIntervalSince(start.at) <= 90,
                      let message = r["eventMessage"] as? String,
                      let signal = startupSignal(format: format, message: message) else { continue }
                // Correlate events only within one launch. Never export Apple's
                // page number, the URL, error text or any other free-form field.
                let ordinal = pages[start.run]?[signal.page] ?? ((pages[start.run]?.count ?? 0) + 1)
                pages[start.run, default: [:]][signal.page] = ordinal
                item["page"] = ordinal
                item["event"] = signal.event
                if signal.event.hasPrefix("failed"), let field = message.range(of: ", code="),
                   let code = Int32(message[field.upperBound...].prefix(while: { $0 == "-" || $0.isNumber })) {
                    item["code"] = code
                }
            } else if kind == .tabs {
                if family == "com.apple.WebKit", format.contains("webpageproxy::close:") {
                    item["event"] = "pageClosed"
                } else if family == "com.apple.Safari", format.hasPrefix("found mismatched tabs when updating tab view items"),
                          let message = r["eventMessage"] as? String {
                    item["event"] = "tabMismatch"
                    // Parse only the fixed numeric and boolean suffix. Never keep
                    // the group UUID, page identifiers or any unrecognized text.
                    if let counts = tabCounts(message) {
                        item["previousCount"] = counts.before
                        item["newCount"] = counts.after
                        item["selectedMissing"] = counts.missing
                        if counts.before > 0 && counts.after == 0 && counts.missing { item["event"] = "selectedTabLost" }
                    }
                } else { continue }
            }
            if let data = try? json(item, compact: true) { lines.append(data); lines.append(10) }
        }
        return lines
    }

    private static func tabCounts(_ message: String) -> (before: Int, after: Int, missing: Bool)? {
        guard let suffix = message.range(of: ", with previous tab count: ", options: .backwards) else { return nil }
        let fields = message[suffix.upperBound...].components(separatedBy: ", ")
        let next = "new tab count: ", selected = "selected item missing: "
        guard fields.count == 3, fields[1].hasPrefix(next), fields[2].hasPrefix(selected),
              let before = Int(fields[0]), before >= 0,
              let after = Int(fields[1].dropFirst(next.count)), after >= 0 else { return nil }
        switch fields[2].dropFirst(selected.count) {
        case "YES": return (before, after, true)
        case "NO": return (before, after, false)
        default: return nil
        }
    }
}
