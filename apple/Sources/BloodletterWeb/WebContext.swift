import IchorCore
import Foundation
import Observation

/// What a native page may ask of the window that holds it.
@MainActor public protocol PageHost: AnyObject {
    func page(_ page: WebPage, opens url: URL, inBackground: Bool)
    func pageWantsToClose(_ page: WebPage)
    /// Explicit download links have no response yet. An attachment already
    /// has an authenticated, paused response which must be consumed as-is.
    func page(_ page: WebPage, startDownload url: URL, transfer: WebDownload?)
    func pageCommitted(_ page: WebPage)
    func pageLeft(_ page: WebPage)
    func pageFinished(_ page: WebPage)
    func pagePainted(_ page: WebPage)
    func pageLostProcess(_ page: WebPage)
    func pageNeedsRender(_ page: WebPage)
}

/// One profile's isolated HTTP cookies, cache, sessions and site permissions.
/// Private windows use strictly in-memory ephemeral storage; nothing reaches disk.
@MainActor @Observable public final class WebContext: PageContext {
    public private(set) var profile: Profile
    public let isPrivate: Bool
    public private(set) var decisions: [SiteDecision]
    @ObservationIgnored public weak var host: PageHost?
    @ObservationIgnored private let library: Library?
    @ObservationIgnored public private(set) var cookieStorage: HTTPCookieStorage
    @ObservationIgnored public private(set) var urlCache: URLCache
    @ObservationIgnored private let pages = NSHashTable<WebPage>.weakObjects()
    @ObservationIgnored private let requests = NSHashTable<URLSession>.weakObjects()
    @ObservationIgnored let downloads = NSHashTable<WebDownload>.weakObjects()
    @ObservationIgnored private(set) var dataRevision = UUID()
    @ObservationIgnored private var cookieFile: URL?
    @ObservationIgnored private var httpConfiguration: URLSessionConfiguration

    private static var userAgent: String {
        #if os(macOS)
        "Ichor/1.0 (Macintosh; Bloodletter)"
        #else
        "Ichor/1.0 (iOS; Bloodletter)"
        #endif
    }

    private struct StoredCookie: Codable {
        var name: String, value: String, domain: String, path: String
        var expires: TimeInterval?, secure: Bool, httpOnly: Bool
        var sameSite: String?
    }

    func register(_ page: WebPage) { pages.add(page) }

    public func renameProfile(to name: String) { profile.name = name }

    public func makePage(_ source: PageSource) -> WebPage {
        WebPage(source, context: self)
    }

    public init(profile: Profile, library: Library?, decisions: [SiteDecision] = []) {
        self.profile = profile
        self.library = library
        self.decisions = library == nil ? [] : decisions.filter { $0.profile == profile.id }
        isPrivate = library == nil

        let cfg = Self.configuration(isPrivate: isPrivate)
        cookieStorage = cfg.httpCookieStorage!
        urlCache = cfg.urlCache!
        httpConfiguration = cfg
        if let library {
            cookieFile = library.folder(for: profile.id).appending(path: "Cookies.json")
            loadCookies()
        }
    }

    private static func configuration(isPrivate: Bool) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .onlyFromMainDocumentDomain
        cfg.httpAdditionalHeaders = ["User-Agent": Self.userAgent]
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60

        // Isolated per-context cookie jar & cache so profiles and private windows share nothing.
        // Each ephemeral configuration creates its own in-memory jar. A group
        // container would require an entitlement and can persist session cookies.
        cfg.urlCredentialStorage = nil
        cfg.urlCache = URLCache(memoryCapacity: isPrivate ? 8 << 20 : 24 << 20, diskCapacity: 0, directory: nil)
        return cfg
    }

    func makeSession(delegate: URLSessionDelegate) -> URLSession {
        let active = URLSession(configuration: httpConfiguration, delegate: delegate, delegateQueue: nil)
        requests.add(active)
        return active
    }

    func downloadStaging() throws -> URL {
        guard let staging = DownloadStaging(in: library?.folder(for: profile.id)) else {
            throw Message("Downloads are unavailable in private browsing.")
        }
        return try staging.prepare()
    }

    /// Start an explicit GET, including a user-requested desktop range retry.
    /// Main-frame attachments already have a WebDownload and skip this path.
    public func download(_ url: URL, from page: WebPage? = nil, offset: Int64 = 0) async throws -> WebDownload {
        guard url.isWebAddress, page == nil || (page?.context === self && page?.isClosed == false) else {
            throw CancellationError()
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let result = try await PageFetch.load(request, in: self, from: page, forceDownload: true, permits: { target in
            target.isWebAddress && page?.isClosed != true
        }, signIn: { _, _, _ in nil })
        guard case .download(let transfer) = result else { throw Message("The download failed.") }
        persistCookies()
        return transfer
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
            if c.httpOnly { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let sameSite = c.sameSite { props[.sameSitePolicy] = sameSite }
            if let cookie = HTTPCookie(properties: props) { cookieStorage.setCookie(cookie) }
        }
    }

    public func persistCookies() {
        try? writeCookies()
    }

    private func writeCookies() throws {
        guard !isPrivate, let file = cookieFile else { return }
        let list = (cookieStorage.cookies ?? []).compactMap { c -> StoredCookie? in
            guard !c.isSessionOnly else { return nil }
            return StoredCookie(name: c.name, value: c.value, domain: c.domain, path: c.path,
                                expires: c.expiresDate?.timeIntervalSince1970, secure: c.isSecure, httpOnly: c.isHTTPOnly,
                                sameSite: c.sameSitePolicy?.rawValue)
        }
        guard !list.isEmpty else {
            // A failed unlink leaves the old cookies available on relaunch.
            // An absent file is already clear. Never recursively remove a
            // directory in place of the expected cookie file.
            do {
                guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try FileManager.default.removeItem(at: file)
            } catch CocoaError.fileReadNoSuchFile {} catch CocoaError.fileNoSuchFile {}
            return
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(list).write(to: file, options: .atomic)
    }

    public func answer(_ origin: String, _ permission: SitePermission) -> SiteAnswer? {
        decisions.first { $0.origin == origin && $0.permission == permission }?.answer
    }

    public func remember(_ answer: SiteAnswer, for origin: String, _ permission: SitePermission) {
        let decision = SiteDecision(profile: profile.id, origin: origin, permission: permission, answer: answer)
        decisions.removeAll { $0.origin == origin && $0.permission == permission }
        decisions.append(decision)
        if let library { Task { try? await library.save(decision) } }
    }

    public func forget(_ decision: SiteDecision) {
        guard decision.profile == profile.id else { return }
        decisions.removeAll { $0 == decision }
        if let library { Task { try? await library.remove(decision) } }
    }

    public func clearWebsiteData(since date: Date = .distantPast) async throws {
        dataRevision = UUID()
        for page in pages.allObjects where page.loading { page.stopLoading() }
        for transfer in downloads.allObjects { transfer.cancel() }
        for request in requests.allObjects { request.invalidateAndCancel() }
        cookieStorage.removeCookies(since: date)
        urlCache.removeCachedResponses(since: date)
        if date == .distantPast {
            // An already dispatched redirect or download can finish after a
            // cancellation. Its old jar must never repopulate the new one.
            let cfg = Self.configuration(isPrivate: isPrivate)
            cookieStorage = cfg.httpCookieStorage!
            urlCache = cfg.urlCache!
            httpConfiguration = cfg
        }
        do { try writeCookies() }
        catch { throw Message("Couldn’t clear saved cookies. They may return when Ichor reopens. Try clearing website data again.") }
    }
}
