#if os(iOS)
import IchorCore
import WebKit

extension WebKitPage {
    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard !isClosed, let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .cancel }
        if action.navigationType == .backForward, action.targetFrame?.isMainFrame != false,
           !permitsTraversal(to: url) { return .cancel }
        if action.shouldPerformDownload {
            guard action.sourceFrame.isMainFrame else { return .cancel }
            if scheme == "blob" {
                guard let origin = URL(string: String(url.absoluteString.dropFirst(5))),
                      action.sourceFrame.securityOrigin.matches(origin) else { return .cancel }
            } else if !url.isWebAddress { return .cancel }
            return decideDownload(for: action) ? .download : .cancel
        }
        if action.targetFrame?.isMainFrame == false {
            return url.isWebAddress || ["about", "data", "blob"].contains(scheme) ? .allow : .cancel
        }
        if url.isWebAddress {
            if action.targetFrame != nil { noteRequest(action.request, action: action) }
            return .allow
        }
        if url.absoluteString == "about:blank", action.targetFrame == nil || isWindow && self.url == url { return .allow }
        if action.navigationType == .linkActivated, action.sourceFrame.isMainFrame,
           action.sourceFrame.securityOrigin.matches(self.url), ["tel", "sms", "mailto"].contains(scheme) {
            await dialogs.open(url, in: webView, from: action.sourceFrame.securityOrigin)
        }
        return .cancel
    }

    public func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard !isClosed, let url = response.response.url else { return .cancel }
        if response.isForMainFrame && !url.isWebAddress {
            return isWindow && url.absoluteString == "about:blank" && self.url == url ? .allow : .cancel
        }
        let header = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let disposition = header?.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespaces)
        let attached = disposition?.lowercased() == "attachment"
        if response.canShowMIMEType && !attached {
            noteResponse(response)
            return .allow
        }
        return decideDownload(for: response) ? .download : .cancel
    }

    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        downloads.begin(download)
    }

    public func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        downloads.begin(download)
    }
}

/// Let WebKit continue the original authenticated request. Reissuing it with
/// URLSession would drop profile cookies, POST bodies and blob URLs.
@MainActor final class WebDownloads: NSObject, WKDownloadDelegate {
    weak var page: WebKitPage?
    private var destinations: [WKDownload: (target: URL, pdf: Bool)] = [:]
    private var startingPDF = false
    var active: Bool { startingPDF || !destinations.isEmpty }

    func allowDownload() -> Bool {
        guard let page, !page.isClosed, let host = page.context.host else { return false }
        if page.context.isPrivate {
            host.page(page, downloadFailed: "Downloads are unavailable in private browsing.")
            return false
        }
        if destinations.count + (startingPDF ? 1 : 0) >= 4 {
            host.page(page, downloadFailed: "Wait for a download to finish before starting another.")
            return false
        }
        return true
    }

    // This explicit user action starts a new GET in the same website data
    // store. A redirect or login page must not be reported as the saved PDF.
    func startPDF(at url: URL) {
        guard let page, allowDownload() else { return }
        guard !startingPDF, !destinations.values.contains(where: { $0.pdf }) else {
            page.context.host?.page(page, downloadFailed: "A PDF download is already in progress.")
            return
        }
        let visit = page.visit, navigation = page.navigationID
        startingPDF = true
        var request = URLRequest(url: url)
        request.setValue("application/pdf", forHTTPHeaderField: "Accept")
        page.webView.startDownload(using: request) { [weak self, weak page] download in
            guard let self else { download.cancel(nil); return }
            startingPDF = false
            guard let page, page.visit == visit, page.navigationID == navigation, page.url == url, page.canDownloadPDF
            else { download.cancel(nil); return }
            begin(download, pdf: true)
        }
    }

    func begin(_ download: WKDownload, pdf: Bool = false) {
        guard let page, download.webView === page.webView, allowDownload() else { download.cancel(nil); return }
        guard let staging = page.context.staging else { download.cancel(nil); return }
        do {
            let folder = try staging.prepare().appending(component: UUID().uuidString, directoryHint: .isDirectory)
            destinations[download] = (folder, pdf)
            download.delegate = self
        } catch {
            download.cancel(nil)
            page.context.host?.page(page, downloadFailed: error.localizedDescription)
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        guard let (folder, pdf) = destinations[download], folder.hasDirectoryPath else { return completionHandler(nil) }
        let original = download.originalRequest?.url
        let blob = original?.scheme == "blob" && (response.url == nil || response.url == original)
        guard blob || response.url?.isWebAddress == true else {
            fail(download, Message("The download address is not supported."))
            return completionHandler(nil)
        }
        if let http = response as? HTTPURLResponse {
            guard (200..<300).contains(http.statusCode) else {
                fail(download, Message("The download failed (HTTP \(http.statusCode))."))
                return completionHandler(nil)
            }
            if http.statusCode == 206, download.originalRequest?.value(forHTTPHeaderField: "Range") == nil {
                fail(download, Message("The server returned only part of the download."))
                return completionHandler(nil)
            }
        }
        if pdf, response.mimeType?.lowercased() != "application/pdf" || (response as? HTTPURLResponse)?.statusCode != 200 {
            fail(download, Message("The site no longer returned a complete PDF."))
            return completionHandler(nil)
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let name = pdf && !suggestedFilename.lowercased().hasSuffix(".pdf") ? suggestedFilename + ".pdf" : suggestedFilename
            let file = folder.appending(component: DownloadName.safe(name), directoryHint: .notDirectory)
            destinations[download] = (file, pdf)
            completionHandler(file)
        } catch {
            fail(download, error)
            completionHandler(nil)
        }
    }

    func download(_ download: WKDownload, decidedPolicyForHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest) async -> WKDownload.RedirectPolicy {
        guard destinations[download]?.pdf == false, let source = response.url,
              Self.canRedirect(from: source, to: request) else {
            fail(download, Message("The download redirected to an unsafe address."))
            return .cancel
        }
        return .allow
    }

    // CDN redirects are common. Only follow them with a safe request, never
    // forwarding a form body or explicit credentials to another origin.
    static func canRedirect(from source: URL, to request: URLRequest) -> Bool {
        guard source.isWebAddress, let target = request.url, target.isWebAddress else { return false }
        let scheme = source.scheme?.lowercased(), next = target.scheme?.lowercased()
        if scheme == "https" && next != "https" { return false }
        let standard = scheme == "https" ? 443 : 80
        if scheme == next, source.host?.lowercased() == target.host?.lowercased(),
           (source.port ?? standard) == (target.port ?? standard) { return true }
        guard let method = request.httpMethod, ["GET", "HEAD"].contains(method.uppercased()),
              request.httpBody == nil, request.httpBodyStream == nil else { return false }
        return ["Authorization", "Proxy-Authorization", "Cookie"].allSatisfy {
            request.value(forHTTPHeaderField: $0) == nil
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let file = destinations.removeValue(forKey: download)?.target else { return }
        guard let page, !page.isClosed, let host = page.context.host, !file.hasDirectoryPath else {
            remove(file)
            return
        }
        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        if values?.isRegularFile == true, values?.isSymbolicLink == false {
            host.page(page, downloaded: file)
        } else {
            host.page(page, downloadFailed: "The download did not produce a file.")
        }
        remove(file)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        fail(download, error)
    }

    private func fail(_ download: WKDownload, _ error: Error) {
        guard let url = destinations.removeValue(forKey: download)?.target else { return }
        remove(url)
        if let page, !page.isClosed { page.context.host?.page(page, downloadFailed: error.localizedDescription) }
    }

    private func remove(_ url: URL) {
        // Before a destination is accepted the directory hasn't been created.
        guard !url.hasDirectoryPath else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func cancelAll() {
        startingPDF = false
        for (download, destination) in destinations {
            download.delegate = nil
            download.cancel(nil)
            remove(destination.target)
        }
        destinations.removeAll()
    }
}
#endif
