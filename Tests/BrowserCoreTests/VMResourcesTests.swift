import Foundation
import XCTest
@testable import BrowserCore

final class VMResourcesTests: XCTestCase {
    private let gb = VMRequirements.gibibyte

    func testForecastMatchesLaunchWithAutomaticAndExplicitCores() {
        let library = VMLibrary(root: FileManager.default.temporaryDirectory)
        for host in [4, 8, 16] {
            for cores in [nil, 4, 6, 8] {
                var profile = VMProfile(name: "Example", memoryGB: 6)
                profile.cores = cores
                let resources = VMResources(profile: profile, hostCores: host)
                let request = VMHelperRequest.run(profile: profile, library: library, hostCores: host, texts: [:])
                XCTAssertEqual(resources.cores, min(host, cores ?? 8))
                XCTAssertEqual(resources.cores, request.cores)
                XCTAssertEqual(Int64(resources.memoryGB) * gb, request.memoryBytes)
            }
        }
    }

    func testForecastKeepsNegativeHeadroomAndCountsOtherMachinesOnce() {
        let machine = VMResources(profile: VMProfile(name: "Example", memoryGB: 8), hostCores: 10)
        for (host, others, left) in [(16, [], 8), (16, [4], 4), (16, [6], 2), (8, [], 0), (8, [4], -4)] {
            let estimate = VMResources.Forecast(machine: machine, hostBytes: Int64(host) * gb, otherMemoryGB: others)
            XCTAssertEqual(estimate.remainingBytes, Int64(left) * gb)
            XCTAssertEqual(estimate.guestBytes, Int64(host - left) * gb)
            XCTAssertEqual(estimate.tight, left < 4)
        }
    }

    func testCurrentAllocationSurvivesEditsForNextLaunch() {
        var profile = VMProfile(name: "Example", memoryGB: 6)
        let running = VMResources(profile: profile, hostCores: 8)
        profile.memoryGB = 4
        profile.cores = 4
        let next = VMResources(profile: profile, hostCores: 8)
        XCTAssertEqual(running.memoryGB, 6)
        XCTAssertEqual(running.cores, 8)
        XCTAssertEqual(next.memoryGB, 4)
        XCTAssertEqual(next.cores, 4)
    }

    func testDiskThresholdAndUnknownSpace() {
        let unknown = VMStartRoom.Estimate(free: nil, copyBytes: nil)
        XCTAssertNil(unknown.free)
        XCTAssertNil(unknown.problem)
        XCTAssertFalse(unknown.includesCopy)
        XCTAssertEqual(unknown.required, 2 * gb)
        let copy = VMStartRoom.Estimate(free: 23 * gb, copyBytes: 22 * gb)
        XCTAssertTrue(copy.includesCopy)
        XCTAssertEqual(copy.required, 24 * gb)
        XCTAssertEqual(copy.problem, .copy(needed: 24 * gb, free: 23 * gb))
        XCTAssertNil(VMStartRoom.Estimate(free: copy.required, copyBytes: 22 * gb).problem)
        XCTAssertEqual(VMStartRoom.Estimate(free: 0, copyBytes: .max).required, .max)
    }

    func testMissingLibraryMeasuresParentWithoutCreatingMachine() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let estimate = VMLibrary(root: url).startEstimate(for: UUID())
        XCTAssertNotNil(estimate.free)
        XCTAssertEqual(estimate.required, VMStartRoom.floorBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
