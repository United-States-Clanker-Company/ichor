#if os(iOS)
import IchorCore
import UIKit
import WebKit

extension WebKitPage: WKUIDelegate {
    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !isClosed, action.targetFrame == nil, let url = action.request.url,
              url.isWebAddress || url.absoluteString == "about:blank" else { return nil }
        return openWindow(with: configuration, request: action.request)
    }

    public func webViewDidClose(_ webView: WKWebView) {
        guard !isClosed, isWindow else { return }
        context.host?.pageWantsToClose(self)
    }

    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                        initiatedByFrame frame: WKFrameInfo) async {
        _ = await dialogs.ask(message, from: frame.securityOrigin, in: webView, cancel: false)
    }

    public func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                        initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await dialogs.ask(message, from: frame.securityOrigin, in: webView) != nil
    }

    public func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                        defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        await dialogs.ask(prompt, from: frame.securityOrigin, in: webView, initial: defaultText ?? "")
    }

    public func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        let visit = self.visit, navigation = navigationID
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest].contains(space.authenticationMethod)
        else { return (.performDefaultHandling, nil) }
        guard !isClosed, challenge.previousFailureCount < 3, !space.isProxy(),
              let user = await dialogs.credentials(for: space, in: webView),
              !isClosed, visit == self.visit, navigation == navigationID, webView.window != nil
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, user)
    }

    public func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        let camera = Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil
        let microphone = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
        guard mayRequestAccess(origin, frame: frame),
              type == .microphone || camera, type == .camera || microphone else { return .deny }
        return .prompt
    }

    public func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                        initiatedByFrame frame: WKFrameInfo,
                        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let motion = Bundle.main.object(forInfoDictionaryKey: "NSMotionUsageDescription") != nil
        decisionHandler(motion && mayRequestAccess(origin, frame: frame) ? .prompt : .deny)
    }

    private func mayRequestAccess(_ origin: WKSecurityOrigin, frame: WKFrameInfo) -> Bool {
        isInteractive && !isClosed && failure == nil && frame.isMainFrame && origin.matches(url) &&
            webView.window?.rootViewController?.presentedViewController == nil &&
            webView.window?.windowScene?.activationState == .foregroundActive && !webView.isHidden
    }
}

extension WKSecurityOrigin {
    func matches(_ url: URL) -> Bool {
        guard url.isWebAddress, url.scheme?.lowercased() == self.protocol.lowercased(),
              url.host?.lowercased() == host.lowercased() else { return false }
        let standard = url.scheme?.lowercased() == "https" ? 443 : 80
        return (url.port ?? standard) == (port == 0 ? standard : port)
    }
}

/// Only a visible page may present UI. Navigating or closing resolves the
/// pending WebKit request even if the user never tapped a button.
@MainActor final class WebDialogs {
    weak var page: WebKitPage?
    private var pending: UIAlertController?
    private var answer: ((Bool) -> Void)?
    private var revision = 0
    var presenting: Bool { pending != nil }

    func cancel() {
        revision &+= 1
        pending?.dismiss(animated: false)
        answer?(false)
    }

    private func show(_ alert: UIAlertController, in view: WKWebView,
                      action: String = "OK", cancel: Bool = true) async -> Bool {
        guard let page, page.isInteractive, !page.isClosed, page.failure == nil, page.webView === view,
              pending == nil, let host = view.window?.rootViewController, !view.isHidden,
              host.presentedViewController == nil, view.window?.windowScene?.activationState == .foregroundActive
        else { return false }
        let revision = self.revision, visit = page.visit
        pending = alert
        let accepted = await withCheckedContinuation { continuation in
            answer = { [weak self] accepted in
                self?.answer = nil
                self?.pending = nil
                continuation.resume(returning: accepted)
            }
            if cancel {
                alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self, weak alert] _ in
                    if self?.pending === alert { self?.answer?(false) }
                })
            }
            alert.addAction(UIAlertAction(title: action, style: .default) { [weak self, weak alert] _ in
                if self?.pending === alert { self?.answer?(true) }
            })
            host.present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
        }
        return accepted && revision == self.revision && page.visit == visit &&
            page.isInteractive && !page.isClosed && page.failure == nil && !view.isHidden &&
            view.window?.windowScene?.activationState == .foregroundActive
    }

    private func name(_ origin: WKSecurityOrigin) -> String {
        guard !origin.host.isEmpty else { return "This page" }
        let port = origin.port == 0 ? "" : ":\(origin.port)"
        return "\(origin.protocol)://\(origin.host)\(port)"
    }

    func ask(_ message: String, from origin: WKSecurityOrigin, in view: WKWebView,
             initial: String? = nil, cancel: Bool = true) async -> String? {
        let alert = UIAlertController(title: name(origin), message: String(message.prefix(2000)), preferredStyle: .alert)
        if let initial { alert.addTextField { $0.text = String(initial.prefix(2048)) } }
        guard await show(alert, in: view, cancel: cancel) else { return nil }
        return alert.textFields?.first?.text ?? ""
    }

    func credentials(for space: URLProtectionSpace, in view: WKWebView) async -> URLCredential? {
        let origin = "\(space.protocol ?? "https")://\(space.host):\(space.port)"
        let alert = UIAlertController(title: "Sign in to \(origin)", message: nil, preferredStyle: .alert)
        alert.addTextField {
            $0.placeholder = "Username"
            $0.autocorrectionType = .no
            $0.autocapitalizationType = .none
        }
        alert.addTextField {
            $0.placeholder = "Password"
            $0.isSecureTextEntry = true
        }
        guard await show(alert, in: view, action: "Sign In"), let fields = alert.textFields,
              let user = fields.first?.text, let password = fields.last?.text else { return nil }
        return URLCredential(user: user, password: password, persistence: .none)
    }

    func open(_ url: URL, in view: WKWebView, from origin: WKSecurityOrigin) async {
        let alert = UIAlertController(title: "Open another app?", message: "\(name(origin))\n\(url.absoluteString.prefix(500))",
                                      preferredStyle: .alert)
        guard await show(alert, in: view, action: "Open"),
              view.window?.windowScene?.activationState == .foregroundActive,
              let address = view.url, origin.matches(address) else { return }
        await UIApplication.shared.open(url)
    }
}
#endif
