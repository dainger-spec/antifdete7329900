#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    private struct ProxyFormHost: View {
        let proxies: ProxyListModel
        let entry: ProxyListEntry?
        @State private var presented = true

        var body: some View {
            Theme.backdrop.sheet(isPresented: $presented) {
                ProxyEditView(proxies: proxies, entry: entry, profileCount: 0)
                    .environment(\.colorScheme, .dark)
            }
        }
    }

    /// Two saved times deliberately differ. Use the local fixture only. Reopening
    /// the same Safari panel must pick up a changed check without restarting.
    static func checkProxyTiming(_ model: AppModel, base: URL) async throws {
        guard let proxies = model.proxyList, let manager = model.manager,
              let port = UInt16(ProcessInfo.processInfo.environment["LUMEN_FORM_GOOD"] ?? ""), port > 0,
              ProcessInfo.processInfo.environment["PB_GEO_SERVICES_OFF"] == "1",
              proxies.entries.isEmpty else { throw Failure(reason: "Missing timing fixture") }
        let proxy = ProxySettings(kind: .httpConnect, host: "127.0.0.1", port: Int(port))
        var diagnosis = ProxyDiagnosis(verdict: .works, kinds: [.httpConnect], latencies: [1780, 1800, 1920], latencyAttempts: 3)
        diagnosis.connectTimes = [205, 190, 200]
        var check = ProxyCheckResult(countryCode: "NL", latencyMilliseconds: 1800, diagnosis: diagnosis)
        _ = proxies.addOne(label: "Studio", proxy: proxy, kindKnown: true, check: check)
        guard let entry = proxies.entries.first else { throw Failure(reason: "Missing proxy") }
        let report = ProxyReport(proxy: proxy, check: check)
        try require(ProxyCheckText.latency(check).contains("200") && !ProxyCheckText.isSlow(check) &&
                    report.steps.contains { $0.detail.contains("200") } &&
                    report.steps.contains { $0.detail.contains("1800") }, "TCP and tunnel durations mixed")
        let panel = host(ProxyListPanel(proxies: proxies, selection: .constant([entry.id]))
            .background(Theme.backdrop).environment(\.colorScheme, .dark).environmentObject(model),
            size: CGSize(width: 1250, height: 690))
        defer { panel.close() }
        try await snapshot(panel, "timing-list")
        var settings = ProfileConfiguration(matchProxyLocation: false)
        settings.proxy = proxy
        settings.startURL = URL(string: "http://geo.selftest.invalid/pb-geo.json?country=NL")
        let id = try model.createProfile(name: "Studio", configuration: settings)
        let profiles = host(ProfileListView().environmentObject(model), size: CGSize(width: 1260, height: 760))
        defer { profiles.close() }
        try await settle()
        try click(profiles, .row(id))
        try await settle()
        try await snapshot(profiles, "timing-profile")
        let old = manager.onWindowLook
        defer { manager.onWindowLook = old }
        var answer: WindowLook?
        manager.onWindowLook = { _, look in answer = look }
        func capture(_ name: String, expected: Int?) async throws {
            answer = nil
            try require(manager.lookAtWindow(id, .connectionPanel(width: 1024, picture: true)), "Missing Safari process")
            for _ in 0..<200 where answer == nil { try await Task.sleep(for: .milliseconds(60)) }
            guard let look = answer, let encoded = look.picture, let data = Data(base64Encoded: encoded) else {
                throw Failure(reason: "No panel image " + (answer?.detail ?? "timeout"))
            }
            try data.write(to: base.appendingPathComponent(name + ".png"))
            try require(look.found, look.detail)
            try require(look.panelProxyMilliseconds == expected, "Incorrect panel timing in " + name)
        }
        do {
            try await manager.launch(id)
            for _ in 0..<200 where !manager.hasReportedWindow(id) { try await Task.sleep(for: .milliseconds(50)) }
            try await settle()
            try await capture("timing-safari", expected: 200)
            check.diagnosis?.connectTimes = [75]
            try require(proxies.update(entry.id, label: entry.label, proxy: proxy, check: check) == nil, "Change failed")
            try await capture("timing-updated", expected: 75)
            check.diagnosis?.connectTimes = nil
            try require(proxies.update(entry.id, label: entry.label, proxy: proxy, check: check) == nil, "Reset failed")
            try require(ProxyCheckText.latency(check).isEmpty, "Legacy duration shown as TCP")
            try await capture("timing-legacy", expected: nil)
            try await snapshot(panel, "timing-recheck")
            try await manager.stop(id)
        } catch {
            try? await manager.stop(id)
            throw error
        }
    }

    static func checkProxyRetry(_ model: AppModel, reopening: Bool) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let proxies = model.proxyList, let directory = env["LUMEN_FORM_DIR"],
              let good = UInt16(env["LUMEN_FORM_GOOD"] ?? ""),
              let other = UInt16(env["LUMEN_FORM_OTHER"] ?? ""), other > 0, other != good,
              let bad = UInt16(env["LUMEN_FORM_BAD"] ?? ""), good != 0, bad != 0, good != bad,
              env["PB_GEO_SERVICES_OFF"] == "1" else { throw Failure(reason: "Missing local form fixture") }
        func verifySaved(_ name: String, port: UInt16) throws {
            guard proxies.entries.count == 1, let saved = proxies.entries.first else {
                throw Failure(reason: "Expected one saved entry")
            }
            try require(saved.label == name && saved.proxy.host == "127.0.0.1" && Int(saved.proxy.port) == Int(port) &&
                        saved.kindKnown && saved.lastCheck?.isAlive == true && saved.lastCheck?.proxyConnectMilliseconds != nil &&
                        saved.lastCheck?.exitIP == "203.0.113.21" && saved.lastCheck?.countryCode == "NL",
                        "Saved name, address or check differs")
        }
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        let original = ProxyGeoLookup.services
        defer { ProxyGeoLookup.services = original }
        func service(_ gate: String = "") {
            let url = URL(string: "http://geo.selftest.invalid/pb-geo.json?ip=203.0.113.21&country=NL&tz=Europe%2FAmsterdam&gate=\(gate)")!
            ProxyGeoLookup.services = [.init(url: url, timeZoneKeyPath: ["timezone"], countryKeyPath: ["country"])]
        }
        func wait(_ why: String, _ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(22)
            while !ready() {
                try require(ContinuousClock.now < deadline, "Timed out at " + why)
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        func marker(_ name: String) -> URL {
            URL(fileURLWithPath: directory).appendingPathComponent(name)
        }
        func pending(_ gate: String, _ sheet: NSWindow) async throws {
            try await wait(gate + " request") { FileManager.default.fileExists(atPath: marker(gate + ".waiting").path) }
            try require(find(.proxyDraftPending, in: sheet.contentView) != nil, "Expected pending check")
        }
        func release(_ gate: String) async throws {
            try Data().write(to: marker(gate + ".release"))
            try await wait(gate + " response") { FileManager.default.fileExists(atPath: marker(gate + ".finished").path) }
            try await settle()
        }
        func form(_ entry: ProxyListEntry?) async throws -> (NSWindow, NSWindow) {
            let window = host(ProxyFormHost(proxies: proxies, entry: entry).environmentObject(model),
                              size: CGSize(width: 840, height: 700))
            try await wait("show editor") { window.attachedSheet != nil }
            try await settle()
            guard let sheet = window.attachedSheet else { throw Failure(reason: "Missing proxy sheet") }
            return (window, sheet)
        }
        if reopening {
            try verifySaved("Revised", port: other)
            let (adding, sheet) = try await form(nil)
            defer { adding.close() }
            try await type("socks5://127.0.0.1:\(good)", into: .proxyDraftAddress, in: sheet)
            try await wait("SOCKS5 rotation setting") { find(.proxyDraftRotatingExit(false), in: sheet.contentView) != nil }
            try click(sheet, .proxyDraftRotatingExit(false), fraction: 0.97)
            try await wait("enable rotation") { find(.proxyDraftRotatingExit(true), in: sheet.contentView) != nil }
            try click(sheet, .proxyDraftSave)
            try await wait("save mobile proxy") { adding.attachedSheet == nil }
            guard let mobile = proxies.entries.first(where: { $0.proxy.allowsRotatingWebRTCExit }) else {
                throw Failure(reason: "The saved mobile proxy lost its rotation setting")
            }
            let (editing, edit) = try await form(mobile)
            defer { editing.close() }
            try click(edit, .proxyDraftRotatingExit(true), fraction: 0.97)
            try await wait("disable rotation") { find(.proxyDraftRotatingExit(false), in: edit.contentView) != nil }
            try click(edit, .proxyDraftSave)
            try await wait("save fixed exit") { editing.attachedSheet == nil }
            try require(proxies.list.entry(mobile.id)?.proxy.allowsRotatingWebRTCExit == false, "Fixed exit setting was lost")
            return
        }
        try require(proxies.entries.isEmpty, "Expected a fresh list")
        let working = "http://127.0.0.1:\(good)"
        let refused = "http://127.0.0.1:\(bad)"
        service()
        let (window, sheet) = try await form(nil)
        defer { window.close() }
        try await type("Studio", into: .proxyDraftName, in: sheet)
        try await type(refused, into: .proxyDraftAddress, in: sheet)
        try click(sheet, .proxyDraftCheck)
        try await wait("refused") { find(.proxyDraftResult(false), in: sheet.contentView) != nil }
        try await snapshot(sheet, "refused")
        try require(proxies.entries.isEmpty, "Check saved the draft")
        try await type(working, into: .proxyDraftAddress, in: sheet)
        try require(find(.proxyDraftResult(false), in: sheet.contentView) == nil, "Old refusal survived address change")
        try click(sheet, .proxyDraftCheck)
        try await wait("corrected") { find(.proxyDraftResult(true), in: sheet.contentView) != nil }
        try await snapshot(sheet, "corrected")
        try click(sheet, .proxyDraftSave)
        try await wait("save") { window.attachedSheet == nil }
        try verifySaved("Studio", port: good)
        print("Refusal, correction, recheck and save passed")
        guard let entry = proxies.entries.first else { throw Failure(reason: "Missing saved entry") }
        // An existing entry with a known protocol needs an asynchronous check
        // when edited to a bare host and port. Change the draft while Save waits.
        service("cancel")
        let bare = "127.0.0.1:\(other)"
        let (cancelling, cancel) = try await form(entry)
        defer { cancelling.close() }
        try await type(bare, into: .proxyDraftAddress, in: cancel)
        try click(cancel, .proxyDraftSave)
        try await pending("cancel", cancel)
        try click(cancel, .proxyDraftCancel)
        try await wait("dismiss") { cancelling.attachedSheet == nil }
        try await release("cancel")
        try verifySaved("Studio", port: good)
        print("Cancellation kept the original entry")

        service("address")
        let (editing, edit) = try await form(entry)
        defer { editing.close() }
        try await type(bare, into: .proxyDraftAddress, in: edit)
        try click(edit, .proxyDraftSave)
        try await pending("address", edit)
        try await type(refused, into: .proxyDraftAddress, in: edit)
        try await release("address")
        try await wait("late result") { editing.attachedSheet == nil || find(.proxyDraftPending, in: edit.contentView) == nil }
        try await settle()
        try require(editing.attachedSheet != nil, "Late success saved a different draft")
        try verifySaved("Studio", port: good)
        print("Editing during Save kept the sheet open")
        service("name")
        try await type("127.0.0.1:\(bad)", into: .proxyDraftAddress, in: edit)
        try click(edit, .proxyDraftSave)
        try await wait("failed save") { find(.proxyDraftError, in: edit.contentView) != nil }
        try verifySaved("Studio", port: good)
        try await type(bare, into: .proxyDraftAddress, in: edit)
        try require(find(.proxyDraftError, in: edit.contentView) == nil, "Stale error after correction")
        try click(edit, .proxyDraftSave)
        try await pending("name", edit)
        try await type("Revised", into: .proxyDraftName, in: edit)
        try await release("name")
        try require(editing.attachedSheet != nil, "Late success saved a renamed draft")
        try verifySaved("Studio", port: good)
        // Force a fresh check on Save. A matching draft must still save automatically.
        service()
        try await type(working, into: .proxyDraftAddress, in: edit)
        try click(edit, .proxyDraftCheck)
        try await wait("known check") { find(.proxyDraftResult(true), in: edit.contentView) != nil }
        try await type(bare, into: .proxyDraftAddress, in: edit)
        try click(edit, .proxyDraftSave)
        try await wait("save corrected draft") { editing.attachedSheet == nil }
        try verifySaved("Revised", port: other)
        print("Rename, failed Save, correction and unchanged Save passed")
    }
}
#endif
