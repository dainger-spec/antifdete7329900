import Foundation

/// The last helper's exit wakes all waiters immediately. A caller cancelling
/// its task must not shorten the time given to a guest to finish saving.
@MainActor
public final class VMShutdownWait {
    private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]

    public init() {}

    public func wait(upTo timeout: Duration, while busy: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while busy(), ContinuousClock.now < deadline {
            let id = UUID()
            let timer = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
                self?.waiting.removeValue(forKey: id)?.resume()
            }
            await withCheckedContinuation { waiting[id] = $0 }
            timer.cancel()
        }
    }

    public func finished() {
        let pending = waiting.values
        waiting.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

/// A preallocated save may be overwritten without growing. Compare both
/// length and modification time. A file already present at the first sample
/// (possibly from a previous launch) is not evidence of ongoing work.
@MainActor
public final class VMStateWriteWatch {
    struct Mark: Equatable, Sendable {
        let bytes: Int64
        let modified: Date

        static func read(_ file: URL) -> Self? {
            guard let info = try? FileManager.default.attributesOfItem(atPath: file.path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  let size = info[.size] as? NSNumber, size.int64Value > 0,
                  let date = info[.modificationDate] as? Date else { return nil }
            return Mark(bytes: size.int64Value, modified: date)
        }
    }

    private var sampled = false
    private var previous: Mark?
    private var lastWrite: ContinuousClock.Instant?

    public init() {}

    func record(_ mark: Mark?, at time: ContinuousClock.Instant) {
        if mark == nil { lastWrite = nil }
        else if sampled, mark != previous { lastWrite = time }
        previous = mark
        sampled = true
    }

    /// Called only after the normal deadline. Never use the file's wall
    /// clock timestamp as a deadline or grant unlimited time to a writer.
    public func stillWriting(since start: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> Bool {
        guard let lastWrite else { return false }
        return now < start + .seconds(240) && now < lastWrite + .seconds(30)
    }

    /// A slow volume must not block the UI, the deadline or another guest.
    /// The owner cancels the sampler when the wait ends, without joining I/O.
    public func observe(_ file: URL) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self] in
            do {
                // Short saves finish by event alone, with no disk polling.
                try await Task.sleep(for: .seconds(40))
                while !Task.isCancelled, self != nil {
                    let sampledAt = ContinuousClock.now
                    let mark = Mark.read(file)
                    await self?.record(mark, at: sampledAt)
                    try await Task.sleep(for: .seconds(4))
                }
            } catch { return }
        }
    }
}
