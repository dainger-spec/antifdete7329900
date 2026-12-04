import BrowserCore
import SwiftUI

struct ProfileTagRenameSheet: View {
    struct Request: Identifiable {
        let id = UUID()
        let source: String
        let members: Set<UUID>
    }

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    let request: Request
    @State private var name: String
    @State private var failure: String?

    init(request: Request) {
        self.request = request
        _name = State(initialValue: request.source)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: L("tags.rename.title"),
                        subtitle: String(format: L("tags.rename.count"), request.members.count))
            VStack(alignment: .leading, spacing: 10) {
                TextField(L("tags.rename.name"), text: $name, prompt: Text(verbatim: ""))
                    .lumenField(L("tags.rename.name"), isEmpty: name.isEmpty)
                    .focused($focused)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.renameName))
                    #endif
                    .onChange(of: name) { failure = nil }
                Text(L("tags.rename.explain")).foregroundStyle(Theme.textSecondary)
                if let problem = failure ?? (ProfileTagRename.name(name) == nil ? L("tags.rename.invalid") : nil) {
                    Text(problem).foregroundStyle(Theme.warning)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.renameProblem))
                        #endif
                }
            }
            .font(.lumenBody).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 24).padding(.bottom, 20)
            SheetFooter {
                Button(L("common.cancel")) { dismiss() }
                    .buttonStyle(LumenButtonStyle(kind: .ghost, height: Theme.buttonHeight))
                    .keyboardShortcut(.cancelAction)
                Button(L("tags.rename.apply")) {
                    do {
                        try model.beginTagRename(request.source, to: name, expected: request.members)
                        dismiss()
                    } catch { failure = model.tagRenameError(error) }
                }
                .buttonStyle(.lumenPrimary).keyboardShortcut(.defaultAction)
                .disabled(ProfileTagRename.name(name) == nil || ProfileTagRename.name(name) == request.source)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.renameTag))
                #endif
            }
        }
        .sheetFrame(width: 460).background(Theme.raised)
        .onAppear { focused = true }
    }
}

struct ProfileTagRenameStatus: View {
    @ObservedObject var model: AppModel
    @State private var forgetting = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "tag")
            if let request = model.pendingTagRename {
                Text(verbatim: request.source + " → " + request.target).lineLimit(1).truncationMode(.middle)
                    .help(request.source + " → " + request.target)
                Spacer(minLength: 0)
                if let progress = model.tagProgress {
                    Text(String(format: L("tags.batch.progress"), progress.done, progress.total))
                    Button(L("tags.batch.stop"), action: model.stopTags)
                } else {
                    Text(L("tags.rename.paused")).foregroundStyle(Theme.warning)
                    Button(L("tags.rename.resume"), action: model.resumeTagRename)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.resumeRename))
                        #endif
                    Button(L("tags.rename.forget")) { forgetting = true }
                        .confirmationDialog(L("tags.rename.forgetTitle"), isPresented: $forgetting, titleVisibility: .visible) {
                            Button(L("tags.rename.forget"), role: .destructive) { model.forgetTagRename(request.id) }
                            Button(L("common.cancel"), role: .cancel) {}
                        } message: { Text(L("tags.rename.forgetMessage")) }
                }
            } else {
                Text(L("tags.rename.unreadable"))
            }
        }
        .font(.lumenSecondary).foregroundStyle(Theme.textPrimary)
        .buttonStyle(LumenButtonStyle(kind: .ghost, height: Theme.controlHeight))
        .padding(.horizontal, 20).padding(.vertical, 6)
        .background(Theme.raised).overlay(alignment: .bottom) { Divider() }
    }
}
