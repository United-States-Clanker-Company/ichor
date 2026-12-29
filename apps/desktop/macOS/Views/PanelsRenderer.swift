import AppKit
import Foundation

/// State and Metal renderer for all modal overlay panels (Command Palette, Recall History Search,
/// Downloads, Workspaces & Profiles, Research / Ask About Pages).
@MainActor final class PanelState {
    struct PaletteEntry {
        enum Action { case command(Command), tab(Tab), workspace(Workspace), go(String), closed(ClosedTab), page(URL) }
        var id: String, title: String, detail: String, icon: String, shortcut: String?, score: Int, action: Action
    }

    // Palette
    var paletteIndex: [(Fuzzy.Prepared, PaletteEntry)] = []
    var paletteEntries: [PaletteEntry] = []
    var paletteSelection = 0
    var paletteScrollY: CGFloat = 0
    static var paletteSearches = 0

    // Recall
    var recallDays: [HistoryDay] = []
    var recallResults: [RecallResult] = []
    var recallSaved: [SnapshotInfo] = []
    var recallShowsSaved = false
    var recallSelection = 0
    var recallScrollY: CGFloat = 0
    var recallAnswered = ""

    // Downloads / Workspaces / Research
    var panelScrollY: CGFloat = 0
    var researchOffers: [ContextOffer] = []

    func preparePalette(browser: Browser) {
        var all: [PaletteEntry] = []
        for ws in browser.workspaces {
            for tab in ws.tabs where tab !== browser.selected && tab.url != nil {
                let place = ws === browser.workspace ? "" : ws.name + " · "
                all.append(PaletteEntry(id: "tab-\(tab.id)", title: tab.title, detail: place + (tab.url?.host ?? tab.url?.path ?? ""),
                                        icon: tab.isResting ? "moon" : "square.on.square", shortcut: nil, score: 14, action: .tab(tab)))
            }
            if ws !== browser.workspace {
                all.append(PaletteEntry(id: "ws-\(ws.id)", title: ws.name, detail: "Workspace, \(ws.tabs.count) tabs",
                                        icon: "square.stack", shortcut: nil, score: 10, action: .workspace(ws)))
            }
        }
        for cmd in Commands.all where cmd.id != "palette" && cmd.enabled(browser) {
            all.append(PaletteEntry(id: cmd.id, title: cmd.title(browser), detail: "", icon: "command",
                                    shortcut: Commands.shortcut(for: cmd, in: browser.settings)?.label, score: 6, action: .command(cmd)))
        }
        for item in browser.closed.prefix(30) {
            all.append(PaletteEntry(id: "closed-\(item.id)", title: item.tab.title, detail: "Closed tab · " + (item.tab.url?.host ?? ""),
                                    icon: "arrow.uturn.backward", shortcut: nil, score: 0, action: .closed(item)))
        }
        paletteIndex = all.map { entry in
            var words = entry.title + " " + entry.detail
            if case .command(let cmd) = entry.action { words = entry.title + " " + cmd.keywords }
            return (Fuzzy.Prepared(words), entry)
        }
        paletteSelection = 0
        paletteScrollY = 0
        filterPalette(query: "", browser: browser)
    }

    func filterPalette(query text: String, browser: Browser) {
        Self.paletteSearches += 1
        paletteSelection = 0
        paletteScrollY = 0
        let query = Fuzzy(text)
        guard !query.isEmpty else {
            let recent = paletteIndex.map(\.1).filter { if case .tab = $0.action { true } else { false } }
                .sorted { a, b in
                    let da: Date = if case .tab(let t) = a.action { t.lastActive } else { .distantPast }
                    let db: Date = if case .tab(let t) = b.action { t.lastActive } else { .distantPast }
                    return da > db
                }.prefix(6)
            let common = ["tab.new", "go.location", "pane.right", "workspace.manage", "tab.reopen", "page.find"]
            paletteEntries = recent + paletteIndex.map(\.1).filter { common.contains($0.id) }
            return
        }
        var found = paletteIndex.compactMap { prepared, entry -> PaletteEntry? in
            guard let score = query.score(prepared) else { return nil }
            var copy = entry
            copy.score += score
            return copy
        }
        found.sort { $0.score == $1.score ? $0.title.count < $1.title.count : $0.score > $1.score }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch Address(typed) {
        case .open(let url):
            found.insert(PaletteEntry(id: "go", title: "Open \(url.isFileURL ? url.path : url.absoluteString)", detail: "",
                                      icon: "arrow.right", shortcut: nil, score: 0, action: .go(typed)), at: 0)
        case .search:
            let e = PaletteEntry(id: "go", title: "Search \(browser.settings.searchEngine.title) for “\(typed)”", detail: "",
                                 icon: "magnifyingglass", shortcut: nil, score: 0, action: .go(typed))
            found.insert(e, at: min(found.count, found.first.map { $0.score > 25 } == true ? min(5, found.count) : 0))
        default: break
        }
        paletteEntries = Array(found.prefix(60))
    }

    func executePaletteSelection(browser: Browser, inNewTab: Bool) {
        guard paletteEntries.indices.contains(paletteSelection) else { return }
        let entry = paletteEntries[paletteSelection]
        browser.panel = nil
        switch entry.action {
        case .command(let cmd): Commands.run(cmd.id, in: browser)
        case .tab(let tab): browser.select(tab)
        case .workspace(let ws): browser.open(ws)
        case .go(let text): browser.go(text, inNewTab: inNewTab)
        case .closed(let item): Task { await browser.reopenClosed(item) }
        case .page(let url): if inNewTab { browser.newTab(url) } else { browser.open(url) }
        }
    }

    func loadRecall(browser: Browser, onDone: @escaping @MainActor () -> Void) {
        recallSelection = 0
        recallScrollY = 0
        Task {
            guard let memory = await browser.memory(of: browser.workspace.context) else { return }
            if let page = try? await memory.history() { recallDays = page.days }
            recallSaved = (try? await memory.snapshots()) ?? []
            onDone()
        }
    }

    func searchRecall(query raw: String, browser: Browser, onDone: @escaping @MainActor () -> Void) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        recallSelection = 0
        guard !q.isEmpty else { recallResults = []; recallAnswered = ""; onDone(); return }
        Task {
            guard let memory = await browser.memory(of: browser.workspace.context) else { return }
            let found = (try? await memory.search(q, limit: 30)) ?? []
            recallResults = found
            recallAnswered = q
            onDone()
        }
    }

    func openRecallSelection(query raw: String, browser: Browser) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            if recallResults.indices.contains(recallSelection) {
                browser.reopen(recallResults[recallSelection], continuing: false)
            } else {
                Task {
                    guard let memory = await browser.memory(of: browser.workspace.context),
                          let found = try? await memory.search(q, limit: 30),
                          let first = found.first else { return }
                    self.recallResults = found
                    self.recallAnswered = q
                    browser.reopen(first, continuing: false)
                }
            }
        } else if recallShowsSaved {
            if recallSaved.indices.contains(recallSelection) {
                let id = recallSaved[recallSelection].id
                Task { await browser.openSnapshot(id) }
            }
        } else {
            let visits = recallDays.flatMap(\.entries)
            if visits.indices.contains(recallSelection) {
                browser.panel = nil
                if browser.selected.url == nil { browser.open(visits[recallSelection].url) }
                else { browser.newTab(visits[recallSelection].url) }
            }
        }
    }
}

@MainActor enum PanelsRenderer {
    static func render(into layer: RetainedLayer, size: CGSize, panel: Browser.Panel, browser: Browser,
                       state: PanelState, searchField: MetalTextField, auxField: MetalTextField,
                       activeFieldID: String?, hoveredID: String?) {
        // Dimmed backdrop
        let full = CGRect(origin: .zero, size: size)
        layer.fillRect(full, color: RGBA.black.opacity(0.38))
        layer.hitTargets.append(HitTarget(frame: full, kind: .backdropDismiss))

        switch panel {
        case .palette:
            renderPalette(into: layer, size: size, state: state, field: searchField, hoveredID: hoveredID)
        case .recall:
            renderRecall(into: layer, size: size, state: state, field: searchField, hoveredID: hoveredID)
        case .downloads:
            renderDownloads(into: layer, size: size, browser: browser, scrollY: state.panelScrollY, hoveredID: hoveredID)
        case .workspaces:
            renderWorkspaces(into: layer, size: size, browser: browser, nameField: searchField, profileField: auxField,
                             activeFieldID: activeFieldID, hoveredID: hoveredID)
        case .research:
            renderResearch(into: layer, size: size, browser: browser, state: state, questionField: searchField,
                           activeFieldID: activeFieldID, hoveredID: hoveredID)
        }
    }

    private static func drawPanelSurface(into layer: RetainedLayer, rect: CGRect) {
        layer.shadow(rect, color: RGBA.black.opacity(0.70), radius: 14, blur: 34, offsetY: 16)
        layer.fillRect(rect, color: .ink, radius: 14, borderWidth: 1, borderColor: RGBA.white.opacity(0.16))
        // Catch clicks inside panel so they don't hit backdropDismiss
        layer.hitTargets.append(HitTarget(frame: rect, kind: .scrollArea(id: "panel")))
    }

    private static func drawPanelTitle(into layer: RetainedLayer, rect: CGRect, title: String, hoveredID: String?) {
        layer.drawText(title, at: CGPoint(x: rect.minX + 18, y: rect.minY + 10), role: .gothic, size: 26, color: .bone)
        ChromeRenderer.drawToolButton(into: layer, id: "panel.close", icon: "xmark",
                                      frame: CGRect(x: rect.maxX - 40, y: rect.minY + 10, width: 30, height: 30),
                                      hoveredID: hoveredID, enabled: true)
        layer.fillRect(CGRect(x: rect.minX, y: rect.minY + 50, width: rect.width, height: 1), color: .divider)
    }

    // MARK: Command Palette

    private static func renderPalette(into layer: RetainedLayer, size: CGSize, state: PanelState,
                                      field: MetalTextField, hoveredID: String?) {
        let w = min(660, size.width - 48)
        let listH = min(420, CGFloat(max(1, state.paletteEntries.count)) * 43 + 16)
        let h = min(size.height - 96, 57 + listH)
        let rect = CGRect(x: (size.width - w) * 0.5, y: 72, width: w, height: h)
        drawPanelSurface(into: layer, rect: rect)

        layer.drawIcon("magnifyingglass", in: CGRect(x: rect.minX + 18, y: rect.minY + 19, width: 18, height: 18), color: .garnet)
        let fRect = CGRect(x: rect.minX + 46, y: rect.minY + 12, width: w - 64, height: 32)
        field.fontSize = 18
        field.draw(into: layer, frame: fRect, focused: true)
        layer.hitTargets.append(HitTarget(frame: fRect, kind: .textField(id: "panel.search"), cursor: .iBeam))
        layer.fillRect(CGRect(x: rect.minX, y: rect.minY + 56, width: w, height: 1), color: .divider)

        let listTop = rect.minY + 64
        let listBottom = rect.maxY - 8
        var y = listTop - state.paletteScrollY
        for (idx, entry) in state.paletteEntries.enumerated() {
            let row = CGRect(x: rect.minX + 8, y: y, width: w - 16, height: 42)
            if row.minY >= listTop - 2 && row.maxY <= listBottom {
                let sel = idx == state.paletteSelection
                if sel { layer.fillRect(row, color: .raised, radius: 8) }
                layer.drawIcon(entry.icon, in: CGRect(x: row.minX + 10, y: row.midY - 8, width: 16, height: 16),
                               color: sel ? .garnet : .secondary)
                let titleY = entry.detail.isEmpty ? row.minY + 12 : row.minY + 6
                layer.drawText(entry.title, at: CGPoint(x: row.minX + 38, y: titleY), role: .regular, size: 14, color: .white, maxWidth: row.width - 110)
                if !entry.detail.isEmpty {
                    layer.drawText(entry.detail, at: CGPoint(x: row.minX + 38, y: row.minY + 23), role: .regular, size: 11, color: .secondary, maxWidth: row.width - 110)
                }
                if let sc = entry.shortcut {
                    let sw = RetainedLayer.measureText(sc, role: .regular, size: 12).width
                    layer.drawText(sc, at: CGPoint(x: row.maxX - sw - 12, y: row.minY + 13), role: .regular, size: 12, color: .secondary)
                }
                layer.hitTargets.append(HitTarget(frame: row, kind: .button(id: "palette.row.\(idx)"), cursor: .pointingHand))
            }
            y += 43
        }
    }

    // MARK: Recall Panel

    private static func renderRecall(into layer: RetainedLayer, size: CGSize, state: PanelState,
                                     field: MetalTextField, hoveredID: String?) {
        let w = min(780, size.width - 48)
        let h = min(size.height - 96, 540)
        let rect = CGRect(x: (size.width - w) * 0.5, y: 72, width: w, height: h)
        drawPanelSurface(into: layer, rect: rect)

        layer.drawIcon("clock.arrow.circlepath", in: CGRect(x: rect.minX + 18, y: rect.minY + 19, width: 18, height: 18), color: .garnet)
        let fRect = CGRect(x: rect.minX + 46, y: rect.minY + 12, width: w - 165, height: 32)
        field.fontSize = 18
        field.draw(into: layer, frame: fRect, focused: true)
        layer.hitTargets.append(HitTarget(frame: fRect, kind: .textField(id: "panel.search"), cursor: .iBeam))

        let modeText = state.recallShowsSaved ? "History" : "Saved Pages"
        let modeRect = CGRect(x: rect.maxX - 104, y: rect.minY + 14, width: 88, height: 28)
        layer.drawText(modeText, at: CGPoint(x: modeRect.midX, y: modeRect.minY + 6), role: .medium, size: 12, color: .bone, centered: true)
        layer.hitTargets.append(HitTarget(frame: modeRect, kind: .button(id: "recall.toggleSaved"), cursor: .pointingHand))
        layer.fillRect(CGRect(x: rect.minX, y: rect.minY + 56, width: w, height: 1), color: .divider)

        let listTop = rect.minY + 64
        let listBottom = rect.maxY - 8
        var y = listTop - state.recallScrollY
        let query = field.text.trimmingCharacters(in: .whitespacesAndNewlines)

        if !query.isEmpty {
            if state.recallResults.isEmpty && state.recallAnswered == query {
                layer.drawText("Nothing matches", at: CGPoint(x: rect.midX, y: listTop + 34), role: .semibold, size: 14, color: .white, centered: true)
            }
            for (idx, res) in state.recallResults.enumerated() {
                let rowH: CGFloat = res.excerpt == nil ? 58 : 88
                let row = CGRect(x: rect.minX + 8, y: y, width: w - 16, height: rowH)
                if row.minY >= listTop - 2 && row.maxY <= listBottom {
                    if idx == state.recallSelection { layer.fillRect(row, color: .raised, radius: 8) }
                    layer.drawText(res.title.isEmpty ? res.url.absoluteString : res.title,
                                   at: CGPoint(x: row.minX + 10, y: row.minY + 8), role: .medium, size: 14, color: .white, maxWidth: row.width - 20)
                    if let ex = res.excerpt {
                        layer.drawText(ex.text.replacingOccurrences(of: "\n", with: " "),
                                       at: CGPoint(x: row.minX + 10, y: row.minY + 29), role: .regular, size: 13,
                                       color: RGBA.white.opacity(0.78), maxWidth: row.width - 20)
                    }
                    layer.drawText(res.site, at: CGPoint(x: row.minX + 10, y: row.maxY - 22), role: .regular, size: 11, color: .secondary, maxWidth: row.width - 20)
                    layer.hitTargets.append(HitTarget(frame: row, kind: .button(id: "recall.row.\(idx)"), cursor: .pointingHand))
                }
                y += rowH + 2
            }
        } else if state.recallShowsSaved {
            if state.recallSaved.isEmpty {
                layer.drawText("No saved pages", at: CGPoint(x: rect.midX, y: listTop + 34), role: .semibold, size: 14, color: .white, centered: true)
            }
            for (idx, item) in state.recallSaved.enumerated() {
                let row = CGRect(x: rect.minX + 8, y: y, width: w - 16, height: 42)
                if row.minY >= listTop - 2 && row.maxY <= listBottom {
                    if idx == state.recallSelection { layer.fillRect(row, color: .raised, radius: 8) }
                    layer.drawText(item.title, at: CGPoint(x: row.minX + 10, y: row.minY + 5), role: .regular, size: 14, color: .white, maxWidth: row.width - 20)
                    layer.drawText(item.url.host ?? "", at: CGPoint(x: row.minX + 10, y: row.minY + 23), role: .regular, size: 11, color: .secondary, maxWidth: row.width - 20)
                    layer.hitTargets.append(HitTarget(frame: row, kind: .button(id: "recall.saved.\(idx)"), cursor: .pointingHand))
                }
                y += 44
            }
        } else {
            if state.recallDays.isEmpty {
                layer.drawText("Your history starts here", at: CGPoint(x: rect.midX, y: listTop + 34), role: .semibold, size: 14, color: .white, centered: true)
            }
            var flatIndex = 0
            for day in state.recallDays {
                if y + 28 >= listTop && y <= listBottom {
                    layer.drawText(day.id.formatted(.dateTime.weekday(.wide).day().month(.wide)),
                                   at: CGPoint(x: rect.minX + 18, y: y + 4), role: .gothic, size: 20, color: .bone)
                }
                y += 32
                for entry in day.entries {
                    let row = CGRect(x: rect.minX + 8, y: y, width: w - 16, height: 42)
                    if row.minY >= listTop - 2 && row.maxY <= listBottom {
                        if flatIndex == state.recallSelection { layer.fillRect(row, color: .raised, radius: 8) }
                        layer.drawText(entry.title.isEmpty ? entry.url.absoluteString : entry.title,
                                       at: CGPoint(x: row.minX + 10, y: row.minY + 5), role: .regular, size: 14, color: .white, maxWidth: row.width - 20)
                        layer.drawText("\(entry.site) · \(entry.date.formatted(date: .omitted, time: .shortened))",
                                       at: CGPoint(x: row.minX + 10, y: row.minY + 23), role: .regular, size: 11, color: .secondary, maxWidth: row.width - 20)
                        layer.hitTargets.append(HitTarget(frame: row, kind: .button(id: "recall.visit.\(flatIndex)"), cursor: .pointingHand))
                    }
                    flatIndex += 1
                    y += 43
                }
            }
        }
    }

    // MARK: Downloads Panel

    private static func renderDownloads(into layer: RetainedLayer, size: CGSize, browser: Browser,
                                        scrollY: CGFloat, hoveredID: String?) {
        let w = min(560, size.width - 48)
        let listH = browser.downloads.items.isEmpty ? 120 : min(400, CGFloat(browser.downloads.items.count) * 58 + 16)
        let h = 51 + listH + (browser.downloads.items.isEmpty ? 0 : 42)
        let rect = CGRect(x: (size.width - w) * 0.5, y: 72, width: w, height: h)
        drawPanelSurface(into: layer, rect: rect)
        drawPanelTitle(into: layer, rect: rect, title: "Downloads", hoveredID: hoveredID)

        if browser.downloads.items.isEmpty {
            layer.drawText("Nothing downloaded yet", at: CGPoint(x: rect.midX, y: rect.minY + 86), role: .semibold, size: 14, color: .white, centered: true)
            layer.drawText("Files you save go to \(browser.downloads.folder.lastPathComponent).",
                           at: CGPoint(x: rect.midX, y: rect.minY + 110), role: .regular, size: 13, color: .secondary, centered: true)
            return
        }

        var y = rect.minY + 58 - scrollY
        for (idx, item) in browser.downloads.items.enumerated() {
            let row = CGRect(x: rect.minX + 12, y: y, width: w - 24, height: 54)
            if row.maxY >= rect.minY + 51 && row.minY <= rect.maxY - 42 {
                layer.drawIcon("doc.fill", in: CGRect(x: row.minX + 4, y: row.midY - 12, width: 24, height: 24), color: .bone)
                layer.drawText(item.record.file.lastPathComponent, at: CGPoint(x: row.minX + 38, y: row.minY + 6),
                               role: .medium, size: 13, color: .white, maxWidth: row.width - 120)
                if item.record.state == .running {
                    let barBg = CGRect(x: row.minX + 38, y: row.minY + 26, width: row.width - 120, height: 4)
                    layer.fillRect(barBg, color: RGBA.white.opacity(0.12), radius: 2)
                    let frac = CGFloat(item.fraction ?? 0.25)
                    layer.fillRect(CGRect(x: barBg.minX, y: barBg.minY, width: barBg.width * frac, height: 4), color: .garnet, radius: 2)
                }
                let received = item.record.received.formatted(.byteCount(style: .file))
                let st: String = switch item.record.state {
                case .running: item.record.expected > 0 ? "\(received) of \(item.record.expected.formatted(.byteCount(style: .file)))" : received
                case .finished: received
                case .cancelled: item.record.resume == nil ? "Cancelled" : "Paused at \(received)"
                case .interrupted: "Stopped when Ichor quit"
                case .failed: item.record.problem ?? "Failed"
                }
                layer.drawText(st, at: CGPoint(x: row.minX + 38, y: row.minY + 34), role: .regular, size: 11,
                               color: item.record.state == .failed ? .garnet : .secondary, maxWidth: row.width - 120)
                if item.record.state == .running {
                    ChromeRenderer.drawToolButton(into: layer, id: "dl.cancel.\(idx)", icon: "xmark",
                                                  frame: CGRect(x: row.maxX - 32, y: row.midY - 15, width: 30, height: 30), hoveredID: hoveredID, enabled: true)
                } else if item.record.state == .finished {
                    ChromeRenderer.drawToolButton(into: layer, id: "dl.reveal.\(idx)", icon: "magnifyingglass",
                                                  frame: CGRect(x: row.maxX - 32, y: row.midY - 15, width: 30, height: 30), hoveredID: hoveredID, enabled: true)
                } else {
                    ChromeRenderer.drawToolButton(into: layer, id: "dl.retry.\(idx)", icon: "arrow.clockwise",
                                                  frame: CGRect(x: row.maxX - 66, y: row.midY - 15, width: 30, height: 30), hoveredID: hoveredID, enabled: true)
                    ChromeRenderer.drawToolButton(into: layer, id: "dl.remove.\(idx)", icon: "trash",
                                                  frame: CGRect(x: row.maxX - 32, y: row.midY - 15, width: 30, height: 30), hoveredID: hoveredID, enabled: true)
                }
            }
            y += 58
        }

        layer.fillRect(CGRect(x: rect.minX, y: rect.maxY - 42, width: w, height: 1), color: .divider)
        let clearBtn = CGRect(x: rect.maxX - 96, y: rect.maxY - 34, width: 82, height: 26)
        layer.fillRect(clearBtn, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
        layer.drawText("Clear List", at: CGPoint(x: clearBtn.midX, y: clearBtn.minY + 5), role: .medium, size: 12, color: .bone, centered: true)
        layer.hitTargets.append(HitTarget(frame: clearBtn, kind: .button(id: "dl.clear"), cursor: .pointingHand))
    }

    // MARK: Workspaces Panel

    private static func renderWorkspaces(into layer: RetainedLayer, size: CGSize, browser: Browser,
                                         nameField: MetalTextField, profileField: MetalTextField,
                                         activeFieldID: String?, hoveredID: String?) {
        let w = min(560, size.width - 48)
        let h = min(size.height - 96, 460)
        let rect = CGRect(x: (size.width - w) * 0.5, y: 72, width: w, height: h)
        drawPanelSurface(into: layer, rect: rect)
        drawPanelTitle(into: layer, rect: rect, title: "Workspaces", hoveredID: hoveredID)

        var y = rect.minY + 62
        for (idx, ws) in browser.workspaces.prefix(8).enumerated() {
            let row = CGRect(x: rect.minX + 14, y: y, width: w - 28, height: 36)
            if ws === browser.workspace {
                layer.fillRect(CGRect(x: row.minX, y: row.midY - 10, width: 2.5, height: 20), color: .garnet, radius: 1.25)
            }
            layer.drawText(ws.name, at: CGPoint(x: row.minX + 12, y: row.minY + 9), role: .medium, size: 14, color: .white, maxWidth: 220)
            layer.drawText("\(ws.tabs.count) tabs · \(ws.context.profile.name)",
                           at: CGPoint(x: row.minX + 240, y: row.minY + 10), role: .regular, size: 12, color: .secondary, maxWidth: 160)
            if ws !== browser.workspace {
                let openBtn = CGRect(x: row.maxX - 90, y: row.minY + 5, width: 52, height: 26)
                layer.fillRect(openBtn, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
                layer.drawText("Open", at: CGPoint(x: openBtn.midX, y: openBtn.minY + 5), role: .medium, size: 12, color: .white, centered: true)
                layer.hitTargets.append(HitTarget(frame: openBtn, kind: .button(id: "ws.open.\(idx)"), cursor: .pointingHand))
            }
            if browser.workspaces.count > 1 {
                ChromeRenderer.drawToolButton(into: layer, id: "ws.delete.\(idx)", icon: "trash",
                                              frame: CGRect(x: row.maxX - 32, y: row.minY + 3, width: 30, height: 30), hoveredID: hoveredID, enabled: true)
            }
            y += 38
        }

        let nf = CGRect(x: rect.minX + 18, y: y + 8, width: w - 126, height: 30)
        layer.fillRect(nf, color: .chrome, radius: 6, borderWidth: 1, borderColor: activeFieldID == "panel.search" ? .garnet : .borderSubtle)
        nameField.fontSize = 13
        nameField.draw(into: layer, frame: nf.insetBy(dx: 8, dy: 4), focused: activeFieldID == "panel.search")
        layer.hitTargets.append(HitTarget(frame: nf, kind: .textField(id: "panel.search"), cursor: .iBeam))

        let createBtn = CGRect(x: nf.maxX + 10, y: nf.minY, width: 80, height: 30)
        layer.fillRect(createBtn, color: .garnet, radius: 6)
        layer.drawText("Create", at: CGPoint(x: createBtn.midX, y: createBtn.minY + 7), role: .medium, size: 13, color: .white, centered: true)
        layer.hitTargets.append(HitTarget(frame: createBtn, kind: .button(id: "ws.create"), cursor: .pointingHand))
        y += 52

        layer.fillRect(CGRect(x: rect.minX + 14, y: y, width: w - 28, height: 1), color: .divider)
        y += 12
        layer.drawText("Profiles", at: CGPoint(x: rect.minX + 18, y: y), role: .semibold, size: 12, color: .secondary)
        y += 22
        for prof in browser.profiles.prefix(4) {
            layer.drawText(prof.name, at: CGPoint(x: rect.minX + 18, y: y), role: .regular, size: 13, color: .white)
            y += 24
        }
        let pf = CGRect(x: rect.minX + 18, y: min(rect.maxY - 44, y + 6), width: w - 136, height: 30)
        layer.fillRect(pf, color: .chrome, radius: 6, borderWidth: 1, borderColor: activeFieldID == "panel.aux" ? .garnet : .borderSubtle)
        profileField.fontSize = 13
        profileField.draw(into: layer, frame: pf.insetBy(dx: 8, dy: 4), focused: activeFieldID == "panel.aux")
        layer.hitTargets.append(HitTarget(frame: pf, kind: .textField(id: "panel.aux"), cursor: .iBeam))
        let addProfBtn = CGRect(x: pf.maxX + 10, y: pf.minY, width: 90, height: 30)
        layer.fillRect(addProfBtn, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
        layer.drawText("Add Profile", at: CGPoint(x: addProfBtn.midX, y: addProfBtn.minY + 7), role: .medium, size: 12, color: .bone, centered: true)
        layer.hitTargets.append(HitTarget(frame: addProfBtn, kind: .button(id: "prof.create"), cursor: .pointingHand))
    }

    // MARK: Research Panel

    private static func renderResearch(into layer: RetainedLayer, size: CGSize, browser: Browser, state: PanelState,
                                       questionField: MetalTextField, activeFieldID: String?, hoveredID: String?) {
        let w = min(980, size.width - 48)
        let h = min(size.height - 96, 680)
        let rect = CGRect(x: (size.width - w) * 0.5, y: 72, width: w, height: h)
        drawPanelSurface(into: layer, rect: rect)
        drawPanelTitle(into: layer, rect: rect, title: "Ask About Pages", hoveredID: hoveredID)

        let session = browser.research
        let leftW: CGFloat = 280
        layer.fillRect(CGRect(x: rect.minX + leftW, y: rect.minY + 51, width: 1, height: h - 51), color: .divider)

        // Left column: page checkboxes
        var ly = rect.minY + 64
        layer.drawText("Pages", at: CGPoint(x: rect.minX + 16, y: ly), role: .semibold, size: 14, color: .white)
        ly += 28
        for (idx, offer) in state.researchOffers.prefix(14).enumerated() {
            let checked = session.source(for: offer) != nil
            let row = CGRect(x: rect.minX + 12, y: ly, width: leftW - 24, height: 34)
            let box = CGRect(x: row.minX + 4, y: row.minY + 8, width: 16, height: 16)
            layer.fillRect(box, color: checked ? .garnet : .chrome, radius: 4, borderWidth: 1, borderColor: checked ? .garnet : .borderSubtle)
            if checked { layer.drawIcon("checkmark", in: box.insetBy(dx: 2, dy: 2), color: .white) }
            layer.drawText(offer.title, at: CGPoint(x: box.maxX + 8, y: row.minY + 4), role: .regular, size: 13, color: .white, maxWidth: row.width - 32)
            layer.drawText(offer.url.host() ?? "Local file", at: CGPoint(x: box.maxX + 8, y: row.minY + 20), role: .regular, size: 11, color: .secondary, maxWidth: row.width - 32)
            layer.hitTargets.append(HitTarget(frame: row, kind: .button(id: "research.offer.\(idx)"), cursor: .pointingHand))
            ly += 38
        }

        // Right column: question input, review request, or answer
        let rx = rect.minX + leftW + 20
        let rw = w - leftW - 40
        var ry = rect.minY + 64

        switch session.phase {
        case .review(let rev), .sending(let rev):
            layer.drawText("Review request", at: CGPoint(x: rx, y: ry), role: .semibold, size: 15, color: .white)
            ry += 28
            layer.drawText("Provider: \(rev.request.provider.name) · Model: \(rev.model) · \(rev.body.count) bytes",
                           at: CGPoint(x: rx, y: ry), role: .regular, size: 13, color: .secondary, maxWidth: rw)
            ry += 24
            layer.drawText("Question: \(rev.request.question)", at: CGPoint(x: rx, y: ry), role: .regular, size: 13, color: .white, maxWidth: rw)
            ry += 28
            for src in rev.request.sources.prefix(6) {
                layer.drawText("\(src.id)  \(src.title) (\(src.passages.count) passages)",
                               at: CGPoint(x: rx, y: ry), role: .regular, size: 12, color: .bone, maxWidth: rw)
                ry += 20
            }
            let backBtn = CGRect(x: rx, y: ry + 16, width: 80, height: 30)
            let sendBtn = CGRect(x: rx + 92, y: ry + 16, width: 150, height: 30)
            layer.fillRect(backBtn, color: .raised, radius: 7, borderWidth: 1, borderColor: .borderSubtle)
            layer.drawText("Back", at: CGPoint(x: backBtn.midX, y: backBtn.minY + 7), role: .medium, size: 13, color: .bone, centered: true)
            layer.fillRect(sendBtn, color: session.hasKey ? .garnet : .raised, radius: 7)
            layer.drawText("Send to \(rev.request.provider.name)", at: CGPoint(x: sendBtn.midX, y: sendBtn.minY + 7), role: .medium, size: 13, color: .white, centered: true)
            layer.hitTargets.append(HitTarget(frame: backBtn, kind: .button(id: "research.back"), cursor: .pointingHand))
            if session.hasKey { layer.hitTargets.append(HitTarget(frame: sendBtn, kind: .button(id: "research.send"), cursor: .pointingHand)) }
        case .editing, .preparing:
            let qRect = CGRect(x: rx, y: ry, width: rw, height: 36)
            layer.fillRect(qRect, color: .chrome, radius: 8, borderWidth: 1, borderColor: activeFieldID == "panel.search" ? .garnet : .borderSubtle)
            questionField.fontSize = 14
            questionField.draw(into: layer, frame: qRect.insetBy(dx: 10, dy: 6), focused: activeFieldID == "panel.search")
            layer.hitTargets.append(HitTarget(frame: qRect, kind: .textField(id: "panel.search"), cursor: .iBeam))
            ry += 48
            let provBtn = CGRect(x: rx, y: ry, width: 110, height: 30)
            layer.fillRect(provBtn, color: .raised, radius: 7, borderWidth: 1, borderColor: .borderSubtle)
            layer.drawText(session.provider.name, at: CGPoint(x: provBtn.midX, y: provBtn.minY + 7), role: .medium, size: 13, color: .bone, centered: true)
            layer.hitTargets.append(HitTarget(frame: provBtn, kind: .button(id: "research.provider"), cursor: .pointingHand))

            let revBtn = CGRect(x: rx + 122, y: ry, width: 140, height: 30)
            layer.fillRect(revBtn, color: .garnet, radius: 7)
            layer.drawText("Review Request", at: CGPoint(x: revBtn.midX, y: revBtn.minY + 7), role: .medium, size: 13, color: .white, centered: true)
            layer.hitTargets.append(HitTarget(frame: revBtn, kind: .button(id: "research.review"), cursor: .pointingHand))
            ry += 44
            layer.drawText("Nothing is sent until you review it.", at: CGPoint(x: rx, y: ry), role: .regular, size: 12, color: .secondary)
        }
        if let err = session.failure {
            layer.drawText(err, at: CGPoint(x: rx, y: rect.maxY - 36), role: .regular, size: 12, color: .garnet, maxWidth: rw)
        }
    }
}
