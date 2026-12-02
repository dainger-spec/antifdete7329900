import AppKit
import ObjCExceptions

/// A plain click on Safari's search row can fail inside the completion window before the
/// browser controller ever receives the query. That row carries a nonlocalized accessibility ID.
@MainActor
enum AddressBarSearchClick {
    private struct Press {
        weak var popup: NSWindow?
        weak var browser: NSWindow?
        let query: String
    }

    private static var press: Press?

    static func install() {
        guard let popupClass = NSClassFromString("CompletionListWindow") else { return }
        _ = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .keyDown]) { event in
            let handled = MainActor.assumeIsolated { handle(event, popupClass: popupClass) }
            return handled ? nil : event
        }
    }

    private static func handle(_ event: NSEvent, popupClass: AnyClass) -> Bool {
        if event.type == .keyDown {
            press = nil
            return false
        }
        guard let popup = event.window, popup.isKind(of: popupClass) else {
            if event.type != .leftMouseDragged { press = nil }
            return false
        }
        let previous = press
        if event.type == .leftMouseDragged { return previous?.popup === popup }
        press = nil
        let plain = event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        if event.type == .leftMouseDown {
            guard plain, event.clickCount == 1, let browser = popup.parent, SafariChromeHost.isBrowserWindow(browser),
                  let query = query(at: event.locationInWindow, in: popup, owner: browser) else { return false }
            press = Press(popup: popup, browser: browser, query: query)
            return true
        }
        guard let previous, previous.popup === popup else { return false }
        if plain, let parent = previous.browser, parent.isVisible,
           popup.parent == nil || popup.parent === parent, query(at: event.locationInWindow, in: popup, owner: parent) == previous.query {
            _ = PBCatchException { _ = parent.makeFirstResponder(nil) }
            AddressBarCommit.openSearch(previous.query, in: parent, eventTimestamp: event.timestamp)
        }
        return true
    }

    /// Only the search row for exactly what the user typed. Other suggestions, buttons, the engine
    /// picker and switch-to-tab rows keep their own actions. A changed or unknown layout stays native.
    private static func query(at point: NSPoint, in popup: NSWindow, owner: NSWindow) -> String? {
        guard popup.isVisible, let content = popup.contentView else { return nil }
        var result: String?
        _ = PBCatchException {
            guard let editor = AddressBarCommit.addressBarEditor(in: owner), !editor.hasMarkedText() else { return }
            let typed = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !typed.isEmpty else { return }
            let hitPoint = content.superview?.convert(point, from: nil) ?? point
            var view = content.hitTest(hitPoint)
            while let candidate = view {
                if candidate is NSButton { return }
                if candidate.accessibilityIdentifier() == "SearchSuggestion" {
                    if firstTitle(in: candidate) == typed { result = typed }
                    return
                }
                if candidate.accessibilityRole() == .row { return }
                if let collection = candidate as? NSCollectionView,
                   let index = collection.indexPathForItem(at: collection.convert(point, from: nil)),
                   let row = collection.item(at: index)?.view,
                   row.accessibilityIdentifier() == "SearchSuggestion", firstTitle(in: row) == typed {
                    result = typed
                    return
                }
                view = candidate.superview
            }
        }
        return result
    }

    private static func firstTitle(in view: NSView) -> String? {
        guard !view.isHidden else { return nil }
        if let label = view as? NSTextField {
            let text = label.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return view.subviews.lazy.compactMap { firstTitle(in: $0) }.first
    }
}
