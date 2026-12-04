import BrowserCore
import SwiftUI

extension VMResources.Forecast {
    var summary: String {
        String(format: L("vm.budget.machine"), machine.cores, VMText.memory(Int64(machine.memoryGB) * VMRequirements.gibibyte))
    }

    var balance: String {
        if remainingBytes < 0 {
            return String(format: L("vm.budget.over"), VMText.memory(-remainingBytes))
        }
        if remainingBytes == 0 { return L("vm.budget.none") }
        return String(format: L("vm.budget.left"), VMText.memory(remainingBytes))
    }
}

/// Only the selected, stopped machine measures disk space. Recheck on demand and
/// independently at Start. Switching selection discards late results from the old task.
struct VMResourceView: View {
    let forecast: VMResources.Forecast
    let library: VMLibrary
    let id: UUID
    let openStorage: () -> Void
    @State private var estimate: VMStartRoom.Estimate?
    @State private var revision = 0

    var body: some View {
        VMResourceSection(forecast: forecast, disk: estimate, refresh: {
            estimate = nil
            revision += 1
        }, openStorage: openStorage)
        .task(id: revision) {
            let library = library, id = id
            let value = await Task.detached(priority: .utility) { library.startEstimate(for: id) }.value
            guard !Task.isCancelled else { return }
            estimate = value
        }
    }
}

struct VMResourceSection: View {
    let forecast: VMResources.Forecast
    let disk: VMStartRoom.Estimate?
    let refresh: () -> Void
    let openStorage: () -> Void

    var body: some View {
        inspectorSection(L("vm.budget.title"), accessory: {
            Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.lumenGhost)
                .accessibilityLabel(L("vm.budget.refresh"))
                .help(L("vm.budget.refresh"))
                .disabled(disk == nil)
        }) {
            inspectorFact(L("vm.budget.guest"), forecast.summary)
            inspectorFact(L("vm.budget.total"), String(format: L("vm.budget.of"),
                                                        VMText.memory(forecast.guestBytes), VMText.memory(forecast.hostBytes)))
            note(forecast.balance, warning: forecast.tight)
            if forecast.tight { note(L("vm.budget.advice")) }
            Rectangle().fill(Theme.divider).frame(height: 1).padding(.vertical, 7)
            if let disk {
                inspectorFact(L("vm.budget.minimum"), VMText.bytes(disk.required))
                inspectorFact(L("vm.budget.available"), disk.free.map { VMText.bytes($0) } ?? L("vm.budget.unknown"))
                if disk.includesCopy { note(L("vm.budget.copy")) }
                if disk.problem != nil, let free = disk.free {
                    let missing = disk.required - free
                    note(String(format: L("vm.budget.short"), VMText.bytes(missing)), warning: true)
                    Button(L("vm.storage.open"), action: openStorage).buttonStyle(.lumenSecondary)
                } else {
                    note(L("vm.budget.check"))
                }
            } else {
                note(L("vm.budget.measuring"))
            }
        }
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if warning { Image(systemName: "exclamationmark.triangle").accessibilityHidden(true) }
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.lumenSecondary)
        .foregroundStyle(warning ? Theme.warning : Theme.textSecondary)
        .padding(.vertical, 2)
    }
}
