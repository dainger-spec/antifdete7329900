import AppKit
import BrowserCore

private extension ProjectWindow.Rect {
    init(_ rect: NSRect) { self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height) }
}

@MainActor
private extension NSScreen {
    var projectDisplay: ProjectWindow.Screen? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return .init(id: number.uint32Value, visible: .init(visibleFrame))
    }
}

@MainActor
public extension NSWindow {
    var projectPlacement: ProjectWindow? {
        guard !styleMask.contains(.fullScreen), !isMiniaturized, isVisible,
              let display = screen?.projectDisplay else { return nil }
        return ProjectWindow(frame: .init(frame), on: display)
    }

    func restoreProjectPlacement(_ placement: ProjectWindow, preserveAspect: Bool = false) {
        guard !styleMask.contains(.fullScreen),
              let rect = placement.restored(on: NSScreen.screens.compactMap(\.projectDisplay)) else { return }
        var target = NSRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        if preserveAspect {
            // A VM can change resolution between saves. Use its current content ratio.
            let current = contentRect(forFrameRect: frame).size
            let room = contentRect(forFrameRect: target).size
            guard min(current.width, current.height, room.width, room.height) > 0 else { return }
            let scale = min(room.width / current.width, room.height / current.height)
            let size = frameRect(forContentRect: NSRect(x: 0, y: 0, width: current.width * scale,
                                                        height: current.height * scale)).size
            target.origin.y = target.maxY - size.height
            target.size = size
        }
        guard target.width >= minSize.width, target.height >= minSize.height else { return }
        setFrame(target, display: true)
    }
}
