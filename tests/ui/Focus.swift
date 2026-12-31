import AppKit

/// The trial window behaves as the focused, visible one without taking the keyboard from whoever is using this Mac.
enum Focus {
    nonisolated(unsafe) static weak var window: NSWindow?

    @MainActor static func simulate() {
        func replace(_ type: AnyClass, _ name: String, _ block: Any) {
            method_setImplementation(class_getInstanceMethod(type, NSSelectorFromString(name))!, imp_implementationWithBlock(block))
        }
        replace(NSApplication.self, "keyWindow", { _ in window } as @convention(block) (NSApplication) -> NSWindow?)
        replace(NSApplication.self, "isActive", { _ in true } as @convention(block) (NSApplication) -> Bool)
        replace(NSWindow.self, "isKeyWindow", { $0 === window } as @convention(block) (NSWindow) -> Bool)
        replace(NSWindow.self, "isMainWindow", { $0 === window } as @convention(block) (NSWindow) -> Bool)
        replace(NSWindow.self, "occlusionState", { _ in NSWindow.OcclusionState.visible.rawValue } as @convention(block) (NSWindow) -> UInt)
    }

    @MainActor static func move(to next: NSWindow) {
        guard next !== window else { return }
        // Let AppKit route queued events before isKeyWindow reports success.
        // Calling becomeKey directly only restores the responder and posts
        // the notification. Keys can still go missing after another window closes.
        next.orderFrontRegardless()
        next.makeKey()
        window = next
    }
}
