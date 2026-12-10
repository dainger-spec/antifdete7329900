import AppKit
import BrowserCore
import CryptoKit
import Darwin
import Foundation
import SwiftUI

/// `Lumen --scale-check [--profiles 200] [--running 1,5,10,20] [--quit 10] [--out DIR]`
/// (CI): how the app holds up with many profiles, in numbers. Nobody had measured it; the owner
/// has 22 profiles and had never run more than ten at once.
///
///   1. Creating: the profiles made one by one as the app makes them (`ProfileRepository.create`),
///      each timed, and what the vault then takes on disk.
///   2. The list: what the Profiles window does to show them — the index read, each profile's
///      settings decrypted (`AppModel.refresh`), the rows built — and its search and filters run
///      over all of them (`ProfilesScreen.matches`, `ProfileFilter`), timed and checked against
///      what they must find; the window itself drawn with every row (`profiles-<N>.png`). The
///      refresh again, as every one after the first is made (`ProfileSettingsCache`: only the
///      settings whose file changed are read), and after one profile's settings were saved. What
///      each drawing finds for the rows beyond their settings — the profiles the license opens
///      only for export, each profile's proxy in a list of 1,000 — found once for all rows, as the
///      window finds them, and once per row, as it found them before; both must find the same.
///      An archive of 5,000 small files (what WebKit's network cache is in a profile that has
///      browsed) sealed and unsealed as a stop and a start do, and what the archive's reader does
///      with its buffer for those records now and as it did before.
///   3. Running: groups of profiles launched as the list's Launch does for a selection (one after
///      the other, each in a process of its own with Safari's window, its start page loading
///      through the self-test proxy), the time until each window is up, then what they take — the
///      profiles' own processes and WebKit's that started for them, by memory footprint and kind,
///      the kernel's memory pressure, the machine's free memory, compression and swap, and how busy
///      its processors were — the time to stop them all, and what still ran after.
///   4. Quitting: profiles running with a cookie set by their pages, the app's quit (every one
///      stopped and sealed at once), how long it took and how each seal went, then each launched
///      again on a page that sets nothing, and its cookie looked for: none may be lost.
///
/// `PB_SELFTEST_HTTP_PROXY_PORT` names the self-test proxy (scripts/scale_check.py starts it).
/// One `SCALE` line of JSON per measurement; the script makes the report. A measurement: exit 0
/// when every step ran, 1 when one could not.
@MainActor
enum ScaleCheck {
    static func start(arguments: [String]) {
        setvbuf(stdout, nil, _IOLBF, 0)
        // A process of its own per profile, with Safari's window, as the build without the App
        // Sandbox runs profiles.
        setenv("PB_PROFILE_PROCESS", "1", 1)
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3300) {
            print("SCALE-ERROR did not finish in 55 minutes")
            exit(1)
        }
        Task { @MainActor in exit(await run(arguments: arguments)) }
        application.run()
    }

    private static func value(_ name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    private static func report(_ step: String, _ fields: [String: Any]) {
        var line = fields
        line["step"] = step
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        print("SCALE " + String(decoding: data, as: UTF8.self))
    }

    private static func milliseconds(since start: Date) -> Double {
        (Date().timeIntervalSince(start) * 100_000).rounded() / 100
    }

    private static func run(arguments: [String]) async -> Int32 {
        guard !AppEnvironment.isSandboxed else {
            print("SCALE-ERROR the sandboxed build runs no process per profile")
            return 1
        }
        let count = value("--profiles", in: arguments).flatMap(Int.init) ?? 200
        let groups = (value("--running", in: arguments) ?? "1,5,10,20").split(separator: ",").compactMap { Int($0) }
        let quitting = value("--quit", in: arguments).flatMap(Int.init) ?? 10
        let out = URL(fileURLWithPath: value("--out", in: arguments) ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        let port = ProcessInfo.processInfo.environment["PB_SELFTEST_HTTP_PROXY_PORT"].flatMap(Int.init)
        guard let port else {
            print("SCALE-ERROR PB_SELFTEST_HTTP_PROXY_PORT is not set: the profiles' pages need the self-test proxy")
            return 1
        }
        let proxy = ProxySettings(kind: .httpConnect, host: "127.0.0.1", port: port)
        report("machine", ["macOS": ProcessInfo.processInfo.operatingSystemVersionString, "safari": HostSafari.version,
                           "processors": ProcessInfo.processInfo.activeProcessorCount,
                           "memoryMB": Double(ProcessInfo.processInfo.physicalMemory) / 1_048_576])

        // 1. Creating.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-scale-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository: ProfileRepository
        let vaultStart = Date()
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            repository = try ProfileRepository(vault: MasterVault.create(in: root, password: "scale-check"))
        } catch {
            print("SCALE-ERROR no vault: \(error)")
            return 1
        }
        report("vault", ["createdMs": milliseconds(since: vaultStart)])
        let marker = String(UUID().uuidString.prefix(8)).lowercased()
        var ids: [UUID] = []
        var times: [Double] = []
        let sizeBefore = size(of: root)
        for index in 0..<count {
            var configuration = ProfileConfiguration(
                startURL: URL(string: "http://scale-\(index).selftest.invalid/pb-warmup/scale\(index)?run=\(marker)"),
                proxy: index % 3 == 2 ? nil : proxy, matchProxyLocation: false)
            configuration.tags = ["team-\(index % 7)"] + (index % 4 == 0 ? ["ads"] : [])
            configuration.notes = "Client \(index): seller account, region \(index % 11)"
            let started = Date()
            do {
                ids.append(try repository.create(name: "Profile \(String(format: "%03d", index))", configuration: configuration).id)
            } catch {
                print("SCALE-ERROR profile \(index) was not made: \(error)")
                return 1
            }
            times.append(milliseconds(since: started))
        }
        let sizeAfter = size(of: root)
        report("create", ["profiles": count, "totalMs": times.reduce(0, +), "medianMs": median(times), "maxMs": times.max() ?? 0,
                          "firstTenMs": Array(times.prefix(10)), "lastTenMs": Array(times.suffix(10)),
                          "vaultBytes": sizeAfter, "bytesPerProfile": Double(sizeAfter - sizeBefore) / Double(max(count, 1))])

        // 2. The list.
        var refreshTimes: [Double] = []
        var rows: [ProfileRowItem] = []
        for _ in 0..<5 {
            let started = Date()
            let profiles = repository.list()
            var details: [UUID: ProfileDetails] = [:]
            for profile in profiles {
                if let configuration = try? repository.loadConfiguration(profile.id) { details[profile.id] = ProfileDetails(configuration) }
            }
            rows = profiles.map { profile in
                let detail = details[profile.id]
                return ProfileRowItem(
                    id: profile.id, name: profile.name, activity: .stopped,
                    exit: detail?.proxyEndpoint.map { ProfileExit.proxy(endpoint: $0, countryCode: detail?.exitCountryCode) } ?? .direct,
                    ephemeral: detail?.ephemeral ?? false,
                    appearsAs: ProfileRowItem.appearsAs(detail?.deviceGeneration ?? DeviceGenerations.resolved(id: nil),
                                                       safariVersion: detail?.safariVersion, hostSafariVersion: HostSafari.version),
                    lastUsed: profile.lastLaunchedAt, tags: detail?.tags ?? [], notes: detail?.notes ?? "", avatar: detail?.avatar)
            }
            refreshTimes.append(milliseconds(since: started))
        }
        report("list", ["rows": rows.count, "refreshMedianMs": median(refreshTimes), "refreshMs": refreshTimes])
        // The refresh as the window makes every one after its first: each profile's details are
        // kept while its settings are the same file (`AppModel.profileDetails`), so only the
        // settings saved since are decrypted again.
        let cache = ProfileSettingsCache<ProfileDetails>()
        var keptDetails: [UUID: ProfileDetails] = [:]
        func refreshThroughTheCache() -> Double {
            let started = Date()
            let profiles = repository.list()
            var details: [UUID: ProfileDetails] = [:]
            for profile in profiles {
                if let found = try? cache.value(of: profile.id, in: repository, { ProfileDetails($0) }) { details[profile.id] = found }
            }
            cache.keep(only: Set(profiles.map(\.id)))
            keptDetails = details
            return milliseconds(since: started)
        }
        let firstThroughCache = refreshThroughTheCache()
        var againTimes: [Double] = []
        for _ in 0..<5 { againTimes.append(refreshThroughTheCache()) }
        // One profile's settings saved, as an edit saves them (the same settings: a new file).
        var afterOneSave = -1.0
        if let saved = ids.first, let configuration = try? repository.loadConfiguration(saved),
           (try? repository.saveConfiguration(configuration, for: saved)) != nil {
            afterOneSave = refreshThroughTheCache()
        }
        report("list-again", ["rows": keptDetails.count, "firstMs": firstThroughCache, "againMedianMs": median(againTimes),
                              "againMs": againTimes, "afterOneSaveMs": afterOneSave, "kept": cache.count])
        let expectedProxied = (0..<count).filter { $0 % 3 != 2 }.count
        let expectedTag = (0..<count).filter { $0 % 7 == 3 }.count
        let expectedAds = (0..<count).filter { $0 % 4 == 0 }.count
        var searches: [[String: Any]] = []
        for (query, expected) in [("Profile 1", (0..<count).filter { String(format: "%03d", $0).hasPrefix("1") }.count),
                                  ("team-3", expectedTag), ("ads", expectedAds), ("region 10", (0..<count).filter { $0 % 11 == 10 }.count),
                                  ("no such profile", 0)] {
            let started = Date()
            var found = 0
            for _ in 0..<20 { found = rows.filter { ProfilesScreen.matches($0, query) }.count }
            searches.append(["query": query, "found": found, "expected": expected, "ms": milliseconds(since: started) / 20,
                             "right": found == expected])
        }
        report("search", ["queries": searches])
        var filters: [[String: Any]] = []
        let filterCases: [(ProfileFilter, Int)] = [(.all, count), (.proxied, expectedProxied), (.ephemeral, 0), (.tag("TEAM-3"), expectedTag)]
        for (filter, expected) in filterCases {
            let started = Date()
            var found = 0
            for _ in 0..<20 { found = rows.filter { filter.includes($0) }.count }
            filters.append(["filter": filter.title, "found": found, "expected": expected, "ms": milliseconds(since: started) / 20,
                            "right": found == expected])
        }
        let tagsStarted = Date()
        let tags = ProfileFilter.tags(of: rows)
        report("filter", ["filters": filters, "tags": tags.count, "tagsExpected": 8, "tagsMs": milliseconds(since: tagsStarted)])
        // What each drawing of the window finds for its rows beyond their settings
        // (`ProfileListView.rows`): the profiles the license opens only for export, and each
        // profile's proxy among the proxy list's entries, for its last check. Each is found once
        // for all rows (`LicenseModel.exportOnlyTest`, `ProxyList.entriesByIdentity`); before, the
        // profiles were sorted and the list gone through once per row. Both ways, timed: they must
        // find the same. The license's limit is put a tenth below the profiles there are; the
        // list holds 1,000 proxies, the profiles' own in its middle.
        let summaries = repository.list()
        let allowed = count - count / 10
        var marksPerRow: [Bool] = []
        let marksPerRowStarted = Date()
        for _ in 0..<3 {
            marksPerRow = summaries.map { profile -> Bool in
                let all = summaries.map { (id: $0.id, createdAt: $0.createdAt) }
                return !LicenseDecision.fullyOpen(all, allowed: allowed).contains(profile.id)
            }
        }
        let marksPerRowMs = milliseconds(since: marksPerRowStarted) / 3
        var marksOnce: [Bool] = []
        let marksOnceStarted = Date()
        for _ in 0..<20 {
            let open = LicenseDecision.fullyOpen(summaries.map { (id: $0.id, createdAt: $0.createdAt) }, allowed: allowed)
            marksOnce = summaries.map { !open.contains($0.id) }
        }
        let marksOnceMs = milliseconds(since: marksOnceStarted) / 20
        var entries: [ProxyListEntry] = (0..<1_000).map { index -> ProxyListEntry in
            ProxyListEntry(proxy: ProxySettings(kind: .socks5, host: "gate-\(index).scale.invalid", port: 1080, username: "user\(index)"),
                           lastCheck: ProxyCheckResult.alive(location: nil, latency: 0.1))
        }
        entries[entries.count / 2] = ProxyListEntry(proxy: proxy, lastCheck: ProxyCheckResult.alive(location: nil, latency: 0.2))
        let identities: [String?] = summaries.map { keptDetails[$0.id]?.proxyIdentity }
        var scanned: [UUID?] = []
        let scanStarted = Date()
        for _ in 0..<3 {
            scanned = identities.map { identity -> UUID? in
                guard let identity else { return nil }
                return entries.first { ProxyList.identity(of: $0.proxy) == identity }?.id
            }
        }
        let scanMs = milliseconds(since: scanStarted) / 3
        var indexed: [UUID?] = []
        let indexedStarted = Date()
        for _ in 0..<20 {
            let listed = ProxyList.entriesByIdentity(entries)
            indexed = identities.map { identity -> UUID? in
                guard let identity else { return nil }
                return listed[identity]?.id
            }
        }
        let indexedMs = milliseconds(since: indexedStarted) / 20
        report("rows", ["profiles": summaries.count, "proxies": entries.count,
                        "exportOnlyPerRowMs": marksPerRowMs, "exportOnlyOnceMs": marksOnceMs,
                        "exportOnly": marksOnce.filter { $0 }.count, "exportOnlyExpected": count / 10,
                        "proxyPerRowMs": scanMs, "proxyOnceMs": indexedMs,
                        "withProxy": indexed.compactMap { $0 }.count, "withProxyExpected": expectedProxied,
                        "same": marksPerRow == marksOnce && scanned == indexed])
        report("archive", archiveMeasurement(files: 5_000, size: 4_096))
        // The window drawn with 20 rows and with all of them: what the number of rows costs.
        let fewStarted = Date()
        let fewDrawn = await draw(Array(rows.prefix(20)), into: out.appendingPathComponent("profiles-20.png"))
        let fewMs = milliseconds(since: fewStarted)
        let drawStarted = Date()
        let drawn = await draw(rows, into: out.appendingPathComponent("profiles-\(count).png"))
        report("draw", ["rows": rows.count, "ms": milliseconds(since: drawStarted), "written": drawn && fewDrawn,
                        "rowsFew": min(20, rows.count), "msFew": fewMs])

        // 3. Running.
        let manager = ProfileManager(repository: repository)
        var running: [UUID: Date] = [:]
        var seals: [UUID: ProfileSealReport] = [:]
        var errors: [String] = []
        manager.onProfileRunning = { id, _ in running[id] = Date() }
        manager.onChildSealed = { id, sealed in seals[id] = sealed }
        manager.onError = { message in errors.append(message) }
        var exits: [UUID: Int32] = [:]
        manager.onChildExited = { id, status in exits[id] = status }
        let proxiedIDs = ids.enumerated().filter { $0.offset % 3 != 2 }.map { $0.element }
        var offset = 0
        for groupSize in groups {
            guard offset + groupSize <= proxiedIDs.count else { break }
            let group = Array(proxiedIDs[offset..<(offset + groupSize)])
            offset += groupSize
            running = [:]
            errors = []
            let cpuBefore = cpuTicks()
            // Safari's home of each profile is restored before its process starts and sealed after
            // it ends. Count the archive work for this group (`SafariHomeVault`).
            let homeRestoresBefore = SafariHomeVault.restores
            let homeSealsBefore = SafariHomeVault.seals
            let batchStart = Date()
            var launchCalls: [UUID: Date] = [:]
            for id in group {
                launchCalls[id] = Date()
                do { try await manager.launch(id) } catch { errors.append("launch: \(error)") }
            }
            let allIssued = milliseconds(since: batchStart)
            // Long enough for a slow start to be measured as one rather than as a window that never
            // came (run 460, macOS 27: with 20 and 30 at once, most windows came minutes late).
            let deadline = Date().addingTimeInterval(60 + Double(groupSize) * 15)
            while running.count < group.count, Date() < deadline { try? await Task.sleep(nanoseconds: 250_000_000) }
            // A profile whose window did not come up: whether its process ended, or runs without one.
            let notUp = group.filter { running[$0] == nil }.map { id -> String in
                let index = ids.firstIndex(of: id) ?? -1
                if let status = exits[id] { return "profile \(index): its process ended (status \(status))" }
                if let pid = manager.processIdentifier(of: id) {
                    return "profile \(index): its process \(pid) runs (\(footprint(of: pid).map { "\($0 / 1_048_576) MB" } ?? "?")), no window"
                }
                return "profile \(index): no process"
            }
            // Where the first two that run without a window are: their stacks, by `sample` (into the
            // run's artifact, `stuck-<pid>.txt`).
            let stuck = group.filter { running[$0] == nil && exits[$0] == nil }.compactMap { manager.processIdentifier(of: $0) }
            for pid in stuck.prefix(2) {
                let sampler = Process()
                sampler.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                sampler.arguments = [String(pid), "2", "-mayDie", "-file", out.appendingPathComponent("stuck-\(pid).txt").path]
                sampler.standardOutput = FileHandle.nullDevice
                sampler.standardError = FileHandle.nullDevice
                try? sampler.run()
                sampler.waitUntilExit()
            }
            let startTimes = group.compactMap { id in running[id].map { $0.timeIntervalSince(launchCalls[id] ?? batchStart) * 1000 } }
            let windowsUp = group.compactMap { id in running[id].map { $0.timeIntervalSince(batchStart) * 1000 } }
            // The pages load and the machine settles; then what they take.
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            let cpuAfter = cpuTicks()
            let profilePIDs = group.compactMap { manager.processIdentifier(of: $0) }
            let processes = groupProcesses(profiles: profilePIDs, since: batchStart)
            let totalMB = processes.reduce(0.0) { $0 + $1.megabytes }
            var counts: [String: Int] = [:]
            var kindMB: [String: Double] = [:]
            for process in processes {
                counts[process.kind, default: 0] += 1
                kindMB[process.kind, default: 0] += process.megabytes
            }
            let byKind = counts.keys.sorted().map { "\($0): \(counts[$0] ?? 0), \(Int(kindMB[$0] ?? 0)) MB" }
            let perProfile: [[String: Any]] = profilePIDs.map { pid in
                ["pid": Int(pid), "MB": ((footprint(of: pid).map { Double($0) / 1_048_576 } ?? 0) * 10).rounded() / 10]
            }
            let pressure = memoryPressure()
            let busy: Double? = {
                guard let before = cpuBefore, let after = cpuAfter, after.total > before.total else { return nil }
                return (Double(after.busy - before.busy) / Double(after.total - before.total) * 1000).rounded() / 10
            }()
            let stopStart = Date()
            await withTaskGroup(of: Void.self) { tasks in
                for id in group where manager.isRunning(id) {
                    tasks.addTask { @MainActor in try? await manager.stop(id) }
                }
            }
            let stopMs = milliseconds(since: stopStart)
            let machine = machineMemory()
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            // What still runs three seconds after every profile was stopped.
            let left = processes.filter { kill($0.pid, 0) == 0 }.map(\.name)
            report("run", ["profiles": groupSize, "windowsUp": running.count, "launchCallsMs": allIssued,
                           "startMedianMs": median(startTimes), "startMaxMs": startTimes.max() ?? 0,
                           "allWindowsUpMs": windowsUp.max() ?? 0, "memoryMB": (totalMB * 10).rounded() / 10,
                           "memoryPerProfileMB": group.isEmpty ? 0 : (totalMB / Double(group.count) * 10).rounded() / 10,
                           "processCount": processes.count, "byKind": byKind, "pressure": pressure,
                           "cpuBusyPercent": busy ?? -1, "machine": machine, "stopAllMs": stopMs,
                           "homeRestores": SafariHomeVault.restores.count - homeRestoresBefore.count,
                           "homeRestoreMs": ((SafariHomeVault.restores.seconds - homeRestoresBefore.seconds) * 100_000).rounded() / 100,
                           "homeRestoreLongestMs": (SafariHomeVault.restores.longest * 100_000).rounded() / 100,
                           "homeSeals": SafariHomeVault.seals.count - homeSealsBefore.count,
                           "homeSealMs": ((SafariHomeVault.seals.seconds - homeSealsBefore.seconds) * 100_000).rounded() / 100,
                           "homeSealLongestMs": (SafariHomeVault.seals.longest * 100_000).rounded() / 100,
                           "leftAfterStop": left, "notUp": notUp, "errors": errors, "each": perProfile])
        }

        // 4. Quitting with profiles running, and nothing lost.
        let quitGroup = Array(proxiedIDs.prefix(quitting))
        running = [:]
        seals = [:]
        errors = []
        for id in quitGroup {
            do { try await manager.launch(id) } catch { errors.append("launch: \(error)") }
        }
        let quitDeadline = Date().addingTimeInterval(120)
        while running.count < quitGroup.count, Date() < quitDeadline { try? await Task.sleep(nanoseconds: 250_000_000) }
        // The start pages set their cookie as they load.
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        let upBeforeQuit = running.count
        let quitStart = Date()
        manager.prepareForQuit()
        await manager.shutDown()
        let quitMs = milliseconds(since: quitStart)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let sealSeconds = quitGroup.compactMap { seals[$0]?.seconds }
        // How often the profiles' data was archived for these seals, and at how many attempts it
        // was not, being still what the last archive read (it was archived at every attempt).
        report("quit", ["profiles": quitGroup.count, "runningAtQuit": upBeforeQuit, "quitMs": quitMs,
                        "sealsReported": seals.count, "sealMedianS": median(sealSeconds), "sealMaxS": sealSeconds.max() ?? 0,
                        "forced": seals.values.filter(\.forced).count,
                        "attempts": seals.values.reduce(0) { $0 + $1.attempts },
                        "archivePasses": seals.values.reduce(0) { $0 + ($1.archivePasses ?? 0) },
                        "archivePassesSkipped": seals.values.reduce(0) { $0 + ($1.archivePassesSkipped ?? 0) },
                        "errors": errors])

        // Each launched again on a page that sets nothing; its cookie must still be there.
        let checker = ProfileManager(repository: repository)
        var checkerRunning: Set<UUID> = []
        checker.onProfileRunning = { id, _ in checkerRunning.insert(id) }
        var kept = 0
        var missing: [String] = []
        for id in quitGroup {
            guard var configuration = try? repository.loadConfiguration(id),
                  let index = ids.firstIndex(of: id) else { continue }
            configuration.startURL = URL(string: "http://scale-\(index).selftest.invalid/pb-cookies")
            try? repository.saveConfiguration(configuration, for: id)
            do { try await checker.launch(id) } catch { missing.append("profile \(index): no launch (\(error))"); continue }
            let deadline = Date().addingTimeInterval(60)
            while !checkerRunning.contains(id), Date() < deadline { try? await Task.sleep(nanoseconds: 250_000_000) }
            let cookies = (try? await checker.exportCookies(of: id)) ?? []
            if cookies.contains(where: { $0.name == "pbwarm_scale\(index)" && $0.value == marker }) {
                kept += 1
            } else {
                missing.append("profile \(index): \(cookies.count) cookie(s), not its own")
            }
            try? await checker.stop(id)
        }
        report("kept", ["profiles": quitGroup.count, "cookieKept": kept, "missing": missing])

        // With every profile in the vault, one more launch still works.
        let lastID = ids[ids.count - 1]
        let lastStart = Date()
        var lastUp = false
        checker.onProfileRunning = { id, _ in if id == lastID { lastUp = true } }
        do { try await checker.launch(lastID) } catch { errors.append("last launch: \(error)") }
        let lastDeadline = Date().addingTimeInterval(60)
        while !lastUp, Date() < lastDeadline { try? await Task.sleep(nanoseconds: 250_000_000) }
        report("launch-last", ["profiles": count, "up": lastUp, "ms": milliseconds(since: lastStart)])
        try? await checker.stop(lastID)
        // What the vault takes once the profiles have run: each one launched holds its sealed data.
        let launched = Set(proxiedIDs.prefix(offset) + quitGroup + [lastID]).count
        report("disk", ["vaultBytes": size(of: root), "profiles": count, "launched": launched])
        // Safari's homes over the whole check: each sealed after its profile's process ended, and
        // restored before a profile that had run started again — both on this process's main thread.
        report("homes", ["restores": SafariHomeVault.restores.count,
                         "restoreMs": (SafariHomeVault.restores.seconds * 100_000).rounded() / 100,
                         "restoreLongestMs": (SafariHomeVault.restores.longest * 100_000).rounded() / 100,
                         "seals": SafariHomeVault.seals.count,
                         "sealMs": (SafariHomeVault.seals.seconds * 100_000).rounded() / 100,
                         "sealLongestMs": (SafariHomeVault.seals.longest * 100_000).rounded() / 100])
        print("SCALE-DONE")
        return 0
    }

    // MARK: The archive

    /// `files` files of `size` bytes in fifty folders — what WebKit's network cache is in a profile
    /// that has browsed — sealed and unsealed as a stop and a start do (`EncryptedDirectoryArchive`),
    /// each timed; and what the archive's reader does with its buffer for that many records, now
    /// and as it did before (`readerBufferMs`).
    private static func archiveMeasurement(files: Int, size: Int) -> [String: Any] {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("pb-scale-archive-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = scratch.appendingPathComponent("store", isDirectory: true)
        let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var written = 0
        for index in 0..<files {
            let folder = store.appendingPathComponent("Records/\(index % 50)", isDirectory: true)
            if index < 50 { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            if (try? payload.write(to: folder.appendingPathComponent("\(index)-resource"))) != nil { written += 1 }
        }
        var fields: [String: Any] = ["files": files, "fileBytes": size, "written": written,
                                     "readerBufferMs": readerBufferMs(files: files, size: size, asBefore: false),
                                     "readerBufferBeforeMs": readerBufferMs(files: files, size: size, asBefore: true)]
        let key = SymmetricKey(size: .bits256)
        let archive = scratch.appendingPathComponent("store.pbsa")
        do {
            let sealStarted = Date()
            let sealed = try EncryptedDirectoryArchive.seal(roots: ["cache": store], to: archive, key: key)
            fields["sealMs"] = milliseconds(since: sealStarted)
            let unsealStarted = Date()
            let restored = try EncryptedDirectoryArchive.unseal(from: archive, key: key,
                                                                destinations: ["cache": scratch.appendingPathComponent("restored", isDirectory: true)])
            fields["unsealMs"] = milliseconds(since: unsealStarted)
            fields["sealedFiles"] = sealed.files
            fields["restoredFiles"] = restored.files
            fields["bytes"] = Int(restored.bytes)
            fields["whole"] = sealed.files == files && restored.files == files && restored.bytes == UInt64(files * size)
        } catch {
            fields["error"] = String(describing: error)
            fields["whole"] = false
        }
        return fields
    }

    /// What an archive's reader does with its buffer to hand out the fields of `files` file records
    /// of `size` bytes each — kind, path length, path, mode, size, bytes — from 1 MiB chunks, without
    /// the decryption and the files. `asBefore`: all that is left of the buffer is copied at every
    /// read, as `EncryptedChunkReader.read` did; otherwise each read is handed out from where the
    /// reader stands, as it does now. Milliseconds; -1 when the bytes did not add up.
    private static func readerBufferMs(files: Int, size: Int, asBefore: Bool) -> Double {
        let chunk = Data(count: EncryptedDirectoryArchive.defaultChunkSize)
        let total = files * (73 + size)
        var left = total
        var buffer = Data()
        var position = 0
        var handedOut = 0
        let started = Date()
        for _ in 0..<files {
            for count in [1, 2, 60, 2, 8, size] {
                while buffer.count - position < count {
                    let take = min(chunk.count, left)
                    guard take > 0 else { return -1 }
                    if position > 0 {
                        buffer.removeSubrange(0..<position)
                        position = 0
                    }
                    buffer.append(chunk.prefix(take))
                    left -= take
                }
                if asBefore {
                    handedOut += Data(buffer.prefix(count)).count
                    buffer = Data(buffer.dropFirst(count))
                } else {
                    handedOut += buffer.subdata(in: position..<(position + count)).count
                    position += count
                }
            }
        }
        return handedOut == total ? milliseconds(since: started) : -1
    }

    // MARK: Measuring

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return (sorted[sorted.count / 2] * 100).rounded() / 100
    }

    /// The bytes of every file under `url`.
    private static func size(of url: URL) -> Int {
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total = 0
        for case let file as URL in files {
            total += (try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
        }
        return total
    }

    /// The processes of a group of profiles, with their footprints: each profile's own process, and
    /// every process inside an `.xpc` bundle that started after the group was launched — WebKit's
    /// web content, networking and GPU processes, and the services of Safari's frameworks. They are
    /// found by when they started, not by the system's record of who is responsible for them:
    /// responsibility is inherited, so WebKit's processes are held to this app's first process, not
    /// to the profile's (run 456 counted the profiles' own processes only). Nothing else on the
    /// runner starts WebKit while the check runs; the names are in the report, so it would show.
    private static func groupProcesses(profiles: [pid_t], since start: Date) -> [(pid: pid_t, name: String, kind: String, megabytes: Double)] {
        var found: [(pid: pid_t, name: String, kind: String, megabytes: Double)] = []
        let earliest = start.addingTimeInterval(-1)
        for candidate in allProcesses() {
            let kind: String
            if profiles.contains(candidate) {
                kind = "profile"
            } else if let path = executable(of: candidate), path.contains(".xpc/"),
                      let started = startTime(of: candidate), started >= earliest {
                let bundle = path.components(separatedBy: "/").first { $0.hasSuffix(".xpc") } ?? path
                kind = bundle.replacingOccurrences(of: ".xpc", with: "").replacingOccurrences(of: "com.apple.WebKit.", with: "")
            } else {
                continue
            }
            guard let bytes = footprint(of: candidate) else { continue }
            found.append((pid: candidate, name: name(of: candidate), kind: kind, megabytes: Double(bytes) / 1_048_576))
        }
        return found.sorted { $0.megabytes > $1.megabytes }
    }

    private static func executable(of pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4) // PROC_PIDPATHINFO_MAXSIZE
        return proc_pidpath(pid, &path, UInt32(path.count)) > 0 ? String(cString: path) : nil
    }

    private static func startTime(of pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
    }

    /// The kernel's memory pressure: 1 normal, 2 warning, 4 critical (as Activity Monitor's graph).
    private static func memoryPressure() -> Int {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 ? Int(level) : -1
    }

    private static func allProcesses() -> [pid_t] {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return count > 0 ? pids.prefix(Int(count)).filter { $0 > 0 } : []
    }

    private static func footprint(of pid: pid_t) -> UInt64? {
        processUsage(of: pid)?.ri_phys_footprint
    }

    nonisolated static func processUsage(of pid: pid_t) -> rusage_info_v4? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info : nil
    }

    private static func name(of pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : "pid \(pid)"
    }

    /// The machine's processor ticks, busy and in all.
    private static func cpuTicks() -> (busy: UInt64, total: UInt64)? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        return (busy: user + system + nice, total: user + system + idle + nice)
    }

    /// Free and compressed memory and swap in use, in megabytes.
    private static func machineMemory() -> [String: Double] {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        let swapRead = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0
        let page = Double(sysconf(Int32(_SC_PAGESIZE)))
        let mb = { (pages: UInt64) in (Double(pages) * page / 1_048_576 * 10).rounded() / 10 }
        guard result == KERN_SUCCESS else { return ["swapUsedMB": swapRead ? Double(swap.xsu_used) / 1_048_576 : -1] }
        return ["freeMB": mb(UInt64(stats.free_count)), "inactiveMB": mb(UInt64(stats.inactive_count)),
                "compressedMB": mb(UInt64(stats.compressor_page_count)),
                "swapUsedMB": swapRead ? (Double(swap.xsu_used) / 1_048_576 * 10).rounded() / 10 : -1]
    }

    /// The Profiles window's screen with every row, drawn into a PNG as the UI snapshots are.
    private static func draw(_ rows: [ProfileRowItem], into url: URL) async -> Bool {
        let size = CGSize(width: 1180, height: 900)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        let host = NSHostingView(rootView: ProfilesScreen(rows: rows, filter: .constant(.all), search: .constant(""))
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark))
        window.contentView = host
        window.setContentSize(size)
        window.orderFrontRegardless()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        host.layoutSubtreeIfNeeded()
        host.display()
        defer {
            window.orderOut(nil)
            window.close()
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }
}
