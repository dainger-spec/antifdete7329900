#if DEBUG
import AppKit
import BrowserCore
import SwiftUI

extension SettingsFlowCheck {
    private struct TagsHost: View {
        let ids: [UUID]
        @State private var presented = true

        var body: some View {
            Color.clear
                .sheet(isPresented: $presented) {
                    ProfileTagsView(request: .init(profileIDs: ids))
                }
                .providesSheetRoom()
        }
    }

    static func checkReviewSheets(_ model: AppModel, repository: ProfileRepository) async throws {
        let ids = try (1...3).map {
            try model.createProfile(name: "Studio \($0)", configuration: ProfileConfiguration())
        }
        let parent = host(TagsHost(ids: ids).environmentObject(model), size: CGSize(width: 1100, height: 840))
        defer { parent.close() }
        try await settle()
        guard let sheet = parent.attachedSheet else { throw Failure(reason: "No bulk tag sheet") }
        try await snapshot(sheet, "bulk-tags")
        let height = sheet.contentView?.bounds.height ?? 0
        try require((235...360).contains(height), "Unexpected short tag form height \(height)")
        sheet.orderOut(nil)
        let vault = repository.vault
        let center = VMCenter(vault: vault, library: VMLibrary(vaultDirectory: vault.root)) { print($0) }
        let entries = UISnapshots.sampleProxyEntries()
        var profile = VMProfile(name: "Studio")
        profile.proxy = entries[0].proxy
        let editor = VMEditorView(center: center, proxies: entries, draft: .init(profile: profile, isNew: true))
        let window = host(editor, size: CGSize(width: 760, height: 686))
        defer { window.close() }
        try await settle()
        guard let field = find(.machineProxy, in: window.contentView) else { throw Failure(reason: "No proxy field") }
        field.scrollToVisible(field.bounds)
        try await snapshot(window, "machine-proxy")
        try click(window, .machineProxy)
        try await snapshot(window, "machine-proxies")
        try require(find(.openChoice, in: window.contentView) != nil, "Proxy menu did not open")
    }
}
#endif
