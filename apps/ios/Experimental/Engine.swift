import BloodletterWeb
import IchorCore
import UIKit

typealias MobileContext = WebContext
typealias MobilePage = WebPage

extension WebPage {
    var supportsArticleCapture: Bool { !loading && failure == nil && extracted != nil }
}

extension BrowserPanel {
    func saveAction(for page: WebPage) -> Row? {
        page.supportsArticleCapture ? saveArticle : nil
    }
}

extension MobileBrowser: PageHost {
    static func makeContext(_ profile: Profile, _ library: Library?, _ permissions: [SiteDecision]) -> WebContext {
        WebContext(profile: profile, library: library, decisions: permissions)
    }

    static func deleteStore(for profile: UUID) async throws {}

    func page(_ page: WebPage, opens url: URL, inBackground: Bool) {
        guard let tab = owner(of: page) else { return }
        newTab(url, after: tab, select: !inBackground && tab === selected)
    }
    func pageWantsToClose(_ page: WebPage) { if let tab = owner(of: page) { closeTab(tab) } }
    func page(_ page: WebPage, startDownload url: URL, transfer: WebDownload?) {
        guard owner(of: page) != nil else { transfer?.cancel(); return }
        let direct = transfer != nil && page.extracted == nil && !page.hasHistory
        let navigation = page.navigationID
        if transfer != nil { pageBecameDownload(page, empty: direct) }
        page.temporaryDownload(url, transfer: transfer, onCancel: { [weak self, weak page] in
            guard direct, let page, page.navigationID == navigation else { return }
            self?.finishedDownload(page)
        }) { [weak self, weak page] result in
            guard let self, let page, owner(of: page) != nil,
                  !direct || page.navigationID == navigation,
                  contexts[page.context.profile.id] === page.context else { return }
            switch result {
            case .success(let payload):
                downloaded(payload.file, from: page, named: payload.name)
            case .failure(let error):
                if workspace.context === page.context { message = error.localizedDescription }
                finishedDownload(page)
            }
        }
    }
    func pagePainted(_ page: WebPage) { notifyChange() }
    func pageNeedsRender(_ page: WebPage) { if selected.web === page { notifyChange() } }
}

extension BrowserController {
    func setInteraction(on page: WebPage, active: Bool) {
        if !active {
            pageDialog?.dismiss(animated: false)
            pageDialog = nil
            for prompt in page.prompts { page.answer(prompt, .cancel) }
        } else if let prompt = page.prompts.first { show(prompt, for: page) }
    }

    func showLive(_ page: WebPage) {
        page.viewportHeight = max(1, contentFrame.height - toolbarHeight)
        let width = contentFrame.width, scale = document.scale, zoom = browser.selected.zoom
        page.setViewport(width: width, scale: scale, zoom: zoom)
        if page.needsLayout {
            Task { [weak self, weak page] in
                guard let self, let page, browser.selected.web === page, page.needsLayout,
                      contentFrame.width == width, document.scale == scale, browser.selected.zoom == zoom else { return }
                try? await page.relayout(width: width, scale: scale, zoom: zoom)
            }
            return
        }
        guard page.failure == nil else { return }
        guard let scene = page.scene, let layout = page.layout, let extracted = page.extracted else {
            if page.loading { loading.startAnimating() }
            return
        }
        let visit = page.visit
        document.openLink = { [weak page] url in
            guard let page, page.visit == visit else { return }
            page.activateLink(url)
        }
        if (document.footer as? FormFooter)?.visit != visit, extracted.controls.contains(where: { $0.visible && $0.tag != "a" }) {
            document.footer = FormFooter(page: page, document: document) { [weak self, weak page] error in
                if let self, let page, browser.selected.web === page { browser.message = error }
            }
        }
        (document.footer as? FormFooter)?.fit(width: width)
        document.isHidden = false
        document.show(scene: scene, session: page.sceneSession, layout: layout, document: extracted.full_document,
                      pieces: page.pieces, pictures: page.pictureTextures, y: page.scrollY)
        document.marked = page.passageHighlight
        document.match = page.findMatches.indices.contains(page.findIndex) ?
            (page.findMatches[page.findIndex].block, page.findMatches[page.findIndex].range) : nil
    }

    func scrolledDocument(_ y: CGFloat, page: WebPage) {
        #if targetEnvironment(simulator)
        Performance.recording?.scrolled()
        #endif
        page.scrollY = y
    }

    private func show(_ prompt: PagePrompt, for page: WebPage) {
        guard presentedViewController == nil, search == nil, view.window?.windowScene?.activationState == .foregroundActive else { return }
        guard case .signIn(let realm, let failed) = prompt.kind else { page.answer(prompt, .cancel); return }
        let title = "Sign in to \(prompt.origin)"
        let note = failed ? "That didn’t work. Try again." : String(realm.prefix(180))
        let dialog = UIAlertController(title: title, message: note, preferredStyle: .alert)
        dialog.addTextField { $0.placeholder = "Username"; $0.autocorrectionType = .no; $0.autocapitalizationType = .none }
        dialog.addTextField { $0.placeholder = "Password"; $0.isSecureTextEntry = true }
        dialog.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak page] _ in page?.answer(prompt, .cancel) })
        dialog.addAction(UIAlertAction(title: "Sign In", style: .default) { [weak self, weak page, weak dialog] _ in
            guard let page, self?.browser.selected.web === page, let fields = dialog?.textFields else {
                page?.answer(prompt, .cancel)
                return
            }
            page.answer(prompt, .credentials(user: fields.first?.text ?? "", password: fields.last?.text ?? ""))
        })
        pageDialog = dialog
        present(dialog, animated: !UIAccessibility.isReduceMotionEnabled)
    }
}
