import Foundation
import XCTest
@testable import BrowserCore

final class PendingArchiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var target: URL { root.appendingPathComponent("archive") }
    private let original = Data("previous".utf8)
    private let next = Data("complete".utf8)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try original.write(to: target)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testCancelledWriteRemovesOnlyOwnTemporaryFile() throws {
        let unrelated = root.appendingPathComponent(".archive.\(UUID().uuidString).tmp")
        try original.write(to: unrelated)
        do {
            let pending = try SecureFile.PendingArchive(beside: target)
            try pending.handle.write(contentsOf: next.prefix(3))
            XCTAssertEqual(try Data(contentsOf: target), original)
        }
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try Data(contentsOf: unrelated), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 2)
    }

    func testTwoWritersKeepTheFirstPublicationAndTheOtherCompleteCopy() throws {
        let first = try SecureFile.PendingArchive(beside: target)
        let second = try SecureFile.PendingArchive(beside: target)
        try first.handle.write(contentsOf: next)
        try second.handle.write(contentsOf: original)
        try first.handle.synchronize()
        try second.handle.synchronize()
        try first.publish()
        XCTAssertThrowsError(try second.publish())
        XCTAssertEqual(try Data(contentsOf: target), next)
        XCTAssertEqual(try Data(contentsOf: second.url), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
    }

    func testNewTargetAppearingWhileSavingSurvives() throws {
        try FileManager.default.removeItem(at: target)
        let pending = try SecureFile.PendingArchive(beside: target)
        try pending.handle.write(contentsOf: next)
        try original.write(to: target)
        XCTAssertThrowsError(try pending.publish())
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try Data(contentsOf: pending.url), next)
    }

    func testChangedOccupantsAreNeitherPublishedNorCleanedUp() throws {
        let fm = FileManager.default
        for kind in ["file", "directory", "symbolic", "linked"] {
            let saved = root.appendingPathComponent(kind)
            let path: URL
            do {
                let pending = try SecureFile.PendingArchive(beside: target)
                path = pending.url
                try pending.handle.write(contentsOf: next)
                try fm.moveItem(at: path, to: saved)
                switch kind {
                case "file": try original.write(to: path)
                case "directory":
                    try fm.createDirectory(at: path, withIntermediateDirectories: false)
                    try original.write(to: path.appendingPathComponent("keep"))
                case "symbolic": try fm.createSymbolicLink(at: path, withDestinationURL: saved)
                default: try fm.linkItem(at: saved, to: path)
                }
                XCTAssertThrowsError(try pending.publish())
            }
            XCTAssertEqual(try Data(contentsOf: target), original)
            XCTAssertEqual(try Data(contentsOf: saved), next)
            let content = kind == "directory" ? path.appendingPathComponent("keep") : path
            XCTAssertEqual(try Data(contentsOf: content), ["file", "directory"].contains(kind) ? original : next)
        }
    }
}
