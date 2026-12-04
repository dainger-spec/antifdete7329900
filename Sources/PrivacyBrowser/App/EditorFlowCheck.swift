#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    private struct Presenter: View {
        let target: ProfileEditorView.Target
        @State private var open = false
        var body: some View {
            Color.clear.onAppear { open = true }.sheet(isPresented: $open) {
                ProfileEditorView(target: target) { _, _ in }
            }
        }
    }

    static func press(_ key: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)
            else { throw Failure(reason: "Cannot create key event") }
            NSApp.sendEvent(event)
        }
    }

    static func openEditor(_ target: ProfileEditorView.Target, model: AppModel) async throws -> (NSWindow, NSWindow, NSTextView) {
        let window = host(Presenter(target: target).environmentObject(model), size: CGSize(width: 920, height: 760))
        try await settle()
        guard let sheet = window.attachedSheet else { throw Failure(reason: "No editor sheet") }
        let editors = descendants(sheet.contentView).compactMap { $0 as? NSTextView }
            .filter { !$0.isFieldEditor && $0.isEditable && !$0.visibleRect.isEmpty }
        guard editors.count == 1, let note = editors.first, sheet.makeFirstResponder(note) else {
            throw Failure(reason: "Cannot identify and focus the visible note")
        }
        return (window, sheet, note)
    }

    static func escape(_ window: NSWindow) throws {
        try press("\u{1b}", code: 53, in: window)
    }

    static func answer(_ key: String, in sheet: NSWindow, capture: Bool = false) async throws {
        try await settle()
        guard let prompt = sheet.attachedSheet else { throw Failure(reason: "No confirmation before \(key)") }
        let buttons = descendants(prompt.contentView).compactMap { $0 as? NSButton }
        for name in ["common.save", "editor.discard.confirm", "editor.discard.keep"] {
            try require(buttons.contains { $0.title == L(name) && $0.isEnabled }, "Missing \(name)")
        }
        if capture { try await snapshot(prompt, "prompt") }
        guard let action = buttons.first(where: { $0.title == L(key) }) else { throw Failure(reason: "No \(key)") }
        action.performClick(nil)
        try await settle()
    }

    static func checkEditor(_ model: AppModel, repository: ProfileRepository) async throws {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        let id = try model.createProfile(name: "Notebook", configuration: ProfileConfiguration(matchProxyLocation: false))
        let target = ProfileEditorView.Target.existing(try repository.summary(for: id))
        do {
            let (window, sheet, note) = try await openEditor(target, model: model)
            defer { window.close() }
            note.insertText("Unsaved", replacementRange: note.selectedRange())
            try press("f", code: 3, modifiers: .command, in: sheet)
            try await settle()
            guard let search = sheet.attachedSheet else { throw Failure(reason: "Command-F did not open field search") }
            try await type("zzzzzzzzzz", into: .paletteSearch, in: search)
            try press("\r", code: 36, in: search)
            try await settle()
            try require(sheet.attachedSheet === search, "Empty results submitted the editor")
            try escape(search)
            try await settle()
            try require(window.attachedSheet === sheet && sheet.attachedSheet == nil && note.string == "Unsaved",
                        "Escape dismissed the draft or changed the note")
            try click(sheet, .findField)
            try await settle()
            guard let again = sheet.attachedSheet else { throw Failure(reason: "Sidebar search did not open") }
            let ru = ProcessInfo.processInfo.environment["PRIVACYBROWSER_LANG"] == "ru"
            try await type(ru ? "срок хранения" : "retention", into: .paletteSearch, in: again)
            try require(find(.paletteRow("editor.history.keep"), in: again.contentView)?.visibleRect.isEmpty == false &&
                        find(.paletteRow("editor.name"), in: again.contentView) == nil, "Stale rows after search")
            try await snapshot(again, "find")
            try press("\r", code: 36, in: again)
            try await settle()
            guard let marker = find(.foundField("editor.history.keep"), in: sheet.contentView),
                  !marker.visibleRect.isEmpty else { throw Failure(reason: "Search did not reveal the history option") }
            try await snapshot(sheet, "found")
            try require(window.attachedSheet === sheet && sheet.attachedSheet == nil && note.string == "Unsaved",
                        "Search changed the draft")
            try escape(sheet)
            try await answer("editor.discard.confirm", in: sheet)
            try require(try repository.loadConfiguration(id).notes.isEmpty, "Field search committed a draft")
            print("EDITOR Command-F, empty result, Escape, synonym and scroll passed")
        }
        let expected = "Я\n\n中文 · Последняя строка 📝\n"
        do {
            let (window, sheet, note) = try await openEditor(target, model: model)
            defer { window.close() }
            // No run-loop turn between the first edit and Escape.
            note.insertText("Я", replacementRange: note.selectedRange())
            try escape(sheet)
            try await answer("editor.discard.keep", in: sheet, capture: true)
            try require(window.attachedSheet === sheet && note.string == "Я", "Keep Editing lost the edit")
            let original = try repository.loadConfiguration(id)
            try require(original.notes.isEmpty, "Keep Editing saved prematurely")
            repository.changeTags(of: [id], adding: ["Later"], removing: [])
            try require(sheet.makeFirstResponder(note), "Lost the note")
            note.setSelectedRange(NSRange(location: 1, length: 0))
            try press("\r", code: 36, in: sheet)
            try press("\r", code: 36, in: sheet)
            // Exercise NSTextInputClient composition without changing the Mac's input source.
            note.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0),
                               replacementRange: note.selectedRange())
            try require(note.hasMarkedText(), "Missing in-progress composition")
            note.insertText("中文", replacementRange: note.markedRange())
            try require(!note.hasMarkedText(), "Composition did not finish")
            note.insertText(" · Последняя строка 📝\n", replacementRange: note.selectedRange())
            try escape(sheet)
            try await answer("common.save", in: sheet)
            try require(window.attachedSheet == nil, "Save left the sheet open")
            let stored = try repository.loadConfiguration(id)
            try require(stored.notes == expected, "Save lost paragraph breaks or the final edit")
            try require(stored.tags == ["Later"], "Saving a note replaced newer tags")
            print("EDITOR immediate Escape, keep editing, newer tags and save passed")
        }
        do {
            let (window, sheet, note) = try await openEditor(target, model: model)
            defer { window.close() }
            try require(note.string == expected, "Reopened editor lost the note")
            try await snapshot(sheet, "reopened-note")
            note.insertText("Discard me", replacementRange: note.selectedRange())
            try click(sheet, .cancelEditor)
            try await answer("editor.discard.confirm", in: sheet)
            let stored = try repository.loadConfiguration(id)
            try require(window.attachedSheet == nil && stored.notes == expected, "Discard changed the stored note")
            print("EDITOR reopen, Cancel and discard passed")
        }
        do {
            let (window, sheet, note) = try await openEditor(target, model: model)
            defer { window.close() }
            note.insertText("Keep this note", replacementRange: NSRange(location: 0, length: note.string.utf16.count))
            try await type("Draft", into: .editorTags, in: sheet)
            repository.changeTags(of: [id], adding: ["Current"], removing: [])
            try click(sheet, .saveEditor)
            try await settle()
            guard let prompt = sheet.attachedSheet else { throw Failure(reason: "Missing tag conflict") }
            try await snapshot(prompt, "tag-conflict")
            try escape(prompt)
            try await settle()
            try require(try repository.loadConfiguration(id).notes == expected, "Cancel wrote other edits")
            try click(sheet, .saveEditor)
            try await settle()
            guard let again = sheet.attachedSheet else { throw Failure(reason: "Cancel lost the draft") }
            try click(again, .keepDraftTags)
            try await settle()
            repository.changeTags(of: [id], adding: ["Another"], removing: [])
            try click(sheet, .saveEditor)
            try await settle()
            guard let newer = sheet.attachedSheet else { throw Failure(reason: "Later changes were not rechecked") }
            try click(newer, .keepCurrentTags)
            try await settle()
            try click(sheet, .saveEditor)
            try await settle()
            let saved = try repository.loadConfiguration(id)
            try require(saved.tags == ["Later","Current","Another"] && saved.notes == "Keep this note",
                        "Resolving tags lost the current list or draft note")
        }
        do {
            let (window, sheet, _) = try await openEditor(target, model: model)
            defer { window.close() }
            try await type("Pending", into: .editorTags, in: sheet)
            repository.changeTags(of: [id], adding: ["Elsewhere"], removing: [])
            try click(sheet, .saveEditor)
            try await settle()
            guard let prompt = sheet.attachedSheet else { throw Failure(reason: "Pending tag not included") }
            try click(prompt, .keepDraftTags)
            try await settle()
            try click(sheet, .saveEditor)
            try await settle()
            try require(try repository.loadConfiguration(id).tags == ["Later","Current","Another","Pending"],
                        "Saving without Return lost the draft tag")
            print("EDITOR conflicting tags, cancel, both choices and later edits passed")
        }
        do {
            let (window, sheet, _) = try await openEditor(target, model: model)
            defer { window.close() }
            try escape(sheet)
            try await settle()
            try require(window.attachedSheet == nil, "Unchanged editor should close without a prompt")
        }
        do {
            let (window, sheet, note) = try await openEditor(.new, model: model)
            defer { window.close() }
            note.insertText("New", replacementRange: note.selectedRange())
            try click(sheet, .searchEngine)
            try await settle()
            try require(find(.openChoice, in: sheet.contentView) != nil, "The search menu did not open")
            try await snapshot(sheet, "choice")
            try escape(sheet)
            try await settle()
            try require(window.attachedSheet === sheet && sheet.attachedSheet == nil, "Escape dismissed the form with a menu open")
            try require(find(.openChoice, in: sheet.contentView) == nil, "Escape left the menu open")
            try require(sheet.makeFirstResponder(note), "Lost new note")
            try escape(sheet)
            try await answer("editor.discard.confirm", in: sheet)
            try require(window.attachedSheet == nil && repository.list().count == 1, "Discard created a profile")
            print("EDITOR unchanged, menu Escape and new draft passed")
        }
    }
}

extension SettingsFlowCheck {
    static func type(_ text: String, into key: Key, in window: NSWindow) async throws {
        try click(window, key)
        try await settle()
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else {
            throw Failure(reason: "No field editor at \(key)")
        }
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await settle()
    }

    private static func wait(_ reason: String, until ready: () -> Bool) async throws {
        for _ in 0..<150 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure(reason: reason)
    }

    static func checkCreation(_ model: AppModel, repository: ProfileRepository) async throws {
        guard let port = UInt16(ProcessInfo.processInfo.environment["LUMEN_TEST_PORT"] ?? ""), port > 0,
              let manager = model.manager else { throw Failure(reason: "Missing loopback fixture") }
        let base = "http://127.0.0.1:\(port)/"
        let safari = ProcessInfo.processInfo.environment["PB_SAFARI_CHROME"] == "1"
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        let compact = ProcessInfo.processInfo.environment["PRIVACYBROWSER_LANG"] == "ru"
        UserDefaults.standard.set(true, forKey: "profiles.inspector")
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: compact ? 1170 : 1460, height: 720))
        defer { window.close() }
        let originalGate = manager.launchGate
        defer { manager.launchGate = originalGate }
        var attempts: [UUID] = []
        var refuse = false
        manager.launchGate = { id in
            attempts.append(id)
            if let denial = originalGate?(id) { return denial }
            guard let address = try? repository.loadConfiguration(id).startURL?.absoluteString,
                  [base + "retry", base + "direct"].contains(address) else {
                return Failure(reason: "Unexpected start address")
            }
            return refuse ? DraftProblem("Fixture launch declined") : nil
        }
        func newSheet() async throws -> NSWindow {
            model.newProfileRequest = true
            try await wait("New Profile did not open") { window.attachedSheet != nil }
            try await settle()
            guard let sheet = window.attachedSheet else { throw Failure(reason: "Editor disappeared") }
            return sheet
        }
        func checkLaunch(_ id: UUID, count: Int) async throws {
            try await wait("Profile did not start: \(model.errorMessage ?? "")") { model.isRunning(id) }
            guard await manager.waitForWindow(id, seconds: 20) else { throw Failure(reason: "No profile window") }
            let address = try repository.loadConfiguration(id).startURL?.absoluteString
            let oldObserver = manager.onWindowLook
            defer { manager.onWindowLook = oldObserver }
            var loaded = false
            manager.onWindowLook = { profile, look in
                if profile == id && look.found && look.hostsSafariChrome == safari &&
                    look.detail == address && look.windowTitle == "Local profile check" {
                    loaded = true
                }
            }
            for _ in 0..<60 {
                guard manager.lookAtWindow(id, .tabLayout(select: nil, close: false)) else { break }
                try await Task.sleep(for: .milliseconds(150))
                if loaded { break }
            }
            try require(loaded, "The requested page did not appear in the new window")
            func observeFocus(minimize: Bool) async throws -> String {
                var result: String?
                manager.onWindowLook = { profile, look in
                    if profile == id && look.found { result = look.detail }
                }
                for _ in 0..<25 {
                    guard manager.lookAtWindow(id, .checkFocus(minimize: minimize)) else { break }
                    try await Task.sleep(for: .milliseconds(180))
                    if let result { return result }
                }
                throw Failure(reason: "Expected one profile window, minimized = \(minimize)")
            }
            let originalWindow = try await observeFocus(minimize: true)
            window.makeKeyAndOrderFront(nil)
            try await settle()
            manager.showRunningProfile(id)
            let focusedWindow = try await observeFocus(minimize: false)
            try require(originalWindow == focusedWindow, "Focus replaced the profile window")
            print("CREATE restored the same minimized window")
            try require(attempts.count == count && attempts.last == id, "Wrong profile or duplicate launch")
            print("CREATE verified page in \(safari ? "Safari" : "Lumen")")
            await model.stop(id)
            try require(!model.isRunning(id), "Profile did not stop")
        }
        try await settle()
        try click(window, .firstProfile)
        try await settle()
        guard let direct = window.attachedSheet else { throw Failure(reason: "Empty list did not open the editor") }
        try await snapshot(direct, "create")
        try await type(base + "direct", into: .startAddress, in: direct)
        try click(direct, .createAndLaunch)
        try await wait("First launch was never attempted") { !attempts.isEmpty }
        try require(repository.list().count == 1, "Expected one first profile")
        try await checkLaunch(attempts[0], count: 1)
        print("CREATE first profile displayed the requested page")
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        attempts.removeAll()
        refuse = true
        for number in 1...23 {
            try repository.create(name: "Notebook \(number)", configuration: ProfileConfiguration(matchProxyLocation: false))
        }
        model.refresh()
        let ordinary = try await newSheet()
        try press("\r", code: 36, in: ordinary)
        try await settle()
        try require(window.attachedSheet == nil && repository.list().count == 25 && attempts.isEmpty,
                    "Return must only create a stopped profile")
        print("CREATE Return passed")

        try click(window, .filter(.running))
        try await settle()
        try await type("absent-name", into: .search, in: window)
        let rejected = try await newSheet()
        try await type("file:///invalid", into: .startAddress, in: rejected)
        try click(rejected, .createAndLaunch)
        try await settle()
        try require(window.attachedSheet === rejected && repository.list().count == 25 && attempts.isEmpty,
                    "Invalid draft created or launched a profile")
        try await snapshot(rejected, "invalid")
        try await type(base + "retry", into: .startAddress, in: rejected)
        try click(rejected, .createAndLaunch)
        try click(rejected, .createAndLaunch)
        try await wait("Launch was never attempted") { !attempts.isEmpty }
        try await settle()
        let id = attempts[0]
        try require(window.attachedSheet == nil && repository.list().count == 26 && attempts == [id],
                    "Double click saved or launched more than once")
        try require(!model.isRunning(id) && model.errorMessage?.contains("Fixture launch declined") == true,
                    "Launch refusal must leave a stopped profile with an error")
        try await snapshot(window, "declined")
        let action: Key = compact ? .inspectorLaunch(id) : .launch(id)
        guard let selected = find(.selected(id), in: window.contentView), !selected.visibleRect.isEmpty,
              let retry = find(action, in: window.contentView), !retry.visibleRect.isEmpty else {
            throw Failure(reason: "The saved row and retry must be selected and visible despite filter and search")
        }
        print("CREATE invalid draft, double click, refusal and reveal passed")
        model.errorMessage = nil
        refuse = false
        try click(window, action)
        try await checkLaunch(id, count: 2)
        try require(repository.list().count == 26, "Retry made a second profile")
        print("CREATE retry displayed the requested page")
    }
}
#endif
