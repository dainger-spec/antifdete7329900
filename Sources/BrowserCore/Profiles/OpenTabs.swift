import Foundation

/// The most recently saved tabs of a profile, window by window, for its next start to open
/// again (the app's Settings → Startup → restore tabs).
///
/// This Mac's only — never synced, never exported — and encrypted with the profile's key
/// (`tabs.bin`, `ProfileRepository.saveOpenTabs`). Only web addresses are kept (http and https),
/// and only so many: what was open, nothing of the pages themselves.
public struct OpenTabs: Codable, Equatable, Sendable {
    public static let maximumWindows = 20
    /// The original 20 × 100 resource budget, shared by all windows.
    public static let maximumTotalTabs = 2_000

    public struct Window: Codable, Equatable, Sendable {
        public var tabs: [URL]
        /// The tab that was shown, an index into `tabs`.
        public var selected: Int

        public init(tabs: [URL], selected: Int = 0) {
            self.tabs = tabs
            self.selected = selected
        }

        /// Prioritise the visible page and its neighbours without moving any tabs.
        /// Safari may have created only a prefix of the strip. Keep duplicate
        /// addresses distinct by returning positions, never a set of URLs.
        public func loadOrder(restoredCount: Int) -> [Int] {
            let count = min(tabs.count, restoredCount)
            guard count > 0 else { return [] }
            let front = min(max(selected, 0), count - 1)
            var order = [front]
            order.reserveCapacity(count)
            for distance in 1..<count {
                if front + distance < count { order.append(front + distance) }
                if front >= distance { order.append(front - distance) }
            }
            return order
        }
    }

    var format = 1
    public private(set) var windows: [Window]
    public var pageCount: Int { windows.reduce(0) { $0 + $1.tabs.count } }
    public var savedAt: Date

    /// Filter before allocating space, so empty windows and internal pages
    /// never displace web pages. Keep duplicates and preserve the selection.
    public init(windows: [Window], savedAt: Date = Date()) {
        self.savedAt = savedAt
        var kept: [Window] = []
        for window in windows {
            var pages = Window(tabs: [])
            for (index, url) in window.tabs.enumerated() where Self.isRestorable(url) {
                if index == window.selected { pages.selected = pages.tabs.count }
                pages.tabs.append(url)
            }
            guard !pages.tabs.isEmpty else { continue }
            kept.append(pages)
            if kept.count == Self.maximumWindows { break }
        }
        // Only oversized sessions need quotas. Small windows get their full
        // size first, leaving the rest for larger ones without reordering.
        if kept.reduce(0, { $0 + $1.tabs.count }) > Self.maximumTotalTabs {
            var remaining = Self.maximumTotalTabs
            let order = kept.indices.sorted { kept[$0].tabs.count < kept[$1].tabs.count }
            for (offset, index) in order.enumerated() {
                let limit = remaining / (order.count - offset)
                let window = kept[index]
                if window.tabs.count > limit {
                    // Keep the selected page even when it lies beyond the cut.
                    var pages = Array(window.tabs.prefix(limit))
                    if window.selected >= limit { pages[limit - 1] = window.tabs[window.selected] }
                    kept[index] = Window(tabs: pages, selected: min(window.selected, limit - 1))
                }
                remaining -= kept[index].tabs.count
            }
        }
        self.windows = kept
    }

    /// An address a start can open again: a web page, not a file, a script or an internal page.
    public static func isRestorable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    private enum CodingKeys: String, CodingKey {
        case format, windows, savedAt
    }

    /// What was stored is filtered again: a file is never trusted to hold only what this build
    /// would have written.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let windows = try c.decodeIfPresent([Window].self, forKey: .windows) ?? []
        self.init(windows: windows, savedAt: try c.decodeIfPresent(Date.self, forKey: .savedAt) ?? Date(timeIntervalSince1970: 0))
        format = try c.decodeIfPresent(Int.self, forKey: .format) ?? 1
    }
}

/// One tab as a browser window's chrome names it — which window it is in, the page it shows and
/// whether it is the one in front — for `OpenTabs.windows(of:)`. Safari's window, hosted in a
/// profile's process, hands its tabs out as one list for every window; our own windows know theirs.
public struct ObservedTab: Equatable, Sendable {
    /// The window the tab is in: any number that the tabs of one window share.
    public var window: Int
    /// The tab's page; nil for a tab without one (the start page, an empty tab).
    public var url: URL?
    public var isSelected: Bool

    public init(window: Int, url: URL?, isSelected: Bool = false) {
        self.window = window
        self.url = url
        self.isSelected = isSelected
    }
}

extension OpenTabs {
    /// What stands for a tab without a page while a window is put together: never kept (`init`).
    static let noPage = URL(string: "about:blank")!

    /// `tabs` window by window: the windows in the order their first tab comes, each with its tabs
    /// in the order given and the one shown. A tab without a page keeps its place until the pages
    /// are filtered (`init(windows:)`), so the tab shown stays the right one.
    public static func windows(of tabs: [ObservedTab]) -> [Window] {
        // Mutate each strip in place. Copying a Window out of a dictionary
        // before appending can copy its entire array on every observed tab.
        var windows: [Window] = []
        var indexByWindow: [Int: Int] = [:]
        for tab in tabs {
            let index = indexByWindow[tab.window] ?? windows.count
            if index == windows.count {
                indexByWindow[tab.window] = index
                windows.append(Window(tabs: []))
            }
            if tab.isSelected { windows[index].selected = windows[index].tabs.count }
            windows[index].tabs.append(tab.url ?? noPage)
        }
        return windows
    }

    /// How a window whose tab `current` is shown gets to tab `wanted` with the two commands every
    /// browser has — next tab and previous tab, which go round — in the fewest presses: how many,
    /// and whether they are "next". Nothing to press for one tab, the tab already shown, or an
    /// index the window does not have.
    public static func selectionSteps(from current: Int, to wanted: Int, count: Int) -> (presses: Int, forward: Bool) {
        guard count > 1, (0..<count).contains(current), (0..<count).contains(wanted), current != wanted else { return (0, true) }
        let forward = (wanted - current + count) % count
        let backward = count - forward
        return forward <= backward ? (forward, true) : (backward, false)
    }
}
