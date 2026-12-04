import Foundation

/// Deliberately has no profile configuration, reference to an originating
/// profile, URL, or network settings. Absent groups leave the draft alone.
public struct ProfileTemplate: Identifiable, Codable, Equatable, Sendable {
    public struct Window: Codable, Equatable, Sendable {
        public var size: WindowSize?
        public init(_ size: WindowSize?) { self.size = size }
    }
    public struct History: Codable, Equatable, Sendable {
        public var enabled: Bool
        public var days: Int
        public init(enabled: Bool, days: Int) { self.enabled = enabled; self.days = days }
    }
    public struct Colour: Codable, Equatable, Sendable {
        public var index: Int?
        public init(_ index: Int?) { self.index = index }
    }

    public let id: UUID
    public var name: String
    public var search: SearchEngine?
    public var window: Window?
    public var menusInAppLanguage: Bool?
    public var history: History?
    public var colour: Colour?
    public var tags: [String]?

    public init(id: UUID = UUID(), name: String) { self.id = id; self.name = name }

    public var title: String { name.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    public func duplicatesName(in items: [Self]) -> Bool {
        items.contains { $0.id != id && $0.title.caseInsensitiveCompare(title) == .orderedSame }
    }

    fileprivate var valid: Bool {
        guard !title.isEmpty, title.count <= 80,
              search != nil || window != nil || menusInAppLanguage != nil || history != nil || colour != nil || tags != nil
        else { return false }
        if let size = window?.size, !size.isValid { return false }
        if let index = colour?.index, !(0..<ProfileAvatarStyle.colorCount).contains(index) { return false }
        if let history, ![0,7,30,90,365].contains(history.days) { return false }
        if let tags, tags.isEmpty || tags != ProfileTags.normalized(tags) { return false }
        return true
    }
}

extension DeviceSettings {
    // Preserve the entire document across unrelated settings writes, including
    // a version this app cannot interpret. Refuse edits to an unreadable library.
    private struct Templates: Codable {
        let format: Int
        let items: [ProfileTemplate]
    }

    public func profileTemplates() throws -> [ProfileTemplate] {
        guard let templateData else { return [] }
        let library = try JSONDecoder().decode(Templates.self, from: templateData)
        guard library.format == 1 else {
            throw CoreError.newerFormat(what: "profile templates", found: library.format, supported: 1)
        }
        let items = library.items
        guard Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ $0.valid && !$0.duplicatesName(in: items) }) else {
            throw CoreError.corruptData("Invalid profile templates")
        }
        return items
    }

    // A global rename updates structured tag references in one encoding pass.
    // Leave names, free text searches, IDs and unrelated fields exactly as read.
    mutating func mapTemplatesTags(_ transform: ([String]) throws -> [String]) throws {
        var items = try profileTemplates()
        var changed = false
        for index in items.indices {
            guard let tags = items[index].tags else { continue }
            let updated = try transform(tags)
            if updated != tags {
                items[index].tags = updated
                changed = true
            }
        }
        if changed { templateData = try JSONEncoder().encode(Templates(format: 1, items: items)) }
    }

    public mutating func saveTemplate(_ value: ProfileTemplate) throws {
        var items = try profileTemplates()
        var item = value
        item.name = item.title
        guard item.valid, !item.duplicatesName(in: items) else {
            throw CoreError.invalidConfiguration("Profile template")
        }
        if let i = items.firstIndex(where: { $0.id == item.id }) { items[i] = item }
        else { items.append(item) }
        templateData = try JSONEncoder().encode(Templates(format: 1, items: items))
    }

    public mutating func removeTemplate(_ id: UUID) throws {
        let items = try profileTemplates().filter { $0.id != id }
        templateData = items.isEmpty ? nil : try JSONEncoder().encode(Templates(format: 1, items: items))
    }
}
