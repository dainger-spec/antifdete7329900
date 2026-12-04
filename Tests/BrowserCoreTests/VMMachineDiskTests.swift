#if canImport(Darwin)
import BrowserCore
import Foundation
import XCTest

final class VMMachineDiskTests: XCTestCase {
    func testLingeringImageLocksAreBusyAndMissingImagesAreErrors() throws {
        let library = VMLibrary(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: library.root) }
        let files = library.machine(for: UUID())
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        let owner = try files.claim()
        defer { withExtendedLifetime(owner) {} }
        XCTAssertThrowsError(try files.storageAvailable())
        for url in [files.disk, files.auxiliaryStorage] { try Data([42]).write(to: url) }
        for url in [files.disk, files.auxiliaryStorage] {
            let file = try FileHandle(forUpdating: url)
            XCTAssertEqual(flock(file.fileDescriptor, LOCK_EX | LOCK_NB), 0)
            XCTAssertFalse(try files.storageAvailable())
            try file.close()
            XCTAssertTrue(try files.storageAvailable())
            XCTAssertEqual(try Data(contentsOf: url), Data([42]))
        }
    }

    func testIndependentOwnersAndBaseCloneLock() throws {
        let library = VMLibrary(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: library.root) }
        let one = library.machine(for: UUID()), two = library.machine(for: UUID())
        XCTAssertNil(try VMMachineAccess.claimIfPresent(one.directory))
        for files in [library.base, one, two] {
            try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        }
        do {
            let first = try one.claim(), second = try two.claim()
            defer { withExtendedLifetime((first, second)) {} }
            XCTAssertThrowsError(try one.claim()) { XCTAssertEqual(VMFailureKind.of($0), .inUse) }
        }
        do {
            let base = try library.base.claim()
            defer { withExtendedLifetime(base) {} }
            XCTAssertThrowsError(try one.prepareDisk(baseDirectory: library.baseDirectory) { Data() }) {
                XCTAssertEqual(VMFailureKind.of($0), .inUse)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: one.disk.path))
        }
        let reader = try VMMachineAccess(directory: library.baseDirectory, shared: true)
        defer { withExtendedLifetime(reader) {} }
        XCTAssertNoThrow(try VMMachineAccess(directory: library.baseDirectory, shared: true))
        XCTAssertThrowsError(try library.base.claim()) { XCTAssertEqual(VMFailureKind.of($0), .inUse) }
        XCTAssertNoThrow(try one.claim())
    }

    func testExistingMachineSurvivesRepeatedPreparationAndMissingMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        let base = library.base
        try FileManager.default.createDirectory(at: base.directory, withIntermediateDirectories: true)
        for file in [base.disk, base.auxiliaryStorage, base.hardwareModel, base.machineIdentifier] {
            try Data(file.lastPathComponent.utf8).write(to: file)
        }
        let machine = library.machine(for: UUID())
        try machine.prepareDisk(baseDirectory: base.directory) {
            do {
                try machine.prepareDisk(baseDirectory: base.directory) { Data([2]) }
                XCTFail("overlapping initialization succeeded")
            } catch {
                XCTAssertEqual(VMFailureKind.of(error), .inUse)
            }
            return Data([1])
        }
        let guestData = Data("guest changes".utf8)
        try guestData.write(to: machine.disk)
        for _ in 0..<3 {
            try machine.prepareDisk(baseDirectory: nil) { XCTFail("identity recreated"); return Data() }
        }
        XCTAssertEqual(try Data(contentsOf: machine.disk), guestData)
        XCTAssertEqual(try Data(contentsOf: base.disk), Data("disk.img".utf8))
        try FileManager.default.removeItem(at: machine.hardwareModel)
        XCTAssertThrowsError(try machine.prepareDisk(baseDirectory: base.directory) { Data([2]) })
        XCTAssertEqual(try Data(contentsOf: machine.disk), guestData)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.machinesDirectory.path).count, 1)
    }
}
#endif
