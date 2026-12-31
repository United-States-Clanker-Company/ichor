import Foundation

/// What a tab costs right now.
///
/// - active: visible in a pane, with live content.
/// - warm: hidden, with live content that reappears without loading.
/// - suspended: the tab retains navigation state in memory after closing its live content.
/// - archived: the library holds any engine state. The tab keeps its title and address history.
public enum Lifecycle: String, CaseIterable, Sendable {
    case active, warm, suspended, archived

    /// Only hidden tabs are ever evicted. A resting tab becomes warm when the user asks to read it without showing it.
    public func canBecome(_ next: Lifecycle) -> Bool {
        switch (self, next) {
        case (.active, .warm), (.warm, .active), (.warm, .suspended),
             (.suspended, .active), (.suspended, .warm), (.suspended, .archived), (.archived, .active), (.archived, .warm): true
        default: false
        }
    }
}

/// Reasons a hidden tab must keep its live content.
public enum Protection: String, CaseIterable, Sendable {
    case editing, playing, capturing, downloading, saving, loading, linked, prompting, automating, kept

    public var explanation: String {
        switch self {
        case .editing: "Has unsaved text"
        case .playing: "Playing media"
        case .capturing: "Using the camera or microphone"
        case .downloading: "Downloading"
        case .saving: "Saving offline"
        case .loading: "Loading"
        case .linked: "Connected to another tab"
        case .prompting: "Waiting for your answer"
        case .automating: "Running an automation"
        case .kept: "Kept awake by you"
        }
    }
}

public enum Pressure: Int, Comparable, Sendable {
    case normal, warning, critical
    public static func < (a: Pressure, b: Pressure) -> Bool { a.rawValue < b.rawValue }
}

/// Chooses which warm tabs to suspend. It has no side effects, so every rule is testable.
public struct EvictionPolicy: Sendable {
    public struct Candidate: Sendable {
        public var id: UUID
        public var lastActive: Date
        public var bytes: Int
        public var pinned: Bool
        public var protected: Bool

        public init(id: UUID, lastActive: Date, bytes: Int, pinned: Bool = false, protected: Bool = false) {
            self.id = id
            self.lastActive = lastActive
            self.bytes = bytes
            self.pinned = pinned
            self.protected = protected
        }
    }

    public var maximumBytes: Int
    public var maximumTabs: Int
    public var idleLimit: TimeInterval

    public init(maximumBytes: Int, maximumTabs: Int, idleLimit: TimeInterval) {
        self.maximumBytes = maximumBytes
        self.maximumTabs = maximumTabs
        self.idleLimit = idleLimit
    }

    public func evictions(from candidates: [Candidate], pressure: Pressure, now: Date) -> [UUID] {
        let (byteLimit, countLimit): (Int, Int) = switch pressure {
        case .normal: (maximumBytes, maximumTabs)
        case .warning: (maximumBytes / 4, maximumTabs / 4)
        case .critical: (0, 0)
        }
        // Idle time weighted by cost: a large page leaves sooner than a small one of the same age. Pins count as recent.
        func score(_ tab: Candidate) -> Double {
            let idle = max(1, now.timeIntervalSince(tab.lastActive))
            return idle * (1 + Double(max(0, tab.bytes)) / Double(200 << 20)) * (tab.pinned ? 0.25 : 1)
        }
        // Spend the available budget on protected tabs first, then keep the
        // highest priority pages that fit. Expired pages never cost a slot.
        var bytes = max(0, byteLimit), count = max(0, countLimit)
        for tab in candidates where tab.protected {
            bytes = max(0, bytes - max(0, tab.bytes))
            count = max(0, count - 1)
        }
        var chosen: [UUID] = []
        let order = candidates.filter { !$0.protected }.sorted { score($0) > score($1) }
        for tab in order.reversed() {
            let expired = !tab.pinned && now.timeIntervalSince(tab.lastActive) > idleLimit
            let cost = max(0, tab.bytes)
            if expired || count == 0 || cost > bytes {
                chosen.append(tab.id)
            } else {
                bytes -= cost
                count -= 1
            }
        }
        return chosen.reversed()
    }
}
