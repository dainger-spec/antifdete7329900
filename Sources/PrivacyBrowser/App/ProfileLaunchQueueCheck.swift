#if DEBUG
import AppKit
import BrowserCore
import Combine
import SwiftUI

extension SettingsFlowCheck {
    static func checkLockDuringQueue(_ model: AppModel, password: String) async throws {
        guard let port = UInt16(ProcessInfo.processInfo.environment["LUMEN_TEST_PORT"] ?? ""),
              let manager = model.manager else { throw Failure(reason: "Missing loopback fixture") }
        let ids = try (0..<32).map { index in
            let url = URL(string: "http://127.0.0.1:\(port)/batch/\(index)")!
            return try model.createProfile(name: "Lock \(index)", configuration: ProfileConfiguration(startURL: url, matchProxyLocation: false))
        }
        let original = manager.launchGate
        defer { manager.launchGate = original }
        var attempts: [UUID] = []
        manager.launchGate = { id in
            attempts.append(id)
            return original?(id)
        }
        model.launchProfiles(ids)
        for _ in 0..<500 {
            if !manager.runningProfileIDs.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(!manager.runningProfileIDs.isEmpty && model.launchSelection?.matching(.waiting).isEmpty == false,
                    "Lock must interrupt a live queue")
        let started = attempts
        model.stopFailures[ids[0]] = "Previous stop"
        await model.lock()
        try require(model.stopFailures.isEmpty, "Lock retained stop details")
        try require(model.phase == .locked && !manager.hasActivity && model.launchSelection == nil,
                    "Lock left an active launch or its receipt")
        await model.unlock(password: password)
        try await settle()
        try require(attempts == started && Set(started).isSubset(of: Set(ids.prefix(LaunchQueue.atOnce))),
                    "Queued work escaped the lock")
        try require(model.profiles.count == ids.count && model.manager?.runningProfileIDs.isEmpty == true
                    && model.launchSelection == nil && model.launchWorker == nil,
                    "Old work appeared after unlocking")
    }

    static func checkLaunchQueue(_ model: AppModel, base: URL) async throws {
        guard let port = UInt16(ProcessInfo.processInfo.environment["LUMEN_TEST_PORT"] ?? ""), port > 0,
              let manager = model.manager else { throw Failure(reason: "Missing loopback fixture") }
        func make(_ name: String, _ path: String) throws -> UUID {
            let url = URL(string: "http://127.0.0.1:\(port)/\(path)")!
            return try model.createProfile(name: name, configuration: ProfileConfiguration(startURL: url, matchProxyLocation: false))
        }
        let a = try make("Studio", "direct")
        let b = try make("Office", "retry")
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 960, height: 690))
        defer { window.close() }
        let original = manager.launchGate
        defer { manager.launchGate = original }
        var attempts: [UUID] = []
        let denial = ProcessInfo.processInfo.environment["PRIVACYBROWSER_LANG"] == "ru" ? "Тестовый отказ при запуске" : "Test launch refusal"
        var refuse = true
        manager.launchGate = { id in
            attempts.append(id)
            if let error = original?(id) { return error }
            return id == b && refuse ? DraftProblem(denial) : nil
        }
        let folder = base.appendingPathComponent("QueueSync", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        model.setSyncFolder(folder)
        await model.syncNow()
        final class Observation { var seen = false; var error: Error? }
        let observed = Observation()
        await LocalDirectorySyncTransport.$beforeListingForCheck.withValue({ @MainActor in
            guard !observed.seen, model.isSyncInProgress else { return }
            observed.seen = true
            do {
                model.launchProfiles([a, a])
                model.launchProfiles([a, b])
                try await snapshot(window, "queue-waiting")
                try click(window, .stopWaiting)
                try await settle()
                try require(model.launchSelection?.matching(.cancelled) == [a,b] && attempts.isEmpty,
                            "A waiting launch escaped cancellation")
            } catch { observed.error = error }
        }) {
            await model.syncNow()
        }
        if let error = observed.error { throw error }
        try require(observed.seen && model.lastSyncStatus?.lastSuccess != nil, "Did not observe local exchange")
        model.clearSyncTarget()
        try await settle()
        try require(attempts.isEmpty, "Started after cancellation")
        func complete(_ expected: Int) async throws {
            for _ in 0..<300 {
                if attempts.count == expected && model.launchSelection?.active == false { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure(reason: "Queue did not settle, attempts \(attempts.count), \(model.errorMessage ?? "")")
        }
        // Shorten only the deadline. The actual child must report its own window.
        var timedOut = false
        let observation = model.$launchSelection.sink { batch in
            if batch?.states[a] == .unconfirmed { timedOut = true }
        }
        defer { observation.cancel() }
        model.selectionWindowTimeout = 0
        try click(window, .resumeWaiting)
        try await complete(2)
        model.selectionWindowTimeout = 120
        for _ in 0..<300 {
            if model.launchSelection?.states[a] != .unconfirmed { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(timedOut && manager.hasReportedWindow(a), "Late window was not exercised")
        try require(model.launchSelection?.states[a] == .opened && model.launchSelection?.states[b] == .failed,
                    "Mixed launch outcome lost")
        try require(model.errorMessage == nil && model.launchSelection?.reasons[b] == denial,
                    "Batch refusal did not stay with its row")
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await snapshot(window, "queue-retry")
        try click(window, .launchDetails)
        try await settle()
        guard let popup = NSApp.windows.first(where: { $0.isVisible && find(.launchFailure(b), in: $0.contentView) != nil }) else {
            throw Failure(reason: "Missing reason in the launch results")
        }
        try await snapshot(popup, "queue-details")
        try escape(popup)
        try await settle()
        if popup.isVisible { try click(window, .launchDetails); try await settle() }
        refuse = false
        try click(window, .retryLaunches)
        try await complete(3)
        try require(attempts.filter { $0 == a }.count == 1 && attempts.filter { $0 == b }.count == 2,
                    "Retry repeated a success or skipped a failure")
        try require(model.launchSelection?.matching(.opened) == [a,b], "Missing opened window")
        try require(model.launchSelection?.reasons.isEmpty == true, "Old failure remained after retry")
        try await snapshot(window, "queue-complete")
        if manager.reportedSafariWindow[a] == true {
            try require(manager.lookAtWindow(a, .clickFixtureClose(shortRead: false)), "Cannot close the first window")
            for _ in 0..<300 {
                if !manager.isRunning(a) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        } else {
            await model.stopProfiles([a])
        }
        try await settle()
        try require(model.launchSelection?.matching(.opened) == [b] && model.launchSelection?.states[a] == .closed,
                    "Closed window still counted")
        try await snapshot(window, "queue-one-left")
        model.stopFailures[b] = "Previous stop"
        await model.stopProfiles([b, b])
        try require(model.stopFailures[b] == nil, "Successful stop retained a previous failure")
        try await settle()
        try require(model.launchSelection == nil && find(.launchDetails, in: window.contentView) == nil,
                    "Completed launch banner survived the last window")
        try await snapshot(window, "queue-closed")
        try require(!manager.isRunning(a) && !manager.isRunning(b), "Fixture did not stop")
        // Exercise the full list beyond the five-message alert limit. These are
        // presentation fixtures, without damaging a profile to force a seal error.
        var failures = [a, b]
        for _ in 0..<5 { failures.append(try make("Studio", "unused")) }
        for (index, id) in failures.enumerated() { model.stopFailures[id] = "Fixture \(index + 1)" }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await settle()
        try click(window, .stopDetails)
        try await settle()
        guard let errors = NSApp.windows.first(where: { $0.isVisible && find(.stopFailure(a), in: $0.contentView) != nil }) else {
            throw Failure(reason: "Missing stop results")
        }
        try require(failures.allSatisfy { find(.stopFailure($0), in: errors.contentView) != nil }, "Stop failures truncated")
        try await snapshot(errors, "queue-stop-errors")
        try escape(errors)
        try await settle()
        if errors.isVisible { try click(window, .stopDetails); try await settle() }
        try click(window, .dismissStops)
        try await settle()
        try require(model.stopFailures.isEmpty && find(.stopDetails, in: window.contentView) == nil, "Stop list stayed open")
    }
}
#endif
