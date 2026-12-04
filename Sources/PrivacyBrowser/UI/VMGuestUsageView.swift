import AppKit
import BrowserCore
import SwiftUI

/// Only the selected, visible inspector asks its guest for measurements.
/// Keep this state out of the machine list so a sample never redraws every row.
struct VMGuestUsageView: View {
    let files: VMLibrary.MachineFiles
    let toolsVersion: Int?
    var starting = false
    @State private var visible = false
    @State private var waiting = true
    @State private var result: VMGuestUsage?
    @State private var received = ContinuousClock.now

    private var supported: Bool { (toolsVersion ?? 0) >= VMGuestTools.usageFrom }

    var body: some View {
        inspectorSection(L("vm.usage.title")) {
            if starting {
                Text(L("vm.usage.wait")).font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
            } else if supported {
                TimelineView(.periodic(from: .now, by: 2)) { _ in
                    if let result, visible, received.duration(to: .now) < .seconds(35) {
                        VMGuestUsageFacts(result: result)
                        if received.duration(to: .now) >= .seconds(15) {
                            Text(L("vm.usage.refreshing"))
                                .font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                        }
                    } else {
                        Text(waiting ? L("vm.usage.wait") : L("vm.usage.unavailable"))
                            .font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                    }
                }
                .help(L("vm.usage.detail"))
            } else {
                Text(toolsVersion == nil ? L("vm.usage.tools") : L("vm.usage.update"))
                    .font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(Visibility(visible: $visible))
        .task(id: visible && supported && !starting) {
            result = nil
            waiting = true
            guard visible, supported, !starting else { return }
            while !Task.isCancelled {
                let sample = try? await VMGuestUsage.sample(files)
                guard !Task.isCancelled else { return }
                if let sample {
                    received = .now
                    result = sample
                }
                waiting = false
                do { try await Task.sleep(for: .seconds(sample == nil ? 2 : 5)) }
                catch { return }
            }
        }
    }

    private struct Visibility: NSViewRepresentable {
        @Binding var visible: Bool

        final class Marker: NSView {
            var report: ((Bool) -> Void)?
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                let center = NotificationCenter.default
                center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
                if let window {
                    center.addObserver(self, selector: #selector(changed), name: NSWindow.didChangeOcclusionStateNotification, object: window)
                }
                changed()
            }
            @objc private func changed() {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.report?(self.window?.occlusionState.contains(.visible) == true)
                }
            }
        }

        func makeNSView(context: Context) -> Marker {
            let view = Marker()
            view.report = { visible = $0 }
            return view
        }
        func updateNSView(_ view: Marker, context: Context) {}
    }
}


struct VMGuestUsageFacts: View {
    let result: VMGuestUsage

    var body: some View {
        inspectorFact(L("vm.usage.cpu"), Double(result.cpuPercent).formatted(.percent.scale(1).locale(Localization.locale)))
        inspectorFact(L("vm.usage.active"), VMText.memory(Int64(result.active)))
        inspectorFact(L("vm.usage.wired"), VMText.memory(Int64(result.wired)))
        inspectorFact(L("vm.usage.compressed"), VMText.memory(Int64(result.compressed)))
    }
}
