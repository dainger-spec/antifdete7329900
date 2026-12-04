import BrowserCore
import SwiftUI

struct VMTemplatesView: View {
    @ObservedObject var center: VMCenter
    let use: (VMMachineTemplate) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var library: VMMachineTemplates?
    @State private var source = ""
    @State private var name = ""
    @State private var failure: String?
    @State private var deleting: VMMachineTemplate?

    private var selected: VMProfile? { center.profiles.first { $0.id.uuidString == source } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: L("vm.templates.title"), subtitle: L("vm.templates.hint"))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let failure { Text(failure).foregroundStyle(Theme.warning) }
                    if let library {
                        if center.profiles.isEmpty {
                            Text(L("vm.templates.empty")).foregroundStyle(Theme.textSecondary)
                        } else {
                            EditorField(L("vm.templates.source")) {
                                EditorChoice(label: L("vm.templates.source"), selection: $source,
                                             symbol: { _ in "desktopcomputer" },
                                             options: center.profiles.map { ($0.id.uuidString, $0.name) })
                            }
                            EditorField(L("vm.templates.name")) {
                                HStack {
                                    TextField(L("vm.templates.name"), text: $name, prompt: Text(verbatim: ""))
                                        .lumenField(L("vm.templates.name"), isEmpty: name.isEmpty)
                                        #if DEBUG
                                        .background(SettingsFlowCheck.mark(.machineTemplateName))
                                        #endif
                                    Button(L("common.save")) { save() }.buttonStyle(.lumenSecondary)
                                        .disabled(selected == nil || (try? VMProfile.validatedName(name)) == nil)
                                        #if DEBUG
                                        .background(SettingsFlowCheck.mark(.machineTemplateSave))
                                        #endif
                                }
                            }
                        }
                        Text(L("vm.templates.private")).font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                        ForEach(library.items) { item in
                            Divider()
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: item.name).font(.lumenLabel).lineLimit(2)
                                    Text(verbatim: VMDisplay.preset(item.displayID).name + " · " +
                                         String(format: L("vm.templates.memory"), item.memoryGB))
                                        .font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                                }
                                Spacer()
                                Button(L("vm.templates.use")) { use(item) }.buttonStyle(.lumenSecondary)
                                    #if DEBUG
                                    .background(SettingsFlowCheck.mark(.machineTemplateUse))
                                    #endif
                                Button { deleting = item } label: { Image(systemName: "trash") }
                                    .buttonStyle(LumenIconButtonStyle(size: 30))
                                    .accessibilityLabel(L("common.delete") + " " + item.name)
                                    #if DEBUG
                                    .background(SettingsFlowCheck.mark(.machineTemplateRemove))
                                    #endif
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
            }
            SheetFooter { EmptyView() } buttons: {
                Button(L("common.close")) { dismiss() }.buttonStyle(.lumenGhost).editorShortcut(.cancelAction)
            }
        }
        .font(.lumenBody).sheetFrame(width: 570, height: 476).editorSurface()
        .onAppear {
            source = center.profiles.first?.id.uuidString ?? ""
            do { library = try center.machineTemplates() } catch { failure = errorText(error) }
        }
        .confirmationDialog(L("vm.templates.remove"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting
        ) { item in
            Button(L("common.delete"), role: .destructive) { change { try center.removeTemplate(item, from: &$0) } }
            Button(L("common.cancel"), role: .cancel) {}
        } message: { item in Text(verbatim: item.name + "\n" + L("vm.templates.removeHint")) }
    }

    private func save() {
        guard let selected else { return }
        change { items in
            try center.saveTemplate(VMMachineTemplate(name: name, from: selected), into: &items)
            name = ""
        }
    }

    private func change(_ action: (inout VMMachineTemplates) throws -> Void) {
        guard var copy = library else { return }
        do {
            try action(&copy)
            library = copy
            failure = nil
        } catch VMMachineTemplates.Problem.duplicate { failure = L("vm.templates.duplicate") }
        catch VMMachineTemplates.Problem.changed { failure = L("vm.templates.changed") }
        catch { failure = errorText(error) }
    }
}
