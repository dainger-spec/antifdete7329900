import BrowserCore
import Combine
import Foundation

/// Progress belongs to the unlocked vault, even when the sheet closes.
@MainActor
final class ProjectRuns: ObservableObject {
    typealias Receipt = WorkspaceProject.Receipt
    private(set) var runs: [UUID: Receipt] = [:]
    var last: UUID?

    @Published var capture: ProjectCapture?
    @Published var layoutNote: (UUID, String)?
    var place: ((WorkspaceProject.Target, ProjectWindow) -> Void)?
    private var pending: [WorkspaceProject.Target: (UUID, ProjectWindow)] = [:]

    func clear() {
        capture = nil
        layoutNote = nil
        pending.removeAll()
        runs.removeAll()
        last = nil
        objectWillChange.send()
    }

    func discardPlacements(_ id: UUID) { pending = pending.filter { $0.value.0 != id } }

    func remove(_ id: UUID) {
        if capture?.original.id == id { capture = nil }
        if layoutNote?.0 == id { layoutNote = nil }
        discardPlacements(id)
        runs[id] = nil
        objectWillChange.send()
    }

    // If two projects share a profile, the latest explicit launch wins.
    func placeReadyWindows() {
        for (target, (project, frame)) in pending {
            let result = runs[project]?.results[target]
            if result?.pending == true || result == .unconfirmed { continue }
            pending[target] = nil
            if result == .opened { place?(target, frame) }
        }
    }

    func begin(_ id: UUID, steps: [WorkspaceProject.Step], retrying: Bool) {
        for step in steps { pending[step.entry.id] = step.entry.placement.map { (id, $0) } }
        runs[id, default: Receipt()].begin(steps, retrying: retrying)
        objectWillChange.send()
    }

    func awaitingWindow(_ id: UUID, in project: UUID) {
        runs[project]?.awaitingWindow(id)
        objectWillChange.send()
    }

    func windowResult(_ id: UUID, up: Bool) {
        defer { placeReadyWindows() }
        for (project, run) in runs where run.results[.profile(id)] == .unconfirmed {
            runs[project]?.update(.profile(id), up ? .opened : .failed(nil))
            objectWillChange.send()
        }
    }

    func observe(_ queue: LaunchQueue.Selection) {
        guard !runs.isEmpty else { return }
        var changed = false
        for (id, old) in runs where old.active {
            var next = old
            next.observe(queue)
            if old != next { runs[id] = next; changed = true }
        }
        if changed { placeReadyWindows(); objectWillChange.send() }
    }

    func started(_ machine: UUID, in project: UUID, center: VMCenter) {
        runs[project]?.update(.machine(machine), .opening)
        observe(center)
    }

    func observe(_ center: VMCenter) {
        defer { placeReadyWindows() }
        for (id, run) in runs where run.active {
            for (target, state) in run.results where state == .opening {
                guard case .machine(let machine) = target else { continue }
                switch center.running[machine]?.phase {
                case .running: runs[id]?.update(target, .opened)
                case .starting, .checkingProxy: break
                // A requested stop can coincide with an unrelated network
                // warning. Keep the cancellation in the launch receipt.
                case .stopping: runs[id]?.update(target, .cancelled)
                case nil: runs[id]?.update(target, .failed(nil))
                }
            }
        }
        objectWillChange.send()
    }
}

extension AppModel {
    func runProject(_ project: WorkspaceProject, retrying: Bool) {
        guard canStartSelection, let manager, (try? deviceSettings.projects())?.contains(project) == true,
              projectRuns.runs[project.id]?.active != true else { return }
        let retry = projectRuns.runs[project.id]?.retry ?? []
        var available: [WorkspaceProject.Target: WorkspaceProject.Availability] = [:]
        let ids = Set(profiles.map(\.id))
        let machines = Set(virtualMachines?.profiles.map(\.id) ?? [])
        let exportOnly = license.exportOnlyTest()
        for entry in project.entries {
            switch entry.id {
            case .profile(let id):
                guard ids.contains(id), !exportOnly(id) else { continue }
                let queued = launchSelection?.states[id]
                if queued == .waiting || queued == .starting { available[entry.id] = .opening }
                else if !isBusy(id), !changingIPBeforeLaunch.contains(id) {
                    available[entry.id] = isRunning(id) ? .open : .stopped
                }
            case .machine(let id):
                guard machines.contains(id), let center = virtualMachines else { continue }
                switch center.running[id]?.phase {
                case .running: available[entry.id] = .open
                case .checkingProxy, .starting: available[entry.id] = .opening
                case .stopping: break
                case nil: available[entry.id] = .stopped
                }
            }
        }
        let steps = project.plan(available: available, only: retrying ? retry : nil)
        projectRuns.place = { [weak self] in self?.placeProjectWindow($0, at: $1) }
        projectRuns.begin(project.id, steps: steps, retrying: retrying)
        var starts: [UUID] = []
        for step in steps {
            switch (step.entry.id, step.action) {
            case (.profile(let id), .show):
                manager.showRunningProfile(id)
                if !manager.hasReportedWindow(id) { projectRuns.awaitingWindow(id, in: project.id) }
            case (.profile(let id), .start): starts.append(id)
            case (.machine(let id), .show): virtualMachines?.showRunningMachine(id)
            case (.machine(let id), .start):
                if let center = virtualMachines {
                    center.start(id)
                    projectRuns.started(id, in: project.id, center: center)
                }
            default: break
            }
        }
        projectRuns.placeReadyWindows()
        launchProfiles(starts, restartingFinished: true)
        if let launchSelection { projectRuns.observe(launchSelection) }
    }
}
