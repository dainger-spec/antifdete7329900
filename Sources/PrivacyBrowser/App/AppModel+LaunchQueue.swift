import BrowserCore
import Foundation

extension AppModel {
    /// All selection launches share one worker, including another click while
    /// four profiles are opening. Failures remain available for retry.
    func launchProfiles(_ ids: [UUID], restartingFinished: Bool = false) {
        guard canStartSelection, !ids.isEmpty else { return }
        if launchSelection?.active != true { launchSelection = LaunchQueue.Selection() }
        launchSelection?.append(ids, restartingFinished: restartingFinished)
        runLaunchSelection()
    }

    func retryLaunches(cancelled: Bool) {
        guard canStartSelection else { return }
        if cancelled { launchSelection?.resumeCancelled() }
        else { launchSelection?.retryFailures() }
        runLaunchSelection()
    }

    func updateLaunchWindows(_ running: Set<UUID>) {
        guard var batch = launchSelection, batch.markClosed(except: running) else { return }
        launchSelection = batch.states.values.allSatisfy { $0 == .closed } ? nil : batch
    }

    private func runLaunchSelection() {
        guard let token = launchSelection?.id, launchWorker != token else { return }
        launchWorker = token
        Task { @MainActor in
            defer { if launchWorker == token { launchWorker = nil } }
            while canStartSelection, launchSelection?.id == token,
                  let ids = launchSelection?.matching(.waiting), !ids.isEmpty {
                await LaunchQueue.run(ids, goesOn: {
                    self.canStartSelection && self.launchSelection?.id == token && self.launchSelection?.active == true
                }, start: { id in
                    // Still cancellable while waiting for the previous sync to finish.
                    while self.isSyncInProgress && self.queued(id, token) {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    guard self.queued(id, token) else { return }
                    let available = self.profiles.contains { $0.id == id } && !self.isRunning(id)
                        && !self.isBusy(id) && !self.changingIPBeforeLaunch.contains(id)
                    guard self.launchSelection?.start(id, available: available) == true else { return }
                    await self.launch(id) { message in
                        guard self.launchSelection?.id == token else { return }
                        self.launchSelection?.recordFailure(message, for: id)
                    }
                }, windowUp: { id in
                    guard self.launchSelection?.id == token, self.launchSelection?.states[id] == .starting,
                          let manager = self.manager else { return }
                    let up = await manager.waitForWindow(id, seconds: self.selectionWindowTimeout)
                    guard self.launchSelection?.id == token, self.manager === manager else { return }
                    // A confirmation can arrive after the timeout resumes its waiter
                    // but before this task runs. Its callback still saw .starting.
                    let confirmed = up || manager.hasReportedWindow(id)
                    self.launchSelection?.finish(id, window: confirmed, running: manager.isRunning(id))
                    // A window can close while the acknowledgement is queued.
                    self.updateLaunchWindows(manager.runningProfileIDs)
                })
            }
        }
    }

    private func queued(_ id: UUID, _ token: UUID) -> Bool {
        canStartSelection && launchSelection?.id == token && launchSelection?.states[id] == .waiting
    }
}
