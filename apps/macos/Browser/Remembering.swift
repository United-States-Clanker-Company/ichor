import AppKit
import BloodletterWeb
import Foundation
import IchorCore
import IchorReader

extension Browser {
    // MARK: Going back

    func recentlyRead(_ count: Int) async -> [HistoryEntry] {
        let context = workspace.context
        let entries = try? await memory(of: context)?.recentlyRead(count)
        return context === workspace.context && !Task.isCancelled ? entries ?? [] : []
    }

    func reopen(_ result: RecallResult, continuing: Bool, inNewTab: Bool = true) {
        panel = nil
        let tab = selected.url == nil || !inNewTab ? selected : newTab()
        tab.visit(result.url)
        if !continuing, let excerpt = result.excerpt {
            tab.protectPassagePosition()
            tab.web?.arrive(at: .passage(excerpt.anchor))
        }
        else if let position = result.position { tab.web?.arrive(at: .position(fraction: position.fraction, anchor: "")) }
        saveLater()
        notifyChange()
    }

    func openSnapshot(_ id: SnapshotID, at passage: String? = nil) async {
        guard !isPrivate, id.value > 0, let url = URL(string: "ichor://saved/\(id.value)") else { return }
        let origin = selected, revision = selected.revision, visit = selected.web?.visit, context = workspace.context
        let history = historyRevision[context.profile.id]
        func current() -> Bool {
            !Task.isCancelled && selected === origin && origin.revision == revision && origin.web?.visit == visit
                && contexts[context.profile.id] === context && historyRevision[context.profile.id] == history
        }
        do {
            let reader = try await savedReader(id, in: context, at: passage)
            guard current() else { reader.close(); return }
            panel = nil
            let tab = selected.url == nil ? selected : newTab()
            tab.visit(url)
            if passage != nil { tab.protectPassagePosition() }
            tab.reader = reader
            syncAddressFromSelected()
            saveLater()
            notifyChange()
        } catch { if current() { message = error.localizedDescription } }
    }

    private func savedReader(_ id: SnapshotID, in context: WebContext, at passage: String? = nil) async throws -> ReaderPage {
        guard !isPrivate, let memory = await memory(of: context) else { throw Message("Saved pages are unavailable.") }
        let reader = try await ReaderPage.saved(id, in: memory)
        if let passage { reader.target = passage }
        else if let source = URL(string: reader.document.source), let position = try? await memory.readingPosition(for: source) {
            reader.position = position
        }
        reader.onChange = { [weak self] in self?.notifyChange() }
        return reader
    }

    func restoreSnapshot(_ id: SnapshotID, in tab: Tab, revision: UUID) async {
        func current() -> Bool {
            !Task.isCancelled && tab.revision == revision && tab.url?.snapshotID == id &&
                self.tab(tab.id) === tab && tab.reader == nil
        }
        guard current() else { return }
        do {
            let reader = try await savedReader(id, in: tab.context)
            guard current() else { reader.close(); return }
            tab.reader = reader
            if tab === selected { syncAddressFromSelected() }
        } catch {
            guard current() else { return }
            tab.failDocument(error.localizedDescription, at: revision)
        }
        notifyChange()
    }

    // MARK: Reader and snapshots

    func toggleReader() async {
        let tab = selected
        if tab.reader != nil { return leaveReader(tab) }
        await openReader(in: tab)
    }

    func openReader(in tab: Tab, at position: ReadingPosition? = nil) async {
        guard let page = tab.web else { return }
        let visit = page.visit, navigation = page.navigationID
        func current() -> Bool {
            !Task.isCancelled && (position != nil || selected === tab) && tab.reader == nil
                && page.visit == visit && page.navigationID == navigation && tab.web === page
        }
        do {
            let reader = try await ReaderPage.reading(page, requireArticle: false)
            guard current() else { reader.close(); return }
            if let position { reader.position = position }
            reader.onChange = { [weak self] in self?.notifyChange() }
            tab.reader = reader
            saveLater()
            notifyChange()
        } catch is CancellationError {
            return
        } catch {
            guard current() else { return }
            if position != nil {
                tab.cancelReaderRestore(on: page)
                saveLater()
            }
            if tab === selected { message = error.localizedDescription }
        }
    }

    func leaveReader(_ tab: Tab) {
        guard let reader = tab.reader else { return }
        if case .saved = reader.origin, tab.url?.snapshotID != nil {
            guard let source = URL(string: reader.document.source), source.isWebAddress else {
                message = "This copy has no live web address."
                return
            }
            let wasPassage = tab.isPassage
            tab.visit(source)
            if wasPassage { tab.protectPassagePosition() }
            if tab === selected { syncAddressFromSelected() }
        } else if tab.web != nil {
            tab.back()
        } else {
            tab.reader = nil
        }
        saveLater()
        if let passage = reader.position.passage, let text = reader.document.passages.first(where: { $0.id == passage })?.text {
            tab.web?.arrive(at: .position(fraction: reader.position.fraction, anchor: text))
        }
        notifyChange()
    }

    func saveSnapshot() async {
        let tab = selected
        guard let page = tab.web else { return }
        let visit = page.visit, profile = page.context.profile.id
        let revision = historyRevision[profile]
        func current() -> Bool {
            !Task.isCancelled && contexts[profile] === page.context && historyRevision[profile] == revision
                && selected === tab && tab.web === page && page.visit == visit
        }
        guard let memory = await memory(of: page.context), current() else { return }
        do {
            try await ReaderPage.save(page, to: memory)
            if current() { notice = "Saved for offline reading" }
        } catch { if current() { message = error.localizedDescription } }
    }

    func exportReader() async {
        guard let reader = selected.reader, let window = NSApp.keyWindow else { return }
        do {
            let data = try await reader.exportPDF()
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = DownloadName.safe(PageDocument.keptTitle(reader.document.title)) + ".pdf"
            if await panel.beginSheetModal(for: window) == .OK, let url = panel.url { try data.write(to: url, options: .atomic) }
        } catch { message = error.localizedDescription }
    }
}
