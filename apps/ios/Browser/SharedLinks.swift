import IchorCore
import UIKit

extension BrowserController {
    func checkInbox(from panel: BrowserPanel? = nil) {
        guard !browser.isPrivate else { return }
        inboxRead?.cancel()
        inboxRead = Task { [weak self, weak panel] in
            let links: [ShareInbox.Link]
            do {
                links = try await ShareInbox.shared.pending()
            } catch {
                guard !Task.isCancelled, let panel, panel.route == .actions else { return }
                let alert = UIAlertController(title: "Shared links unavailable", message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                panel.present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
                return
            }
            guard let self, !Task.isCancelled, !browser.isPrivate else { return }
            sharedLinks = links
            seenLinks.formIntersection(links.map(\.id))
            if let panel, panel === presentedViewController, panel.route == .actions {
                panel.push(.inbox)
            } else { scheduleUpdate() }
        }
    }

    // Returning to an editor or sheet must not dismiss an incoming link.
    // Acknowledge only the choices the user actually sees.
    func offerSharedLinks() {
        guard !browser.isPrivate, canPrompt,
              sharedLinks.contains(where: { !seenLinks.contains($0.id) }) else { return }
        showPanel(sharedLinks.count == 1 ? .destination(sharedLinks[0]) : .inbox)
    }

    func removeLink(_ link: ShareInbox.Link) async {
        do {
            try await ShareInbox.shared.remove(link)
            sharedLinks.removeAll { $0.id == link.id }
            seenLinks.remove(link.id)
        } catch { regular.message = "Couldn’t remove the shared link. \(error.localizedDescription)" }
    }
}

extension BrowserPanel {
    func inboxRows() -> [Row] {
        host.seenLinks.formUnion(host.sharedLinks.map(\.id))
        if host.sharedLinks.isEmpty { return [Row("inbox.empty", "No shared links", icon: "tray")] }
        return host.sharedLinks.map { link in
            if browser.isImporting(link) {
                return Row("inbox.saving", link.url.host ?? "Link", subtitle: "Saving offline…", icon: "clock")
            }
            var row = Row("inbox.link", link.url.host ?? "Link", subtitle: link.url.absoluteString, site: link.url, disclosure: true) { [weak self] in
                self?.push(.destination(link))
            }
            row.remove = { [weak self] in
                guard let self, !browser.isImporting(link) else { return }
                Task { await host.removeLink(link); reload() }
            }
            return row
        }
    }

    func destinationRows(_ link: ShareInbox.Link) -> [Row] {
        guard !browser.isPrivate else { return [] }
        guard host.sharedLinks.contains(link) else { return [Row("inbox.empty", "This link is no longer pending", icon: "tray")] }
        host.seenLinks.insert(link.id)
        if browser.isImporting(link) { return [Row("inbox.saving", "Saving offline…", icon: "clock")] }
        var rows = [
            Row("inbox.url", link.url.host ?? "Link", subtitle: "Show full address", site: link.url, disclosure: true) { [weak self] in
                self?.push(.address(link))
            },
            Row("inbox.workspaces", "Open and save offline in", header: true)
        ]
        for space in browser.workspaces {
            rows.append(Row("inbox.save", space.name, subtitle: space.context.profile.name, icon: "square.stack",
                            label: "Open and save offline in \(space.name), \(space.context.profile.name)") { [weak self] in
                guard let self else { return }
                finish { [host, browser] in
                    guard host.browser === browser, !browser.isPrivate, host.sharedLinks.contains(link),
                          browser.workspaces.contains(where: { $0 === space }) else { return }
                    browser.importLink(link, in: space)
                }
            })
        }
        rows.append(Row("inbox.discard", "Discard link", icon: "trash") { [weak self] in
            guard let self, !browser.isImporting(link) else { return }
            Task { await host.removeLink(link); back() }
        })
        return rows
    }
}
