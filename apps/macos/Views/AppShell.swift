import AppKit
import IchorCore

/// Pure AppKit application delegate managing Metal-rendered browser windows, private windows,
/// Settings window, native NSMenu bar and global shortcut interception. Zero SwiftUI.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static var onDidFinishLaunching: ((AppDelegate) -> Void)?
    let browser: Browser
    let renderer = Renderer(executable: Bundle.main.bundleURL.appending(path: "Contents/MacOS/Bloodletter"))
    var active: Browser
    private(set) var mainController: BrowserWindowController?
    private(set) var privateControllers: [ObjectIdentifier: BrowserWindowController] = [:]
    private var settingsController: SettingsWindowController?
    private var monitor: Any?
    private var privateObserver: (any NSObjectProtocol)?
    private var settingsObserver: (any NSObjectProtocol)?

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
        NSApp.appearance = NSAppearance(named: .darkAqua)
        buildMainMenu()

        let controller = BrowserWindowController(browser: browser, renderer: renderer, identifier: "browser", size: NSSize(width: 1240, height: 800)) { [weak self] in
            if let self { self.active = self.browser }
        }
        mainController = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)

        privateObserver = NotificationCenter.default.addObserver(forName: .openPrivateWindow, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.openPrivateWindow() }
        }
        settingsObserver = NotificationCenter.default.addObserver(forName: .openSettingsWindow, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.openSettingsWindow() }
        }

        browser.onSettings = { [weak self] settings in
            guard let self else { return }
            for ctrl in self.privateControllers.values { ctrl.browser.settings = settings }
        }

        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !ShortcutRecorder.isRecording, let shortcut = Shortcut(event), shortcut.isUsable,
                  let window = NSApp.keyWindow else { return event }
            if shortcut == Shortcut(",") {
                self.openSettingsWindow()
                return nil
            }
            if shortcut == Shortcut("q") {
                NSApp.terminate(nil)
                return nil
            }
            guard let command = Commands.command(using: shortcut, in: self.active.settings) else { return event }
            guard self.owns(window), window.attachedSheet == nil, NSApp.modalWindow == nil else {
                if !window.performKeyEquivalent(with: event), shortcut == Shortcut("w"), window.styleMask.contains(.closable) {
                    window.performClose(nil)
                }
                return nil
            }
            if Commands.run(command.id, in: self.active) { return nil }
            return event
        }

        Self.onDidFinishLaunching?(self)
    }

    func activeController() -> BrowserWindowController? {
        if active === browser { return mainController }
        return privateControllers.values.first { $0.browser === active } ?? mainController
    }

    func openPrivateWindow() {
        let priv = Browser()
        priv.settings = browser.settings
        let id = ObjectIdentifier(priv)
        let ctrl = BrowserWindowController(browser: priv, renderer: renderer, identifier: "private-\(UUID().uuidString.prefix(8))",
                                           size: NSSize(width: 1100, height: 760), onActive: { [weak self] in
            self?.active = priv
        }, onClose: { [weak self] in
            guard let self else { return }
            self.privateControllers[id] = nil
            if self.active === priv { self.active = self.browser }
            Task { await priv.dispose() }
        })
        privateControllers[id] = ctrl
        ctrl.showWindow(nil)
        ctrl.window?.makeKeyAndOrderFront(nil)
        active = priv
    }

    @objc func openSettingsWindow(_ sender: Any? = nil) {
        if settingsController == nil {
            settingsController = SettingsWindowController(browser: browser) { [weak self] in self?.active.isPrivate ?? true }
            mainController?.onProfileChange = { [weak self] in self?.settingsController?.refreshProfile() }
        }
        settingsController?.showWindow(nil)
        settingsController?.window?.makeKeyAndOrderFront(nil)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { browser.openExternal(url) }
    }

    private func owns(_ window: NSWindow?) -> Bool {
        window?.identifier?.rawValue.hasPrefix("browser") == true || window?.identifier?.rawValue.hasPrefix("private") == true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let running = browser.downloads.running.count + privateControllers.values.reduce(0) { $0 + $1.browser.downloads.running.count }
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
            for ctrl in privateControllers.values { await ctrl.browser.dispose() }
            await browser.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: Native AppKit Main Menu Bar

    private func buildMainMenu() {
        let main = NSMenu()
        func addTop(_ title: String, _ setup: (NSMenu) -> Void) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu(title: title)
            sub.autoenablesItems = false
            sub.delegate = self
            setup(sub)
            item.submenu = sub
            main.addItem(item)
        }

        addTop("Ichor") { menu in
            let prefs = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow(_:)), keyEquivalent: ",")
            prefs.target = self
            menu.addItem(prefs)
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: "Hide Ichor", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: "Quit Ichor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        }

        addTop("File") { menu in
            self.appendCommands(.tabs, to: menu)
            menu.addItem(.separator())
            self.appendCommands(.app, to: menu)
        }

        addTop("Edit") { menu in
            menu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
            menu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
            menu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
            menu.addItem(NSMenuItem(title: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a"))
        }

        addTop("View") { menu in
            self.appendCommands(.view, to: menu)
            menu.addItem(.separator())
            self.appendCommands(.panes, to: menu)
        }

        addTop("Navigate") { menu in self.appendCommands(.navigate, to: menu) }
        addTop("Page") { menu in self.appendCommands(.page, to: menu) }
        addTop("Intelligence") { menu in self.appendCommands(.intelligence, to: menu) }
        addTop("Workspaces") { menu in self.appendCommands(.workspaces, to: menu) }

        addTop("Window") { menu in
            menu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
            menu.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
            NSApp.windowsMenu = menu
        }

        NSApp.mainMenu = main
    }

    private func appendCommands(_ section: Command.Section, to menu: NSMenu) {
        for cmd in Commands.all where cmd.section == section {
            let item = NSMenuItem(title: cmd.title(active), action: #selector(runMenuCommand(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = cmd.id
            menu.addItem(item)
        }
    }

    @objc private func runMenuCommand(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String {
            Commands.run(id, in: active)
        } else if let wsID = sender.representedObject as? UUID,
                  let ws = browser.workspaces.first(where: { $0.id == wsID }) {
            browser.open(ws)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.title == "Workspaces" {
            // Keep static workspace commands, refresh dynamic workspace list
            while menu.items.count > Commands.all.filter({ $0.section == .workspaces }).count {
                menu.removeItem(at: menu.items.count - 1)
            }
            menu.addItem(.separator())
            for ws in browser.workspaces {
                let item = NSMenuItem(title: ws.name, action: #selector(runMenuCommand(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = ws.id
                item.state = ws === browser.workspace ? .on : .off
                item.isEnabled = true
                menu.addItem(item)
            }
        }
        for item in menu.items {
            guard let id = item.representedObject as? String else { continue }
            let cmd = Commands[id]
            item.title = cmd.title(active)
            item.isEnabled = cmd.enabled(active)
            if let sc = Commands.shortcut(for: cmd, in: active.settings) {
                item.keyEquivalent = sc.menuKeyEquivalent
                item.keyEquivalentModifierMask = sc.menuModifierMask
            } else {
                item.keyEquivalent = ""
                item.keyEquivalentModifierMask = []
            }
        }
    }
}
