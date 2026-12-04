import Foundation

/// Offline only. An interrupted remover may have deleted any subset of the archived
/// entries. Every surviving path must still have its original type and file contents.
/// Keep paths in memory and compare one file at a time without extracting another copy.
final class ArchiveResidue {
    struct Difference: Error {}
    private struct Entry {
        let url: URL
        let size: UInt64? // nil for directories
    }
    private var remaining: [String: Entry] = [:]
    private var seen = Set<String>()
    var complete: Bool { remaining.isEmpty }

    init(roots: [String: URL]) throws {
        for (label, root) in roots { try collect(root, path: label, root: true) }
    }

    private func collect(_ url: URL, path: String, root: Bool = false) throws {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard remaining[path] == nil else { throw Difference() }
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory?:
            remaining[path] = Entry(url: url, size: nil)
            for name in try fm.contentsOfDirectory(atPath: url.path) {
                try collect(url.appendingPathComponent(name), path: path + "/" + name)
            }
        case .typeRegular? where !root:
            guard let size = attributes[.size] as? NSNumber else { throw Difference() }
            remaining[path] = Entry(url: url, size: size.uint64Value)
        default:
            throw Difference()
        }
    }

    func match(path: String, size: UInt64?) throws -> FileHandle? {
        guard seen.insert(path).inserted else { throw Difference() }
        guard let entry = remaining.removeValue(forKey: path) else { return nil }
        guard entry.size == size else { throw Difference() }
        guard size != nil else { return nil }
        return try FileHandle(forReadingFrom: entry.url)
    }

    static func compare(_ bytes: Data, with file: FileHandle) throws {
        var offset = 0
        while offset < bytes.count {
            guard let part = try file.readBlock(upToCount: bytes.count - offset), !part.isEmpty,
                  part.elementsEqual(bytes.dropFirst(offset).prefix(part.count)) else { throw Difference() }
            offset += part.count
        }
    }
}
