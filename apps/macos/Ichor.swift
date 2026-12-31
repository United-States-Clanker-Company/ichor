import AppKit

/// Pure AppKit + Metal entry point. Zero SwiftUI, zero WebKit.
@main enum IchorMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
