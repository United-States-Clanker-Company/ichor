#if os(iOS)
import IchorCore
import IchorReader
import WebKit

extension WebKitPage {
    private func script(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        guard !isClosed, failure == nil, !loading else { throw CancellationError() }
        let visit = self.visit, navigation = navigationID
        try Task.checkCancellation()
        let response = try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: PageScript.world)
        try Task.checkCancellation()
        guard !isClosed, !loading, failure == nil, visit == self.visit, navigation == navigationID else { throw CancellationError() }
        return response
    }

    public func capture() async throws -> PageCapture {
        let visit = self.visit, navigation = navigationID, source = url
        guard source.isWebAddress, let result = try await script(PageScript.capture) as? [String: Any] else {
            throw Message("This page has no document to read.")
        }
        guard result["tooLarge"] == nil else { throw Message("This page is too large to read as a document.") }
        guard let html = result["html"] as? String, let sensitive = result["sensitive"] as? Bool,
              let address = result["address"] as? String, URL(string: address) == source else { throw CancellationError() }
        let capture = try await Self.extract(html, source: source, sensitive: sensitive)
        try Task.checkCancellation()
        guard !isClosed, visit == self.visit, navigation == navigationID, source == url else { throw CancellationError() }
        return capture
    }

    nonisolated private static func extract(_ html: String, source: URL, sensitive: Bool) async throws -> PageCapture {
        let page = try await DocumentRenderer.extractHTML(Data(html.utf8), baseURL: source)
        return try await PageCapture(page, at: source, sensitive: sensitive)
    }

    var scrollRange: CGFloat {
        let inset = scrollView.adjustedContentInset
        guard scrollView.bounds.height > 0 else { return 0 }
        return max(0, scrollView.contentSize.height - scrollView.bounds.height + inset.top + inset.bottom)
    }

    var readingFraction: Double {
        let height = scrollRange
        return height > 0 ? min(1, max(0, (scrollView.contentOffset.y + scrollView.adjustedContentInset.top) / height)) : 0
    }

    public func position() async -> (fraction: Double, anchor: String) {
        // The first restored DOM frame can precede the corresponding native
        // scroll offset. Sample after the web process has resolved the anchor.
        let visit = self.visit, navigation = navigationID
        let before = lastPosition?.fraction ?? 0
        let anchor = try? await script(PageScript.anchor) as? String
        guard !isClosed, self.visit == visit, navigationID == navigation else { return (before, "") }
        return (lastPosition?.fraction ?? before, anchor ?? "")
    }

    func setReadingFraction(_ fraction: Double) {
        guard !isClosed, fraction.isFinite else { return }
        let y = min(1, max(0, fraction)) * scrollRange - scrollView.adjustedContentInset.top
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: false)
    }

    private func search(_ text: String, step: Int, passage: Bool, marked: Bool) async -> PageFindResult? {
        let arguments: [String: Any] = ["words": text, "step": step.signum(), "passage": passage, "marked": marked]
        guard let reply = try? await script(PageScript.search, arguments) as? [String: Any],
              let count = reply["count"] as? Int, let current = reply["current"] as? Int else { return nil }
        if count > 0 { readingPosition = nil }
        return PageFindResult(count: count, current: current, capped: reply["capped"] as? Bool ?? false)
    }

    @discardableResult public func reveal(_ text: String, marked: Bool = true) async -> Bool {
        guard !text.isEmpty else { return false }
        return await search(text, step: 0, passage: true, marked: marked)?.found == true
    }

    public func find(_ text: String, step: Int = 0) async {
        guard !isClosed, !loading, failure == nil else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return await endFind() }
        findRevision += 1
        let request = findRevision, visit = self.visit
        var result = await search(text, step: step, passage: false, marked: true)
        guard !isClosed, self.visit == visit, request == findRevision, !Task.isCancelled else { return }
        if result == nil {
            // The system PDF viewer exposes presence, but no total match count.
            let configuration = WKFindConfiguration()
            configuration.backwards = step < 0
            let found = try? await webView.find(text, configuration: configuration)
            result = PageFindResult(count: nil, current: found?.matchFound == true ? 1 : 0)
        }
        guard !isClosed, self.visit == visit, request == findRevision, !Task.isCancelled else { return }
        finder = result
        context.host?.pageChanged(self)
    }

    public func endFind() async {
        findRevision += 1
        finder = nil
        _ = try? await script(PageScript.endFind)
        if !isClosed { context.host?.pageChanged(self) }
    }
}
#endif
