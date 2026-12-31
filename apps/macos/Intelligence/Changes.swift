import BloodletterWeb
import Foundation
import IchorCore
import IchorReader

/// What differs between two versions of a page, found locally and in the same order every time.
struct PageChanges: Sendable, Equatable {
    struct Change: Sendable, Equatable, Identifiable {
        enum Kind: String, Sendable { case added, removed, replaced, moved }
        let id: Int
        let kind: Kind
        let before, after: PageDocument.Passage?
    }

    let changes: [Change]
    let titles: (before: String, after: String)?
    var isEmpty: Bool { changes.isEmpty && titles == nil }

    static func == (a: Self, b: Self) -> Bool {
        a.changes == b.changes && a.titles?.before == b.titles?.before && a.titles?.after == b.titles?.after
    }

    init(from old: PageDocument, to new: PageDocument) {
        struct Key: Hashable { let kind: PageDocument.Block.Kind; let text: String }
        func key(_ passage: PageDocument.Passage) -> Key { Key(kind: passage.kind, text: passage.text) }
        titles = old.title == new.title ? nil : (old.title, new.title)
        let before = old.passages, after = new.passages
        let oldKeys = Set(before.map(key)), newKeys = Set(after.map(key))
        // Text on only one side needs no alignment. Aligning only the rest keeps a rewritten page cheap.
        let left = before.indices.filter { newKeys.contains(key(before[$0])) }
        let right = after.indices.filter { oldKeys.contains(key(after[$0])) }
        var gone = Set(before.indices).subtracting(left), came = Set(after.indices).subtracting(right)
        var moves: [Int: Int] = [:]
        for step in right.map({ key(after[$0]) }).difference(from: left.map { key(before[$0]) }).inferringMoves() {
            switch step {
            case .remove(let offset, _, let mate):
                if let mate { moves[right[mate]] = left[offset] }
                gone.insert(left[offset])
            case .insert(let offset, _, _): came.insert(right[offset])
            }
        }
        // Walk both sides together so that a rewritten passage sits next to its replacement.
        var list: [(Change.Kind, Int?, Int?)] = []
        var x = 0, y = 0
        let movedAway = Set(moves.values)
        while x < before.count || y < after.count {
            var out: [Int] = [], into: [Int] = []
            while x < before.count, gone.contains(x) { if !movedAway.contains(x) { out.append(x) }; x += 1 }
            while y < after.count, came.contains(y) {
                if let from = moves[y] { list.append((.moved, from, y)) } else { into.append(y) }
                y += 1
            }
            for index in out {
                if let match = into.first(where: { after[$0].kind == before[index].kind && Self.alike(before[index].text, after[$0].text) }) {
                    for skipped in into.prefix(while: { $0 != match }) { list.append((.added, nil, skipped)) }
                    into.removeSubrange(...into.firstIndex(of: match)!)
                    list.append((.replaced, index, match))
                } else { list.append((.removed, index, nil)) }
            }
            list += into.map { (.added, nil, $0) }
            x += 1
            y += 1
        }
        changes = list.enumerated().map { id, item in
            Change(id: id, kind: item.0, before: item.1.map { before[$0] }, after: item.2.map { after[$0] })
        }
    }

    /// Shares at least half of its words.
    private static func alike(_ a: String, _ b: String) -> Bool {
        func words(_ text: String) -> Set<Substring> { Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map { $0 }) }
        let a = words(a), b = words(b)
        return !a.isEmpty && 2 * a.intersection(b).count >= max(a.count, b.count)
    }

    /// Adds both versions to a draft holding only the passages that differ. Moved text is left out.
    func add(to draft: inout ContextDraft, before: (ContextOffer, PageDocument), after: (ContextOffer, PageDocument)) throws {
        let first = try draft.add(before.0, before.1, passages: Set(changes.filter { $0.kind != .moved }.compactMap { $0.before?.id }),
                                  notes: notes { change in change.before.map { ($0.id, change.kind == .removed ? "removed" : "replaced") } })
        try draft.add(after.0, after.1, passages: Set(changes.filter { $0.kind != .moved }.compactMap { $0.after?.id }),
                      notes: notes { change in
                          change.after.map { ($0.id, change.before.map { "replaces \(first):\($0.id)" } ?? "added") }
                      })
    }

    private func notes(_ note: (Change) -> (String, String)?) -> [String: String] {
        Dictionary(changes.filter { $0.kind != .moved }.compactMap(note)) { a, _ in a }
    }

    /// Splits a replacement into words kept, removed and added, for display.
    static func words(_ old: String, _ new: String) -> [(text: String, change: Change.Kind?)] {
        func pieces(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }
        let a = pieces(old), b = pieces(new)
        guard a.count * b.count <= 4_000_000 else { return [(old, .removed), (new, .added)] }
        let steps = b.difference(from: a)
        var gone = Set<Int>(), came = Set<Int>()
        for step in steps {
            switch step {
            case .remove(let offset, _, _): gone.insert(offset)
            case .insert(let offset, _, _): came.insert(offset)
            }
        }
        var result: [(text: String, change: Change.Kind?)] = [], x = 0, y = 0
        func push(_ text: String, _ change: Change.Kind?) {
            if let last = result.last, last.change == change { result[result.count - 1].text += " " + text } else { result.append((text, change)) }
        }
        while x < a.count || y < b.count {
            if x < a.count, gone.contains(x) { push(a[x], .removed); x += 1 }
            else if y < b.count, came.contains(y) { push(b[y], .added); y += 1 }
            else { push(a[x], nil); x += 1; y += 1 }
        }
        return result
    }
}
