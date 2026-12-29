import AppKit
import Foundation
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

    // Retained layers reused across frames
    private var sidebarLayer = RetainedLayer(clipRect: .zero, scale: 2)
    private var toolbarLayer = RetainedLayer(clipRect: .zero, scale: 2)
    private var chromeOverlayLayer = RetainedLayer(clipRect: .zero, scale: 2)
    private var panelLayer = RetainedLayer(clipRect: .zero, scale: 2)
    private var drawerLayer = RetainedLayer(clipRect: .zero, scale: 2)
    private var paneLayers: [RetainedLayer] = []
    private var paneRects: [UUID: CGRect] = [:]

    // Interactive state
    private let panelState = PanelState()
    private var lastPanel: Browser.Panel?
    private var lastFocusRequest = 0
    private var lastFindRequest = 0
    private var lastSelectedTabID: UUID?
    private var recentHistory: [HistoryEntry] = []
    private var hoveredID: String?
    private var sidebarScrollY: CGFloat = 0
    private var sidebarContentH: CGFloat = 0
    private var startScrollY: CGFloat = 0
    private var draggingSidebar = false
    private var dragStartX: CGFloat = 0
    private var dragStartWidth: Double = 232
    private var draggingSplit: (id: UUID, axis: Layout.Axis, rect: CGRect, startFraction: Double, startPos: CGFloat)?
    private var splitRects: [UUID: CGRect] = [:]
    private var activeFieldID: String?
    private var localRenderTasks: [UUID: (width: Int, revision: UUID, task: Task<Void, Never>)] = [:]
    private var webLayoutTasks: [UUID: Task<Void, Never>] = [:]
    private var readerLayoutTasks: [UUID: Task<Void, Never>] = [:]
    private var readerLayoutTarget: [UUID: (Int, Double, Int)] = [:]
    private var previewTextures: [UUID: (imageID: ObjectIdentifier, texture: MTLTexture)] = [:]
    private var noticeTask: Task<Void, Never>?
    private var lastNotice: String?

    // Metal text fields (all support full macOS IME via NSTextInputClient!)
    let addressField: MetalTextField
    let findField: MetalTextField
    let panelSearchField: MetalTextField
    let panelAuxField: MetalTextField
    let promptUserField: MetalTextField
    let promptPassField: MetalTextField
    private var pageControlField: MetalTextField?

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
        browserDidChange()

        let nc = NotificationCenter.default
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            nc.addObserver(self, selector: #selector(appVisibilityChanged), name: name, object: NSApp)
        }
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
                self.panelState.filterPalette(query: txt, browser: self.browser)
                self.hostView.setNeedsRender()
            case .recall:
                self.panelState.searchRecall(query: txt, browser: self.browser) { [weak self] in self?.hostView.setNeedsRender() }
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
            case .research: self.browser.research.review()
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

        panelAuxField.onSubmit = { [weak self] in self?.createProfileFromField() }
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
        if browser.selected.id != lastSelectedTabID {
            lastSelectedTabID = browser.selected.id
            if activeFieldID == "address" { activeFieldID = nil }
            browser.syncAddressFromSelected()
            addressField.setText(browser.address)
            if browser.selected.url == nil { refreshRecent() }
        } else if activeFieldID != "address" {
            addressField.setText(browser.address)
        }

        // Panel transitions
        if browser.panel != lastPanel {
            lastPanel = browser.panel
            if let panel = browser.panel {
                panelSearchField.setText("")
                panelAuxField.setText("")
                switch panel {
                case .palette:
                    panelSearchField.placeholder = "Search tabs, commands, history or the web"
                    panelState.preparePalette(browser: browser)
                    activeFieldID = "panel.search"
                case .recall:
                    panelSearchField.placeholder = "What do you remember? Words, a site, or when you read it"
                    panelState.loadRecall(browser: browser) { [weak self] in self?.hostView.setNeedsRender() }
                    activeFieldID = "panel.search"
                case .workspaces:
                    panelSearchField.placeholder = "New workspace name"
                    activeFieldID = "panel.search"
                case .research:
                    panelSearchField.placeholder = "Ask about the pages you ticked"
                    panelState.researchOffers = browser.research.host.offers()
                    Task {
                        await self.browser.refreshSavedOffers()
                        self.panelState.researchOffers = self.browser.research.host.offers()
                        self.hostView.setNeedsRender()
                    }
                    activeFieldID = "panel.search"
                case .downloads:
                    activeFieldID = nil
                }
            } else if activeFieldID == "panel.search" || activeFieldID == "panel.aux" {
                activeFieldID = nil
            }
        }

        // Auto-focus sign-in/text prompts
        if let prompt = browser.selected.web?.prompts.first {
            if case .signIn = prompt.kind, activeFieldID != "prompt.user" && activeFieldID != "prompt.pass" {
                promptUserField.setText("")
                promptPassField.setText("")
                activeFieldID = "prompt.user"
            } else if case .text(_, let initial) = prompt.kind, activeFieldID != "prompt.user" {
                promptUserField.setText(initial, selectAll: true)
                activeFieldID = "prompt.user"
            }
        }

        // Auto-dismiss toast notice after 2.2s
        if browser.notice != lastNotice {
            lastNotice = browser.notice
            noticeTask?.cancel()
            if let current = browser.notice {
                noticeTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2.2))
                    if self?.browser.notice == current { self?.browser.notice = nil }
                }
            }
        }

        syncEtchingViewer()
        hostView.setNeedsRender()
    }

    private func refreshRecent() {
        Task { [weak self] in
            guard let self else { return }
            self.recentHistory = await self.browser.recentlyRead(3)
            self.hostView.setNeedsRender()
        }
    }

    @objc private func appVisibilityChanged() { syncEtchingViewer(); hostView.setNeedsRender() }

    func handleWindowVisibilityChanged() { syncEtchingViewer() }

    private var hasVisibleStartPage: Bool { visibleStartPaneCount > 0 }

    var visibleStartPaneCount: Int {
        browser.workspace.visible.filter { $0.url == nil && $0.reader == nil }.count
    }

    func paneRect(for tabID: UUID) -> CGRect? { paneRects[tabID] }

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
            Etching.setViewer(key, viewer: EtchingPlayback.Viewer(visible: isWindowVisibleOnScreen, reduceMotion: reduceMotion))
        } else {
            Etching.setViewer(key, viewer: nil)
        }
        hostView.syncAnimationState()
    }

    // MARK: NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) { onActive(); syncEtchingViewer(); hostView.setNeedsRender() }
    func windowDidChangeOcclusionState(_ notification: Notification) { syncEtchingViewer() }
    func windowDidMiniaturize(_ notification: Notification) { syncEtchingViewer() }
    func windowDidDeminiaturize(_ notification: Notification) { syncEtchingViewer(); hostView.setNeedsRender() }
    func windowWillClose(_ notification: Notification) {
        Etching.setViewer(ObjectIdentifier(self), viewer: nil)
        onClose?()
    }

    // MARK: MetalWindowDelegate — Scene Building

    func needsAnimation() -> Bool {
        if hasVisibleStartPage && isWindowVisibleOnScreen && !reduceMotion && Etching.isPlaying {
            return true
        }
        return false
    }

    func activeTextField() -> MetalTextField? {
        switch activeFieldID {
        case "address": return addressField
        case "find": return findField
        case "panel.search": return panelSearchField
        case "panel.aux": return panelAuxField
        case "prompt.user": return promptUserField
        case "prompt.pass": return promptPassField
        case "page.control": return pageControlField
        default: return nil
        }
    }

    func buildScene(size: CGSize, scale: CGFloat) -> [RetainedLayer] {
        var layers: [RetainedLayer] = []
        paneRects.removeAll(keepingCapacity: true)
        splitRects.removeAll(keepingCapacity: true)

        let sideW: CGFloat = browser.settings.sidebarCollapsed ? 54 : CGFloat(browser.settings.sidebarWidth)
        let drawerW: CGFloat = browser.showsAutomation ? 430 : 0
        let mainX = sideW + 1
        let mainW = max(240, size.width - mainX - drawerW)

        // 1. Sidebar layer
        let sideRect = CGRect(x: 0, y: 0, width: sideW, height: size.height)
        sidebarLayer.clear(clipRect: sideRect, scale: scale)
        sidebarContentH = ChromeRenderer.renderSidebar(into: sidebarLayer, rect: sideRect, browser: browser,
                                                       scrollY: sidebarScrollY, hoveredID: hoveredID)
        layers.append(sidebarLayer)

        // 2. Toolbar layer
        let tbRect = CGRect(x: mainX, y: 0, width: mainW, height: 48)
        toolbarLayer.clear(clipRect: tbRect, scale: scale)
        ChromeRenderer.renderToolbar(into: toolbarLayer, rect: tbRect, browser: browser,
                                     addressField: addressField, editingAddress: activeFieldID == "address", hoveredID: hoveredID)
        layers.append(toolbarLayer)

        // 3. Split pane tree layers
        let panesArea = CGRect(x: mainX, y: 48, width: mainW, height: max(1, size.height - 48))
        var paneIdx = 0
        chromeOverlayLayer.clear(clipRect: CGRect(origin: .zero, size: size), scale: scale)
        // Sidebar divider (1 pt visual, 9 pt hit target)
        chromeOverlayLayer.fillRect(CGRect(x: sideW, y: 0, width: 1, height: size.height), color: .ink)
        if !browser.settings.sidebarCollapsed {
            chromeOverlayLayer.hitTargets.append(HitTarget(frame: CGRect(x: sideW - 4, y: 0, width: 9, height: size.height),
                                                           kind: .sidebarDivider, cursor: .resizeLeftRight))
        }
        buildPaneNode(browser.workspace.layout.root, in: panesArea, scale: scale, paneIdx: &paneIdx, layers: &layers)

        // 4. Automation drawer (if shown)
        if browser.showsAutomation {
            let drRect = CGRect(x: size.width - drawerW, y: 0, width: drawerW, height: size.height)
            drawerLayer.clear(clipRect: drRect, scale: scale)
            ChromeRenderer.renderAutomationDrawer(into: drawerLayer, rect: drRect, session: browser.automation, hoveredID: hoveredID)
            layers.append(drawerLayer)
        }

        // 5. Notice & divider chrome overlay
        if let notice = browser.notice {
            ChromeRenderer.renderNotice(into: chromeOverlayLayer, size: size, text: notice)
        }
        layers.append(chromeOverlayLayer)

        // 6. Modal panel overlay (Palette / Recall / Downloads / Workspaces / Research)
        if let panel = browser.panel {
            panelLayer.clear(clipRect: CGRect(origin: .zero, size: size), scale: scale)
            PanelsRenderer.render(into: panelLayer, size: size, panel: panel, browser: browser, state: panelState,
                                  searchField: panelSearchField, auxField: panelAuxField,
                                  activeFieldID: activeFieldID, hoveredID: hoveredID)
            layers.append(panelLayer)
        }

        return layers
    }

    private func buildPaneNode(_ node: Layout.Node, in rect: CGRect, scale: CGFloat, paneIdx: inout Int, layers: inout [RetainedLayer]) {
        switch node {
        case .tab(let id):
            guard let tab = browser.workspace[id] else { return }
            paneRects[id] = rect
            while paneLayers.count <= paneIdx { paneLayers.append(RetainedLayer(clipRect: rect, scale: scale)) }
            let layer = paneLayers[paneIdx]
            paneIdx += 1
            layer.clear(clipRect: rect, scale: scale)
            buildPane(tab, into: layer, rect: rect, scale: scale)
            layers.append(layer)
        case .split(let split):
            splitRects[split.id] = rect
            let gap: CGFloat = 7
            let row = split.axis == .row
            let length = max(1, (row ? rect.width : rect.height) - gap)
            let firstLen = (length * CGFloat(split.fraction)).rounded()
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
            chromeOverlayLayer.hitTargets.append(HitTarget(frame: divRect, kind: .splitDivider(split.id, axis: split.axis),
                                                           cursor: row ? .resizeLeftRight : .resizeUpDown))
            buildPaneNode(split.second, in: r2, scale: scale, paneIdx: &paneIdx, layers: &layers)
        }
    }

    private func buildPane(_ tab: Tab, into layer: RetainedLayer, rect: CGRect, scale: CGFloat) {
        let isSplit = browser.workspace.layout.isSplit
        let isFocused = browser.workspace.layout.focus == tab.id
        var contentRect = rect

        if isSplit {
            let hdr = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 28)
            layer.fillRect(hdr, color: .chrome)
            ChromeRenderer.drawInitial(into: layer, tab: tab, in: CGRect(x: hdr.minX + 8, y: hdr.midY - 8, width: 16, height: 16))
            layer.drawText(tab.title, at: CGPoint(x: hdr.minX + 30, y: hdr.minY + 6), role: .medium, size: 12,
                           color: RGBA.white.opacity(isFocused ? 0.95 : 0.55), maxWidth: hdr.width - 64)
            let closeRect = CGRect(x: hdr.maxX - 28, y: hdr.minY + 2, width: 24, height: 24)
            layer.drawIcon("xmark", in: closeRect.insetBy(dx: 7, dy: 7), color: RGBA.white.opacity(0.75))
            layer.fillRect(CGRect(x: hdr.minX, y: hdr.maxY - 1.5, width: hdr.width, height: 1.5),
                           color: isFocused ? .garnet : RGBA.white.opacity(0.08))
            layer.hitTargets.append(HitTarget(frame: closeRect, kind: .button(id: "pane.close.\(tab.id)"), cursor: .pointingHand))
            contentRect = CGRect(x: rect.minX, y: hdr.maxY, width: rect.width, height: max(1, rect.height - 28))
        }

        layer.hitTargets.append(HitTarget(frame: rect, kind: .pane(tab.id)))

        if let reader = tab.reader {
            triggerReaderLayout(tab: tab, reader: reader, width: Double(contentRect.width), scale: Double(scale))
            ChromeRenderer.renderReader(into: layer, reader: reader, rect: contentRect, hoveredID: hoveredID) { [weak self] in
                self?.browser.leaveReader(tab)
            }
        } else {
            switch tab.content {
            case .start:
                StartPageRenderer.render(into: layer, rect: contentRect, browser: browser, recent: recentHistory,
                                         hoveredID: hoveredID, reduceMotion: reduceMotion, scrollY: startScrollY) { [weak self] in
                    self?.hostView.setNeedsRender()
                }
            case .loading:
                layer.fillRect(contentRect, color: .chrome)
                layer.drawText("Rendering \(tab.title)…", at: CGPoint(x: contentRect.midX, y: contentRect.midY - 8),
                               role: .regular, size: 14, color: .secondary, centered: true)
                triggerLocalRender(tab: tab, width: max(1, min(4096, Int(contentRect.width * 100 / CGFloat(tab.zoom)))))
            case .ready(let frame):
                triggerLocalRender(tab: tab, width: max(1, min(4096, Int(contentRect.width * 100 / CGFloat(tab.zoom)))))
                ChromeRenderer.renderLocalFrame(into: layer, frame: frame, rect: contentRect, scrollY: tab.localScrollY, zoom: tab.zoom)
            case .web(let web):
                web.start()
                triggerWebLayout(tab: tab, web: web, width: Double(contentRect.width), scale: Double(scale))
                ChromeRenderer.renderWebPage(into: layer, page: web, rect: contentRect, zoom: tab.zoom,
                                             hoveredID: hoveredID, activeControlField: activeFieldID == "page.control" ? pageControlField : nil)
            case .failed(let err):
                ChromeRenderer.renderFailure(into: layer, rect: contentRect, title: tab.title, error: err,
                                             isLocal: tab.url?.isFileURL == true, hoveredID: hoveredID)
            case .suspended, .archived:
                layer.fillRect(contentRect, color: .chrome)
            }
        }

        // Resting tab preview overlay while waking
        if let preview = tab.preview, tab.web?.painted != true, tab.reader == nil {
            let tex = previewTexture(for: tab.id, cgImage: preview)
            if let tex {
                layer.drawImage(tex, in: contentRect, premultiplied: true)
            }
            let pill = CGRect(x: contentRect.midX - 80, y: contentRect.maxY - 50, width: 160, height: 32)
            layer.fillRect(pill, color: RGBA.ink.opacity(0.92), radius: 16)
            layer.drawText("Waking this tab…", at: CGPoint(x: pill.midX, y: pill.minY + 8), role: .medium, size: 12, color: .white, centered: true)
        }

        // Page prompt card (sign-in / confirm / external app)
        if let prompt = tab.web?.prompts.first {
            ChromeRenderer.renderPromptCard(into: layer, paneRect: contentRect, prompt: prompt,
                                            userField: promptUserField, passField: promptPassField,
                                            activeFieldID: activeFieldID, hoveredID: hoveredID)
        }

        // Find bar on focused pane
        if isFocused && browser.isFinding {
            ChromeRenderer.renderFindBar(into: layer, paneRect: contentRect, browser: browser, tab: tab,
                                         findField: findField, focused: activeFieldID == "find", hoveredID: hoveredID)
        }
    }

    private func previewTexture(for tabID: UUID, cgImage: CGImage) -> MTLTexture? {
        let imgID = ObjectIdentifier(cgImage)
        if let cached = previewTextures[tabID], cached.imageID == imgID { return cached.texture }
        guard let tex = MetalContext.shared.makeTexture(from: cgImage) else { return nil }
        previewTextures[tabID] = (imgID, tex)
        return tex
    }

    private func triggerLocalRender(tab: Tab, width: Int) {
        if let cur = localRenderTasks[tab.id], cur.width == width, cur.revision == tab.revision { return }
        localRenderTasks[tab.id]?.task.cancel()
        let rev = tab.revision
        let task = Task { [weak self] in
            guard let self else { return }
            await tab.render(width: width, using: self.renderer)
            self.hostView.setNeedsRender()
        }
        localRenderTasks[tab.id] = (width, rev, task)
    }

    private func triggerWebLayout(tab: Tab, web: WebPage, width: Double, scale: Double) {
        guard web.extracted != nil else { return }
        if abs(web.lastLayoutWidth - width) < 1 && web.lastLayoutScale == scale && web.lastLayoutZoom == tab.zoom && web.scene != nil {
            return
        }
        webLayoutTasks[tab.id]?.cancel()
        webLayoutTasks[tab.id] = Task { [weak self] in
            try? await web.relayout(width: width, scale: scale, zoom: tab.zoom)
            self?.hostView.setNeedsRender()
        }
    }

    private func triggerReaderLayout(tab: Tab, reader: ReaderPage, width: Double, scale: Double) {
        if case .failed = reader.surface { return }
        let target = (Int(width.rounded()), scale, tab.zoom)
        if let existing = readerLayoutTarget[reader.id], existing == target { return }
        readerLayoutTarget[reader.id] = target
        readerLayoutTasks[reader.id]?.cancel()
        readerLayoutTasks[reader.id] = Task { [weak self] in
            await reader.lay(width: width, scale: scale, zoom: tab.zoom)
            self?.hostView.setNeedsRender()
        }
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
        // Any click inside an unfocused split pane immediately focuses that pane.
        if browser.panel == nil {
            for (tid, rect) in paneRects where rect.contains(point) {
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
        switch hit.kind {
        case .backdropDismiss:
            browser.panel = nil
            activeFieldID = nil
        case .sidebarDivider:
            draggingSidebar = true
            dragStartX = point.x
            dragStartWidth = browser.settings.sidebarWidth
        case .splitDivider(let id, let axis):
            if let rect = splitRects[id], let frac = findSplitFraction(browser.workspace.layout.root, id: id) {
                draggingSplit = (id, axis, rect, frac, axis == .row ? point.x : point.y)
            }
        case .tab(let id):
            if let tab = browser.workspace[id] { browser.select(tab) }
        case .closeTab(let id):
            if let tab = browser.workspace[id] { browser.close(tab) }
        case .groupHeader(let id):
            browser.update(id) { $0.collapsed.toggle() }
        case .pane(let id):
            activeFieldID = nil
            if let tab = browser.workspace[id], tab !== browser.selected { browser.select(tab) }
        case .textField(let id):
            activeFieldID = id
            activeTextField()?.click(at: point, clickCount: event.clickCount)
            if id == "address" && event.clickCount == 1 && addressField.selectionRange.length == 0 {
                addressField.selectAll()
            }
        case .documentLink(let url, let paneID):
            let mod = event.modifierFlags
            if let tab = browser.workspace.visible.first(where: { $0.web?.id == paneID || $0.reader?.id == paneID }) {
                browser.select(tab)
                if let web = tab.web, tab.reader == nil {
                    web.activateLink(url, inNewTab: mod.contains(.command), inBackground: !mod.contains(.shift), download: mod.contains(.option))
                } else {
                    browser.newTab(url, after: tab)
                }
            }
        case .documentControl(let ctrlID, let pageID):
            guard let tab = browser.workspace.visible.first(where: { $0.web?.id == pageID }),
                  let web = tab.web,
                  let ctrl = web.extracted?.controls.first(where: { $0.id == ctrlID }) else { return }
            browser.select(tab)
            if ctrl.isTextField {
                let field = MetalTextField(id: "page.control", text: web.controlValues[ctrl.id] ?? ctrl.value,
                                           placeholder: ctrl.placeholder, isSecure: ctrl.type == "password", size: 13)
                field.onChange = { val in web.updateControlValue(ctrl.id, value: val) }
                field.onSubmit = {
                    if ctrl.form >= 0 { try? web.submitForm(ctrl.form) }
                }
                web.focusedControlID = ctrl.id
                pageControlField = field
                activeFieldID = "page.control"
            } else if ctrl.type == "checkbox" || ctrl.type == "radio" {
                web.toggleControlCheck(ctrl.id)
            } else if ctrl.tag == "select", !ctrl.options.isEmpty {
                let menu = NSMenu()
                for (oi, opt) in ctrl.options.enumerated() where !opt.disabled {
                    let item = NSMenuItem(title: opt.text, action: #selector(selectOptionFromMenu(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = (web, ctrl.id, oi)
                    menu.addItem(item)
                }
                menu.popUp(positioning: nil, at: point, in: hostView)
            } else if ctrl.form >= 0 {
                try? web.submitForm(ctrl.form, submitControl: ctrl)
            }
        case .button(let id):
            handleButton(id, at: point)
        case .scrollArea:
            break
        }
        hostView.setNeedsRender()
    }

    @objc private func selectOptionFromMenu(_ sender: NSMenuItem) {
        guard let (web, ctrlID, idx) = sender.representedObject as? (WebPage, Int, Int) else { return }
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
            let len = max(1, (ds.axis == .row ? ds.rect.width : ds.rect.height) - 7)
            let delta = (ds.axis == .row ? point.x : point.y) - ds.startPos
            browser.resize(ds.id, to: ds.startFraction + Double(delta / len))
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
            default:
                panelState.panelScrollY = max(0, panelState.panelScrollY + dy)
            }
            hostView.setNeedsRender()
            return
        }
        let sideW: CGFloat = browser.settings.sidebarCollapsed ? 54 : CGFloat(browser.settings.sidebarWidth)
        if point.x < sideW {
            let visH = max(1, hostView.bounds.height - 130)
            sidebarScrollY = min(max(0, sidebarScrollY + dy), max(0, sidebarContentH - visH))
            hostView.setNeedsRender()
            return
        }
        // Scroll the pane under cursor
        for (id, rect) in paneRects where rect.contains(point) {
            guard let tab = browser.workspace[id] else { continue }
            if let reader = tab.reader {
                reader.scrollY += Double(dy)
                reader.updatePosition(viewportHeight: Double(rect.height - 30))
            } else if let web = tab.web {
                web.scrollBy(Double(dy))
            } else if let frame = tab.frame {
                let maxS = max(0, Double(frame.height) * Double(tab.zoom) / 100.0 - Double(rect.height))
                tab.localScrollY = min(max(0, tab.localScrollY + Double(dy)), maxS)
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
            if browser.isFinding { browser.endFind(); activeFieldID = nil; hostView.setNeedsRender(); return true }
            if browser.selected.web?.prompts.first != nil { cancelActivePrompt(); return true }
            if activeFieldID != nil { activeFieldID = nil; hostView.setNeedsRender(); return true }
        }
        // Control+N / Control+P in command palette
        if browser.panel == .palette && event.modifierFlags.contains(.control) {
            if event.charactersIgnoringModifiers == "n" { _ = panelSearchField.onArrow?(1); return true }
            if event.charactersIgnoringModifiers == "p" { _ = panelSearchField.onArrow?(-1); return true }
        }
        // Prompt Return handling (Return NEVER grants permission/externalApp; Cmd+Return does)
        if let prompt = browser.selected.web?.prompts.first, event.keyCode == 36 {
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
                if let reader = tab.reader {
                    reader.scrollY += step
                    reader.updatePosition(viewportHeight: Double(hostView.bounds.height - 80))
                } else if let web = tab.web {
                    web.scrollBy(step)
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
        if id.hasPrefix("recent."), let idx = Int(id.dropFirst(7)), recentHistory.indices.contains(idx) {
            browser.open(recentHistory[idx].url)
            return
        }
        if id.hasPrefix("palette.row."), let idx = Int(id.dropFirst(12)) {
            panelState.paletteSelection = idx
            panelState.executePaletteSelection(browser: browser, inNewTab: false)
            return
        }
        if id.hasPrefix("recall.row."), let idx = Int(id.dropFirst(11)), panelState.recallResults.indices.contains(idx) {
            browser.reopen(panelState.recallResults[idx], continuing: false)
            return
        }
        if id.hasPrefix("recall.saved."), let idx = Int(id.dropFirst(13)), panelState.recallSaved.indices.contains(idx) {
            let sid = panelState.recallSaved[idx].id
            Task { await self.browser.openSnapshot(sid) }
            return
        }
        if id.hasPrefix("recall.visit."), let idx = Int(id.dropFirst(13)) {
            let visits = panelState.recallDays.flatMap(\.entries)
            if visits.indices.contains(idx) {
                browser.panel = nil
                browser.open(visits[idx].url)
            }
            return
        }
        if id.hasPrefix("pane.close."), let tid = UUID(uuidString: String(id.dropFirst(11))), let tab = browser.workspace[tid] {
            browser.select(tab)
            browser.closePane()
            return
        }
        if id.hasPrefix("dl.cancel."), let idx = Int(id.dropFirst(10)), browser.downloads.items.indices.contains(idx) {
            let item = browser.downloads.items[idx]
            Task { await self.browser.downloads.cancel(item) }
            return
        }
        if id.hasPrefix("dl.reveal."), let idx = Int(id.dropFirst(10)), browser.downloads.items.indices.contains(idx) {
            NSWorkspace.shared.activateFileViewerSelecting([browser.downloads.items[idx].record.file])
            return
        }
        if id.hasPrefix("dl.retry."), let idx = Int(id.dropFirst(9)), browser.downloads.items.indices.contains(idx) {
            let item = browser.downloads.items[idx]
            if let prof = browser.profiles.first(where: { $0.id == item.record.profile }) {
                browser.downloads.retry(item, in: browser.context(for: prof))
            }
            return
        }
        if id.hasPrefix("dl.remove."), let idx = Int(id.dropFirst(10)), browser.downloads.items.indices.contains(idx) {
            browser.downloads.remove(browser.downloads.items[idx])
            return
        }
        if id.hasPrefix("ws.open."), let idx = Int(id.dropFirst(8)), browser.workspaces.indices.contains(idx) {
            browser.open(browser.workspaces[idx])
            browser.panel = nil
            return
        }
        if id.hasPrefix("ws.delete."), let idx = Int(id.dropFirst(10)), browser.workspaces.indices.contains(idx) {
            browser.delete(browser.workspaces[idx])
            return
        }
        if id.hasPrefix("research.offer."), let idx = Int(id.dropFirst(15)), panelState.researchOffers.indices.contains(idx) {
            let offer = panelState.researchOffers[idx]
            Task {
                await self.browser.research.toggle(offer)
                self.hostView.setNeedsRender()
            }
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
        case "prompt.accept": submitActivePrompt()
        case "prompt.cancel": cancelActivePrompt()
        case "dl.clear": browser.downloads.clear()
        case "ws.create": createWorkspaceFromField()
        case "prof.create": createProfileFromField()
        case "recall.toggleSaved": panelState.recallShowsSaved.toggle(); panelState.recallSelection = 0
        case "research.provider":
            let all = AIProvider.allCases
            let next = (all.firstIndex(of: browser.research.provider) ?? 0 + 1) % all.count
            browser.research.provider = all[next]
        case "research.review": browser.research.review()
        case "research.back": browser.research.back()
        case "research.send": browser.research.send()
        case "auto.approve": browser.automation.approve()
        case "auto.allow":
            if case .run(let run) = browser.automation.phase, let ap = run.approval { run.decide(ap.id, allow: true) }
        case "auto.deny":
            if case .run(let run) = browser.automation.phase, let ap = run.approval { run.decide(ap.id, allow: false) }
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
        let ids = ["page.find", "view.zoomIn", "view.zoomOut", "view.actualSize", "-",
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
        browser.newWorkspace(named: String(clean.prefix(60)))
        browser.panel = nil
        activeFieldID = nil
    }

    private func createProfileFromField() {
        let clean = panelAuxField.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        panelAuxField.setText("")
        Task { _ = await self.browser.newProfile(named: String(clean.prefix(60))) }
    }

    private func submitActivePrompt() {
        guard let page = browser.selected.web, let prompt = page.prompts.first else { return }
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

    private func findSplitFraction(_ node: Layout.Node, id: UUID) -> Double? {
        guard case .split(let s) = node else { return nil }
        if s.id == id { return s.fraction }
        return findSplitFraction(s.first, id: id) ?? findSplitFraction(s.second, id: id)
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
