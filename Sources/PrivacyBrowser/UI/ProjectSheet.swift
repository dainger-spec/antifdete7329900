import BrowserCore
import SwiftUI

private typealias Target = WorkspaceProject.Target

private extension WorkspaceProject {
    var tint: Color {
        let index = colorIndex ?? ProfileAvatarStyle.color(for: id)
        return Color(hex: ProfileAvatar.palette[index].text)
    }
}

private struct ProjectItem: Identifiable {
    let id: Target
    let name: String
    var symbol: String {
        if case .machine = id { return "desktopcomputer" }
        return "person.crop.square"
    }
}

private struct ProjectDraft: Identifiable {
    let original: WorkspaceProject?
    var value: WorkspaceProject
    var id: UUID { value.id }

    init(editing: WorkspaceProject? = nil, seed: [UUID] = []) {
        original = editing
        value = editing ?? WorkspaceProject(name: "")
        value.add(seed.map(Target.profile))
    }
}

struct ProjectSheet: View {
    struct Request: Identifiable {
        let id = UUID()
        var selected: UUID?
        var seed: [UUID]?
    }

    @ObservedObject private var model: AppModel
    @ObservedObject private var runs: ProjectRuns
    @Environment(\.dismiss) private var dismiss
    @State private var selected: UUID?
    @State private var draft: ProjectDraft?
    @State private var deleting = false
    @State private var showingLayout = false
    @State private var failure: String?

    init(request: Request, model: AppModel) {
        self.model = model
        runs = model.projectRuns
        let id = request.selected ?? model.projectRuns.last
        _selected = State(initialValue: model.projects.first { $0.id == id }?.id ?? model.projects.first?.id)
        _draft = State(initialValue: request.seed.map { ProjectDraft(seed: $0) })
        do { _ = try model.deviceSettings.projects() }
        catch { _failure = State(initialValue: errorText(error)) }
    }

    private var current: WorkspaceProject? { model.projects.first { $0.id == selected } }
    private var items: [ProjectItem] {
        model.profiles.map { ProjectItem(id: .profile($0.id), name: $0.name) }
            + (model.virtualMachines?.profiles ?? []).map { ProjectItem(id: .machine($0.id), name: $0.name) }
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: L("project.title"), subtitle: L("project.local"))
            HStack(spacing: 0) {
                VStack(spacing: 10) {
                    ScrollViewReader { list in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(model.projects) { project in
                                    Button { selected = project.id } label: {
                                        HStack {
                                            Image(systemName: project.symbol).foregroundStyle(project.tint).frame(width: 18)
                                            Text(verbatim: project.name).lineLimit(1)
                                            Spacer()
                                            if runs.runs[project.id]?.active == true { ProgressView().controlSize(.small) }
                                        }
                                        .padding(9).contentShape(Rectangle())
                                        .background(selected == project.id ? Theme.raisedInset : .clear, in: RoundedRectangle(cornerRadius: 7))
                                    }.buttonStyle(.plain).help(project.name)
                                    .accessibilityAddTraits(selected == project.id ? .isSelected : [])
                                    #if DEBUG
                                    .background(SettingsFlowCheck.mark(.projectRow(project.id)))
                                    #endif
                                }
                            }
                        }
                        .onChange(of: selected, initial: true) { _, id in
                            if let id { list.scrollTo(id) }
                        }
                    }
                    Button { draft = ProjectDraft() } label: { Label(L("project.new"), systemImage: "plus") }
                        .buttonStyle(.lumenSecondary)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.newProject))
                        #endif
                }
                .padding(12).frame(width: 198).background(Theme.sidebar)
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    if let failure { Text(failure).foregroundStyle(Theme.warning) }
                    if let project = current {
                        detail(project)
                    } else {
                        Spacer()
                        Image(systemName: "square.stack").font(.title).foregroundStyle(Theme.textSecondary)
                        Text(L("project.empty")).font(.lumenSheetTitle)
                        Text(L("project.hint")).foregroundStyle(Theme.textSecondary)
                        Button(L("project.new")) { draft = ProjectDraft() }.buttonStyle(.lumenPrimary)
                        Spacer()
                    }
                }
                .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            SheetFooter {
                Button(L("common.close")) { dismiss() }.buttonStyle(.lumenGhost).editorShortcut(.cancelAction)
                if let url = model.license.teamProjectsURL {
                    Button { SystemOpen.openWebsite(url) } label: {
                        Label(L("project.team"), systemImage: "arrow.up.right.square")
                    }.buttonStyle(.lumenGhost).help(L("project.teamHint"))
                }
            } buttons: {
                if let project = current {
                    let receipt = runs.runs[project.id]
                    if receipt?.retry.isEmpty == false {
                        Button(L("project.retry")) { model.runProject(project, retrying: true) }
                            .buttonStyle(.lumenSecondary).disabled(receipt?.active == true)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.projectRetry))
                            #endif
                    }
                    Button(L("project.start")) { model.runProject(project, retrying: false) }
                        .buttonStyle(.lumenPrimary).editorShortcut(.defaultAction)
                        .disabled(project.entries.isEmpty || receipt?.active == true || !model.canStartSelection)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.projectStart))
                        #endif
                }
            }
        }
        .font(.lumenBody).sheetFrame(width: 736, height: 532).editorSurface()
        .onAppear { runs.last = selected }
        .onChange(of: selected) { _, id in runs.last = id }
        .sheet(item: $draft) { edit in
            ProjectEditor(initial: edit, items: items) { value in
                try model.saveProject(value, replacing: edit.original)
                selected = value.id
                failure = nil
                draft = nil
            }
        }
        .confirmationDialog(L("project.delete"), isPresented: $deleting, titleVisibility: .visible, presenting: current) { project in
            Button(L("common.delete"), role: .destructive) {
                do {
                    try model.removeProject(project)
                    selected = model.projects.first?.id
                } catch { failure = errorText(error) }
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: { _ in Text(L("project.deleteHint")) }
    }

    @ViewBuilder private func layoutControls(_ project: WorkspaceProject, busy: Bool) -> some View {
        let saved = project.entries.filter { $0.placement != nil }.count
        let startup = model.deviceSettings.startupProjectID
        let other = model.projects.first { $0.id == startup && $0.id != project.id }
        EditorToggle(L("project.layout.startup"),
                     detail: L("project.layout.startupHint") + (other.map { " " + String(format: L("project.layout.replace"), $0.name) } ?? ""),
                     isOn: Binding(get: { model.deviceSettings.startupProjectID == project.id }, set: { enabled in
                         do { try model.setStartupProject(project, enabled: enabled); failure = nil }
                         catch { failure = errorText(error) }
                     }))
        Divider()
        HStack {
            Button { model.captureProjectWindows(project) } label: {
                Label(L("project.layout.save"), systemImage: "rectangle.on.rectangle")
            }.buttonStyle(.lumenSecondary)
            #if DEBUG
            .background(SettingsFlowCheck.mark(.projectCapture))
            #endif
            if runs.capture?.original.id == project.id { ProgressView().controlSize(.small) }
            if saved > 0 {
                Button(L("project.layout.forget")) { model.forgetProjectWindows(project) }
                    .buttonStyle(.lumenGhost)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.projectForget))
                    #endif
            }
        }.disabled(project.entries.isEmpty || busy || runs.capture != nil || !model.canStartSelection)
        Text(saved == 0 ? L("project.layout.hint") : String(format: L("project.layout.active"), saved))
            .font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
        if let (id, text) = runs.layoutNote, id == project.id {
            Text(verbatim: text).font(.lumenSecondary)
        }
    }

    @ViewBuilder private func detail(_ project: WorkspaceProject) -> some View {
        let receipt = runs.runs[project.id]
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        HStack {
            Text(verbatim: project.name).font(.lumenSheetTitle).lineLimit(2)
            Spacer()
            Button(L("project.layout")) { showingLayout.toggle() }
                .buttonStyle(.lumenSecondary)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.projectLayout))
                #endif
            Button(L("project.edit")) { draft = ProjectDraft(editing: project) }
                .buttonStyle(.lumenSecondary).disabled(receipt?.active == true)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.projectEdit))
                #endif
            Button { deleting = true } label: { Image(systemName: "trash") }
                #if DEBUG
                .background(SettingsFlowCheck.mark(.projectDelete))
                #endif
                .buttonStyle(LumenIconButtonStyle(size: 30)).accessibilityLabel(L("common.delete"))
                .disabled(receipt?.active == true)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if showingLayout {
                    layoutControls(project, busy: receipt?.active == true)
                    Divider()
                } else if model.deviceSettings.startupProjectID == project.id {
                    Label(L("project.layout.enabled"), systemImage: "power").font(.lumenSecondary)
                }
                if !project.notes.isEmpty { Text(verbatim: project.notes).foregroundStyle(Theme.textSecondary) }
                if project.entries.isEmpty { Text(L("project.addHint")).foregroundStyle(Theme.textSecondary) }
                let machines = Set(project.entries.compactMap { if case .machine(let id) = $0.id { return id }; return nil })
                if let budget = model.virtualMachines?.projectBudget(machines) {
                    Text(budget.balance).font(.lumenSecondary).foregroundStyle(budget.tight ? Theme.warning : Theme.textSecondary)
                }
                if project.entries.contains(where: { !$0.links.isEmpty }) {
                    Text(L("project.linkHint")).font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                }
                ForEach(project.entries) { entry in
                    Divider()
                    let item = byID[entry.id]
                    HStack {
                        Image(systemName: item?.symbol ?? "questionmark.square").foregroundStyle(project.tint)
                        Text(verbatim: item?.name ?? L("project.missing")).font(.lumenLabel).lineLimit(2)
                        Spacer()
                        status(entry.id, result: receipt?.results[entry.id])
                    }
                    if case .profile(let id) = entry.id {
                        ForEach(entry.links, id: \.self) { url in
                            Button {
                                guard model.canStartSelection, model.isRunning(id), !model.isBusy(id) else { return }
                                model.manager?.openWindow(id, url: url)
                            } label: {
                                Label { Text(verbatim: url.absoluteString).lineLimit(1).truncationMode(.middle) }
                                    icon: { Image(systemName: "arrow.up.right.square") }
                            }
                            .buttonStyle(.plain).help(url.absoluteString)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.projectLink))
                            #endif
                            .disabled(item == nil || !model.isRunning(id) || model.isBusy(id))
                        }
                    }
                }
            }
        }.id(project.id)
    }

    private func status(_ target: Target, result: WorkspaceProject.Receipt.Result?) -> some View {
        let running: Bool
        var problem: String?
        switch target {
        case .profile(let id): running = model.isRunning(id)
        case .machine(let id):
            running = model.virtualMachines?.running[id]?.phase == .running
            problem = model.virtualMachines?.problems[id]?.text
        }
        let text: String
        switch result {
        case .waiting: text = L("project.waiting")
        case .opening: text = L("project.opening")
        case .unconfirmed: text = L("project.unconfirmed")
        case .failed(let reason): text = problem ?? reason ?? L("project.failed")
        case .unavailable: text = L("project.unavailable")
        case .cancelled: text = L("project.cancelled")
        case .opened: text = running ? L("project.open") : L("project.closed")
        case nil: text = running ? L("project.open") : ""
        }
        return Text(text).font(.lumenSecondary).multilineTextAlignment(.trailing)
            .foregroundStyle(result?.retryable == true ? Theme.warning : Theme.textSecondary)
    }
}

private struct ProjectEditor: View {
    let initial: ProjectDraft
    let items: [ProjectItem]
    let save: (WorkspaceProject) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var value: WorkspaceProject
    @State private var links: [Target: String]
    @State private var search = ""
    @State private var failure: String?
    @State private var discarding = false
    @FocusState private var naming: Bool

    init(initial: ProjectDraft, items: [ProjectItem], save: @escaping (WorkspaceProject) throws -> Void) {
        self.initial = initial
        self.items = items
        self.save = save
        _value = State(initialValue: initial.value)
        _links = State(initialValue: Self.text(initial.value))
    }

    private static func text(_ project: WorkspaceProject) -> [Target: String] {
        Dictionary(uniqueKeysWithValues: project.entries.map { ($0.id, $0.links.map(\.absoluteString).joined(separator: "\n")) })
    }

    private var changed: Bool { value != initial.value || links != Self.text(initial.value) }
    private var unnamed: Bool { value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func cancel() {
        if changed { discarding = true } else { dismiss() }
    }

    private func commit() {
        do {
            var copy = value
            for index in copy.entries.indices {
                copy.entries[index].links = try WorkspaceProject.workLinks(links[copy.entries[index].id] ?? "")
            }
            try save(copy)
        } catch DeviceSettings.ProjectError.duplicateName { failure = L("project.duplicate") }
        catch DeviceSettings.ProjectError.changed { failure = L("project.changed") }
        catch DeviceSettings.ProjectError.invalid { failure = L("project.invalid") }
        catch { failure = errorText(error) }
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: L(initial.original == nil ? "project.new" : "project.edit"), subtitle: L("project.local"))
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    EditorField(L("editor.name")) {
                        TextField(L("editor.name"), text: $value.name).lumenField().focused($naming)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.projectName))
                            #endif
                    }
                    appearance
                    EditorField(L("editor.notes")) {
                        LumenNoteEditor(text: $value.notes, label: L("editor.notes"), placeholder: "", lines: 2...5)
                    }
                    members
                }.padding(.horizontal, 24).padding(.vertical, 12)
            }
            SheetFooter {
                if let failure { Text(failure).font(.lumenSecondary).foregroundStyle(Theme.warning) }
            } buttons: {
                Button(L("common.cancel"), action: cancel).buttonStyle(.lumenGhost).editorShortcut(.cancelAction)
                Button(L("common.save"), action: commit).buttonStyle(.lumenPrimary)
                    .editorShortcut(.defaultAction).disabled(unnamed)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.projectSave))
                    #endif
            }
        }
        .sheetFrame(width: 572, height: 598).editorSurface()
        .interactiveDismissDisabled(changed).editorExit(cancel)
        .confirmationDialog(L("editor.discard.title"), isPresented: $discarding, titleVisibility: .visible) {
            Button(L("common.save"), action: commit).disabled(unnamed)
            Button(L("editor.discard.confirm"), role: .destructive) { dismiss() }
            Button(L("editor.discard.keep"), role: .cancel) {}
        }
        .onAppear { naming = true }
    }

    private var appearance: some View {
        HStack(spacing: 7) {
            ForEach(["folder", "briefcase", "cart", "star", "globe", "heart"], id: \.self) { icon in
                Button { value.symbol = icon } label: {
                    Image(systemName: icon).frame(width: 25, height: 25)
                        .foregroundStyle(value.symbol == icon ? value.tint : Theme.textSecondary)
                        .background(value.symbol == icon ? Theme.raisedInset : .clear, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain).accessibilityAddTraits(value.symbol == icon ? .isSelected : [])
            }
            Spacer()
            ForEach(0..<ProfileAvatarStyle.colorCount, id: \.self) { index in
                let chosen = index == (value.colorIndex ?? ProfileAvatarStyle.color(for: value.id))
                Button { value.colorIndex = index } label: {
                    Circle().fill(Color(hex: ProfileAvatar.palette[index].text)).frame(width: 16, height: 16)
                        .padding(3).overlay(Circle().stroke(chosen ? Theme.textPrimary : .clear, lineWidth: 1.5))
                }.buttonStyle(.plain).accessibilityLabel(String(format: L("project.color"), index + 1))
                    .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var members: some View {
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let selected = Set(value.entries.map(\.id))
        Text(L("project.contents")).font(.lumenSection)
        TextField(L("project.search"), text: $search).lumenField()
        if !search.isEmpty { candidates(selected) }
        ForEach(value.entries) { entry in
            let item = byID[entry.id]
            HStack {
                Label(item?.name ?? L("project.missing"), systemImage: item?.symbol ?? "questionmark.square")
                Spacer()
                icon("chevron.up", L("project.up")) { move(entry.id, by: -1) }
                    .disabled(value.entries.first?.id == entry.id)
                icon("chevron.down", L("project.down")) { move(entry.id, by: 1) }
                    .disabled(value.entries.last?.id == entry.id)
                icon("minus.circle", L("project.remove")) { value.remove(entry.id) }
            }
            if case .profile = entry.id {
                LumenNoteEditor(text: Binding(get: { links[entry.id] ?? "" }, set: { links[entry.id] = $0 }),
                                label: L("project.links"), placeholder: L("project.links"), lines: 1...5)
            }
        }
        if search.isEmpty { candidates(selected) }
    }

    private func candidates(_ selected: Set<Target>) -> some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(items.filter { !selected.contains($0.id) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }) { item in
                Button { value.add([item.id]); search = "" } label: {
                    HStack {
                        Label(item.name, systemImage: item.symbol)
                        Spacer()
                        Image(systemName: "plus")
                    }.padding(.vertical, 7).contentShape(Rectangle())
                }.buttonStyle(.plain)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.projectAdd(item.name)))
                #endif
            }
        }
    }

    private func move(_ target: Target, by offset: Int) {
        guard let index = value.entries.firstIndex(where: { $0.id == target }),
              value.entries.indices.contains(index + offset) else { return }
        value.entries.swapAt(index, index + offset)
    }

    private func icon(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(LumenIconButtonStyle(size: 24)).help(title).accessibilityLabel(title)
    }
}
