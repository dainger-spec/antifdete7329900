import BrowserCore
import Foundation

struct TagEditConflict: Error, Identifiable {
    let id = UUID()
    let current: [String]
    let draft: [String]
}

struct TagProgress {
    let run = UUID()
    let total: Int
    var done = 0
}

extension AppModel {
    func changeTags(of ids: [UUID], adding: [String], removing: [String], source: String? = nil) {
        guard !deviceSettings.hasPendingTagRename else { showError(L("tags.rename.pending")); return }
        guard tagProgress == nil else { showError(L("tags.batch.busy")); return }
        runTags(ProfileTagBatch(ids: ids, adding: adding, removing: removing, source: source))
    }

    func retryTags(undo: Bool) {
        guard tagProgress == nil, var batch = tagBatch else { return }
        if undo { batch.beginUndo() }
        runTags(batch)
    }

    func stopTags() {
        guard tagProgress != nil else { return }
        tagProgress = nil
        refresh()
    }

    private func runTags(_ request: ProfileTagBatch) {
        let ids = request.outstanding
        guard !ids.isEmpty, canChangeTags else { return }
        var progress = TagProgress(total: ids.count)
        tagBatch = request
        tagProgress = progress
        // Keep repository edits on the same actor as the editor and sync handoff.
        // Publish the receipt before yielding so Stop can never lose a completed edit.
        Task { @MainActor in
            var batch = request
            var deadline = ContinuousClock.now.advanced(by: .milliseconds(18))
            for id in ids {
                while isSyncInProgress && tagProgress?.run == progress.run && canChangeTags {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard tagProgress?.run == progress.run, canChangeTags, let repository else { return }
                batch.apply(id, in: repository)
                progress.done += 1
                if ContinuousClock.now >= deadline && progress.done < progress.total {
                    tagBatch = batch
                    tagProgress = progress
                    try? await Task.sleep(for: .milliseconds(1))
                    deadline = ContinuousClock.now.advanced(by: .milliseconds(18))
                }
            }
            tagBatch = batch
            tagProgress = nil
            refresh()
        }
    }
}
