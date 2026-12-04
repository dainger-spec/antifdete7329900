import Foundation

/// A selection's profiles started a few at a time: at most `atOnce` that have been started and whose
/// window has not come up yet; the next one when one of those has its window up, has ended, or has
/// run out of time. Started all at once, a selection ran a Mac's processors out from about twenty
/// profiles, and on macOS 27 its window server: windows came after minutes or not at all
/// (docs/SCALE.md).
public enum LaunchQueue {
    /// How many start at a time (the owner's choice).
    public static let atOnce = 4

    /// Starts each of `ids` in order with `start`, then waits with `windowUp` for its window (which
    /// returns when it is up, the profile has ended, or its time is out); at most `atOnce` of them
    /// between the two. Stops starting when `goesOn` says no — asked as each is queued and again as
    /// its turn comes, so that one queued before the answer changed (the vault locked meanwhile) is
    /// not started after it. Returns when every one started has been waited for.
    @MainActor
    public static func run<ID: Sendable>(_ ids: [ID], atOnce: Int = atOnce,
                                         goesOn: @escaping @Sendable @MainActor () -> Bool = { true },
                                         start: @escaping @Sendable @MainActor (ID) async -> Void,
                                         windowUp: @escaping @Sendable @MainActor (ID) async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            var starting = 0
            for id in ids {
                if starting >= max(1, atOnce) {
                    await group.next()
                    starting -= 1
                }
                guard goesOn() else { break }
                group.addTask { @MainActor in
                    guard goesOn() else { return }
                    await start(id)
                    await windowUp(id)
                }
                starting += 1
            }
        }
    }
}

extension LaunchQueue {
    /// One receipt across waves, including selections added while a wave is starting.
    public struct Selection: Identifiable, Sendable {
        public enum State: String, CaseIterable, Sendable {
            case waiting, starting, opened, closed, failed, unconfirmed, skipped, cancelled
        }
        public let id = UUID()
        public private(set) var ids: [UUID] = []
        public private(set) var states: [UUID: State] = [:]
        public private(set) var reasons: [UUID: String] = [:]

        public mutating func recordFailure(_ reason: String, for id: UUID) {
            guard states[id] == .starting else { return }
            reasons[id] = reason
        }

        public init() {}

        public func matching(_ state: State) -> [UUID] { ids.filter { states[$0] == state } }
        public var active: Bool { states.values.contains { $0 == .waiting || $0 == .starting } }

        public mutating func append(_ selected: [UUID], restartingFinished: Bool = false) {
            for id in selected {
                if states[id] == nil { ids.append(id) }
                if (restartingFinished && (states[id] == .opened || states[id] == .unconfirmed)) ||
                    states[id] == nil || states[id] == .closed || states[id] == .cancelled || states[id] == .failed || states[id] == .skipped {
                    reasons[id] = nil
                    states[id] = .waiting
                }
            }
        }

        /// A later single launch must not revive an old batch result.
        @discardableResult
        public mutating func markClosed(except running: Set<UUID>) -> Bool {
            let closed = matching(.opened).filter { !running.contains($0) }
            for id in closed { states[id] = .closed }
            return !closed.isEmpty
        }

        public mutating func stopWaiting() {
            for id in matching(.waiting) { states[id] = .cancelled }
        }

        public mutating func retryFailures() { append(matching(.failed)) }

        public mutating func resumeCancelled() { append(matching(.cancelled)) }

        @discardableResult
        public mutating func start(_ id: UUID, available: Bool) -> Bool {
            guard states[id] == .waiting else { return false }
            states[id] = available ? .starting : .skipped
            return available
        }

        public mutating func finish(_ id: UUID, window: Bool, running: Bool) {
            guard states[id] == .starting || states[id] == .unconfirmed else { return }
            if window { reasons[id] = nil }
            states[id] = window ? .opened : running ? .unconfirmed : .failed
        }
    }
}

/// Every caller owns its timeout. A short check must not finish another wait,
/// including a wait for a later launch of the same profile.
@MainActor
public final class ProfileWindowWaiters {
    private struct Waiter {
        let continuation: CheckedContinuation<Bool, Never>
        let timeout: Task<Void, Never>
    }
    private var pending: [UUID: [UUID: Waiter]] = [:]

    public init() {}

    public func wait(for id: UUID, seconds: Double) async -> Bool {
        let ticket = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timeout = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(max(0, seconds))) } catch { return }
                    self.expire(id, ticket)
                }
                pending[id, default: [:]][ticket] = Waiter(continuation: continuation, timeout: timeout)
            }
        } onCancel: {
            Task { @MainActor in self.expire(id, ticket) }
        }
    }

    private func expire(_ id: UUID, _ ticket: UUID) {
        guard let waiter = pending[id]?.removeValue(forKey: ticket) else { return }
        if pending[id]?.isEmpty == true { pending[id] = nil }
        waiter.timeout.cancel()
        waiter.continuation.resume(returning: false)
    }

    public func finish(_ id: UUID, up: Bool) {
        guard let group = pending.removeValue(forKey: id) else { return }
        for waiter in group.values {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: up)
        }
    }
}
