import Observation
import WebKit

@MainActor @Observable final class ChatGPTSession: NSObject, WKNavigationDelegate {
    enum Status {
        case loading, ready, failed(String)
    }

    static let home = URL(string: "https://chatgpt.com/")!
    private(set) var status = Status.loading
    private(set) var webView: WKWebView?

    /// The current profile's website data, so its ChatGPT sign-in belongs to it and is deleted with it.
    var store = WKWebsiteDataStore.nonPersistent() {
        didSet {
            guard store !== oldValue, webView != nil else { return }
            webView?.stopLoading()
            webView = nil
            if isPresented { begin() }
        }
    }

    var isPresented = false {
        didSet { if isPresented, webView == nil { begin() } }
    }

    private func begin() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.underPageBackgroundColor = .black
        webView = view
        goHome()
    }

    func goHome() {
        webView?.load(URLRequest(url: Self.home))
    }

    func reload() {
        if webView?.reload() == nil { goHome() }
    }

    enum Destination {
        case sidebar, browser, blocked
    }

    static func destination(for url: URL, clicked: Bool) -> Destination {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host?.lowercased(), url.user == nil, url.password == nil else { return .blocked }
        let hosts = ["chatgpt.com", "www.chatgpt.com", "auth.openai.com", "auth0.openai.com",
                     "auth.chatgpt.com", "accounts.google.com", "appleid.apple.com",
                     "login.live.com", "login.microsoftonline.com"]
        if scheme == "https", url.port == nil || url.port == 443, hosts.contains(host) { return .sidebar }
        return clicked ? .browser : .blocked
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if action.targetFrame?.isMainFrame == false {
            return url.scheme == "https" || url.scheme == "about" || url.scheme == "blob" ? .allow : .cancel
        }
        switch Self.destination(for: url, clicked: action.navigationType == .linkActivated) {
        case .sidebar:
            if action.targetFrame != nil { return .allow }
            webView.load(action.request)
        case .browser:
            NSWorkspace.shared.open(url)
        case .blocked:
            break
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        status = .loading
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        status = .ready
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        webView(view, didFail: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as? URLError)?.code != .cancelled { status = .failed(error.localizedDescription) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        status = .failed("The web content process stopped.")
    }
}
