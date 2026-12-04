import BrowserCore
import Darwin
import Foundation
import UpdateInstaller

// Force a real outcome-write failure only on the small mounted test volume.
struct LargeLaunchFailure: Error, CustomStringConvertible {
    let description = String(repeating: "x", count: 16 << 20)
}

func restrictOutcomeSpace(_ staging: URL) throws {
    let fm = FileManager.default
    let volume = staging.deletingLastPathComponent()
    let parent = volume.deletingLastPathComponent()
    let device = try fm.attributesOfItem(atPath: volume.path)[.systemNumber] as? NSNumber
    let host = try fm.attributesOfItem(atPath: parent.path)[.systemNumber] as? NSNumber
    let fs = try fm.attributesOfFileSystem(forPath: staging.path)
    guard let device, let host, device != host,
          let size = fs[.systemSize] as? NSNumber, size.intValue <= 640 << 20,
          let free = fs[.systemFreeSize] as? NSNumber, free.intValue > 4 << 20 else {
        fatalError("Expected a small mounted fixture")
    }
    let path = staging.appendingPathComponent("filler")
    try Data().write(to: path, options: .withoutOverwriting)
    let file = try FileHandle(forWritingTo: path)
    let block = Data(repeating: 8, count: 1 << 20)
    for _ in 0..<(free.intValue / block.count) {
        let current = try fm.attributesOfFileSystem(forPath: staging.path)
        guard let left = current[.systemFreeSize] as? NSNumber else { fatalError("No free space count") }
        if left.intValue <= 10 << 20 { break }
        do {
            try file.write(contentsOf: block)
            try file.synchronize()
        } catch where StorageSpace.exhausted(by: error) {
            // APFS may reserve more blocks than its reported free count suggests.
            let end = try file.offset()
            guard end > 6 << 20 else { throw error }
            try file.truncate(atOffset: end - (6 << 20))
            break
        }
    }
    try file.close()
    let probe = UpdateOutcome(result: .refused, detail: LargeLaunchFailure().description, fromBuild: "35",
                              toBuild: "36", version: "0.1.35", at: Date())
    do {
        try probe.write(to: staging)
        fatalError("Expected the outcome not to fit before cleanup")
    } catch where StorageSpace.exhausted(by: error) {
        print("outcome did not fit before cleanup")
    }
}

// Offline test on disposable copies. Never launch a production bundle identifier.
let args = CommandLine.arguments
let app = URL(fileURLWithPath: args[1], isDirectory: true)
let staging = URL(fileURLWithPath: args[2], isDirectory: true)
let mode = args[4]
let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
                                                      format: nil) as! [String: Any]
guard let team = info["PBUpdateTeamID"] as? String, !team.isEmpty else { fatalError("Missing team") }
let keys = UpdateKeys.fromInfoPlist(info["PBUpdatePublicKeys"])
let cast = try UpdateVerifier.appcast(from: Data(contentsOf: URL(fileURLWithPath: args[3])), keys: keys)
guard let item = cast.items.first(where: { $0.version == "0.1.35" && $0.build == "36" }) else {
    fatalError("Missing signed release")
}
if mode == "next-start" {
    let marker = UpdateInstallMarker.read(from: staging)
    let request = try UpdateRequest.read(from: staging)
    guard marker != nil, let build = BuildVersion(info["CFBundleVersion"] as! String),
          UpdateStepAside.decide(marker: marker, request: request, appPath: app.path, build: build,
                                 now: Date(), isAlive: UpdateStepAside.isAlive) == .start else {
        fatalError("A dead installer blocked the next launch")
    }
    print("next launch allowed")
    exit(0)
}
try UpdateRequest(appPath: app.path, archive: "release.zip", item: item, requestedAt: Date()).write(to: staging)
let env = Installer.Environment(
    processes: { BundleProcess.running(inside: $0) },
    launch: { url in
        guard url.standardizedFileURL.path == app.standardizedFileURL.path else { fatalError("Unexpected launch path") }
        let data = try Data(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        let build = info["CFBundleVersion"] as! String
        print("launch callback", build)
        if mode == "outcome-full" && build == "36" {
            try restrictOutcomeSpace(staging)
            throw LargeLaunchFailure()
        }
        if mode == "rollback" && build == "36" { throw CocoaError(.executableLoad) }
    },
    sleep: { _ in try? await Task.sleep(nanoseconds: 100_000_000) }, now: Date.init,
    system: BuildVersion(ProcessInfo.processInfo.operatingSystemVersion),
    progress: { step in
        if mode == "interrupt-" + step.rawValue { _exit(85) }
    })
let result = await Installer(app: app, staging: staging, environment: env).run()
print("result", result.result.rawValue, result.kind.rawValue, result.detail.prefix(180))
