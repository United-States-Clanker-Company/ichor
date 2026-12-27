import SwiftUI

@main
struct Ichor: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("Ichor", id: "browser") {
            BrowserWindow(browser: delegate.browser, renderer: delegate.renderer) { delegate.active = delegate.browser }
                .onOpenURL { delegate.browser.openExternal($0) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1240, height: 800)
        .commands { MenuCommands(delegate: delegate) }

        WindowGroup("Private", id: "private") {
            PrivateWindow(delegate: delegate)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 760)
        .handlesExternalEvents(matching: [])

        SwiftUI.Settings { SettingsView(browser: delegate.browser) }
    }
}
