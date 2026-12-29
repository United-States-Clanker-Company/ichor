import AppKit
import Foundation

/// Pure AppKit + Metal Settings window (`General`, `Shortcuts`, `Memory`, `Providers`, `Websites`).
/// Zero SwiftUI. Every pixel drawn via MetalHostView.
@MainActor final class SettingsWindowController: NSWindowController, NSWindowDelegate, MetalWindowDelegate {
    enum TabKind: String, CaseIterable {
        case general = "General"
        case shortcuts = "Shortcuts"
        case memory = "Memory"
        case providers = "Providers"
        case websites = "Websites"
    }

    let browser: Browser
    let hostView: MetalHostView
    private var layer = RetainedLayer(clipRect: .zero, scale: 2)
    private var currentTab = TabKind.general
    private var hoveredID: String?
    private var recordingCommandID: String?
    private let recorder = ShortcutRecorder()
    private var scrollY: CGFloat = 0
    private let keyField = MetalTextField(id: "settings.key", text: "", placeholder: "Paste API key", isSecure: true, size: 13)
    private var editingProvider: AIProvider?
    private var activeFieldID: String?
    private var statusMessage: String?

    init(browser: Browser) {
        self.browser = browser
        let size = NSSize(width: 620, height: 520)
        self.hostView = MetalHostView(frame: NSRect(origin: .zero, size: size))
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                           styleMask: [.titled, .closable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.identifier = NSUserInterfaceItemIdentifier("Settings")
        win.title = "Ichor Settings"
        win.backgroundColor = NSColor(red: 0.067, green: 0.082, blue: 0.098, alpha: 1)
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = hostView
        win.center()
        super.init(window: win)
        win.delegate = self
        hostView.delegate = self
        hostView.setNeedsRender()

        keyField.onSubmit = { [weak self] in self?.saveProviderKey() }
        keyField.onCancel = { [weak self] in self?.editingProvider = nil; self?.activeFieldID = nil; self?.hostView.setNeedsRender() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        hostView.renderNow()
    }

    func windowWillClose(_ notification: Notification) { recorder.end(); recordingCommandID = nil }
    func needsAnimation() -> Bool { false }
    func activeTextField() -> MetalTextField? { activeFieldID == "settings.key" ? keyField : nil }
    func handleWindowVisibilityChanged() {}

    func buildScene(size: CGSize, scale: CGFloat) -> [RetainedLayer] {
        let full = CGRect(origin: .zero, size: size)
        layer.clear(clipRect: full, scale: scale)
        layer.fillRect(full, color: .chrome)

        // Top tab bar
        let barRect = CGRect(x: 0, y: 0, width: size.width, height: 48)
        layer.fillRect(barRect, color: .ink)
        layer.fillRect(CGRect(x: 0, y: 47, width: size.width, height: 1), color: .divider)
        let tabW = (size.width - 32) / CGFloat(TabKind.allCases.count)
        for (i, t) in TabKind.allCases.enumerated() {
            let r = CGRect(x: 16 + CGFloat(i) * tabW, y: 8, width: tabW - 6, height: 32)
            let active = t == currentTab
            layer.fillRect(r, color: active ? .raised : .clear, radius: 7)
            if active {
                layer.fillRect(CGRect(x: r.minX + 12, y: r.maxY - 2, width: r.width - 24, height: 2), color: .garnet, radius: 1)
            }
            layer.drawText(t.rawValue, at: CGPoint(x: r.midX, y: r.minY + 8), role: active ? .semibold : .regular, size: 13,
                           color: active ? .white : .secondary, centered: true)
            layer.hitTargets.append(HitTarget(frame: r, kind: .button(id: "tab.\(t.rawValue)"), cursor: .pointingHand))
        }

        let body = CGRect(x: 24, y: 66, width: size.width - 48, height: size.height - 86)
        switch currentTab {
        case .general: renderGeneral(in: body)
        case .shortcuts: renderShortcuts(in: body)
        case .memory: renderMemory(in: body)
        case .providers: renderProviders(in: body)
        case .websites: renderWebsites(in: body)
        }

        if let msg = statusMessage {
            layer.drawText(msg, at: CGPoint(x: 24, y: size.height - 26), role: .regular, size: 12, color: .garnet)
        }
        return [layer]
    }

    private func renderGeneral(in rect: CGRect) {
        var y = rect.minY
        drawRow(y: y, rect: rect, label: "Search engine", value: browser.settings.searchEngine.title, buttonID: "gen.engine")
        y += 44
        drawToggle(y: y, rect: rect, label: "Reopen tabs when Ichor starts", on: browser.settings.reopensTabs, id: "gen.reopen")
        y += 44
        drawToggle(y: y, rect: rect, label: "Rest idle tabs to free memory", on: browser.settings.suspendsIdleTabs, id: "gen.suspend")
        y += 44
        drawRow(y: y, rect: rect, label: "Save downloads to", value: browser.downloads.folder.lastPathComponent, buttonID: "gen.folder")
        y += 44
        drawToggle(y: y, rect: rect, label: "Ask where to save each file", on: browser.settings.askWhereToSave, id: "gen.ask")
    }

    private func renderShortcuts(in rect: CGRect) {
        var y = rect.minY - scrollY
        for cmd in Commands.all {
            if y + 32 >= rect.minY && y <= rect.maxY - 36 {
                let row = CGRect(x: rect.minX, y: y, width: rect.width, height: 30)
                layer.drawText(cmd.title(browser), at: CGPoint(x: row.minX + 6, y: row.minY + 7), role: .regular, size: 13, color: .white, maxWidth: row.width - 130)
                let label = recordingCommandID == cmd.id ? "Type keys…" : (Commands.shortcut(for: cmd, in: browser.settings)?.label ?? "None")
                let btn = CGRect(x: row.maxX - 110, y: row.minY + 2, width: 104, height: 26)
                layer.fillRect(btn, color: recordingCommandID == cmd.id ? .badgeBg : .raised, radius: 6)
                layer.drawText(label, at: CGPoint(x: btn.midX, y: btn.minY + 5), role: .medium, size: 12,
                               color: recordingCommandID == cmd.id ? .garnet : .bone, centered: true)
                layer.hitTargets.append(HitTarget(frame: btn, kind: .button(id: "sc.\(cmd.id)"), cursor: .pointingHand))
            }
            y += 32
        }
        let reset = CGRect(x: rect.maxX - 128, y: rect.maxY - 28, width: 128, height: 28)
        layer.fillRect(reset, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
        layer.drawText("Restore Defaults", at: CGPoint(x: reset.midX, y: reset.minY + 6), role: .medium, size: 12, color: .bone, centered: true)
        layer.hitTargets.append(HitTarget(frame: reset, kind: .button(id: "sc.reset"), cursor: .pointingHand))
    }

    private func renderMemory(in rect: CGRect) {
        var y = rect.minY
        layer.drawText("Local Recall & History", at: CGPoint(x: rect.minX, y: y), role: .semibold, size: 15, color: .white)
        y += 28
        layer.drawText("Everything stays on this Mac. Private windows and password pages are never kept.",
                       at: CGPoint(x: rect.minX, y: y), role: .regular, size: 13, color: .secondary, maxWidth: rect.width)
        y += 40
        let delBtn = CGRect(x: rect.minX, y: y, width: 160, height: 32)
        layer.fillRect(delBtn, color: .garnet, radius: 7)
        layer.drawText("Delete All History", at: CGPoint(x: delBtn.midX, y: delBtn.minY + 8), role: .medium, size: 13, color: .white, centered: true)
        layer.hitTargets.append(HitTarget(frame: delBtn, kind: .button(id: "mem.deleteAll"), cursor: .pointingHand))
    }

    private func renderProviders(in rect: CGRect) {
        var y = rect.minY
        layer.drawText("Native ChatGPT and Claude plugins send pages only after you review the exact bytes.",
                       at: CGPoint(x: rect.minX, y: y), role: .regular, size: 13, color: .secondary, maxWidth: rect.width)
        y += 38
        for provider in AIProvider.allCases {
            layer.drawText(provider.name, at: CGPoint(x: rect.minX, y: y), role: .semibold, size: 14, color: .white)
            let place = browser.helper.keys.place(of: provider)
            switch place {
            case .environment:
                layer.drawText("Using \(provider.keyVariable)", at: CGPoint(x: rect.minX + 140, y: y + 1), role: .regular, size: 13, color: .secondary)
            case .keychain:
                layer.drawText("Saved in Keychain", at: CGPoint(x: rect.minX + 140, y: y + 1), role: .regular, size: 13, color: .bone)
                let rm = CGRect(x: rect.maxX - 110, y: y - 4, width: 110, height: 28)
                layer.fillRect(rm, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
                layer.drawText("Remove Key", at: CGPoint(x: rm.midX, y: rm.minY + 6), role: .medium, size: 12, color: .garnet, centered: true)
                layer.hitTargets.append(HitTarget(frame: rm, kind: .button(id: "prov.rm.\(provider.rawValue)"), cursor: .pointingHand))
            case nil:
                if editingProvider == provider {
                    let f = CGRect(x: rect.minX + 140, y: y - 4, width: rect.width - 230, height: 28)
                    layer.fillRect(f, color: .ink, radius: 6, borderWidth: 1, borderColor: .garnet)
                    keyField.draw(into: layer, frame: f.insetBy(dx: 8, dy: 4), focused: true)
                    layer.hitTargets.append(HitTarget(frame: f, kind: .textField(id: "settings.key"), cursor: .iBeam))
                    let sv = CGRect(x: rect.maxX - 78, y: y - 4, width: 78, height: 28)
                    layer.fillRect(sv, color: .garnet, radius: 6)
                    layer.drawText("Save", at: CGPoint(x: sv.midX, y: sv.minY + 6), role: .medium, size: 12, color: .white, centered: true)
                    layer.hitTargets.append(HitTarget(frame: sv, kind: .button(id: "prov.save"), cursor: .pointingHand))
                } else {
                    let add = CGRect(x: rect.minX + 140, y: y - 4, width: 110, height: 28)
                    layer.fillRect(add, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
                    layer.drawText("Add API Key…", at: CGPoint(x: add.midX, y: add.minY + 6), role: .medium, size: 12, color: .bone, centered: true)
                    layer.hitTargets.append(HitTarget(frame: add, kind: .button(id: "prov.add.\(provider.rawValue)"), cursor: .pointingHand))
                }
            }
            y += 52
        }
    }

    private func renderWebsites(in rect: CGRect) {
        var y = rect.minY
        for prof in browser.profiles {
            layer.drawText(prof.name, at: CGPoint(x: rect.minX, y: y), role: .semibold, size: 14, color: .white)
            let btn = CGRect(x: rect.maxX - 150, y: y - 4, width: 150, height: 28)
            layer.fillRect(btn, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
            layer.drawText("Clear Website Data", at: CGPoint(x: btn.midX, y: btn.minY + 6), role: .medium, size: 12, color: .bone, centered: true)
            layer.hitTargets.append(HitTarget(frame: btn, kind: .button(id: "web.clear.\(prof.id.uuidString)"), cursor: .pointingHand))
            y += 42
        }
    }

    private func drawRow(y: CGFloat, rect: CGRect, label: String, value: String, buttonID: String) {
        layer.drawText(label, at: CGPoint(x: rect.minX, y: y + 6), role: .regular, size: 13, color: .white)
        let btn = CGRect(x: rect.maxX - 160, y: y, width: 160, height: 28)
        layer.fillRect(btn, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
        layer.drawText(value, at: CGPoint(x: btn.midX, y: btn.minY + 6), role: .medium, size: 12, color: .bone, centered: true)
        layer.hitTargets.append(HitTarget(frame: btn, kind: .button(id: buttonID), cursor: .pointingHand))
    }

    private func drawToggle(y: CGFloat, rect: CGRect, label: String, on: Bool, id: String) {
        layer.drawText(label, at: CGPoint(x: rect.minX, y: y + 6), role: .regular, size: 13, color: .white)
        let pill = CGRect(x: rect.maxX - 44, y: y + 3, width: 44, height: 24)
        layer.fillRect(pill, color: on ? .garnet : .raised, radius: 12, borderWidth: 1, borderColor: on ? .garnet : .borderSubtle)
        let knobX = on ? pill.maxX - 21 : pill.minX + 3
        layer.fillRect(CGRect(x: knobX, y: pill.minY + 3, width: 18, height: 18), color: .white, radius: 9)
        layer.hitTargets.append(HitTarget(frame: pill, kind: .button(id: id), cursor: .pointingHand))
    }

    // MARK: Events

    func handleMouseMoved(_ point: CGPoint) {
        if case .button(let id) = hostView.hitTestTarget(at: point)?.kind {
            if hoveredID != id { hoveredID = id; hostView.setNeedsRender() }
        } else if hoveredID != nil {
            hoveredID = nil; hostView.setNeedsRender()
        }
    }

    func handleMouseDown(_ point: CGPoint, event: NSEvent) {
        guard let hit = hostView.hitTestTarget(at: point) else { return }
        switch hit.kind {
        case .textField(let id):
            activeFieldID = id
            keyField.click(at: point, clickCount: event.clickCount)
        case .button(let id):
            if id.hasPrefix("tab."), let t = TabKind(rawValue: String(id.dropFirst(4))) {
                currentTab = t; scrollY = 0; recorder.end(); recordingCommandID = nil
            } else if id == "gen.engine" {
                let all = SearchEngine.allCases
                let next = ((all.firstIndex(of: browser.settings.searchEngine) ?? 0) + 1) % all.count
                browser.settings.searchEngine = all[next]
            } else if id == "gen.reopen" { browser.settings.reopensTabs.toggle() }
            else if id == "gen.suspend" { browser.settings.suspendsIdleTabs.toggle() }
            else if id == "gen.ask" { browser.settings.askWhereToSave.toggle() }
            else if id == "gen.folder" {
                let p = NSOpenPanel()
                p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                if p.runModal() == .OK, let u = p.url { browser.settings.downloadFolder = u.path }
            } else if id == "sc.reset" {
                browser.settings.shortcuts = [:]
            } else if id.hasPrefix("sc.") {
                let cmdID = String(id.dropFirst(3))
                recordingCommandID = cmdID
                recorder.begin(in: window) { [weak self] shortcut in
                    guard let self else { return }
                    if let shortcut {
                        Commands.assign(shortcut.key == "delete" && shortcut.modifiers.isEmpty ? nil : shortcut,
                                        to: Commands[cmdID], in: &self.browser.settings)
                    }
                    self.recordingCommandID = nil
                    self.hostView.setNeedsRender()
                }
            } else if id == "mem.deleteAll" {
                Task {
                    await self.browser.forget(.everything, in: self.browser.workspace.context)
                    self.statusMessage = "Deleted all history for \(self.browser.workspace.context.profile.name)."
                    self.hostView.setNeedsRender()
                }
            } else if id.hasPrefix("prov.add."), let p = AIProvider(rawValue: String(id.dropFirst(9))) {
                editingProvider = p; keyField.setText(""); activeFieldID = "settings.key"
            } else if id == "prov.save" {
                saveProviderKey()
            } else if id.hasPrefix("prov.rm."), let p = AIProvider(rawValue: String(id.dropFirst(8))) {
                do { try browser.helper.keys.delete(p); statusMessage = "Removed key." }
                catch { statusMessage = error.localizedDescription }
            } else if id.hasPrefix("web.clear."), let pid = UUID(uuidString: String(id.dropFirst(10))),
                      let prof = browser.profiles.first(where: { $0.id == pid }) {
                Task {
                    await self.browser.context(for: prof).clearWebsiteData()
                    self.statusMessage = "Cleared website data for \(prof.name)."
                    self.hostView.setNeedsRender()
                }
            }
        default: break
        }
        hostView.setNeedsRender()
    }

    private func saveProviderKey() {
        guard let p = editingProvider, !keyField.text.isEmpty else { return }
        do {
            try browser.helper.keys.save(keyField.text, for: p)
            editingProvider = nil; activeFieldID = nil; keyField.setText(""); statusMessage = "Saved key."
        } catch { statusMessage = error.localizedDescription }
        hostView.setNeedsRender()
    }

    func handleMouseDragged(_ point: CGPoint, event: NSEvent) {}
    func handleMouseUp(_ point: CGPoint, event: NSEvent) {}
    func handleRightMouseDown(_ point: CGPoint, event: NSEvent) {}
    func handleScroll(_ event: NSEvent, at point: CGPoint) {
        let dy = event.hasPreciseScrollingDeltas ? -event.scrollingDeltaY : -event.scrollingDeltaY * 14
        scrollY = max(0, scrollY + dy)
        hostView.setNeedsRender()
    }
    func handleKeyDown(_ event: NSEvent) -> Bool { false }
    func handleDrop(urls: [URL], at point: CGPoint) -> Bool { false }
}
