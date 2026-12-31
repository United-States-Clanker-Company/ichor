import Foundation

/// One visit to one page. Never reused, so a visit that was deleted cannot be written to again.
public struct VisitID: Sendable, Hashable, Codable {
    public let value: Int64
}

public struct SnapshotID: Sendable, Hashable, Codable {
    public let value: Int64

    public init(value: Int64) {
        self.value = value
    }
}

public struct ReadingPosition: Sendable, Equatable, Codable {
    /// How far down the page, from 0 to 1.
    public var fraction: Double
    /// The passage at the top of the view.
    public var passage: String?

    public init(fraction: Double, passage: String? = nil) {
        self.fraction = fraction
        self.passage = passage
    }
}

/// What a profile remembers, and for how long.
public struct RecallPolicy: Sendable, Equatable, Codable {
    public var collects: Bool
    /// Nil keeps history until it is deleted.
    public var historyDays: Int?
    /// Saves a snapshot of every page that is indexed, not only when asked.
    public var savesSnapshots: Bool
    public var snapshotDays: Int?
    public var snapshotBytes: Int
    /// How many versions of a page's text stay searchable.
    public var revisionsPerPage: Int

    public init(collects: Bool = true, historyDays: Int? = nil, savesSnapshots: Bool = false, snapshotDays: Int? = nil,
                snapshotBytes: Int = 1 << 30, revisionsPerPage: Int = 3) {
        self.collects = collects
        self.historyDays = historyDays
        self.savesSnapshots = savesSnapshots
        self.snapshotDays = snapshotDays
        self.snapshotBytes = snapshotBytes
        self.revisionsPerPage = revisionsPerPage
    }
}

public enum IndexOutcome: Sendable, Equatable {
    case indexed, unchanged
    /// Collection is off, the visit was deleted, or the document is for another address.
    case refused
}

public struct RecallResult: Sendable, Equatable, Identifiable {
    public enum Reason: Sendable, Equatable {
        /// The words from the search found in the page, as they were typed.
        case words([String])
        /// The visit that fits the time asked for.
        case date(Date)
        case site(String)
    }

    public struct Excerpt: Sendable, Equatable {
        public let passage: String
        /// Display text, including any ellipses. Highlight ranges refer to this string.
        public let text: String
        public let highlights: [NSRange]
        /// Text to locate on a live page, without the extra punctuation used for display.
        public let anchor: String
    }

    public let id: Int64
    public let url: URL
    public let title: String
    public let site: String
    /// Nil when the page was visited but its text was not indexed.
    public let excerpt: Excerpt?
    /// The visit closest to the time asked for, or the latest. Nil for a page that was only saved.
    public let visited: Date?
    public let reasons: [Reason]
    public let hasSnapshot: Bool
    /// The saved revision this result came from. A newer copy may no longer contain the excerpt.
    public let matchingSnapshot: SnapshotID?
    public let position: ReadingPosition?
    public let score: Double
}

public struct RecallSuggestion: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let url: URL
    public let title: String
    public let site: String
    public let visits: Int
    public let lastVisit: Date?
}

public struct HistoryEntry: Sendable, Equatable, Identifiable {
    public let id: VisitID
    public let url: URL
    public let title: String
    public let site: String
    public let date: Date
    public let dwell: TimeInterval
}

public struct HistoryDay: Sendable, Equatable, Identifiable {
    /// When the day starts in the calendar asked for.
    public let id: Date
    public let entries: [HistoryEntry]
}

public struct HistoryPage: Sendable, Equatable {
    public struct Cursor: Sendable, Equatable {
        fileprivate(set) var date: Date
        fileprivate(set) var visit: Int64
        init(date: Date, visit: Int64) { (self.date, self.visit) = (date, visit) }
    }

    /// Newest first. A day can continue on the next page.
    public let days: [HistoryDay]
    public let next: Cursor?
}

public struct SnapshotInfo: Sendable, Equatable, Identifiable {
    public let id: SnapshotID
    public let url: URL
    public let title: String
    /// `PageDocument.revision` of the content.
    public let revision: String
    public let captured: Date
    public let bytes: Int
    public let isPinned: Bool
}

public enum RecallScope: Sendable, Equatable {
    case page(URL)
    /// A host and its subdomains.
    case site(String)
    case dates(DateInterval)
    case everything
}

public struct RecallStorage: Sendable, Equatable {
    public struct Site: Sendable, Equatable, Identifiable {
        public let id: String
        public let pages: Int
        public let visits: Int
        public let snapshotBytes: Int
    }

    public let fileBytes: Int
    public let pages: Int
    public let visits: Int
    public let revisions: Int
    public let textBytes: Int
    public let snapshots: Int
    public let snapshotBytes: Int
    public let pinnedBytes: Int
    /// Sites with the most visits first.
    public let sites: [Site]
}
