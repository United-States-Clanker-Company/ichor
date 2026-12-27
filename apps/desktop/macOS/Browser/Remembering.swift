import Foundation
import WebKit

/// Records what a page was and where the reader got to. All of it happens after the page is on screen.
extension Browser {
    /// The memory of a profile. Private windows have none, so nothing can be recorded by mistake.
    func memory(of context: WebContext) async -> Recall? {
        guard !isPrivate, let library else { return nil }
        let id = context.profile.id
        if let opening = memories[id] { return await opening.value }
        let folder = library.folder(for: id)
        let opening = Task { [weak self] () -> Recall? in
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let memory = try await Recall.open(folder)
                if let damage = memory.damage {
                    self?.message = "The history of \(context.profile.name) was damaged, so it starts again empty. The damaged file is kept until you delete any history."
                        + (damage.lostPolicy ? " Your excluded sites could not be read, so Ichor is not remembering pages until you turn that on again in Settings." : "")
                }
                Task.detached(priority: .background) { [weak memory] in
                    while memory != nil {
                        try? await memory?.prune()
                        try? await Task.sleep(for: .seconds(86400))
                    }
                }
                return memory
            } catch {
                self?.message = "Ichor can’t open the history of \(context.profile.name), so nothing new will be remembered. \(error.localizedDescription)"
                return nil
            }
        }
        memories[id] = opening
        return await opening.value
    }

    /// A new address in a page, whether it loaded or the page changed it with script.
    func began(_ page: WebPage) {
        guard !isPrivate, page.url.isWebAddress else { return }
        let url = page.url, visit = page.visit
        let record = WebPage.Record()
        page.record = record
        Task(priority: .utility) {
            guard let memory = await memory(of: page.context) else { return }
            record.id = try? await memory.recordVisit(url, title: page.title)
            named(page)
            // Let the page settle. Reading it too early would remember a loading screen.
            for wait in [1500, 4000] {
                try? await Task.sleep(for: .milliseconds(wait))
                guard page.visit == visit, page.record === record, page.failure == nil else { return }
                if !page.loading { break }
            }
            await learn(page, record, memory)
        }
    }

    /// Gives the visit its title once both are known, whichever comes last.
    func named(_ page: WebPage) {
        guard let id = page.record?.id, !page.title.isEmpty, !page.loading else { return }
        let title = page.title, context = page.context
        Task(priority: .utility) { try? await memory(of: context)?.updateVisit(id, title: title) }
    }

    private func learn(_ page: WebPage, _ record: WebPage.Record, _ memory: Recall) async {
        guard let id = record.id, await memory.policy.collects, let capture = try? await page.capture(), page.record === record else { return }
        try? await memory.updateVisit(id, title: page.title)
        // A page asking for a password or card is remembered by address only.
        guard !capture.sensitive else { return }
        record.passages = capture.document.passages.map { ($0.id, Self.start(of: $0.text)) }
        _ = try? await memory.index(capture.document, visit: id)
        if await memory.policy.savesSnapshots, capture.readable { _ = try? await memory.saveSnapshot(capture.document) }
    }

    private static func start(of text: String) -> String {
        String(text.replacing(/\s+/, with: " ").prefix(60))
    }

    /// Saves reading time and place when a page is hidden, left, closed or put to rest.
    func paused(_ page: WebPage) {
        guard let record = page.record, let id = record.id, !isPrivate else { return }
        let start = Self.start(of: page.place.anchor)
        let passage = start.count < 12 ? nil : record.passages.first { $0.start.hasPrefix(start) || start.hasPrefix($0.start) && $0.start.count > 20 }?.id
        let position = ReadingPosition(fraction: page.place.fraction, passage: passage)
        let time = record.takeTime()
        let context = page.context
        Task(priority: .utility) { try? await memory(of: context)?.updateVisit(id, dwell: time, position: position) }
    }

    func resumed(_ page: WebPage) { page.record?.resume() }

    // MARK: Going back

    /// The last few different pages, newest first.
    func recentlyRead(_ count: Int) async -> [HistoryEntry] {
        guard let days = try? await memory(of: workspace.context)?.history(limit: 40).days else { return [] }
        var seen = Set<URL>()
        return Array(days.flatMap(\.entries).filter { !$0.title.isEmpty && seen.insert($0.url).inserted }.prefix(count))
    }

    func reopen(_ result: RecallResult, continuing: Bool, inNewTab: Bool = true) {
        panel = nil
        let tab = selected.url == nil || !inNewTab ? selected : newTab()
        tab.visit(result.url)
        if !continuing, let excerpt = result.excerpt { tab.web?.arrive(at: .passage(excerpt.text)) }
        else if let position = result.position { tab.web?.arrive(at: .position(fraction: position.fraction, anchor: "")) }
        saveLater()
    }

    func openSnapshot(_ id: SnapshotID, at passage: String? = nil) async {
        guard let memory = await memory(of: workspace.context) else { return }
        do {
            guard let document = try await memory.snapshot(id), let url = URL(string: document.source) else { throw Message("This saved copy is gone.") }
            let pictures = try await memory.pictures(in: id).compactMap { PictureReader.expand($0.value, id: $0.key) }
            panel = nil
            let tab = selected.url == nil ? selected : newTab()
            tab.visit(url)
            let reader = ReaderPage(document, pictures: pictures.sorted { $0.id < $1.id }, origin: .saved(Date(timeIntervalSince1970: document.captured)))
            reader.target = passage
            tab.reader = reader
        } catch { message = error.localizedDescription }
    }

    // MARK: Reader and snapshots

    func toggleReader() async {
        let tab = selected
        if tab.reader != nil { return leaveReader(tab) }
        guard let page = tab.web else { return }
        let visit = page.visit
        do {
            let capture = try await page.capture()
            let pictures = await pictureReader.read(capture.pictures, from: page)
            guard page.visit == visit, tab.web === page else { return }
            guard !capture.document.passages.isEmpty else { throw Message("This page has no text to read.") }
            tab.reader = ReaderPage(capture.document, pictures: pictures, origin: .live)
        } catch { message = error.localizedDescription }
    }

    func leaveReader(_ tab: Tab) {
        guard let reader = tab.reader else { return }
        tab.reader = nil
        if let passage = reader.position.passage, let text = reader.document.passages.first(where: { $0.id == passage })?.text { tab.web?.arrive(at: .position(fraction: reader.position.fraction, anchor: text)) }
    }

    func saveSnapshot() async {
        guard let page = selected.web, let memory = await memory(of: page.context) else { return }
        do {
            let capture = try await page.capture()
            guard !capture.sensitive else { throw Message("This page asks for a password or card, so Ichor won’t save a copy.") }
            var stored: [Int: Data] = [:]
            for picture in await pictureReader.read(capture.pictures, from: page) { stored[picture.id] = PictureReader.compress(picture) }
            _ = try await memory.saveSnapshot(capture.document, pictures: stored, pinned: true)
            notice = "Saved for offline reading"
        } catch { message = error.localizedDescription }
    }

    func exportReader() async {
        guard let reader = selected.reader, let window = NSApp.keyWindow else { return }
        do {
            let data = try await reader.exportPDF()
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = Downloads.safeName(reader.document.title) + ".pdf"
            if await panel.beginSheetModal(for: window) == .OK, let url = panel.url { try data.write(to: url, options: .atomic) }
        } catch { message = error.localizedDescription }
    }

    // MARK: Forgetting

    /// Deletes from history, search, snapshots, closed tabs, downloads and pictures together.
    func forget(_ scope: RecallScope, in context: WebContext) async {
        do {
            try await memory(of: context)?.forget(scope)
            switch scope {
            case .everything:
                await forgetTraces(of: [], in: context, closedTabs: { _ in true }, downloads: { _ in true }, pictures: { _ in true })
            case .dates(let range):
                await forgetTraces(of: [], in: context, closedTabs: { range.contains($0.closed) || range.contains($0.tab.lastActive) }, downloads: { range.contains($0.started) }, pictures: { range.contains($0.lastActive) })
            case .page(let url):
                await forgetTraces(of: [url.absoluteString], in: context, closedTabs: { $0.tab.history.contains(url) }, downloads: { $0.source == url }, pictures: { $0.url == url })
            case .site(let host):
                let onSite = { (url: URL?) in url?.host.map { $0 == host || $0.hasSuffix("." + host) } ?? false }
                await forgetTraces(of: ["//" + host, "." + host], in: context, closedTabs: { $0.tab.history.contains(where: onSite) }, downloads: { onSite($0.source) }, pictures: { onSite($0.url) })
            }
        } catch { message = error.localizedDescription }
    }

    /// Stops remembering a site and deletes what every store holds about it.
    func exclude(_ site: String, in context: WebContext) async throws {
        guard let memory = await memory(of: context) else { return }
        guard let host = try await memory.exclude(site) else { throw Message("“\(site)” is not a site address.") }
        await forget(.site(host), in: context)
    }
}
