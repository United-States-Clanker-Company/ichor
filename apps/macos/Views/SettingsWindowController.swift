import AppKit
import Foundation
import IchorCore
import IchorUI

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
    private var layer = DesktopLayer(clipRect: .zero, scale: 2)
    private var currentTab = TabKind.general
    private var hoveredID: String?
    private var recordingCommandID: String?
    private let recorder = ShortcutRecorder()
    private var scrollY: CGFloat = 0
    private let keyField = MetalTextField(id: "settings.key", text: "", placeholder: "Paste API key", isSecure: true, size: 13)
    private var editingProvider: AIProvider?
    private var activeFieldID: String?
    private var statusMessage: String?

    private let isPrivateWindow: () -> Bool
    private let siteField = MetalTextField(id: "mem.site", placeholder: "example.org", size: 13)
    private var memoryProfile: UUID?
    private var memoryRequest = UUID()
    private var policy: RecallPolicy?
    private var exclusions: [String] = []
    private var siteIndex = 0
    private var confirmation: MemoryChange?

    private enum MemoryChange {
        case policy(RecallPolicy), exclude(String), allow(String), forget(Period)
    }

    private enum Period: String, CaseIterable {
        case hour = "Last hour", today = "Today", all = "All time"

        var scope: RecallScope {
            if self == .all { return .everything }
            let now = Date()
            let start = self == .hour ? now.addingTimeInterval(-3600) : Calendar.current.startOfDay(for: now)
            return .dates(DateInterval(start: start, end: now))
        }
    }

    init(browser: Browser, isPrivateWindow: @escaping () -> Bool) {
        self.isPrivateWindow = isPrivateWindow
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

        siteField.onSubmit = { [weak self] in self?.memoryAction("mem.exclude") }
        siteField.onCancel = { [weak self] in self?.activeFieldID = nil; self?.hostView.setNeedsRender() }
        keyField.onSubmit = { [weak self] in self?.saveProviderKey() }
        keyField.onCancel = { [weak self] in self?.editingProvider = nil; self?.activeFieldID = nil; self?.hostView.setNeedsRender() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        hostView.renderNow()
    }

    func windowWillClose(_ notification: Notification) {
        recorder.end()
        recordingCommandID = nil
        if currentTab == .memory { resetMemory() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if currentTab == .memory { updateMemory() }
    }

    func refreshProfile() {
        if currentTab == .memory, window?.isKeyWindow == true { updateMemory() }
    }

    func windowDidResignKey(_ notification: Notification) {
        if currentTab == .memory { resetMemory() }
    }
    func needsAnimation() -> Bool { false }
    func advanceAnimation() -> Bool { false }
    func activeTextField() -> MetalTextField? {
        if currentTab == .memory, activeFieldID == siteField.id { return siteField }
        return activeFieldID == keyField.id ? keyField : nil
    }
    func handleWindowVisibilityChanged() {}

    func buildScene(size: CGSize, scale: CGFloat) -> [DesktopLayer] {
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
            let id = "tab." + t.rawValue
            layer.addControl(HitTarget(frame: r, kind: .button(id: id), cursor: .pointingHand), id: id,
                             role: .button, label: t.rawValue, value: active ? "Selected" : "") { [weak self] _, _ in self?.select(t) }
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
            let status = CGRect(x: 24, y: size.height - 28, width: size.width - 48, height: 20)
            layer.drawText(msg, at: status.origin, role: .regular, size: 12, color: .bone, maxWidth: status.width)
            layer.a11yNodes.append(A11yNode(id: "settings.status", role: .staticText, label: msg, frame: status))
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
        let x = rect.minX, y = rect.minY
        let ready = memoryProfile == browser.workspace.context.profile.id && !isPrivateWindow()
        let title = ready ? "Recall · " + browser.workspace.context.profile.name : "Local Recall"
        layer.drawText(title, at: rect.origin, role: .semibold, size: 16, color: .white, maxWidth: rect.width)
        layer.a11yNodes.append(A11yNode(id: "mem.profile", role: .staticText, label: title,
                                        frame: CGRect(x: x, y: y, width: rect.width, height: 22)))
        guard ready, let policy else {
            let message = isPrivateWindow() ? "Private windows don’t add visits to Recall. Manage history in a regular window."
                : ready ? (statusMessage == nil ? "Loading…" : "This profile’s history is unavailable.")
                : "Activate Settings to manage this profile’s history."
            layer.drawText(message, at: CGPoint(x: x, y: y + 28), role: .regular, size: 13, color: .secondary)
            layer.a11yNodes.append(A11yNode(id: "mem.unavailable", role: .staticText, label: message,
                                            frame: CGRect(x: x, y: y + 28, width: rect.width, height: 20)))
            return
        }
        layer.drawText("History and saved pages stay on this Mac. Private windows never add visits.",
                       at: CGPoint(x: x, y: y + 24), role: .regular, size: 13, color: .secondary)
        drawToggle(y: y + 54, rect: rect, label: "Remember visits and searchable text", on: policy.collects, id: "mem.collect")
        drawToggle(y: y + 90, rect: rect, label: "Automatically save offline copies of remembered pages", on: policy.savesSnapshots, id: "mem.offline")

        let keep = policy.historyDays.map { "Keep history for \($0) days" } ?? "Keep history"
        layer.drawText(keep, at: CGPoint(x: x, y: y + 134), role: .regular, size: 13, color: .white, maxWidth: 210)
        for (index, days) in [30, 90, 365, 0].enumerated() {
            let text = days == 0 ? "Forever" : days == 365 ? "1 year" : "\(days) days"
            memoryButton("mem.days.\(days)", text, x: rect.maxX - 348 + CGFloat(index) * 89, y: y + 128,
                         width: 81, selected: (policy.historyDays ?? 0) == days)
        }
        for top in [168, 292] {
            layer.fillRect(CGRect(x: x, y: y + CGFloat(top), width: rect.width, height: 1), color: .divider)
        }
        layer.drawText("Excluded sites", at: CGPoint(x: x, y: y + 180), role: .semibold, size: 14, color: .white)
        let field = CGRect(x: x, y: y + 206, width: rect.width - 112, height: 30)
        let editing = activeFieldID == siteField.id
        layer.fillRect(field, color: .ink, radius: 6, borderWidth: 1, borderColor: editing ? .garnet : .borderSubtle)
        siteField.draw(into: layer, frame: field.insetBy(dx: 9, dy: 6), focused: editing)
        let request = memoryRequest
        layer.addControl(HitTarget(frame: field, kind: .textField(id: siteField.id), cursor: .iBeam),
                         id: siteField.id, role: .textField, label: "Site to exclude", value: siteField.text) { [weak self] _, _ in
            guard let self, request == memoryRequest else { return }
            editSite()
        }
        memoryButton("mem.exclude", "Exclude…", x: rect.maxX - 102, y: field.minY + 1, width: 102)
        if exclusions.indices.contains(siteIndex) {
            let site = exclusions[siteIndex]
            let caption = "\(siteIndex + 1) of \(exclusions.count)   ·   \(site)"
            layer.drawText(caption, at: CGPoint(x: x, y: y + 253), role: .medium, size: 13, color: .bone, maxWidth: rect.width - 208)
            layer.a11yNodes.append(A11yNode(id: "mem.excluded", role: .staticText, label: caption,
                                            frame: CGRect(x: x, y: y + 253, width: rect.width - 208, height: 22)))
            if exclusions.count > 1 {
                memoryButton("mem.previous", "‹", x: rect.maxX - 192, y: y + 247, width: 34, label: "Previous excluded site")
                memoryButton("mem.next", "›", x: rect.maxX - 150, y: y + 247, width: 34, label: "Next excluded site")
            }
            memoryButton("mem.allow", "Allow", x: rect.maxX - 102, y: y + 247, width: 102, label: "Allow " + site)
        } else {
            layer.drawText("Exclude a site and its subdomains from recording.", at: CGPoint(x: x, y: y + 253),
                           role: .regular, size: 12, color: .secondary)
        }
        layer.drawText("Forget browsing data", at: CGPoint(x: x, y: y + 315), role: .semibold, size: 14, color: .white)
        for (index, period) in Period.allCases.enumerated() {
            memoryButton("mem.forget.\(period)", period.rawValue + "…", x: rect.maxX - 348 + CGFloat(index) * 119,
                         y: y + 309, width: 110, label: "Forget " + period.rawValue.lowercased())
        }
        if let confirmation {
            let prompt: String, detail: String, verb: String
            switch confirmation {
            case .exclude(let site):
                prompt = "Exclude \(site) and its subdomains?"
                detail = "Ichor will also remove their history, saved copies and closed tabs from this profile."
                verb = "Exclude"
            case .forget(let period):
                let name = browser.workspace.context.profile.name
                switch period {
                case .hour: prompt = "Forget the last hour of browsing in \(name)?"
                case .today: prompt = "Forget today’s browsing data in \(name)?"
                case .all: prompt = "Forget all browsing data in \(name)?"
                }
                detail = "This permanently removes matching history, saved copies and closed tabs from this profile."
                verb = "Forget"
            case .policy(let shorter):
                prompt = "Limit history to \(shorter.historyDays ?? 0) days?"
                detail = "Older visits will be removed now. Copies you explicitly saved will be kept."
                verb = "Apply"
            case .allow: return
            }
            layer.drawText(prompt, at: CGPoint(x: x, y: y + 350), role: .medium, size: 13, color: .white, maxWidth: rect.width)
            layer.drawText(detail, at: CGPoint(x: x, y: y + 371), role: .regular, size: 12, color: .bone, maxWidth: rect.width)
            layer.a11yNodes.append(A11yNode(id: "mem.prompt", role: .staticText, label: prompt + " " + detail,
                                            frame: CGRect(x: x, y: y + 350, width: rect.width, height: 40)))
            memoryButton("mem.cancel", "Cancel", x: rect.maxX - 210, y: y + 392, width: 98)
            memoryButton("mem.confirm", verb, x: rect.maxX - 102, y: y + 392, width: 102, selected: true)
        } else {
            layer.drawText("Includes saved copies and closed tabs. Website data and downloaded files are kept.",
                           at: CGPoint(x: x, y: y + 351), role: .regular, size: 12, color: .secondary, maxWidth: rect.width)
        }
    }

    private func memoryButton(_ id: String, _ caption: String, x: CGFloat, y: CGFloat, width: CGFloat,
                              selected: Bool = false, label: String? = nil) {
        let r = CGRect(x: x, y: y, width: width, height: 28)
        let accent = selected || hoveredID == id
        layer.fillRect(r, color: selected ? .badgeBg : .raised, radius: 6, borderWidth: 1, borderColor: accent ? .garnet : .borderSubtle)
        layer.drawText(caption, at: CGPoint(x: r.midX, y: r.minY + 6), role: .medium, size: 12, color: selected ? .white : .bone, centered: true)
        let request = memoryRequest
        layer.addControl(HitTarget(frame: r, kind: .button(id: id), cursor: .pointingHand), id: id,
                         role: .button, label: label ?? caption, value: selected && id.hasPrefix("mem.days.") ? "Selected" : "") { [weak self] _, _ in
            guard self?.memoryRequest == request else { return }
            self?.memoryAction(id)
        }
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
        if currentTab == .memory {
            let request = memoryRequest
            layer.a11yNodes.append(A11yNode(id: id, role: .checkBox, label: label, value: on ? "On" : "Off", frame: pill, selected: on) { [weak self] in
                guard self?.memoryRequest == request else { return }
                self?.memoryAction(id)
            })
        }
    }

    // MARK: Recall

    private func resetMemory() {
        memoryRequest = UUID()
        memoryProfile = nil
        policy = nil
        exclusions = []
        confirmation = nil
        activeFieldID = nil
        siteField.setText("")
        statusMessage = nil
        hostView.setNeedsRender()
    }

    private func updateMemory(_ change: MemoryChange? = nil) {
        resetMemory()
        guard currentTab == .memory, !isPrivateWindow() else { return }
        let context = browser.workspace.context
        let profile = context.profile
        let request = memoryRequest
        memoryProfile = profile.id
        Task {
            @MainActor func active() -> Bool {
                request == memoryRequest && browser.workspace.context === context && !isPrivateWindow()
            }
            guard let memory = await browser.memory(of: context) else {
                if active() {
                    statusMessage = "Ichor couldn’t open Recall for \(profile.name)."
                    hostView.setNeedsRender()
                }
                return
            }
            // Confirmed changes belong to the displayed profile, even if
            // Settings closes before the write. Only publish to the same view.
            guard change != nil || active(), browser.contexts[profile.id] === context else { return }
            var status: String?
            do {
                switch change {
                case .policy(let policy):
                    try await memory.setPolicy(policy)
                    status = "Updated Recall for \(profile.name)."
                    if browser.workspace.context === context { browser.onRecallChange?() }
                case .exclude(let site):
                    try await browser.exclude(site, in: context)
                    status = "Excluded \(site) in \(profile.name)."
                case .allow(let site):
                    try await browser.include(site, in: context)
                    status = "Allowed \(site) in \(profile.name)."
                case .forget(let period):
                    let deleted = await browser.forget(period.scope, in: context)
                    status = deleted ? "Cleared browsing data in \(profile.name) · \(period.rawValue.lowercased())."
                        : "Couldn’t finish clearing browsing data in \(profile.name)."
                    if !deleted && browser.workspace.context === context { browser.onRecallChange?() }
                case nil: break
                }
            } catch {
                status = error.localizedDescription
                if browser.workspace.context === context { browser.onRecallChange?() }
            }
            let saved = await memory.policy
            let sites = await memory.excludedSites
            guard active() else { return }
            policy = saved
            exclusions = sites
            if case .exclude(let site) = change { siteIndex = sites.firstIndex(of: site) ?? 0 }
            else { siteIndex = min(siteIndex, max(0, sites.count - 1)) }
            statusMessage = status
            hostView.setNeedsRender()
        }
    }

    private func editSite() {
        guard currentTab == .memory, memoryProfile == browser.workspace.context.profile.id, policy != nil else { return }
        window?.makeFirstResponder(hostView)
        confirmation = nil
        activeFieldID = siteField.id
        hostView.setNeedsRender()
    }

    private func memoryAction(_ id: String) {
        guard currentTab == .memory, !isPrivateWindow(), memoryProfile == browser.workspace.context.profile.id,
              var proposed = policy else { return }
        let pending = confirmation
        confirmation = nil
        activeFieldID = nil
        statusMessage = nil
        memoryRequest = UUID()
        switch id {
        case "mem.confirm":
            if let pending { updateMemory(pending) }
        case "mem.collect":
            proposed.collects.toggle()
            updateMemory(.policy(proposed))
        case "mem.offline":
            proposed.savesSnapshots.toggle()
            updateMemory(.policy(proposed))
        case "mem.exclude":
            if let host = Recall.host(from: siteField.text) {
                confirmation = .exclude(host)
            } else {
                editSite()
                statusMessage = "Enter a site address, such as example.org."
            }
        case "mem.previous", "mem.next":
            if !exclusions.isEmpty { siteIndex = (siteIndex + (id == "mem.next" ? 1 : -1) + exclusions.count) % exclusions.count }
        case "mem.allow":
            if exclusions.indices.contains(siteIndex) { updateMemory(.allow(exclusions[siteIndex])) }
        default:
            if let period = Period.allCases.first(where: { id == "mem.forget.\($0)" }) {
                confirmation = .forget(period)
            } else if id.hasPrefix("mem.days."), let days = Int(id.dropFirst(9)), [30, 90, 365, 0].contains(days) {
                let old = proposed.historyDays
                proposed.historyDays = days == 0 ? nil : days
                if days > 0 && days < (old ?? .max) { confirmation = .policy(proposed) }
                else if old != proposed.historyDays { updateMemory(.policy(proposed)) }
            }
        }
        hostView.setNeedsRender()
    }

    // MARK: Events

    private func select(_ tab: TabKind) {
        if currentTab == .memory { resetMemory() }
        currentTab = tab
        scrollY = 0
        recorder.end()
        recordingCommandID = nil
        activeFieldID = nil
        statusMessage = nil
        if tab == .memory { updateMemory() }
        hostView.setNeedsRender()
    }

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
            if id == siteField.id { editSite() } else { activeFieldID = id }
            activeTextField()?.click(at: point, clickCount: event.clickCount)
        case .button(let id):
            if id.hasPrefix("tab."), let t = TabKind(rawValue: String(id.dropFirst(4))) {
                select(t)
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
            } else if id.hasPrefix("mem.") {
                memoryAction(id)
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
                    do {
                        try await self.browser.context(for: prof).clearWebsiteData()
                        self.statusMessage = "Cleared website data for \(prof.name)."
                    } catch { self.statusMessage = error.localizedDescription }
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
