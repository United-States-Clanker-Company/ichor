import Foundation

/// One visit to one page. Never reused, so a visit that was deleted cannot be written to again.
struct VisitID: Sendable, Hashable, Codable {
    let value: Int64
}

struct SnapshotID: Sendable, Hashable, Codable {
    let value: Int64
}

struct ReadingPosition: Sendable, Equatable, Codable {
    /// How far down the page, from 0 to 1.
    var fraction: Double
    /// The passage at the top of the view.
    var passage: String?
}

/// What a profile remembers, and for how long.
struct RecallPolicy: Sendable, Equatable, Codable {
    var collects = true
    /// Nil keeps history until it is deleted.
    var historyDays: Int?
    /// Saves a snapshot of every page that is indexed, not only when asked.
    var savesSnapshots = false
    var snapshotDays: Int?
    var snapshotBytes = 1 << 30
    /// How many versions of a page's text stay searchable.
    var revisionsPerPage = 3
}

enum IndexOutcome: Sendable, Equatable {
    case indexed, unchanged
    /// Collection is off, the visit was deleted, or the document is for another address.
    case refused
}

struct RecallResult: Sendable, Equatable, Identifiable {
    enum Reason: Sendable, Equatable {
        /// The words from the search found in the page, as they were typed.
        case words([String])
        /// The visit that fits the time asked for.
        case date(Date)
        case site(String)
    }

    struct Excerpt: Sendable, Equatable {
        let passage: String
        let text: String
        let highlights: [NSRange]
    }

    let id: Int64
    let url: URL
    let title: String
    let site: String
    /// Nil when the page was visited but its text was not indexed.
    let excerpt: Excerpt?
    /// The visit closest to the time asked for, or the latest. Nil for a page that was only saved.
    let visited: Date?
    let reasons: [Reason]
    let hasSnapshot: Bool
    let position: ReadingPosition?
    let score: Double
}

struct RecallSuggestion: Sendable, Equatable, Identifiable {
    let id: Int64
    let url: URL
    let title: String
    let site: String
    let visits: Int
    let lastVisit: Date?
}

struct HistoryEntry: Sendable, Equatable, Identifiable {
    let id: VisitID
    let url: URL
    let title: String
    let site: String
    let date: Date
    let dwell: TimeInterval
}

struct HistoryDay: Sendable, Equatable, Identifiable {
    /// When the day starts in the calendar asked for.
    let id: Date
    let entries: [HistoryEntry]
}

struct HistoryPage: Sendable, Equatable {
    struct Cursor: Sendable, Equatable {
        fileprivate(set) var date: Date
        fileprivate(set) var visit: Int64
        init(date: Date, visit: Int64) { (self.date, self.visit) = (date, visit) }
    }

    /// Newest first. A day can continue on the next page.
    let days: [HistoryDay]
    let next: Cursor?
}

struct SnapshotInfo: Sendable, Equatable, Identifiable {
    let id: SnapshotID
    let url: URL
    let title: String
    /// `PageDocument.revision` of the content.
    let revision: String
    let captured: Date
    let bytes: Int
    let isPinned: Bool
}

enum RecallScope: Sendable, Equatable {
    case page(URL)
    /// A host and its subdomains.
    case site(String)
    case dates(DateInterval)
    case everything
}

struct RecallStorage: Sendable, Equatable {
    struct Site: Sendable, Equatable, Identifiable {
        let id: String
        let pages: Int
        let visits: Int
        let snapshotBytes: Int
    }

    let fileBytes: Int
    let pages: Int
    let visits: Int
    let revisions: Int
    let textBytes: Int
    let snapshots: Int
    let snapshotBytes: Int
    let pinnedBytes: Int
    /// Sites with the most visits first.
    let sites: [Site]
}
