import SwiftUI

/// A menu item for a registered command.
struct CommandButton: View {
    let id: String
    let browser: Browser?

    var body: some View {
        let command = Commands[id]
        if let browser {
            Button(command.title(browser)) { Commands.run(id, in: browser) }
                .keyboardShortcut(Commands.shortcut(for: command, in: browser.settings).flatMap(\.native))
                .disabled(!command.enabled(browser))
        }
    }
}

extension Shortcut {
    private static let named: [String: KeyEquivalent] = ["tab": .tab, "return": .return, "escape": .escape, "space": .space,
        "left": .leftArrow, "right": .rightArrow, "up": .upArrow, "down": .downArrow, "delete": .delete]
    private static let codes: [UInt16: String] = [48: "tab", 36: "return", 53: "escape", 49: "space", 123: "left", 124: "right", 125: "down", 126: "up", 51: "delete"]

    var native: KeyboardShortcut? {
        guard let equivalent = Self.named[key] ?? key.first.map({ KeyEquivalent($0) }) else { return nil }
        var flags: EventModifiers = []
        if modifiers.contains(.control) { flags.insert(.control) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.command) { flags.insert(.command) }
        return KeyboardShortcut(equivalent, modifiers: flags)
    }

    init?(_ event: NSEvent) {
        var modifiers: Modifiers = []
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if let name = Self.codes[event.keyCode] { self.init(name, modifiers); return }
        // Read the key without Shift or Option, so ⇧⌘[ and ⌥⌘L mean the same thing on every layout.
        guard let key = event.characters(byApplyingModifiers: [])?.lowercased(), key.count == 1 else { return nil }
        self.init(key, modifiers)
    }
}
