import BrowserCore
import SwiftUI

extension SavedProfileFilter {
    func includes(_ row: ProfileRowItem) -> Bool {
        if pinned && row.pinRank == nil { return false }
        if temporary && !row.ephemeral { return false }
        switch route {
        case .direct where !row.connectsDirectly: return false
        case .proxy where !row.usesProxy: return false
        case .relay where row.exit != .privateRelay: return false
        default: break
        }
        switch state {
        case .active where !row.isActive: return false
        case .stopped where row.activity != .stopped: return false
        case .attention where !row.needsAttention && !row.proxyFailed: return false
        default: break
        }
        return accepts(tags: row.tags) && (query.isEmpty || ProfilesScreen.matches(row, query))
    }
}

struct ProfileCollectionEditor: View {
    let initial: SavedProfileFilter
    let rows: [ProfileRowItem]
    let existing: [SavedProfileFilter]
    let save: (SavedProfileFilter) throws -> Void
    let cancel: () -> Void
    @State private var draft: SavedProfileFilter
    @State private var tags: String
    @State private var failure: String?
    @State private var confirmingDiscard = false
    @FocusState private var naming: Bool

    init(initial: SavedProfileFilter, rows: [ProfileRowItem], existing: [SavedProfileFilter],
         save: @escaping (SavedProfileFilter) throws -> Void, cancel: @escaping () -> Void) {
        self.initial = initial
        self.rows = rows
        self.existing = existing
        self.save = save
        self.cancel = cancel
        _draft = State(initialValue: initial)
        _tags = State(initialValue: initial.tags.joined(separator: ", "))
    }

    private var value: SavedProfileFilter {
        var result = draft
        result.tags = ProfileTags.parse(tags)
        return result.normalized
    }

    private var problem: String? {
        if value.duplicatesName(in: existing) { return L("collection.duplicate") }
        let raw = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if raw.contains(where: { $0.count > ProfileTags.maximumLength }) ||
            Set(raw.filter { !$0.isEmpty }.map { $0.lowercased() }).count > ProfileTags.maximumCount {
            return L("collection.tagLimit")
        }
        return nil
    }

    private var changed: Bool {
        value != initial || tags != initial.tags.joined(separator: ", ")
    }

    private func requestCancel() {
        if changed { confirmingDiscard = true } else { cancel() }
    }

    private func commit() {
        guard !value.name.isEmpty, problem == nil else { return }
        do { try save(value) } catch { failure = errorText(error) }
    }

    var body: some View {
        let rule = value
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: L(existing.contains { $0.id == rule.id } ? "collection.edit" : "collection.new"),
                        subtitle: L("collection.local"))
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    EditorField(L("editor.name")) {
                        TextField(L("editor.name"), text: $draft.name).lumenField().focused($naming)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.collectionName))
                            #endif
                    }
                    EditorField(L("collection.text")) {
                        TextField(L("collection.text.hint"), text: $draft.query).lumenField()
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.collectionQuery))
                            #endif
                    }
                    HStack(spacing: 16) {
                        EditorField(L("editor.proxy.connection")) {
                            EditorChoice(label: L("editor.proxy.connection"), selection: $draft.route, symbol: { _ in "network" },
                                         options: [(.any, L("collection.any")), (.direct, ProfileFilter.direct.title),
                                                   (.proxy, ProfileFilter.proxied.title), (.relay, ProfileFilter.privateRelay.title)])
                        }
                        EditorField(L("profiles.column.state")) {
                            EditorChoice(label: L("profiles.column.state"), selection: $draft.state, symbol: { _ in "circle" },
                                         options: [(.any, L("collection.any")), (.active, ProfileFilter.running.title),
                                                   (.stopped, L("collection.stopped")), (.attention, L("profiles.group.attention"))])
                        }
                    }
                    EditorField(L("editor.tags")) {
                        TextField(L("collection.tags.hint"), text: $tags).lumenField()
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.collectionTags))
                            #endif
                        let suggestions = ProfileFilter.tags(of: rows).filter { !ProfileTags.contains(rule.tags, $0) }
                        if !suggestions.isEmpty {
                            FlowLayout(spacing: 6, lineSpacing: 6) {
                                ForEach(suggestions.prefix(10), id: \.self) { tag in
                                    Button(tag) {
                                        tags = (tags.isEmpty ? "" : tags + ", ") + tag
                                    }
                                    .buttonStyle(.lumenGhost)
                                }
                            }
                        }
                        if rule.tags.count > 1 {
                            LumenSegmented(selection: $draft.requireAllTags, options: [
                                (value: true, title: L("collection.allTags")),
                                (value: false, title: L("collection.anyTag"))
                            ])
                        }
                    }
                    EditorToggle(L("collection.pinned"), isOn: $draft.pinned)
                    EditorToggle(L("collection.temporary"), isOn: $draft.temporary)
                    if let message = problem ?? failure {
                        Text(message).font(.lumenSecondary).foregroundStyle(Theme.danger)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
            }
            SheetFooter {
                Text(String(format: L("collection.count"), rows.filter(rule.includes).count))
                    .font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
            } buttons: {
                Button(L("common.cancel"), action: requestCancel).buttonStyle(.lumenGhost).editorShortcut(.cancelAction)
                Button(L("common.save"), action: commit)
                    .buttonStyle(.lumenPrimary)
                    .editorShortcut(.defaultAction)
                    .disabled(rule.name.isEmpty || problem != nil)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.saveCollection))
                    #endif
            }
        }
        .sheetFrame(width: 540, height: 610)
        .interactiveDismissDisabled(changed)
        .confirmationDialog(L("editor.discard.title"), isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button(L("common.save"), action: commit).disabled(rule.name.isEmpty || problem != nil)
            Button(L("editor.discard.confirm"), role: .destructive, action: cancel)
            Button(L("editor.discard.keep"), role: .cancel) {}
        }
        .editorExit(requestCancel)
        .editorSurface()
        .onAppear { naming = true }
    }
}
