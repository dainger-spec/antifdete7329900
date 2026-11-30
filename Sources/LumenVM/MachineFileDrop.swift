#if arch(arm64)
import AppKit
import BrowserCore
import SwiftUI
import Virtualization

/// AppKit delivers Finder drags to the VM display; ordinary clicks and keyboard input stay with VZ.
private final class DropHintHost: NSHostingView<MachineFileDropHint> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class MachineFileDropView: VZVirtualMachineView {
    var isAvailable: () -> Bool = { false }
    var receive: (([URL]) -> Void)?
    var receiveImage: ((Data, NSPasteboard.PasteboardType) -> Void)?
    var words: [String: String] = [:]
    private var feedback: NSView?

    private func files(_ sender: NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = files(sender)
        guard isAvailable(), sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        if urls.isEmpty {
            guard receiveImage != nil, sender.draggingPasteboard.availableType(from: [.png, .tiff]) != nil else { return [] }
        } else if !urls.allSatisfy({ VMFileTransfer.safeName($0.lastPathComponent) && VMShareFile.isRegularFile($0) }) {
            return []
        }
        if feedback == nil {
            let view = DropHintHost(rootView: MachineFileDropHint(title: words["files.drop"] ?? "Drop to send",
                                                                    detail: words["files.dropDetail"] ?? "Desktop · From Mac"))
            view.safeAreaRegions = []
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
            feedback = view
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                view.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    view.animator().alphaValue = 1
                }
            }
        }
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { feedback != nil && isAvailable() ? .copy : [] }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { feedback != nil && isAvailable() }
    override func draggingExited(_ sender: NSDraggingInfo?) { clearFeedback() }
    override func draggingEnded(_ sender: NSDraggingInfo) { clearFeedback() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { clearFeedback() }
        guard feedback != nil, isAvailable(), let receive else { return false }
        let urls = files(sender)
        if !urls.isEmpty {
            receive(urls)
        } else if let receiveImage, let type = sender.draggingPasteboard.availableType(from: [.png, .tiff]),
                  let data = sender.draggingPasteboard.data(forType: type), !data.isEmpty {
            receiveImage(data, type)
        } else { return false }
        return true
    }

    private func clearFeedback() {
        feedback?.removeFromSuperview()
        feedback = nil
    }
}

struct MachineFileDropHint: View {
    var title: String
    var detail: String

    var body: some View {
        ZStack {
            Color.black.opacity(0.24)
            RoundedRectangle(cornerRadius: 17).strokeBorder(Color.white.opacity(0.62),
                                                            style: StrokeStyle(lineWidth: 1.5, dash: [7, 5])).padding(12)
            VStack(spacing: 9) {
                Image(systemName: "square.and.arrow.down").font(.system(size: 26, weight: .medium))
                Text(verbatim: title).font(.headline)
                Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24).padding(.vertical, 18)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
            .environment(\.colorScheme, .dark)
        }.allowsHitTesting(false)
    }
}
#endif
