import AppKit

/// Safari selects each new tab on the next main-loop turn. While the strip is
/// hidden, the outgoing tab still contains the throwaway start page. Rendering
/// its preview forces a full layout for each tab. Let Safari take all previews
/// again before the first real navigation, even if a restore ends early.
@MainActor
enum SafariRestorePreviews {
    private static var windows = Set<ObjectIdentifier>()

    private static func isPlaceholder(_ provider: AnyObject?) -> Bool {
        guard let controller = provider as? NSViewController,
              NSStringFromClass(type(of: controller)) == "TabContentViewController",
              let window = controller.viewIfLoaded?.window,
              windows.contains(ObjectIdentifier(window)),
              window.alphaValue == 0, window.ignoresMouseEvents else { return false }
        #if DEBUG
        FirstTabPresentation.mark("previewSkipped")
        #endif
        return true
    }

    private struct Hook {
        let method: Method
        let original: IMP
        let temporary: IMP
    }

    // Keep one trampoline alive for the process. A caller could have obtained
    // its IMP just before the original method is restored. Off-main calls always go
    // directly to Safari, without touching AppKit or the main actor.
    private nonisolated static func makeHook() -> Hook? {
        let selector = NSSelectorFromString("takeSnapshotWithProvider:ifHasShownInWindowOnly:")
        // Optional and deliberately exact. An inherited implementation would
        // affect unrelated caches. A different ABI must keep Safari's own path.
        guard let owner = NSClassFromString("CustomViewSnapshotCache"),
              let method = class_getInstanceMethod(owner, selector),
              class_getSuperclass(owner).flatMap({ class_getInstanceMethod($0, selector) }) != method,
              let encoding = method_getTypeEncoding(method),
              String(cString: encoding) == "v28@0:8@16B24" else { return nil }
        let original = method_getImplementation(method)
        typealias Call = @convention(c) (AnyObject, Selector, AnyObject?, Bool) -> Void
        let call = unsafeBitCast(original, to: Call.self)
        let replacement: @convention(block) (AnyObject, AnyObject?, Bool) -> Void = { cache, provider, shownOnly in
            if Thread.isMainThread, MainActor.assumeIsolated({ isPlaceholder(provider) }) { return }
            call(cache, selector, provider, shownOnly)
        }
        return Hook(method: method, original: original, temporary: imp_implementationWithBlock(replacement))
    }

    private static let hook = makeHook()

    /// Call the returned closure before submitting pages or revealing a window.
    /// A second caller that could not start a scope cannot end the first one.
    static func skipBlankPreviews(in hidden: [NSWindow]) -> (@MainActor () -> Void)? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["LUMEN_TEST_NATIVE_PREVIEWS"] == "1" {
            FirstTabPresentation.mark("nativePreviews")
            return nil
        }
        #endif
        guard windows.isEmpty, !hidden.isEmpty, let hook,
              method_getImplementation(hook.method) == hook.original else { return nil }
        windows = Set(hidden.map(ObjectIdentifier.init))
        method_setImplementation(hook.method, hook.temporary)
        #if DEBUG
        FirstTabPresentation.mark("previewBegin")
        #endif
        return {
            windows.removeAll()
            if method_getImplementation(hook.method) == hook.temporary {
                method_setImplementation(hook.method, hook.original)
            }
            #if DEBUG
            if method_getImplementation(hook.method) == hook.original { FirstTabPresentation.mark("previewRestored") }
            #endif
        }
    }
}
