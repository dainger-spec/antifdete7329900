#if DEBUG
import BrowserCore
import Foundation

@MainActor
extension SettingsFlowCheck {
    /// Uses a disposable signed-out guest with a boot-time HTTP probe, and a separate real
    /// OpenVPN server. The outer driver verifies the probe arrived from the tunnel subnet.
    static func checkVMOpenVPN(vault: UnlockedVault, base: URL) async throws {
        let library = VMLibrary(vaultDirectory: vault.root)
        let center = VMCenter(vault: vault, library: library) { _ in }
        try require(center.isReady && VMCenter.availability == .available, "Need a ready disposable VM base")
        let configuration = try OpenVPNConfiguration.parse(String(contentsOf: base.appendingPathComponent("client.ovpn"), encoding: .utf8))
        let password = try String(contentsOf: base.appendingPathComponent("test-password"), encoding: .utf8)
            .trimmingCharacters(in: .newlines)
        // The fixture's VPN offers private DNS and HTTP only. No public
        // exit check can succeed. An authenticated tunnel must still boot the guest.
        let services = ProxyGeoLookup.services
        ProxyGeoLookup.services = []
        defer { ProxyGeoLookup.services = services }

        func wait(_ description: String, seconds: Int, until ready: () -> Bool) async throws {
            let limit = ContinuousClock.now + .seconds(seconds)
            while !ready() {
                try require(ContinuousClock.now < limit, "Timed out waiting for " + description)
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        var machine = VMProfile(name: "OpenVPN VM", proxy: .openVPN(configuration, username: "lumen-vm-lab",
                                                                    password: "wrong-test-password"),
                                opensSafari: false, instantWake: false)
        try center.save(machine)
        center.start(machine.id)
        try await wait("authentication refusal", seconds: 50) { center.running[machine.id] == nil }
        try require(center.problems[machine.id]?.detail == OpenVPNTunnels.Failure.authenticationFailed.text
                    && !library.machine(for: machine.id).isComplete,
                    "Bad password did not prevent the machine from starting")
        print("VM OPENVPN PASS wrong password prevented startup", terminator: "\n")
        fflush(stdout)

        machine.proxy = .openVPN(configuration, username: "lumen-vm-lab", password: password)
        try center.save(machine)
        center.start(machine.id)
        try await wait("VPN machine start", seconds: 85) {
            center.running[machine.id]?.phase == .running || center.running[machine.id] == nil
        }
        guard let running = center.running[machine.id], running.phase == .running,
              LocalRelays.route(owner: running.launchID) != nil else {
            throw Failure(reason: "The VM did not start through OpenVPN. \(center.problems[machine.id]?.text ?? "") \(center.problems[machine.id]?.detail ?? "")")
        }
        print("VM OPENVPN PASS authenticated private VPN started the machine")
        fflush(stdout)
        do {
            try await wait("guest traffic through VPN", seconds: 100) {
                FileManager.default.fileExists(atPath: base.appendingPathComponent("guest-request-confirmed").path)
            }
            try await wait("shutdown request after server loss", seconds: 30) {
                center.running[machine.id]?.phase == .stopping || center.running[machine.id] == nil
            }
            print("VM OPENVPN PASS VM started its normal stop after VPN loss")
            fflush(stdout)
            try await wait("VM stop after server loss", seconds: 72) { center.running[machine.id] == nil }
            try require(center.problems[machine.id]?.text == L("vm.error.openVPNEnded") &&
                        LocalRelays.route(owner: running.launchID) == nil,
                        "Guest or its VPN relay remained after the connection dropped")
        } catch {
            await center.stopAll()
            throw error
        }
        print("VM OPENVPN PASS tunnel loss stopped the machine and removed the relay")
        fflush(stdout)
    }
}
#endif
