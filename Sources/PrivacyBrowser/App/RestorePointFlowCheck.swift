#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    private struct PointLimitHost: View {
        let profile: ProfileSummary
        @State private var presented = true
        var body: some View {
            Theme.backdrop.sheet(isPresented: $presented) { RestorePointsView(profile: profile) }
        }
    }

    static func pointTabs(_ name: String) -> OpenTabs {
        let urls = ["first", name].map { URL(string: "https://example.invalid/" + $0)! }
        return OpenTabs(windows: [.init(tabs: urls, selected: name == "old" ? 0 : 1)])
    }

    /// Exercise the last free slot, including a restore initiated below the fold.
    /// The account fixture also exchanges a newer note while the sheet stays open.
    static func checkPointLimit(_ model: AppModel, repository: ProfileRepository, id: UUID,
                                afterRestore: () async throws -> Void = {}) async throws {
        try require(model.restorePoints(for: id).isEmpty, "Expected a fresh restore list")
        let limit = ProfileRepository.maximumRestorePoints
        let start = Date().addingTimeInterval(-3600)
        try repository.saveOpenTabs(pointTabs("old"), for: id)
        let oldest = try repository.createRestorePoint(for: id, name: "Original", at: start)
        try repository.saveOpenTabs(pointTabs("new"), for: id)
        for n in 1..<(limit - 1) {
            try repository.createRestorePoint(for: id, name: "Test \(n)", at: start.addingTimeInterval(Double(n)))
        }
        let initial = model.restorePoints(for: id)
        guard initial.count == limit - 1, let spare = initial.first else { throw Failure(reason: "Missing points") }
        let window = host(PointLimitHost(profile: try repository.summary(for: id)).environmentObject(model),
                          size: CGSize(width: 950, height: 700))
        defer { window.close() }
        try await settle()
        guard let sheet = window.attachedSheet else { throw Failure(reason: "No point list") }

        func reveal(_ key: Key) async throws {
            guard let control = find(key, in: sheet.contentView) else { throw Failure(reason: "Missing \(key)") }
            control.scrollToVisible(control.bounds.insetBy(dx: 0, dy: -15))
            try await settle()
        }
        func decide(_ key: Key, title: String?, expected: [String], image: String? = nil) async throws {
            try await reveal(key)
            try click(sheet, key)
            try await settle()
            guard let dialog = sheet.attachedSheet else { throw Failure(reason: "No confirmation for \(key)") }
            let views = descendants(dialog.contentView)
            let text = views.compactMap { ($0 as? NSTextField)?.stringValue ?? ($0 as? NSTextView)?.string }.joined(separator: " ")
            for value in expected { try require(text.contains(value), "Missing confirmation detail \(value)") }
            if let image { try await snapshot(dialog, image) }
            let buttons = views.compactMap { $0 as? NSButton }.filter { !$0.isHidden && $0.isEnabled }
            let choices = buttons.filter { button in title.map { button.title == $0 } ?? (button.keyEquivalent == "\u{1b}") }
            try require(choices.count == 1, "Missing confirmation choice")
            choices[0].performClick(nil)
            try await settle()
            try require(sheet.attachedSheet == nil, "Confirmation did not close")
        }
        func verify(_ name: String, ids: Set<UUID>) throws {
            try require(try repository.openTabs(for: id)?.windows == pointTabs(name).windows, "Wrong tabs or selection")
            try require(Set(model.restorePoints(for: id).map(\.id)) == ids, "Unexpected deletion or replacement")
        }
        let originalIDs = Set(initial.map(\.id))
        try await snapshot(sheet, "points-last-slot")
        let warning = [oldest.name, L("restorePoints.lastRestore")]
        try await decide(.restore(oldest.id), title: nil, expected: warning, image: "points-last-confirm")
        try verify("new", ids: originalIDs)
        try await decide(.restore(oldest.id), title: L("restorePoints.restore.confirm"), expected: warning)
        guard let previous = model.restorePoints(for: id).first(where: { $0.kind == .beforeRestore }) else {
            throw Failure(reason: "No copy for undo")
        }
        let fullIDs = originalIDs.union([previous.id])
        try verify("old", ids: fullIDs)
        try await snapshot(sheet, "points-full")
        for key in [Key.restoreDone, .returnPrevious(previous.id), .previousPoint(previous.id)] {
            try require(find(key, in: sheet.contentView)?.visibleRect.isEmpty == false, "Hidden feedback \(key)")
        }
        try click(sheet, .returnPrevious(previous.id))
        try await settle()
        try require(sheet.attachedSheet == nil, "Undo offered without space for its own backup")
        guard case .failed(let text) = await model.restore(id, to: previous),
              text == String(format: L("restorePoints.error.full"), limit) else {
            throw Failure(reason: "Store did not refuse a restore at capacity")
        }
        try await afterRestore()
        try verify("old", ids: fullIDs)
        try await decide(.removePoint(previous.id), title: nil,
                         expected: [L("restorePoints.remove.previous"), L("restorePoints.contents.tabs")],
                         image: "points-keep-undo")
        try verify("old", ids: fullIDs)
        try await decide(.removePoint(spare.id), title: L("restorePoints.remove.confirm"), expected: [spare.name])
        let kept = fullIDs.subtracting([spare.id])
        try verify("old", ids: kept)
        try await snapshot(sheet, "points-can-undo")
        try await decide(.returnPrevious(previous.id), title: L("restorePoints.restore.confirm"),
                         expected: [L("restorePoints.lastRestore")])
        let added = Set(model.restorePoints(for: id).map(\.id)).subtracting(kept)
        guard added.count == 1, let reverse = added.first else { throw Failure(reason: "No reverse point") }
        try verify("new", ids: kept.union(added))
        try require(find(.previousPoint(reverse), in: sheet.contentView) != nil &&
                    find(.previousPoint(previous.id), in: sheet.contentView) == nil, "Wrong point marked for undo")
        try await snapshot(sheet, "points-returned")
        try click(sheet, .closePoints)
        try await settle()
        print("POINTS last slot, cancel, full refusal, explicit removal and return passed")
    }

    /// Use the actual inspector, point list and native confirmation. All interaction
    /// stays in the dedicated settings fixture. No real profile or account is opened.
    static func checkRestorePoints(_ model: AppModel, repository: ProfileRepository) async throws {
        let id = try model.createProfile(name: "Restore fixture", configuration: ProfileConfiguration(matchProxyLocation: false))
        try repository.saveOpenTabs(pointTabs("old"), for: id)
        let problem = await model.createRestorePoint(id, name: "Alpha")
        guard problem == nil, let point = model.restorePoints(for: id).first else {
            throw Failure(reason: problem ?? "Missing point")
        }
        try repository.saveOpenTabs(pointTabs("new"), for: id)
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        UserDefaults.standard.set(true, forKey: "profiles.inspector")
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 1170, height: 850))
        defer { window.orderOut(nil) }
        try await settle()
        if find(.selected(id), in: window.contentView) == nil {
            try click(window, .row(id), fraction: 0.48)
            try await settle()
        }
        try await snapshot(window, "restore-inspector")
        try require(find(.selected(id), in: window.contentView) != nil, "No selection")
        guard let link = find(.points(id), in: window.contentView) else { throw Failure(reason: "No inspector link") }
        link.scrollToVisible(link.bounds)
        try await settle()
        try click(window, .points(id))
        try await settle()
        guard var sheet = window.attachedSheet else { throw Failure(reason: "Missing restore sheet") }

        func decide(_ target: RestorePoint, confirm: Bool, shortcut: Bool = false, capture: Bool = false) async throws {
            try click(sheet, shortcut ? .returnPrevious(target.id) : .restore(target.id))
            try await settle()
            guard let dialog = sheet.attachedSheet else { throw Failure(reason: "No confirmation dialog") }
            let views = descendants(dialog.contentView)
            let text = views.compactMap { ($0 as? NSTextField)?.stringValue ?? ($0 as? NSTextView)?.string }.joined(separator: " ")
            let title = shortcut ? L("restorePoints.previous") : (target.kind == .beforeRestore ? L("restorePoints.beforeRestore") : target.name)
            for expected in [title, L("restorePoints.contents.tabs"), L("restorePoints.check"), L("restorePoints.restore.message"), L("restorePoints.undo")] {
                try require(text.contains(expected), "Confirmation omitted \(expected). Found \(text)")
            }
            if capture { try await snapshot(dialog, "restore-confirm") }
            let buttons = views.compactMap { $0 as? NSButton }.filter { !$0.isHidden && $0.isEnabled }
            let matches = buttons.filter { confirm ? $0.title == L("restorePoints.restore.confirm") : $0.keyEquivalent == "\u{1b}" }
            guard matches.count == 1 else { throw Failure(reason: "Unexpected confirmation buttons \(buttons.map(\.title))") }
            matches[0].performClick(nil)
            try await settle()
            try require(sheet.attachedSheet == nil, "Confirmation stayed open")
        }

        func check(_ name: String, count: Int) throws {
            try require(try repository.openTabs(for: id)?.windows == pointTabs(name).windows, "Unexpected tabs after \(name)")
            try require(model.restorePoints(for: id).count == count, "Wrong point count")
        }
        try await decide(point, confirm: false, capture: true)
        try check("new", count: 1)
        print("POINTS cancel kept current tabs")
        let file = repository.directory(for: id).appendingPathComponent("restore-points")
            .appendingPathComponent(point.id.uuidString).appendingPathComponent("tabs.bin")
        let saved = try Data(contentsOf: file)
        var changed = saved
        changed[changed.startIndex] ^= 1
        try changed.write(to: file, options: .atomic)
        try await decide(point, confirm: true)
        try check("new", count: 1)
        try require(find(.restoreError(L("restorePoints.error.damaged")), in: sheet.contentView) != nil, "Missing integrity warning")
        try await snapshot(sheet, "restore-damaged")
        print("POINTS rejected a changed byte without replacing live tabs")
        try saved.write(to: file, options: .atomic)
        try await decide(point, confirm: true)
        try check("old", count: 2)
        try require(find(.restoreDone, in: sheet.contentView) != nil, "Missing success message")
        guard let undo = model.restorePoints(for: id).first(where: { $0.kind == .beforeRestore }) else {
            throw Failure(reason: "Missing undo point")
        }
        try await snapshot(sheet, "restore-done")
        try await decide(undo, confirm: false, shortcut: true)
        try check("old", count: 2)
        try await decide(undo, confirm: true, shortcut: true)
        try check("new", count: 3)
        guard let latest = model.restorePoints(for: id).first(where: { $0.kind == .beforeRestore && $0.id != undo.id }) else {
            throw Failure(reason: "Missing reverse point")
        }
        try require(find(.returnPrevious(latest.id), in: sheet.contentView) != nil, "Shortcut kept the older target")
        try require(find(.restoreDone, in: sheet.contentView) != nil, "Missing undo message")
        try await snapshot(sheet, "restore-undone")
        try await decide(latest, confirm: true, shortcut: true)
        try check("old", count: 4)
        guard let last = model.restorePoints(for: id).first(where: {
            $0.kind == .beforeRestore && $0.id != undo.id && $0.id != latest.id
        }) else { throw Failure(reason: "Missing latest automatic point") }
        try click(sheet, .closePoints)
        try await settle()
        try require(window.attachedSheet == nil, "Restore list stayed open")
        try click(window, .points(id))
        try await settle()
        guard let reopened = window.attachedSheet else { throw Failure(reason: "Could not reopen restore list") }
        sheet = reopened
        try require(find(.returnPrevious(last.id), in: sheet.contentView) == nil, "Stale shortcut after reopening")
        try await decide(last, confirm: true)
        try check("new", count: 5)
        print("POINTS restored, cancelled undo, reversed twice and restored from the reopened list")
    }
}
#endif
