import Foundation

/// Only the owning engine interprets the saved bytes. The address is a fallback
/// for an older, missing or incompatible session.
public enum PageSource: Sendable {
    case address(URL)
    case session(Data, URL)
    case blank
}

/// Validated, immutable article content from either engine. The renderer
/// and Recall see the same block identifiers and picture references.
public struct PageCapture: Sendable {
    public struct Picture: Decodable, Sendable, Equatable {
        public let src: String
        public let width: Int
        public let height: Int

        public init(src: String, width: Int, height: Int) {
            self.src = src
            self.width = width
            self.height = height
        }
    }

    public let readable: Bool
    public let sensitive: Bool
    public let pictures: [Picture]
    public let document: PageDocument

    public init(_ page: ExtractedWebPage, at source: URL, sensitive: Bool = false) async throws {
        try Task.checkCancellation()
        guard page.document.source == source.absoluteString else { throw CancellationError() }
        var document = try PageDocument.validated(page.document)
        try Task.checkCancellation()
        document.captured = Date.now.timeIntervalSince1970
        self.readable = page.readable
        self.sensitive = sensitive || page.sensitive
        self.pictures = page.pictures
        self.document = document
    }
}

public struct PageFindResult: Equatable, Sendable {
    public var count: Int?
    public var current: Int
    public var capped: Bool
    public var found: Bool { count.map { $0 > 0 } ?? (current > 0) }

    public init(count: Int?, current: Int = 0, capped: Bool = false) {
        self.count = count
        self.current = current
        self.capped = capped
    }
}

/// A profile creates its own pages. A private context never has persistent
/// storage. Views, permission prompts and downloads belong to the engine host.
@MainActor public protocol PageContext: AnyObject {
    associatedtype Page: LivePage
    var profile: Profile { get }
    var isPrivate: Bool { get }
    func renameProfile(to name: String)
    func makePage(_ source: PageSource) -> Page
    func clearWebsiteData(since date: Date) async throws
}

/// A live page may outlast a particular navigation. Check both identity and
/// visit before using asynchronous work, even when cancellation was requested.
@MainActor public protocol LivePage: AnyObject, Sendable {
    var id: UUID { get }
    /// Identifies a request through redirects and commit. A new load or
    /// history traversal invalidates work targeting the old navigation.
    var navigationID: UUID { get }
    var visit: UUID { get }
    var url: URL { get }
    var title: String { get }
    var loading: Bool { get }
    var progress: Double { get }
    var bytes: Int { get }
    var failure: (url: URL, message: String)? { get }
    var canGoBack: Bool { get }
    var canGoForward: Bool { get }
    /// From the oldest entry to the page immediately before the current one.
    var backURLs: [URL] { get }
    /// From the next page to the end of the forward list.
    var forwardURLs: [URL] { get }
    /// Addresses retained by the live history, including redirect sources
    /// that the engine knows but does not display as separate back items.
    var historyURLs: Set<URL> { get }
    /// Opaque data for the same profile and address. Nil requests URL fallback.
    var session: Data? { get }
    /// Addresses a session can restore. On deletion, unreadable sessions
    /// without a trustworthy list must be discarded.
    nonisolated static func sessionURLs(_ state: Data) -> [URL]?
    /// When a parked branch is discarded, an engine may still recognize
    /// the current article's fraction. Never accept another profile or URL.
    nonisolated static func sessionScroll(_ state: Data, at address: URL, in profile: UUID) -> Double?
    /// Engines with their own history UI must also prevent native traversal.
    func forgetHistory(containing urls: Set<URL>)
    var finder: PageFindResult? { get }

    /// Starts the initial source at most once, even if a view reattaches.
    func start()
    /// Called before starting a fresh address when opaque state was unavailable.
    /// Return true to restore on first layout, cancelling on user scroll or
    /// navigation. Otherwise the tab scrolls the matching page after finish.
    func prepareScrollRestore(_ fraction: Double, at address: URL) -> Bool
    func load(_ target: URL)
    @discardableResult func back() -> Bool
    @discardableResult func forward() -> Bool
    func reload()
    func stopLoading()
    /// Cancels outstanding work and releases the page's resources.
    func close()
    func stayDown()
    func protections() async -> Set<Protection>
    func capture() async throws -> PageCapture
    /// Synchronous fallback immediately before a page navigates or closes.
    var lastPosition: (fraction: Double, anchor: String)? { get }
    func position() async -> (fraction: Double, anchor: String)
    @discardableResult func reveal(_ text: String, marked: Bool) async -> Bool
    /// Align the live surface before navigation captures its Back entry.
    func scroll(to fraction: Double)
    func find(_ text: String, step: Int) async
    func endFind() async
}

public extension LivePage {
    nonisolated static func sessionScroll(_ state: Data, at address: URL, in profile: UUID) -> Double? { nil }
    var navigationID: UUID { visit }
    func prepareScrollRestore(_ fraction: Double, at address: URL) -> Bool { false }
    var bytes: Int { 0 }
    var hasHistory: Bool { canGoBack || canGoForward }
    var historyURLs: Set<URL> { Set(backURLs + [url] + forwardURLs) }
    func forgetHistory(containing urls: Set<URL>) {}
}
