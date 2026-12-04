import BrowserCore
import SwiftUI

/// A profile's restore points and its journal (`RestorePoint`, `ProfileJournal`): make a point of
/// the profile as it is — before a sign-up, a warm-up, a cookie import — and put it back as a point
/// had it. Points are made and restored only while the profile is stopped (its data sealed); a
/// restore keeps the state it replaces as a point first, so it can be undone.
struct RestorePointsView: View {
    let profile: ProfileSummary
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var points: [RestorePoint] = []
    @State private var journal = ProfileJournal()
    @State private var name = ""
    @State private var working = false
    @State private var error: String?
    @State private var done: String?
    @State private var feedbackRevision = 0
    @State private var previousID: UUID?
    @State private var restoring: RestorePoint?
    @State private var removing: RestorePoint?

    private var inUse: Bool { model.isRunning(profile.id) || model.isBusy(profile.id) }
    private var full: Bool { points.count >= ProfileRepository.maximumRestorePoints }
    private var lastSlot: Bool { points.count == ProfileRepository.maximumRestorePoints - 1 }
    private var canSave: Bool { !working && !inUse && !full && !ephemeral && !model.isSyncInProgress }
    private var ephemeral: Bool { model.details[profile.id]?.ephemeral ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(format: L("restorePoints.title"), profile.name), subtitle: L("restorePoints.explanation"))
            ScrollViewReader { scroll in
                ScrollView { content }
                    .onChange(of: feedbackRevision) { _ in
                        scroll.scrollTo("make", anchor: .top)
                    }
            }
            .frame(minHeight: 320, maxHeight: 520)
            SheetFooter(leading: {
                if working { ProgressView().controlSize(.small) }
            }, buttons: {
                Button(L("common.done")) { dismiss() }
                    .buttonStyle(.lumenPrimary)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.closePoints))
                    #endif
                    .keyboardShortcut(.defaultAction)
            })
        }
        .sheetFrame(width: 560)
        .background(Theme.raised)
        .onAppear(perform: reload)
        .confirmationDialog(restoring.map { String(format: L("restorePoints.restore.title"), details($0).title) } ?? "",
                            isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }),
                            titleVisibility: .visible) {
            Button(L("restorePoints.restore.confirm")) {
                if let point = restoring { restore(point) }
            }
        } message: {
            Text(restoring.map { details($0).confirmation(lastSlot: lastSlot) } ?? "")
        }
        .confirmationDialog(removing.map { String(format: L("restorePoints.remove.title"), details($0).title) } ?? "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button(L("restorePoints.remove.confirm"), role: .destructive) {
                if let point = removing { remove(point) }
            }
        } message: {
            Text(removing.map { details($0).removal } ?? "")
        }
    }

    // MARK: Parts

    private func details(_ point: RestorePoint) -> RestorePointDetails {
        RestorePointDetails(point: point, isPrevious: point.id == previousID)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            if ephemeral {
                note(L("restorePoints.ephemeral"), symbol: "info.circle")
            } else {
                makeRow.id("make")
                if full {
                    note(L("restorePoints.reserve"), symbol: "info.circle")
                } else if lastSlot {
                    note(L("restorePoints.lastSlot"), symbol: "info.circle")
                }
                if model.isSyncInProgress {
                    note(L("restorePoints.waitForSync"), symbol: "arrow.triangle.2.circlepath")
                } else if inUse {
                    note(L("restorePoints.stopFirst"), symbol: "pause.circle")
                }
                if model.details[profile.id]?.syncsCookies == true { note(L("restorePoints.sync"), symbol: "arrow.triangle.2.circlepath") }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.lumenSecondary).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.restoreError(error)))
                    #endif
            } else if let done {
                Label(done, systemImage: "checkmark.circle")
                    .font(.lumenSecondary).foregroundStyle(Theme.running)
                    .fixedSize(horizontal: false, vertical: true)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.restoreDone))
                    #endif
            }
            if let previous = points.first(where: { $0.id == previousID }) {
                Button(L("restorePoints.returnPrevious")) { restoring = previous }
                    .buttonStyle(.lumenSecondary)
                    .disabled(!canSave)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.returnPrevious(previous.id)))
                    #endif
            }
            pointList
            journalList
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 18)
    }

    private var makeRow: some View {
        HStack(spacing: 8) {
            TextField(L("restorePoints.name"), text: $name, prompt: Text(verbatim: ""))
                .lumenField(L("restorePoints.name.placeholder"), isEmpty: name.isEmpty)
                .onSubmit(make)
            Button(L("restorePoints.make"), action: make)
                .buttonStyle(.lumenSecondary)
                .disabled(!canSave)
        }
    }

    @ViewBuilder private var pointList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(format: L("restorePoints.list"), points.count, ProfileRepository.maximumRestorePoints))
                .font(.lumenLabel).foregroundStyle(Theme.textSecondary)
            if points.isEmpty {
                Text(L("restorePoints.none"))
                    .font(.lumenSecondary).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(points) { point in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: point.kind == .beforeRestore ? "arrow.uturn.backward.circle" : "clock.arrow.circlepath")
                            .foregroundStyle(Theme.textSecondary)
                        details(point)
                        Spacer(minLength: 8)
                        Button(L("restorePoints.restore")) { restoring = point }
                            .buttonStyle(.lumenGhost)
                            .disabled(!canSave)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.restore(point.id)))
                            #endif
                        Button { removing = point } label: { Image(systemName: "trash") }
                            .buttonStyle(.lumenGhost)
                            .disabled(working)
                            .help(L("restorePoints.remove"))
                            .accessibilityLabel(L("restorePoints.remove"))
                            .accessibilityHint(details(point).removal)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.removePoint(point.id)))
                            #endif
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    @ViewBuilder private var journalList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("journal.title")).font(.lumenLabel).foregroundStyle(Theme.textSecondary)
            let events = journal.latest(60)
            if events.isEmpty {
                Text(L("journal.empty")).font(.lumenSecondary).foregroundStyle(Theme.textTertiary)
            } else {
                ForEach(events) { event in
                    JournalLine(event: event)
                }
            }
        }
        .padding(.top, 4)
    }

    private func note(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Actions

    private func reload() {
        points = model.restorePoints(for: profile.id)
        journal = model.journal(for: profile.id)
    }

    private func make() {
        guard canSave else { return }
        working = true
        error = nil
        done = nil
        Task {
            let problem = await model.createRestorePoint(profile.id, name: name)
            working = false
            if let problem {
                error = problem
            } else {
                done = L("restorePoints.made")
                name = ""
            }
            reload()
        }
    }

    private func restore(_ point: RestorePoint) {
        guard canSave else { return }
        working = true
        error = nil
        done = nil
        Task {
            let outcome = await model.restore(profile.id, to: point)
            working = false
            switch outcome {
            case .failed(let problem):
                error = problem
            case .restored(let previous):
                previousID = previous.id
                if point.name.isEmpty {
                    let date = point.createdAt.shown(date: .abbreviated, time: .standard)
                    done = String(format: L("restorePoints.restoredDate"), date)
                } else {
                    done = String(format: L("restorePoints.restored"), point.name)
                }
            }
            reload()
            feedbackRevision += 1
        }
    }

    private func remove(_ point: RestorePoint) {
        let wasFull = full
        error = model.removeRestorePoint(point, of: profile.id)
        done = nil
        reload()
        if !points.contains(where: { $0.id == previousID }) { previousID = nil }
        if wasFull || error != nil { feedbackRevision += 1 }
    }
}

/// One event of a profile's journal: what happened, and when.
struct JournalLine: View {
    let event: ProfileJournal.Event

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: Self.symbol(event.known))
                .font(.system(size: 11))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 14)
            Text(Self.text(event))
                .font(.lumenSecondary).foregroundStyle(Theme.textPrimary)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            Text(event.at.shownRelative)
                .font(.lumenSecondary).foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
        }
        .help(event.at.shown(date: .long, time: .shortened))
    }

    static func symbol(_ kind: ProfileJournal.Kind?) -> String {
        switch kind {
        case .launched?: return "play.fill"
        case .warmedUp?: return "flame"
        case .cookiesImported?: return "square.and.arrow.down"
        case .proxyChanged?: return "network"
        case .ipChanged?: return "arrow.triangle.2.circlepath"
        case .restorePointMade?: return "clock.arrow.circlepath"
        case .restored?: return "arrow.uturn.backward"
        case .copied?: return "plus.square.on.square"
        case .cookiesRecovered?, .cookiesRestored?: return "clock.arrow.circlepath"
        case nil: return "circle"
        }
    }

    /// The event in the person's language, its detail (kept as written: a count, a name, an IP)
    /// put in.
    static func text(_ event: ProfileJournal.Event) -> String {
        let detail = event.detail
        func with(_ key: String, _ plain: String) -> String {
            detail.isEmpty ? L(plain) : String(format: L(key), detail)
        }
        switch event.known {
        case .launched?: return L("journal.launched")
        case .warmedUp?: return with("journal.warmedUp", "journal.warmedUp.plain")
        case .cookiesImported?: return with("journal.cookiesImported", "journal.cookiesImported.plain")
        case .proxyChanged?: return with("journal.proxyChanged", "journal.proxyChanged.plain")
        case .ipChanged?: return with("journal.ipChanged", "journal.ipChanged.plain")
        case .restorePointMade?: return with("journal.restorePointMade", "journal.restorePointMade.plain")
        case .restored?: return with("journal.restored", "journal.restored.plain")
        case .copied?: return with("journal.copied", "journal.copied.plain")
        case .cookiesRecovered?: return with("journal.cookiesRecovered", "journal.cookiesRecovered.plain")
        case .cookiesRestored?: return with("journal.cookiesRestored", "journal.cookiesRestored.plain")
        case nil: return L("journal.other")
        }
    }
}

/// Keep the list and confirmation in agreement, including points made by older versions.
struct RestorePointDetails: View {
    let point: RestorePoint
    var isPrevious = false

    var title: String {
        if isPrevious { return L("restorePoints.previous") }
        if !point.name.isEmpty { return point.name }
        if point.kind == .beforeRestore { return L("restorePoints.beforeRestore") }
        return point.createdAt.shown(date: .abbreviated, time: .standard)
    }

    private var dateAndSize: String {
        let size = point.bytes.formatted(.byteCount(style: .file).locale(Localization.locale))
        return point.createdAt.shown(date: .abbreviated, time: .standard) + " · " + size
    }

    private var contents: String {
        let files = Set(point.files)
        guard !files.isEmpty else { return L("restorePoints.contents.empty") }
        var parts: [String] = []
        if files.contains("tabs.bin") { parts.append(L("restorePoints.contents.tabs")) }
        if files.contains("history.bin") { parts.append(L("restorePoints.contents.history")) }
        if files.contains("webdata.pbsa") { parts.append(L("restorePoints.contents.sites")) }
        if files.contains("safarihome.pbsa") { parts.append(L("restorePoints.contents.safari")) }
        if files.contains(where: { $0.contains("cookies") || $0.hasPrefix("cookie-") }) {
            parts.append(L("restorePoints.contents.cookies"))
        }
        return parts.joined(separator: " · ")
    }

    func confirmation(lastSlot: Bool) -> String {
        var lines = [dateAndSize, contents]
        if !point.files.isEmpty {
            lines.append(point.hasChecksums ? L("restorePoints.check") : L("restorePoints.legacy"))
            lines.append(L("restorePoints.restore.message"))
        }
        lines.append(lastSlot ? L("restorePoints.lastRestore") : L("restorePoints.undo"))
        return lines.joined(separator: "\n\n")
    }

    var removal: String {
        var lines = [dateAndSize, contents]
        if isPrevious { lines.append(L("restorePoints.remove.previous")) }
        lines.append(L("restorePoints.remove.message"))
        return lines.joined(separator: "\n\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if isPrevious {
                Text(L("restorePoints.previous")).font(.lumenLabel).foregroundStyle(Theme.textPrimary)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.previousPoint(point.id)))
                    #endif
            } else if !point.name.isEmpty || point.kind == .beforeRestore {
                Text(title).font(.lumenBody).foregroundStyle(Theme.textPrimary).lineLimit(1)
            }
            Text(dateAndSize).font(.lumenBody).foregroundStyle(Theme.textPrimary)
            Text(contents).font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
