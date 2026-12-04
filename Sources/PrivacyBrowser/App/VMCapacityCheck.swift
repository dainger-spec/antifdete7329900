#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    /// Runs only in the disposable SettingsCheck library prepared by check_vm_template_flow.py.
    static func checkMachineLimit(_ model: AppModel, center: VMCenter) async throws {
        func wait(_ reason: String, _ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(75)
            while !ready() {
                try require(ContinuousClock.now < deadline, "Timed out at " + reason)
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        let first = VMProfile(name: "Atlas", localeFollowsProxy: false, opensSafari: false, instantWake: true)
        let second = VMProfile(name: "Boreal", localeFollowsProxy: false, opensSafari: false, instantWake: true)
        let third = VMProfile(name: "Cedar", localeFollowsProxy: false, opensSafari: false, instantWake: true)
        let machines = [first, second, third]
        for machine in machines { try center.save(machine) }
        var project = WorkspaceProject(name: "Studio")
        project.add([.machine(first.id), .machine(third.id)])
        try model.saveProject(project, replacing: nil)
        let list = host(VirtualMachinesView().background(Theme.backdrop).environmentObject(model), size: CGSize(width: 1120, height: 820))
        defer { list.close() }
        try await settle()
        for machine in [first, second] {
            try click(list, .machineStart(machine.id))
            try await wait("start " + machine.name) { center.running[machine.id]?.phase == .running }
            try await wait("front " + machine.name) { center.isFrontmostForCheck(machine.id) }
            try await settle()
        }
        guard let a = center.running[first.id], let b = center.running[second.id],
              let aResources = a.allocation, let bResources = b.allocation else {
            throw Failure(reason: "Missing live allocations")
        }
        let gib: Int64 = 1 << 30
        let pair = Int64(aResources.memoryGB + bResources.memoryGB) * gib
        let hostBytes = Int64(ProcessInfo.processInfo.physicalMemory)
        let expected = pair + Int64(third.memoryGB) * gib
        let ids: Set<UUID> = [first.id, third.id]
        try require(center.runningCount == 2 && center.projectBudget(ids)?.guestBytes == expected &&
                    center.forecast(for: third)?.remainingBytes == hostBytes - expected &&
                    center.nextLaunch(of: first).guestBytes == pair, "Wrong forecast with two running guests")
        print("Two allocations \(aResources), \(bResources), host \(hostBytes), forecast \(expected)")
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 960, height: 690))
        defer { window.close() }
        try await settle()
        try click(window, .projects)
        try await settle()
        guard let sheet = window.attachedSheet else { throw Failure(reason: "Missing project sheet") }
        try click(sheet, .projectStart)
        try await wait("limit refusal") {
            guard let run = model.projectRuns.runs[project.id] else { return false }
            return !run.active && run.retry == [.machine(third.id)]
        }
        try require(center.problems[third.id]?.text == L("vm.error.limit"), "Wrong refusal")
        try require(center.running[first.id]?.launchID == a.launchID && center.running[second.id]?.launchID == b.launchID &&
                    !center.isRunning(third.id) && !center.library.machine(for: third.id).isComplete,
                    "Refusal disturbed another guest or created a third disk")
        try await snapshot(list, "limit-list")
        try await snapshot(sheet, "limit-project")
        let focused = center.isFrontmostForCheck(first.id)
        print("Refused only Cedar, Atlas brought forward: \(focused)")
        center.stop(second.id)
        try await wait("second sleeps") { !center.isRunning(second.id) && center.asleep.contains(second.id) }
        try require(center.projectBudget(ids)?.guestBytes == expected - Int64(bResources.memoryGB) * gib,
                    "Stopped machine still counted in forecast")
        sheet.makeKeyAndOrderFront(nil)
        try await settle()
        try click(sheet, .projectRetry)
        try await wait("retry") {
            guard let run = model.projectRuns.runs[project.id] else { return false }
            return !run.active && run.retry.isEmpty && center.running[third.id]?.phase == .running
        }
        try require(center.running[first.id]?.launchID == a.launchID && center.runningCount == 2 &&
                    center.problems[third.id] == nil && center.projectBudget(ids) == nil, "Stale error or wrong retry")
        try await snapshot(sheet, "limit-retry")
        try await snapshot(list, "limit-recovered")
        for machine in [third, first] {
            center.stop(machine.id)
            try await wait("sleep " + machine.name) { !center.isRunning(machine.id) && center.asleep.contains(machine.id) }
        }
        try require(center.runningCount == 0 && machines.allSatisfy { center.asleep.contains($0.id) }, "Missing sleep state")
        print("Retry opened only Cedar, all three sleep states saved")
        try require(focused, "Project did not bring Atlas forward")
    }

    /// A real small destination holds the vault and machine directory. Its base
    /// points to the private clone. The second run opens the same vault on APFS.
    static func checkMachineSpace(_ model: AppModel, reopening: Bool) async throws {
        guard let center = model.virtualMachines, center.isReady else { throw Failure(reason: "Need a ready test base") }
        if !reopening {
            let guest = VMProfile(name: "Cedar", localeFollowsProxy: false, opensSafari: false, instantWake: true)
            try center.save(guest)
            var draft = WorkspaceProject(name: "Studio")
            draft.add([.machine(guest.id)])
            try model.saveProject(draft, replacing: nil)
        }
        guard let project = model.projects.first, let guest = center.profiles.first,
              project.entries.map(\.id) == [.machine(guest.id)], center.runningCount == 0 else {
            throw Failure(reason: "Wrong project after transfer")
        }
        let id = guest.id
        let estimate = center.library.startEstimate(for: id)
        try require((estimate.problem == nil) == reopening, "Unexpected disk estimate")
        let list = host(VirtualMachinesView().background(Theme.backdrop).environmentObject(model),
                        size: CGSize(width: 1120, height: 740))
        defer { list.close() }
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 960, height: 690))
        defer { window.close() }
        try await settle()
        try click(window, .projects)
        try await settle()
        guard let sheet = window.attachedSheet else { throw Failure(reason: "Missing space project") }
        try click(sheet, .projectStart)
        let deadline = ContinuousClock.now + .seconds(90)
        while model.projectRuns.runs[project.id]?.active != false {
            try require(ContinuousClock.now < deadline, "Project did not finish")
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let run = model.projectRuns.runs[project.id] else { throw Failure(reason: "Missing receipt") }
        if !reopening {
            guard let issue = center.problems[id], let free = estimate.free else {
                throw Failure(reason: "Missing capacity refusal")
            }
            try require(free < VMStartRoom.floorBytes && issue.action == .storage &&
                        issue.detail == L(estimate.includesCopy ? "vm.error.diskCopy.detail" : "vm.error.diskFull.detail"),
                        "Wrong disk refusal")
            try require(run.retry == [.machine(id)] && center.runningCount == 0 &&
                        !FileManager.default.fileExists(atPath: center.library.machine(for: id).disk.path),
                        "Failed start left a guest or disk")
            print("Refused before creating disk. Free \(free), required \(estimate.required), copy \(estimate.includesCopy)")
            try await snapshot(list, "space-list")
            try await snapshot(sheet, "space-project")
            return
        }
        try require(run.retry.isEmpty && center.problems[id] == nil && center.running[id]?.phase == .running &&
                    center.library.machine(for: id).isComplete, "Same project failed with space available")
        try await snapshot(sheet, "space-open")
        center.stop(id)
        while center.isRunning(id) {
            try require(ContinuousClock.now < deadline, "Guest did not stop")
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(center.asleep.contains(id), "No sleep state after recovery")
        print("Same project started and saved its guest after offline transfer")
    }

    /// Ask the actual guest for each measurement. A cached reply must not
    /// satisfy the next request, including a request after a saved-state wake.
    static func checkGuestMeasurements(_ center: VMCenter) async throws {
        func wait(_ label: String, _ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(150)
            while !ready() {
                try require(ContinuousClock.now < deadline, "Guest measurement timeout: " + label)
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        let first = VMProfile(name: "Atlas", localeFollowsProxy: false, opensSafari: false, instantWake: true)
        let second = VMProfile(name: "Boreal", localeFollowsProxy: false, opensSafari: false, instantWake: true)
        for guest in [first, second] { try center.save(guest) }
        func boot(_ guest: VMProfile, resume: Bool) async throws {
            center.start(guest.id)
            try await wait("running") { center.running[guest.id]?.phase == .running }
            try require(center.running[guest.id]?.woke == resume, "Unexpected boot mode")
            // A cold start retains the previous version for display but clears
            // the revision until the helper reads a report from this boot.
            func currentVersion() async throws -> Int {
                try await wait("tools in " + guest.name) {
                    guard let status = center.guests[guest.id] else { return false }
                    return center.running[guest.id]?.hasCurrentReport == true &&
                        status.stage == .ready && status.toolsVersion != nil &&
                        status.readyRevision == VMGuestSettings(profile: guest).revision
                }
                return center.guests[guest.id]?.toolsVersion ?? 0
            }
            var version = try await currentVersion()
            print("Guest tools version \(version)")
            if version < VMGuestTools.usageFrom && !resume {
                let files = center.library.machine(for: guest.id)
                let old = host(VMGuestUsageView(files: files, toolsVersion: version)
                    .padding().background(Theme.backdrop), size: CGSize(width: 420, height: 180))
                defer { old.close() }
                try await snapshot(old, "usage-older")
                try require(!FileManager.default.fileExists(atPath: files.share
                    .appendingPathComponent("lumen-usage-request").path), "Old tools were asked for usage")
                print("Earlier tools detected. Shutting down and starting again")
                center.shutDown(guest.id)
                try await wait("full shutdown") { !center.isRunning(guest.id) }
                try require(!center.asleep.contains(guest.id), "Guest slept instead of shutting down")
                center.start(guest.id)
                try await wait("cold restart") { center.running[guest.id]?.phase == .running }
                try require(center.running[guest.id]?.woke == false, "Expected cold restart")
                version = try await currentVersion()
                print("Guest tools after cold restart: \(version)")
            }
            try require(version >= VMGuestTools.usageFrom, "Current guest tools required for live measurements")
        }
        func stop(_ guest: VMProfile) async throws {
            center.stop(guest.id)
            try await wait("save sleep") { !center.isRunning(guest.id) && center.asleep.contains(guest.id) }
        }
        var replies = Set<String>()
        func measure(_ guest: VMProfile, _ stage: String) async throws {
            let files = center.library.machine(for: guest.id)
            guard let sample = try await VMGuestUsage.sample(files) else {
                throw Failure(reason: "No current guest reply at " + stage)
            }
            guard case .success(let reply) = VMShareFile.read(files.share.appendingPathComponent("lumen-usage"), maximumBytes: 160),
                  let request = reply.split(separator: " ").first.map(String.init) else {
                throw Failure(reason: "Cannot verify reply at " + stage)
            }
            try require(replies.insert(request).inserted && VMGuestUsage(reply, request: request) == sample &&
                        sample.active > 0 && sample.wired > 0, "Repeated or invalid guest sample")
            print("Measurement \(stage): \(sample.cpuPercent) percent, active \(sample.active), wired \(sample.wired), compressed \(sample.compressed)")
            let window = host(VMGuestUsageFacts(result: sample).padding().background(Theme.backdrop),
                              size: CGSize(width: 420, height: 180))
            defer { window.close() }
            try await snapshot(window, "usage-" + stage)
        }
        try await boot(first, resume: false)
        try await measure(first, "first")
        // Only the disposable profile created above is affected. An incomplete
        // report must not erase the last known version or stay marked current.
        // Ask the guest to publish the replacement itself, without a restart.
        if let version = center.guests[first.id]?.toolsVersion, version >= VMGuestTools.checksOnWakeFrom {
            let files = center.library.machine(for: first.id)
            try VMShareFile.write(Data(), to: files.status, stagingIn: files.directory)
            try await wait("incomplete report") { center.running[first.id]?.reportState == .waiting }
            try require(center.guests[first.id]?.toolsVersion == version, "Lost the last known tools version")
            try VMShareFile.write(Data(), to: files.share.appendingPathComponent("lumen-check-tools"),
                                  stagingIn: files.directory)
            try await wait("guest report recovery") {
                center.running[first.id]?.hasCurrentReport == true && center.guests[first.id]?.toolsVersion == version
            }
            print("Guest report recovered without restarting")
        }
        try await boot(second, resume: false)
        try await measure(second, "second")
        try await measure(first, "back")
        try await stop(first)
        try await stop(second)
        try await boot(first, resume: true)
        try await measure(first, "wake")
        let previousLaunch = center.running[first.id]?.launchID
        center.restartForTools(first.id)
        try await wait("full restart from Tools") {
            guard let state = center.running[first.id] else { return false }
            return state.launchID != previousLaunch && state.hasCurrentReport && !state.woke &&
                center.guests[first.id]?.stage == .ready
        }
        try await measure(first, "restart")
        try await stop(first)
    }
}
#endif
