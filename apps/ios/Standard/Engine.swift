import IchorCore
import UIKit
import WebKitWeb

typealias MobileContext = WebKitContext
typealias MobilePage = WebKitPage

extension BrowserPanel {
    func saveAction(for page: WebKitPage) -> Row? {
        if page.supportsArticleCapture { return saveArticle }
        guard page.isPDF else { return nil }
        guard page.canDownloadPDF else {
            return Row("page.pdfInfo", "PDF document", subtitle: "This copy is only available while open.", icon: "doc")
        }
        let visit = page.visit
        return command("page.downloadPDF", "Download PDF", "arrow.down.doc") { [weak page] _, tab in
            guard let page, tab.web === page, page.visit == visit else { return }
            page.downloadPDF()
        }
    }
}

extension MobileBrowser: WebKitHost {
    static func makeContext(_ profile: Profile, _ library: Library?, _ permissions: [SiteDecision]) -> WebKitContext {
        WebKitContext(profile: profile, profileFolder: library?.folder(for: profile.id), nativeHistoryGestures: false)
    }

    static func deleteStore(for profile: UUID) async throws {
        try await WebKitContext.deleteWebsiteData(for: profile)
    }

    func pageChanged(_ page: WebKitPage) { if selected.web === page { notifyChange() } }
    func openWindow(from page: WebKitPage) -> WebKitPage? {
        guard selected.web === page, selected.reader == nil, page.isInteractive,
              page.view.window?.windowScene?.activationState == .foregroundActive else { return nil }
        let child = Tab(context: page.context, blankPage: true)
        insert(child)
        return child.web
    }
    func pageWantsToClose(_ page: WebKitPage) {
        if let tab = owner(of: page) { closeTab(tab, remembered: page.url.isWebAddress) }
    }
    func page(_ page: WebKitPage, scrolledTo y: CGFloat) {
        #if targetEnvironment(simulator)
        Performance.recording?.scrolled()
        #endif
        if selected.web === page && selected.reader == nil { didScroll?(y) }
    }
    func page(_ page: WebKitPage, downloaded file: URL) {
        guard !page.context.isPrivate, owner(of: page) != nil else { return }
        downloaded(file, from: page, named: file.lastPathComponent)
    }
    func page(_ page: WebKitPage, downloadFailed problem: String) {
        if workspace.context === page.context, owner(of: page) != nil { message = problem }
        finishedDownload(page)
    }
}

extension BrowserController {
    func setInteraction(on page: WebKitPage, active: Bool) {
        page.isInteractive = active && page.view.superview === body
    }

    func showLive(_ page: WebKitPage) {
        guard page.failure == nil else { return }
        let web = page.view
        if web.superview !== body {
            body.insertSubview(web, at: 0)
            liveView = web
            prioritizePageEdges(over: page.scrollView)
            page.scrollView.contentInsetAdjustmentBehavior = .never
        }
        if page.scrollView.contentInset.bottom != toolbarHeight { page.scrollView.contentInset.bottom = toolbarHeight }
        if web.transform.isIdentity { web.frame = contentFrame }
        web.isHidden = false
        if page.loading && !page.committedVisit { loading.startAnimating() }
    }

    func scrolledDocument(_ y: CGFloat, page: WebKitPage) {}
}
