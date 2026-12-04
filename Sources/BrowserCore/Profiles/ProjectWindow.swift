import Foundation

/// Coordinates are local to this Mac. Keep the original screen even if it is
/// temporarily detached, so using the laptop alone never overwrites the layout.
public struct ProjectWindow: Codable, Equatable, Sendable {
    public typealias Rect = VMWindowPlacement.Rect
    public struct Screen: Equatable, Sendable {
        public var id: UInt32
        public var visible: Rect
        public init(id: UInt32, visible: Rect) { self.id = id; self.visible = visible }
    }

    public let display: UInt32
    public let frame: Rect
    public let visible: Rect

    public init(frame: Rect, on screen: Screen) {
        self.frame = frame
        visible = screen.visible
        display = screen.id
    }

    /// First screen is the fallback. Preserve the distance to the top left,
    /// including when a display moves across the origin or its Dock changes.
    public func restored(on screens: [Screen]) -> Rect? {
        let usable = screens.filter { $0.visible.isUsable }
        guard frame.isUsable, visible.isUsable, frame.width >= 200, frame.height >= 150,
              let screen = usable.first(where: { $0.id == display }) ?? usable.first else { return nil }
        let bounds = screen.visible
        let width = min(frame.width, bounds.width), height = min(frame.height, bounds.height)
        let left = frame.x - visible.x
        let top = (visible.y + visible.height) - (frame.y + frame.height)
        guard left.isFinite, top.isFinite else { return nil }
        return Rect(x: bounds.x + min(max(0, left), bounds.width - width),
                    y: bounds.y + bounds.height - height - min(max(0, top), bounds.height - height),
                    width: width, height: height)
    }
}
