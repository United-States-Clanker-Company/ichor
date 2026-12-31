import IchorCore
import UIKit

extension BrowserPanel {
    /// Results belong to the route and profile that requested them.
    func readRows(_ makeRows: @escaping (BrowserPanel, Recall) async throws -> [Row]) -> [Row] {
        let context = browser.workspace.context, requested = route
        loading = Task { [weak self, browser] in
            do {
                guard let recall = await browser.memory(of: context) else { throw Message("Recall is not available.") }
                guard let self, !Task.isCancelled, requested == route, self.browser === browser,
                      browser.workspace.context === context else { return }
                let rows = try await makeRows(self, recall)
                guard !Task.isCancelled, requested == route, self.browser === browser,
                      browser.workspace.context === context else { return }
                list.display(rows)
            } catch {
                guard let self, !Task.isCancelled, requested == route, self.browser === browser,
                      browser.workspace.context === context else { return }
                list.display([Row("panel.failure", error.localizedDescription, icon: "exclamationmark.circle")])
            }
        }
        return [Row("panel.loading", "Loading…", icon: "clock")]
    }

    func changeMemory(_ change: @escaping (MobileBrowser, MobileContext, Recall) async throws -> Void) {
        let context = browser.workspace.context
        Task { [weak self, weak host, browser] in
            guard let memory = await browser.memory(of: context) else { return }
            do { try await change(browser, context, memory) }
            catch { browser.message = error.localizedDescription }
            guard let host, browser === host.browser, browser.workspace.context === context else { return }
            host.refreshRecent()
            self?.reload()
        }
    }

    func savedRows() -> [Row] {
        readRows { panel, recall in
            let pages = try await recall.snapshots(limit: 2_000)
            if pages.isEmpty {
                return [Row("saved.empty", "No saved pages", subtitle: "Choose Save offline from a page’s actions.", icon: "bookmark")]
            }
            var rows: [Row] = []
            for pinned in [true, false] {
                let items = pages.filter { $0.isPinned == pinned }
                if items.isEmpty { continue }
                rows.append(Row("saved.section", pinned ? "Saved offline" : "Recent copies", header: true))
                for copy in items {
                    let subtitle = (copy.url.host ?? "") + " · " + copy.captured.formatted(.relative(presentation: .named))
                    var row = Row("saved.page", copy.title, subtitle: subtitle, site: copy.url) { [weak panel] in
                        guard let panel else { return }
                        panel.browser.openSnapshot(copy.id)
                        panel.finish()
                    }
                    row.remove = { [weak panel] in
                        panel?.confirm("Delete this copy?", action: "Delete", detail: copy.title) { [weak panel] in
                            panel?.changeMemory { browser, context, _ in
                                try await browser.deleteSavedCopy(copy.id, from: context)
                            }
                        }
                    }
                    row.menu = { [weak panel] in
                        UIMenu(children: [
                            UIAction(title: "Open live page", image: UIImage(systemName: "globe")) { [weak panel] _ in
                                panel?.browser.navigate(copy.url)
                                panel?.finish()
                            },
                            UIAction(title: pinned ? "Remove pin" : "Keep offline", image: UIImage(systemName: pinned ? "pin.slash" : "pin")) { [weak panel] _ in
                                panel?.changeMemory { _, _, recall in try await recall.pinSnapshot(copy.id, !pinned) }
                            }
                        ])
                    }
                    rows.append(row)
                }
            }
            return rows
        }
    }

    func historyRows() -> [Row] {
        readRows { panel, recall in
            let page = try await recall.history()
            return panel.visits(page.days, next: page.next)
        }
    }

    private func visits(_ history: [HistoryDay], next cursor: HistoryPage.Cursor?) -> [Row] {
        let context = browser.workspace.context
        if history.isEmpty { return [Row("history.empty", "No history in this profile", icon: "clock")] }
        var rows: [Row] = []
        var previous: Date?
        for day in history {
            if day.id != previous {
                rows.append(Row("history.day", day.id.formatted(date: .long, time: .omitted), header: true))
                previous = day.id
            }
            for item in day.entries {
                let subtitle = item.site + " · " + item.date.formatted(date: .omitted, time: .shortened)
                var row = Row("history.visit", item.title, subtitle: subtitle, site: item.url) { [weak self] in
                    guard let self, browser.workspace.context === context else { return }
                    browser.resume(item.url)
                    finish()
                }
                row.deleteTitle = "Forget"
                row.remove = { [weak self] in self?.forget(.page(item.url), title: "Forget this page?", detail: item.title) }
                row.menu = { [weak self] in
                    UIMenu(children: [
                        UIAction(title: "Forget page", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                            self?.forget(.page(item.url), title: "Forget this page?", detail: item.title)
                        },
                        UIAction(title: "Forget site", image: UIImage(systemName: "minus.circle"), attributes: .destructive) { [weak self] _ in
                            self?.forget(.site(item.site), title: "Forget \(item.site)?")
                        },
                        UIAction(title: "Exclude site from Recall", image: UIImage(systemName: "eye.slash")) { [weak self] _ in
                            self?.exclude(item.site)
                        }
                    ])
                }
                rows.append(row)
            }
        }
        if let cursor {
            rows.append(Row("history.more", "Earlier visits", icon: "clock.arrow.circlepath", accent: true) { [weak self] in
                guard let self, route == .history, browser.workspace.context === context else { return }
                loading?.cancel()
                loading = Task { [weak self, browser] in
                    guard let page = try? await browser.memory(of: context)?.history(after: cursor),
                          let self, !Task.isCancelled, route == .history, self.browser === browser,
                          browser.workspace.context === context else { return }
                    list.display(visits(history + page.days, next: page.next))
                }
            })
        }
        return rows
    }

    func downloadRows() -> [Row] {
        guard let folder = browser.downloadFolder(for: browser.workspace.context) else { return [] }
        loading = Task { [weak self] in
            do {
                let files = try await DownloadedFile.list(in: folder)
                guard let self, !Task.isCancelled else { return }
                if files.isEmpty { list.display([Row("downloads.empty", "No downloads", icon: "arrow.down.circle")]); return }
                list.display(files.map { file in
                    let size = ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file)
                    let subtitle = size + " · " + file.date.formatted(.relative(presentation: .named))
                    var row = Row("download.file", file.url.lastPathComponent, subtitle: subtitle, icon: "doc") { [weak self] in
                        guard let self else { return }
                        finish { [host] in host.share(file.url) }
                    }
                    row.remove = { [weak self] in
                        self?.confirm("Delete download?", action: "Delete", detail: file.url.lastPathComponent) { [weak self] in
                            do { try FileManager.default.removeItem(at: file.url); self?.reload() }
                            catch { self?.browser.message = error.localizedDescription }
                        }
                    }
                    return row
                })
            } catch {
                if !Task.isCancelled { self?.list.display([Row("download.failure", error.localizedDescription)]) }
            }
        }
        return []
    }
}

/// Download files are the inventory. Their container path can change after
/// an update. Keeping a second copy of source URLs would outlive Recall.
private struct DownloadedFile: Sendable {
    let url: URL
    let date: Date
    let bytes: Int

    nonisolated static func list(in folder: URL) async throws -> [Self] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
        return files.compactMap { file -> Self? in
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true, values.isSymbolicLink == false else { return nil }
            return Self(url: file, date: values.contentModificationDate ?? .distantPast, bytes: values.fileSize ?? 0)
        }.sorted { $0.date > $1.date }
    }
}
