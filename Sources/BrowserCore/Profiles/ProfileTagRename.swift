import Foundation

/// One durable intent in encrypted device settings. A rename spans separate profile
/// files, labels and local preferences. Keep enough information to resume after
/// interruption without ever restoring old profile contents over a newer edit.
public struct ProfileTagRename: Codable, Equatable, Identifiable, Sendable {
    public enum Issue: Error { case invalid, occupied, changed, unavailable }
    public let id: UUID
    public let source: String
    public let target: String
    private let format: Int
    private let revisions: [UUID: Int]
    private let oldChoice: TagColors.Choice?
    private let destination: TagColors.Choice?
    private let movedAt: Date

    public var ids: [UUID] { Array(revisions.keys) }
    private var sameKey: Bool { TagColors.key(source) == TagColors.key(target) }

    public static func name(_ text: String) -> String? {
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty, clean.count <= ProfileTags.maximumLength,
              !clean.contains(","), !text.contains(where: \.isNewline),
              !clean.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return clean
    }

    // The list supplies current tags through its file-version cache. A profile
    // with unreadable settings must not be silently left out of a global rename.
    public init(source: String, target text: String, profiles: [ProfileSummary], tags: [UUID: [String]],
                settings: DeviceSettings, colors: TagColors, now: Date = Date()) throws {
        guard let target = Self.name(text), !source.isEmpty else { throw Issue.invalid }
        guard !settings.hasPendingTagRename else { throw Issue.changed }
        id = UUID()
        format = 1
        self.source = source
        self.target = target
        oldChoice = colors.choices[TagColors.key(source)]
        destination = colors.choices[TagColors.key(target)]
        // labels.bin uses whole seconds. Win a merge with the old choice even
        // if the person chose a colour and immediately renamed the tag.
        let latest = max(oldChoice?.chosenAt ?? .distantPast, destination?.chosenAt ?? .distantPast)
        movedAt = Date(timeIntervalSince1970: max(floor(now.timeIntervalSince1970), floor(latest.timeIntervalSince1970) + 1))
        var members: [UUID: Int] = [:]
        for profile in profiles {
            guard let current = tags[profile.id] else { throw Issue.unavailable }
            if ProfileTags.contains(current, source) { members[profile.id] = profile.revision }
        }
        guard !members.isEmpty else { throw Issue.changed }
        revisions = members
        if !sameKey && destination?.color != nil { throw Issue.occupied }
        for current in tags.values { try rejectCollision(current) }
        _ = try updatingReferences(in: settings)
    }

    private func rejectCollision(_ tags: [String]) throws {
        if !sameKey && ProfileTags.contains(tags, target) { throw Issue.occupied }
    }

    private func replacing(_ tags: [String]) -> [String] {
        tags.map { $0.caseInsensitiveCompare(source) == .orderedSame ? target : $0 }
    }

    private func updatingReferences(in settings: DeviceSettings) throws -> DeviceSettings {
        var updated = settings
        func rename(_ tags: [String]) throws -> [String] {
            try rejectCollision(tags)
            return replacing(tags)
        }
        try updated.mapCollectionsTags(rename)
        try updated.mapTemplatesTags(rename)
        return updated
    }

    /// The manager runs each step between sync visits. Conditional replacement
    /// also protects settings written by a separate running profile process.
    public func apply(_ id: UUID, in repository: ProfileRepository, now: Date = Date()) throws {
        guard let revision = revisions[id], repository.indexState == .read else { throw Issue.unavailable }
        let observation = try SecureFile.Observation(repository.configURL(for: id))
        let current = try repository.loadConfiguration(id)
        if current.tags.contains(target), !ProfileTags.contains(current.tags.filter { $0 != target }, source) {
            try observation.requireUnchanged()
            // A stop between replacing config.bin and updating the index must
            // not leave a changed profile invisible to sync.
            if try repository.summary(for: id).revision == revision && source != target {
                try repository.bumpRevision(id)
            }
            return
        }
        try rejectCollision(current.tags)
        guard ProfileTags.contains(current.tags, source) else { throw Issue.changed }
        var next = current
        next.tags = replacing(current.tags)
        guard next.tags == ProfileTags.normalized(next.tags) else { throw Issue.changed }
        do {
            try repository.saveConfiguration(next.savingEdit(over: current, at: now), for: id, observing: observation)
        } catch is SecureFile.Changed { throw Issue.changed }
    }

    /// Recheck membership after yielding to the UI. Never absorb a tag that
    /// appeared on another profile during sync. Do not rewrite search strings.
    public func finish(tags: [UUID: [String]], settings: inout DeviceSettings, vault: UnlockedVault) throws {
        guard try settings.pendingTagRename() == self, revisions.keys.allSatisfy({ tags[$0]?.contains(target) == true })
        else { throw Issue.changed }
        for (id, current) in tags {
            if revisions[id] == nil { try rejectCollision(current) }
            guard replacing(current) == current else { throw Issue.changed }
        }
        var updated = try updatingReferences(in: settings)
        try moveColor(in: vault)
        updated.tagRenameData = nil
        settings = updated
    }

    private func moveColor(in vault: UnlockedVault) throws {
        guard !sameKey else { return }
        let file = try TagColors.file(for: vault)
        guard let url = file.url else { throw Issue.unavailable }
        let observation = try SecureFile.Observation(url)
        var colors = try TagColors.load(from: vault)
        let old = colors.choices[TagColors.key(source)]
        let new = colors.choices[TagColors.key(target)]
        // Resume after labels.bin was saved but settings.bin was not.
        if let color = oldChoice?.color, old == .init(color: nil, chosenAt: movedAt),
           new == .init(color: color, chosenAt: movedAt) { return }
        guard old == oldChoice, new == destination else { throw Issue.changed }
        guard let color = old?.color else { return }
        colors.set(nil, for: source, at: movedAt)
        colors.set(color, for: target, at: movedAt)
        do { try observation.write(file.encode(colors)) }
        catch is SecureFile.Changed { throw Issue.changed }
    }

    fileprivate func validate() throws {
        guard format == 1 else { throw CoreError.newerFormat(what: "tag rename", found: format, supported: 1) }
        guard Self.name(target) == target, !source.isEmpty, !revisions.isEmpty else { throw Issue.invalid }
    }
}

extension DeviceSettings {
    public var hasPendingTagRename: Bool { tagRenameData != nil }

    public func pendingTagRename() throws -> ProfileTagRename? {
        guard let tagRenameData else { return nil }
        let rename = try JSONDecoder().decode(ProfileTagRename.self, from: tagRenameData)
        try rename.validate()
        return rename
    }

    public mutating func beginTagRename(_ rename: ProfileTagRename) throws {
        guard !hasPendingTagRename else { throw ProfileTagRename.Issue.changed }
        tagRenameData = try JSONEncoder().encode(rename)
    }

    /// Abandon only the pending request. Completed profile edits remain visible.
    public mutating func forgetTagRename(_ id: UUID) throws {
        guard try pendingTagRename()?.id == id else { throw ProfileTagRename.Issue.changed }
        tagRenameData = nil
    }
}
