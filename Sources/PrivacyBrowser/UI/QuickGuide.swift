import BrowserCore
import SwiftUI

/// Optional shortcuts into the actual controls. Opening the guide never
/// launches a profile, changes sync, or sends a report.
struct QuickGuide: View {
    enum Page: String, CaseIterable, Identifiable {
        case first, organize, sync, help
        var id: String { rawValue }
    }
    let rows: [ProfileRowItem]
    let sync: SyncLine
    let actions: ProfileActions
    let report: () -> Void
    let follow: (@escaping () -> Void) -> Void
    @State var page: Page
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: L("guide.title"), subtitle: L("guide.return"))
            HStack(spacing: 3) {
                ForEach(Page.allCases, id: \.self) { item in
                    Button { page = item } label: {
                        Text(L("guide.page." + item.rawValue)).font(.lumenLabel)
                            .frame(maxWidth: .infinity).padding(.vertical, 7)
                            .foregroundStyle(page == item ? Theme.textPrimary : Theme.textSecondary)
                            .background(page == item ? Theme.raisedInset : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(page == item ? .isSelected : [])
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.guidePage(item.rawValue)))
                    #endif
                }
            }
            .padding(3).overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.divider))
            .padding(.horizontal, 22)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    switch page {
                    case .first:
                        hint("person.crop.square", L("profiles.action.new"), L("guide.first"), actions.newProfile)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.guideCreate))
                            #endif
                        hint("magnifyingglass", L("guide.find"), L("guide.commands"), actions.openPalette)
                    case .organize:
                        hint("folder", L("collection.new"), L("guide.collection"), actions.newCollection)
                        hint("square.stack", L("project.title"), L("guide.projects")) { actions.showProjects(nil) }
                    case .sync:
                        hint("arrow.triangle.2.circlepath", L("sync.title"), sync.title(at: Date()) + "\n" + L("guide.sync"), actions.openSync)
                        hint("square.and.arrow.down", L("profiles.menu.import"), L("guide.import"), actions.importProfile)
                    case .help:
                        problems
                    }
                }.padding(22)
            }.id(page)
            SheetFooter {
                Button(L("menu.help")) { follow(actions.openHelp) }.buttonStyle(.lumenGhost)
            } buttons: {
                Button(L("common.close")) { dismiss() }.buttonStyle(.lumenSecondary).editorShortcut(.cancelAction)
            }
        }
        .sheetFrame(width: 568, height: 432).editorSurface()
    }

    private func hint(_ symbol: String, _ title: String, _ detail: String, _ action: @escaping () -> Void) -> some View {
        Button { follow(action) } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol).frame(width: 20)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.lumenSection)
                    Text(detail).font(.lumenBody).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right").font(.lumenCaption).foregroundStyle(Theme.textTertiary)
            }
            .padding(14).background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    @ViewBuilder private var problems: some View {
        let affected = rows.filter { $0.issueTitle != nil }
        if sync.needsAttention {
            hint("arrow.triangle.2.circlepath", L("sync.title"), sync.title(at: Date()), actions.openSync)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.guideSyncIssue))
                #endif
        }
        if affected.isEmpty && !sync.needsAttention {
            Text(L("guide.noIssues")).font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
        }
        ForEach(affected) { row in
            let recovery = row.exit == .unreadable
            VStack(alignment: .leading, spacing: 6) {
                Label(row.name, systemImage: "exclamationmark.triangle").font(.lumenSection)
                Text(row.issueTitle ?? "").font(.lumenBody).foregroundStyle(Theme.textSecondary)
                if recovery {
                    Text(L("guide.unreadable"))
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if recovery {
                        Button(L("sync.title")) { follow(actions.openSync) }
                            .buttonStyle(.lumenSecondary)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.guideRecoverySync(row.id)))
                            #endif
                        Button(L("profiles.row.restorePoints")) { follow { actions.restorePoints(row.id) } }
                            .buttonStyle(.lumenGhost)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.guideIssue(row.id)))
                            #endif
                    } else {
                        Button(L("profiles.issue.connection")) { follow { actions.editConnection(row.id) } }
                            .buttonStyle(.lumenSecondary)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.guideIssue(row.id)))
                            #endif
                        if row.activity == .stopped && !row.launchQueued && !row.exportOnly {
                            Button(L("guide.retry")) { follow { actions.launch(row.id) } }.buttonStyle(.lumenGhost)
                        }
                    }
                }
            }
            Divider()
        }
        hint("doc.text.magnifyingglass", L("settings.diagnostics.preview"), L("guide.report"), report)
    }
}
