import BrowserCore
import SwiftUI

struct ProfileLaunchResult: View {
    let batch: LaunchQueue.Selection
    let names: [UUID: String]
    let stop: () -> Void
    let retry: () -> Void
    let resume: () -> Void
    let close: () -> Void
    @State private var details = false

    var body: some View {
        let count = Dictionary(grouping: batch.states.values, by: { $0 }).mapValues(\.count)
        let waiting = count[.waiting, default: 0]
        let failed = count[.failed, default: 0]
        let cancelled = count[.cancelled, default: 0]
        let attention = failed + count[.unconfirmed, default: 0] + count[.skipped, default: 0]
        HStack(spacing: 8) {
            Button { details.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: attention > 0 ? "exclamationmark.circle" : batch.active ? "clock" : "macwindow")
                        .foregroundStyle(attention > 0 ? Theme.warning : Theme.textSecondary)
                        .accessibilityHidden(true)
                    Text(String(format: L("queue.opened"), count[.opened, default: 0], batch.ids.count))
                    if batch.active {
                        Text(String(format: L("queue.active"), count[.starting, default: 0], waiting))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    if attention > 0 {
                        Text(String(format: L("queue.attention"), attention))
                            .foregroundStyle(Theme.warning)
                    }
                    Image(systemName: "chevron.down").font(.system(size: 10)).accessibilityHidden(true)
                }
            }
            .buttonStyle(.plain).help(L("queue.details"))
            .accessibilityHint(L("queue.details"))
            .popover(isPresented: $details) { list }
            #if DEBUG
            .background(SettingsFlowCheck.mark(.launchDetails))
            #endif
            Spacer(minLength: 0)
            if waiting > 0 {
                Button(L("queue.stop"), action: stop).help(L("queue.stopHelp"))
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.stopWaiting))
                    #endif
            }
            if !batch.active {
                if cancelled > 0 {
                    Button(String(format: L("queue.resume"), cancelled), action: resume)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.resumeWaiting))
                        #endif
                }
                if failed > 0 {
                    Button(String(format: L("queue.retry"), failed), action: retry).help(L("queue.retryHelp"))
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.retryLaunches))
                        #endif
                }
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help(L("common.close")).accessibilityLabel(L("common.close"))
            }
        }
        .font(.lumenSecondary).monospacedDigit().foregroundStyle(Theme.textPrimary)
        .buttonStyle(LumenButtonStyle(kind: .ghost, height: Theme.controlHeight))
        .padding(.horizontal, 20).padding(.vertical, 6)
        .background(Theme.raised)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(batch.ids, id: \.self) { id in
                    if let state = batch.states[id] {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(verbatim: names[id] ?? L("tags.batch.absent"))
                                    .foregroundStyle(Theme.textPrimary)
                                Spacer()
                                Label(title(state), systemImage: symbol(state))
                                    .multilineTextAlignment(.trailing)
                                    .foregroundStyle(state == .failed || state == .unconfirmed || state == .skipped
                                                     ? Theme.warning : Theme.textSecondary)
                            }
                            .accessibilityElement(children: .combine)
                            if let message = batch.reasons[id] {
                                Text(verbatim: message).foregroundStyle(Theme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                    #if DEBUG
                                    .background(SettingsFlowCheck.mark(.launchFailure(id)))
                                    #endif
                            }
                        }
                    }
                }
            }.padding(16)
        }
        .font(.lumenSecondary).frame(width: 360, height: min(360, CGFloat(batch.ids.count) * 42 + CGFloat(batch.reasons.count) * 62 + 32))
        .background(Theme.raised)
    }

    private func symbol(_ state: LaunchQueue.Selection.State) -> String {
        switch state {
        case .waiting: return "clock"
        case .starting: return "hourglass"
        case .opened: return "checkmark.circle"
        case .closed: return "macwindow"
        case .failed: return "exclamationmark.circle"
        case .unconfirmed: return "questionmark.circle"
        case .skipped: return "forward.end"
        case .cancelled: return "stop.circle"
        }
    }

    private func title(_ state: LaunchQueue.Selection.State) -> String {
        switch state {
        case .waiting: return L("queue.waiting")
        case .starting: return L("queue.starting")
        case .opened: return L("queue.ready")
        case .closed: return L("project.closed")
        case .failed: return L("queue.failed")
        case .unconfirmed: return L("queue.unconfirmed")
        case .skipped: return L("queue.skipped")
        case .cancelled: return L("queue.cancelled")
        }
    }
}

/// An alert keeps only the last few messages. This list survives unrelated
/// batches and names each affected profile, including duplicate display names.
struct ProfileStopFailures: View {
    @ObservedObject var model: AppModel
    @State private var details = false

    var body: some View {
        HStack {
            Button { details.toggle() } label: {
                HStack {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warning)
                    Text(String(format: L("queue.stopFailures"), model.stopFailures.count))
                    Image(systemName: "chevron.down").font(.system(size: 10))
                }
            }
            .popover(isPresented: $details) { list }
            #if DEBUG
            .background(SettingsFlowCheck.mark(.stopDetails))
            #endif
            Spacer()
            Button { model.stopFailures = [:] } label: { Image(systemName: "xmark") }
                .accessibilityLabel(L("common.close")).help(L("common.close"))
                #if DEBUG
                .background(SettingsFlowCheck.mark(.dismissStops))
                #endif
        }
        .buttonStyle(.plain).font(.lumenSecondary).foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 20).padding(.vertical, 8)
        .background(Theme.raised).overlay(alignment: .bottom) { Divider() }
    }

    private var list: some View {
        let codes = ProfileRowItem.duplicateCodes(model.profiles)
        let names = Dictionary(model.profiles.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let ids = model.stopFailures.keys.sorted {
            let a = names[$0] ?? "", b = names[$1] ?? ""
            return a == b ? $0.uuidString < $1.uuidString : a < b
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(ids, id: \.self) { id in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: [names[id] ?? L("tags.batch.absent"), codes[id]].compactMap { $0 }.joined(separator: " "))
                            .foregroundStyle(Theme.textPrimary)
                        Text(verbatim: model.stopFailures[id] ?? "").foregroundStyle(Theme.textSecondary)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.stopFailure(id)))
                            #endif
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
        .font(.lumenSecondary).frame(width: 340, height: min(340, CGFloat(ids.count) * 72 + 44))
    }
}
