import AppKit
import BloodletterWeb
import Foundation
import IchorCore
import IchorMetal
import IchorReader
import IchorUI
import Metal

/// Pure AppKit + Metal window controller owning one `NSWindow` and one `MetalHostView`
/// (`CAMetalLayer`). Renders all browser chrome, start pages, split panes, Bloodletter documents,
/// overlays, and dialogs directly through Metal with zero SwiftUI and zero WebKit.
@MainActor final class BrowserWindowController: NSWindowController, NSWindowDelegate, MetalWindowDelegate {
    let browser: Browser
    let renderer: Renderer
    let hostView: MetalHostView
    private let onActive: () -> Void
    private let onClose: (() -> Void)?
    var onProfileChange: (() -> Void)?

    // Retained layers reused across frames
    private var sidebarLayer = DesktopLayer(clipRect: .zero, scale: 2)
    private let sidebarRows = DesktopLayer(clipRect: .zero, scale: 2)
    private var toolbarLayer = DesktopLayer(clipRect: .zero, scale: 2)
    private var chromeOverlayLayer = DesktopLayer(clipRect: .zero, scale: 2)
    private var panelLayer = DesktopLayer(clipRect: .zero, scale: 2)
    private var drawerLayer = DesktopLayer(clipRect: .zero, scale: 2)
    @MainActor private final class PaneLayers {
        var backdrop: DesktopLayer?
        let body = DesktopLayer(clipRect: .zero, scale: 2)
        let chrome = DesktopLayer(clipRect: .zero, scale: 2)
        var preview: (image: CGImage, texture: MTLTexture)?
        var document: ChromeRenderer.DocumentIndex?
    }
    private var paneLayers: [PaneLayers] = []
    private var artwork: FrameTexture?
    private var animatesArtwork = false

    // Interactive state
    private let panelState = PanelState()
    private var lastPanel: Browser.Panel?
    private var lastFocusRequest = 0
    private var lastFindRequest = 0
    private var findDocument: UUID?
    private var lastSelectedTabID: UUID?
    private var recentHistory: [HistoryEntry] = []
    private var recentTask: Task<Void, Never>?
    private var recentStart: UUID?
    private var activeProfile: UUID?
    private var historyRevision: UUID?
    private var hoveredID: String?
    private var sidebarScrollY: CGFloat = 0
    private var sidebarScrollLimit: CGFloat = 0
    private var toolbarOverflow: [String] = []
    private lazy var activateControl: DesktopLayer.ControlAction = { [weak self] kind, point in
        guard let self, browser.panel == nil else { return }
        activate(kind, at: point)
    }
    private var startScrollY: CGFloat = 0
    private var draggingSidebar = false
    private var dragStartX: CGFloat = 0
    private var dragStartWidth: Double = 232
    private var draggingSplit: (id: UUID, axis: Layout.Axis, length: CGFloat, startFraction: Double, startPos: CGFloat)?
    private var activeFieldID: String?
    private let automationDrawer = AutomationDrawer()
    private var localRenderTasks: [UUID: (width: Int, revision: UUID, task: Task<Void, Never>)] = [:]
    private var webLayoutTasks: [UUID: Task<Void, Never>] = [:]
    private typealias ReaderViewport = (size: CGSize, scale: Double, zoom: Int)
    private var readerLayouts: [UUID: (viewport: ReaderViewport, task: Task<Void, Never>, passage: String?)] = [:]
    private var noticeTask: Task<Void, Never>?
    private var lastNotice: String?
    private var announcedMessage: String?

    // Metal text fields (all support full macOS IME via NSTextInputClient!)
    let addressField: MetalTextField
    let findField: MetalTextField
    let panelSearchField: MetalTextField
    let panelAuxField: MetalTextField
    let promptUserField: MetalTextField
    let promptPassField: MetalTextField
    private var editingPrompt: UUID?
    private var pageEditor: (visit: UUID, control: Int, field: MetalTextField)?

    init(browser: Browser, renderer: Renderer, identifier: String, size: NSSize,
         onActive: @escaping () -> Void, onClose: (() -> Void)? = nil) {
        self.browser = browser
        self.renderer = renderer
        self.onActive = onActive
        self.onClose = onClose
        self.hostView = MetalHostView(frame: NSRect(origin: .zero, size: size))

        self.addressField = MetalTextField(id: "address", text: browser.address, placeholder: "Search or enter an address", size: 13)
        self.findField = MetalTextField(id: "find", text: "", placeholder: "Find in page", size: 13)
        self.panelSearchField = MetalTextField(id: "panel.search", text: "", placeholder: "Search tabs, commands, history or the web", size: 18)
        self.panelAuxField = MetalTextField(id: "panel.aux", text: "", placeholder: "New profile name", size: 13)
        self.promptUserField = MetalTextField(id: "prompt.user", text: "", placeholder: "User name", size: 13)
        self.promptPassField = MetalTextField(id: "prompt.pass", text: "", placeholder: "Password", isSecure: true, size: 13)

        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        win.identifier = NSUserInterfaceItemIdentifier(identifier)
        win.title = browser.isPrivate ? "Private" : "Ichor"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = false
        win.minSize = NSSize(width: 680, height: 460)
        win.backgroundColor = NSColor(red: 0.024, green: 0.035, blue: 0.047, alpha: 1)
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = hostView
        win.center()
        super.init(window: win)
        win.delegate = self
        hostView.delegate = self

        wireTextFields()
        browser.onChange = { [weak self] in self?.browserDidChange() }
        browser.onRecallChange = { [weak self] in self?.refreshHistory() }
        browserDidChange()

        let nc = NotificationCenter.default
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            nc.addObserver(self, selector: #selector(appVisibilityChanged), name: name, object: NSApp)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appVisibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func wireTextFields() {
        addressField.onChange = { [weak self] txt in self?.browser.address = txt }
        addressField.onSubmit = { [weak self] in
            guard let self else { return }
            self.browser.address = self.addressField.text
            self.activeFieldID = nil
            self.browser.submit()
            self.hostView.setNeedsRender()
        }
        addressField.onCancel = { [weak self] in
            guard let self else { return }
            self.activeFieldID = nil
            self.browser.syncAddressFromSelected()
            self.addressField.setText(self.browser.address)
            self.hostView.setNeedsRender()
        }

        findField.onChange = { [weak self] txt in
            guard let self else { return }
            self.browser.findText = txt
            self.browser.find(step: 0)
        }
        findField.onSubmit = { [weak self] in
            guard let self else { return }
            let back = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            self.browser.find(step: back ? -1 : 1)
        }
        findField.onCancel = { [weak self] in
            guard let self else { return }
            self.activeFieldID = nil
            self.browser.endFind()
        }

        panelSearchField.onChange = { [weak self] txt in
            guard let self else { return }
            switch self.browser.panel {
            case .palette:
                self.panelState.filterPalette(query: txt, browser: self.browser) { [weak self] in self?.hostView.setNeedsRender() }
                self.hostView.setNeedsRender()
            case .recall:
                self.panelState.loadRecall(query: txt, browser: self.browser) { [weak self] in self?.hostView.setNeedsRender() }
            case .research:
                self.browser.research.question = txt
                self.hostView.setNeedsRender()
            default: break
            }
        }
        panelSearchField.onSubmit = { [weak self] in
            guard let self else { return }
            let cmd = NSApp.currentEvent?.modifierFlags.contains(.command) == true
            switch self.browser.panel {
            case .palette: self.panelState.executePaletteSelection(browser: self.browser, inNewTab: cmd)
            case .recall: self.panelState.openRecallSelection(query: self.panelSearchField.text, browser: self.browser)
            case .workspaces: self.createWorkspaceFromField()
            case .research: self.researchAction("research.review")
            default: break
            }
            self.hostView.setNeedsRender()
        }
        panelSearchField.onCancel = { [weak self] in
            self?.browser.panel = nil
            self?.activeFieldID = nil
        }
        panelSearchField.onArrow = { [weak self] delta in
            guard let self else { return false }
            if self.browser.panel == .palette, !self.panelState.paletteEntries.isEmpty {
                let c = self.panelState.paletteEntries.count
                self.panelState.paletteSelection = (self.panelState.paletteSelection + delta + c) % c
                self.hostView.setNeedsRender()
                return true
            }
            if self.browser.panel == .recall {
                let c = !self.panelSearchField.text.trimmingCharacters(in: .whitespaces).isEmpty
                    ? self.panelState.recallResults.count
                    : self.panelState.recallShowsSaved ? self.panelState.recallSaved.count : self.panelState.recallDays.flatMap(\.entries).count
                if c > 0 {
                    self.panelState.recallSelection = min(c - 1, max(0, self.panelState.recallSelection + delta))
                    self.hostView.setNeedsRender()
                }
                return true
            }
            return false
        }

        panelAuxField.onChange = { [weak self] columns in
            guard let self, browser.panel == .research else { return }
            browser.research.fields = columns.replacingOccurrences(of: ",", with: "\n")
        }
        panelAuxField.onSubmit = { [weak self] in
            guard let self else { return }
            if browser.panel == .research { researchAction("research.review") }
            else { createProfileFromField() }
        }
        panelAuxField.onCancel = { [weak self] in self?.browser.panel = nil; self?.activeFieldID = nil }

        promptUserField.onTab = { [weak self] _ in
            guard let self else { return false }
            if case .signIn = self.browser.selected.web?.prompts.first?.kind {
                self.activeFieldID = "prompt.pass"
                self.hostView.setNeedsRender()
                return true
            }
            return false
        }
        promptUserField.onSubmit = { [weak self] in self?.submitActivePrompt() }
        promptUserField.onCancel = { [weak self] in self?.cancelActivePrompt() }
        promptPassField.onSubmit = { [weak self] in self?.submitActivePrompt() }
        promptPassField.onCancel = { [weak self] in self?.cancelActivePrompt() }
    }

    private func browserDidChange() {
        // Handle focus requests
        if browser.focusRequest != lastFocusRequest {
            lastFocusRequest = browser.focusRequest
            browser.panel = nil
            browser.syncAddressFromSelected()
            addressField.setText(browser.address, selectAll: true)
            activeFieldID = "address"
            window?.makeFirstResponder(hostView)
        }
        if browser.findRequest != lastFindRequest {
            lastFindRequest = browser.findRequest
            findField.setText(browser.findText, selectAll: true)
            activeFieldID = "find"
            window?.makeFirstResponder(hostView)
        }
        // A search can begin while Back is loading, or continue across a
        // Reader transition. Search each newly displayed document once.
        if browser.isFinding {
            let tab = browser.selected
            let document: UUID?
            if let reader = tab.reader { document = reader.layout == nil ? nil : reader.id }
            else { document = tab.web?.loading == false ? tab.web?.visit : nil }
            if let document, document != findDocument {
                findDocument = document
                if !browser.findText.isEmpty { browser.find(step: 0) }
            }
        } else {
            findDocument = nil
            if activeFieldID == "find" { activeFieldID = nil }
        }
        let changedSelection = browser.selected.id != lastSelectedTabID
        if changedSelection {
            lastSelectedTabID = browser.selected.id
            if activeFieldID == "address" { activeFieldID = nil }
            browser.syncAddressFromSelected()
            addressField.setText(browser.address)
        } else if activeFieldID != "address" {
            addressField.setText(browser.address)
        }

        let profile = browser.workspace.context.profile.id
        let changedProfile = profile != activeProfile
        let changedHistory = browser.historyRevision[profile] != historyRevision
        activeProfile = profile
        historyRevision = browser.historyRevision[profile]
        if changedProfile { onProfileChange?() }
        let start = browser.shown.first { $0.url == nil && $0.reader == nil }?.id
        if changedProfile || changedHistory || start != recentStart || (start != nil && changedSelection) {
            recentStart = start
            refreshRecent()
        }

        // Panel transitions
        if browser.panel != lastPanel || changedProfile {
            panelState.dismissSearch()
            panelState.panelScrollY = 0
            panelState.creationProfile = nil
            panelState.profileOffset = browser.profiles.firstIndex(where: { $0.id == browser.workspace.context.profile.id }) ?? 0
            panelState.recallShowsSaved = false
            lastPanel = browser.panel
            panelSearchField.setText("")
            panelAuxField.setText("")
            if let panel = browser.panel {
                switch panel {
                case .palette:
                    panelSearchField.placeholder = "Search tabs, commands, history or the web"
                    panelState.preparePalette(browser: browser)
                    activeFieldID = "panel.search"
                case .recall:
                    panelSearchField.placeholder = "What do you remember? Words, a site, or when you read it"
                    panelState.loadRecall(query: "", browser: browser) { [weak self] in self?.hostView.setNeedsRender() }
                    activeFieldID = "panel.search"
                case .workspaces:
                    panelSearchField.placeholder = "New workspace name"
                    panelAuxField.placeholder = "New profile name"
                    activeFieldID = "panel.search"
                case .research:
                    panelSearchField.placeholder = "Ask about the pages you ticked"
                    refreshOpenSearch()
                    activeFieldID = "panel.search"
                case .downloads:
                    activeFieldID = nil
                }
            } else if activeFieldID == "panel.search" || activeFieldID == "panel.aux" {
                activeFieldID = nil
            }
        } else if changedHistory { refreshOpenSearch() }

        syncEditors()

        // Auto-dismiss toast notice after 2.2s
        if browser.notice != lastNotice {
            lastNotice = browser.notice
            noticeTask?.cancel()
            if let current = browser.notice {
                noticeTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2.2))
                    if !Task.isCancelled, self?.browser.notice == current { self?.browser.notice = nil }
                }
            }
        }

        announceMessage()
        syncEtchingViewer()
        hostView.setNeedsRender()
    }

    private func announceMessage() {
        guard browser.panel == nil, window?.isKeyWindow == true, browser.message != announcedMessage else { return }
        announcedMessage = browser.message
        if let message = announcedMessage, NSWorkspace.shared.isVoiceOverEnabled {
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    private func refreshHistory() {
        historyRevision = browser.historyRevision[browser.workspace.context.profile.id]
        refreshRecent()
        refreshOpenSearch()
        hostView.setNeedsRender()
    }

    private func refreshOpenSearch() {
        switch browser.panel {
        case .research:
            let question = browser.research.question
            if panelSearchField.text != question { panelSearchField.setText(question) }
            panelAuxField.placeholder = "Fields to extract, separated by commas"
            panelAuxField.setText(browser.research.fields.replacingOccurrences(of: "\n", with: ","))
            panelState.loadResearch(browser: browser) { [weak self] in self?.hostView.setNeedsRender() }
        case .recall:
            panelState.loadRecall(query: panelSearchField.text, browser: browser) { [weak self] in self?.hostView.setNeedsRender() }
        case .palette:
            panelState.preparePalette(browser: browser)
            if !panelSearchField.text.isEmpty {
                panelState.filterPalette(query: panelSearchField.text, browser: browser) { [weak self] in self?.hostView.setNeedsRender() }
            }
        default: break
        }
    }

    private func researchAction(_ id: String) {
        guard browser.panel == .research, let session = browser.madeResearch else { return }
        Task { [weak self] in
            guard let self, browser.panel == .research, browser.madeResearch === session else { return }
            await panelState.research.press(id, session: session)
            hostView.setNeedsRender()
            await session.finish()
            hostView.setNeedsRender()
        }
    }

    private func refreshRecent() {
        recentTask?.cancel()
        recentHistory = []
        guard recentStart != nil, !browser.isPrivate else { return }
        let context = browser.workspace.context
        let revision = browser.historyRevision[context.profile.id]
        recentTask = Task { [weak self] in
            guard let self, !Task.isCancelled, browser.workspace.context === context else { return }
            let rows = await browser.recentlyRead(3)
            guard !Task.isCancelled, browser.workspace.context === context, browser.historyRevision[context.profile.id] == revision else { return }
            recentHistory = rows
            hostView.setNeedsRender()
        }
    }

    @objc private func appVisibilityChanged() { syncEtchingViewer(); hostView.setNeedsRender() }

    func handleWindowVisibilityChanged() { syncEtchingViewer() }

    private var hasVisibleStartPage: Bool { visibleStartPaneCount > 0 }

    var visibleStartPaneCount: Int {
        browser.workspace.visible.filter { $0.url == nil && $0.reader == nil }.count
    }

    func paneRect(for tabID: UUID) -> CGRect? { hostView.paneRects[tabID] }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        syncEtchingViewer()
        hostView.renderNow()
    }

    private var isWindowVisibleOnScreen: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible) && !NSApp.isHidden
    }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func syncEtchingViewer() {
        let key = ObjectIdentifier(self)
        if hasVisibleStartPage {
            let visible = isWindowVisibleOnScreen, reduced = reduceMotion
            animatesArtwork = visible && !reduced
            Etching.setViewer(key, viewer: EtchingPlayback.Viewer(visible: visible, reduceMotion: reduced)) { [weak self] in
                self?.hostView.setNeedsRender()
            }
        } else {
            animatesArtwork = false
            Etching.removeViewer(key)
        }
        hostView.syncAnimationState()
    }

    // MARK: NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) { onActive(); announceMessage(); syncEtchingViewer(); hostView.setNeedsRender() }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        syncEtchingViewer()
        if isWindowVisibleOnScreen { hostView.setNeedsRender() }
    }
    func windowDidMiniaturize(_ notification: Notification) { syncEtchingViewer() }
    func windowDidDeminiaturize(_ notification: Notification) { syncEtchingViewer(); hostView.setNeedsRender() }
    func windowWillClose(_ notification: Notification) {
        browser.madeAutomation?.cancel()
        browser.madeResearch?.cancel()
        animatesArtwork = false
        hostView.syncAnimationState()
        Etching.removeViewer(ObjectIdentifier(self))
        onClose?()
    }

    // MARK: MetalWindowDelegate — Scene Building

    func needsAnimation() -> Bool {
        animatesArtwork && Etching.isPlaying
    }

    private func currentArtwork() -> FrameTexture? {
        Etching.currentFrame(reduceMotion: reduceMotion)
    }

    // Pull once per window. On animation-only ticks the rest of the scene,
    // including any adjacent reading panes, stays intact.
    func advanceAnimation() -> Bool {
        let next = currentArtwork()
        guard next?.texture !== artwork?.texture else { return false }
        artwork = next
        for pane in paneLayers {
            if let layer = pane.backdrop { StartPageRenderer.backdrop(into: layer, frame: next) }
        }
        return true
    }

    private func syncEditors() {
        let page = browser.selected.web
        let prompt = page?.prompts.first
        if let editor = pageEditor, page?.visit != editor.visit || page?.focusedControlID != editor.control ||
            browser.selected.reader != nil || prompt != nil || activeFieldID != "page.control" {
            if activeFieldID == "page.control" { activeFieldID = nil }
            editor.field.setText("")
            pageEditor = nil
        }
        guard editingPrompt != prompt?.id else { return }
        if activeFieldID == "prompt.user" || activeFieldID == "prompt.pass" { activeFieldID = nil }
        promptUserField.setText("")
        promptPassField.setText("")
        editingPrompt = prompt?.id
        if let prompt, browser.panel == nil {
            switch prompt.kind {
            case .signIn: activeFieldID = "prompt.user"
            case .text(_, let initial):
                promptUserField.setText(initial, selectAll: true)
                activeFieldID = "prompt.user"
            default: break
            }
        }
    }

    func activeTextField() -> MetalTextField? {
        syncEditors()
        if browser.panel == .research {
            let session = browser.research
            guard case .editing = session.phase, session.answer == nil, session.needsProvider else { return nil }
            if activeFieldID == "panel.aux" { return session.job == .extract ? panelAuxField : nil }
            return activeFieldID == "panel.search" ? panelSearchField : nil
        }
        if activeFieldID?.hasPrefix("auto.") == true {
            guard browser.panel == nil, browser.showsAutomation, case .editing = browser.automation.phase else { return nil }
            return automationDrawer.field(activeFieldID)
        }
        switch activeFieldID {
        case "address": return addressField
        case "find": return findField
        case "panel.search": return panelSearchField
        case "panel.aux": return panelAuxField
        case "prompt.user": return promptUserField
        case "prompt.pass": return promptPassField
        case "page.control": return pageEditor?.field
        default: return nil
        }
    }

    func buildScene(size: CGSize, scale: CGFloat) -> [DesktopLayer] {
        var layers: [DesktopLayer] = []
        artwork = hasVisibleStartPage ? currentArtwork() : nil
        for id in readerLayouts.keys where !browser.shown.contains(where: { $0.reader?.id == id }) {
            readerLayouts.removeValue(forKey: id)?.task.cancel()
        }
        for id in webLayoutTasks.keys where !browser.shown.contains(where: { $0.id == id && $0.web != nil }) {
            webLayoutTasks.removeValue(forKey: id)?.cancel()
        }
        for id in localRenderTasks.keys where !browser.shown.contains(where: { $0.id == id && $0.web == nil }) {
            localRenderTasks.removeValue(forKey: id)?.task.cancel()
        }

        let drawerW: CGFloat = browser.showsAutomation ? 430 : 0
        // Preserve the preferred sidebar size across temporary reductions in
        // available space. The drawer and page must never cover one another.
        let available = size.width - drawerW
        let maximumSidebar = available - 341
        let canExpand = maximumSidebar >= 170
        let sideW: CGFloat = browser.settings.sidebarCollapsed || !canExpand
            ? 54 : min(CGFloat(browser.settings.sidebarWidth), maximumSidebar)
        let mainX = sideW + 1
        let mainW = max(1, available - mainX)

        // 1. Sidebar layer
        let sideRect = CGRect(x: 0, y: 0, width: sideW, height: size.height)
        sidebarLayer.clear(clipRect: sideRect, scale: scale)
        sidebarScrollLimit = ChromeRenderer.renderSidebar(into: sidebarLayer, list: sidebarRows, rect: sideRect, browser: browser,
                                                         canExpand: canExpand, scrollY: &sidebarScrollY,
                                                         hoveredID: hoveredID, action: activateControl)
        layers.append(sidebarLayer)
        layers.append(sidebarRows)

        // 2. Toolbar layer
        let tbRect = CGRect(x: mainX, y: 0, width: mainW, height: 48)
        toolbarLayer.clear(clipRect: tbRect, scale: scale)
        toolbarOverflow = ChromeRenderer.renderToolbar(into: toolbarLayer, rect: tbRect, browser: browser,
                                                       addressField: addressField, editingAddress: activeFieldID == "address",
                                                       hoveredID: hoveredID, action: activateControl)
        layers.append(toolbarLayer)

        // 3. Split pane tree layers
        let panesArea = CGRect(x: mainX, y: 48, width: mainW, height: max(1, size.height - 48))
        var paneIdx = 0
        chromeOverlayLayer.clear(clipRect: CGRect(origin: .zero, size: size), scale: scale)
        // Sidebar divider (1 pt visual, 9 pt hit target)
        chromeOverlayLayer.fillRect(CGRect(x: sideW, y: 0, width: 1, height: size.height), color: .ink)
        if sideW > 54 {
            chromeOverlayLayer.hitTargets.append(HitTarget(frame: CGRect(x: sideW - 4, y: 0, width: 9, height: size.height),
                                                           kind: .sidebarDivider, cursor: .resizeLeftRight))
        }
        buildPaneNode(browser.workspace.layout.root, in: panesArea, scale: scale, paneIdx: &paneIdx, layers: &layers)
        paneLayers.removeLast(paneLayers.count - paneIdx)

        // 4. Automation drawer (if shown)
        if browser.showsAutomation {
            let drRect = CGRect(x: size.width - drawerW, y: 0, width: drawerW, height: size.height)
            drawerLayer.clear(clipRect: drRect, scale: scale)
            let session = browser.automation
            let controls = ReviewControls(layer: drawerLayer, active: activeFieldID, hovered: hoveredID) { [weak self, weak session] kind, point in
                guard let self, let session, browser.showsAutomation, browser.panel == nil, browser.madeAutomation === session else { return }
                activate(kind, at: point)
            }
            automationDrawer.draw(in: drRect, controls: controls, session: session)
            layers.append(drawerLayer)
        } else if !drawerLayer.clipRect.isEmpty {
            drawerLayer.clear(clipRect: .zero, scale: scale)
        }

        // 5. Notice & divider chrome overlay
        if let message = browser.message, browser.panel == nil {
            ChromeRenderer.renderMessage(into: chromeOverlayLayer, size: size, text: message, hoveredID: hoveredID) { [weak browser] in
                guard let browser, browser.panel == nil, browser.message == message else { return }
                browser.message = nil
            }
        } else if let notice = browser.notice {
            ChromeRenderer.renderNotice(into: chromeOverlayLayer, size: size, text: notice)
        }
        layers.append(chromeOverlayLayer)

        // 6. Modal panel overlay (Palette / Recall / Downloads / Workspaces / Research)
        if let panel = browser.panel {
            panelLayer.clear(clipRect: CGRect(origin: .zero, size: size), scale: scale)
            PanelsRenderer.render(into: panelLayer, size: size, panel: panel, browser: browser, state: panelState,
                                  searchField: panelSearchField, auxField: panelAuxField,
                                  activeFieldID: activeFieldID, hoveredID: hoveredID) { [weak self] kind, point in
                guard let self, browser.panel == panel else { return }
                activate(kind, at: point)
            }
            layers.append(panelLayer)
        } else if !panelLayer.clipRect.isEmpty {
            panelLayer.clear(clipRect: .zero, scale: scale)
        }

        return layers
    }

    private let paneGap: CGFloat = 7

    // Reserve six body ems and two margins per live column, including the
    // descendants of a nested split. Keep saved divider preferences intact.
    private func minimumWidth(_ node: Layout.Node, column: CGFloat, focus: UUID? = nil) -> CGFloat {
        switch node {
        case .tab(let id): return focus == id ? 6 * 16 + 2 * 24 : column
        case .split(let split):
            let first = minimumWidth(split.first, column: column, focus: focus)
            let second = minimumWidth(split.second, column: column, focus: focus)
            return split.axis == .row ? first + paneGap + second : max(first, second)
        }
    }

    private func buildPaneNode(_ node: Layout.Node, in rect: CGRect, scale: CGFloat, paneIdx: inout Int, layers: inout [DesktopLayer]) {
        switch node {
        case .tab(let id):
            guard let tab = browser.workspace[id] else { return }
            if paneLayers.count == paneIdx { paneLayers.append(PaneLayers()) }
            let pane = paneLayers[paneIdx]
            paneIdx += 1
            buildPane(tab, into: pane, rect: rect, scale: scale)
            if let backdrop = pane.backdrop { layers.append(backdrop) }
            layers.append(pane.body)
            layers.append(pane.chrome)
        case .split(let split):
            let gap = paneGap
            let row = split.axis == .row
            let length = max(1, (row ? rect.width : rect.height) - gap)
            var firstLen = (length * CGFloat(split.fraction)).rounded()
            if row {
                let compact = rect.width < minimumWidth(node, column: 100)
                let focus = compact ? browser.workspace.layout.focus : nil
                let column: CGFloat = compact ? 56 : 6 * 16 + 2 * 24
                let first = minimumWidth(split.first, column: column, focus: focus)
                let second = minimumWidth(split.second, column: column, focus: focus)
                firstLen = first + second <= length
                    ? min(length - second, max(first, firstLen))
                    : (length * first / (first + second)).rounded()
            }
            let r1 = row
                ? CGRect(x: rect.minX, y: rect.minY, width: firstLen, height: rect.height)
                : CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: firstLen)
            let divRect = row
                ? CGRect(x: rect.minX + firstLen, y: rect.minY, width: gap, height: rect.height)
                : CGRect(x: rect.minX, y: rect.minY + firstLen, width: rect.width, height: gap)
            let r2 = row
                ? CGRect(x: divRect.maxX, y: rect.minY, width: max(1, rect.maxX - divRect.maxX), height: rect.height)
                : CGRect(x: rect.minX, y: divRect.maxY, width: rect.width, height: max(1, rect.maxY - divRect.maxY))

            buildPaneNode(split.first, in: r1, scale: scale, paneIdx: &paneIdx, layers: &layers)
            chromeOverlayLayer.fillRect(divRect, color: .ink)
            let handle = row
                ? CGRect(x: divRect.midX - 1, y: divRect.midY - 16, width: 2, height: 32)
                : CGRect(x: divRect.midX - 16, y: divRect.midY - 1, width: 32, height: 2)
            chromeOverlayLayer.fillRect(handle, color: RGBA.white.opacity(0.22), radius: 1)
            let divider = HitTarget.Kind.splitDivider(split.id, axis: split.axis, length: length, fraction: firstLen / length)
            chromeOverlayLayer.hitTargets.append(HitTarget(frame: divRect, kind: divider,
                                                           cursor: row ? .resizeLeftRight : .resizeUpDown))
            buildPaneNode(split.second, in: r2, scale: scale, paneIdx: &paneIdx, layers: &layers)
        }
    }

    private func buildPane(_ tab: Tab, into pane: PaneLayers, rect: CGRect, scale: CGFloat) {
        let layer = pane.chrome
        layer.clear(clipRect: rect, scale: scale)
        layer.pane = tab.id
        let isSplit = browser.workspace.layout.isSplit
        let isFocused = browser.workspace.layout.focus == tab.id
        var contentRect = rect

        if isSplit {
            let hdr = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 28)
            layer.fillRect(hdr, color: .chrome)
            ChromeRenderer.drawTabBadge(into: layer, tab: tab, in: CGRect(x: hdr.minX + 8, y: hdr.midY - 8, width: 16, height: 16))
            layer.drawText(tab.title, at: CGPoint(x: hdr.minX + 30, y: hdr.minY + 6), role: .medium, size: 12,
                           color: RGBA.white.opacity(isFocused ? 0.95 : 0.55), maxWidth: hdr.width - 64)
            let closeRect = CGRect(x: hdr.maxX - 28, y: hdr.minY + 2, width: 24, height: 24)
            layer.drawIcon("xmark", in: closeRect.insetBy(dx: 7, dy: 7), color: RGBA.white.opacity(0.75))
            layer.fillRect(CGRect(x: hdr.minX, y: hdr.maxY - 1.5, width: hdr.width, height: 1.5),
                           color: isFocused ? .garnet : RGBA.white.opacity(0.08))
            let closeID = "pane.close.\(tab.id)"
            layer.hitTargets.append(HitTarget(frame: closeRect, kind: .button(id: closeID), cursor: .pointingHand))
            layer.a11yNodes.append(A11yNode(id: closeID, role: .button, label: "Close pane, \(tab.title)", frame: closeRect) { [weak self] in
                self?.handleButton(closeID, at: closeRect.origin)
            })
            contentRect = CGRect(x: rect.minX, y: hdr.maxY, width: rect.width, height: max(0, rect.height - 28))
        }

        let body = pane.body
        body.clear(clipRect: contentRect, scale: scale)
        guard !contentRect.isEmpty else {
            pane.preview = nil
            pane.backdrop = nil
            pane.document = nil
            return
        }
        if isSplit, contentRect.width < 100 {
            pane.preview = nil
            pane.backdrop = nil
            pane.document = nil
            body.fillRect(contentRect, color: .chrome)
            let icon = CGRect(x: contentRect.midX - 12, y: contentRect.midY - 26, width: 24, height: 24)
            ChromeRenderer.drawTabBadge(into: body, tab: tab, in: icon)
            body.drawText("Show", at: CGPoint(x: contentRect.midX, y: contentRect.midY + 6),
                          size: 11, color: .secondary, maxWidth: contentRect.width - 4, centered: true)
            body.addControl(HitTarget(frame: contentRect, kind: .tab(tab.id), cursor: .pointingHand),
                            id: "pane.narrow.\(tab.id)", role: .button,
                            label: "Show \(tab.title) in a wider pane") { [weak self, weak tab] _, _ in
                if let self, let tab, browser.workspace[tab.id] === tab { browser.select(tab) }
            }
            return
        }
        if tab.url != nil || tab.reader != nil { pane.backdrop = nil }
        if tab.web == nil || tab.reader != nil { pane.preview = nil }

        if let reader = tab.reader {
            triggerReaderLayout(reader, viewport: (ChromeRenderer.readerBody(in: contentRect).size, Double(scale), tab.zoom))
            ChromeRenderer.renderReader(into: body, chrome: layer, reader: reader, passage: readerLayouts[reader.id]?.passage,
                                        rect: contentRect, hoveredID: hoveredID,
                                        index: &pane.document, action: activateControl) { [weak self, weak tab, weak reader] in
                guard let self, let tab, let reader, tab.reader === reader, browser.workspace.visible.contains(where: { $0 === tab }) else { return }
                browser.leaveReader(tab)
            }
        } else {
            if tab.web == nil { pane.document = nil }
            switch tab.content {
            case .start:
                let background = pane.backdrop ?? DesktopLayer(clipRect: contentRect, scale: scale)
                background.clipRect = contentRect
                background.scale = scale
                pane.backdrop = background
                StartPageRenderer.backdrop(into: background, frame: artwork)
                StartPageRenderer.render(into: body, rect: contentRect, browser: browser, recent: recentHistory,
                                         hoveredID: hoveredID, scrollY: startScrollY, action: activateControl)
            case .loading:
                body.fillRect(contentRect, color: .chrome)
                body.drawText("Rendering \(tab.title)…", at: CGPoint(x: contentRect.midX, y: contentRect.midY - 8),
                               role: .regular, size: 14, color: .secondary, centered: true)
                triggerLocalRender(tab: tab, width: max(1, min(4096, Int(contentRect.width * 100 / CGFloat(tab.zoom)))))
            case .ready(let frame):
                triggerLocalRender(tab: tab, width: max(1, min(4096, Int(contentRect.width * 100 / CGFloat(tab.zoom)))))
                ChromeRenderer.renderLocalFrame(into: body, frame: frame, rect: contentRect, scrollY: tab.localScrollY, zoom: tab.zoom)
            case .web(let web):
                if web.measureFooter == nil { web.measureFooter = ChromeRenderer.formHeight }
                web.start()
                triggerWebLayout(tab: tab, web: web, width: Double(contentRect.width), scale: Double(scale))
                let preview = web.loading && !web.painted ? tab.preview : nil
                if pane.preview?.image !== preview {
                    pane.preview = preview.flatMap { image in
                        MetalContext.shared.makeTexture(from: image).map { (image, $0) }
                    }
                }
                if let texture = pane.preview?.texture {
                    pane.document = nil
                    web.viewportHeight = Double(contentRect.height)
                    ChromeRenderer.renderPreview(texture, into: body, rect: contentRect, tab: tab.id)
                } else {
                    ChromeRenderer.renderWebPage(into: body, chrome: layer, page: web, rect: contentRect, index: &pane.document, action: activateControl,
                                                 hoveredID: hoveredID, activeControlField: pageEditor?.visit == web.visit && activeFieldID == "page.control" ? pageEditor?.field : nil)
                }
            case .failed(let err):
                ChromeRenderer.renderFailure(into: body, rect: contentRect, title: tab.title, error: err,
                                             isLocal: tab.url?.isFileURL == true, hoveredID: hoveredID)
            case .suspended, .archived:
                body.fillRect(contentRect, color: .chrome)
            }
        }

        // Page prompt card (sign-in / confirm / external app)
        if let prompt = tab.web?.prompts.first {
            let ownsFields = isFocused && editingPrompt == prompt.id
            ChromeRenderer.renderPromptCard(into: layer, paneRect: contentRect, prompt: prompt,
                                            userField: ownsFields ? promptUserField : nil,
                                            passField: ownsFields ? promptPassField : nil,
                                            activeFieldID: ownsFields ? activeFieldID : nil) { [weak self, weak prompt, weak tab] id in
                guard let self, let tab, let prompt, browser.workspace.visible.contains(where: { $0 === tab }),
                      tab.web?.prompts.first === prompt else { return }
                if browser.selected !== tab { browser.select(tab) }
                activatePrompt(prompt.id, control: id)
            }
        }

        // Find bar on focused pane
        if isFocused && browser.isFinding {
            ChromeRenderer.renderFindBar(into: layer, paneRect: contentRect, browser: browser, tab: tab,
                                         findField: findField, focused: activeFieldID == "find", hoveredID: hoveredID, action: activateControl)
        }
    }

    private func triggerLocalRender(tab: Tab, width: Int) {
        if let cur = localRenderTasks[tab.id], cur.width == width, cur.revision == tab.revision { return }
        localRenderTasks[tab.id]?.task.cancel()
        let rev = tab.revision
        let task = Task { [weak self] in
            guard let self, !Task.isCancelled, rev == tab.revision else { return }
            if let id = tab.url?.snapshotID {
                await browser.restoreSnapshot(id, in: tab, revision: rev)
            } else {
                await tab.render(width: width, using: self.renderer)
            }
            self.hostView.setNeedsRender()
        }
        localRenderTasks[tab.id] = (width, rev, task)
    }

    private func triggerWebLayout(tab: Tab, web: WebPage, width: Double, scale: Double) {
        web.setViewport(width: width, scale: scale, zoom: tab.zoom)
        guard web.needsLayout else { return }
        webLayoutTasks[tab.id]?.cancel()
        webLayoutTasks[tab.id] = Task { [weak self] in
            guard !Task.isCancelled, tab.web === web, web.needsLayout else { return }
            try? await web.relayout(width: width, scale: scale, zoom: tab.zoom)
            if !Task.isCancelled { self?.hostView.setNeedsRender() }
        }
    }

    private func triggerReaderLayout(_ reader: ReaderPage, viewport: ReaderViewport) {
        let previous = readerLayouts[reader.id]
        if let previous, previous.viewport == viewport { return }
        previous?.task.cancel()
        let target = reader.target
        let task = Task { [weak self] in
            await reader.lay(width: viewport.size.width, scale: viewport.scale, zoom: viewport.zoom,
                             viewportHeight: viewport.size.height)
            guard !Task.isCancelled else { return }
            self?.hostView.setNeedsRender()
            // A citation stays marked through reflow. Expire it with a single
            // redraw, independent of layout cancellation or a later Reader.
            if let target, reader.target == nil {
                Task { [weak self, id = reader.id] in
                    try? await Task.sleep(for: .seconds(3))
                    guard let self, readerLayouts[id]?.passage == target else { return }
                    readerLayouts[id]?.passage = nil
                    hostView.setNeedsRender()
                }
            }
        }
        readerLayouts[reader.id] = (viewport, task, target ?? previous?.passage)
    }

    func scrollReader(in tab: Tab, to offset: Double) {
        guard let reader = tab.reader, let layout = readerLayouts[reader.id] else { return }
        let previous = reader.scrollY
        reader.scrollY = offset
        reader.updatePosition(viewportHeight: layout.viewport.size.height)
        if reader.scrollY != previous { browser.recordPosition(of: tab) }
    }

    func scrollLocal(in tab: Tab, to offset: Double) {
        guard let frame = tab.frame, let rect = hostView.paneRects[tab.id] else { return }
        let header = browser.workspace.layout.isSplit ? 28.0 : 0
        let maximum = max(0, Double(frame.height) * Double(tab.zoom) / 100.0 - max(1, Double(rect.height) - header))
        let next = min(max(0, offset), maximum)
        guard next != tab.localScrollY else { return }
        tab.localScrollY = next
        browser.recordPosition(of: tab)
    }

    // MARK: Mouse, Scroll, Drag & Keyboard Input

    func handleMouseMoved(_ point: CGPoint) {
        let hit = hostView.hitTestTarget(at: point)
        let nextID: String?
        switch hit?.kind {
        case .button(let id): nextID = id
        case .tab(let id): nextID = "tab.\(id.uuidString)"
        case .closeTab(let id): nextID = "close.\(id.uuidString)"
        default: nextID = nil
        }
        if nextID != hoveredID {
            hoveredID = nextID
            hostView.setNeedsRender()
        }
    }

    func handleMouseDown(_ point: CGPoint, event: NSEvent) {
        if case .button("message.close") = hostView.hitTestTarget(at: point)?.kind {
            browser.message = nil
            return
        }
        // Any click inside an unfocused split pane immediately focuses that pane.
        if browser.panel == nil && !(browser.showsAutomation && drawerLayer.clipRect.contains(point)) {
            for (tid, rect) in hostView.paneRects where rect.contains(point) {
                if let tab = browser.workspace[tid], tab !== browser.selected {
                    browser.select(tab)
                }
                break
            }
        }
        guard let hit = hostView.hitTestTarget(at: point) else {
            activeFieldID = nil
            hostView.setNeedsRender()
            return
        }
        activate(hit.kind, at: point, clickCount: event.clickCount, modifiers: event.modifierFlags)
    }

    private func activate(_ kind: HitTarget.Kind, at point: CGPoint, clickCount: Int = 1, modifiers: NSEvent.ModifierFlags = []) {
        switch kind {
        case .backdropDismiss:
            browser.panel = nil
            activeFieldID = nil
        case .sidebarDivider:
            draggingSidebar = true
            dragStartX = point.x
            dragStartWidth = sidebarLayer.clipRect.width
        case .splitDivider(let id, let axis, let length, let fraction):
            draggingSplit = (id, axis, length, fraction, axis == .row ? point.x : point.y)
        case .tab(let id):
            if let tab = browser.workspace[id] { browser.select(tab) }
        case .closeTab(let id):
            if let tab = browser.workspace[id] { browser.close(tab) }
        case .groupHeader(let id):
            browser.update(id) { $0.collapsed.toggle() }
        case .textField(let id):
            // An AX press bypasses MetalHostView.mouseDown. AppKit must
            // also route the next key and the input method to this view.
            window?.makeFirstResponder(hostView)
            activeFieldID = id
            activeTextField()?.click(at: point, clickCount: clickCount)
            if id == "address" && clickCount == 1 && addressField.selectionRange.length == 0 {
                addressField.selectAll()
            }
        case .documentLink(let url, let owner):
            activateLink(url, owner: owner, modifiers: modifiers)
        case .prompt(let promptID, let control):
            activatePrompt(promptID, control: control)
        case .documentControl(let ctrlID, let visit):
            guard let tab = browser.workspace.visible.first(where: { $0.web?.visit == visit }),
                  let web = tab.web, tab.reader == nil, web.prompts.isEmpty,
                  let ctrl = web.extracted?.controls.first(where: { $0.id == ctrlID && $0.visible && !$0.disabled }) else { return }
            browser.select(tab)
            if ctrl.isTextField {
                guard !ctrl.readonly else { return }
                let field = MetalTextField(id: "page.control", text: web.controlValues[ctrl.id] ?? ctrl.value,
                                           placeholder: ctrl.label == ctrl.placeholder ? "" : ctrl.placeholder,
                                           isSecure: ctrl.type == "password", size: 13)
                field.onChange = { [weak self, weak web] val in
                    guard let web, self?.browser.selected.web === web, web.visit == visit,
                          web.focusedControlID == ctrl.id else { return }
                    web.updateControlValue(ctrl.id, value: val)
                }
                field.onSubmit = { [weak self, weak web] in
                    guard let web, self?.browser.selected.web === web, web.visit == visit,
                          web.focusedControlID == ctrl.id else { return }
                    if ctrl.form >= 0 {
                        do { try web.submitForm(ctrl.form) }
                        catch { self?.browser.message = error.localizedDescription }
                    }
                }
                web.focusedControlID = ctrl.id
                pageEditor = (visit, ctrl.id, field)
                activeFieldID = "page.control"
            } else if ctrl.type == "checkbox" || ctrl.type == "radio" {
                web.toggleControlCheck(ctrl.id)
            } else if ctrl.tag == "select", !ctrl.options.isEmpty {
                let menu = NSMenu()
                for (oi, opt) in ctrl.options.enumerated() where !opt.disabled {
                    let item = NSMenuItem(title: opt.text, action: #selector(selectOptionFromMenu(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = (visit, ctrl.id, oi)
                    menu.addItem(item)
                }
                menu.popUp(positioning: nil, at: point, in: hostView)
            } else if ctrl.type == "reset" {
                web.resetForm(ctrl.form)
            } else if ctrl.submitsForm {
                do { try web.submitForm(ctrl.form, submitControl: ctrl) }
                catch { browser.message = error.localizedDescription }
            }
        case .button(let id):
            handleButton(id, at: point)
        case .scrollArea:
            break
        }
        hostView.setNeedsRender()
    }

    private func activateLink(_ url: URL, owner: UUID, modifiers: NSEvent.ModifierFlags) {
        guard browser.panel == nil, let tab = browser.workspace.visible.first(where: { ($0.reader?.id ?? $0.web?.visit) == owner }),
              tab.web?.prompts.isEmpty != false else { return }
        browser.select(tab)
        if let web = tab.web, tab.reader == nil {
            web.activateLink(url, inNewTab: modifiers.contains(.command),
                             inBackground: modifiers.contains(.command) && !modifiers.contains(.shift),
                             download: modifiers.contains(.option))
        } else {
            browser.newTab(url, after: tab)
        }
    }

    @objc private func selectOptionFromMenu(_ sender: NSMenuItem) {
        guard let (visit, ctrlID, idx) = sender.representedObject as? (UUID, Int, Int),
              let web = browser.selected.web, web.visit == visit else { return }
        web.selectControlOption(ctrlID, index: idx)
        hostView.setNeedsRender()
    }

    func handleMouseDragged(_ point: CGPoint, event: NSEvent) {
        if draggingSidebar {
            browser.settings.sidebarWidth = min(420, max(170, dragStartWidth + Double(point.x - dragStartX)))
            hostView.setNeedsRender()
            return
        }
        if let ds = draggingSplit {
            let delta = (ds.axis == .row ? point.x : point.y) - ds.startPos
            browser.resize(ds.id, to: ds.startFraction + Double(delta / ds.length))
            hostView.setNeedsRender()
        }
    }

    func handleMouseUp(_ point: CGPoint, event: NSEvent) {
        draggingSidebar = false
        draggingSplit = nil
    }

    func handleRightMouseDown(_ point: CGPoint, event: NSEvent) {
        guard let hit = hostView.hitTestTarget(at: point) else { return }
        if case .tab(let id) = hit.kind, let tab = browser.workspace[id] {
            let menu = NSMenu()
            func add(_ title: String, _ block: @escaping @MainActor () -> Void) {
                let item = ClosureMenuItem(title: title, actionBlock: block)
                menu.addItem(item)
            }
            add(tab.pinned ? "Unpin Tab" : "Pin Tab") { self.browser.togglePin(tab) }
            add("Group Tab") { self.browser.select(tab); self.browser.groupSelected() }
            if !tab.isVisible { add("Open in Split") { self.browser.split(.row, with: tab) } }
            add(tab.keptAwake ? "Allow Tab to Rest" : "Keep Tab Awake") { tab.keptAwake.toggle(); self.browser.saveLater() }
            menu.addItem(.separator())
            add("Close Tab") { self.browser.close(tab) }
            menu.popUp(positioning: nil, at: point, in: hostView)
        }
    }

    func handleScroll(_ event: NSEvent, at point: CGPoint) {
        let dy = event.hasPreciseScrollingDeltas ? -event.scrollingDeltaY : -event.scrollingDeltaY * 14
        if let panel = browser.panel {
            switch panel {
            case .palette:
                let maxS = max(0, CGFloat(panelState.paletteEntries.count) * 43 - 380)
                panelState.paletteScrollY = min(max(0, panelState.paletteScrollY + dy), maxS)
            case .recall:
                panelState.recallScrollY = max(0, panelState.recallScrollY + dy)
            case .research where panelState.research.text.frame.contains(point):
                panelState.research.text.scroll(dy)
            default:
                panelState.panelScrollY = max(0, panelState.panelScrollY + dy)
            }
            hostView.setNeedsRender()
            return
        }
        if browser.showsAutomation && drawerLayer.clipRect.contains(point) {
            automationDrawer.text.scroll(dy)
            hostView.setNeedsRender()
            return
        }
        if sidebarLayer.clipRect.contains(point) {
            sidebarScrollY = min(max(0, sidebarScrollY + dy), sidebarScrollLimit)
            hostView.setNeedsRender()
            return
        }
        // Scroll the pane under cursor
        for (id, rect) in hostView.paneRects where rect.contains(point) {
            guard let tab = browser.workspace[id] else { continue }
            if let reader = tab.reader {
                scrollReader(in: tab, to: reader.scrollY + Double(dy))
            } else if let web = tab.web {
                web.scrollBy(Double(dy))
            } else if tab.frame != nil {
                scrollLocal(in: tab, to: tab.localScrollY + Double(dy))
            } else if tab.url == nil {
                startScrollY = max(0, startScrollY + dy)
            }
            hostView.setNeedsRender()
            return
        }
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        // Escape closes panel / find / prompt
        if event.keyCode == 53 {
            if browser.panel != nil { browser.panel = nil; activeFieldID = nil; hostView.setNeedsRender(); return true }
            if browser.message != nil { browser.message = nil; return true }
            if browser.isFinding { browser.endFind(); activeFieldID = nil; hostView.setNeedsRender(); return true }
            if browser.selected.web?.prompts.first != nil { cancelActivePrompt(); return true }
            if activeFieldID != nil { activeFieldID = nil; hostView.setNeedsRender(); return true }
        }
        // Control+N / Control+P in command palette
        if browser.panel == .palette && event.modifierFlags.contains(.control) {
            if event.charactersIgnoringModifiers == "n" { _ = panelSearchField.onArrow?(1); return true }
            if event.charactersIgnoringModifiers == "p" { _ = panelSearchField.onArrow?(-1); return true }
        }
        if event.keyCode == 48 {
            if browser.panel == .research, browser.research.job == .extract {
                activeFieldID = activeFieldID == "panel.search" ? "panel.aux" : "panel.search"
                hostView.setNeedsRender()
                return true
            }
            if browser.panel == nil, browser.showsAutomation, activeFieldID?.hasPrefix("auto.") == true {
                activeFieldID = automationDrawer.focus(after: activeFieldID, reverse: event.modifierFlags.contains(.shift))
                hostView.setNeedsRender()
                return true
            }
        }
        // Prompt Return handling (Return NEVER grants permission/externalApp; Cmd+Return does)
        if browser.panel != .research, activeFieldID?.hasPrefix("auto.") != true,
           let prompt = browser.selected.web?.prompts.first, event.keyCode == 36 {
            let isGrant: Bool = switch prompt.kind { case .permission, .externalApp: true; default: false }
            if isGrant {
                if event.modifierFlags.contains(.command) { submitActivePrompt() }
                return true
            }
            submitActivePrompt()
            return true
        }
        // Keyboard scrolling when no text field is active
        if activeTextField() == nil {
            let tab = browser.selected
            let step: Double? = switch event.keyCode {
            case 125: 44
            case 126: -44
            case 49: event.modifierFlags.contains(.shift) ? -500 : 500
            case 121: 500
            case 116: -500
            case 115: -1_000_000
            case 119: 1_000_000
            default: nil
            }
            if let step {
                if browser.panel == .research {
                    panelState.research.text.scroll(CGFloat(step))
                } else if let reader = tab.reader {
                    scrollReader(in: tab, to: reader.scrollY + step)
                } else if let web = tab.web {
                    web.scrollBy(step)
                } else if tab.frame != nil {
                    scrollLocal(in: tab, to: tab.localScrollY + step)
                }
                hostView.setNeedsRender()
                return true
            }
        }
        return false
    }

    func handleDrop(urls: [URL], at point: CGPoint) -> Bool {
        guard let url = urls.first else { return false }
        browser.open(url)
        return true
    }

    private func handleButton(_ id: String, at point: CGPoint) {
        if id.hasPrefix("cmd.") {
            Commands.run(String(id.dropFirst(4)), in: browser)
            return
        }
        if id.hasPrefix("sample."), let s = Sample(rawValue: String(id.dropFirst(7))) {
            if let url = s.url { browser.open(url) }
            else { browser.message = "This sample is missing from the app." }
            return
        }
        if id.hasPrefix("recent.") {
            let profile = browser.workspace.context.profile.id
            guard historyRevision == browser.historyRevision[profile],
                  let item = recentHistory.first(where: { id == "recent.\(profile).\($0.id.value)" }) else { return }
            browser.open(item.url)
            return
        }
        if id.hasPrefix("palette.row."), let index = panelState.paletteEntries.firstIndex(where: { id == panelState.paletteRow($0) }) {
            panelState.paletteSelection = index
            panelState.executePaletteSelection(browser: browser, inNewTab: false)
            return
        }
        if id.hasPrefix("recall.row.") {
            panelState.openRecallSelection(query: panelSearchField.text, browser: browser, clicked: id)
            return
        }
        if id.hasPrefix("pane.close."), let tid = UUID(uuidString: String(id.dropFirst(11))),
           browser.workspace.layout.isSplit, let tab = browser.workspace.visible.first(where: { $0.id == tid }) {
            browser.select(tab)
            browser.closePane()
            return
        }
        if id.hasPrefix("list.offset."), let y = Int(id.dropFirst("list.offset.".count)) {
            panelState.panelScrollY = CGFloat(y)
            hostView.setNeedsRender()
            return
        }
        if id.hasPrefix("profiles.offset."), let offset = Int(id.dropFirst("profiles.offset.".count)) {
            panelState.profileOffset = offset
            hostView.setNeedsRender()
            return
        }
        if id.hasPrefix("dl.") || id.hasPrefix("ws.") || id.hasPrefix("prof.") {
            let parts = id.split(separator: ".")
            if parts.count == 3, let target = UUID(uuidString: String(parts[2])) {
                switch parts[0] {
                case "dl":
                    guard let item = browser.profileDownloads.first(where: { $0.id == target }) else { return }
                    switch parts[1] {
                    case "cancel": Task { await self.browser.downloads.cancel(item) }
                    case "reveal" where item.record.state == .finished:
                        NSWorkspace.shared.activateFileViewerSelecting([item.record.file])
                    case "retry": browser.downloads.retry(item, in: browser.workspace.context)
                    case "remove": browser.downloads.remove(item)
                    default: break
                    }
                case "ws":
                    guard let workspace = browser.workspaces.first(where: { $0.id == target }) else { return }
                    if parts[1] == "open" {
                        browser.open(workspace)
                        browser.panel = nil
                    } else if parts[1] == "delete" { browser.delete(workspace) }
                case "prof" where parts[1] == "select" && browser.profiles.contains(where: { $0.id == target }):
                    panelState.creationProfile = target
                    hostView.setNeedsRender()
                default: break
                }
                return
            }
        }
        if id.hasPrefix("research.offer.") {
            panelState.toggleSource(String(id.dropFirst("research.offer.".count)), browser: browser)
            return
        }
        if id.hasPrefix("research.") {
            researchAction(id)
            return
        }
        if id.hasPrefix("auto.") {
            guard browser.showsAutomation, browser.panel == nil else { return }
            if id == "auto.close" { browser.showsAutomation = false }
            else { automationDrawer.press(id, session: browser.automation) }
            return
        }

        switch id {
        case "start.entry": Commands.run("go.location", in: browser)
        case "start.file": browser.chooseFile()
        case "start.history": Commands.run("recall", in: browser)
        case "panel.close": browser.panel = nil; activeFieldID = nil
        case "reader.leave": browser.leaveReader(browser.selected)
        case "fail.retry": browser.selected.reload()
        case "fail.location": browser.focusRequest += 1
        case "fail.file": browser.chooseFile()
        case "find.prev": browser.find(step: -1)
        case "find.next": browser.find(step: 1)
        case "find.close": browser.endFind(); activeFieldID = nil
        case "dl.clear":
            for item in browser.profileDownloads where item.record.state != .running { browser.downloads.remove(item) }
        case "ws.create": createWorkspaceFromField()
        case "prof.create": createProfileFromField()
        case "recall.toggleSaved":
            guard browser.panel == .recall else { return }
            panelState.recallShowsSaved.toggle()
            panelSearchField.setText("")
            refreshOpenSearch()
        case "sidebar.workspace":
            showWorkspaceMenu(at: point)
        case "toolbar.options":
            showOptionsMenu(at: point)
        default: break
        }
    }

    private func showWorkspaceMenu(at point: CGPoint) {
        let menu = NSMenu()
        for ws in browser.workspaces {
            let item = ClosureMenuItem(title: ws.name) { self.browser.open(ws) }
            item.state = ws === browser.workspace ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "New Workspace") { Commands.run("workspace.new", in: self.browser) })
        menu.addItem(ClosureMenuItem(title: "Workspaces and Profiles…") { Commands.run("workspace.manage", in: self.browser) })
        menu.popUp(positioning: nil, at: point, in: hostView)
    }

    private func showOptionsMenu(at point: CGPoint) {
        let menu = NSMenu()
        let navigation = toolbarOverflow.isEmpty ? [] : toolbarOverflow + ["-"]
        let ids = navigation + ["page.find", "view.zoomIn", "view.zoomOut", "view.actualSize", "-",
                   "pane.right", "pane.down", "pane.close", "-",
                   "page.save", "page.pdf", "page.copy", "page.print", "page.export", "page.reveal", "page.passwords"]
        for id in ids {
            if id == "-" { menu.addItem(.separator()); continue }
            let cmd = Commands[id]
            let item = ClosureMenuItem(title: cmd.title(browser)) { Commands.run(id, in: self.browser) }
            item.isEnabled = cmd.enabled(browser)
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: point, in: hostView)
    }

    private func createWorkspaceFromField() {
        let clean = panelSearchField.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let profile = browser.profiles.first { $0.id == panelState.creationProfile }
        browser.newWorkspace(named: String(clean.prefix(60)), profile: profile)
        browser.panel = nil
        activeFieldID = nil
    }

    private func createProfileFromField() {
        let clean = panelAuxField.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        panelAuxField.setText("")
        let owner = browser.workspace
        Task {
            let profile = await browser.newProfile(named: String(clean.prefix(60)))
            guard browser.panel == .workspaces, browser.workspace === owner else { return }
            panelState.creationProfile = profile.id
            panelState.profileOffset = browser.profiles.firstIndex(of: profile) ?? 0
            activeFieldID = "panel.search"
            hostView.setNeedsRender()
        }
    }

    private func activatePrompt(_ prompt: UUID, control: String) {
        guard browser.selected.web?.prompts.first?.id == prompt else { return }
        syncEditors()
        switch control {
        case "prompt.user", "prompt.pass": activeFieldID = control; hostView.setNeedsRender()
        case "prompt.accept": submitActivePrompt()
        case "prompt.cancel": cancelActivePrompt()
        default: break
        }
    }

    private func submitActivePrompt() {
        guard let page = browser.selected.web, let prompt = page.prompts.first, editingPrompt == prompt.id else { return }
        switch prompt.kind {
        case .signIn: page.answer(prompt, .credentials(user: promptUserField.text, password: promptPassField.text))
        case .text: page.answer(prompt, .text(promptUserField.text))
        default: page.answer(prompt, .accept)
        }
        activeFieldID = nil
        hostView.setNeedsRender()
    }

    private func cancelActivePrompt() {
        guard let page = browser.selected.web, let prompt = page.prompts.first else { return }
        page.answer(prompt, .cancel)
        activeFieldID = nil
        hostView.setNeedsRender()
    }

}

@MainActor private final class ClosureMenuItem: NSMenuItem {
    private let block: @MainActor () -> Void
    init(title: String, actionBlock: @escaping @MainActor () -> Void) {
        self.block = actionBlock
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
    @objc private func invoke() { block() }
}
