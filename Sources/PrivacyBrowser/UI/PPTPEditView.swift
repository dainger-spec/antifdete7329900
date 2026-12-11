import BrowserCore
import ServiceManagement
import SwiftUI

struct PPTPEditView: View {
    @ObservedObject var proxies: ProxyListModel
    let entry: ProxyListEntry?
    let onAdded: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var label: String
    @State private var host: String
    @State private var port: String
    @State private var username: String
    @State private var password: String
    @State private var requireEncryption: Bool
    @State private var serviceStatus: SMAppService.Status?
    @State private var check: Task<Void, Never>?
    @State private var message: String?
    @State private var error: String?
    @State private var testOwner = UUID()

    init(proxies: ProxyListModel, entry: ProxyListEntry? = nil, onAdded: @escaping (UUID) -> Void = { _ in }) {
        _proxies = ObservedObject(wrappedValue: proxies)
        self.entry = entry
        self.onAdded = onAdded
        _label = State(initialValue: entry?.label ?? "")
        _host = State(initialValue: entry?.proxy.host ?? "")
        _port = State(initialValue: entry.map { String($0.proxy.port) } ?? "1723")
        _username = State(initialValue: entry?.proxy.username ?? "")
        _password = State(initialValue: entry?.proxy.password ?? "")
        _requireEncryption = State(initialValue: entry?.proxy.pptpAllowsUnencrypted != true)
    }

    private var connection: ProxySettings? {
        guard let port = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        let proxy = ProxySettings(kind: .pptp, host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                                  port: port, username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                                  password: password, pptpAllowsUnencrypted: requireEncryption ? nil : true)
        return (try? proxy.validate()) != nil ? proxy : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            EditorHeader(title: L(entry == nil ? "pptp.add.title" : "pptp.edit.title"),
                         subtitle: L("pptp.subtitle"))
            ConnectionEditorFields(error: error) {
                field("proxies.edit.name", text: $label)
                HStack(alignment: .top, spacing: 12) {
                    field("pptp.host", text: $host)
                    field("pptp.port", text: $port).frame(width: 100)
                }
                field("openvpn.import.username", text: $username)
                EditorField(L("openvpn.import.password")) {
                    SecureField(L("openvpn.import.password"), text: $password, prompt: Text(verbatim: ""))
                        .lumenField(L("openvpn.import.password"), isEmpty: password.isEmpty)
                }
                Toggle(L("pptp.encryption"), isOn: $requireEncryption)
                    .font(.lumenBody)
                if !requireEncryption {
                    Text(L("pptp.unencrypted"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                serviceAction
                if let message {
                    Text(message).font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                }
            }
            SheetFooter {
                Button(L("common.cancel")) { dismiss() }
                    .buttonStyle(LumenButtonStyle(kind: .ghost, height: Theme.buttonHeight))
                    .keyboardShortcut(.cancelAction)
                Button(L("pptp.test"), action: testConnection)
                    .buttonStyle(LumenButtonStyle(kind: .secondary))
                    .disabled(connection == nil || check != nil || serviceStatus != .enabled)
                Button(L(entry == nil ? "proxies.add.action" : "common.save"), action: save)
                    .buttonStyle(.lumenPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(connection == nil || check != nil || proxies.loadError != nil)
            }
        }
        .sheetFrame(width: 560)
        .editorSurface()
        .onAppear(perform: refreshService)
        .onChange(of: scenePhase) { _, _ in refreshService() }
        .onChange(of: connection) { _, _ in
            if let check {
                check.cancel()
                PPTPTunnels.shared.stop(testOwner)
            }
            message = nil
            error = nil
        }
        .onDisappear {
            check?.cancel()
            PPTPTunnels.shared.stop(testOwner)
        }
    }

    private func field(_ key: String, text: Binding<String>) -> some View {
        EditorField(L(key)) {
            TextField(L(key), text: text, prompt: Text(verbatim: ""))
                .lumenField(L(key), isEmpty: text.wrappedValue.isEmpty)
        }
    }

    @ViewBuilder private var serviceAction: some View {
        if serviceStatus == .requiresApproval {
            Button(L("pptp.approve")) { SystemOpen.openSystemSettingsForExtensions() }
                .buttonStyle(LumenButtonStyle(kind: .secondary))
        } else if PPTPTunnels.needsRegistration(serviceStatus) {
            Button(L("pptp.enable"), action: register)
                .buttonStyle(LumenButtonStyle(kind: .secondary))
        } else if serviceStatus != .enabled {
            Text(L("pptp.failure.notInBuild"))
                .font(.lumenSecondary)
                .foregroundStyle(Theme.textTertiary)
        }
    }

    private func refreshService() { serviceStatus = PPTPTunnels.service?.status }

    private func register() {
        guard let service = PPTPTunnels.service else { return }
        do {
            try service.register()
            error = nil
        } catch {
            self.error = service.status == .requiresApproval ? nil : L("pptp.failure.permission")
        }
        refreshService()
    }

    private func testConnection() {
        guard check == nil, let proxy = connection else { return }
        message = L("pptp.testing")
        error = nil
        check = Task { @MainActor in
            defer { check = nil; PPTPTunnels.shared.stop(testOwner) }
            do {
                try Task.checkCancellation()
                _ = try await PPTPTunnels.shared.start(owner: testOwner, proxy: proxy) { _ in }
                try Task.checkCancellation()
                guard connection == proxy else { return }
                message = L("pptp.test.passed")
            } catch is CancellationError {
                message = nil
            } catch {
                guard !Task.isCancelled, connection == proxy else { return }
                message = nil
                self.error = (error as? PPTPTunnels.Failure)?.text ?? L("pptp.failure.closed")
            }
        }
    }

    private func save() {
        guard let proxy = connection else { return }
        if let entry {
            if let problem = proxies.update(entry.id, label: label, proxy: proxy) { error = problem }
            else { dismiss() }
            return
        }
        switch proxies.addOne(label: label, proxy: proxy, kindKnown: true, check: nil) {
        case .added(let id): onAdded(id); dismiss()
        case .failed(let message): error = message
        }
    }
}
