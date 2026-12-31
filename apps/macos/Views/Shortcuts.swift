import AppKit
import IchorCore

extension Shortcut {
    private static let codes: [UInt16: String] = [
        48: "tab", 36: "return", 53: "escape", 49: "space",
        123: "left", 124: "right", 125: "down", 126: "up", 51: "delete",
    ]

    private static let keyEquivalents: [String: String] = [
        "tab": "\t", "return": "\r", "escape": "\u{1b}", "space": " ",
        "left": String(UnicodeScalar(NSLeftArrowFunctionKey)!),
        "right": String(UnicodeScalar(NSRightArrowFunctionKey)!),
        "up": String(UnicodeScalar(NSUpArrowFunctionKey)!),
        "down": String(UnicodeScalar(NSDownArrowFunctionKey)!),
        "delete": "\u{08}",
    ]

    var menuKeyEquivalent: String {
        Self.keyEquivalents[key] ?? key
    }

    var menuModifierMask: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.control) { flags.insert(.control) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.command) { flags.insert(.command) }
        return flags
    }

    init?(_ event: NSEvent) {
        var modifiers: Modifiers = []
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if let name = Self.codes[event.keyCode] { self.init(name, modifiers); return }
        guard let key = event.characters(byApplyingModifiers: [])?.lowercased(), key.count == 1 else { return nil }
        self.init(key, modifiers)
    }
}

/// Pure AppKit key-press recorder for Settings shortcut customization.
@MainActor final class ShortcutRecorder {
    private(set) static var isRecording = false
    private var monitor: Any?
    private var watch: (any NSObjectProtocol)?

    func begin(in window: NSWindow?, done: @escaping @MainActor (Shortcut?) -> Void) {
        end()
        Self.isRecording = true
        watch = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.end()
                done(nil)
            }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard event.window === window else { return event }
            guard let shortcut = Shortcut(event) else { return nil }
            if shortcut.key == "escape" {
                self?.end()
                done(nil)
            } else if shortcut.isUsable || shortcut.key == "delete" {
                self?.end()
                done(shortcut)
            }
            return nil
        }
    }

    func end() {
        Self.isRecording = false
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        if let watch { NotificationCenter.default.removeObserver(watch); self.watch = nil }
    }
}
