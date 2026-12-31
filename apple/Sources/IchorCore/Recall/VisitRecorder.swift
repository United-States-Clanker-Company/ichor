import Foundation

/// One window into a tab's current visit. A title can become available after
/// commit, and text extraction can finish much later. The database also checks
/// the visit ID after each suspension so deletion wins over a late update.
@MainActor public final class VisitRecorder {
    private typealias Entry = (recall: Recall, visit: VisitID)
    private typealias Anchor = (id: String, start: String)
    private weak var page: (any LivePage)?
    private var navigation: UUID?
    private var opening: Task<Entry?, Never>?
    private var indexing: Task<Void, Never>?
    private var passages: [Anchor] = []
    private var shown: Date?
    private var elapsed: TimeInterval = 0
    private var savingPosition: Task<Void, Never>?
    private var readerPlace: (position: ReadingPosition, aligned: Double?)?
    public var preservesPosition = false

    public init() {}

    public func begin(_ page: any LivePage, visible: Bool, at date: Date = .now,
                      memory: @escaping @MainActor () async -> Recall?) {
        guard navigation != page.visit || self.page !== page else { return }
        end()
        let url = page.url, title = page.title
        guard url.isWebAddress else { return }
        self.page = page
        navigation = page.visit
        shown = visible ? date : nil
        opening = Task(priority: .utility) {
            guard let recall = await memory(), !Task.isCancelled,
                  let id = try? await recall.recordVisit(url, title: title, at: date) else { return nil }
            return (recall, id)
        }
    }

    public func finished(_ page: any LivePage) {
        guard self.page === page, let opening, navigation == page.visit, indexing == nil else { return }
        indexing = Task(priority: .utility) { [weak self, weak page] in
            guard let entry = await opening.value, let self, let page, current(page) else { return }
            if !page.title.isEmpty { try? await entry.recall.updateVisit(entry.visit, title: page.title) }
            guard await entry.recall.policy.collects, current(page),
                  let capture = try? await page.capture(), !capture.sensitive, current(page) else { return }
            guard let starts = try? await Self.anchors(in: capture.document), current(page) else { return }
            passages = starts
            _ = try? await entry.recall.index(capture.document, visit: entry.visit)
        }
    }

    private func current(_ page: any LivePage) -> Bool {
        !Task.isCancelled && self.page === page && navigation == page.visit && page.failure == nil
    }

    // A long page can have thousands of passages. Do the whole scan away
    // from the main actor, then publish only if this visit is still current.
    private nonisolated static func anchors(in document: PageDocument) async throws -> [Anchor] {
        try Task.checkCancellation()
        return try document.passages.map {
            try Task.checkCancellation()
            return ($0.id, start(of: $0.text))
        }
    }

    private nonisolated static func start(of text: String) -> String {
        var result = ""
        var previousWasSpace = false
        for character in text.prefix(180) {
            let whitespace = character.isWhitespace
            if whitespace && previousWasSpace { continue }
            result.append(whitespace ? " " : character)
            previousWasSpace = whitespace
        }
        // A combining mark can join the substituted space. Count the
        // resulting characters after normalization.
        return String(result.prefix(60))
    }

    /// Keep the exact passage as long as the underlying page hasn't moved.
    /// A stopped navigation can leave that page available for more scrolling.
    func leftReader(at position: ReadingPosition, on page: any LivePage) {
        guard self.page === page, navigation == page.visit, !preservesPosition else { return }
        readerPlace = (position, page.lastPosition?.fraction)
    }

    public func pause(position: ReadingPosition? = nil) {
        guard let opening, let page, let navigation, let shown else { return }
        let date = Date.now
        elapsed += date.timeIntervalSince(shown)
        self.shown = nil
        savingPosition?.cancel()
        let dwell = elapsed, starts = passages, preserve = preservesPosition
        let immediate = !preserve && position == nil && page.visit == navigation ? page.lastPosition : nil
        if position != nil || page.visit != navigation || readerPlace?.aligned != immediate?.fraction { readerPlace = nil }
        let outgoing = position ?? readerPlace?.position
        savingPosition = Task(priority: .utility) { [weak page] in
            var reading = outgoing
            var place = outgoing == nil ? immediate : nil
            if !preserve, reading == nil, place?.anchor.isEmpty != false, let page, page.visit == navigation {
                let refined = await page.position()
                if page.visit == navigation { place = refined }
            }
            if let place {
                let anchor = Self.start(of: place.anchor)
                let passage = anchor.count < 12 ? nil : starts.first {
                    $0.start.hasPrefix(anchor) || $0.start.count > 20 && anchor.hasPrefix($0.start)
                }?.id
                reading = ReadingPosition(fraction: place.fraction, passage: passage)
            }
            if let entry = await opening.value, !Task.isCancelled {
                try? await entry.recall.updateVisit(entry.visit, dwell: dwell, position: preserve ? nil : reading, at: date)
            }
        }
    }

    public func resume() {
        if shown == nil, opening != nil { shown = .now }
    }

    public func end(discard: Bool = false) {
        indexing?.cancel()
        if savingPosition == nil || discard { opening?.cancel() }
        if discard { savingPosition?.cancel() }
        savingPosition = nil
        indexing = nil
        opening = nil
        page = nil
        navigation = nil
        readerPlace = nil
        passages = []
        shown = nil
        elapsed = 0
        preservesPosition = false
    }
}
