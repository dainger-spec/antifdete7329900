import AppKit
import BrowserCore
import ObjCExceptions
import SwiftUI
import WebKit

/// Information for one Safari profile window. The startup lookup is reused. A second
/// request is made only when the person presses Refresh, using the profile's own route.
@MainActor
final class SafariConnectionInfo: ObservableObject {
    let endpoint: String?
    let webRTC: String
    let checksPrivateRelay: Bool
    @Published private(set) var location: ProxyLocation?
    @Published private(set) var milliseconds: Int?
    @Published private(set) var checking = false
    @Published private(set) var lastCheckFailed = false
    @Published private(set) var traffic: ProfileTraffic?
    @Published var proxyTiming: ProxyTiming?
    var requestProxyTiming: (() -> Void)?
    var onLocationChange: ((ProxyLocation) -> Void)?
    private var latestTrafficSample: UUID?
    private weak var store: WKWebsiteDataStore?
    private let check: () async -> ProxyGeoLookup.Result

    init(proxy: ProxySettings?, routing: WebRTCRouting, location: ProxyLocation?, store: WKWebsiteDataStore?,
         checksPrivateRelay: Bool = false,
         check: @escaping () async -> ProxyGeoLookup.Result) {
        self.checksPrivateRelay = checksPrivateRelay
        endpoint = proxy?.displayAddress
        self.location = location
        self.store = store
        self.check = check
        switch routing {
        case .off, .native(.disabled): webRTC = L("connection.rtc.off")
        case .silent: webRTC = L("connection.rtc.silent")
        case .relay: webRTC = L("connection.rtc.proxy")
        case .native(.relayOnly): webRTC = L("editor.webrtc.relay")
        case .native(.unrestricted): webRTC = L("inspector.webRTC.likeSafari")
        }
    }

    func received(_ result: ProxyLocation, latency: Double?) {
        guard location.map({ result.resolvedAt >= $0.resolvedAt }) ?? true else { return }
        location = result
        milliseconds = latency.map { Int(($0 * 1000).rounded()) }
        lastCheckFailed = false
        onLocationChange?(result)
    }

    func refresh() async {
        requestProxyTiming?()
        guard !checking, !Task.isCancelled else { return }
        checking = true
        defer { checking = false }
        let result = await check()
        guard !Task.isCancelled else { return }
        if let found = result.location { received(found, latency: result.latency) }
        else {
            lastCheckFailed = true
            if checksPrivateRelay {
                location = nil
                milliseconds = nil
            }
        }
        await readTraffic()
    }

    func readTraffic() async {
        // This panel exists only in a dedicated Safari profile process. Sampling the
        // shared networking process used by simplified windows would mix profiles.
        guard !Task.isCancelled else { return }
        let sample = UUID()
        latestTrafficSample = sample
        guard let pid = networkProcessID else { traffic = nil; return }
        let result = await ProfileTraffic.read(pid: pid)
        guard !Task.isCancelled, latestTrafficSample == sample else { return }
        traffic = networkProcessID == pid ? result : nil
    }

    // Keep the store out of the async sampling operation so that a closing profile can release it.
    private var networkProcessID: Int32? {
        let selector = NSSelectorFromString("_networkProcessIdentifier")
        guard let store, store.responds(to: selector),
              let method = class_getInstanceMethod(type(of: store), selector),
              method_getNumberOfArguments(method) == 2 else { return nil }
        let returned = method_copyReturnType(method)
        defer { free(returned) }
        guard String(cString: returned) == "i" else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Int32
        var pid: Int32 = 0
        guard PBCatchException({ pid = unsafeBitCast(method_getImplementation(method), to: Getter.self)(store, selector) }) == nil,
              pid > 0 else { return nil }
        return pid
    }
}

struct ProfileTraffic: Equatable, Sendable {
    let received: Int64
    let sent: Int64

    /// One aggregate snapshot of this WebKit process's sockets. No continuous monitor,
    /// hostnames, socket list, or system-wide totals.
    static func read(pid: Int32) async -> Self? {
        guard pid > 0, !Task.isCancelled else { return nil }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = ["-P", "-n", "-x", "-L", "1", "-p", String(pid), "-J", "bytes_in,bytes_out"]
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        do { try process.run() } catch { return nil }
        let stop: @Sendable () -> Void = { if process.isRunning { process.terminate() } }
        let data: Data = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let timeout = DispatchWorkItem(block: stop)
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3, execute: timeout)
                    let bytes = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    timeout.cancel()
                    continuation.resume(returning: bytes)
                }
            }
        } onCancel: { stop() }
        guard !Task.isCancelled, process.terminationStatus == 0 else { return nil }
        let rows = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.split(separator: ",", omittingEmptySubsequences: false) }
        guard let header = rows.first, let inbound = header.firstIndex(of: "bytes_in"),
              let outbound = header.firstIndex(of: "bytes_out"),
              let row = rows.dropFirst().first(where: { $0.first?.hasSuffix(".\(pid)") == true }),
              row.indices.contains(inbound), row.indices.contains(outbound),
              let received = Int64(row[inbound]), let sent = Int64(row[outbound]), received >= 0, sent >= 0 else { return nil }
        return Self(received: received, sent: sent)
    }
}

struct SafariConnectionPanel: View {
    @ObservedObject var info: SafariConnectionInfo
    let profile: BrowserChromeModel
    let page: @MainActor () -> WKWebView?
    let refresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ProfileAvatar(name: profile.profileName, id: profile.profileID, size: 32, style: profile.avatar)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("connection.title")).font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                    Text(verbatim: profile.profileName).font(.lumenSection)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                Spacer(minLength: 4)
                Button(action: refresh) {
                    ZStack {
                        Circle().fill(Theme.raisedInset)
                        if info.checking { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium)) }
                    }.frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(info.checking)
                .accessibilityIdentifier("LumenRefreshConnection")
                .accessibilityLabel(L("connection.refresh")).help(L("connection.refresh"))
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(L("connection.exitIP")).font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                Text(verbatim: info.location?.exitIP ?? L("connection.noData"))
                    .font(info.location?.exitIP == nil ? .lumenBody : .system(size: 21, weight: .medium, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let location = info.location {
                    HStack(spacing: 5) {
                        if let code = location.countryCode {
                            CountryFlag(code: code, size: 12)
                            Text(verbatim: CountryNames.name(for: code))
                        }
                        Spacer(minLength: 5)
                        Text(verbatim: location.resolvedAt.shown(date: .abbreviated, time: .shortened))
                            .foregroundStyle(Theme.textTertiary)
                    }.font(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.raisedInset))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                fact(L("connection.route"), info.endpoint ?? L("connection.noProxy"))
                fact("WebRTC", info.webRTC)
                if info.requestProxyTiming != nil {
                    fact(L("inspector.latency"), info.proxyTiming.map {
                        String(format: L("proxies.latency"), $0.milliseconds) + " · " + $0.checkedAt.shownRelative // l10n: not text
                    } ?? L("connection.noData"))
                    .help(info.proxyTiming.map {
                        String(format: L("connection.tcp.checked"), $0.checkedAt.shownRelative)
                    } ?? L("proxies.tcp.recheck"))
                }
                fact(L("connection.response"), info.milliseconds.map { String(format: L("vm.bar.ping"), $0) } ?? L("connection.noData"))
                    .help(L("connection.response.help"))
            }
            // Only while the popover is visible. Re-read this window's tab after navigation,
            // even if the profile's IP and traffic have not changed. No network probe.
            VStack(alignment: .leading, spacing: 4) {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    HStack {
                        Text(L("connection.privateRelay")).font(.lumenSecondary)
                        Spacer(minLength: 6)
                        Text(verbatim: PagePrivateRelay.read(page()).label).font(.lumenSecondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("LumenPagePrivateRelay")
                }
                Text(L("connection.privateRelay.scope"))
                    .font(.caption).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let traffic = info.traffic {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                HStack {
                    Label(bytes(traffic.sent), systemImage: "arrow.up")
                        .accessibilityLabel(L("connection.sent") + " " + bytes(traffic.sent))
                    Label(bytes(traffic.received), systemImage: "arrow.down")
                        .accessibilityLabel(L("connection.received") + " " + bytes(traffic.received))
                }
                .font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                .help(L("connection.trafficHelp"))
            } else {
                HStack {
                    Text(L("connection.traffic"))
                    Spacer()
                    Text(L("connection.noData"))
                }.font(.caption).foregroundStyle(Theme.textSecondary).help(L("connection.trafficHelp"))
            }
            if info.lastCheckFailed {
                Text(L(info.checksPrivateRelay ? "privateRelay.refreshFailed" : "connection.checkFailed"))
                    .font(.caption).foregroundStyle(Theme.warning)
            }
        }
        .padding(16)
        .onAppear {
            info.proxyTiming = nil
            info.requestProxyTiming?()
        }
        .frame(width: 300, alignment: .leading)
        .foregroundStyle(Theme.textPrimary)
        .background(Theme.card)
        .environment(\.colorScheme, .dark)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(verbatim: label).foregroundStyle(Theme.textSecondary)
            Text(verbatim: value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .trailing)
        }.font(.lumenSecondary)
    }

    private func bytes(_ value: Int64) -> String {
        value.formatted(.byteCount(style: .file, spellsOutZero: false).locale(Localization.locale))
    }
}
