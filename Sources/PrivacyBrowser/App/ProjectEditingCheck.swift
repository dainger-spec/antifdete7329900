#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    static func checkProjectSelection(_ model: AppModel, repository: ProfileRepository, reopened: Bool) async throws {
        let names = ["North", "South"]
        if reopened {
            try require(model.projects.isEmpty && repository.list().map(\.name).sorted() == names,
                        "Removing the project changed its profiles or did not persist")
            return
        }
        let ids = try names.map { try model.createProfile(name: $0, configuration: ProfileConfiguration(matchProxyLocation: false)) }
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 1120, height: 760))
        defer { window.close() }
        try await settle()
        try click(window, .row(ids[0]), fraction: 0.48)
        try await settle()
        try require(find(.selected(ids[0]), in: window.contentView) != nil, "First row was not selected")
        // This offscreen window cannot receive a real hover to expose a second
        // checkbox. Invoke its toggle, then exercise the actual menu and dialogs.
        try invoke(.profileCheck(ids[1]), in: window)
        try await settle()
        try require(ids.allSatisfy { find(.selected($0), in: window.contentView) != nil }, "Missing multiple selection")
        try await chooseMenuItem(L("project.new"), at: .profileMenu, in: window, primary: true)
        guard let sheet = window.attachedSheet, let editor = sheet.attachedSheet else {
            throw Failure(reason: "No editor from selection")
        }
        try await type("Morning", into: .projectName, in: editor)
        try await snapshot(editor, "project-from-selection")
        try click(editor, .projectSave)
        try await settle()
        guard let project = model.projects.first, project.name == "Morning", project.entries.count == ids.count,
              Set(project.entries.map(\.id)) == Set(ids.map(WorkspaceProject.Target.profile)) else {
            throw Failure(reason: "Project lost the selected profiles")
        }
        try click(sheet, .projectDelete)
        try await settle()
        guard let cancel = sheet.attachedSheet else { throw Failure(reason: "No project removal confirmation") }
        try await snapshot(cancel, "project-remove")
        try escape(cancel)
        try await settle()
        try require(sheet.attachedSheet == nil && model.projects == [project], "Cancel removed the project")
        try click(sheet, .projectDelete)
        try await settle()
        guard let prompt = sheet.attachedSheet,
              let remove = descendants(prompt.contentView).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == L("common.delete") && $0.isEnabled }) else {
            throw Failure(reason: "Missing project removal action")
        }
        remove.performClick(nil)
        try await settle()
        try require(model.projects.isEmpty && Set(repository.list().map(\.id)) == Set(ids),
                    "Removal must keep both profile IDs")
    }

    static func checkProjectEditing(_ model: AppModel, repository: ProfileRepository, reopened: Bool) async throws {
        let note = (1...120).map { "Строка \($0) · Project 📝\n\n下一步\n" }.joined()
        let plain = ProfileConfiguration(matchProxyLocation: false)
        if !reopened {
            var draft = WorkspaceProject(name: "Studio")
            draft.symbol = "heart"
            draft.colorIndex = 2
            try model.saveProject(draft, replacing: nil)
        }
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 1040, height: 760))
        defer { window.close() }
        try await settle()
        try click(window, .projects)
        try await settle()
        guard let sheet = window.attachedSheet else { throw Failure(reason: "Missing project sheet") }
        func edit() async throws -> (NSWindow, NSTextView) {
            try click(sheet, .projectEdit)
            try await settle()
            guard let editor = sheet.attachedSheet,
                  let field = descendants(editor.contentView).compactMap({ $0 as? NSTextView })
                    .first(where: { !$0.isFieldEditor && $0.isEditable && !$0.visibleRect.isEmpty }),
                  editor.makeFirstResponder(field) else { throw Failure(reason: "Missing project note") }
            return (editor, field)
        }
        if !reopened {
            let (editor, field) = try await edit()
            field.insertText(note, replacementRange: field.selectedRange())
            try escape(editor)
            try await answer("editor.discard.keep", in: editor)
            try require(field.string == note && model.projects.first?.notes == "", "Keep Editing changed the saved note")
            try click(editor, .projectSave)
            try await settle()
            let (again, changed) = try await edit()
            try require(changed.string == note, "Reopened note lost lines")
            changed.insertText("discard", replacementRange: NSRange(location: 0, length: 0))
            try escape(again)
            try await answer("editor.discard.confirm", in: again)
            try require(sheet.attachedSheet == nil && model.projects.first?.notes == note, "Discard changed the project")
            return
        }
        guard let saved = model.projects.first, saved.name == "Studio", saved.symbol == "heart",
              saved.colorIndex == 2, saved.notes == note else { throw Failure(reason: "Project changed after restart") }
        let (editor, field) = try await edit()
        try require(field.string == note, "Restart changed the displayed note")
        try await snapshot(editor, "project-note")
        try escape(editor)
        try await settle()
        try escape(sheet)
        try await settle()

        // Model a saved reference whose original profile is already absent.
        // No deletion path belongs in a test embedded in the app.
        let ids = try (1...100).map { index in
            if index == 2 { return UUID() }
            return try repository.create(name: "Group \(index)", configuration: plain).id
        }
        model.refresh()
        var group = WorkspaceProject(name: "Group")
        group.add(ids.map(WorkspaceProject.Target.profile))
        group.entries[1].links = try WorkspaceProject.workLinks("https://example.invalid/original")
        try model.saveProject(group, replacing: nil)
        try repository.rename(ids[0], to: "Renamed")
        let replacement = try model.createProfile(name: "Group 2", configuration: plain)
        let available = Dictionary(uniqueKeysWithValues: model.profiles.map {
            (WorkspaceProject.Target.profile($0.id), WorkspaceProject.Availability.stopped)
        })
        guard let current = model.projects.last else { throw Failure(reason: "Missing group") }
        let plan = current.plan(available: available)
        try require(current == group && plan.count == 100 && plan[0].action == .start &&
                    plan[1].action == .unavailable && plan.dropFirst(2).allSatisfy { $0.action == .start } &&
                    !plan.contains { $0.entry.id == .profile(replacement) }, "Membership changed or link moved to namesake")
        model.projectRuns.last = current.id
        // Creating the first profiles changes the sidebar layout. Resolve the
        // button position only after SwiftUI applies the new rows and counts.
        try await settle()
        try require(window.attachedSheet == nil, "Previous project sheet still open")
        window.makeKeyAndOrderFront(nil)
        try click(window, .projects)
        try await settle()
        guard let reopenedSheet = window.attachedSheet, model.projectRuns.last == group.id else { throw Failure(reason: "Missing group sheet") }
        try await snapshot(reopenedSheet, "project-members")
    }
}
#endif
