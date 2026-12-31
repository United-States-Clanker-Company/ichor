import AppKit
import Foundation
import IchorCore
import IchorMetal
import IchorReader
import IchorUI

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
    private var recallAnswered: String?
    private(set) var recallStatus: String?
    private var openWhenReady = false
    private var historyTask: Task<Void, Never>?
    private var historyProfile: UUID?
    private var historyRevision: UUID?
    private var generation = 0

    func dismissSearch() {
        historyTask?.cancel()
        historyTask = nil
        generation += 1
        historyProfile = nil
        paletteIndex = []
        paletteEntries = []
        recallDays = []
        recallResults = []
        recallSaved = []
        researchOffers = []
        research.reset()
        recallAnswered = nil
        recallStatus = nil
        openWhenReady = false
        recallSelection = 0
        recallScrollY = 0
    }

    private func beginSearch(_ browser: Browser) {
        historyTask?.cancel()
        generation += 1
        let profile = browser.workspace.context.profile.id
        historyProfile = profile
        historyRevision = browser.historyRevision[profile]
    }

    private func current(_ browser: Browser) -> Bool {
        guard let profile = historyProfile else { return false }
        return browser.workspace.context.profile.id == profile && browser.historyRevision[profile] == historyRevision
    }

    func recallRow(_ index: Int) -> String { "recall.row.\(generation).\(index)" }
    func paletteRow(_ entry: PaletteEntry) -> String { "palette.row.\(entry.id).\(generation)" }


    // Downloads / Workspaces / Research
    var panelScrollY: CGFloat = 0
    var creationProfile: UUID?
    var profileOffset = 0
    private(set) var researchOffers: [ContextOffer] = []
    let research = ResearchPanel()

    func loadResearch(browser: Browser, onDone: @escaping @MainActor () -> Void) {
        beginSearch(browser)
        let session = browser.research
        browser.savedOffers = []
        researchOffers = session.host.offers()
        panelScrollY = 0
        research.reset()
        historyTask = Task {
            await browser.refreshSavedOffers()
            guard !Task.isCancelled, current(browser), browser.panel == .research, browser.madeResearch === session else { return }
            researchOffers = session.host.offers()
            onDone()
        }
    }

    func toggleSource(_ key: String, browser: Browser) {
        guard browser.panel == .research, current(browser),
              let offer = researchOffers.first(where: { $0.id == key }) else { return }
        let session = browser.research
        guard case .editing = session.phase, session.answer == nil else { return }
        Task {
            guard current(browser), browser.panel == .research, browser.madeResearch === session else { return }
            await session.toggle(offer)
            browser.notifyChange()
        }
    }

    func preparePalette(browser: Browser) {
        var all: [PaletteEntry] = []
        for ws in browser.workspaces {
            for tab in ws.tabs where ws.context === browser.workspace.context && tab !== browser.selected && tab.url != nil {
                let place = ws === browser.workspace ? "" : ws.name + " · "
                all.append(PaletteEntry(id: "tab-\(tab.id)", title: tab.title, detail: place + (tab.sourceLabel ?? ""),
                                        icon: tab.isResting ? "moon" : "square.on.square", shortcut: nil, score: 14, action: .tab(tab)))
            }
            if ws !== browser.workspace {
                let owner = ws.context === browser.workspace.context ? "Workspace" : "Switch to \(ws.context.profile.name)"
                all.append(PaletteEntry(id: "ws-\(ws.id)", title: ws.name, detail: "\(owner) · \(ws.tabs.count) tabs",
                                        icon: "square.stack", shortcut: nil, score: 10, action: .workspace(ws)))
            }
        }
        for cmd in Commands.all where cmd.id != "palette" && cmd.enabled(browser) {
            all.append(PaletteEntry(id: cmd.id, title: cmd.title(browser), detail: "", icon: "command",
                                    shortcut: Commands.shortcut(for: cmd, in: browser.settings)?.label, score: 6, action: .command(cmd)))
        }
        for item in browser.recentlyClosed.prefix(30) {
            all.append(PaletteEntry(id: "closed-\(item.id)", title: item.tab.title, detail: "Closed tab · " + (item.tab.url?.sourceLabel ?? ""),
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

    func filterPalette(query text: String, browser: Browser, onDone: @escaping @MainActor () -> Void = {}) {
        beginSearch(browser)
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
        guard !browser.isPrivate, typed.count >= 2 else { return }
        let context = browser.workspace.context
        historyTask = Task {
            guard !Task.isCancelled, let memory = await browser.memory(of: context),
                  let pages = try? await memory.suggestions(typed, limit: 5), !Task.isCancelled,
                  browser.panel == .palette, current(browser), paletteSelection == 0 else { return }
            let urls = Set(paletteEntries.compactMap { entry -> URL? in
                switch entry.action {
                case .tab(let tab): tab.url
                case .closed(let item): item.tab.url
                default: nil
                }
            })
            let rows = pages.filter { !urls.contains($0.url) }.map { page in
                PaletteEntry(id: "history-\(page.id)", title: page.title.isEmpty ? page.url.absoluteString : page.title,
                             detail: "History · " + page.site, icon: "clock.arrow.circlepath", shortcut: nil,
                             score: 0, action: .page(page.url))
            }
            // Keep the Return key's destination stable while local history arrives.
            paletteEntries.insert(contentsOf: rows, at: min(3, paletteEntries.count))
            onDone()
        }
    }

    func executePaletteSelection(browser: Browser, inNewTab: Bool) {
        guard browser.panel == .palette, current(browser), paletteEntries.indices.contains(paletteSelection) else { return }
        let entry = paletteEntries[paletteSelection]
        browser.panel = nil
        switch entry.action {
        case .command(let cmd): Commands.run(cmd.id, in: browser)
        case .tab(let tab): if tab.context === browser.workspace.context { browser.select(tab) }
        case .workspace(let ws): browser.open(ws)
        case .go(let text): browser.go(text, inNewTab: inNewTab)
        case .closed(let item): Task { await browser.reopenClosed(item) }
        case .page(let url): if inNewTab { browser.newTab(url) } else { browser.open(url) }
        }
    }

    func loadRecall(query raw: String, browser: Browser, onDone: @escaping @MainActor () -> Void) {
        dismissSearch()
        beginSearch(browser)
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = browser.workspace.context
        let saved = recallShowsSaved
        recallStatus = "Searching…"
        onDone()
        historyTask = Task {
            guard !Task.isCancelled else { return }
            do {
                guard let memory = await browser.memory(of: context) else {
                    throw Message("Recall is unavailable for this profile.")
                }
                try Task.checkCancellation()
                if !query.isEmpty {
                    let rows = try await memory.search(query, limit: 30)
                    guard !Task.isCancelled, current(browser) else { return }
                    recallResults = rows
                } else if saved {
                    let rows = try await memory.snapshots()
                    guard !Task.isCancelled, current(browser) else { return }
                    recallSaved = rows
                } else {
                    let page = try await memory.history()
                    guard !Task.isCancelled, current(browser) else { return }
                    recallDays = page.days
                }
                recallAnswered = query
                recallStatus = nil
            } catch {
                guard !Task.isCancelled, current(browser) else { return }
                recallStatus = error.localizedDescription
            }
            historyTask = nil
            onDone()
            if openWhenReady { openRecallSelection(query: query, browser: browser) }
        }
    }

    func openRecallSelection(query raw: String, browser: Browser, clicked row: String? = nil) {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard browser.panel == .recall, current(browser) else { return }
        if let row {
            guard let suffix = row.split(separator: ".").last, let index = Int(suffix), row == recallRow(index) else { return }
            recallSelection = index
        } else if historyTask != nil {
            openWhenReady = true
            return
        }
        guard recallAnswered == query else { return }
        if !query.isEmpty {
            guard recallResults.indices.contains(recallSelection) else { return }
            browser.reopen(recallResults[recallSelection], continuing: false)
        } else if recallShowsSaved {
            guard recallSaved.indices.contains(recallSelection) else { return }
            let id = recallSaved[recallSelection].id
            historyTask = Task {
                guard !Task.isCancelled, current(browser) else { return }
                await browser.openSnapshot(id)
                if !Task.isCancelled { historyTask = nil }
            }
        } else {
            let visits = recallDays.flatMap(\.entries)
            guard visits.indices.contains(recallSelection) else { return }
            let url = visits[recallSelection].url
            browser.panel = nil
            if browser.selected.url == nil || row != nil { browser.open(url) }
            else { browser.newTab(url) }
        }
    }
}

@MainActor enum PanelsRenderer {
    static func render(into layer: DesktopLayer, size: CGSize, panel: Browser.Panel, browser: Browser,
                       state: PanelState, searchField: MetalTextField, auxField: MetalTextField,
                       activeFieldID: String?, hoveredID: String?, action: @escaping DesktopLayer.ControlAction) {
        // Dimmed backdrop
        layer.modal = true
        let full = CGRect(origin: .zero, size: size)
        layer.fillRect(full, color: RGBA.black.opacity(0.38))
        layer.hitTargets.append(HitTarget(frame: full, kind: .backdropDismiss))

        switch panel {
        case .palette:
            renderPalette(into: layer, size: size, state: state, field: searchField, hoveredID: hoveredID, action: action)
        case .recall:
            renderRecall(into: layer, size: size, state: state, field: searchField, hoveredID: hoveredID, action: action)
        case .downloads:
            renderDownloads(into: layer, size: size, browser: browser, state: state, hoveredID: hoveredID, action: action)
        case .workspaces:
            renderWorkspaces(into: layer, size: size, browser: browser, state: state, nameField: searchField, profileField: auxField,
                             activeFieldID: activeFieldID, hoveredID: hoveredID, action: action)
        case .research:
            renderResearch(into: layer, size: size, browser: browser, state: state, questionField: searchField, fields: auxField,
                           activeFieldID: activeFieldID, hoveredID: hoveredID, action: action)
        }
    }

    private static func drawPanelSurface(into layer: DesktopLayer, rect: CGRect) {
        layer.shadow(rect, color: RGBA.black.opacity(0.70), radius: 14, blur: 34, offsetY: 16)
        layer.fillRect(rect, color: .ink, radius: 14, borderWidth: 1, borderColor: RGBA.white.opacity(0.16))
        // Catch clicks inside panel so they don't hit backdropDismiss
        layer.hitTargets.append(HitTarget(frame: rect, kind: .scrollArea(id: "panel")))
    }

    private static func tool(_ id: String, _ icon: String, _ label: String, in layer: DesktopLayer,
                             x: CGFloat, y: CGFloat, hover: String?, action: @escaping DesktopLayer.ControlAction) {
        let frame = CGRect(x: x, y: y, width: 30, height: 30)
        layer.toolButton(icon, in: frame, inset: 7, highlighted: hover == id, enabled: true)
        layer.addControl(HitTarget(frame: frame, kind: .button(id: id), cursor: .pointingHand),
                         id: id, role: .button, label: label, action: action)
    }

    private static func drawPanelTitle(into layer: DesktopLayer, rect: CGRect, title: String, hoveredID: String?,
                                       action: @escaping DesktopLayer.ControlAction) {
        layer.drawText(title, at: CGPoint(x: rect.minX + 18, y: rect.minY + 10), role: .gothic, size: 26, color: .bone)
        layer.a11yNodes.append(A11yNode(id: "panel.title", role: .staticText, label: title,
                                       frame: CGRect(x: rect.minX + 18, y: rect.minY + 10, width: 210, height: 30)))
        tool("panel.close", "xmark", "Close \(title)", in: layer, x: rect.maxX - 40, y: rect.minY + 10,
             hover: hoveredID, action: action)
        layer.fillRect(CGRect(x: rect.minX, y: rect.minY + 50, width: rect.width, height: 1), color: .divider)
    }

    // MARK: Command Palette

    private static func renderPalette(into layer: DesktopLayer, size: CGSize, state: PanelState,
                                      field: MetalTextField, hoveredID: String?, action: @escaping DesktopLayer.ControlAction) {
        let w = min(660, size.width - 48)
        let listH = min(420, CGFloat(max(1, state.paletteEntries.count)) * 43 + 16)
        let h = min(size.height - 96, 57 + listH)
        let rect = CGRect(x: (size.width - w) * 0.5, y: 72, width: w, height: h)
        drawPanelSurface(into: layer, rect: rect)

        layer.drawIcon("magnifyingglass", in: CGRect(x: rect.minX + 18, y: rect.minY + 19, width: 18, height: 18), color: .garnet)
        let fRect = CGRect(x: rect.minX + 46, y: rect.minY + 12, width: w - 64, height: 32)
        field.fontSize = 18
        field.draw(into: layer, frame: fRect, focused: true)
        layer.addControl(HitTarget(frame: fRect, kind: .textField(id: "panel.search"), cursor: .iBeam),
                         id: "panel.search", role: .textField, label: "Search tabs, history, commands or the web", value: field.text, action: action)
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
                    let sw = DesktopLayer.measureText(sc, role: .regular, size: 12).width
                    layer.drawText(sc, at: CGPoint(x: row.maxX - sw - 12, y: row.minY + 13), role: .regular, size: 12, color: .secondary)
                }
                let id = state.paletteRow(entry)
                layer.addControl(HitTarget(frame: row, kind: .button(id: id), cursor: .pointingHand), id: id,
                                 role: .button, label: entry.title, value: entry.detail, action: action)
            }
            y += 43
        }
    }

    // MARK: Recall Panel

    private static func renderRecall(into layer: DesktopLayer, size: CGSize, state: PanelState,
                                     field: MetalTextField, hoveredID: String?, action: @escaping DesktopLayer.ControlAction) {
        let w = min(780, size.width - 48)
        let h = min(size.height - 96, 540)
        let rect = CGRect(x: (size.width - w) * 0.5, y: 72, width: w, height: h)
        drawPanelSurface(into: layer, rect: rect)

        layer.drawIcon("clock.arrow.circlepath", in: CGRect(x: rect.minX + 18, y: rect.minY + 19, width: 18, height: 18), color: .garnet)
        let fRect = CGRect(x: rect.minX + 46, y: rect.minY + 12, width: w - 165, height: 32)
        field.fontSize = 18
        field.draw(into: layer, frame: fRect, focused: true)
        layer.addControl(HitTarget(frame: fRect, kind: .textField(id: "panel.search"), cursor: .iBeam),
                         id: "panel.search", role: .textField, label: "Search Recall", value: field.text, action: action)

        let modeText = state.recallShowsSaved ? "History" : "Saved Pages"
        let modeRect = CGRect(x: rect.maxX - 104, y: rect.minY + 14, width: 88, height: 28)
        layer.drawText(modeText, at: CGPoint(x: modeRect.midX, y: modeRect.minY + 6), role: .medium, size: 12, color: .bone, centered: true)
        layer.addControl(HitTarget(frame: modeRect, kind: .button(id: "recall.toggleSaved"), cursor: .pointingHand),
                         id: "recall.toggleSaved", role: .button, label: modeText, action: action)
        layer.fillRect(CGRect(x: rect.minX, y: rect.minY + 56, width: w, height: 1), color: .divider)

        let listTop = rect.minY + 64
        let listBottom = rect.maxY - 8
        var y = listTop - state.recallScrollY
        let query = field.text.trimmingCharacters(in: .whitespacesAndNewlines)

        let empty = !query.isEmpty ? state.recallResults.isEmpty
            : state.recallShowsSaved ? state.recallSaved.isEmpty : state.recallDays.isEmpty
        if state.recallStatus != nil || empty {
            let status = state.recallStatus ?? (!query.isEmpty ? "Nothing matches"
                : state.recallShowsSaved ? "No saved pages" : "Your history starts here")
            let frame = CGRect(x: rect.minX + 18, y: listTop + 34, width: rect.width - 36, height: 22)
            layer.drawText(status, at: CGPoint(x: frame.midX, y: frame.minY), role: .semibold, size: 14,
                           color: .white, maxWidth: frame.width, centered: true)
            layer.a11yNodes.append(A11yNode(id: "recall.status", role: .staticText, label: status, frame: frame))
            return
        }
        if !query.isEmpty {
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
                    let id = state.recallRow(idx)
                    layer.addControl(HitTarget(frame: row, kind: .button(id: id), cursor: .pointingHand), id: id,
                                     role: .button, label: res.title.isEmpty ? res.url.absoluteString : res.title, action: action)
                }
                y += rowH + 2
            }
        } else if state.recallShowsSaved {
            for (idx, item) in state.recallSaved.enumerated() {
                let row = CGRect(x: rect.minX + 8, y: y, width: w - 16, height: 42)
                if row.minY >= listTop - 2 && row.maxY <= listBottom {
                    if idx == state.recallSelection { layer.fillRect(row, color: .raised, radius: 8) }
                    layer.drawText(item.title, at: CGPoint(x: row.minX + 10, y: row.minY + 5), role: .regular, size: 14, color: .white, maxWidth: row.width - 20)
                    layer.drawText(item.url.host ?? "", at: CGPoint(x: row.minX + 10, y: row.minY + 23), role: .regular, size: 11, color: .secondary, maxWidth: row.width - 20)
                    let id = state.recallRow(idx)
                    layer.addControl(HitTarget(frame: row, kind: .button(id: id), cursor: .pointingHand), id: id,
                                     role: .button, label: item.title.isEmpty ? item.url.absoluteString : item.title, action: action)
                }
                y += 44
            }
        } else {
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
                        let id = state.recallRow(flatIndex)
                        layer.addControl(HitTarget(frame: row, kind: .button(id: id), cursor: .pointingHand), id: id,
                                         role: .button, label: entry.title.isEmpty ? entry.url.absoluteString : entry.title, action: action)
                    }
                    flatIndex += 1
                    y += 43
                }
            }
        }
    }

    // Keep hit targets and accessibility rows inside the visible list,
    // including at the smallest window height. Both wheel and buttons
    // advance the same scroll position.
    private static func page(_ count: Int, capacity: Int, stride: Int, state: PanelState, in layer: DesktopLayer,
                             x: CGFloat, y: CGFloat, hover: String?, profiles: Bool = false,
                             action: @escaping DesktopLayer.ControlAction) -> Range<Int> {
        let maxStart = max(0, count - capacity)
        let offset = profiles ? state.profileOffset : Int(state.panelScrollY) / stride
        let first = min(max(0, offset), maxStart)
        let end = min(count, first + capacity)
        if profiles { state.profileOffset = first }
        else { state.panelScrollY = min(state.panelScrollY, CGFloat(maxStart * stride)) }
        if count > capacity {
            let prefix = profiles ? "profiles.offset." : "list.offset."
            let name = profiles ? "profiles" : "rows"
            layer.drawText("\(first + 1)–\(end) of \(count)", at: CGPoint(x: x - 59, y: y + 8),
                           size: 12, color: .secondary, maxWidth: 112, centered: true)
            if first > 0 {
                tool(prefix + String(max(0, first - capacity) * stride), "chevron.up", "Previous \(name)",
                     in: layer, x: x, y: y, hover: hover, action: action)
            }
            if end < count {
                tool(prefix + String(min(maxStart, end) * stride), "chevron.down", "Next \(name)",
                     in: layer, x: x + 32, y: y, hover: hover, action: action)
            }
        }
        return first..<end
    }

    // MARK: Downloads Panel

    private static func renderDownloads(into layer: DesktopLayer, size: CGSize, browser: Browser,
                                        state: PanelState, hoveredID: String?, action: @escaping DesktopLayer.ControlAction) {
        let w = min(560, size.width - 48)
        let items = browser.profileDownloads
        let capacity = max(1, min(7, Int((size.height - 205) / 58)))
        let h: CGFloat = items.isEmpty ? 171 : 109 + CGFloat(min(capacity, items.count)) * 58
        let rect = CGRect(x: (size.width - w) * 0.5, y: 72, width: w, height: h)
        drawPanelSurface(into: layer, rect: rect)
        drawPanelTitle(into: layer, rect: rect, title: "Downloads", hoveredID: hoveredID, action: action)

        if items.isEmpty {
            layer.a11yNodes.append(A11yNode(id: "dl.empty", role: .staticText, label: "Nothing downloaded yet",
                                           frame: CGRect(x: rect.minX, y: rect.minY + 86, width: w, height: 44)))
            layer.drawText("Nothing downloaded yet", at: CGPoint(x: rect.midX, y: rect.minY + 86), role: .semibold, size: 14, color: .white, centered: true)
            layer.drawText("Files you save go to \(browser.downloads.folder.lastPathComponent).",
                           at: CGPoint(x: rect.midX, y: rect.minY + 110), role: .regular, size: 13, color: .secondary, centered: true)
            return
        }

        let visible = page(items.count, capacity: capacity, stride: 58, state: state, in: layer,
                           x: rect.maxX - 120, y: rect.minY + 10, hover: hoveredID, action: action)
        var y = rect.minY + 58
        for item in items[visible] {
            let row = CGRect(x: rect.minX + 12, y: y, width: w - 24, height: 54)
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
            let name = item.record.file.lastPathComponent
            layer.a11yNodes.append(A11yNode(id: "dl.file.\(item.id)", role: .staticText, label: name, value: st, frame: row))
            func button(_ command: String, _ icon: String, _ title: String, offset: CGFloat = 32) {
                tool("dl.\(command).\(item.id)", icon, "\(title) \(name)", in: layer, x: row.maxX - offset,
                     y: row.midY - 15, hover: hoveredID, action: action)
            }
            switch item.record.state {
            case .running: button("cancel", "xmark", "Cancel download of")
            case .finished: button("reveal", "magnifyingglass", "Show in Finder")
            default:
                if item.record.source != nil { button("retry", "arrow.clockwise", "Retry download of", offset: 66) }
                button("remove", "trash", "Remove from downloads")
            }
            y += 58
        }

        layer.fillRect(CGRect(x: rect.minX, y: rect.maxY - 42, width: w, height: 1), color: .divider)
        let clearBtn = CGRect(x: rect.maxX - 96, y: rect.maxY - 34, width: 82, height: 26)
        layer.fillRect(clearBtn, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
        layer.drawText("Clear List", at: CGPoint(x: clearBtn.midX, y: clearBtn.minY + 5), role: .medium, size: 12, color: .bone, centered: true)
        layer.addControl(HitTarget(frame: clearBtn, kind: .button(id: "dl.clear"), cursor: .pointingHand),
                         id: "dl.clear", role: .button, label: "Clear download list", action: action)
    }

    // MARK: Workspaces Panel

    private static func renderWorkspaces(into layer: DesktopLayer, size: CGSize, browser: Browser, state: PanelState,
                                         nameField: MetalTextField, profileField: MetalTextField,
                                         activeFieldID: String?, hoveredID: String?, action: @escaping DesktopLayer.ControlAction) {
        let w = min(560, size.width - 48)
        let profiles = max(1, min(4, browser.profiles.count, Int((size.height - 330) / 48)))
        let fixed = 198 + CGFloat(profiles * 28)
        let slots = min(8, max(1, Int((size.height - 96 - fixed) / 38)))
        let h = fixed + CGFloat(min(slots, browser.workspaces.count) * 38)
        let rect = CGRect(x: (size.width - w) * 0.5, y: 72, width: w, height: h)
        drawPanelSurface(into: layer, rect: rect)
        drawPanelTitle(into: layer, rect: rect, title: "Workspaces", hoveredID: hoveredID, action: action)

        var y = rect.minY + 62
        let visible = page(browser.workspaces.count, capacity: slots, stride: 38, state: state, in: layer,
                           x: rect.maxX - 120, y: rect.minY + 10, hover: hoveredID, action: action)
        for ws in browser.workspaces[visible] {
            let row = CGRect(x: rect.minX + 14, y: y, width: w - 28, height: 36)
            if ws === browser.workspace {
                layer.fillRect(CGRect(x: row.minX, y: row.midY - 10, width: 2.5, height: 20), color: .garnet, radius: 1.25)
            }
            layer.drawText(ws.name, at: CGPoint(x: row.minX + 12, y: row.minY + 9), role: .medium, size: 14, color: .white, maxWidth: 220)
            let detail = "\(ws.tabs.count) \(ws.tabs.count == 1 ? "tab" : "tabs") · \(ws.context.profile.name)"
            layer.a11yNodes.append(A11yNode(id: "ws.name.\(ws.id)", role: .staticText, label: ws.name,
                                           value: detail, frame: row, selected: ws === browser.workspace))
            layer.drawText(detail,
                           at: CGPoint(x: row.minX + 240, y: row.minY + 10), role: .regular, size: 12, color: .secondary, maxWidth: 160)
            if ws !== browser.workspace {
                let openBtn = CGRect(x: row.maxX - 90, y: row.minY + 5, width: 52, height: 26)
                layer.fillRect(openBtn, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
                layer.drawText("Open", at: CGPoint(x: openBtn.midX, y: openBtn.minY + 5), role: .medium, size: 12, color: .white, centered: true)
                let id = "ws.open.\(ws.id)"
                layer.addControl(HitTarget(frame: openBtn, kind: .button(id: id), cursor: .pointingHand), id: id,
                                 role: .button, label: "Open \(ws.name)", value: detail, action: action)
            }
            if browser.workspaces.count > 1 {
                tool("ws.delete.\(ws.id)", "trash", "Delete \(ws.name)", in: layer, x: row.maxX - 32,
                     y: row.minY + 3, hover: hoveredID, action: action)
            }
            y += 38
        }

        let nf = CGRect(x: rect.minX + 18, y: y + 8, width: w - 126, height: 30)
        layer.fillRect(nf, color: .chrome, radius: 6, borderWidth: 1, borderColor: activeFieldID == "panel.search" ? .garnet : .borderSubtle)
        nameField.fontSize = 13
        nameField.draw(into: layer, frame: nf.insetBy(dx: 8, dy: 4), focused: activeFieldID == "panel.search")
        layer.addControl(HitTarget(frame: nf, kind: .textField(id: "panel.search"), cursor: .iBeam),
                         id: "panel.search", role: .textField, label: "Workspace name", value: nameField.text, action: action)

        let createBtn = CGRect(x: nf.maxX + 10, y: nf.minY, width: 80, height: 30)
        layer.fillRect(createBtn, color: .garnet, radius: 6)
        layer.drawText("Create", at: CGPoint(x: createBtn.midX, y: createBtn.minY + 7), role: .medium, size: 13, color: .white, centered: true)
        layer.addControl(HitTarget(frame: createBtn, kind: .button(id: "ws.create"), cursor: .pointingHand),
                         id: "ws.create", role: .button, label: "Create workspace", action: action)
        y += 52

        layer.fillRect(CGRect(x: rect.minX + 14, y: y, width: w - 28, height: 1), color: .divider)
        y += 12
        layer.drawText("Profile for new workspace", at: CGPoint(x: rect.minX + 18, y: y), role: .semibold, size: 12, color: .secondary)
        let profileRows = page(browser.profiles.count, capacity: profiles, stride: 1, state: state, in: layer,
                               x: rect.maxX - 80, y: y - 7, hover: hoveredID, profiles: true, action: action)
        y += 23
        for prof in browser.profiles[profileRows] {
            let selected = prof.id == (state.creationProfile ?? browser.workspace.context.profile.id)
            let row = CGRect(x: rect.minX + 14, y: y, width: w - 28, height: 28)
            let id = "prof.select.\(prof.id)"
            if selected || hoveredID == id { layer.fillRect(row, color: .raised, radius: 5) }
            if selected {
                layer.drawIcon("checkmark", in: CGRect(x: row.minX + 6, y: y + 6, width: 16, height: 16), color: .garnet)
            }
            layer.drawText(prof.name, at: CGPoint(x: row.minX + 30, y: y + 5), size: 13, color: .white, maxWidth: row.width - 38)
            layer.addControl(HitTarget(frame: row, kind: .button(id: id), cursor: .pointingHand), id: id,
                             role: .radioButton, label: "Profile for new workspace, \(prof.name)",
                             selected: selected, action: action)
            y += 28
        }
        let pf = CGRect(x: rect.minX + 18, y: min(rect.maxY - 44, y + 6), width: w - 136, height: 30)
        layer.fillRect(pf, color: .chrome, radius: 6, borderWidth: 1, borderColor: activeFieldID == "panel.aux" ? .garnet : .borderSubtle)
        profileField.fontSize = 13
        profileField.draw(into: layer, frame: pf.insetBy(dx: 8, dy: 4), focused: activeFieldID == "panel.aux")
        layer.addControl(HitTarget(frame: pf, kind: .textField(id: "panel.aux"), cursor: .iBeam),
                         id: "panel.aux", role: .textField, label: "New profile name", value: profileField.text, action: action)
        let addProfBtn = CGRect(x: pf.maxX + 10, y: pf.minY, width: 90, height: 30)
        layer.fillRect(addProfBtn, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
        layer.drawText("Add Profile", at: CGPoint(x: addProfBtn.midX, y: addProfBtn.minY + 7), role: .medium, size: 12, color: .bone, centered: true)
        layer.addControl(HitTarget(frame: addProfBtn, kind: .button(id: "prof.create"), cursor: .pointingHand),
                         id: "prof.create", role: .button, label: "Add profile", action: action)
    }

    // MARK: Research Panel

    private static func renderResearch(into layer: DesktopLayer, size: CGSize, browser: Browser, state: PanelState,
                                       questionField: MetalTextField, fields: MetalTextField, activeFieldID: String?, hoveredID: String?,
                                       action: @escaping DesktopLayer.ControlAction) {
        let w = min(980, size.width - 48)
        let h = min(size.height - 96, 680)
        let rect = CGRect(x: (size.width - w) * 0.5, y: 72, width: w, height: h)
        drawPanelSurface(into: layer, rect: rect)
        drawPanelTitle(into: layer, rect: rect, title: "Ask About Pages", hoveredID: hoveredID, action: action)

        let session = browser.research
        let leftW: CGFloat = min(280, w * 0.32)
        layer.fillRect(CGRect(x: rect.minX + leftW, y: rect.minY + 51, width: 1, height: h - 51), color: .divider)

        // Left column: page checkboxes
        var ly = rect.minY + 64
        layer.drawText("Pages", at: CGPoint(x: rect.minX + 16, y: ly), role: .semibold, size: 14, color: .white)
        ly += 28
        let visibleCount = max(1, Int((rect.maxY - ly - 8) / 38))
        state.panelScrollY = min(state.panelScrollY, CGFloat(max(0, state.researchOffers.count - visibleCount)) * 38)
        for offer in state.researchOffers.dropFirst(Int(state.panelScrollY / 38)).prefix(visibleCount) {
            let checked = session.source(for: offer) != nil
            let row = CGRect(x: rect.minX + 12, y: ly, width: leftW - 24, height: 34)
            let box = CGRect(x: row.minX + 4, y: row.minY + 8, width: 16, height: 16)
            layer.fillRect(box, color: checked ? .garnet : .chrome, radius: 4, borderWidth: 1, borderColor: checked ? .garnet : .borderSubtle)
            if checked { layer.drawIcon("checkmark", in: box.insetBy(dx: 2, dy: 2), color: .white) }
            layer.drawText(offer.title, at: CGPoint(x: box.maxX + 8, y: row.minY + 4), role: .regular, size: 13, color: .white, maxWidth: row.width - 32)
            var detail = offer.url.host() ?? "Local file"
            if case .saved(let date) = offer.kind {
                detail = "Saved \(date.formatted(date: .numeric, time: .shortened)) · \(detail)"
            }
            if offer.isPrivate { detail = "Private · \(detail)" }
            if offer.profile != session.host.profile { detail = "\(offer.profileName) · \(detail)" }
            layer.drawText(detail, at: CGPoint(x: box.maxX + 8, y: row.minY + 20), role: .regular, size: 11, color: .secondary, maxWidth: row.width - 32)
            let id = "research.offer.\(offer.id)"
            if session.phase == .editing && session.answer == nil {
                layer.addControl(HitTarget(frame: row, kind: .button(id: id), cursor: .pointingHand),
                                 id: id, role: .checkBox, label: "\(offer.title), \(detail)", value: checked ? "1" : "0", selected: checked, action: action)
            } else {
                layer.a11yNodes.append(A11yNode(id: id, role: .checkBox, label: "\(offer.title), \(detail)",
                                               value: checked ? "1" : "0", frame: row, selected: checked, enabled: false))
            }
            ly += 38
        }

        let right = CGRect(x: rect.minX + leftW + 18, y: rect.minY + 64, width: w - leftW - 36, height: h - 80)
        let controls = ReviewControls(layer: layer, active: activeFieldID, hovered: hoveredID, action: action)
        questionField.fontSize = 15
        state.research.draw(right, controls: controls, session: session, question: questionField, fields: fields)
    }
}
