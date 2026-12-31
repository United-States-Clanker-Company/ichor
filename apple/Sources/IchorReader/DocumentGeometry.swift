import Foundation
import IchorCore

extension DocumentRenderer.Layout {
    /// The innermost block that has started at this height. The engine emits nested
    /// blocks in reading order and parents precede their children at a shared origin.
    public func block(at y: CGFloat) -> Block? {
        guard !blocks.isEmpty else { return nil }
        let after = blocks.partitionIndex { $0.y > y }
        return blocks[max(0, after - 1)]
    }

    func textBlocks(in document: PageDocument) -> [(id: String, text: String)] {
        var text = Dictionary(document.blocksInOrder.map { ($0.id, $0.ownText) }, uniquingKeysWith: { first, _ in first })
        text["title"] = document.title
        text["byline"] = [document.byline, document.site].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        // A leading heading with the title's text replaces the title block. Follow
        // the actual layout order so that copy, search and VoiceOver agree.
        return blocks.compactMap { block in
            guard let words = text[block.id], !words.isEmpty else { return nil }
            return (block.id, words)
        }
    }
}

/// A block-local UTF-16 range survives line wrapping and changes of measure.
public struct DocumentMatch: Sendable, Equatable {
    public static let limit = 5_000
    public let block: String
    public let range: NSRange

    package init(block: String, range: NSRange) {
        self.block = block
        self.range = range
    }

    package static func find(_ text: String, in document: PageDocument,
                             layout: DocumentRenderer.Layout? = nil) -> [Self] {
        guard !text.isEmpty else { return [] }
        let passages = layout?.textBlocks(in: document) ?? document.blocksInOrder.map { (id: $0.id, text: $0.ownText) }
        var hits: [Self] = []
        for passage in passages {
            let words = passage.text as NSString
            var from = 0
            while from < words.length {
                let range = words.range(of: text, options: [.caseInsensitive, .diacriticInsensitive],
                                        range: NSRange(location: from, length: words.length - from))
                guard range.location != NSNotFound else { break }
                hits.append(Self(block: passage.id, range: range))
                if hits.count == limit { return hits }
                from = range.location + max(1, range.length)
            }
        }
        return hits
    }

    /// A paragraph may span many screens. Use its origin only for text
    /// without a visible run.
    package func firstLine(in layout: DocumentRenderer.Layout, pieces: [DocumentRenderer.Piece]) -> Double? {
        if let piece = pieces.first(where: { $0.block == block && NSIntersectionRange(range, $0.range).length > 0 }) {
            return piece.frame.minY
        }
        return layout.blocks.first(where: { $0.id == block })?.y
    }
}

/// Bloodletter indexes each block in UTF-16. UIKit asks for positions in a
/// continuous document. Keep the original whitespace between wrapped lines.
public struct DocumentGeometry: Sendable {
    public struct Highlight: Sendable {
        enum Kind { case passage, current, other }
        let kind: Kind
        let frame: CGRect
        let picture: Bool
    }

    /// Matches use block-local UTF-16 ranges in search order. A match can cross
    /// line breaks and style runs, including a link with different ink.
    public static func highlights(in pieces: [DocumentRenderer.Piece], passage: String? = nil,
                                  matches: [(block: String, range: NSRange)], selected: Int) -> [Highlight] {
        guard passage != nil || !matches.isEmpty else { return [] }
        let byBlock = Dictionary(grouping: matches.indices, by: { matches[$0].block })
        // An explicit search can begin before the temporary passage mark expires.
        let searchingPassage = matches.indices.contains(selected) && matches[selected].block == passage
        var result = [Highlight]()
        var bounds = CGRect.null
        for piece in pieces {
            if !searchingPassage, piece.block == passage {
                if piece.picture == nil {
                    bounds = bounds.union(piece.frame)
                } else {
                    result.append(Highlight(kind: .passage, frame: piece.frame, picture: true))
                }
            }
            guard let indices = byBlock[piece.block] else { continue }
            // Search produces non-overlapping ranges. Skip the earlier hits in
            // a long block before intersecting this run with the remaining ones.
            let start = indices.partitionIndex { NSMaxRange(matches[$0].range) > piece.range.location }
            let fragment = Fragment(piece: piece, range: piece.range)
            for i in indices[start...] {
                let range = matches[i].range
                if range.location >= NSMaxRange(piece.range) { break }
                guard let rect = fragment.rect(for: range), !rect.isEmpty else { continue }
                result.append(Highlight(kind: i == selected ? .current : .other, frame: rect, picture: piece.picture != nil))
            }
        }
        if !bounds.isNull {
            result.insert(Highlight(kind: .passage, frame: bounds.insetBy(dx: -8, dy: -2), picture: false), at: 0)
        }
        return result
    }

    public struct Fragment: Sendable {
        public let piece: DocumentRenderer.Piece
        public let range: NSRange

        public func rect(for selection: NSRange) -> CGRect? {
            guard let overlap = range.intersection(selection), overlap.length > 0 else { return nil }
            if piece.picture != nil { return piece.frame }
            let i = overlap.location - range.location
            let a = piece.carets[i], b = piece.carets[i + overlap.length]
            return CGRect(x: piece.frame.minX + min(a, b), y: piece.frame.minY,
                          width: abs(b - a), height: piece.frame.height)
        }

        func caret(_ position: Int) -> CGRect {
            let offset = min(range.length, max(0, position - range.location))
            let x = piece.picture == nil ? piece.carets[offset] : (offset > 0 ? piece.frame.width : 0)
            return CGRect(x: piece.frame.minX + x, y: piece.frame.minY, width: 1, height: piece.frame.height)
        }

        func closest(to x: CGFloat) -> Int {
            let dx = x - piece.frame.minX
            guard piece.picture == nil else { return dx < piece.frame.width / 2 ? range.location : NSMaxRange(range) }
            let offsets = piece.carets
            let i = offsets.indices.min { abs(offsets[$0] - dx) < abs(offsets[$1] - dx) } ?? 0
            return range.location + i
        }
    }

    public let text: String
    public let fragments: [Fragment]
    private let blocks: [String: NSRange]
    private let rows: [Int]
    private let bottoms: [CGFloat]

    public init(document: PageDocument, layout: DocumentRenderer.Layout, pieces: [DocumentRenderer.Piece]) {
        var text = "", position = 0, ranges = [String: NSRange]()
        for (id, words) in layout.textBlocks(in: document) {
            if position > 0 { text += "\n\n"; position += 2 }
            let length = words.utf16.count
            ranges[id] = NSRange(location: position, length: length)
            text += words
            position += length
        }
        self.text = text
        self.blocks = ranges
        // Images precede text in the wire protocol. Wrapped table cells may
        // also have different reading and screen orders.
        var parts = pieces.compactMap { piece -> Fragment? in
            guard let block = ranges[piece.block], piece.range.length > 0, NSMaxRange(piece.range) <= block.length,
                  piece.picture != nil || piece.carets.count == piece.range.length + 1 else { return nil }
            return Fragment(piece: piece, range: NSRange(location: block.location + piece.range.location, length: piece.range.length))
        }
        parts.sort { $0.range.location < $1.range.location }
        fragments = parts
        let ordered = parts.indices.sorted { parts[$0].piece.frame.minY < parts[$1].piece.frame.minY }
        rows = ordered
        var bottom = -CGFloat.infinity
        bottoms = ordered.map { index in
            bottom = max(bottom, parts[index].piece.frame.maxY)
            return bottom
        }
    }

    public func range(in block: String, local: NSRange) -> NSRange? {
        guard let range = blocks[block], local.location >= 0, local.location <= range.length,
              local.length >= 0, local.length <= range.length - local.location else { return nil }
        return NSRange(location: range.location + local.location, length: local.length)
    }

    public func fragments(in selection: NSRange) -> ArraySlice<Fragment> {
        let start = fragments.partitionIndex { NSMaxRange($0.range) > selection.location }
        let end = fragments.partitionIndex { $0.range.location >= NSMaxRange(selection) }
        return fragments[start..<max(start, end)]
    }

    public func caret(at position: Int) -> CGRect {
        guard !fragments.isEmpty else { return .zero }
        let after = fragments.partitionIndex { NSMaxRange($0.range) > position }
        let before = max(0, after - 1)
        if after == fragments.count || (after > 0 && fragments[after].range.location > position) {
            return fragments[before].caret(position)
        }
        return fragments[after].caret(position)
    }

    public func nearest(to point: CGPoint) -> Fragment? {
        // Minimize distance to the actual glyph run. Stop in both directions
        // once subsequent runs cannot be closer, even for overlapping columns.
        var best: Fragment?, distance = CGFloat.infinity
        func consider(_ index: Int) {
            let candidate = fragments[rows[index]], frame = candidate.piece.frame
            let dx = max(0, frame.minX - point.x, point.x - frame.maxX)
            let dy = max(0, frame.minY - point.y, point.y - frame.maxY)
            let d = hypot(dx, dy * 2)
            if d < distance { best = candidate; distance = d }
        }
        let after = rows.partitionIndex { fragments[$0].piece.frame.minY > point.y }
        var i = after
        while i > 0 && point.y - bottoms[i - 1] <= distance { i -= 1; consider(i) }
        i = after
        while i < rows.count && fragments[rows[i]].piece.frame.minY - point.y <= distance { consider(i); i += 1 }
        return best
    }

    public func closestPosition(to point: CGPoint) -> Int? {
        nearest(to: point)?.closest(to: point.x)
    }
}

private extension Array {
    func partitionIndex(_ after: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if after(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
