import AppKit
import BrowserCore
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// The app's settings, in one window (⌘, or the gear in the Profiles window): a section per subject
/// in three groups — the app, network and data, more — and every setting with a sentence on what it
/// does and when that takes effect (the design's Settings). Sync, WebRTC through the proxy, the
/// master password and the automation API are sections here too; their sheets in the Profiles
/// window's ⋯ show the same.
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    /// The page shown: the one the window was last left on (it opened on Startup every time),
    /// unless whoever opens it names one.
    @State var section: SettingsSection = SettingsView.lastSection
    /// The screenshots' updater, in place of the app's (`--render-ui-snapshots`).
    var previewUpdater: AppUpdater?
    var writeReport: @MainActor (String) -> Bool = { copyReport($0, to: .general) }

    static func copyReport(_ text: String, to board: NSPasteboard) -> Bool {
        board.clearContents()
        return board.setString(text, forType: .string)
    }

    /// The account page's license, for the UI snapshots; the app's own otherwise.
    var previewLicense: LicenseModel?
    /// What is typed into the search field (`SettingsSearch`); the screenshots give one.
    @State var search = ""
    /// A setting asked for from elsewhere (the command palette), by its row's title: marked on its
    /// page until another page is chosen or something is typed into the search.
    @State private var revealed: String? = nil
    @State private var beforeSearch: SettingsSection?

    // Only an edit from the search field cancels a requested highlight.
    // Clearing the query for a ⌘K jump must keep its new destination.
    private var searchInput: Binding<String> {
        Binding(get: { search }, set: { value in
            if search.isEmpty && !value.isEmpty { beforeSearch = section }
            if value.isEmpty { beforeSearch = nil }
            revealed = nil
            search = value
        })
    }

    static let size = CGSize(width: 1000, height: 700)
    static let sidebarWidth: CGFloat = 248

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Theme.divider).frame(width: 1)
            // The page scrolls below the title bar's band, beside the search field: a scroll view
            // that reaches under the title bar gets macOS 26's edge effect there, which a window's
            // picture does not draw — the whole page came out empty in CI run 557, as the
            // inspector had in 555 (ProfilesScreen.inspectorTop).
            ScrollViewReader { scroller in
                ScrollView {
                    pane
                        .environment(\.settingsFound, found)
                        .frame(maxWidth: 640, alignment: .leading)
                        .padding(.horizontal, 56)
                        .padding(.bottom, 40)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                // The setting that was looked for comes into view, on a page longer than the window.
                .onAppear { reveal(found, with: scroller) }
                .onChange(of: found) { _, title in reveal(title, with: scroller) }
            }
            .padding(.top, ProfilesScreen.inspectorTop)
            .id(section)
        }
        // The window's whole content area, not a fixed 1000 × 700 in it: with the title bar made
        // transparent (fullSizeContentView, PrivacyBrowserApp) the area grows by the bar's height,
        // and a fixed frame left a band of the window's own grey at the foot (the owner, 1 November).
        .frame(minWidth: Self.size.width, idealWidth: Self.size.width, maxWidth: .infinity,
               minHeight: Self.size.height, idealHeight: Self.size.height, maxHeight: .infinity)
        .background(Theme.backdrop.ignoresSafeArea())
        .ignoresSafeArea(.container, edges: .top)
        .environment(\.colorScheme, .dark)
        .tint(Theme.accentFill)
        // A section asked for from elsewhere (the command palette), and a setting on it.
        .onReceive(model.$settingsSection.compactMap { $0 }) { requested in
            section = requested
            search = ""
            beforeSearch = nil
            revealed = model.settingsReveal
            model.settingsSection = nil
            model.settingsReveal = nil
        }
        .onChange(of: section) { _, shown in Self.lastSection = shown }
    }

    /// Where the page last shown is kept: this Mac's preferences, as the app's other settings.
    static let lastSectionKey = "PBSettingsLastSection"

    static var lastSection: SettingsSection {
        get { UserDefaults.standard.string(forKey: lastSectionKey).flatMap(SettingsSection.init(rawValue:)) ?? .startup }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: lastSectionKey) }
    }

    /// The pages the sidebar lists: all of them, or those that answer the search, each with the
    /// setting found on it.
    private var hits: [SettingsSearch.Hit] { SettingsSearch.hits(search) }

    private var isSearching: Bool { !TextSearch.words(search).isEmpty }

    /// The setting to mark on the page shown: the one the search found there, or the one asked for.
    private var found: String? {
        isSearching ? hits.first { $0.section == section }?.setting : revealed
    }

    private func reveal(_ title: String?, with scroller: ScrollViewProxy) {
        guard title != nil else { return }
        // After the page has laid out its rows.
        DispatchQueue.main.async { scroller.scrollTo(FoundSettingMark.anchor, anchor: .center) }
    }

    private func choose(_ item: SettingsSection) {
        revealed = nil
        section = item
    }

    private var sidebar: some View {
        let shown = hits
        return VStack(alignment: .leading, spacing: 2) {
            // The window's traffic lights sit in this band.
            Color.clear.frame(height: 40)
            LumenSearchField(text: searchInput, prompt: L("settings.search"))
                #if DEBUG
                .background(SettingsFlowCheck.mark(.settingsSearch))
                #endif
                .onKeyPress(.escape) {
                    guard !search.isEmpty else { return .ignored }
                    if let previous = beforeSearch { section = previous }
                    searchInput.wrappedValue = ""
                    return .handled
                }
                .padding(.bottom, 8)
                // Return: the page that answers best.
                .onSubmit {
                    if isSearching, let best = SettingsSearch.best(shown) { section = best.section }
                }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(SettingsSection.Group.allCases, id: \.self) { group in
                        let items = shown.filter { $0.section.group == group }
                        if !items.isEmpty {
                            Text(group.title)
                                .lumenCaps()
                                .padding(.leading, 10)
                                .padding(.top, 18)
                                .padding(.bottom, 6)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(items, id: \.section) { item in
                                SettingsSidebarItem(section: item.section, selected: section == item.section,
                                                    found: item.setting) { choose(item.section) }
                            }
                        }
                    }
                    if shown.isEmpty {
                        Text(L("settings.search.none"))
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.textTertiary)
                            .padding(10)
                        Button(L("profiles.search.clear")) { searchInput.wrappedValue = "" }
                            .buttonStyle(.lumenSecondary)
                            .padding(.horizontal, 10)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.clearSettingsSearch))
                            #endif
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .padding(.horizontal, 12)
        .frame(width: Self.sidebarWidth)
        .background(Theme.sidebar)
    }

    @ViewBuilder
    private var pane: some View {
        switch section {
        case .account: AccountSettingsPage(license: previewLicense ?? model.license)
        case .startup: StartupSettings(settings: model.settings)
        case .newProfiles: NewProfileSettings(settings: model.settings)
        case .behavior: BehaviorSettings(settings: model.settings)
        case .appearance: AppearanceSettings()
        case .language: LanguageSettings()
        case .downloads: DownloadSettings(settings: model.settings)
        case .proxies: ProxySettingsPane(settings: model.settings)
        case .webRTC: NetworkGuardSettingsView(embedded: true)
        case .sync: SyncSettingsView(embedded: true)
        case .security: SecuritySettings()
        case .automation: AutomationSettingsView(embedded: true)
        case .shortcuts: ShortcutSettings()
        case .diagnostics: DiagnosticsSettings(writeReport: writeReport)
        case .updates: UpdateSettings(previewUpdater: previewUpdater)
        case .about: AboutSettings()
        }
    }
}

/// One of the settings window's sections (the design's `nav`): its symbol and title, `t2`, white
/// when chosen (on 6.5 % white), a tone of white under the pointer; "new" beside a new section.
/// While the search is used: under the title, the setting it found on that page.
private struct SettingsSidebarItem: View {
    let section: SettingsSection
    let selected: Bool
    var found: String?
    let choose: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 10) {
                Image(systemName: section.symbol)
                    .font(.system(size: 13))
                    .frame(width: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L(section.titleKey))
                        .font(.lumenBody)
                        .lineLimit(1)
                    if let found {
                        Text(found)
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 4)
                if section.isNew { NewBadge() }
            }
            .foregroundStyle(selected || hovered ? Theme.textPrimary : Theme.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: found == nil ? 32 : 46)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Theme.rowSelected : (hovered ? Theme.rowHover : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(Motion.hover(hovered), value: hovered)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// "new", beside a section or a setting the design adds.
struct NewBadge: View {
    var body: some View {
        Text(L("settings.badge.new"))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 7)
            .frame(height: 17)
            .overlay(Capsule().strokeBorder(Theme.edge, lineWidth: 1))
            .fixedSize()
    }
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case account
    case startup, newProfiles, behavior, appearance, language, downloads
    case proxies, webRTC = "webrtc", sync, security
    case automation, shortcuts, diagnostics, updates, about
    var id: String { rawValue }

    /// The sidebar's three groups (the design's): the app, network and data, more.
    enum Group: CaseIterable {
        case app, network, more

        var title: String {
            switch self {
            case .app: return L("settings.group.app")
            case .network: return L("settings.group.network")
            case .more: return L("settings.group.more")
            }
        }

        var sections: [SettingsSection] { SettingsSection.allCases.filter { $0.group == self } }
    }

    var group: Group {
        switch self {
        case .account, .startup, .newProfiles, .behavior, .appearance, .language, .downloads: return .app
        case .proxies, .webRTC, .sync, .security: return .network
        case .automation, .shortcuts, .diagnostics, .updates, .about: return .more
        }
    }

    /// New in this design: said beside it.
    var isNew: Bool { self == .appearance }

    var titleKey: String {
        switch self {
        case .account: return "settings.section.account"
        case .startup: return "settings.section.startup"
        case .newProfiles: return "settings.section.newProfiles"
        case .behavior: return "settings.section.behavior"
        case .appearance: return "settings.section.appearance"
        case .language: return "settings.section.language"
        case .downloads: return "settings.section.downloads"
        case .proxies: return "settings.section.proxies"
        case .webRTC: return "settings.section.webRTC"
        case .sync: return "settings.section.sync"
        case .security: return "settings.section.security"
        case .automation: return "settings.section.automation"
        case .updates: return "settings.section.updates"
        case .shortcuts: return "settings.section.shortcuts"
        case .diagnostics: return "settings.section.diagnostics"
        case .about: return "settings.section.about"
        }
    }

    var symbol: String {
        switch self {
        case .account: return "person.crop.circle"
        case .startup: return "power"
        case .newProfiles: return "person.badge.plus"
        case .behavior: return "macwindow"
        case .appearance: return "circle.lefthalf.filled"
        case .language: return "character.bubble"
        case .downloads: return "arrow.down.circle"
        case .proxies: return "globe"
        case .webRTC: return "dot.radiowaves.left.and.right"
        case .sync: return "arrow.triangle.2.circlepath"
        case .security: return "lock"
        case .automation: return "chevron.left.forwardslash.chevron.right"
        case .updates: return "arrow.down.to.line"
        case .shortcuts: return "keyboard"
        case .diagnostics: return "stethoscope"
        case .about: return "info.circle"
        }
    }
}

// MARK: - Building blocks

/// When a setting takes effect, said under it.
enum SettingEffect {
    /// At once, everywhere it applies.
    case now
    /// For tabs opened from then on.
    case newTabs
    /// When a profile next starts.
    case profileLaunch
    /// When the app next starts.
    case appStart
    /// For profiles created from then on; existing ones keep theirs.
    case newProfiles
    /// Not a choice: how it is, always.
    case always

    var text: String {
        switch self {
        case .now: return L("settings.effect.now")
        case .newTabs: return L("settings.effect.newTabs")
        case .profileLaunch: return L("settings.effect.profileLaunch")
        case .appStart: return L("settings.effect.appStart")
        case .newProfiles: return L("settings.effect.newProfiles")
        case .always: return L("settings.effect.always")
        }
    }

    var symbol: String {
        switch self {
        case .now: return "bolt"
        case .newTabs: return "plus.square.on.square"
        case .profileLaunch: return "arrow.clockwise"
        case .appStart: return "power"
        case .newProfiles: return "person.badge.plus"
        case .always: return "lock"
        }
    }
}

/// A section's page: its title (30 pt, "new" beside a new section), a sentence about it, and its
/// settings one under the other.
struct SettingsPage<Content: View>: View {
    let title: String
    let subtitle: String?
    var isNew = false
    let content: Content

    init(title: String, subtitle: String?, isNew: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.isNew = isNew
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Text(title)
                    .lumenPageTitle()
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if isNew { NewBadge() }
            }
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.top, 18)
        }
    }
}

/// A group of settings in a page, under its caption (the design's "Entry screen", "List and motion").
struct SettingsCaption: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .lumenCaps()
            .padding(.top, 26)
            .padding(.bottom, 12)
            .accessibilityAddTraits(.isHeader)
    }
}

/// "More": what a page explains beyond its settings, shown on demand (the owner: details only when
/// asked for, not a paragraph under every control). A caption-like line with a chevron.
struct SettingsMoreButton: View {
    let title: String
    @Binding var expanded: Bool

    var body: some View {
        Button {
            withAnimation(Theme.appearAnimation) { expanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .lumenCaps()
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 26)
        .padding(.bottom, 12)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(L(expanded ? "settings.more.expanded" : "settings.more.collapsed"))
    }
}

/// One setting (the design's row): its title, a sentence on what it does, when that takes effect,
/// and its control at the right.
struct SettingRow<Control: View>: View {
    let title: String
    let detail: String?
    let effect: SettingEffect?
    let control: Control

    init(_ title: String, detail: String?, effect: SettingEffect?, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.effect = effect
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.lumenRowTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let effect {
                    Label(effect.text, systemImage: effect.symbol)
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control
        }
        .padding(.vertical, 18)
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .modifier(FoundSettingMark(title: title))
    }
}

/// The same row with more under its title than a sentence (a token, a state in its colour, buttons
/// of their own): the design's row, its line above it, its control at the right.
struct SettingCustomRow<Detail: View, Control: View>: View {
    let title: String
    let effect: SettingEffect?
    let detail: Detail
    let control: Control

    init(_ title: String, effect: SettingEffect? = nil, @ViewBuilder detail: () -> Detail,
         @ViewBuilder control: () -> Control) {
        self.title = title
        self.effect = effect
        self.detail = detail()
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.lumenRowTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                detail
                if let effect {
                    Label(effect.text, systemImage: effect.symbol)
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control
        }
        .padding(.vertical, 18)
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .modifier(FoundSettingMark(title: title))
    }
}

/// A switch for a setting row.
struct SettingSwitch: View {
    @Binding var isOn: Bool
    var label: String

    var body: some View {
        Toggle(label, isOn: $isOn)
            .toggleStyle(LumenSwitchStyle(showsLabel: false))
            .controlSize(.small)
    }
}

/// A sentence for a whole section (where its settings do not reach, say).
struct SettingsNote: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "info.circle")
            .font(.lumenSecondary)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.raisedInset))
            .padding(.top, 12)
    }
}

// MARK: - Diagnostics

/// Keep local profile names out of both support exports. Inspect only on demand.
private struct ArchiveReviewSettings: View {
    let repository: ProfileRepository
    @EnvironmentObject private var model: AppModel
    @State private var request: UUID?
    @State private var review: ArchiveStagingReview?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(L("settings.archiveReview.check")) {
                review = nil
                request = UUID()
            }
            .buttonStyle(.lumenSecondary)
            .disabled(request != nil && review == nil)
            #if DEBUG
            .background(SettingsFlowCheck.mark(.reviewArchives))
            #endif
            if let review {
                Text(String(format: L("settings.archiveReview.count"), review.count, review.profiles.count))
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.archiveCount(review.count)))
                    #endif
                if review.operations > 0 {
                    Text(String(format: L("settings.archiveReview.operations"), review.unfinished, review.staged,
                                review.published, review.uncertain))
                        .fixedSize(horizontal: false, vertical: true)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.archiveUnknown(review.uncertain)))
                        #endif
                    if !review.copies.isEmpty {
                        ArchiveCopyReview(repository: repository, copies: review.copies, profiles: model.profiles)
                            .id(request)
                    } else {
                        SettingsNote(text: L("settings.archiveReview.verify"))
                    }
                }
                if review.incomplete {
                    Text(L("settings.archiveReview.partial")).foregroundStyle(Theme.warning)
                }
                if review.count > 0 || review.operations > 0 {
                    let affected = review.profiles.union(review.journalProfiles)
                    let names = model.profiles.filter { affected.contains($0.id) }.map(\.name)
                    if !names.isEmpty {
                        Text(verbatim: names.joined(separator: ", ")).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if names.count < affected.count { Text(L("settings.archiveReview.unlisted")) }
                    if review.count > 0 { SettingsNote(text: L("settings.archiveReview.found")) }
                }
            } else if request != nil {
                ProgressView().controlSize(.small)
            } else {
                Text(L("settings.archiveReview.hint")).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.lumenSecondary)
        .padding(.top, 12)
        .task(id: request) {
            guard request != nil, review == nil else { return }
            let store = repository
            let worker = Task.detached(priority: .utility) { ArchiveStagingReview.inspect(store) }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled { review = result }
        }
    }
}

/// Results stay in this view and expire when the inventory is refreshed.
/// Only an explicit recheck holds the profile locks during a checksum pass.
private struct ArchiveCopyReview: View {
    let repository: ProfileRepository
    let copies: [ArchiveStagingReview.Copy]
    let profiles: [ProfileSummary]
    @State private var checking: ArchiveStagingReview.Copy?
    @State private var outcome: (UUID, ArchiveStagingReview.Verification)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("settings.archiveReview.choose")).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            let codes = ProfileRowItem.duplicateCodes(profiles)
            let names = Dictionary(uniqueKeysWithValues: profiles.map { profile in
                (profile.id, [profile.name, codes[profile.id]].compactMap { $0 }.joined(separator: " "))
            })
            ForEach(copies) { copy in
                row(copy, name: names[copy.profile])
            }
        }
        .task(id: checking?.id) {
            guard let copy = checking else { return }
            let store = repository
            let worker = Task.detached(priority: .utility) { ArchiveStagingReview.verify(copy, in: store) }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, checking == copy else { return }
            outcome = (copy.id, result)
            checking = nil
        }
    }

    private func row(_ copy: ArchiveStagingReview.Copy, name: String?) -> some View {
        let profile = name ?? L("settings.archiveReview.missing")
        let kind = L(copy.safari ? "settings.archiveReview.safari" : "settings.archiveReview.web")
        let size = copy.bytes.formatted(.byteCount(style: .file, spellsOutZero: false).locale(Localization.locale))
        let date = copy.modified.shown(date: .abbreviated, time: .standard)
        let details = "\(date) · \(size) · \(copy.id.uuidString.prefix(8))"
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "\(profile) · \(kind)").fontWeight(.medium)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: details)
                .foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                .help(Text(verbatim: copy.id.uuidString))
            if checking == copy {
                HStack {
                    ProgressView().controlSize(.small)
                    Button(L("common.cancel")) { checking = nil }.buttonStyle(.lumenSecondary)
                }
            } else {
                Button(L("settings.archiveReview.recheck")) {
                    outcome = nil
                    checking = copy
                }
                .buttonStyle(.lumenSecondary)
                .disabled(checking != nil)
                .accessibilityLabel(Text(verbatim: "\(L("settings.archiveReview.recheck")), \(profile), \(kind), \(details)"))
                #if DEBUG
                .background(SettingsFlowCheck.mark(.archiveRecheck(copy.id)))
                #endif
            }
            if let (id, result) = outcome, id == copy.id {
                message(result).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.raisedInset))
    }

    @ViewBuilder private func message(_ result: ArchiveStagingReview.Verification) -> some View {
        switch result {
        case .matched:
            Label(L("settings.archiveReview.matched"), systemImage: "checkmark.circle")
                #if DEBUG
                .background(SettingsFlowCheck.mark(.archiveMatched))
                #endif
        case .busy:
            Label(L("settings.archiveReview.busy"), systemImage: "clock")
                #if DEBUG
                .background(SettingsFlowCheck.mark(.archiveBusy))
                #endif
        case .unavailable:
            Label(L("settings.archiveReview.changed"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(Theme.warning)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.archiveChanged))
                #endif
        }
    }
}

/// What support needs, without what is the user's: a ZIP saved where the person chooses, and a
/// short report to paste (`Diagnostics`). Nothing is sent.
private struct DiagnosticsSettings: View {
    let writeReport: @MainActor (String) -> Bool
    @EnvironmentObject private var model: AppModel
    @State private var report = ""
    @State private var collecting = false
    @State private var outcome: String?
    /// The ZIP just saved: Show in Finder beside the line that says so.
    @State private var saved: URL?
    @State private var failed = false
    @State private var copied = false
    @State private var copyFailed = false
    @State private var refresh = UUID()

    var body: some View {
        SettingsPage(title: L("settings.section.diagnostics"), subtitle: L("settings.diagnostics.subtitle")) {
            HStack(spacing: 8) {
                Button {
                    collect()
                } label: {
                    Label(L("settings.diagnostics.collect"), systemImage: "archivebox")
                }
                .buttonStyle(.lumenPrimary)
                .disabled(collecting)
                if collecting {
                    ProgressView().controlSize(.small)
                    Text(L("settings.diagnostics.collecting"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.top, 12)
            if let outcome {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(outcome)
                        .font(.lumenSecondary)
                        .foregroundStyle(failed ? Theme.danger : Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    if let saved {
                        Button(L("settings.diagnostics.reveal")) { SystemOpen.revealInFinder([saved]) }
                            .buttonStyle(.lumenSecondary)
                            .controlSize(.small)
                    }
                }
                .padding(.top, 8)
            }
            Text(L("settings.diagnostics.report"))
                .font(.lumenSection)
                .foregroundStyle(Theme.textPrimary)
                .padding(.top, 16)
            ScrollView {
                Text(verbatim: report.isEmpty ? "…" : report) // l10n: the report is for support, in English
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.reportText(report)))
                    #endif
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(height: 190)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.raisedInset))
            .padding(.top, 6)
            HStack(spacing: 10) {
                Button {
                    guard !report.isEmpty else { return }
                    copied = writeReport(report)
                    copyFailed = !copied
                } label: {
                    Label(L(copied ? "settings.diagnostics.copied" : "settings.diagnostics.copy"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.lumenSecondary)
                .disabled(report.isEmpty)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.copyReport))
                #endif
                Button(L("settings.diagnostics.refresh")) {
                    report = ""
                    copied = false
                    copyFailed = false
                    refresh = UUID()
                }
                .buttonStyle(.lumenGhost)
                .disabled(report.isEmpty)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.refreshReport))
                #endif
            }
            .padding(.top, 10)
            if copyFailed {
                Text(L("settings.diagnostics.copyFailed")).font(.lumenSecondary).foregroundStyle(Theme.danger)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.copyRefused))
                    #endif
            }
            SettingsNote(text: L("settings.diagnostics.contents"))
            if let repository = model.repository {
                ArchiveReviewSettings(repository: repository)
                    .id(ObjectIdentifier(repository))
            }
        }
        .task(id: refresh) {
            let text = await Diagnostics.preview(model: model)
            guard !Task.isCancelled else { return }
            report = text
            copied = false
            copyFailed = false
        }
    }

    /// The ZIP, saved where the person chooses.
    private func collect() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Diagnostics.suggestedFileName()
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        collecting = true
        outcome = nil
        saved = nil
        failed = false
        Task {
            do {
                let data = try await Diagnostics.bundle(Diagnostics.snapshot(model: model), manager: model.manager)
                try await Task.detached(priority: .utility) { try data.write(to: url, options: .atomic) }.value
                outcome = String(format: L("settings.diagnostics.saved"), url.lastPathComponent)
                saved = url
            } catch {
                outcome = String(format: L("settings.diagnostics.failed"), errorText(error))
                failed = true
            }
            collecting = false
        }
    }
}

// MARK: - Startup

private struct StartupSettings: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        SettingsPage(title: L("settings.section.startup"), subtitle: L("settings.startup.subtitle")) {
            SettingRow(L("settings.startup.open"), detail: L("settings.startup.open.detail"), effect: .appStart) {
                Picker(L("settings.startup.open"), selection: $settings.startup) {
                    Text(L("settings.startup.open.window")).tag(AppSettings.Startup.profilesWindow)
                    Text(L("settings.startup.open.reopen")).tag(AppSettings.Startup.reopenProfiles)
                }
                .labelsHidden()
                .fixedSize()
            }
            SettingRow(L("settings.startup.restoreTabs"), detail: L(settings.browsing.restoreTabsFrom == nil
                    ? "settings.startup.restoreTabs.detail" : "settings.startup.restoreTabs.newProfiles"), effect: .profileLaunch) {
                SettingSwitch(isOn: $settings.browsing.restoreTabs, label: L("settings.startup.restoreTabs"))
            }
            SettingRow(L("settings.startup.confirmQuit"), detail: L("settings.startup.confirmQuit.detail"), effect: .now) {
                SettingSwitch(isOn: $settings.confirmQuit, label: L("settings.startup.confirmQuit"))
            }
        }
    }
}

// MARK: - New profiles

private struct NewProfileSettings: View {
    @ObservedObject var settings: AppSettings
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var networkGuard = NetworkGuard.shared

    var body: some View {
        SettingsPage(title: L("settings.section.newProfiles"), subtitle: L("settings.newProfiles.subtitle")) {
            SettingRow(L("settings.newProfiles.matchConnection"), detail: L("settings.newProfiles.matchConnection.detail"),
                       effect: .newProfiles) {
                SettingSwitch(isOn: $settings.newProfileMatchesConnection, label: L("settings.newProfiles.matchConnection"))
            }
            SettingRow(L("settings.newProfiles.search"), detail: L("settings.newProfiles.search.detail"), effect: .newProfiles) {
                Picker(L("settings.newProfiles.search"), selection: $settings.newProfileSearchEngine) {
                    ForEach(SearchEngine.allCases, id: \.self) { Text(verbatim: $0.name).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            SettingRow(L("settings.newProfiles.local"), detail: L("settings.newProfiles.local.detail"), effect: .newProfiles) {
                SettingSwitch(isOn: $settings.newProfileBlocksLocalRequests, label: L("settings.newProfiles.local"))
            }
            SettingRow(L("settings.newProfiles.randomWindow"), detail: L("settings.newProfiles.randomWindow.detail"),
                       effect: .newProfiles) {
                SettingSwitch(isOn: $settings.newProfileRandomWindowSize, label: L("settings.newProfiles.randomWindow"))
            }
            SettingRow(L("settings.newProfiles.webRTC"), detail: L("settings.newProfiles.webRTC.detail"), effect: .newProfiles) {
                SettingSwitch(isOn: $settings.newProfileWebRTCAutomatic, label: L("settings.newProfiles.webRTC"))
            }
            // Through a SOCKS5 proxy it needs the network guard: said here, with the way to it.
            if settings.newProfileWebRTCAutomatic, BuildKind.carriesGuard, networkGuard.state != .ready {
                SettingsNote(text: L("settings.newProfiles.webRTC.guard"))
                Button(L("settings.newProfiles.webRTC.guardButton")) { model.settingsSection = .webRTC }
                    .buttonStyle(.link)
                    .foregroundStyle(Theme.accent)
            }
            SettingRow(L("settings.newProfiles.quic"), detail: L("settings.newProfiles.quic.detail"), effect: .always) {
                Text(L("settings.newProfiles.quic.value"))
                    .font(.lumenBody)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

// MARK: - Behavior

private struct BehaviorSettings: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        SettingsPage(title: L("settings.section.behavior"), subtitle: L("settings.behavior.subtitle")) {
            SettingRow(L("settings.behavior.autoFill"), detail: L("settings.behavior.autoFill.detail"), effect: .now) {
                SettingSwitch(isOn: $settings.browsing.passwordAutoFill, label: L("settings.behavior.autoFill"))
            }
            SettingRow(L("settings.behavior.tabsNextToCurrent"), detail: L("settings.behavior.tabsNextToCurrent.detail"), effect: .now) {
                SettingSwitch(isOn: $settings.browsing.newTabsNextToCurrent, label: L("settings.behavior.tabsNextToCurrent"))
            }
            SettingRow(L("settings.behavior.warnClosing"), detail: L("settings.behavior.warnClosing.detail"), effect: .now) {
                SettingSwitch(isOn: $settings.browsing.warnClosingTabs, label: L("settings.behavior.warnClosing"))
            }
            SettingRow(L("settings.behavior.zoom"), detail: L("settings.behavior.zoom.detail"), effect: .newTabs) {
                Picker(L("settings.behavior.zoom"), selection: $settings.browsing.pageZoom) {
                    ForEach(BrowsingPreferences.zoomChoices, id: \.self) { zoom in
                        Text(zoom.formatted(.percent.precision(.fractionLength(0)).locale(Localization.locale))).tag(zoom)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if AppSettings.canChooseProfileProcesses {
                SettingRow(L("settings.behavior.ownProcesses"), detail: L("settings.behavior.ownProcesses.detail"), effect: .profileLaunch) {
                    SettingSwitch(isOn: Binding(get: { settings.profilesInOwnProcesses },
                                                set: { settings.profilesInOwnProcesses = $0 }),
                                  label: L("settings.behavior.ownProcesses"))
                }
            } else {
                SettingRow(L("settings.behavior.ownProcesses"), detail: L("settings.behavior.ownProcesses.sandboxed"), effect: .always) {
                    Text(L("settings.behavior.ownProcesses.off"))
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            SettingRow(L("settings.behavior.dockLetters"), detail: L("settings.behavior.dockLetters.detail"), effect: .now) {
                Picker(L("settings.behavior.dockLetters"), selection: $settings.browsing.dockInitials) {
                    Text(L("settings.behavior.dockLetters.none")).tag(0)
                    ForEach(1...3, id: \.self) { count in Text(verbatim: "\(count)").tag(count) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!settings.profilesInOwnProcesses)
            }
            if AppSettings.canChooseProfileProcesses {
                SettingsNote(text: L("settings.behavior.safariNote"))
            }
        }
    }
}

// MARK: - Proxies

private struct ProxySettingsPane: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        SettingsPage(title: L("settings.section.proxies"), subtitle: L("settings.proxies.subtitle")) {
            SettingRow(L("settings.proxies.list"), detail: L("settings.proxies.list.detail"), effect: nil) {
                Button(L("settings.proxies.list.open")) { model.showProxyList() }
                    .buttonStyle(.lumenSecondary)
                    .disabled(model.proxyList == nil)
            }
            // What can be added, by name — OpenVPN, VLESS, VMess, Trojan, Shadowsocks — so that the
            // search finds it; Add… opens the section's own choices.
            SettingRow(L("settings.proxies.add"), detail: L("settings.proxies.add.detail"), effect: nil) {
                Button(L("settings.proxies.add.open")) { model.requestProxyAdd(ProxyAddRequest()) }
                    .buttonStyle(.lumenSecondary)
                    .disabled(model.proxyList == nil)
            }
            SettingRow(L("settings.proxies.checks"), detail: L("settings.proxies.checks.detail"), effect: .always) {
                Text(L("settings.proxies.checks.value"))
                    .font(.lumenBody)
                    .foregroundStyle(Theme.textSecondary)
            }
            SettingRow(L("settings.proxies.failure"), detail: L("settings.proxies.failure.detail"), effect: .profileLaunch) {
                Picker(L("settings.proxies.failure"), selection: $settings.proxyFailure) {
                    Text(L("settings.proxies.failure.launch")).tag(AppSettings.ProxyFailure.launchAndExplain)
                    Text(L("settings.proxies.failure.doNotLaunch")).tag(AppSettings.ProxyFailure.doNotLaunch)
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}

// MARK: - Downloads

private struct DownloadSettings: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        SettingsPage(title: L("settings.section.downloads"), subtitle: L("settings.downloads.subtitle")) {
            SettingRow(L("settings.downloads.folder"), detail: folderText, effect: .now) {
                HStack(spacing: 8) {
                    if settings.browsing.downloadFolder != nil {
                        Button(L("settings.downloads.folder.default")) { settings.chooseDownloadFolder(nil) }
                            .buttonStyle(.lumenGhost)
                    }
                    Button(L("settings.downloads.folder.choose"), action: chooseFolder)
                        .buttonStyle(.lumenSecondary)
                }
            }
            SettingRow(L("settings.downloads.ask"), detail: L("settings.downloads.ask.detail"), effect: .now) {
                SettingSwitch(isOn: $settings.browsing.askWhereToSave, label: L("settings.downloads.ask"))
            }
            SettingsNote(text: L("settings.downloads.note"))
        }
    }

    /// Where downloads go now.
    private var folderText: String {
        let folder = settings.browsing.downloadFolder.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        return String(format: L("settings.downloads.folder.detail"), folder.path)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L("settings.downloads.folder.choosePrompt")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.chooseDownloadFolder(url)
    }
}

// MARK: - Updates

private struct UpdateSettings: View {
    @EnvironmentObject private var model: AppModel
    var previewUpdater: AppUpdater?

    var body: some View {
        SettingsPage(title: L("settings.section.updates"), subtitle: nil) {
            if let updater = previewUpdater ?? model.updater {
                UpdatesPane(updater: updater)
            } else {
                SettingRow(L("updates.version"), detail: L("updates.unavailable"), effect: nil) {
                    Text(verbatim: UpdatesPane.runningVersion)
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }
}

// MARK: - Shortcuts

/// The app's keyboard shortcuts, as its menus define them.
struct ShortcutSettings: View {
    struct Shortcut: Identifiable {
        let keys: String
        let titleKey: String
        var id: String { titleKey }
    }

    struct ShortcutGroup: Identifiable {
        let titleKey: String
        let shortcuts: [Shortcut]
        var id: String { titleKey }
    }

    static let groups: [ShortcutGroup] = [
        // Every key the app's own commands have, from the table the menus take them from.
        ShortcutGroup(titleKey: "settings.shortcuts.app",
                      shortcuts: AppCommand.allCases.map { Shortcut(keys: $0.keys, titleKey: $0.titleKey) }),
        ShortcutGroup(titleKey: "settings.shortcuts.tabs", shortcuts: [
            Shortcut(keys: "⌘T", titleKey: "menu.newTab"),
            Shortcut(keys: "⇧⌘T", titleKey: "menu.reopenClosedTab"),
            Shortcut(keys: "⌘W", titleKey: "settings.shortcuts.closeTab"),
            Shortcut(keys: "⌃⇥", titleKey: "menu.showNextTab"),
            Shortcut(keys: "⌃⇧⇥", titleKey: "menu.showPreviousTab"),
            Shortcut(keys: "⌘1 – ⌘8", titleKey: "settings.shortcuts.tabN"),
            Shortcut(keys: "⌘9", titleKey: "menu.selectLastTab"),
        ]),
        ShortcutGroup(titleKey: "settings.shortcuts.pages", shortcuts: [
            Shortcut(keys: "⌘L", titleKey: "menu.openLocation"),
            Shortcut(keys: "⌃⌘V", titleKey: "menu.pasteAsTyped"),
            Shortcut(keys: "⌘R", titleKey: "menu.reload"),
            Shortcut(keys: "⌘[", titleKey: "menu.back"),
            Shortcut(keys: "⌘]", titleKey: "menu.forward"),
            Shortcut(keys: L("settings.shortcuts.commandClick"), titleKey: "settings.shortcuts.backgroundTab"),
        ]),
        ShortcutGroup(titleKey: "settings.shortcuts.library", shortcuts: [
            Shortcut(keys: "⌘D", titleKey: "menu.bookmarkThisPage"),
            Shortcut(keys: "⌥⌘B", titleKey: "menu.showAllBookmarks"),
            Shortcut(keys: "⌘Y", titleKey: "menu.showHistory"),
        ]),
    ]

    var body: some View {
        SettingsPage(title: L("settings.section.shortcuts"), subtitle: L("settings.shortcuts.subtitle")) {
            ForEach(Self.groups) { group in
                Text(L(group.titleKey))
                    .font(.lumenSection)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.top, 16)
                    .padding(.bottom, 4)
                ForEach(group.shortcuts) { shortcut in
                    HStack(spacing: 16) {
                        Text(L(shortcut.titleKey))
                            .font(.lumenBody)
                            .foregroundStyle(Theme.textSecondary)
                        Spacer(minLength: 12)
                        Text(verbatim: shortcut.keys)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Theme.raisedInset))
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                }
            }
            SettingsNote(text: L("settings.shortcuts.safariNote"))
        }
    }
}

// MARK: - About

private struct AboutSettings: View {
    var body: some View {
        SettingsPage(title: L("settings.section.about"), subtitle: nil) {
            HStack(spacing: 14) {
                if let icon = AppIcon.image(pixels: 128) {
                    Image(nsImage: NSImage(cgImage: icon, size: NSSize(width: 64, height: 64)))
                        .interpolation(.high)
                        .frame(width: 64, height: 64)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: Self.appName)
                        .font(.lumenSheetTitle)
                        .foregroundStyle(Theme.textPrimary)
                    Text(String(format: L("settings.about.version"), UpdatesPane.runningVersion))
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textSecondary)
                        .textSelection(.enabled)
                }
            }
            .padding(.vertical, 12)
            ForEach(Self.facts) { fact in
                HStack(spacing: 16) {
                    Text(fact.name).font(.lumenBody).foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 12)
                    Text(verbatim: fact.value).font(.lumenBody).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                }
                .padding(.vertical, 5)
            }
            if let engines = EngineWarning.current {
                VStack(alignment: .leading, spacing: 6) {
                    Label(L("engines.about.title"), systemImage: "exclamationmark.triangle.fill")
                        .font(.lumenLabel)
                        .foregroundStyle(Theme.warning)
                    ForEach(EngineWarning.aboutParagraphs(engines), id: \.self) { paragraph in
                        Text(paragraph)
                            .font(.lumenBody)
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                .padding(.top, 12)
                .accessibilityElement(children: .combine)
            }
            if !Self.links.isEmpty {
                HStack(spacing: 16) {
                    ForEach(Self.links) { link in
                        // Through the app's one place for what it hands the system (SystemOpen).
                        Button(link.name) { SystemOpen.openWebsite(link.url) }
                            .buttonStyle(.plain)
                            .font(.lumenLabel)
                            .foregroundStyle(Theme.accent)
                            .accessibilityAddTraits(.isLink)
                    }
                }
                .padding(.top, 14)
            }
        }
    }

    struct Fact: Identifiable {
        let name: String
        let value: String
        var id: String { name }
    }

    struct WebLink: Identifiable {
        let name: String
        let url: URL
        var id: String { name }
    }

    static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Lumen" // l10n: not text
    }

    /// What the app runs on: this Mac's system, its Safari and WebKit, and how the app is built.
    static var facts: [Fact] {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        var facts = [Fact(name: L("settings.about.macOS"), value: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"),
                     Fact(name: L("settings.about.safari"), value: HostSafari.declared.sharesEngine ? HostSafari.version
                            : String(format: L("settings.about.safari.ownEngine"), HostSafari.app?.version ?? "?", HostSafari.version))]
        if let webKit = Bundle(for: WKWebView.self).object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            facts.append(Fact(name: L("settings.about.webKit"), value: webKit))
        }
        facts.append(Fact(name: L("settings.about.build"),
                          value: L(AppEnvironment.isSandboxed ? "settings.about.build.sandboxed" : "settings.about.build.unsandboxed")))
        return facts
    }

    /// The links a release names in its Info.plist (`PBWebsiteURL`, `PBSupportURL`); a build
    /// without them shows none.
    static var links: [WebLink] {
        var links: [WebLink] = []
        if let url = BuildLinks.website { links.append(WebLink(name: L("settings.about.website"), url: url)) }
        if let url = BuildLinks.support { links.append(WebLink(name: L("settings.about.support"), url: url)) }
        return links
    }
}

/// Both About and the installer notice use the links supplied with this build.
enum BuildLinks {
    static var website: URL? { link("PBWebsiteURL") }
    static var support: URL? { link("PBSupportURL") }

    private static func link(_ key: String) -> URL? {
        guard let text = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              let url = URL(string: text), url.scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }
}
