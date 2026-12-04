import AppKit
import BrowserCore
import SwiftUI

/// What a browser window's own chrome shows about its profile: the chip in the toolbar (glyph,
/// name, the flag of where it exits) and the start page of an empty tab (favourites, recently
/// visited pages, the proxy it goes through). `BrowserWindowController` fills it from its session
/// and library and keeps it current.
@MainActor
final class BrowserChromeModel: ObservableObject {
    struct Site: Identifiable, Equatable {
        let id: String
        let title: String
        let url: URL
        var visitedAt: Date?

        var host: String { url.host ?? url.absoluteString }
    }

    let profileName: String
    let profileID: UUID
    /// How the profile's glyph looks (`ProfileConfiguration.avatar`).
    let avatar: ProfileAvatarStyle?
    @Published var exit: ProfileExit
    @Published var favorites: [Site] = []
    @Published var recents: [Site] = []

    init(profileName: String, profileID: UUID, exit: ProfileExit, avatar: ProfileAvatarStyle? = nil) {
        self.profileName = profileName
        self.profileID = profileID
        self.exit = exit
        self.avatar = avatar
    }

    /// Whose window this is and where it exits, in words: the chip's tooltip and what VoiceOver
    /// reads of it, in a window of ours and in Safari's alike.
    var summary: String {
        switch exit {
        case .direct:
            return String(format: L("chip.direct"), profileName)
        case .privateRelay:
            return profileName + " · " + L("connection.privateRelay")
        case let .proxy(endpoint, code?):
            return String(format: L("chip.exits"), profileName, CountryNames.name(for: code), endpoint)
        case let .proxy(endpoint, nil):
            return String(format: L("chip.proxy"), profileName, endpoint)
        case .unreadable:
            // Not for a window: a profile whose settings cannot be read does not start.
            return profileName
        }
    }

    /// Top-level bookmarks (the favourites bar's) and the latest web pages from history.
    func update(bookmarks: [Bookmark], history: [HistoryEntry]) {
        favorites = bookmarks.filter { $0.folder == nil }.compactMap { bookmark in
            guard let url = Self.webURL(bookmark.url) else { return nil }
            return Site(id: bookmark.id.uuidString, title: bookmark.title.isEmpty ? (url.host ?? bookmark.url) : bookmark.title,
                        url: url)
        }
        .prefix(12).map { $0 }
        recents = history.compactMap { entry in
            guard let url = Self.webURL(entry.url) else { return nil }
            return Site(id: entry.url, title: entry.title.isEmpty ? (url.host ?? entry.url) : entry.title, url: url,
                        visitedAt: entry.lastVisitedAt)
        }
        .prefix(5).map { $0 }
    }

    private static func webURL(_ string: String) -> URL? {
        guard let url = URL(string: string), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
}

// MARK: - Toolbar chip

/// The profile chip in a browser window's toolbar: its glyph and name and, through a proxy, the
/// flag of the country it exits in (a network symbol while that is unknown).
struct ProfileChipView: View {
    @ObservedObject var model: BrowserChromeModel

    var body: some View {
        HStack(spacing: 6) {
            ProfileAvatar(name: model.profileName, id: model.profileID, size: 16, style: model.avatar)
            Text(model.profileName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ProfileWindowTheme.textPrimary)
                .lineLimit(1)
            if case let .proxy(_, code) = model.exit {
                Rectangle().fill(ProfileWindowTheme.strongBorder).frame(width: 1, height: 12)
                if let code {
                    CountryFlag(code: code, size: 12)
                } else {
                    Image(systemName: "network")
                        .font(.system(size: 10))
                        .foregroundStyle(ProfileWindowTheme.textSecondary)
                }
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: ProfileWindowTheme.controlRadius, style: .continuous).fill(ProfileWindowTheme.accentTint))
        .fixedSize()
        .help(model.summary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(model.summary))
        .environment(\.colorScheme, .dark)
    }
}

/// A profile's identity and connection in Safari's toolbar. The avatar is the one in the profile list.
struct SafariProfileMarkerView: View {
    @ObservedObject var model: BrowserChromeModel

    var compact = false
    var showsDisclosure = false
    var expanded = false

    /// The widest the chip gets, and its height: well inside Safari's toolbar (52 pt).
    static let maximumWidth: CGFloat = 190
    static let height: CGFloat = 28

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        HStack(spacing: 6) {
            ProfileAvatar(name: model.profileName, id: model.profileID, size: 20, style: model.avatar)
                .fixedSize()
            if !compact {
                Text(verbatim: model.profileName)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(-1)
            }
            if case let .proxy(_, code) = model.exit {
                if let code {
                    CountryFlag(code: code, size: 14)
                        .fixedSize()
                } else {
                    Image(systemName: "network")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            if showsDisclosure && !compact {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(expanded ? Theme.textPrimary : Theme.textSecondary)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
                    .fixedSize()
            }
        }
        .padding(.leading, 5)
        .padding(.trailing, compact ? 5 : 9)
        .frame(height: Self.height)
        .frame(maxWidth: Self.maximumWidth)
        .fixedSize()
        .background(shape.fill(expanded ? Theme.controlHover : Theme.controlFill))
        .overlay(shape.strokeBorder(expanded ? Theme.strongBorder : .clear, lineWidth: 1))
        .help(model.summary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(model.summary))
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - A page that stopped

/// Over a tab whose page's process kept ending (`BrowserTab.pageStopped`): what happened, and
/// Reload. Native, like the start page: nothing of it is web content, and showing it needs no
/// process of the page's — the one thing that keeps failing.
struct StoppedPageView: View {
    var reload: () -> Void = {}

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(ProfileWindowTheme.warning)
                .accessibilityHidden(true)
            Text(L("tab.stopped.title"))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(ProfileWindowTheme.textPrimary)
                .multilineTextAlignment(.center)
            Text(L("tab.stopped.body"))
                .font(.system(size: 13))
                .foregroundStyle(ProfileWindowTheme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
            // ⌘R is the menu's Reload, which does the same (BrowserWindowController.reload).
            Button(L("tab.stopped.reload"), action: reload)
                .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ProfileWindowTheme.surface)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Start page

/// What an empty tab shows instead of a blank page: the Lumen lockup, a search field, the
/// profile's favourites and recently visited pages and — through a proxy — where it exits. A
/// native view laid over the tab's web view: none of it is web content, so pages never see it.
struct StartPageView: View {
    @ObservedObject var model: BrowserChromeModel
    var open: (URL) -> Void = { _ in }
    var submit: (String) -> Void = { _ in }
    @State private var query = ""

    static let tile = CGSize(width: 104, height: 84)
    static let gap: CGFloat = 16

    /// Six tiles across, fewer in a narrow window.
    static func columns(for width: CGFloat) -> Int {
        max(2, min(6, Int((width - 32 + gap) / (tile.width + gap))))
    }

    static func contentWidth(columns: Int) -> CGFloat {
        CGFloat(columns) * tile.width + CGFloat(columns - 1) * gap
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            GeometryReader { proxy in
                let columns = Self.columns(for: proxy.size.width)
                let width = Self.contentWidth(columns: columns)
                ScrollView {
                    VStack(spacing: 0) {
                        LumenBrandLockup.large
                            .padding(.top, proxy.size.height > 560 ? 96 : 48)
                            .padding(.bottom, 28)
                        searchField
                            .frame(width: min(520, width))
                            .padding(.bottom, 44)
                        VStack(alignment: .leading, spacing: 32) {
                            if !model.favorites.isEmpty { favorites(columns: columns) }
                            if !model.recents.isEmpty { recents }
                            if model.favorites.isEmpty && model.recents.isEmpty {
                                Text(L("start.empty"))
                                    .font(.lumenBody)
                                    .foregroundStyle(ProfileWindowTheme.textTertiary)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .frame(width: width, alignment: .leading)
                        .padding(.bottom, 72)
                    }
                    .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.never)
            }
            if model.exit != .direct && model.exit != .unreadable {
                ExitPill(exit: model.exit).padding(16)
            }
        }
        .background(ProfileWindowTheme.surface)
        .environment(\.colorScheme, .dark)
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14))
                .foregroundStyle(ProfileWindowTheme.textTertiary)
            TextField(text: $query, prompt: Text(verbatim: "")) {
                Text(L("toolbar.address.placeholder"))
            }
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .overlay(alignment: .leading) {
                if query.isEmpty {
                    // Lumen's placeholder: macOS draws an unfocused field's prompt almost as bright as text.
                    Text(L("toolbar.address.placeholder"))
                        .font(.system(size: 14))
                        .foregroundStyle(ProfileWindowTheme.textTertiary)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onSubmit {
                let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                submit(text)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ProfileWindowTheme.field))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(ProfileWindowTheme.fieldBorder, lineWidth: 1))
    }

    private func favorites(columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("start.favorites"))
                .font(.lumenSection)
                .foregroundStyle(ProfileWindowTheme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.tile.width), spacing: Self.gap), count: columns),
                      alignment: .leading, spacing: Self.gap) {
                ForEach(model.favorites) { site in
                    FavoriteTile(site: site) { open(site.url) }
                }
            }
        }
    }

    private var recents: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("start.recents"))
                .font(.lumenSection)
                .foregroundStyle(ProfileWindowTheme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(model.recents) { site in
                    RecentRow(site: site) { open(site.url) }
                        .overlay(alignment: .bottom) { Rectangle().fill(ProfileWindowTheme.divider).frame(height: 1) }
                }
            }
        }
    }
}

private struct FavoriteTile: View {
    let site: BrowserChromeModel.Site
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                SiteGlyph(host: site.host, size: 28)
                Text(site.title)
                    .font(.lumenSecondary)
                    .foregroundStyle(ProfileWindowTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 8)
            }
            .frame(width: StartPageView.tile.width, height: StartPageView.tile.height)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovered ? ProfileWindowTheme.raised : ProfileWindowTheme.card))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(ProfileWindowTheme.hairline, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(ProfileWindowTheme.hoverAnimation, value: hovered)
        .help(site.url.absoluteString)
    }
}

private struct RecentRow: View {
    let site: BrowserChromeModel.Site
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                SiteGlyph(host: site.host, size: 16)
                Text(site.title)
                    .font(.lumenBody)
                    .foregroundStyle(ProfileWindowTheme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 16)
                Text(site.host)
                    .font(.lumenSecondary)
                    .foregroundStyle(ProfileWindowTheme.textTertiary)
                    .lineLimit(1)
                if let date = site.visitedAt {
                    Text(Self.when(date))
                        .font(.lumenSecondary)
                        .foregroundStyle(ProfileWindowTheme.textTertiary)
                        .monospacedDigit()
                        .frame(minWidth: 64, alignment: .trailing)
                }
            }
            .padding(.horizontal, 4)
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .profileWindowHoverHighlight(cornerRadius: ProfileWindowTheme.controlRadius)
        .help(site.url.absoluteString)
    }

    /// The time today, else how long ago.
    static func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.shown(date: .omitted, time: .shortened)
            : date.shownRelative
    }
}

/// A site's initial on a flat tint chosen from its host (no favicons are fetched: that would be a
/// request the page did not make).
struct SiteGlyph: View {
    let host: String
    var size: CGFloat = 16

    var body: some View {
        let colors = ProfileAvatar.colors(forKey: host)
        Text(initial)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(Color(hex: colors.text))
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).fill(Color(hex: colors.fill)))
            .accessibilityHidden(true)
    }

    private var initial: String {
        let name = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return name.first.map { String($0).uppercased() } ?? "·"
    }
}

/// "Through the profile's proxy · Germany", bottom left of the start page.
struct ExitPill: View {
    let exit: ProfileExit

    var body: some View {
        HStack(spacing: 6) {
            switch exit {
            case let .proxy(_, code?):
                CountryFlag(code: code, size: 12)
                Text(String(format: L("start.exit"), CountryNames.name(for: code)))
            case let .proxy(endpoint, nil):
                Image(systemName: "network").font(.system(size: 11))
                Text(String(format: L("start.exit"), endpoint))
            case .privateRelay:
                Image(systemName: "icloud")
                Text(L("profiles.exit.relayCheck"))
            case .direct, .unreadable:
                EmptyView()
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(ProfileWindowTheme.accent)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Capsule().fill(ProfileWindowTheme.accentTint))
        .accessibilityElement(children: .combine)
    }
}
