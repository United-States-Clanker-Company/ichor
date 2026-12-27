import Combine
import Network
import Observation
import WebKit

extension URL {
    var isWebAddress: Bool {
        guard let scheme = scheme?.lowercased(), scheme == "https" || scheme == "http",
              user == nil, password == nil, port.map({ (1...65535).contains($0) }) ?? true,
              let host, !host.isEmpty, !host.hasPrefix("."), !host.contains("..") else { return false }
        if host.contains(":") { return IPv6Address(host) != nil }
        return host.allSatisfy { $0.isLetter || $0.isNumber || ".-".contains($0) }
    }
}

@MainActor @Observable final class WebPage: NSObject, WKNavigationDelegate {
    private static let storage = WKWebsiteDataStore.nonPersistent()
    let view: WKWebView
    private var location: URL
    private(set) var title = ""
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var loading = false
    private(set) var failure: (url: URL, message: String)?
    var url: URL { failure?.url ?? location }
    var hasHistory: Bool { canGoBack || canGoForward }

    private var observations = Set<AnyCancellable>()

    init(url: URL) {
        self.location = url
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.storage
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        view.navigationDelegate = self
        view.publisher(for: \.url).sink { [weak self] url in
            if let url, url.isWebAddress { self?.location = url }
        }.store(in: &observations)
        view.publisher(for: \.title).sink { [weak self] in self?.title = $0 ?? "" }.store(in: &observations)
        view.publisher(for: \.canGoBack).sink { [weak self] in self?.canGoBack = $0 }.store(in: &observations)
        view.publisher(for: \.canGoForward).sink { [weak self] in self?.canGoForward = $0 }.store(in: &observations)
        view.publisher(for: \.isLoading).sink { [weak self] in self?.loading = $0 }.store(in: &observations)
    }

    func start() {
        if view.url == nil && !loading && failure == nil { view.load(URLRequest(url: url)) }
    }

    func back() -> Bool {
        if let failure, let current = view.backForwardList.currentItem, current.url != failure.url {
            location = current.url
            self.failure = nil
            return true
        }
        return view.goBack() != nil
    }

    func reload() {
        if let failure {
            view.load(URLRequest(url: failure.url))
        } else if view.reload() == nil {
            view.load(URLRequest(url: url))
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if action.targetFrame?.isMainFrame == false {
            return url.isWebAddress || ["about", "blob", "data"].contains(url.scheme) ? .allow : .cancel
        }
        guard url.isWebAddress else { return .cancel }
        if action.targetFrame == nil {
            if action.navigationType == .linkActivated { webView.load(action.request) }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        failure = nil
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        webView(view, didFail: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard (error as? URLError)?.code != .cancelled else { return }
        let target = (error as? URLError)?.failingURL ?? location
        failure = (target.isWebAddress ? target : location, error.localizedDescription)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failure = (location, "The web content process stopped.")
    }
}
