import Foundation

/// An ordered set of references in this vault. A project owns its notes and
/// links. It never owns the referenced profiles, machines or their site data.
public struct WorkspaceProject: Codable, Equatable, Identifiable, Sendable {
    public enum Target: Codable, Hashable, Sendable {
        case profile(UUID)
        case machine(UUID)
    }

    public struct Entry: Codable, Equatable, Identifiable, Sendable {
        public let id: Target
        public var links: [URL]
        public var placement: ProjectWindow?

        public init(_ target: Target, links: [URL] = []) {
            self.id = target
            self.links = links
        }
    }

    public let id: UUID
    public var name: String
    public var symbol = "folder"
    public var colorIndex: Int?
    public var notes = ""
    public var entries: [Entry] = []

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }

    public mutating func add(_ targets: [Target]) {
        var seen = Set(entries.map(\.id))
        for target in targets where seen.insert(target).inserted { entries.append(Entry(target)) }
    }

    public mutating func remove(_ target: Target) {
        entries.removeAll { $0.id == target }
    }

    private static func accepts(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return url.port.map { (1...65535).contains($0) } ?? true
    }

    fileprivate var valid: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !symbol.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              colorIndex.map({ (0..<ProfileAvatarStyle.colorCount).contains($0) }) ?? true,
              Set(entries.map(\.id)).count == entries.count else { return false }
        return entries.allSatisfy { entry in
            // A work link must have a specific browser profile. Never fall back
            // to a different profile or to the Mac's default browser.
            if case .machine = entry.id { return entry.links.isEmpty }
            return Set(entry.links).count == entry.links.count && entry.links.allSatisfy(Self.accepts)
        }
    }

    public enum Availability: Sendable { case stopped, opening, open }
    public enum Action: Equatable, Sendable { case start, wait, show, unavailable }
    public struct Step: Equatable, Sendable {
        public let entry: Entry
        public let action: Action
    }

    /// Recompute for a retry so a late window is never started twice. Keep a
    /// missing reference visible even when another item has the same name.
    public func plan(available: [Target: Availability], only targets: Set<Target>? = nil) -> [Step] {
        entries.compactMap { entry in
            guard targets?.contains(entry.id) ?? true else { return nil }
            let action: Action
            switch available[entry.id] {
            case .stopped?: action = .start
            case .opening?: action = .wait
            case .open?: action = .show
            case nil: action = .unavailable
            }
            return Step(entry: entry, action: action)
        }
    }
}

extension DeviceSettings {
    private struct Projects: Codable {
        let format: Int
        let items: [WorkspaceProject]

        var valid: Bool {
            var ids = Set<UUID>()
            var names = Set<String>()
            return items.allSatisfy {
                $0.valid && ids.insert($0.id).inserted && names.insert($0.name.folding(options: .caseInsensitive, locale: nil)).inserted
            }
        }
    }

    public func sameProjectLibrary(as other: DeviceSettings) -> Bool { projectData == other.projectData }

    public func projects() throws -> [WorkspaceProject] {
        guard let projectData else { return [] }
        let decoder = JSONDecoder()
        struct Header: Decodable { let format: Int }
        let version = try decoder.decode(Header.self, from: projectData).format
        guard version == 1 else {
            throw CoreError.newerFormat(what: "projects", found: version, supported: 1)
        }
        let document = try decoder.decode(Projects.self, from: projectData)
        guard document.valid else { throw CoreError.corruptData("Invalid project library") }
        return document.items
    }

    public enum ProjectError: Error, Equatable { case changed, invalid, duplicateName }

    /// Supply the original draft on edits, nil on creation. Always call on
    /// freshly loaded settings so unrelated changes survive the write.
    @discardableResult
    public mutating func saveProject(_ project: WorkspaceProject, replacing original: WorkspaceProject? = nil) throws -> WorkspaceProject {
        var items = try projects()
        var value = project
        value.name = value.name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard value.valid else { throw ProjectError.invalid }
        if let index = items.firstIndex(where: { $0.id == value.id }) {
            guard original == items[index] else { throw ProjectError.changed }
            items[index] = value
        } else {
            guard original == nil else { throw ProjectError.changed }
            items.append(value)
        }
        let document = Projects(format: 1, items: items)
        guard document.valid else { throw ProjectError.duplicateName }
        projectData = try JSONEncoder().encode(document)
        return value
    }

    public mutating func removeProject(_ original: WorkspaceProject) throws {
        var items = try projects()
        guard let index = items.firstIndex(of: original) else { throw ProjectError.changed }
        items.remove(at: index)
        if startupProjectID == original.id { startupProjectID = nil }
        projectData = items.isEmpty ? nil : try JSONEncoder().encode(Projects(format: 1, items: items))
    }
}

extension WorkspaceProject {
    /// Keep a receipt even when another selection replaces the shared launch queue.
    /// An explicit retry replaces only the failed entries of the previous run.
    public struct Receipt: Equatable, Sendable {
        public enum Result: Equatable, Sendable {
            case waiting, opening, opened, failed(String?), unavailable, unconfirmed, cancelled

            public var pending: Bool { self == .waiting || self == .opening }
            public var retryable: Bool {
                switch self {
                case .failed, .unavailable, .cancelled, .unconfirmed: true
                default: false
                }
            }
        }

        public private(set) var results: [Target: Result] = [:]
        public var active: Bool { results.values.contains(where: \.pending) }
        public var retry: Set<Target> { Set(results.compactMap { $0.value.retryable ? $0.key : nil }) }

        public init() {}

        public mutating func begin(_ steps: [Step], retrying: Bool) {
            if !retrying { results.removeAll() }
            for step in steps {
                switch step.action {
                case .start: results[step.entry.id] = .waiting
                case .wait: results[step.entry.id] = .opening
                case .show: results[step.entry.id] = .opened
                case .unavailable: results[step.entry.id] = .unavailable
                }
            }
        }

        public mutating func update(_ target: Target, _ result: Result) {
            guard let previous = results[target], previous.pending || previous == .unconfirmed else { return }
            results[target] = result
        }

        public mutating func awaitingWindow(_ id: UUID) {
            if results[.profile(id)] == .opened { results[.profile(id)] = .unconfirmed }
        }

        public mutating func observe(_ selection: LaunchQueue.Selection) {
            for (target, previous) in results where previous.pending {
                guard case .profile(let id) = target, let state = selection.states[id] else { continue }
                switch state {
                case .waiting: update(target, .waiting)
                case .starting: update(target, .opening)
                case .opened, .closed: update(target, .opened)
                case .cancelled: update(target, .cancelled)
                case .unconfirmed: update(target, .unconfirmed)
                case .failed, .skipped: update(target, .failed(selection.reasons[id]))
                }
            }
        }
    }

    public static func workLinks(_ text: String) throws -> [URL] {
        var seen = Set<URL>()
        var links: [URL] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let raw = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            guard let url = URL(string: raw, encodingInvalidCharacters: false), accepts(url) else {
                throw DeviceSettings.ProjectError.invalid
            }
            if seen.insert(url).inserted { links.append(url) }
        }
        return links
    }
}
