import Foundation

/// One writer per running profile. Sample on the main actor only after a burst of
/// changes. At most one disk operation and one request for a fresh sample can be
/// outstanding. A missing sample means that the window list cannot be trusted yet.
@MainActor
public final class OpenTabsAutosave {
    public typealias Sample = @MainActor () -> OpenTabs?
    private let write: @Sendable (OpenTabs) throws -> Void
    private let failed: @MainActor (Error) -> Void
    private let delay: Duration
    private let retry: Duration
    private var pending: Sample?
    private var timer: Task<Void, Never>?
    private var writing: Task<Void, Error>?
    private var saved: [OpenTabs.Window]?
    private var sawPage = false
    private var finished = false
    private var lastWriteFailed = false

    public init(delay: Duration = .milliseconds(350), retry: Duration = .seconds(10),
                write: @escaping @Sendable (OpenTabs) throws -> Void,
                failed: @escaping @MainActor (Error) -> Void) {
        self.delay = delay
        self.retry = retry
        self.write = write
        self.failed = failed
    }

    /// Called before opening the first window. A freshly created tab can
    /// temporarily have no address. Do not erase a saved strip on that read.
    public func opening(_ previous: OpenTabs?) {
        guard !finished, writing == nil, !sawPage else { return }
        saved = previous?.windows ?? []
    }

    public func request(_ sample: @escaping Sample) {
        guard !finished else { return }
        pending = sample
        schedule(after: delay)
    }

    private func schedule(after interval: Duration) {
        guard !finished, timer == nil, writing == nil, pending != nil else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: interval) } catch { return }
            await self?.save()
        }
    }

    private func save() async {
        guard !finished, let sample = pending else { return }
        pending = nil
        // Reading AppKit can itself trigger a window notification. Keep the
        // timer occupied until the sample is complete to prevent a second writer.
        let snapshot = sample()
        timer = nil
        if let snapshot, !snapshot.windows.isEmpty { sawPage = true }
        guard sawPage, let tabs = snapshot, tabs.windows != saved else {
            schedule(after: delay)
            return
        }
        let work = Task.detached(priority: .utility) { [write] in try write(tabs) }
        writing = work
        let result = await work.result
        writing = nil
        guard !finished else { return }
        switch result {
        case .success:
            lastWriteFailed = false
            saved = tabs.windows
            schedule(after: delay)
        case .failure(let error):
            // A failed write cannot confirm which snapshot is on disk.
            // Retry even if the user returns to the previous selection.
            saved = nil
            lastWriteFailed = true
            failed(error)
            // Re-read the live windows on retry. A stale snapshot could reopen
            // a closed tab or undo a change to the profile's privacy settings.
            if pending == nil { pending = sample }
            schedule(after: retry)
        }
    }

    /// Drain an earlier write before the authoritative stop snapshot. A nil
    /// final snapshot preserves the last good file. An empty one forgets it.
    @discardableResult
    public func finish(with tabs: OpenTabs?) async -> Bool {
        guard !finished else { return !lastWriteFailed }
        finished = true
        timer?.cancel()
        timer = nil
        pending = nil
        let previous = await writing?.result
        guard let tabs else {
            if let previous {
                switch previous {
                case .success: lastWriteFailed = false
                case .failure(let error):
                    lastWriteFailed = true
                    failed(error)
                }
            }
            return !lastWriteFailed
        }
        do {
            try await Task.detached(priority: .userInitiated) { [write] in try write(tabs) }.value
            lastWriteFailed = false
            return true
        } catch {
            lastWriteFailed = true
            failed(error)
            return false
        }
    }
}
