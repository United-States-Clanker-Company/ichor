import Foundation

/// Apply the same deletion to active tabs, queued writes and persisted rows.
/// A saved document is addressed by its local ID rather than its source URL.
struct HistoryDeletion: Sendable {
    /// A nil scope applies only the local document IDs and restored exclusions.
    let scope: RecallScope?
    let snapshots: Set<SnapshotID>
    private let excluded: Set<String>
    var checksLivePages: Bool { scope != nil || !excluded.isEmpty }

    init(scope: RecallScope?, snapshots: Set<SnapshotID> = [], excluded: Set<String> = []) {
        self.snapshots = snapshots
        self.excluded = excluded
        switch scope {
        case .site(let text): self.scope = .site(Recall.host(from: text) ?? "")
        case .page(let url): self.scope = .page(KeptAddress(url)?.url ?? url)
        default: self.scope = scope
        }
    }

    func contains(_ url: URL?, at date: Date) -> Bool {
        if !snapshots.isEmpty, let id = url?.snapshotID, snapshots.contains(id) { return true }
        if !excluded.isEmpty && url?.isExcluded(from: excluded) == true { return true }
        switch scope {
        case nil: return false
        case .everything: return true
        case .dates(let span): return span.start <= date && date < span.end
        case .page(let address):
            guard let url else { return false }
            return url == address || KeptAddress(url)?.url == address
        case .site(let host):
            guard !host.isEmpty, let name = url?.historyHost else { return false }
            return name == host || name.hasSuffix("." + host)
        }
    }

    func contains(_ item: ClosedTab) -> Bool {
        contains(nil, at: item.closed) || item.tab.history.contains { contains($0, at: item.tab.lastActive) }
    }

    func contains(_ record: DownloadRecord) -> Bool {
        record.state != .running && contains(record.source, at: record.started)
    }

    func contains(_ state: Data, at date: Date, using urls: (Data) -> [URL]?) -> Bool {
        // Neither live engine can own local document history.
        guard checksLivePages else { return false }
        if scope == .everything { return true }
        if case .dates = scope { return contains(nil, at: date) }
        // Legacy or damaged state with no trustworthy address list cannot
        // safely restore a back stack after a page or site has been forgotten.
        guard let list = urls(state) else { return true }
        return list.contains { contains($0, at: date) }
    }
}

extension URL {
    fileprivate var historyHost: String? {
        if isFileURL { return "file" }
        guard scheme != "ichor", let raw = URLComponents(url: self, resolvingAgainstBaseURL: true)?.host else { return nil }
        return raw.hasSuffix(".") ? KeptAddress.normalizedHost(raw) : raw.lowercased()
    }

    func isExcluded(from sites: Set<String>) -> Bool {
        guard !sites.isEmpty, let name = historyHost else { return false }
        return sites.contains(name) || sites.contains { name.hasSuffix("." + $0) }
    }

    public var snapshotID: SnapshotID? {
        guard scheme == "ichor", let number = Int64(lastPathComponent), number > 0,
              absoluteString == "ichor://saved/\(number)" else { return nil }
        return SnapshotID(value: number)
    }
}

extension Recall {
    /// Only ask about IDs actually referenced by a tab. A user's entire saved
    /// library may be much larger than their set of open and recently closed tabs.
    func matchingCopies(_ ids: Set<SnapshotID>, in scope: RecallScope) throws -> Set<SnapshotID> {
        if scope == .everything || ids.isEmpty { return ids }
        let deletion = HistoryDeletion(scope: scope)
        return try ids.filter { id in
            try database.query("""
                SELECT address, captured FROM snapshots JOIN pages ON pages.id = page WHERE snapshots.id = ?
                """, [.integer(id.value)], { deletion.contains(URL(string: $0.text(0)), at: $0.date(1)) }).first ?? true
        }
    }
}
