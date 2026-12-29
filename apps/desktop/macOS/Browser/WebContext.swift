import Foundation
import Observation

/// What a native page may ask of the window that holds it.
@MainActor protocol PageHost: AnyObject {
    func page(_ page: WebPage, opens url: URL, inBackground: Bool)
    func pageWantsToClose(_ page: WebPage)
    func page(_ page: WebPage, startDownload url: URL, suggestedFilename: String?, expectedLength: Int64)
    func pageCommitted(_ page: WebPage)
    func pageLeft(_ page: WebPage)
    func pageFinished(_ page: WebPage)
    func pagePainted(_ page: WebPage)
    func pageLostProcess(_ page: WebPage)
    func pageNeedsRender(_ page: WebPage)
}

/// One profile's isolated HTTP cookies, cache, URLSession and site permissions.
/// Private windows use strictly in-memory ephemeral storage; nothing reaches disk.
@MainActor @Observable final class WebContext {
    let profile: Profile
    let isPrivate: Bool
    private(set) var decisions: [SiteDecision]
    @ObservationIgnored weak var host: PageHost?
    @ObservationIgnored private let library: Library?
    @ObservationIgnored let cookieStorage: HTTPCookieStorage
    @ObservationIgnored let urlCache: URLCache
    @ObservationIgnored private var cookieFile: URL?
    @ObservationIgnored var session: URLSession!

    private struct StoredCookie: Codable {
        var name: String, value: String, domain: String, path: String
        var expires: TimeInterval?, secure: Bool, httpOnly: Bool
    }

    init(profile: Profile, library: Library?, decisions: [SiteDecision] = []) {
        self.profile = profile
        self.library = library
        self.decisions = decisions
        isPrivate = library == nil

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .onlyFromMainDocumentDomain
        cfg.httpAdditionalHeaders = ["User-Agent": "Ichor/1.0 (Macintosh; Bloodletter)"]
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60

        // Isolated per-context cookie jar & cache so profiles and private windows share nothing.
        let jar = HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: "org.ichor.profile.\(profile.id.uuidString).\(UUID().uuidString)")
        jar.removeCookies(since: .distantPast)
        let cache = URLCache(memoryCapacity: isPrivate ? 8 << 20 : 24 << 20, diskCapacity: 0, directory: nil)
        cfg.httpCookieStorage = jar
        cfg.urlCache = cache

        self.cookieStorage = jar
        self.urlCache = cache
        if let library, !isPrivate {
            let folder = library.folder(for: profile.id)
            cookieFile = folder.appending(path: "Cookies.json")
            loadCookies()
        }
        self.session = URLSession(configuration: cfg)
    }

    func makeSession(delegate: URLSessionDelegate) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .onlyFromMainDocumentDomain
        cfg.httpAdditionalHeaders = ["User-Agent": "Ichor/1.0 (Macintosh; Bloodletter)"]
        cfg.httpCookieStorage = cookieStorage
        cfg.urlCache = urlCache
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    private func loadCookies() {
        guard let file = cookieFile, let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([StoredCookie].self, from: data) else { return }
        let now = Date()
        for c in saved {
            if let exp = c.expires, Date(timeIntervalSince1970: exp) <= now { continue }
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: c.name, .value: c.value, .domain: c.domain, .path: c.path,
            ]
            if let exp = c.expires { props[.expires] = Date(timeIntervalSince1970: exp) }
            if c.secure { props[.secure] = "TRUE" }
            if let cookie = HTTPCookie(properties: props) { cookieStorage.setCookie(cookie) }
        }
    }

    func persistCookies() {
        guard !isPrivate, let file = cookieFile else { return }
        let list = (cookieStorage.cookies ?? []).compactMap { c -> StoredCookie? in
            guard !c.isSessionOnly else { return nil }
            return StoredCookie(name: c.name, value: c.value, domain: c.domain, path: c.path,
                                expires: c.expiresDate?.timeIntervalSince1970, secure: c.isSecure, httpOnly: c.isHTTPOnly)
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: file, options: .atomic)
        }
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
        cookieStorage.removeCookies(since: date)
        urlCache.removeCachedResponses(since: date)
        if let file = cookieFile { try? FileManager.default.removeItem(at: file) }
    }
}
