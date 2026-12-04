import AppKit
import BrowserCore
import Foundation

// Compiled only in disposable copies by check_local_update.py. LaunchServices does
// not inherit the caller's environment. Fail closed before any normal app startup.
@MainActor
enum LocalUpdate {
    static let folder = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()

    static func isolate() {
        if CommandLine.arguments.contains("--render-app-icon") || CommandLine.arguments.contains("--profile-session") { return }
        let data = try! Data(contentsOf: folder.appendingPathComponent("environment.json"))
        let values = try! JSONDecoder().decode([String: String].self, from: data)
        precondition(Bundle.main.bundleIdentifier == values["FIXTURE_ID"])
        precondition(values["FIXTURE_ID"]?.hasSuffix(".PBUpdateCheck") == true)
        for (key, value) in values { precondition(setenv(key, value, 1) == 0) }
        precondition(AppEnvironment.vaultDirectory.resolvingSymlinksInPath().path ==
                     folder.appendingPathComponent("vault").resolvingSymlinksInPath().path)
    }

    static func onRelaunch() -> Never {
        let path = folder.appendingPathComponent("verify.log").path
        precondition(freopen(path, "a", stdout) != nil)
        precondition(dup2(fileno(stdout), STDERR_FILENO) >= 0)
        print("RELAUNCHED " + Bundle.main.bundleURL.resolvingSymlinksInPath().path)
        UpdateSelfTest.start(arguments: ["Lumen", "--selftest-updates", "verify"])
        exit(4)
    }

    static let urls = (0..<100).map { URL(string: "http://127.0.0.1:1/tab/\($0)")! }
    static let before = OpenTabs(windows: [.init(tabs: [urls[0]])])
    static let after = OpenTabs(windows: [.init(tabs: urls, selected: 51),
                                          .init(tabs: [urls[1], urls[1]], selected: 1)])
    static let notes = "Первая строка\n\nThird line"
    static let tags = ["Работа", "Mac"]

    static func write(_ repo: ProfileRepository, id: UUID) throws {
        var config = try repo.loadConfiguration(id)
        config.notes = notes
        config.tags = tags
        try repo.saveConfiguration(config, for: id)
        try repo.saveOpenTabs(before, for: id)
        try repo.createRestorePoint(for: id, name: "Before")
        try repo.saveOpenTabs(after, for: id)
    }

    static func verify(_ repo: ProfileRepository, id: UUID) throws {
        func require(_ ok: Bool, _ reason: String) throws {
            if !ok { throw NSError(domain: "LocalUpdate", code: 1, userInfo: [NSLocalizedDescriptionKey: reason]) }
        }
        let config = try repo.loadConfiguration(id)
        try require(config.notes == notes && config.tags == tags, "Changed notes or tags")
        try require(repo.openTabs(for: id)?.windows == after.windows, "Changed windows or selection")
        let points = repo.restorePoints(for: id).filter { $0.name == "Before" }
        try require(points.count == 1, "Missing restore point")
        let undo = try repo.restore(points[0].id, for: id)
        try require(repo.openTabs(for: id)?.windows == before.windows, "Restore failed")
        _ = try repo.restore(undo.id, for: id)
        try require(repo.openTabs(for: id)?.windows == after.windows, "Undo failed")
        print("PASS notes, tags, two windows, 100 + 2 tabs, selection, restore and undo")
    }
}
