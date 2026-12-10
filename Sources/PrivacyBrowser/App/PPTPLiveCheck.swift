#if DEBUG
import BrowserCore
import Foundation
import ServiceManagement

@MainActor
extension SettingsFlowCheck {
    static func checkPPTPRegistration() throws {
        guard let service = PPTPTunnels.service else { throw Failure(reason: "Signed PPTP daemon absent") }
        if PPTPTunnels.needsRegistration(service.status) {
            do { try service.register() }
            catch where service.status == .requiresApproval {}
        }
        try require(service.status == .requiresApproval || service.status == .enabled,
                    "Unexpected macOS service status after registration")
        print("PPTP APP PASS macOS accepted signed daemon registration, status \(service.status.rawValue)")
    }

    static func checkPPTPLive() async throws {
        let needsFixture = ProcessInfo.processInfo.environment["LUMEN_PPTP_FIXTURE_DAEMON"] == "1"
        PPTPTunnels.useFixtureDaemon = needsFixture
        defer { PPTPTunnels.useFixtureDaemon = false }
        let owner = UUID()
        defer { LocalRelays.stop(owner: owner) }
        let proxy = ProxySettings(kind: .pptp, host: "127.0.0.2", port: 41723, username: "user", password: "тест🔒")
        var lost = false
        let route = try await LocalRelays.start(for: proxy, owner: owner) { _ in lost = true }
        try require(LocalRelays.route(owner: owner) == route, "Missing authenticated PPTP route")
        print("PPTP APP PASS signed broker and PPP supplied an authenticated route")

        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        probe.arguments = ["--noproxy", "", "--socks5-hostname", "127.0.0.1:\(route.port)",
                           "--proxy-user", "\(route.username):\(route.password)", "--max-time", "8",
                           "--silent", "http://private-vpn.test/"]
        let response = Pipe()
        probe.standardOutput = response
        try probe.run()

        let deadline = ContinuousClock.now + .seconds(12)
        while !lost {
            try require(ContinuousClock.now < deadline, "The PPTP route did not report link loss")
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(LocalRelays.route(owner: owner) == nil, "PPTP route remained after control loss")
        while probe.isRunning {
            try require(ContinuousClock.now < deadline, "The PPTP HTTP probe did not finish")
            try await Task.sleep(for: .milliseconds(50))
        }
        let body = response.fileHandleForReading.readDataToEndOfFile()
        try require(probe.terminationStatus == 0 && String(decoding: body, as: UTF8.self) == "PPTP OK",
                    "Did not load the page served inside PPTP")
        print("PPTP APP PASS loaded a page using DNS and HTTP inside the tunnel")
        print("PPTP APP PASS loss removed the registered route")
    }
}
#endif
