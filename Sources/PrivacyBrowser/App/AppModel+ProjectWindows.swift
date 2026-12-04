import BrowserCore
import Foundation

/// One explicit snapshot. A missing, closed or full-screen window keeps its
/// previous position. Only replies to this request can complete the snapshot.
struct ProjectCapture {
    let id = UUID()
    let original: WorkspaceProject
    var waiting: Set<WorkspaceProject.Target>
    var received: [WorkspaceProject.Target: ProjectWindow] = [:]
}

extension AppModel {
    func captureProjectWindows(_ project: WorkspaceProject) {
        guard canStartSelection, let manager, projectRuns.capture == nil, projects.contains(project) else { return }
        let targets = Set(project.entries.map(\.id))
        guard !targets.isEmpty else { return }
        let capture = ProjectCapture(original: project, waiting: targets)
        projectRuns.layoutNote = nil
        projectRuns.capture = capture
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.finishProjectCapture(capture.id)
        }
        for target in targets {
            switch target {
            case .profile(let id): manager.capturePlacement(id, request: capture.id)
            case .machine(let id):
                if let virtualMachines { virtualMachines.capturePlacement(id, request: capture.id) }
                else { receiveProjectWindow(target, request: capture.id, placement: nil) }
            }
        }
    }

    func receiveProjectWindow(_ target: WorkspaceProject.Target, request: UUID, placement: ProjectWindow?) {
        guard var capture = projectRuns.capture, capture.id == request, capture.waiting.remove(target) != nil else { return }
        capture.received[target] = placement
        projectRuns.capture = capture
        if capture.waiting.isEmpty { finishProjectCapture(request) }
    }

    private func finishProjectCapture(_ request: UUID) {
        guard let capture = projectRuns.capture, capture.id == request else { return }
        projectRuns.capture = nil
        guard canStartSelection else { return }
        var project = capture.original
        let count = capture.received.count
        do {
            if count > 0 {
                for index in project.entries.indices {
                    if let value = capture.received[project.entries[index].id] { project.entries[index].placement = value }
                }
                try saveProject(project, replacing: capture.original)
            }
            let message: String
            if count == 0 { message = L("project.layout.none") }
            else if count == project.entries.count { message = L("project.layout.all") }
            else { message = String(format: L("project.layout.saved"), count, project.entries.count) }
            projectRuns.layoutNote = (project.id, message)
        } catch { projectRuns.layoutNote = (project.id, errorText(error)) }
    }

    func forgetProjectWindows(_ project: WorkspaceProject) {
        var copy = project
        for index in copy.entries.indices { copy.entries[index].placement = nil }
        do {
            try saveProject(copy, replacing: project)
            projectRuns.layoutNote = nil
            projectRuns.discardPlacements(project.id)
        } catch { projectRuns.layoutNote = (project.id, errorText(error)) }
    }

    func placeProjectWindow(_ target: WorkspaceProject.Target, at placement: ProjectWindow) {
        guard canStartSelection else { return }
        switch target {
        case .profile(let id): manager?.restorePlacement(id, placement)
        case .machine(let id): virtualMachines?.restorePlacement(id, placement)
        }
    }
}
