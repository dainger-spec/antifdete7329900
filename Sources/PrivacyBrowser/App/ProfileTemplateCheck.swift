#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    static func checkTemplates(_ model: AppModel, repository: ProfileRepository, reopened: Bool) async throws {
        // Exercise the full 80-character limit, including a multi-scalar grapheme
        // and a long unbroken run, in both the compact list and the preview.
        let savedName = "👩🏽‍💻 " + String(repeating: "Ш", count: 75) + " №7"
        try require(savedName.count == 80, "Unexpected fixture length")
        func library(_ sheet: NSWindow) async throws -> NSWindow {
            try click(sheet, .templates)
            try await settle()
            guard let panel = sheet.attachedSheet else { throw Failure(reason: "No template library") }
            return panel
        }
        func toggle(_ key: String, in panel: NSWindow) async throws {
            let marker = Key.templateField(key)
            guard let view = find(marker, in: panel.contentView) else { throw Failure(reason: "No template field \(key)") }
            view.scrollToVisible(view.bounds)
            try await settle()
            try click(panel, marker, fraction: 0.965)
            try await settle()
        }
        if !reopened {
            var config = ProfileConfiguration(startURL: URL(string: "https://example.invalid/private"),
                                              matchProxyLocation: false, tags: ["Studio"], notes: "Private note")
            config.searchEngine = .bing
            config.windowSize = .custom(width: 1024, height: 720)
            let id = try model.createProfile(name: "Original", configuration: config)
            let (window, sheet, _) = try await openEditor(.existing(try repository.summary(for: id)), model: model)
            defer { window.close() }
            let panel = try await library(sheet)
            try click(panel, .newTemplate)
            try await settle()
            try await type("Desktop", into: .templateName, in: panel)
            try await toggle("search", in: panel)
            try await toggle("window", in: panel)
            try await toggle("tags", in: panel)
            try await snapshot(panel, "template-create")
            try click(panel, .saveTemplate)
            try await settle()
            guard let item = try model.profileTemplates().first else { throw Failure(reason: "Template not saved") }
            try require(item.search == .bing && item.window?.size == config.windowSize && item.tags == ["Studio"]
                        && item.history == nil && item.menusInAppLanguage == nil && item.colour == nil,
                        "Unexpected template field selection")
            let bytes = try JSONEncoder().encode(item)
            try require(!String(decoding: bytes, as: UTF8.self).contains("private") && bytes.range(of: Data("Private note".utf8)) == nil,
                        "Template contained unselected data")
            try click(panel, .renameTemplate(item.id))
            try await settle()
            try await type(savedName, into: .templateName, in: panel)
            try click(panel, .saveTemplate)
            try await snapshot(panel, "template-list")
            try require(try model.profileTemplates().first?.name == savedName, "Rename failed")
            for key in [Key.templateItem(item.id), .renameTemplate(item.id), .deleteTemplate(item.id)] {
                guard let view = find(key, in: panel.contentView), let content = panel.contentView else {
                    throw Failure(reason: "Missing long template control")
                }
                let frame = view.convert(view.bounds, to: content)
                try require(frame.width > 0 && frame.height > 0 && content.bounds.contains(frame),
                            "Long template pushed a control outside the panel")
            }
            try click(panel, .backTemplates)
            try await settle()
            try escape(sheet)
            try await settle()
            try require(window.attachedSheet == nil && repository.list().count == 1, "Template edited the source")
            return
        }
        guard let item = try model.profileTemplates().first, item.name == savedName else {
            throw Failure(reason: "Lost template after reopening")
        }
        let (window, sheet, note) = try await openEditor(.new, model: model)
        defer { window.close() }
        note.insertText("New note", replacementRange: note.selectedRange())
        try await type("Local", into: .editorTags, in: sheet)
        let panel = try await library(sheet)
        try click(panel, .templateItem(item.id))
        try await settle()
        try await toggle("window", in: panel)
        try await snapshot(panel, "template-apply")
        try click(panel, .applyTemplate)
        try await settle()
        try require(sheet.attachedSheet == nil && repository.list().count == 1, "Apply must only update the draft")
        try click(sheet, .saveEditor)
        try await settle()
        guard let copy = repository.list().first(where: { $0.name != "Original" }) else {
            throw Failure(reason: "No profile from template")
        }
        let saved = try repository.loadConfiguration(copy.id)
        try require(saved.tags == ["Local","Studio"] && saved.searchEngine == .bing && saved.windowSize != item.window?.size
                    && saved.notes == "New note" && saved.startURL?.host != "example.invalid", "Wrong values in new profile")
        let (second, editor, _) = try await openEditor(.existing(copy), model: model)
        defer { second.close() }
        let other = try await library(editor)
        try click(other, .deleteTemplate(item.id))
        try await settle()
        guard let prompt = other.attachedSheet, let button = descendants(prompt.contentView)
            .compactMap({ $0 as? NSButton }).first(where: { $0.title == L("common.delete") }) else {
            throw Failure(reason: "Missing template deletion confirmation")
        }
        button.performClick(nil)
        try await settle()
        try require(try model.profileTemplates().isEmpty, "Template still present")
        try require(repository.list().count == 2, "Deleting template removed a profile")
        try require(try repository.loadConfiguration(copy.id) == saved, "Deleting template changed copy")
        var full = ProfileDraft()
        full.tags = (1...20).map(String.init)
        let original = full
        do {
            try full.applyTemplate(item, fields: [.tags, .search])
            throw Failure(reason: "Overflow accepted")
        } catch is DraftProblem {}
        try require(full == original, "Overflow left a partially applied draft")
    }
}
#endif
