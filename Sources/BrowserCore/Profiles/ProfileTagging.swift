import Foundation

/// What changing the tags of several profiles at once did.
public struct TagChangeOutcome: Equatable, Sendable {
    /// Profiles whose tags are now other ones (saved as an edit: synced like one).
    public var changed: [UUID] = []
    /// Profiles that already had every tag to add and none of those to remove: nothing was written.
    public var unchanged: [UUID] = []
    /// Profiles that hold `ProfileTags.maximumCount` tags and had no room for every tag to add:
    /// they got the ones there was room for (they may be among `changed`, or `unchanged`).
    public var full: [UUID] = []
    /// Profiles that could not be changed, with why (their settings do not read, …).
    public var failed: [UUID: String] = [:]

    public init(changed: [UUID] = [], unchanged: [UUID] = [], full: [UUID] = [], failed: [UUID: String] = [:]) {
        self.changed = changed
        self.unchanged = unchanged
        self.full = full
        self.failed = failed
    }
}

extension ProfileRepository {
    /// Adds tags to, and removes tags from, each of `ids` (`ProfileTags.changing`) — what the
    /// Profiles list does for a selection, where the editor does it for one profile. Each profile's
    /// settings are read, changed in their tags alone and saved as the editor saves an edit
    /// (`savingEdit(over:)`: what the browser keeps for itself stays, and sync carries the change);
    /// a profile that already stands as asked is not written. Settings that do not read are never
    /// written over (R1): that profile is in `failed`, and the others are still changed.
    @discardableResult
    public func changeTags(of ids: [UUID], adding: [String], removing: [String], at time: Date = Date()) -> TagChangeOutcome {
        var batch = ProfileTagBatch(ids: ids, adding: adding, removing: removing, allowPartial: true)
        for id in batch.outstanding { batch.apply(id, in: self, at: time) }
        return batch.outcome
    }
}

/// In-memory receipt for one selection. Only tag lists survive between steps.
/// The caller can stop between profiles and retry just the unfinished ones.
public struct ProfileTagBatch: Identifiable, Sendable {
    public enum Issue: Equatable, Sendable {
        case full, edited, failed(String)
    }

    private struct Edit: Sendable {
        let before: [String]
        var after: [String]
        var missing: [String]
    }

    public let id = UUID()
    public let ids: [UUID]
    private let members: Set<UUID>
    private let allowPartial: Bool
    private let adding: [String]
    private let removing: [String]
    private let source: String?
    private var edits: [UUID: Edit] = [:]
    private var complete = Set<UUID>()
    public private(set) var issues: [UUID: Issue] = [:]
    public private(set) var undoing = false
    public private(set) var restored = 0

    /// A move from a tag must still have that source when it reaches disk.
    public init(ids: [UUID], adding: [String], removing: [String], source: String? = nil, allowPartial: Bool = false) {
        var seen = Set<UUID>()
        self.ids = ids.filter { seen.insert($0).inserted }
        self.members = seen
        self.allowPartial = allowPartial
        self.adding = ProfileTags.batchNames(adding)
        self.removing = ProfileTags.batchNames(removing)
        self.source = source
    }

    public var changedCount: Int { edits.count }
    public var outstanding: [UUID] {
        ids.filter { undoing ? edits[$0] != nil : !complete.contains($0) }
    }
    public var canUndo: Bool { !undoing && !edits.isEmpty }

    fileprivate var outcome: TagChangeOutcome {
        var result = TagChangeOutcome()
        for id in ids {
            if case .failed(let reason) = issues[id] { result.failed[id] = reason; continue }
            if issues[id] == .edited { result.failed[id] = "Settings changed during the edit"; continue }
            if issues[id] == .full { result.full.append(id) }
            if edits[id] != nil { result.changed.append(id) }
            else if complete.contains(id) || issues[id] == .full { result.unchanged.append(id) }
        }
        return result
    }

    public mutating func beginUndo() {
        guard canUndo else { return }
        undoing = true
        issues.removeAll()
    }

    /// Read the latest settings so an undo never restores an old note, route, etc.
    /// If the tags themselves have changed, leave them alone and report the conflict.
    @discardableResult
    public mutating func apply(_ id: UUID, in repository: ProfileRepository, at time: Date = Date()) -> Bool {
        guard members.contains(id), undoing ? edits[id] != nil : !complete.contains(id) else { return false }
        do {
            let copy = try SecureFile.Observation(repository.configURL(for: id))
            let stored = try repository.loadConfiguration(id)
            let previous = edits[id]
            if let previous, stored.tags != previous.after {
                issues[id] = .edited
                return false
            }
            let target: [String]
            var missing: [String] = []
            if undoing, let previous {
                target = previous.before
            } else {
                if previous == nil, let source, !ProfileTags.contains(stored.tags, source) {
                    issues[id] = .edited
                    return false
                }
                // A partially successful retry only adds what did not fit.
                let change = ProfileTags.changing(stored.tags, adding: previous?.missing ?? adding,
                                                  removing: previous == nil ? removing : [])
                // The interactive operation leaves a full profile intact, so making
                // room and retrying cannot strand half a move. The original repository
                // API still supports its documented best-effort behaviour.
                guard allowPartial || change.notAdded.isEmpty else {
                    issues[id] = .full
                    return false
                }
                target = change.tags
                missing = change.notAdded
            }
            let changed = target != stored.tags
            if changed {
                var edited = stored
                edited.tags = target
                try repository.saveConfiguration(edited.savingEdit(over: stored, at: time), for: id, observing: copy)
            } else {
                try copy.requireUnchanged()
            }
            issues[id] = nil
            if undoing {
                edits[id] = nil
                restored += 1
            } else {
                if changed {
                    edits[id] = Edit(before: previous?.before ?? stored.tags, after: target, missing: missing)
                }
                if missing.isEmpty { complete.insert(id) } else { issues[id] = .full }
            }
            return changed
        } catch is SecureFile.Changed {
            issues[id] = .edited
            return false
        } catch {
            issues[id] = .failed(error.localizedDescription)
            return false
        }
    }
}
