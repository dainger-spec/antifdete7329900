#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    static func checkRename(_ model: AppModel, repository: ProfileRepository, reopened: Bool) async throws {
        if reopened {
            try require(model.pendingTagRename?.target == "Team", "Missing interrupted rename")
            let list = host(ProfileListView().environmentObject(model), size: CGSize(width: 980, height: 700))
            defer { list.close() }
            try await snapshot(list, "rename-paused")
            try click(list, .resumeRename)
            try await settle()
            try require(!model.deviceSettings.hasPendingTagRename, "Resume did not finish")
            try require(model.tagMembers("Team").count == 2 && model.tagMembers("Studio").isEmpty, "Wrong membership")
            try require(model.tagColors.color(of: "Team") == 4 && model.savedFilters.first?.tags == ["Team"], "Lost references")
            try require(try model.profileTemplates().first?.tags == ["Team"], "Lost template")
            await model.lock()
            return
        }
        let one = try model.createProfile(name: "Office", configuration: .init(tags: ["North","Keep"]))
        let two = try model.createProfile(name: "Shop", configuration: .init(tags: ["North"]))
        let other = try model.createProfile(name: "Separate", configuration: .init(tags: ["South"]))
        model.setTagColor(4, for: "North")
        var rule = SavedProfileFilter()
        rule.name = "Selected"
        rule.tags = ["North"]
        try model.saveFilter(rule)
        var template = ProfileTemplate(name: "Work")
        template.tags = ["North"]
        try model.saveTemplate(template)
        let list = host(ProfileListView().environmentObject(model), size: CGSize(width: 980, height: 700))
        defer { list.close() }
        try await settle()
        // The tag can be below the scroll viewport, behind the fixed lock button.
        guard let label = find(.filter(.tag("North")), in: list.contentView) else { throw Failure(reason: "Missing source") }
        label.scrollToVisible(label.bounds)
        try await settle()
        try click(list, .filter(.tag("North")))
        try await settle()
        try await snapshot(list, "rename-source")
        try require(model.canChangeTags && model.tagMembers("North") == [one,two], "Source unavailable after selecting, phase \(model.phase)")
        try require(find(.row(one), in: list.contentView) != nil && find(.row(other), in: list.contentView) == nil, "Source selection failed")
        try await chooseMenuItem(L("tags.rename.menu"), at: .filter(.tag("North")), in: list)
        guard let sheet = list.attachedSheet else { throw Failure(reason: "Tag menu did not open the rename sheet") }
        try require(model.canChangeTags, "Locked after showing sheet")
        try await type("South", into: .renameName, in: sheet)
        try require(model.canChangeTags, "Locked during typing")
        try click(sheet, .renameTag)
        try await snapshot(sheet, "rename-conflict")
        try require(find(.renameProblem, in: sheet.contentView) != nil && model.tagMembers("North") == [one,two] &&
                    !model.deviceSettings.hasPendingTagRename, "Expected a collision warning and unchanged profiles")
        try await type("Studio", into: .renameName, in: sheet)
        try click(sheet, .renameTag)
        try await settle()
        try require(try repository.loadConfiguration(one).tags == ["Studio","Keep"], "Order changed")
        try require(model.savedFilters.first?.tags == ["Studio"] && model.tagColors.color(of: "Studio") == 4, "Lost filter or colour")
        try require(find(.row(one), in: list.contentView) != nil && find(.row(other), in: list.contentView) == nil,
                    "Active tag did not follow rename")
        try require(list.attachedSheet == nil, "Rename sheet stayed open after success")
        print("TAG MENU PASS rename, name conflict, order, color, collection and active group")
        try await snapshot(list, "rename-finished")
        try model.beginTagRename("Studio", to: "Team", expected: [one,two])
        model.stopTags()
        try require(model.pendingTagRename != nil, "Stop forgot rename")
        await model.lock()
    }

    /// Exercise the in-process item provider and both real sheet buttons without
    /// moving the person's pointer. Physical drag tracking still needs a manual pass.
    static func checkTags(_ model: AppModel, repository: ProfileRepository) async throws {
        func make(_ name: String, _ tags: [String]) throws -> UUID {
            try model.createProfile(name: name, configuration: ProfileConfiguration(tags: tags))
        }
        let a = try make("Studio", ["North", "Keep"])
        let b = try make("Office", ["north", "South"])
        let full = (1...20).map { "T\($0)" }
        let c = try make("Archive", full)
        let drag = ProfileTagDrag()
        let window = host(ProfileListView(tagDrag: drag).environmentObject(model), size: CGSize(width: 1000, height: 760))
        defer { window.close() }
        try await settle()
        let source = find(.filter(.tag("North")), in: window.contentView) == nil ? "north" : "North"
        func chooseSource() async throws {
            guard let label = find(.filter(.tag(source)), in: window.contentView) else {
                throw Failure(reason: "Missing source tag")
            }
            label.scrollToVisible(label.bounds.insetBy(dx: 0, dy: -42))
            try await settle()
            try require(!label.visibleRect.isEmpty, "The source tag is outside the sidebar")
            try click(window, .filter(.tag(source)))
        }
        try await chooseSource()
        try await settle()
        try await snapshot(window, "tag-source")
        try require(find(.row(a), in: window.contentView) != nil && find(.row(c), in: window.contentView) == nil,
                    "Source tag did not filter rows")
        // Right-clicking a destination must keep the source selection. Cancelling
        // the offer must leave even a profile already in both groups unchanged.
        try click(window, .row(a), fraction: 0.48)
        try await settle()
        try invoke(.profileCheck(b), in: window)
        try await settle()
        guard let target = find(.filter(.tag("South")), in: window.contentView) else {
            throw Failure(reason: "Missing destination tag")
        }
        target.scrollToVisible(target.bounds.insetBy(dx: 0, dy: -42))
        try await settle()
        try await chooseMenuItem(L("tags.drop.selected"), at: .filter(.tag("South")), in: window)
        guard let offer = window.attachedSheet, let proposal = drag.proposal,
              Set(proposal.ids) == Set([a,b]), proposal.source == source, proposal.target == "South",
              find(.moveTags, in: offer.contentView) != nil, find(.addTags, in: offer.contentView) != nil else {
            throw Failure(reason: "Destination menu lost the selection or the current group")
        }
        try await snapshot(offer, "tag-menu")
        try escape(offer)
        try await settle()
        try require(window.attachedSheet == nil && drag.proposal == nil, "Cancelled offer remained open")
        try require(try repository.loadConfiguration(a).tags == ["North","Keep"], "Cancel changed the source")
        try require(try repository.loadConfiguration(b).tags == ["north","South"], "Cancel changed the shared profile")
        print("TAG MENU PASS selected members, add and move options, cancellation")
        let stale = drag.begin(row: c, selected: [a,b], source: nil)
        let item = drag.begin(row: a, selected: [a,b], source: "North")
        try require(!drag.receive([NSItemProvider(object: "unrelated" as NSString)], target: "South"), "Accepted text")
        try require(drag.receive([stale], target: "South"), "Missing test provider")
        try await settle()
        try require(drag.proposal == nil, "Accepted an old drag")
        try require(drag.receive([item], target: "South"), "Drop rejected")
        try await settle()
        guard let sheet = window.attachedSheet else { throw Failure(reason: "No transfer sheet") }
        try await snapshot(sheet, "tag-move")
        try click(sheet, .moveTags)
        // The repository can finish while SwiftUI is still removing both rows.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        func transferVisible() -> Bool {
            model.tagProgress == nil && window.attachedSheet == nil &&
                find(.resetEmptyTag, in: window.contentView)?.visibleRect.isEmpty == false &&
                find(.row(a), in: window.contentView) == nil &&
                find(.row(b), in: window.contentView) == nil
        }
        while !transferVisible() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try require(transferVisible(), "Source group did not become empty after moving both profiles")
        try await snapshot(window, "tag-moved")
        try require(try repository.loadConfiguration(a).tags == ["Keep","South"], "Lost another tag")
        try require(try repository.loadConfiguration(b).tags == ["South"], "Duplicated destination")
        try require(!drag.receive([item], target: "South"), "Replayed a used drag")
        try click(window, .resetEmptyTag, fraction: 0.85)
        try await settle()
        try require(find(.row(c), in: window.contentView) != nil, "Inspector covered the reset button")
        try click(window, .undoTags)
        try await settle()
        try await chooseSource()
        try await settle()
        try require(try repository.loadConfiguration(a).tags == ["North","Keep"], "Undo lost order")
        try require(try repository.loadConfiguration(b).tags == ["north","South"], "Undo lost case or existing destination")
        try require(find(.row(a), in: window.contentView) != nil, "Undo failed to restore membership")
        let one = drag.begin(row: a, selected: [b], source: "North")
        try require(drag.receive([one], target: "South"), "Single drop rejected")
        try await settle()
        guard let add = window.attachedSheet else { throw Failure(reason: "Missing Add") }
        try click(add, .addTags)
        try await settle()
        try require(model.tagBatch?.ids == [a], "Included unselected or hidden profiles")
        try require(try repository.loadConfiguration(a).tags == ["North","Keep","South"], "Add lost source")

        model.changeTags(of: [a,c], adding: ["Extra"], removing: [])
        model.stopTags()
        try await settle()
        try require(model.tagBatch?.outstanding == [a,c], "Stop did not cancel waiting edits")
        try click(window, .retryTags)
        try await snapshot(window, "tag-retry")
        try require(model.tagBatch?.outstanding == [c], "Did not isolate full profile")
        repository.changeTags(of: [c], adding: [], removing: ["T1"])
        repository.changeTags(of: [a], adding: ["Later"], removing: ["Extra"])
        try click(window, .retryTags)
        try await settle()
        try require(model.tagBatch?.outstanding.isEmpty == true, "Retry did not finish")
        try require(try repository.loadConfiguration(c).tags.contains("Extra"), "Retry skipped repaired profile")
        try require(!(try repository.loadConfiguration(a)).tags.contains("Extra"), "Retried a successful row")
        try click(window, .undoTags)
        try await settle()
        try require(model.tagBatch?.issues[a] == .edited, "Undo missed a later edit")
        try require(try repository.loadConfiguration(a).tags.contains("Later"), "Overwrote newer tags")
        try require(try repository.loadConfiguration(c).tags == Array(full.dropFirst()), "Wrong undo baseline")
        await model.lock()
        try require(model.tagBatch == nil && model.tagProgress == nil, "Lock kept the receipt")
    }
}
#endif
