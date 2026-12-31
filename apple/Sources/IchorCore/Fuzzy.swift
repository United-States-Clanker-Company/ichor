import Foundation

/// Subsequence matching that prefers word starts, runs and early matches. Text is prepared once and searched often.
public struct Fuzzy: Sendable {
    public struct Prepared: Sendable {
        fileprivate let folded: [UInt16]
        fileprivate let starts: [Bool]

        public init(_ text: String) {
            let units = Array(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).utf16.prefix(240))
            folded = units
            starts = units.indices.map { index in
                index == 0 || !Self.isWord(units[index - 1]) && Self.isWord(units[index])
            }
        }

        private static func isWord(_ unit: UInt16) -> Bool {
            (48...57).contains(unit) || (97...122).contains(unit) || (65...90).contains(unit) || unit > 127
        }
    }

    private let words: [[UInt16]]
    public var isEmpty: Bool { words.isEmpty }

    public init(_ query: String) {
        words = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).map { Array($0.utf16) }
    }

    /// Every query word must match. Higher is better, nil means no match.
    public func score(_ text: Prepared) -> Int? {
        var total = 0
        for word in words {
            guard let score = Self.score(word, text) else { return nil }
            total += score
        }
        return total - text.folded.count / 16
    }

    private static func score(_ word: [UInt16], _ text: Prepared) -> Int? {
        let hay = text.folded
        guard word.count <= hay.count else { return nil }
        // A whole-word run beats any scattered match.
        var best: Int?
        for start in 0...(hay.count - word.count) where hay[start] == word[0] {
            var length = 1
            while length < word.count && hay[start + length] == word[length] { length += 1 }
            if length == word.count {
                let score = word.count * 12 + (text.starts[start] ? 30 : 0) + max(0, 12 - start)
                if score > best ?? .min { best = score }
                if text.starts[start] { break }
            }
        }
        if let best { return best }
        // Otherwise letters must appear in order, and at least half must begin words or continue a run.
        var at = 0, anchored = 0, score = 0, previous = -2
        for unit in word {
            var found = -1, index = at
            while index < hay.count {
                if hay[index] == unit {
                    if index == previous + 1 || text.starts[index] { found = index; break }
                    if found < 0 { found = index }
                }
                index += 1
            }
            guard found >= 0 else { return nil }
            if found == previous + 1 || text.starts[found] { anchored += 1; score += 8 } else { score -= 2 }
            previous = found
            at = found + 1
        }
        return anchored * 2 >= word.count && word.count > 1 ? score : nil
    }
}
