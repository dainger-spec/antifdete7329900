import Foundation

/// A local view of the profile list. Membership is evaluated from current rows,
/// so it needs neither a copy of the profiles nor a list of their identifiers.
public struct SavedProfileFilter: Codable, Hashable, Identifiable, Sendable {
    public enum Route: String, Codable, CaseIterable, Sendable { case any, direct, proxy, relay }
    public enum State: String, Codable, CaseIterable, Sendable { case any, active, stopped, attention }
    public let id: UUID
    public var name = ""
    public var query = ""
    public var route: Route = .any
    public var state: State = .any
    public var pinned = false
    public var temporary = false
    public var tags: [String] = []
    public var requireAllTags = true

    public init(id: UUID = UUID()) { self.id = id }

    public var normalized: Self {
        var value = self
        value.name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        value.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        value.tags = ProfileTags.normalized(tags)
        return value
    }

    public func accepts(tags actual: [String]) -> Bool {
        if tags.isEmpty { return true }
        if requireAllTags { return tags.allSatisfy { ProfileTags.contains(actual, $0) } }
        return tags.contains { ProfileTags.contains(actual, $0) }
    }

    public func duplicatesName(in filters: [Self]) -> Bool {
        let title = normalized.name
        return filters.contains { $0.id != id && $0.name.caseInsensitiveCompare(title) == .orderedSame }
    }
}

// Keep the versioned payload opaque to unrelated settings writes. An app
// unable to read a future filter can still change pins or sync settings
// without replacing that filter with an empty list.
extension DeviceSettings {
    private struct Collections: Codable {
        let format: Int
        let items: [SavedProfileFilter]
    }

    public func savedFilters() throws -> [SavedProfileFilter] {
        guard let filterData else { return [] }
        let document = try JSONDecoder().decode(Collections.self, from: filterData)
        guard document.format == 1 else {
            throw CoreError.newerFormat(what: "profile filters", found: document.format, supported: 1)
        }
        guard Set(document.items.map(\.id)).count == document.items.count else {
            throw CoreError.corruptData("Duplicate profile filter")
        }
        return document.items
    }

    // A global rename updates structured tag references in one encoding pass.
    // Leave names, free text searches, IDs and unrelated fields exactly as read.
    mutating func mapCollectionsTags(_ transform: ([String]) throws -> [String]) throws {
        var items = try savedFilters()
        var changed = false
        for index in items.indices {
            let tags = items[index].tags
            let updated = try transform(tags)
            if updated != tags {
                items[index].tags = updated
                changed = true
            }
        }
        if changed { filterData = try JSONEncoder().encode(Collections(format: 1, items: items)) }
    }

    public mutating func saveFilter(_ filter: SavedProfileFilter) throws {
        var current = try savedFilters()
        let value = filter.normalized
        guard !value.name.isEmpty, !value.duplicatesName(in: current) else {
            throw CoreError.invalidConfiguration("Profile filter name")
        }
        if let index = current.firstIndex(where: { $0.id == value.id }) {
            current[index] = value
        } else {
            current.append(value)
        }
        filterData = try JSONEncoder().encode(Collections(format: 1, items: current))
    }

    public mutating func removeFilter(_ id: UUID) throws {
        let kept = try savedFilters().filter { $0.id != id }
        filterData = kept.isEmpty ? nil : try JSONEncoder().encode(Collections(format: 1, items: kept))
    }
}
