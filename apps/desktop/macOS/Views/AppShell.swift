import SwiftUI

@MainActor @Observable final class AppDelegate: NSObject, NSApplicationDelegate {
    let browser: Browser
    @ObservationIgnored let renderer = Renderer(executable: Bundle.main.bundleURL.appending(path: "Contents/MacOS/Bloodletter"))
    /// The browser whose window has the keyboard. Commands act on this one.
    var active: Browser
    @ObservationIgnored private var privateBrowsers: [ObjectIdentifier: Browser] = [:]
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var clicks: Any?

    override init() {
        do {
            let (library, session) = try Library.open(Library.defaultFolder)
            browser = Browser(library: library, session: session)
        } catch {
            browser = Browser()
            browser.message = "Ichor can’t open its saved data, so this session won’t be saved. \(error.localizedDescription)"
        }
        active = browser
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        // Pages see key presses before menus do. Ichor's own shortcuts are taken here first, so no page can take ⌘K or ⌘W away.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !ShortcutRecorder.isRecording, let shortcut = Shortcut(event), shortcut.isUsable, let window = NSApp.keyWindow,
                  let command = Commands.command(using: shortcut, in: self.active.settings) else { return event }
            guard self.owns(window), window.attachedSheet == nil, NSApp.modalWindow == nil else {
                // Settings or a panel has the keyboard. Its own keys work, and nothing happens to the browser behind it.
                if !window.performKeyEquivalent(with: event), shortcut == Shortcut("w"), window.styleMask.contains(.closable) { window.performClose(nil) }
                return nil
            }
            if Commands.run(command.id, in: self.active) { return nil }
            // A command that cannot run right now leaves the key to the page. Its disabled menu item would swallow it.
            guard let page = self.active.selected.web?.view, (NSApp.keyWindow?.firstResponder as? NSView)?.isDescendant(of: page) == true else { return event }
            _ = page.performKeyEquivalent(with: event)
            return nil
        }
        // Clicks go straight to web content, so focus follows them here rather than through a gesture.
        clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, self.active.panel == nil, let id = PaneAnchor.tab(at: event), let tab = self.active.workspace[id], tab !== self.active.selected { self.active.select(tab) }
            return event
        }
        browser.onSettings = { [weak self] settings in self?.privateBrowsers.values.forEach { $0.settings = settings } }
    }

    private func owns(_ window: NSWindow?) -> Bool { window?.identifier?.rawValue.hasPrefix("browser") == true || window?.identifier?.rawValue.hasPrefix("private") == true }

    func makePrivate() -> Browser {
        let browser = Browser()
        browser.settings = self.browser.settings
        privateBrowsers[ObjectIdentifier(browser)] = browser
        return browser
    }

    func end(_ private: Browser) {
        privateBrowsers[ObjectIdentifier(`private`)] = nil
        if active === `private` { active = browser }
        Task { await `private`.dispose() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let running = browser.downloads.running.count + privateBrowsers.values.reduce(0) { $0 + $1.downloads.running.count }
        if running > 0 {
            let alert = NSAlert()
            alert.messageText = running == 1 ? "A download is still in progress." : "\(running) downloads are still in progress."
            alert.informativeText = "You can resume them from Downloads next time if the server allows it."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Keep Downloading")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        for window in sender.windows { window.orderOut(nil) }
        Task {
            for item in privateBrowsers.values { await item.dispose() }
            await browser.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct BrowserWindow: View {
    @Bindable var browser: Browser
    let renderer: Renderer
    var onActive: () -> Void = {}
    @Environment(\.openWindow) private var openWindow
    @Environment(\.controlActiveState) private var state

    var body: some View {
        BrowserView(browser: browser, renderer: renderer)
            .frame(minWidth: 680, minHeight: 460)
            .preferredColorScheme(.dark)
            .onReceive(NotificationCenter.default.publisher(for: .openPrivateWindow)) { _ in if !browser.isPrivate { openWindow(id: "private") } }
            .onChange(of: state, initial: true) { if state == .key { onActive() } }
    }
}

struct PrivateWindow: View {
    let delegate: AppDelegate
    @State private var browser: Browser?

    var body: some View {
        Group {
            if let browser { BrowserWindow(browser: browser, renderer: delegate.renderer) { delegate.active = browser } } else { Color.ink }
        }
        .onAppear { if browser == nil { browser = delegate.makePrivate() } }
        .onDisappear { if let browser { delegate.end(browser) }; browser = nil }
    }
}

struct MenuCommands: SwiftUI.Commands {
    let delegate: AppDelegate
    private var browser: Browser { delegate.active }

    var body: some SwiftUI.Commands {
        CommandGroup(replacing: .newItem) { items(.tabs); Divider(); items(.app) }
        CommandGroup(replacing: .saveItem) {}
        CommandGroup(replacing: .printItem) {}
        CommandGroup(after: .toolbar) { items(.view); Divider(); items(.panes); Divider() }
        CommandMenu("Navigate") { items(.navigate) }
        CommandMenu("Page") { items(.page) }
        CommandMenu("Intelligence") { items(.intelligence) }
        CommandMenu("Workspaces") {
            items(.workspaces)
            Divider()
            ForEach(delegate.browser.workspaces) { item in Button(item.name) { delegate.browser.open(item) } }
        }
    }

    private func items(_ section: Command.Section) -> some View {
        ForEach(Commands.all.filter { $0.section == section }) { CommandButton(id: $0.id, browser: browser) }
    }
}
