import BrowserCore
import SwiftUI

extension ProfileDraft {
    /// Build only the explicitly chosen fields. Unrelated draft validation,
    /// including unfinished connection settings, must not block a template.
    enum TemplateField: String, CaseIterable {
        case search, window, menus, history, colour, tags

        var title: String {
            switch self {
            case .search: return L("editor.search")
            case .window: return L("editor.window.size")
            case .menus: return L("editor.menusInAppLanguage")
            case .history: return L("editor.section.history")
            case .colour: return L("template.colour")
            case .tags: return L("editor.tags")
            }
        }
    }

    func template(name: String, fields: Set<TemplateField>) throws -> ProfileTemplate {
        var result = ProfileTemplate(name: name)
        for field in fields {
            switch field {
            case .search: result.search = searchEngine
            case .window:
                guard windowChoice == .app || windowSize != nil else { throw DraftProblem(L("template.invalidWindow")) }
                result.window = .init(windowSize)
            case .menus: result.menusInAppLanguage = menusInAppLanguage
            case .history:
                guard Self.retentionChoices.contains(where: { $0.days == historyRetentionDays }) else {
                    throw DraftProblem(L("template.invalidHistory"))
                }
                result.history = .init(enabled: historyEnabled, days: historyRetentionDays)
            case .colour: result.colour = .init(avatarColor)
            case .tags:
                guard let names = ProfileTags.committing(pendingTag, to: tags) else { throw DraftProblem(L("collection.tagLimit")) }
                guard !names.isEmpty else { throw DraftProblem(L("template.noTags")) }
                result.tags = names
            }
        }
        return result
    }

    mutating func applyTemplate(_ item: ProfileTemplate, fields: Set<TemplateField>) throws {
        // Check all limits before changing even the first field of the draft.
        if fields.contains(.tags), let extra = item.tags {
            guard let existing = ProfileTags.committing(pendingTag, to: tags) else { throw DraftProblem(L("collection.tagLimit")) }
            let merged = ProfileTags.batchNames(existing + extra)
            guard merged.count <= ProfileTags.maximumCount else { throw DraftProblem(L("collection.tagLimit")) }
            tags = merged
            pendingTag = ""
        }
        if fields.contains(.search), let engine = item.search { searchEngine = engine }
        if fields.contains(.window), let window = item.window {
            setWindowSize(window.size)
            windowSizeIsRandom = false
        }
        if fields.contains(.menus), let menus = item.menusInAppLanguage { menusInAppLanguage = menus }
        if fields.contains(.history), let history = item.history {
            historyEnabled = history.enabled
            historyRetentionDays = history.days
        }
        if fields.contains(.colour), let colour = item.colour { avatarColor = colour.index }
    }
}

private extension ProfileTemplate {
    func detail(_ field: ProfileDraft.TemplateField) -> String? {
        switch field {
        case .search: return search?.name
        case .window:
            guard let window else { return nil }
            guard let frame = window.size?.frame else { return L("editor.window.app") }
            return "\(frame.width) × \(frame.height)"
        case .menus: return menusInAppLanguage.map { L($0 ? "template.on" : "template.off") }
        case .history:
            guard let history else { return nil }
            guard history.enabled else { return L("template.off") }
            return ProfileDraft.retentionChoices.first { $0.days == history.days }.map { L($0.labelKey) }
        case .colour:
            guard let colour else { return nil }
            return colour.index.map(TagDot.name) ?? L("template.auto")
        case .tags: return tags?.joined(separator: ", ")
        }
    }
}

struct ProfileTemplateView: View {
    private typealias Field = ProfileDraft.TemplateField
    private enum Page { case list, create, preview(ProfileTemplate), rename(ProfileTemplate) }

    @Binding var draft: ProfileDraft
    let isNew: Bool
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var page = Page.list
    @State private var items: [ProfileTemplate] = []
    @State private var loaded = false
    @State private var name = ""
    @State private var fields = Set<Field>()
    @State private var error: String?
    @State private var deleting: ProfileTemplate?
    @State private var discard = false
    @FocusState private var naming: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch page {
                    case .list: library
                    case .create:
                        nameField
                        choices(nil)
                    case .preview(let item): choices(item)
                    case .rename: nameField
                    }
                }.padding(.horizontal, 24).padding(.bottom, 18)
            }
            if let error {
                Text(error).font(.lumenSecondary).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 24).padding(.bottom, 10)
            }
            SheetFooter { buttons }
        }
        .sheetFrame(width: 520, height: 520)
        .background(Theme.raised)
        .interactiveDismissDisabled()
        .onAppear { reload() }
        .confirmationDialog(L("template.delete.title"), isPresented: Binding(get: { deleting != nil }, set: {
            if !$0 { deleting = nil }
        }), titleVisibility: .visible, presenting: deleting) { item in
            Button(L("common.delete"), role: .destructive) {
                do { try model.removeTemplate(item.id); reload() }
                catch { self.error = errorText(error) }
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: { item in Text(String(format: L("template.delete.help"), item.name)) }
        .confirmationDialog(L("editor.discard.title"), isPresented: $discard, titleVisibility: .visible) {
            Button(L("editor.discard.confirm"), role: .destructive) { go(.list) }
            Button(L("editor.discard.keep"), role: .cancel) {}
        }
    }

    @ViewBuilder private var header: some View {
        switch page {
        case .list: SheetHeader(title: L("template.title"), subtitle: L("template.local"))
        case .create: SheetHeader(title: L("template.create"), subtitle: L("template.choose"))
        case .preview(let item):
            SheetHeader(title: item.name, subtitle: L(isNew ? "template.apply.help" : "template.preview.help"))
        case .rename: SheetHeader(title: L("template.rename"))
        }
    }

    @ViewBuilder private var library: some View {
        ForEach(items) { item in
            HStack(spacing: 8) {
                Button { go(.preview(item)) } label: {
                    HStack {
                        Image(systemName: "square.on.square")
                        Text(verbatim: item.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(Theme.textSecondary)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: item.name))
                .accessibilityLabel(Text(verbatim: item.name))
                #if DEBUG
                .background(SettingsFlowCheck.mark(.templateItem(item.id)))
                #endif
                Button { go(.rename(item)) } label: { Image(systemName: "pencil") }
                    .buttonStyle(.lumenGhost).help(L("template.rename")).accessibilityLabel(L("template.rename"))
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.renameTemplate(item.id)))
                    #endif
                Button { deleting = item } label: { Image(systemName: "trash") }
                    .buttonStyle(.lumenGhost).help(L("common.delete")).accessibilityLabel(L("common.delete"))
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.deleteTemplate(item.id)))
                    #endif
            }
            Divider()
        }
        if loaded && items.isEmpty {
            Text(L("template.empty")).font(.lumenBody).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var nameField: some View {
        EditorField(L("editor.name")) {
            TextField(L("editor.name"), text: $name).lumenField().focused($naming)
                .onAppear { naming = true }
                .onChange(of: name) { _, _ in error = nil }
                #if DEBUG
                .background(SettingsFlowCheck.mark(.templateName))
                #endif
        }
    }

    @ViewBuilder private func choices(_ item: ProfileTemplate?) -> some View {
        ForEach(Field.allCases, id: \.self) { field in
            if let value = description(field, item) {
                EditorToggle(field.title, detail: value, isOn: Binding(get: { fields.contains(field) }, set: { enabled in
                    if enabled { fields.insert(field) } else { fields.remove(field) }
                    error = nil
                }))
                .disabled(item != nil && !isNew)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.templateField(field.rawValue)))
                #endif
            }
        }
    }

    private func description(_ field: Field, _ item: ProfileTemplate?) -> String? {
        if let item { return item.detail(field) }
        if field == .tags && draft.tags.isEmpty && draft.pendingTag.isEmpty { return nil }
        do { return try draft.template(name: "", fields: [field]).detail(field) }
        catch { return errorText(error) }
    }

    @ViewBuilder private var buttons: some View {
        Button(L(isList ? "common.close" : "template.back")) { back() }
            .buttonStyle(.lumenGhost).keyboardShortcut(.cancelAction)
            #if DEBUG
            .background(SettingsFlowCheck.mark(.backTemplates))
            #endif
        switch page {
        case .list:
            Button(L("template.create")) { go(.create) }
                .buttonStyle(.lumenPrimary).disabled(!loaded)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.newTemplate))
                #endif
        case .create, .rename:
            Button(L("common.save")) { save() }
                .buttonStyle(.lumenPrimary).keyboardShortcut(.defaultAction)
                .disabled(!canSave)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.saveTemplate))
                #endif
        case .preview(let item):
            if isNew {
                Button(L("template.apply")) {
                    do {
                        var updated = draft
                        try updated.applyTemplate(item, fields: fields)
                        draft = updated
                        dismiss()
                    } catch { self.error = errorText(error) }
                }
                .buttonStyle(.lumenPrimary).disabled(fields.isEmpty)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.applyTemplate))
                #endif
            }
        }
    }

    private var isList: Bool { if case .list = page { return true }; return false }
    private var canSave: Bool {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if case .create = page { return !fields.isEmpty }
        return true
    }

    private func reload() {
        do {
            items = try model.profileTemplates()
            loaded = true
            go(.list)
        } catch { loaded = false; self.error = errorText(error) }
    }

    private func go(_ next: Page) {
        page = next
        error = nil
        name = ""
        fields = []
        if case .rename(let item) = next { name = item.name }
        if case .preview(let item) = next { fields = Set(Field.allCases.filter { item.detail($0) != nil }) }
    }

    private func back() {
        switch page {
        case .list: dismiss()
        case .create where !name.isEmpty || !fields.isEmpty: discard = true
        case .rename(let item) where name != item.name: discard = true
        default: go(.list)
        }
    }

    private func save() {
        do {
            var item: ProfileTemplate
            switch page {
            case .create: item = try draft.template(name: name, fields: fields)
            case .rename(let existing): item = existing; item.name = name
            default: return
            }
            guard item.title.count <= 80 else { error = L("template.long"); return }
            guard !item.duplicatesName(in: items) else { error = L("template.duplicate"); return }
            try model.saveTemplate(item)
            reload()
        } catch { self.error = errorText(error) }
    }
}
