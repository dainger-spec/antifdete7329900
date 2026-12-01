#if arch(arm64)
import AppKit
import SwiftUI

/// AppKit delivers Finder drags to the VM display; ordinary clicks and keyboard input stay with VZ.
private final class DropHintHost: NSHostingView<MachineFileDropHint> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class MachineFileDropWindow: NSWindow, NSDraggingDestination {
    enum PasteDelivery {
        case ready, unavailable
        /// nil until the guest has installed the text, false if a newer copy supersedes it.
        case waiting(() -> Bool?)
    }

    var preparePaste: (() -> PasteDelivery)?
    private var pasteTask: Task<Void, Never>?
    private var heldKeys: [NSEvent] = []
    private weak var pasteResponder: NSResponder?

    override func sendEvent(_ event: NSEvent) {
        if pasteTask != nil {
            switch event.type {
            case .keyDown, .keyUp, .flagsChanged:
                // In particular, retain Command-up after V-up, even on a very quick tap.
                if heldKeys.count < 128 { heldKeys.append(event); return }
                finishPaste(deliver: false)
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                finishPaste(deliver: false)
            default: break
            }
        }
        if event.type == .keyDown, isPaste(event), isKeyWindow, attachedSheet == nil,
           let view = firstResponder as? NSView, let displayView,
           view === displayView || view.isDescendant(of: displayView), let preparePaste {
            switch preparePaste() {
            case .ready: break
            case .unavailable: NSSound.beep(); return
            case .waiting(let received):
                heldKeys = [event]
                pasteResponder = firstResponder
                pasteTask = Task { @MainActor [weak self] in
                    let clock = ContinuousClock()
                    let deadline = clock.now + .seconds(3)
                    while !Task.isCancelled {
                        guard let self else { return }
                        if let result = received() {
                            self.finishPaste(deliver: result)
                            return
                        }
                        if clock.now >= deadline {
                            self.finishPaste(deliver: false)
                            NSSound.beep()
                            return
                        }
                        do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                    }
                }
                return
            }
        }
        super.sendEvent(event)
    }

    private func isPaste(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let nonLatinV = event.keyCode == 9 && key.unicodeScalars.contains { !$0.isASCII }
        return modifiers == .command && (key == "v" || event.characters?.lowercased() == "v" || nonLatinV)
    }

    func finishPaste(deliver: Bool) {
        guard pasteTask != nil else { return }
        pasteTask?.cancel()
        pasteTask = nil
        let events = heldKeys
        heldKeys.removeAll()
        let sameTarget = isKeyWindow && attachedSheet == nil && firstResponder === pasteResponder
        pasteResponder = nil
        // No delayed paste into a different field or window. Keep the source keyboard's
        // modifier state in sync, and preserve subsequent typing for the original field.
        var skipped: Set<UInt16> = []
        for event in events {
            if event.type == .flagsChanged { super.sendEvent(event); continue }
            guard sameTarget else { continue }
            if !deliver && event.type == .keyDown && isPaste(event) { skipped.insert(event.keyCode); continue }
            if event.type == .keyUp && skipped.remove(event.keyCode) != nil { continue }
            super.sendEvent(event)
        }
    }

    weak var displayView: NSView?
    var isAvailable: () -> Bool = { false }
    var receive: (([URL]) -> Void)?
    var receiveImage: ((Data, NSPasteboard.PasteboardType) -> Void)?
    var words: [String: String] = [:]
    private var feedback: NSView?

    private func files(_ sender: NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let board = sender.draggingPasteboard
        guard isAvailable(), sender.draggingSourceOperationMask.contains(.copy), let displayView,
              board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
                || board.availableType(from: [.png, .tiff]) != nil else { return [] }
        // Finder may grant access only when the drop completes. Open and validate the
        // selected files in the copy operation, after AppKit delivers the URLs.
        if feedback == nil {
            let view = DropHintHost(rootView: MachineFileDropHint(title: words["files.drop"] ?? "Drop to send",
                                                                    detail: words["files.dropDetail"] ?? "Desktop · From Mac"))
            view.safeAreaRegions = []
            view.frame = displayView.bounds
            view.autoresizingMask = [.width, .height]
            displayView.addSubview(view)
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

    func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { feedback != nil && isAvailable() ? .copy : [] }
    func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { feedback != nil && isAvailable() }
    func draggingExited(_ sender: NSDraggingInfo?) { clearFeedback() }
    func draggingEnded(_ sender: NSDraggingInfo) { clearFeedback() }
    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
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
