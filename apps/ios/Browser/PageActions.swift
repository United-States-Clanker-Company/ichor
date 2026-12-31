import IchorCore
import IchorReader
import LinkPresentation
import UIKit
import UniformTypeIdentifiers

/// A raw URL lets the share sheet fetch a second copy and site icons before
/// the user chooses an activity. Provide a local preview without disclosing
/// a page title that may contain private account information.
private final class SharedLink: NSObject, UIActivityItemSource {
    let url: URL

    init(_ url: URL) { self.url = url }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any { url }

    func activityViewController(_ activityViewController: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? { url }

    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let preview = LPLinkMetadata()
        preview.originalURL = url
        preview.url = url
        preview.title = url.host
        return preview
    }
}

extension BrowserPanel {
    func link(_ id: String, _ title: String, _ symbol: String, to destination: Route, detail: String? = nil) -> Row {
        Row(id, title, icon: symbol, detail: detail, disclosure: true) { [weak self] in self?.push(destination) }
    }

    func command(_ id: String, _ title: String, _ symbol: String,
                 run: @escaping (BrowserController, Tab) -> Void) -> Row {
        let tab = browser.selected
        return Row(id, title, icon: symbol) { [weak self, weak tab] in
            guard let self, let tab else { return }
            finish { [host] in
                guard host.browser.selected === tab else { return }
                run(host, tab)
            }
        }
    }

    func actionRows() -> [Row] {
        let tab = browser.selected
        var rows: [Row] = []
        if let page = tab.web, tab.reader == nil, !tab.isDownloadOnly {
            if page.loading {
                rows.append(command("page.stop", "Stop loading", "xmark") { host, tab in host.browser.stopLoading(tab) })
            } else {
                rows.append(command("page.reload", "Reload", "arrow.clockwise") { host, _ in host.navigate { $0.reload() } })
            }
        }
        if tab.canGoForward {
            rows.append(command("page.forward", "Forward", "chevron.right") { host, _ in host.navigate { $0.forward() } })
        }
        if !tab.isDownloadOnly, tab.web != nil || tab.reader != nil {
            if tab.reader != nil { rows.append(link("page.typography", "Reader settings", "textformat.size", to: .reading)) }
            if browser.canFind {
                rows.append(command("page.find", "Find on page", "magnifyingglass") { host, _ in host.showFind() })
            }
            rows += shareRows()
        }
        if !browser.isPrivate {
            rows += [
                link("actions.saved", "Saved pages", "bookmark", to: .saved),
                link("actions.history", "History", "clock", to: .history),
                link("actions.downloads", "Downloads", "arrow.down.circle", to: .downloads)
            ]
            rows.append(Row("actions.inbox", "Shared links", icon: "tray",
                            detail: host.sharedLinks.isEmpty ? nil : "\(host.sharedLinks.count)", disclosure: true) { [weak self] in
                guard let self else { return }
                host.checkInbox(from: self)
            })
        }
        rows += [
            command("actions.new", "New tab", "plus") { host, _ in host.browser.newTab(); host.enterAddress() },
            link("actions.workspaces", "Workspaces", "square.stack", to: .workspaces, detail: browser.workspace.name)
        ]
        if !host.regular.isPrivate {
            rows.append(command("actions.private", browser.isPrivate ? "Leave private browsing" : "Private browsing", "eyeglasses") {
                host, _ in host.switchPrivacy()
            })
        }
        rows.append(link("actions.settings", "Settings", "gearshape", to: .settings))
        return rows
    }

    var saveArticle: Row {
        command("page.save", "Save offline", "bookmark") { host, tab in host.browser.saveOffline(tab) }
    }

    private func shareRows() -> [Row] {
        let tab = browser.selected
        var rows: [Row] = []
        if !browser.isPrivate, let page = tab.web, !page.loading, page.failure == nil, let action = saveAction(for: page) {
            rows.append(action)
        }
        if let link = tab.publicAddress {
            rows.append(command("page.share", "Share link", "square.and.arrow.up") { host, tab in
                if tab.publicAddress == link { host.share(SharedLink(link)) }
            })
        }
        if tab.reader != nil {
            rows.append(command("page.pdf", "Export PDF", "doc") { host, _ in host.exportDocument() })
        }
        return rows
    }

    func readerRows() -> [Row] {
        let tab = browser.selected
        var rows = [
            Row("reader.size", "Text size", detail: "\(tab.zoom)%", header: true),
            Row("reader.increase", "Larger text", icon: "plus.magnifyingglass") { [weak self] in self?.resize(10) },
            Row("reader.decrease", "Smaller text", icon: "minus.magnifyingglass") { [weak self] in self?.resize(-10) },
            Row("reader.reset", "Default size", icon: "arrow.counterclockwise") { [weak self] in self?.resize(0) }
        ]
        if tab.web != nil {
            rows.append(command("reader.live", "Leave Reader", "globe") { host, _ in host.browser.toggleReader() })
        } else if tab.publicAddress != nil {
            rows.append(command("reader.live", "Open live page", "globe") { host, _ in host.browser.openLivePage() })
        }
        rows += shareRows()
        return rows
    }

    private func resize(_ delta: Int) {
        host.resizeText(delta)
        reload()
    }
}

extension BrowserController {
    func resizeText(_ delta: Int) {
        let tab = browser.selected
        guard tab.reader != nil else { return }
        tab.zoom = delta == 0 ? 100 : max(80, min(220, tab.zoom + delta))
        browser.saveLater()
        scheduleUpdate()
    }

    func share(_ item: Any, from source: UIView? = nil, rect: CGRect? = nil) {
        guard presentedViewController == nil, view.window?.windowScene?.activationState == .foregroundActive else { return }
        let controller: UIActivityViewController
        if let provider = item as? NSItemProvider {
            let items = UIActivityItemsConfiguration(itemProviders: [provider])
            controller = UIActivityViewController(activityItemsConfiguration: items)
        } else {
            controller = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        }
        let origin = source ?? toolbar
        controller.popoverPresentationController?.sourceView = origin
        controller.popoverPresentationController?.sourceRect = rect ?? origin.bounds
        controller.completionWithItemsHandler = { [weak self, weak controller] _, completed, _, _ in
            let finished = { [weak self] in
                self?.scheduleUpdate()
                if completed { self?.checkInbox() }
            }
            if controller?.transitionCoordinator?.animate(alongsideTransition: nil, completion: { _ in finished() }) != true {
                finished()
            }
        }
        updateInteraction(covered: true)
        present(controller, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    func exportDocument() {
        guard let reader = browser.selected.reader else { return }
        Task {
            do {
                let data = try await reader.exportPDF()
                guard browser.selected.reader === reader, presentedViewController == nil else { return }
                // A share sheet can outlive the app. Give the system the bytes
                // directly so a terminated export leaves no file in our sandbox.
                let provider = NSItemProvider(item: data as NSData, typeIdentifier: UTType.pdf.identifier)
                provider.suggestedName = browser.isPrivate ? "Document.pdf" :
                    DownloadName.safe(String(PageDocument.keptTitle(reader.document.title).prefix(48)) + ".pdf")
                share(provider)
            } catch {
                if browser.selected.reader === reader { browser.message = error.localizedDescription }
            }
        }
    }
}
