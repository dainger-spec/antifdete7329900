import BrowserCore
import Foundation
import Darwin

// Compiled separately against the old release and the working tree. No application
// directories, preferences, Keychain items, accounts or network services are used.
let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let first = URL(string: "https://example.org/one")!
let second = URL(string: "https://example.org/two")!
let saved = OpenTabs(windows: [.init(tabs: [first, second], selected: 1), .init(tabs: [second])])
let current = OpenTabs(windows: [.init(tabs: [second, first], selected: 0)])
let notes = "Первая строка\n\nThird line"
let tags = ["Работа", "Mac"]

func check(_ result: Bool, _ label: String) throws {
    if !result { throw NSError(domain: "ProfileUpgrade", code: 1, userInfo: [NSLocalizedDescriptionKey: label]) }
}

func open() throws -> ProfileRepository {
    try ProfileRepository.openedAtUnlock(vault: MasterVault.unlock(in: root, password: "fixture"))
}

// Optional large-file exercise. Use the release's actual encrypted directory
// format and a distinct payload on either side of the restore point. Neither
// the generator nor the verifier needs a whole payload in memory.
let size = Int(ProcessInfo.processInfo.environment["LUMEN_UPGRADE_MIB"] ?? "0") ?? -1
try check((0...1024).contains(size), "LUMEN_UPGRADE_MIB must be between 0 and 1024")

func archive(_ repo: ProfileRepository, id: UUID, older: Bool, create: Bool) throws {
    guard size > 0 else { return }
    let fm = FileManager.default
    let work = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: work) }
    let file = work.appendingPathComponent("fixture.bin")
    let archive = repo.safariHomeArchiveURL(for: id)
    let label = ProfileTransfer.safariHomeLabel
    let key = try repo.profileKey(for: id)
    if create {
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        try Data().write(to: file)
    } else {
        try EncryptedDirectoryArchive.unseal(from: archive, key: key, destinations: [label: work])
    }
    let handle = try create ? FileHandle(forWritingTo: file) : FileHandle(forReadingFrom: file)
    do {
        for index in 0...size {
            try autoreleasepool {
                var block = Data(repeating: older ? 0x41 : 0x42, count: index == size ? 37 : 1 << 20)
                block.replaceSubrange(0..<4, with: withUnsafeBytes(of: UInt32(index).littleEndian) { Data($0) })
                if create { try handle.write(contentsOf: block) }
                else { try check(handle.readData(ofLength: block.count) == block, "Wrong archive block \(index)") }
            }
        }
        if !create { try check(handle.readData(ofLength: 1).isEmpty, "Unexpected archive tail") }
        try handle.close()
    } catch {
        try? handle.close()
        throw error
    }
    if create {
        let stats = try EncryptedDirectoryArchive.seal(roots: [label: work], to: archive, key: key)
        try check(stats.skipped.isEmpty && stats.bytes == UInt64((size << 20) + 37), "Incomplete archive")
    }
}

func verify(_ repo: ProfileRepository, tabs: OpenTabs) throws -> UUID {
    let list = repo.list()
    try check(list.count == 1 && list.first?.name == "Upgrade", "Profile list changed")
    let id = list[0].id
    let config = try repo.loadConfiguration(id)
    try check(config.notes == notes && config.tags == tags && config.historyRetentionDays == 7, "Settings changed")
    try check(repo.openTabs(for: id)?.windows == tabs.windows, "Tab order, windows or selection changed")
    let bookmarks = try repo.bookmarkStore(for: id, key: repo.profileKey(for: id))
    try check(bookmarks.all().map(\.title) == ["Saved"], "Bookmark changed")
    try archive(repo, id: id, older: tabs.windows == saved.windows, create: false)
    return id
}

// Also try a real settings rewrite in the old version. Merely reopening a
// profile does not exercise a legacy encoder dropping unknown fields.
func localPreferences(_ operation: String) throws {
    let vault = try MasterVault.unlock(in: root, password: "fixture")
    let repo = try ProfileRepository.openedAtUnlock(vault: vault)
    let id = try verify(repo, tabs: current)
    #if CURRENT
    var warned = false
    var settings = try DeviceSettings.loadAtUnlock(from: vault) { warned = true }
    try check(!warned, "Could not protect the local settings")
    let name = String(repeating: "🌙Я", count: 40)
    var template = ProfileTemplate(name: name)
    template.search = .google
    if operation == "add-local" {
        try settings.saveTemplate(template)
        var tooLong = template
        tooLong.name += "x"
        var refused = false
        do { try settings.saveTemplate(tooLong) } catch { refused = true }
        try check(refused, "Accepted a name over 80 characters")
        var project = WorkspaceProject(name: "Local")
        project.add([.profile(id)])
        _ = try settings.saveProject(project)
        settings.setPinned(true, profiles: [id])
        try settings.save(to: vault)
        return
    }
    let templates = try settings.profileTemplates()
    let projects = try settings.projects()
    let intact = templates.count == 1 && templates.first?.name == name && templates.first?.search == .google
        && projects.count == 1 && projects.first?.entries.first?.id == .profile(id) && settings.pinnedProfiles == [id]
    try check(intact, "Local settings changed")
    if operation == "clear-local" {
        try settings.removeProject(projects[0])
        try settings.removeTemplate(templates[0].id)
        settings.setPinned(false, profiles: [id])
        try settings.save(to: vault)
    }
    #else
    if operation == "legacy-compatible" {
        var settings = try DeviceSettings.load(from: vault)
        settings.reopenAtUnlock = [id]
        try settings.save(to: vault)
        try check(try DeviceSettings.load(from: vault).reopenAtUnlock == [id], "Legacy settings still blocked")
        return
    }
    // Exercise the exact decoder and the fallback-to-defaults save path of
    // each released version. Both must refuse, with the file byte-identical.
    let url = root.appendingPathComponent("settings.bin")
    let before = try Data(contentsOf: url)
    func refused(_ body: () throws -> Void) throws {
        do { try body() }
        catch CoreError.newerFormat(let name, let found, let supported) {
            try check(name == "settings.bin" && found == 3 && supported == 2, "Wrong format refusal")
            return
        }
        try check(false, "Legacy client accepted extended settings")
    }
    try refused { _ = try DeviceSettings.load(from: vault) }
    try refused { try DeviceSettings(reopenAtUnlock: [id]).save(to: vault) }
    try check(try Data(contentsOf: url) == before, "Legacy client changed the protected file")
    #endif
}

switch CommandLine.arguments[1] {
case "add-local", "check-local", "clear-local", "legacy-refuse", "legacy-compatible":
    try localPreferences(CommandLine.arguments[1])
case "write":
    let repo = try ProfileRepository.openedAtUnlock(vault: MasterVault.create(in: root, password: "fixture", iterations: 1000))
    var config = ProfileConfiguration()
    config.notes = notes
    config.tags = tags
    config.historyRetentionDays = 7
    let id = try repo.create(name: "Upgrade", configuration: config).id
    _ = try repo.bookmarkStore(for: id, key: repo.profileKey(for: id)).add(title: "Saved", url: first)
    try archive(repo, id: id, older: true, create: true)
    try repo.saveOpenTabs(saved, for: id)
    try repo.createRestorePoint(for: id, name: "Legacy")
    try archive(repo, id: id, older: false, create: true)
    try repo.saveOpenTabs(current, for: id)
    _ = try verify(open(), tabs: current)
case "upgrade", "roundtrip":
    let repo = try open()
    let id = try verify(repo, tabs: current)
    let points = repo.restorePoints(for: id)
    try check(points.count == 1 && points.first?.name == "Legacy", "Missing old point")
    let undo = try repo.restore(points[0].id, for: id)
    #if CURRENT
    let modern = CommandLine.arguments[1] == "roundtrip"
    try check(points[0].hasChecksums == modern && undo.hasChecksums, "Unexpected checksum metadata")
    #endif
    _ = try verify(open(), tabs: saved)
    try repo.restore(undo.id, for: id)
    _ = try verify(open(), tabs: current)
case "reopen":
    let repo = try open()
    let id = try verify(repo, tabs: current)
    let points = repo.restorePoints(for: id)
    try check(points.count == 3 && points.filter { $0.kind == .beforeRestore }.count == 2, "Point list changed")
default:
    fatalError("Unknown fixture operation")
}

if size > 0 {
    var usage = rusage()
    try check(getrusage(RUSAGE_SELF, &usage) == 0, "Cannot measure fixture memory")
    print("ARCHIVE \(CommandLine.arguments[1]) payload_mib=\(size) tail_bytes=37 peak_rss_mib=\(usage.ru_maxrss / 1048576)")
}
