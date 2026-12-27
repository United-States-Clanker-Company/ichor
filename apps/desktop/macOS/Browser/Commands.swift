import AppKit

/// Everything Ichor can be told to do. Menus, shortcuts and the palette all read this list, so none can drift from the others.
@MainActor struct Command: Identifiable {
    enum Section: String, CaseIterable {
        case tabs = "Tabs", navigate = "Navigate", view = "View", panes = "Panes", workspaces = "Workspaces", page = "Page", intelligence = "Intelligence", app = "Ichor"
    }

    let id: String
    let section: Section
    let title: (Browser) -> String
    var keywords = ""
    var shortcut: Shortcut?
    var enabled: (Browser) -> Bool = { _ in true }
    let run: (Browser) -> Void

    init(_ id: String, _ section: Section, _ title: @escaping (Browser) -> String, keywords: String = "", _ shortcut: Shortcut? = nil,
         enabled: @escaping (Browser) -> Bool = { _ in true }, run: @escaping (Browser) -> Void) {
        self.id = id
        self.section = section
        self.title = title
        self.keywords = keywords
        self.shortcut = shortcut
        self.enabled = enabled
        self.run = run
    }

    init(_ id: String, _ section: Section, _ title: String, keywords: String = "", _ shortcut: Shortcut? = nil,
         enabled: @escaping (Browser) -> Bool = { _ in true }, run: @escaping (Browser) -> Void) {
        self.init(id, section, { _ in title }, keywords: keywords, shortcut, enabled: enabled, run: run)
    }
}

@MainActor enum Commands {
    static let all: [Command] = tabs + navigate + view + panes + workspaces + page + intelligence + app
    private static let index = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    static subscript(id: String) -> Command {
        guard let command = index[id] else { preconditionFailure("Unknown command \(id)") }
        return command
    }

    static func shortcut(for command: Command, in settings: Settings) -> Shortcut? {
        switch settings.shortcuts[command.id] {
        case nil: command.shortcut
        case .removed: nil
        case .custom(let shortcut): shortcut
        }
    }

    static func command(using shortcut: Shortcut, in settings: Settings) -> Command? {
        all.first { Self.shortcut(for: $0, in: settings) == shortcut }
    }

    /// Gives a shortcut to one command and takes it from any other.
    static func assign(_ shortcut: Shortcut?, to command: Command, in settings: inout Settings) {
        if let shortcut, let owner = self.command(using: shortcut, in: settings), owner.id != command.id {
            settings.shortcuts[owner.id] = Settings.ShortcutChoice.removed
        }
        if shortcut == command.shortcut { settings.shortcuts[command.id] = nil }
        else { settings.shortcuts[command.id] = shortcut.map { .custom($0) } ?? Settings.ShortcutChoice.removed }
    }

    /// Runs a command if it applies right now.
    @discardableResult
    static func run(_ id: String, in browser: Browser) -> Bool {
        let command = self[id]
        guard command.enabled(browser) else { return false }
        command.run(browser)
        return true
    }

    private static let hasPage: (Browser) -> Bool = { $0.selected.url != nil }
    private static let hasWeb: (Browser) -> Bool = { $0.selected.web != nil }
    private static let manyTabs: (Browser) -> Bool = { $0.tabs.count > 1 }

    private static let tabs: [Command] = [
        Command("tab.new", .tabs, "New Tab", keywords: "open", Shortcut("t")) { $0.newTab(); $0.focusRequest += 1 },
        Command("file.open", .tabs, "Open File…", keywords: "local html", Shortcut("o")) { $0.chooseFile() },
        Command("tab.close", .tabs, "Close Tab", Shortcut("w")) { $0.close($0.selected) },
        Command("tab.closeOthers", .tabs, "Close Other Tabs", keywords: "hidden", Shortcut("w", [.command, .option]), enabled: manyTabs) { $0.closeOthers() },
        Command("tab.reopen", .tabs, "Reopen Closed Tab", keywords: "restore undo", Shortcut("t", [.command, .shift]), enabled: { !$0.closed.isEmpty }) { browser in
            Task { await browser.reopenClosed() }
        },
        Command("tab.reopenSession", .tabs, "Reopen Tabs Closed Together", keywords: "restore session workspace activity", enabled: { !$0.closed.isEmpty }) { browser in
            Task { await browser.reopenLastSession() }
        },
        Command("tab.pin", .tabs, { $0.selected.pinned ? "Unpin Tab" : "Pin Tab" }, Shortcut("p", [.command, .option])) { $0.togglePin($0.selected) },
        Command("tab.group", .tabs, "Group Tab", keywords: "folder new group", Shortcut("g", [.command, .option])) { $0.groupSelected() },
        Command("tab.ungroup", .tabs, "Remove Tab From Group", enabled: { $0.selected.group != nil }) { $0.move($0.selected, to: .loose) },
        Command("tab.up", .tabs, "Move Tab Up", keywords: "reorder", Shortcut("up", [.command, .option, .shift]), enabled: manyTabs) { $0.nudge(-1) },
        Command("tab.down", .tabs, "Move Tab Down", keywords: "reorder", Shortcut("down", [.command, .option, .shift]), enabled: manyTabs) { $0.nudge(1) },
        Command("tab.awake", .tabs, { $0.selected.keptAwake ? "Allow Tab to Rest" : "Keep Tab Awake" }, keywords: "suspend sleep memory") {
            $0.selected.keptAwake.toggle()
            $0.saveLater()
        },
        Command("tab.rest", .tabs, "Rest Hidden Tabs Now", keywords: "suspend sleep memory free", enabled: manyTabs) { browser in
            Task { await browser.sweep(.critical) }
        },
        Command("tab.duplicate", .tabs, "Duplicate Tab", enabled: hasPage) { $0.newTab($0.selected.url, after: $0.selected) },
    ]

    private static let navigate: [Command] = [
        Command("go.location", .navigate, "Open Location", keywords: "address url", Shortcut("l")) { $0.focusRequest += 1 },
        Command("go.back", .navigate, "Back", Shortcut("["), enabled: { $0.selected.canGoBack }) { $0.selected.back() },
        Command("go.forward", .navigate, "Forward", Shortcut("]"), enabled: { $0.selected.canGoForward }) { $0.selected.forward() },
        Command("go.reload", .navigate, "Reload", keywords: "refresh", Shortcut("r")) { $0.selected.reload() },
        Command("go.stop", .navigate, "Stop Loading", Shortcut("."), enabled: { $0.selected.web?.loading == true }) { $0.selected.web?.view.stopLoading() },
        Command("go.start", .navigate, "Start Page", keywords: "home", Shortcut("h", [.command, .shift])) { $0.selected.visit(nil) },
        Command("tab.previous", .navigate, "Previous Tab", Shortcut("tab", [.control, .shift]), enabled: manyTabs) { $0.cycle(-1) },
        Command("tab.next", .navigate, "Next Tab", Shortcut("tab", .control), enabled: manyTabs) { $0.cycle(1) },
    ] + (1...9).map { number in
        Command("tab.\(number)", .navigate, number == 9 ? "Last Tab" : "Tab \(number)", Shortcut("\(number)"),
                enabled: { number == 9 || $0.tabs.count >= number }) { $0.select(number: number) }
    }

    private static let view: [Command] = [
        Command("palette", .view, "Command Palette", keywords: "search find everything", Shortcut("k")) { $0.panel = $0.panel == .palette ? nil : .palette },
        Command("recall", .view, "Search History…", keywords: "recall memory remember read past", Shortcut("y"), enabled: { !$0.isPrivate }) { $0.panel = $0.panel == .recall ? nil : .recall },
        Command("view.sidebar", .view, { $0.settings.sidebarCollapsed ? "Expand Tabs" : "Collapse Tabs" }, keywords: "sidebar hide show", Shortcut("s", [.command, .control])) {
            $0.settings.sidebarCollapsed.toggle()
        },
        Command("view.zoomIn", .view, "Zoom In", keywords: "bigger", Shortcut("="), enabled: { $0.selected.url != nil && $0.selected.zoom < 300 }) { $0.selected.zoom += 25 },
        Command("view.zoomOut", .view, "Zoom Out", keywords: "smaller", Shortcut("-"), enabled: { $0.selected.url != nil && $0.selected.zoom > 50 }) { $0.selected.zoom -= 25 },
        Command("view.actualSize", .view, "Actual Size", keywords: "zoom reset", Shortcut("0"), enabled: { $0.selected.url != nil && $0.selected.zoom != 100 }) { $0.selected.zoom = 100 },
        Command("view.downloads", .view, "Downloads", keywords: "files saved", Shortcut("l", [.command, .option])) { $0.panel = $0.panel == .downloads ? nil : .downloads },
    ]

    private static let panes: [Command] = [
        Command("pane.right", .panes, "Split Right", keywords: "pane view side", Shortcut("d"), enabled: { $0.workspace.layout.tabs.count < Layout.maximumPanes }) { $0.split(.row) },
        Command("pane.down", .panes, "Split Down", keywords: "pane view below", Shortcut("d", [.command, .shift]), enabled: { $0.workspace.layout.tabs.count < Layout.maximumPanes }) { $0.split(.column) },
        Command("pane.close", .panes, "Close Pane", keywords: "split unsplit", Shortcut("w", [.command, .control]), enabled: { $0.workspace.layout.isSplit }) { $0.closePane() },
        Command("pane.next", .panes, "Next Pane", Shortcut("]", [.command, .control]), enabled: { $0.workspace.layout.isSplit }) { $0.focusPane(1) },
        Command("pane.previous", .panes, "Previous Pane", Shortcut("[", [.command, .control]), enabled: { $0.workspace.layout.isSplit }) { $0.focusPane(-1) },
    ]

    private static let workspaces: [Command] = [
        Command("workspace.manage", .workspaces, "Workspaces and Profiles…", keywords: "new rename delete switch", Shortcut("e", [.command, .shift]), enabled: { !$0.isPrivate }) { $0.panel = .workspaces },
        Command("workspace.new", .workspaces, "New Workspace", Shortcut("n", [.command, .control]), enabled: { !$0.isPrivate }) {
            $0.newWorkspace(named: "Workspace \($0.workspaces.count + 1)")
        },
        Command("workspace.next", .workspaces, "Next Workspace", Shortcut("right", [.command, .control]), enabled: { $0.workspaces.count > 1 }) { $0.cycleWorkspace(1) },
        Command("workspace.previous", .workspaces, "Previous Workspace", Shortcut("left", [.command, .control]), enabled: { $0.workspaces.count > 1 }) { $0.cycleWorkspace(-1) },
    ]

    private static let page: [Command] = [
        Command("page.find", .page, "Find in Page…", keywords: "search text", Shortcut("f"), enabled: hasWeb) { $0.beginFind() },
        Command("page.findNext", .page, "Find Next", Shortcut("g"), enabled: { $0.isFinding && !$0.findText.isEmpty }) { $0.find(step: 1) },
        Command("page.findPrevious", .page, "Find Previous", Shortcut("g", [.command, .control]), enabled: { $0.isFinding && !$0.findText.isEmpty }) { $0.find(step: -1) },
        Command("page.reader", .page, { $0.selected.reader == nil ? "Show Reader" : "Show Original" }, keywords: "read article bloodletter", Shortcut("r", [.command, .shift]), enabled: hasWeb) { browser in
            Task { await browser.toggleReader() }
        },
        Command("page.save", .page, "Save Page Offline", keywords: "snapshot archive copy", Shortcut("s", [.command, .shift]), enabled: { $0.selected.web != nil && !$0.isPrivate }) { browser in
            Task { await browser.saveSnapshot() }
        },
        Command("page.pdf", .page, "Export Reader as PDF…", keywords: "save document", Shortcut("e"), enabled: { $0.selected.reader != nil }) { browser in
            Task { await browser.exportReader() }
        },
        Command("page.export", .page, "Export PNG…", keywords: "save image", Shortcut("s"), enabled: { $0.selected.frame != nil }) { $0.export() },
        Command("page.print", .page, "Print…", keywords: "pdf save", Shortcut("p"), enabled: hasWeb) { browser in
            guard let view = browser.selected.web?.view, let window = view.window else { return }
            let operation = view.printOperation(with: .shared)
            operation.view?.frame = view.bounds
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        },
        Command("page.copy", .page, "Copy Address", keywords: "url link", Shortcut("c", [.command, .shift]), enabled: hasPage) { browser in
            guard let url = browser.selected.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([url as NSURL])
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        },
        Command("page.reveal", .page, "Show in Finder", enabled: { $0.selected.url?.isFileURL == true }) { browser in
            if let url = browser.selected.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        },
        Command("page.passwords", .page, "Open Passwords", keywords: "login credentials keychain", enabled: { _ in Passwords.app != nil }) { _ in Passwords.open() },
    ]

    private static let intelligence: [Command] = [
        Command("ai.research", .intelligence, "Ask About Pages…", keywords: "ai claude chatgpt compare report extract table summary changes research", Shortcut("k", [.command, .shift])) {
            $0.panel = $0.panel == .research ? nil : .research
        },
        Command("ai.automation", .intelligence, { $0.showsAutomation ? "Hide Automation" : "Show Automation" }, keywords: "ai workflow fill click activity", Shortcut("a", [.command, .shift])) {
            $0.showsAutomation.toggle()
        },
        Command("chatgpt.toggle", .intelligence, { $0.chatGPT.isPresented ? "Hide ChatGPT" : "Show ChatGPT" }, keywords: "ai sidebar", Shortcut("g", [.command, .shift]),
                enabled: { !$0.isPrivate }) { $0.chatGPT.isPresented.toggle() },
    ]

    private static let app: [Command] = [
        Command("window.private", .app, "New Private Window", keywords: "incognito", Shortcut("n", [.command, .shift])) { _ in
            NotificationCenter.default.post(name: .openPrivateWindow, object: nil)
        },
    ]
}

extension Notification.Name {
    static let openPrivateWindow = Notification.Name("IchorOpenPrivateWindow")
}

/// macOS owns passwords. Ichor only opens its manager.
@MainActor enum Passwords {
    static let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Passwords")
    static func open() { if let app { NSWorkspace.shared.openApplication(at: app, configuration: .init()) } }
}
