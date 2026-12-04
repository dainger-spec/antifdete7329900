import AppKit
import BrowserCore
import SwiftUI

/// Only an opaque, single-use ticket travels via the drag pasteboard. Selection,
/// source tag and profile names stay in the originating window.
final class ProfileTagDrag: ObservableObject {
    static let type = "io.lumenbrowser.profile-tag-selection"
    struct Proposal: Identifiable {
        let id = UUID()
        let ids: [UUID]
        let source: String?
        let target: String
    }
    @Published var proposal: Proposal?
    private var pending: (ticket: Data, ids: [UUID], source: String?)?

    func begin(row: UUID, selected: [UUID], source: String?) -> NSItemProvider {
        let ticket = Data(UUID().uuidString.utf8)
        pending = (ticket, selected.contains(row) ? selected : [row], source)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: Self.type, visibility: .ownProcess) { complete in
            complete(ticket, nil)
            return nil
        }
        return provider
    }

    func receive(_ providers: [NSItemProvider], target: String) -> Bool {
        guard pending != nil, providers.count == 1, let provider = providers.first,
              provider.hasItemConformingToTypeIdentifier(Self.type) else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: Self.type) { [weak self] data, error in
            guard error == nil, let data else { return }
            DispatchQueue.main.async {
                guard let self, let pending = self.pending, pending.ticket == data else { return }
                self.pending = nil
                self.offer(ids: pending.ids, source: pending.source, target: target)
            }
        }
        return true
    }

    func offer(ids: [UUID], source: String?, target: String) {
        guard !ids.isEmpty, source?.caseInsensitiveCompare(target) != .orderedSame else { return }
        proposal = Proposal(ids: ids, source: source, target: target)
    }
}

struct ProfileTagDestination: ViewModifier {
    let drag: ProfileTagDrag
    let tag: String
    @State private var over = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if over {
                    RoundedRectangle(cornerRadius: 8).stroke(Theme.textSecondary, lineWidth: 1)
                        .background(Theme.rowSelected, in: RoundedRectangle(cornerRadius: 8))
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [ProfileTagDrag.type], isTargeted: $over) { drag.receive($0, target: tag) }
    }
}

struct ProfileTagTransfer: View {
    let proposal: ProfileTagDrag.Proposal
    let names: [String]
    let apply: ([UUID], String, String?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(format: L("tags.drop.title"), proposal.target),
                        subtitle: String(format: L("tags.drop.count"), proposal.ids.count, ProfileListView.listed(names)))
            if let source = proposal.source {
                Text(String(format: L("tags.drop.explain"), source))
                    .font(.lumenBody).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24).padding(.bottom, 20)
            }
            SheetFooter {
                Button(L("common.cancel")) { dismiss() }
                    .buttonStyle(LumenButtonStyle(kind: .ghost, height: Theme.buttonHeight))
                    .keyboardShortcut(.cancelAction)
                if let source = proposal.source {
                    Button(L("tags.drop.move")) { commit(source) }
                        .buttonStyle(.lumenSecondary)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.moveTags))
                        #endif
                }
                Button(L("tags.drop.add")) { commit(nil) }
                    .buttonStyle(.lumenPrimary).keyboardShortcut(.defaultAction)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.addTags))
                    #endif
            }
        }
        .sheetFrame(width: 460)
        .background(Theme.raised)
    }

    private func commit(_ source: String?) {
        apply(proposal.ids, proposal.target, source)
        dismiss()
    }
}

struct ProfileTagResult: View {
    let batch: ProfileTagBatch
    let progress: TagProgress?
    let names: [UUID: String]
    let retry: (Bool) -> Void
    let stop: () -> Void
    let close: () -> Void
    @State private var details = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: progress != nil ? "tag" : batch.outstanding.isEmpty ? "checkmark.circle" : "exclamationmark.circle")
                .foregroundStyle(progress == nil && !batch.outstanding.isEmpty ? Theme.warning : Theme.textSecondary)
            if let progress {
                Text(String(format: L("tags.batch.progress"), progress.done, progress.total))
                Spacer()
                Button(L("tags.batch.stop"), action: stop)
            } else {
                let left = batch.outstanding
                Text(batch.undoing ? String(format: L("tags.batch.restored"), batch.restored)
                     : String(format: L("tags.batch.changed"), batch.changedCount, batch.ids.count))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if !left.isEmpty {
                    Button(String(format: L("tags.batch.left"), left.count)) { details.toggle() }
                        .popover(isPresented: $details) { issueList(left) }
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.tagDetails))
                        #endif
                    Button(L("tags.batch.retry")) { retry(false) }
                        .help(L("tags.batch.retryHelp"))
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.retryTags))
                        #endif
                }
                if batch.canUndo {
                    Button(L("tags.batch.undo")) { retry(true) }
                        .help(L("tags.batch.undoHelp"))
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.undoTags))
                        #endif
                }
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help(L("common.close")).accessibilityLabel(L("common.close"))
            }
        }
        .font(.lumenSecondary).foregroundStyle(Theme.textPrimary)
        .buttonStyle(LumenButtonStyle(kind: .ghost, height: Theme.controlHeight))
        .padding(.horizontal, 20).padding(.vertical, 6)
        .background(Theme.raised)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func issueList(_ ids: [UUID]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(ids, id: \.self) { id in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: names[id] ?? L("tags.batch.absent")).foregroundStyle(Theme.textPrimary)
                        Text(verbatim: reason(batch.issues[id])).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.padding(16)
        }
        .font(.lumenSecondary).frame(width: 320, height: min(320, CGFloat(ids.count) * 68 + 32))
        .background(Theme.raised)
    }

    private func reason(_ issue: ProfileTagBatch.Issue?) -> String {
        switch issue {
        case .full: return String(format: L("tags.batch.full"), ProfileTags.maximumCount)
        case .edited: return L("tags.batch.edited")
        case .failed(let message): return message
        case nil: return L("tags.batch.waiting")
        }
    }
}

struct TagConflictView: View {
    let conflict: TagEditConflict
    let choose: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: L("tags.conflict.title"), subtitle: L("tags.conflict.help"))
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    group("tags.conflict.current", conflict.current)
                    group("tags.conflict.draft", conflict.draft)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24)
            }.frame(height: 148)
            SheetFooter {
                Button(L("common.cancel")) { dismiss() }
                    .buttonStyle(LumenButtonStyle(kind: .ghost, height: Theme.buttonHeight))
                    .keyboardShortcut(.cancelAction)
                Button(L("tags.conflict.keepCurrent")) { choose(conflict.current) }
                    .buttonStyle(.lumenSecondary)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.keepCurrentTags))
                    #endif
                Button(L("tags.conflict.keepDraft")) { choose(conflict.draft) }
                    .buttonStyle(.lumenSecondary)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.keepDraftTags))
                    #endif
            }
        }.sheetFrame(width: 540).background(Theme.raised)
    }

    private func group(_ title: String, _ tags: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L(title)).font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
            Text(verbatim: tags.isEmpty ? L("tags.conflict.empty") : tags.joined(separator: ", "))
                .font(.lumenBody).foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
