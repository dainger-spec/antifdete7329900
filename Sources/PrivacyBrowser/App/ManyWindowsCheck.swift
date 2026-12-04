#if DEBUG
import AppKit
import BrowserCore
import Darwin
import SwiftUI

extension SettingsFlowCheck {
    /// Explicit local measurement. Count only our own known PIDs. In particular
    /// this excludes WebKit services shared with or belonging to other apps.
    static func checkManyWindows(_ model: AppModel) async throws {
        guard let port = UInt16(ProcessInfo.processInfo.environment["LUMEN_TEST_PORT"] ?? ""),
              let manager = model.manager else { throw Failure(reason: "Missing loopback fixture") }
        var ids: [UUID] = []
        for index in 0..<6 {
            let url = URL(string: "http://127.0.0.1:\(port)/batch/\(index)")!
            ids.append(try model.createProfile(name: "Window \(index + 1)",
                configuration: ProfileConfiguration(startURL: url, matchProxyLocation: false)))
        }
        let window: NSWindow
        if let count = Int(ProcessInfo.processInfo.environment["LUMEN_CATALOGUE_SIZE"] ?? "") {
            window = try await checkCatalogue(model, ids: ids, count: count)
        } else {
            window = host(ProfileListView().environmentObject(model), size: CGSize(width: 1100, height: 720))
        }
        defer { window.close() }
        try await settle()
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        let start = now()
        var previous = start
        var longest = 0.0
        var seen = 0
        model.launchProfiles(ids)
        while model.launchSelection?.active == true && now() - start < 90 {
            try await Task.sleep(for: .milliseconds(50))
            let time = now()
            longest = max(longest, time - previous)
            previous = time
            let count = ids.filter { manager.hasReportedWindow($0) }.count
            if count != seen {
                seen = count
                print("MANY visible=\(count) elapsedMs=\(Int((time - start) * 1000))")
            }
        }
        try require(ids.allSatisfy { manager.reportedSafariWindow[$0] == true && model.launchSelection?.states[$0] == .opened },
                    "Expected six confirmed Safari windows")
        let pids = ids.compactMap { manager.processIdentifier(of: $0) }
        try require(Set(pids).count == ids.count, "Missing profile process")
        try await Task.sleep(for: .seconds(3))
        let measured = [getpid()] + pids
        let idle = Int(ProcessInfo.processInfo.environment["LUMEN_IDLE_MINUTES"] ?? "") ?? 0
        try require((0...180).contains(idle), "Invalid idle duration")
        var clock = mach_timebase_info_data_t()
        mach_timebase_info(&clock)
        let units = Double(NSEC_PER_SEC) * Double(clock.denom) / Double(clock.numer)
        var before = measured.compactMap { ScaleCheck.processUsage(of: $0) }
        var sample = now()
        for minute in 0...idle {
            try await Task.sleep(for: .seconds(minute == 0 ? 5 : 60))
            let after = measured.compactMap { ScaleCheck.processUsage(of: $0) }
            let end = now()
            let interval = end - sample
            try require(before.count == measured.count && after.count == measured.count, "Missing process measurement")
            try require(ids.compactMap { manager.processIdentifier(of: $0) } == pids
                        && ids.allSatisfy { manager.reportedSafariWindow[$0] == true }, "Lost a Safari window during idle")
            for (name, range) in [("manager", 0..<1), ("profiles", 1..<measured.count)] {
                let bytes = range.reduce(UInt64(0)) { $0 + after[$1].ri_phys_footprint }
                let cpu = range.reduce(0.0) { total, index in
                    let a = before[index], b = after[index]
                    return total + Double(b.ri_user_time - a.ri_user_time) + Double(b.ri_system_time - a.ri_system_time)
                }
                print("MANY \(name) footprintMiB=\(bytes / 1048576) cpuPercentOneCore=\(100 * cpu / units / interval) idleMinute=\(minute)")
            }
            before = after
            sample = end
        }
        let closing = now()
        await model.stopProfiles(ids)
        try require(ids.allSatisfy { !manager.isRunning($0) }, "Profile still open after group stop")
        if ProcessInfo.processInfo.environment["LUMEN_CATALOGUE_SIZE"] != nil {
            try await settle()
            guard let last = model.profiles.first(where: { $0.name == "Zebra" }) else {
                throw Failure(reason: "Lost the final profile")
            }
            try require(find(.row(last.id), in: window.contentView)?.visibleRect.isEmpty == false,
                        "Bottom of list disappeared when rows moved back after closing")
            try require(model.launchSelection == nil, "Stale open window count")
            try await snapshot(window, "catalogue-return")
        }
        print("MANY Safari=6 longestMainSampleMs=\(Int(longest * 1000)) stopMs=\(Int((now() - closing) * 1000))")
        if idle > 0 {
            try await Task.sleep(for: .seconds(5))
            guard let managerUsage = ScaleCheck.processUsage(of: getpid()) else {
                throw Failure(reason: "Missing post-stop measurement")
            }
            print("MANY stopped managerMiB=\(managerUsage.ri_phys_footprint / 1048576)")
        }
    }
}
#endif
