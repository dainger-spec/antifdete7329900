#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    /// A real encrypted index and an offscreen manager window. Poll for the
    /// destination row, not a fixed delay included in the reported latency.
    static func checkCatalogue(_ model: AppModel, ids: [UUID], count: Int) async throws -> NSWindow {
        guard let repository = model.repository, (50...1000).contains(count) else {
            throw Failure(reason: "Invalid catalogue size")
        }
        let plain = ProfileConfiguration(matchProxyLocation: false)
        for index in ids.count..<count {
            let name = index == count - 1 ? "Zebra" : index == count - 2 ? "window 1" : "Studio \(index)"
            try repository.create(name: name, configuration: plain)
        }
        model.refresh()
        var collision = Array(model.profiles.prefix(2))
        collision[0].id = UUID(uuidString: "ABCDEF01-0000-4000-8000-000000000000")!
        collision[1].id = UUID(uuidString: "ABCDEF02-0000-4000-8000-000000000000")!
        collision[1].name = collision[0].name
        try require(Set(ProfileRowItem.duplicateCodes(collision).values) == ["#ABCDEF01", "#ABCDEF02"], "Short code collision")
        let codes = ProfileRowItem.duplicateCodes(model.profiles)
        guard let code = codes[ids[0]], let other = codes.keys.first(where: { $0 != ids[0] }), codes.count == 2, Set(codes.values).count == 2,
              let last = model.profiles.first(where: { $0.name == "Zebra" })?.id else {
            throw Failure(reason: "Ambiguous names")
        }
        try require(ProfileRowItem.duplicateCodes(model.profiles.reversed()) == codes, "Code changed after sort")
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        let start = now()
        let window = host(ProfileListView().environmentObject(model), size: CGSize(width: 1024, height: 640))
        func visible(_ key: Key, in target: NSWindow) -> Bool {
            find(key, in: target.contentView)?.visibleRect.isEmpty == false
        }
        func timed(_ label: String, since: Double, ready: () -> Bool) async throws {
            while !ready() && now() - since < 30 { try await Task.sleep(for: .milliseconds(10)) }
            try require(ready(), "Timed out waiting for \(label)")
            print("LIST count=\(count) \(label)Ms=\(Int((now() - since) * 1000))")
        }
        try await timed("open", since: start) { visible(.search, in: window) }
        try await settle()
        guard let scroll = descendants(window.contentView).compactMap({ $0 as? NSScrollView })
            .max(by: { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }),
              let document = scroll.documentView, document.bounds.height > 1000 else {
            throw Failure(reason: "Missing long list")
        }
        func jump(_ bottom: Bool) {
            let y = bottom == document.isFlipped ? document.bounds.maxY - scroll.contentSize.height : 0
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        let moved = now()
        jump(true)
        try await timed("scroll", since: moved) { visible(.row(last), in: window) }
        try click(window, .search)
        try await settle()
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else {
            throw Failure(reason: "No list field editor")
        }
        let searched = now()
        editor.insertText(code, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await timed("narrowSearch", since: searched) { visible(.row(ids[0]), in: window) && !visible(.row(last), in: window) }
        try await snapshot(window, "catalogue-narrow")
        window.setContentSize(CGSize(width: 1390, height: 800))
        try await settle()
        let wide = now()
        editor.insertText("Zebra", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await timed("wideSearch", since: wide) { visible(.row(last), in: window) && !visible(.row(ids[0]), in: window) }
        try await type("", into: .search, in: window)
        try await settle()
        let opened = now()
        model.showingPalette = true
        try await timed("palette", since: opened) { window.attachedSheet.map { visible(.paletteSearch, in: $0) } == true }
        guard let sheet = window.attachedSheet else { throw Failure(reason: "No palette") }
        try await type("Window 1", into: .paletteSearch, in: sheet)
        try await snapshot(sheet, "catalogue-duplicates")
        guard let input = sheet.firstResponder as? NSTextView, input.isFieldEditor else {
            throw Failure(reason: "No palette editor")
        }
        let matched = now()
        input.insertText(code, replacementRange: NSRange(location: 0, length: input.string.utf16.count))
        try await timed("paletteSearch", since: matched) {
            visible(.paletteRow("launch-\(ids[0])"), in: sheet) && !visible(.paletteRow("edit-\(ids[1])"), in: sheet)
                && !visible(.paletteRow("launch-\(other)"), in: sheet)
        }
        try await settle()
        try press("\r", code: 36, in: sheet)
        try await timed("singleSafari", since: now()) { model.manager?.reportedSafariWindow[ids[0]] == true }
        try await settle()
        await model.stopProfiles([ids[0]])
        try require(!model.isRunning(ids[0]), "Single profile still running")
        try await settle()
        jump(true)
        try await settle()
        try require(visible(.row(last), in: window), "Blank list after launch")
        return window
    }

    static func checkSettingsSearch(_ model: AppModel) async throws {
        let window = host(SettingsView(section: .startup).environmentObject(model), size: SettingsView.size)
        defer { window.close() }
        try await settle()
        try await type("xxnomatchxx", into: .settingsSearch, in: window)
        try click(window, .clearSettingsSearch)
        try await settle()
        try require(find(.clearSettingsSearch, in: window.contentView) == nil, "No way back from empty search")
        let title = L("settings.behavior.zoom")
        try await type(title, into: .settingsSearch, in: window)
        try press("\r", code: 36, in: window)
        try await snapshot(window, "settings-found")
        try require(find(.settingMatch(title), in: window.contentView)?.visibleRect.isEmpty == false, "Return missed setting")
        try escape(window)
        try await settle()
        try require(SettingsView.lastSection == .startup, "Esc did not restore original page")
        try await type("xxnomatchxx", into: .settingsSearch, in: window)
        let target = L("settings.newProfiles.webRTC")
        model.settingsReveal = target
        model.settingsSection = .newProfiles
        try await snapshot(window, "settings-jump")
        try require(find(.settingMatch(target), in: window.contentView)?.visibleRect.isEmpty == false,
                    "An existing query hid the requested setting")
    }

    static func checkProxyFilters(_ model: AppModel) async throws {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        guard let proxies = model.proxyList else { throw Failure(reason: "Missing proxy list") }
        let window = host(ProxyListPanel(proxies: proxies, selection: .constant([]))
            .background(Theme.backdrop).environment(\.colorScheme, .dark).environmentObject(model),
                          size: CGSize(width: 840, height: 620))
        defer { window.close() }
        try await snapshot(window, "proxy-empty")
        _ = proxies.addOne(label: "Studio", proxy: ProxySettings(kind: .socks5, host: "example.invalid", port: 1080),
                           kindKnown: true, check: nil)
        try require(proxies.entries.count == 1, "Could not add local example")
        try await settle()
        try await type("unmatched", into: .proxySearch, in: window)
        try await snapshot(window, "proxy-filtered")
        try click(window, .resetProxyFilter)
        try await snapshot(window, "proxy-reset")
        try require(find(.resetProxyFilter, in: window.contentView) == nil && proxies.entries.count == 1,
                    "Reset did not bring back the example")

        for port in [1081, 1082] {
            _ = proxies.addOne(label: "Studio", proxy: ProxySettings(kind: .socks5, host: "example.invalid", port: port),
                               kindKnown: true, check: nil)
        }
        let ids = proxies.entries.map(\.id)
        try require(ids.count == 3, "Missing deletion fixtures")
        window.orderOut(nil)
        let panel = host(ProxyListPanel(proxies: proxies, selection: .constant(Set(ids)))
            .background(Theme.backdrop).environment(\.colorScheme, .dark).environmentObject(model),
            size: CGSize(width: 1200, height: 720))
        defer { panel.close() }
        try await settle()
        try require(proxies.update(ids[2], label: "Hidden", proxy: proxies.entries[2].proxy) == nil, "Rename failed")
        try await type("Studio", into: .proxySearch, in: panel)
        try click(panel, .removeSelectedProxies)
        try await settle()
        if panel.attachedSheet == nil {
            print("Offscreen click unavailable, invoking inspector action")
            try invoke(.removeSelectedProxies, in: panel)
            try await settle()
        }
        guard let first = panel.attachedSheet else { throw Failure(reason: "No confirmation") }
        try await snapshot(first, "remove-confirm")
        try press("\r", code: 36, in: first)
        try await settle()
        try require(panel.attachedSheet == nil && proxies.entries.count == 3, "Return did not cancel removal")
        try invoke(.removeSelectedProxies, in: panel)
        try await settle()
        guard let prompt = panel.attachedSheet,
              let remove = descendants(prompt.contentView).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == L("proxies.delete.confirm") }) else {
            throw Failure(reason: "Missing removal confirmation")
        }
        // A third selected row starts matching while the dialog is open.
        try require(proxies.update(ids[2], label: "Studio", proxy: proxies.entries[2].proxy) == nil, "Rename failed")
        try await settle()
        remove.performClick(nil)
        try await settle()
        try require(proxies.entries.map(\.id) == [ids[2]], "Removed a row outside the original confirmation")
    }
}
#endif
