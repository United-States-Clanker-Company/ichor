import Foundation
import IchorCore

typealias TestSession = BrowserSession<TestContext, TestReader, TestFrame>

@MainActor final class Pause {
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor final class TestContext: PageContext {
    private(set) var profile: Profile
    let isPrivate: Bool
    var pages = 0
    var preparesScroll = false
    var cleared: [Date] = []
    var clearing: Pause?

    init(_ profile: Profile, library: Library?, decisions: [SiteDecision]) {
        self.profile = profile
        isPrivate = library == nil
    }

    func renameProfile(to name: String) { profile.name = name }

    func makePage(_ source: PageSource) -> TestPage {
        pages += 1
        let page = TestPage(source, profile: profile.id)
        page.preparesScroll = preparesScroll
        return page
    }

    func clearWebsiteData(since date: Date) async {
        cleared.append(date)
        await clearing?.wait()
    }
}

/// A synchronous history stack with a controllable asynchronous protection check.
/// The session must treat its encoded history and reading position as opaque.
@MainActor final class TestPage: LivePage {
    private struct History: Codable {
        var urls: [URL]
        var index = 0
        var scroll = 0.0
        let profile: UUID
    }
    private var history: History
    let id = UUID()
    var visit = UUID()
    var loading = false
    var bytes = 0
    var progress = 1.0
    var failure: (url: URL, message: String)?
    var finder: PageFindResult?
    var starts = 0
    var closes = 0
    var reasons: Set<Protection> = []
    var providesSession = true
    var preparesScroll = false
    var checking: Pause?

    init(_ source: PageSource, profile: UUID) {
        switch source {
        case .blank: history = History(urls: [URL(string: "about:blank")!], profile: profile)
        case .address(let url): history = History(urls: [url], profile: profile)
        case .session(let data, let url):
            history = (try? JSONDecoder().decode(History.self, from: data)) ?? History(urls: [url], profile: profile)
        }
    }

    var url: URL { history.urls[history.index] }
    var title: String { url.lastPathComponent }
    var canGoBack: Bool { history.index > 0 }
    var canGoForward: Bool { history.index + 1 < history.urls.count }
    var backURLs: [URL] { Array(history.urls.prefix(history.index)) }
    var forwardURLs: [URL] { Array(history.urls.dropFirst(history.index + 1)) }
    var session: Data? {
        guard providesSession else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(history)
    }

    nonisolated static func sessionURLs(_ state: Data) -> [URL]? {
        try? JSONDecoder().decode(History.self, from: state).urls
    }

    nonisolated static func sessionScroll(_ state: Data, at address: URL, in profile: UUID) -> Double? {
        guard let stack = try? JSONDecoder().decode(History.self, from: state),
              stack.profile == profile, stack.urls.indices.contains(stack.index),
              stack.urls[stack.index] == address else { return nil }
        return stack.scroll
    }

    func start() { starts += 1 }
    func prepareScrollRestore(_ fraction: Double, at address: URL) -> Bool {
        guard preparesScroll, starts == 0, address == url else { return false }
        history.scroll = fraction
        return true
    }
    func load(_ target: URL) {
        history = History(urls: backURLs + [url, target], index: history.index + 1, profile: history.profile)
        visit = UUID()
    }
    func back() -> Bool {
        guard canGoBack else { return false }
        history.index -= 1
        visit = UUID()
        return true
    }
    func forward() -> Bool {
        guard canGoForward else { return false }
        history.index += 1
        visit = UUID()
        return true
    }
    func reload() { visit = UUID() }
    func stopLoading() { loading = false }
    func close() { closes += 1 }
    func stayDown() { failure = (url, "Process exited") }
    func protections() async -> Set<Protection> {
        let pause = checking
        checking = nil
        await pause?.wait()
        return reasons
    }
    var lastPosition: (fraction: Double, anchor: String)? { (history.scroll, "") }
    func position() async -> (fraction: Double, anchor: String) { (history.scroll, "") }
    func scroll(to fraction: Double) { history.scroll = fraction }
    func capture() async throws -> PageCapture { throw Message("Unsupported") }
    func reveal(_ text: String, marked: Bool) async -> Bool { false }
    func find(_ text: String, step: Int) async {}
    func endFind() async {}
}

@MainActor final class TestReader: ReadingSession {
    var bytes = 0
    var sensitive = false
    let document = PageDocument(title: "Article", source: "", captured: 0, omitted: [], blocks: [])
    var position = ReadingPosition(fraction: 0)
    var closes = 0
    func close() { closes += 1 }
}

@MainActor final class TestFrame: LocalFrame {
    let width: Int
    var closes = 0
    init(_ width: Int) { self.width = width }
    func close() { closes += 1 }
}
