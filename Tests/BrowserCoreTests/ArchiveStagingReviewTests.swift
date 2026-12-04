#if os(macOS)
import Foundation
import XCTest
@testable import BrowserCore

final class ArchiveStagingReviewTests: XCTestCase {
    private let fm = FileManager.default
    private func folder() throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testRecognisesBothWriterNamesWithoutChangingAnyFiles() throws {
        let root = try folder()
        let id = UUID()
        let directory = root.appendingPathComponent(id.uuidString)
        let main = directory.appendingPathComponent("webdata.pbsa")
        let first = try SecureFile.PendingArchive(beside: main)
        let second = try SecureFile.PendingArchive(beside: directory.appendingPathComponent("safarihome.pbsa"))
        try withExtendedLifetime((first, second)) {
            try Data("original".utf8).write(to: main)
            try first.handle.write(contentsOf: Data("partial".utf8))
            for name in [".webdata.pbsa.bad.tmp", ".other.pbsa.\(UUID()).tmp", first.url.lastPathComponent + ".extra"] {
                try Data().write(to: directory.appendingPathComponent(name))
            }
            let before = try fm.contentsOfDirectory(atPath: directory.path).sorted()
            for _ in 0..<2 {
                let result = ArchiveStagingReview.inspect(root)
                XCTAssertEqual(result.count, 2)
                XCTAssertEqual(result.profiles, [id])
                XCTAssertFalse(result.incomplete)
            }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path).sorted(), before)
            XCTAssertEqual(try Data(contentsOf: main), Data("original".utf8))
            XCTAssertEqual(try Data(contentsOf: first.url), Data("partial".utf8))
        }
    }

    func testLeavesLinksAndAmbiguousEntriesAloneAndReportsPartialResult() throws {
        let root = try folder()
        let outside = try folder()
        let directory = root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        func candidate(_ base: URL) -> URL { base.appendingPathComponent(".webdata.pbsa.\(UUID()).tmp") }
        let file = candidate(outside)
        try Data("keep".utf8).write(to: file)
        let link = root.appendingPathComponent(UUID().uuidString)
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        try fm.createSymbolicLink(at: candidate(directory), withDestinationURL: file)
        try fm.linkItem(at: file, to: candidate(directory))
        try fm.createDirectory(at: candidate(directory), withIntermediateDirectories: false)
        try Data().write(to: candidate(directory))
        let result = ArchiveStagingReview.inspect(root)
        XCTAssertTrue(result.incomplete)
        XCTAssertEqual(result.count, 1)
        XCTAssertTrue(ArchiveStagingReview.inspect(link).incomplete)
        XCTAssertEqual(try Data(contentsOf: file), Data("keep".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path).count, 4)
    }
}
#endif
