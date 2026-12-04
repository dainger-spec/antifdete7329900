#if DEBUG
import AppKit
import Combine
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    /// Optional integration run on a disposable, already installed macOS base.
    /// Keep the machine and check its settings after deleting only the template.
    static func checkLiveMachineTemplate(_ model: AppModel) async throws {
        guard let center = model.virtualMachines, center.isReady, center.profiles.isEmpty,
              model.license.allowsVirtualMachines else { throw Failure(reason: "Need an empty test library with a ready base") }
        if ProcessInfo.processInfo.environment["LUMEN_VM_USAGE_CHECK"] == "1" {
            try await checkGuestMeasurements(center)
            return
        }
        if ProcessInfo.processInfo.environment["LUMEN_VM_SPACE_CHECK"] == "1" {
            try await checkMachineSpace(model, reopening: false)
            return
        }
        if ProcessInfo.processInfo.environment["LUMEN_VM_LIMIT_CHECK"] == "1" {
            do { try await checkMachineLimit(model, center: center) }
            catch {
                await center.stopAll()
                throw error
            }
            return
        }
        if let port = ProcessInfo.processInfo.environment["LUMEN_MIXED_PROJECT_PORT"].flatMap(UInt16.init) {
            try await checkMixedProject(model, center: center, port: port)
            return
        }
        let original = VMProfile(name: "Studio", notes: "Original only", opensSafari: false, instantWake: true)
        try center.save(original)
        let window = host(VirtualMachinesView().environmentObject(model), size: CGSize(width: 1120, height: 760))
        defer { window.close() }
        func wait(_ label: String, _ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(100)
            while !ready() {
                try require(ContinuousClock.now < deadline, "Timed out waiting for " + label)
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        func panel(_ key: Key) async throws -> NSWindow {
            try await wait("sheet") { find(key, in: window.attachedSheet?.contentView) != nil }
            guard let sheet = window.attachedSheet else { throw Failure(reason: "Sheet dismissed") }
            try await settle()
            return sheet
        }
        try await settle()
        try await chooseMenuItem(L("vm.templates.title"), at: .machineMenu, in: window, primary: true)
        let library = try await panel(.machineTemplateName)
        try await type("Studio", into: .machineTemplateName, in: library)
        try click(library, .machineTemplateSave)
        try await settle()
        try click(library, .machineTemplateUse)
        let editor = try await panel(.machineSave)
        try require(center.profiles.count == 1, "Using a template created a machine before confirmation")
        try await snapshot(editor, "vm-template-draft")
        try click(editor, .machineSave)
        try await wait("saved machine") { window.attachedSheet == nil && center.profiles.count == 2 }
        guard let copy = center.profiles.first(where: { $0.id != original.id }) else { throw Failure(reason: "Missing machine") }
        try require(copy.name != original.name && copy.notes.isEmpty && copy.instantWake &&
                    copy.memoryGB == original.memoryGB && copy.displayID == original.displayID,
                    "Wrong template values or copied private note")
        try await settle()
        try click(window, .machineStart(copy.id))
        try await wait("running clone") { center.running[copy.id]?.phase == .running }
        print("VM template copy reached running")
        center.stop(copy.id)
        try await wait("saved sleep") { !center.isRunning(copy.id) && center.asleep.contains(copy.id) }
        try await chooseMenuItem(L("vm.templates.title"), at: .machineMenu, in: window, primary: true)
        let reopened = try await panel(.machineTemplateRemove)
        try click(reopened, .machineTemplateRemove)
        try await settle()
        guard let prompt = reopened.attachedSheet, let button = descendants(prompt.contentView)
            .compactMap({ $0 as? NSButton }).first(where: { $0.title == L("common.delete") }) else {
            throw Failure(reason: "Missing VM template deletion confirmation")
        }
        button.performClick(nil)
        try await settle()
        try require(try center.machineTemplates().items.isEmpty, "Template survived removal")
        try require(Set(center.profiles.map(\.id)) == [original.id, copy.id] && center.asleep.contains(copy.id),
                    "Deleting a template changed the machines")
        try await snapshot(reopened, "vm-template-removed")
    }

    static func checkMachineTemplates(_ repository: ProfileRepository) async throws {
        let vault = repository.vault
        let center = VMCenter(vault: vault, library: VMLibrary(vaultDirectory: vault.root)) { print($0) }
        let original = VMProfile(name: "Studio", notes: "Private", instantWake: true)
        try center.save(original)
        var chosen: VMMachineTemplate?
        let window = host(VMTemplatesView(center: center) { chosen = $0 }, size: CGSize(width: 570, height: 476))
        defer { window.close() }
        try await settle()
        try await type("Studio", into: .machineTemplateName, in: window)
        try click(window, .machineTemplateSave)
        try await settle()
        try await snapshot(window, "vm-templates")
        try click(window, .machineTemplateUse)
        try await settle()
        guard let chosen, try center.machineTemplates().items == [chosen] else {
            throw Failure(reason: "Template did not survive reopen or selection")
        }
        let draft = chosen.machine(named: "Studio 2")
        try require(draft.id != original.id && draft.notes.isEmpty && draft.instantWake && center.profiles == [original],
                    "Template changed the source or copied private notes")
    }

    /// Stop a real test guest during startup and refuse one of two local
    /// profiles. Retrying should leave the successful profile alone.
    private static func checkMixedProject(_ model: AppModel, center: VMCenter, port: UInt16) async throws {
        guard let manager = model.manager else { throw Failure(reason: "No profile manager") }
        func make(_ name: String) throws -> UUID {
            let url = URL(string: "http://127.0.0.1:\(port)/\(name)")!
            return try model.createProfile(name: name, configuration: .init(startURL: url, matchProxyLocation: false))
        }
        func wait(_ label: String, _ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(100)
            while !ready() {
                try require(ContinuousClock.now < deadline, "Mixed project timed out at " + label)
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        let first = try make("First")
        let second = try make("Second")
        let machine = VMProfile(name: "Guest", opensSafari: false, instantWake: true)
        try center.save(machine)
        var project = WorkspaceProject(name: "Mixed")
        project.add([.profile(first), .machine(machine.id), .profile(second)])
        project.entries[0].links = try WorkspaceProject.workLinks("http://127.0.0.1:\(port)/Orders")
        try model.saveProject(project, replacing: nil)
        let gate = manager.launchGate
        defer { manager.launchGate = gate }
        var attempts = [UUID]()
        var refuse = true
        manager.launchGate = { id in
            attempts.append(id)
            if let error = gate?(id) { return error }
            return refuse && id == second ? DraftProblem(L("project.failed")) : nil
        }
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 960, height: 690))
        defer { window.close() }
        try await settle()
        try click(window, .projects)
        try await settle()
        guard let sheet = window.attachedSheet else { throw Failure(reason: "Missing projects") }
        // Shorten only the wait. Observe the actual project receipt before
        // and after the real Safari process reports its first window.
        let timeout = model.selectionWindowTimeout
        var sawLate = false
        let observation = model.projectRuns.objectWillChange.sink {
            if model.projectRuns.runs[project.id]?.results[.profile(first)] == .unconfirmed { sawLate = true }
        }
        defer { observation.cancel(); model.selectionWindowTimeout = timeout }
        model.selectionWindowTimeout = 0
        try click(sheet, .projectStart)
        try await wait("guest starting") { center.running[machine.id]?.phase == .starting }
        try require(model.projectRuns.runs[project.id]?.results[.machine(machine.id)] == .opening,
                    "Guest was not shown as opening")
        center.stop(machine.id)
        try await wait("interrupted launch") {
            model.projectRuns.runs[project.id]?.active == false && !center.isRunning(machine.id) && model.canStartSelection
        }
        try await wait("late window confirmation") {
            model.projectRuns.runs[project.id]?.results[.profile(first)] == .opened
        }
        model.selectionWindowTimeout = timeout
        try require(sawLate, "The mixed project never showed an unconfirmed window")
        print("Mixed project reconciled a late window")
        let failed: Set<WorkspaceProject.Target> = [.machine(machine.id), .profile(second)]
        try require(model.projectRuns.runs[project.id].map { Set($0.retry) } == failed &&
                    manager.hasReportedWindow(first), "Wrong retry set")
        try require(model.projectRuns.runs[project.id]?.results[.machine(machine.id)] == .cancelled,
                    "A stopped VM must show cancellation even when there was a network warning")
        try await snapshot(sheet, "mixed-retry")
        refuse = false
        sheet.makeKeyAndOrderFront(nil)
        try click(sheet, .projectRetry)
        try await wait("retried project") {
            guard let run = model.projectRuns.runs[project.id] else { return false }
            return !run.active && run.retry.isEmpty && center.running[machine.id]?.phase == .running &&
                manager.hasReportedWindow(first) && manager.hasReportedWindow(second)
        }
        try require(attempts.filter { $0 == first }.count == 1 && attempts.filter { $0 == second }.count == 2,
                    "Retry repeated a successful launch or skipped the failed profile")
        try await snapshot(sheet, "mixed-open")
        model.captureProjectWindows(project)
        try await wait("window capture") { model.projectRuns.capture == nil }
        guard let saved = model.projects.first, saved.entries.count == 3,
              saved.entries.allSatisfy({ $0.placement != nil }) else {
            throw Failure(reason: "Missing a project window position")
        }
        print("Mixed project captured two profile windows and a guest window")
        func stop() async throws {
            center.stop(machine.id)
            await model.stopProfiles([first, second])
            try await wait("guest sleep") { !center.isRunning(machine.id) && center.asleep.contains(machine.id) }
        }
        func launch() async throws {
            sheet.makeKeyAndOrderFront(nil)
            try click(sheet, .projectStart)
            try await wait("all windows") {
                center.running[machine.id]?.phase == .running && manager.hasReportedWindow(first) &&
                    manager.hasReportedWindow(second) && model.projectRuns.runs[project.id]?.active == false
            }
            try await settle()
        }
        // Use a blank second project for each measurement. A timed-out
        // capture keeps the previous value, which could otherwise mask failure.
        typealias Frames = [WorkspaceProject.Target: ProjectWindow]
        func readFrames() async throws -> Frames {
            var probe = WorkspaceProject(name: "Measure")
            probe.add(saved.entries.map(\.id))
            try model.saveProject(probe, replacing: nil)
            model.captureProjectWindows(probe)
            try await wait("fresh placement") { model.projectRuns.capture == nil }
            guard let result = model.projects.first(where: { $0.id == probe.id }) else {
                throw Failure(reason: "Measurement project lost")
            }
            try model.removeProject(result)
            let frames = Dictionary(uniqueKeysWithValues: result.entries.compactMap { entry in
                entry.placement.map { (entry.id, $0) }
            })
            try require(frames.count == 3, "Missing fresh window position")
            return frames
        }
        func displace() async throws {
            for entry in saved.entries {
                guard let old = entry.placement else { throw Failure(reason: "Missing saved frame") }
                let bounds = old.visible
                let test = ProjectWindow(frame: .init(x: bounds.x + 37, y: bounds.y + 29,
                    width: min(870, bounds.width - 50), height: min(560, bounds.height - 45)),
                    on: .init(id: old.display, visible: bounds))
                model.placeProjectWindow(entry.id, at: test)
            }
            try await settle()
            let moved = try await readFrames()
            for entry in saved.entries {
                try require(moved[entry.id]?.frame != entry.placement?.frame, "Test did not move every window")
            }
        }
        func verify(_ stage: String) async throws {
            let current = try await readFrames()
            for entry in saved.entries {
                guard let live = current[entry.id], let original = entry.placement,
                      let expected = original.restored(on: [.init(id: live.display, visible: live.visible)]) else {
                    throw Failure(reason: "Missing frame at " + stage)
                }
                let actual = live.frame
                let delta = [actual.x - expected.x, actual.y - expected.y,
                             actual.width - expected.width, actual.height - expected.height]
                print("Mixed \(stage) \(entry.id) frame differences \(delta)")
                try require(live.display == original.display && delta.allSatisfy { abs($0) <= 2 },
                            "Wrong window placement at " + stage)
            }
        }
        try await displace()
        try await launch()
        try await verify("already open")
        try await displace()
        try await stop()
        try await launch()
        try await verify("after restart")
        try await checkSharedLinks(model, manager: manager, sheet: sheet, first: first,
                                   project: saved, port: port)
        try await stop()
    }

    private static func checkSharedLinks(_ model: AppModel, manager: ProfileManager, sheet: NSWindow,
                                         first: UUID, project: WorkspaceProject, port: UInt16) async throws {
        var other = WorkspaceProject(name: "Support")
        other.add([.profile(first)])
        other.entries[0].links = try WorkspaceProject.workLinks("http://127.0.0.1:\(port)/Support")
        try model.saveProject(other, replacing: nil)
        let original = manager.onWindowLook
        defer { manager.onWindowLook = original }
        var answer: WindowLook?
        manager.onWindowLook = { id, look in if id == first { answer = look } }
        guard let pid = manager.processIdentifier(of: first) else { throw Failure(reason: "Missing shared process") }
        for item in [project, other, project] {
            sheet.makeKeyAndOrderFront(nil)
            try click(sheet, .projectRow(item.id))
            try await settle()
            try click(sheet, .projectLink)
            guard let address = item.entries.first?.links.first else { throw Failure(reason: "Missing project link") }
            let deadline = ContinuousClock.now + .seconds(12)
            repeat {
                try await Task.sleep(for: .milliseconds(150))
                answer = nil
                try require(manager.lookAtWindow(first, .tabLayout(select: nil, close: false)), "Missing shared window")
                while answer == nil && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(30))
                }
                if answer?.detail == address.absoluteString { break }
            } while ContinuousClock.now < deadline
            try require(answer?.hostsSafariChrome == true && answer?.detail == address.absoluteString &&
                        manager.processIdentifier(of: first) == pid, "Wrong profile or project link")
            print("Mixed shared profile opened " + address.lastPathComponent)
        }
    }
}
#endif
