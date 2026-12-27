import Foundation

/// What a tab costs right now.
///
/// - active: visible in a pane, with live content.
/// - warm: hidden, with live content that reappears without loading.
/// - suspended: no live content. Its back-forward state is in memory and a picture is on disk.
/// - archived: only its title and address are in memory. Everything else is on disk.
enum Lifecycle: String, CaseIterable, Sendable {
    case active, warm, suspended, archived

    /// Only hidden tabs are ever evicted. A resting tab becomes warm when the user asks to read it without showing it.
    func canBecome(_ next: Lifecycle) -> Bool {
        switch (self, next) {
        case (.active, .warm), (.warm, .active), (.warm, .suspended),
             (.suspended, .active), (.suspended, .warm), (.suspended, .archived), (.archived, .active), (.archived, .warm): true
        default: false
        }
    }
}

/// Reasons a hidden tab must keep its live content.
enum Protection: String, CaseIterable, Sendable {
    case editing, playing, capturing, downloading, loading, linked, prompting, automating, kept

    var explanation: String {
        switch self {
        case .editing: "Has unsaved text"
        case .playing: "Playing media"
        case .capturing: "Using the camera or microphone"
        case .downloading: "Downloading"
        case .loading: "Loading"
        case .linked: "Connected to another tab"
        case .prompting: "Waiting for your answer"
        case .automating: "Running an automation"
        case .kept: "Kept awake by you"
        }
    }
}

enum Pressure: Int, Comparable, Sendable {
    case normal, warning, critical
    static func < (a: Pressure, b: Pressure) -> Bool { a.rawValue < b.rawValue }
}

/// Chooses which warm tabs to suspend. It has no side effects, so every rule is testable.
struct EvictionPolicy: Sendable {
    struct Candidate: Sendable {
        var id: UUID
        var lastActive: Date
        var bytes: Int
        var pinned = false
        var protected = false
    }

    var maximumBytes: Int
    var maximumTabs: Int
    var idleLimit: TimeInterval

    static func forThisMac(memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> EvictionPolicy {
        EvictionPolicy(maximumBytes: Int(min(memory / 6, 4 << 30)), maximumTabs: memory > 12 << 30 ? 12 : 6, idleLimit: 30 * 60)
    }

    func evictions(from candidates: [Candidate], pressure: Pressure, now: Date) -> [UUID] {
        var bytes = candidates.reduce(0) { $0 + $1.bytes }
        var count = candidates.count
        let (byteLimit, countLimit): (Int, Int) = switch pressure {
        case .normal: (maximumBytes, maximumTabs)
        case .warning: (maximumBytes / 4, maximumTabs / 4)
        case .critical: (0, 0)
        }
        // Idle time weighted by cost: a large page leaves sooner than a small one of the same age. Pins count as recent.
        func score(_ tab: Candidate) -> Double {
            let idle = max(1, now.timeIntervalSince(tab.lastActive))
            return idle * (1 + Double(tab.bytes) / Double(200 << 20)) * (tab.pinned ? 0.25 : 1)
        }
        var chosen: [UUID] = []
        for tab in candidates.filter({ !$0.protected }).sorted(by: { score($0) > score($1) }) {
            let expired = !tab.pinned && now.timeIntervalSince(tab.lastActive) > idleLimit
            guard expired || bytes > byteLimit || count > countLimit else { continue }
            chosen.append(tab.id)
            bytes -= tab.bytes
            count -= 1
        }
        return chosen
    }
}
