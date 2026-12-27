import Foundation

/// Splits text into the terms that are indexed and searched.
///
/// Case, accents and width are ignored and English endings are removed. Scripts written
/// without spaces become overlapping pairs of characters. Indexing, matching and highlighting
/// all go through here, so they always agree on what a word is.
enum Words {
    struct Term: Equatable {
        var text: String
        /// Where the word sits in the source's UTF-8.
        var range: Range<Int>
        /// How many words come before it.
        var place: Int
    }

    static func terms(_ text: String) -> [Term] {
        var result: [Term] = []
        result.reserveCapacity(text.utf8.count / 6)
        scan(text) { result.append($0) }
        return result
    }

    /// Only terms that could equal or extend one of `wanted`, which is far quicker for a few of them.
    static func terms(_ text: String, near wanted: [String]) -> [Term] {
        var result: [Term] = []
        // Stemming never changes the first two letters.
        scan(text, starting: Starts(wanted)) { result.append($0) }
        return result
    }

    /// The same terms, as text for the index.
    static func joined(_ text: String, stems: Bool = true) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        scan(text, stems: stems) {
            if !result.isEmpty { result.append(" ") }
            result.append($0.text)
        }
        return result
    }

    /// The first two letters of some terms, for passing over other words cheaply.
    private struct Starts {
        private var pairs: [UInt16] = []
        private var letters: (UInt64, UInt64) = (0, 0)
        private var allowsAll = false

        init(_ terms: [String]) {
            for term in terms {
                let start = Array(term.utf8.prefix(2))
                guard start.count == 2, start[0] < 128 else { allowsAll = allowsAll || start.count < 2; continue }
                pairs.append(UInt16(start[0]) << 8 | UInt16(start[1]))
                if start[0] < 64 { letters.0 |= 1 << start[0] } else { letters.1 |= 1 << (start[0] - 64) }
            }
        }

        @inline(__always) func allow(_ first: UInt8, _ second: UInt8) -> Bool {
            if allowsAll { return true }
            let first = first &- 65 < 26 ? first | 32 : first
            guard (first < 64 ? letters.0 >> first : letters.1 >> (first - 64)) & 1 == 1 else { return false }
            let pair = UInt16(first) << 8 | UInt16(second &- 65 < 26 ? second | 32 : second)
            return pairs.contains(pair)
        }
    }

    private static func scan(_ text: String, stems: Bool = true, starting: Starts? = nil, _ take: (Term) -> Void) {
        var text = text, place = 0
        func emit(_ term: String, _ range: Range<Int>) {
            take(Term(text: term, range: range, place: place))
            place += 1
        }
        text.withUTF8 { bytes in
            var at = 0, start = 0
            var ascii = true
            var pending: (scalar: Unicode.Scalar, range: Range<Int>, paired: Bool)?
            func word(_ end: Int) {
                guard end > start else { return }
                let slice = UnsafeBufferPointer(rebasing: bytes[start..<end])
                if ascii {
                    if let starting, slice.count > 1, !starting.allow(slice[0], slice[1]) {
                        place += 1
                        return
                    }
                    let lowered = slice.map { $0 | ($0 &- 65 < 26 ? 32 : 0) }
                    emit(stems ? stem(lowered) : String(decoding: lowered, as: UTF8.self), start..<end)
                } else {
                    let folded = String(decoding: slice, as: UTF8.self)
                        .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
                    emit(stems && folded.utf8.allSatisfy { $0 < 128 } ? stem(Array(folded.utf8)) : folded, start..<end)
                }
            }
            func flushPair() {
                if let last = pending, !last.paired { emit(String(last.scalar), last.range) }
                pending = nil
            }
            while at < bytes.count {
                let byte = bytes[at]
                if byte < 128 {
                    let letter = (byte | 32) &- 97 < 26 || byte &- 48 < 10
                    if letter {
                        flushPair()
                    } else {
                        word(at)
                        flushPair()
                        ascii = true
                        start = at + 1
                    }
                    at += 1
                    continue
                }
                let size = byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
                let end = min(at + size, bytes.count)
                var value = UInt32(byte) & (size == 2 ? 0x1F : size == 3 ? 0x0F : 0x07)
                for index in at + 1..<end { value = value << 6 | UInt32(bytes[index] & 0x3F) }
                let scalar = Unicode.Scalar(value) ?? " "
                if unspaced(value) {
                    word(at)
                    ascii = true
                    start = end
                    if let last = pending { emit(String(last.scalar) + String(scalar), last.range.lowerBound..<end) }
                    pending = (scalar, at..<end, pending != nil)
                } else if scalar.properties.isAlphabetic || scalar.properties.numericType != nil || scalar.properties.generalCategory == .nonspacingMark {
                    flushPair()
                    ascii = false
                } else {
                    word(at)
                    flushPair()
                    ascii = true
                    start = end
                }
                at = end
            }
            word(bytes.count)
            flushPair()
        }
    }

    // Thai, Lao, Khmer, Burmese, kana, Han and Hangul.
    private static func unspaced(_ value: UInt32) -> Bool {
        switch value {
        case 0x0E01...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3041...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xAC00...0xD7A3, 0xF900...0xFAFF, 0x20000...0x323AF: true
        default: false
        }
    }

    /// Porter's algorithm, with British "-ise" and "-isation" read as "-ize" and "-ization".
    static func stem(_ word: [UInt8]) -> String {
        guard word.count > 2, word.count < 40, !word.contains(where: { $0 < 97 }) else { return String(decoding: word, as: UTF8.self) }
        var stemmer = Stemmer(word)
        stemmer.run()
        return String(decoding: stemmer.b, as: UTF8.self)
    }

    private struct Stemmer {
        var b: [UInt8]
        init(_ word: [UInt8]) { b = word }

        func consonant(_ i: Int) -> Bool {
            switch b[i] {
            case 97, 101, 105, 111, 117: false
            case 121: i == 0 || !consonant(i - 1)
            default: true
            }
        }

        /// How many vowel-consonant runs the first `end` letters hold.
        func measure(_ end: Int) -> Int {
            var count = 0, vowel = false
            for i in 0..<end {
                if consonant(i) { if vowel { count += 1 }; vowel = false } else { vowel = true }
            }
            return count
        }

        func hasVowel(_ end: Int) -> Bool { (0..<end).contains { !consonant($0) } }
        func ends(_ suffix: StaticString) -> Bool {
            let size = suffix.utf8CodeUnitCount
            guard b.count > size else { return false }
            return (0..<size).allSatisfy { b[b.count - size + $0] == suffix.utf8Start[$0] }
        }
        func doubled() -> Bool { b.count > 1 && b[b.count - 1] == b[b.count - 2] && consonant(b.count - 1) }
        func cvc(_ end: Int) -> Bool {
            end > 2 && consonant(end - 1) && !consonant(end - 2) && consonant(end - 3) && ![119, 120, 121].contains(b[end - 1])
        }

        mutating func replace(_ suffix: StaticString, _ with: StaticString, above: Int = 0) -> Bool {
            guard ends(suffix) else { return false }
            let end = b.count - suffix.utf8CodeUnitCount
            if measure(end) > above {
                b.removeSubrange(end...)
                b.append(contentsOf: UnsafeBufferPointer(start: with.utf8Start, count: with.utf8CodeUnitCount))
            }
            return true
        }

        mutating func run() {
            if ends("sses") || ends("ies") { b.removeLast(2) } else if ends("s") && !ends("ss") { b.removeLast() }
            if ends("eed") {
                if measure(b.count - 3) > 0 { b.removeLast() }
            } else if ends("ed") && hasVowel(b.count - 2) || ends("ing") && hasVowel(b.count - 3) {
                b.removeLast(ends("ed") ? 2 : 3)
                if ends("at") || ends("bl") || ends("iz") || ends("is") && b.count > 4 { b.append(101) }
                else if doubled() && ![108, 115, 122].contains(b[b.count - 1]) { b.removeLast() }
                else if measure(b.count) == 1 && cvc(b.count) { b.append(101) }
            }
            if ends("y") && hasVowel(b.count - 1) { b[b.count - 1] = 105 }
            _ = replace("isation", "ize") || replace("ise", "ize", above: 1) || replace("iser", "ize")
            _ = replace("ational", "ate") || replace("tional", "tion") || replace("enci", "ence") || replace("anci", "ance")
                || replace("izer", "ize") || replace("abli", "able") || replace("alli", "al") || replace("entli", "ent")
                || replace("eli", "e") || replace("ousli", "ous") || replace("ization", "ize") || replace("ation", "ate")
                || replace("ator", "ate") || replace("alism", "al") || replace("iveness", "ive") || replace("fulness", "ful")
                || replace("ousness", "ous") || replace("aliti", "al") || replace("iviti", "ive") || replace("biliti", "ble")
            _ = replace("icate", "ic") || replace("ative", "") || replace("alize", "al") || replace("iciti", "ic")
                || replace("ical", "ic") || replace("ful", "") || replace("ness", "")
            if ends("ion") && b.count > 4 && [115, 116].contains(b[b.count - 4]) {
                if measure(b.count - 3) > 1 { b.removeLast(3) }
            } else {
                _ = replace("al", "", above: 1) || replace("ance", "", above: 1) || replace("ence", "", above: 1) || replace("er", "", above: 1)
                    || replace("ic", "", above: 1) || replace("able", "", above: 1) || replace("ible", "", above: 1) || replace("ant", "", above: 1)
                    || replace("ement", "", above: 1) || replace("ment", "", above: 1) || replace("ent", "", above: 1) || replace("ou", "", above: 1)
                    || replace("ism", "", above: 1) || replace("ate", "", above: 1) || replace("iti", "", above: 1) || replace("ous", "", above: 1)
                    || replace("ive", "", above: 1) || replace("ize", "", above: 1)
            }
            if ends("e") {
                let count = measure(b.count - 1)
                if count > 1 || count == 1 && !cvc(b.count - 1) { b.removeLast() }
            }
            if ends("ll") && measure(b.count) > 1 { b.removeLast() }
        }
    }
}
