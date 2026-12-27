import WebKit

/// What a page may ask of the window that holds it.
@MainActor protocol PageHost: AnyObject {
    func page(_ page: WebPage, opens url: URL, inBackground: Bool)
    func page(_ page: WebPage, opensWindowWith configuration: WKWebViewConfiguration) -> WebPage?
    func pageWantsToClose(_ page: WebPage)
    func page(_ page: WebPage, started download: WKDownload)
    func pageCommitted(_ page: WebPage)
    /// The page is about to stop showing its current address.
    func pageLeft(_ page: WebPage)
    func pageFinished(_ page: WebPage)
    func pagePainted(_ page: WebPage)
    func pageLostProcess(_ page: WebPage)
}

/// One profile's website storage and permissions. Pages from different contexts share nothing.
@MainActor @Observable final class WebContext {
    let profile: Profile
    let isPrivate: Bool
    let store: WKWebsiteDataStore
    private(set) var decisions: [SiteDecision]
    @ObservationIgnored weak var host: PageHost?
    @ObservationIgnored private let library: Library?

    init(profile: Profile, library: Library?, decisions: [SiteDecision] = []) {
        self.profile = profile
        self.library = library
        self.decisions = decisions
        isPrivate = library == nil
        store = library == nil ? .nonPersistent() : WKWebsiteDataStore(forIdentifier: profile.id)
    }

    private static let safariVersion =
        Bundle(path: "/Applications/Safari.app")?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "18.0"

    func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        // Sites that check for a WebKit browser look for Safari's version token.
        configuration.applicationNameForUserAgent = "Version/\(Self.safariVersion) Safari/605.1.15"
        return configuration
    }

    func answer(_ origin: String, _ permission: SitePermission) -> SiteAnswer? {
        decisions.first { $0.origin == origin && $0.permission == permission }?.answer
    }

    func remember(_ answer: SiteAnswer, for origin: String, _ permission: SitePermission) {
        let decision = SiteDecision(profile: profile.id, origin: origin, permission: permission, answer: answer)
        decisions.removeAll { $0.origin == origin && $0.permission == permission }
        decisions.append(decision)
        if let library { Task { try? await library.save(decision) } }
    }

    func forget(_ decision: SiteDecision) {
        decisions.removeAll { $0 == decision }
        if let library { Task { try? await library.remove(decision) } }
    }

    func clearWebsiteData(since date: Date = .distantPast) async {
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: date)
    }
}
