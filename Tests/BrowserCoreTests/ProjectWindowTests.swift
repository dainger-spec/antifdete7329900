import XCTest
@testable import BrowserCore

final class ProjectWindowTests: XCTestCase {
    typealias Screen = ProjectWindow.Screen
    typealias Rect = ProjectWindow.Rect
    let main = Screen(id: 1, visible: Rect(x: 0, y: 32, width: 1280, height: 750))
    let second = Screen(id: 2, visible: Rect(x: -1920, y: -200, width: 1920, height: 1040))

    func testMoveDisconnectAndReconnect() {
        let frame = Rect(x: -1860, y: -110, width: 1600, height: 900)
        let saved = ProjectWindow(frame: frame, on: second)
        let moved = Screen(id: 2, visible: Rect(x: 1280, y: 10, width: 1920, height: 1040))
        XCTAssertEqual(saved.restored(on: [main, moved]), Rect(x: 1340, y: 100, width: 1600, height: 900))
        XCTAssertEqual(saved.restored(on: [main]), main.visible)
        XCTAssertEqual(saved.restored(on: [main, second]), frame)
        XCTAssertNil(saved.restored(on: []))
    }

    func testOffscreenAndInvalid() {
        let off = ProjectWindow(frame: Rect(x: 3200, y: -880, width: 600, height: 400), on: main)
        XCTAssertEqual(off.restored(on: [main]), Rect(x: 680, y: 32, width: 600, height: 400))
        for width in [-1, 0, 199, Double.nan, Double.infinity] {
            XCTAssertNil(ProjectWindow(frame: Rect(x: 0, y: 0, width: width, height: 600), on: main).restored(on: [main]))
        }
    }

    func testMachineMessages() throws {
        let frame = ProjectWindow(frame: main.visible, on: main)
        for command in [VMHelperCommand.capturePlacement(UUID()), .restorePlacement(frame)] {
            XCTAssertEqual(VMHelperCommand(line: command.line), command)
        }
        XCTAssertNil(VMHelperCommand(line: "place broken"))
        XCTAssertNil(VMHelperCommand(line: "capture invalid"))
        var reply = VMHelperEvent(kind: .placement)
        reply.placementRequest = UUID()
        reply.placement = frame
        XCTAssertEqual(try JSONDecoder().decode(VMHelperEvent.self, from: JSONEncoder().encode(reply)), reply)
    }

    func testOldLibraryAndIndependentLayouts() throws {
        var settings = try JSONDecoder().decode(DeviceSettings.self, from: Data("{}".utf8))
        XCTAssertNil(settings.startupProjectID)
        var first = WorkspaceProject(name: "Morning")
        first.add([.profile(UUID())])
        var secondProject = WorkspaceProject(name: "Evening")
        secondProject.entries = first.entries
        try settings.saveProject(first)
        let old = first
        first.entries[0].placement = ProjectWindow(frame: main.visible, on: main)
        secondProject.entries[0].placement = ProjectWindow(frame: second.visible, on: second)
        try settings.saveProject(first, replacing: old)
        try settings.saveProject(secondProject)
        settings.startupProjectID = first.id
        var copy = try JSONDecoder().decode(DeviceSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(try copy.projects(), [first, secondProject])
        XCTAssertEqual(copy.startupProjectID, first.id)
        try copy.removeProject(secondProject)
        XCTAssertEqual(copy.startupProjectID, first.id)
        try copy.removeProject(first)
        XCTAssertNil(copy.startupProjectID)
    }
}
