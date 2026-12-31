import BloodletterWeb
import Foundation
import IchorCore
import IchorReader

/// Where a citation leads. The host opens the address, or the saved version the offer names, and shows the passage.
struct CitationTarget: Sendable, Equatable, Hashable {
    let source, passage: String
    let offer: String
    let url: URL
    let title: String
    let revision: String
    let text: String
    var label: String { "\(source):\(passage)" }

    init(_ source: ContextSource, _ passage: ContextPassage) {
        self.source = source.id
        self.passage = passage.id
        offer = source.offer.id
        url = source.offer.url
        title = source.title
        revision = source.revision
        text = passage.text
    }
}

/// Matching that ignores typography but not wording.
enum TextMatch {
    static func plain(_ text: String) -> String {
        var out = ""
        var space = true
        for scalar in text.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars {
            let next: Unicode.Scalar? = switch scalar {
            case "\u{2018}", "\u{2019}", "\u{201A}", "\u{2032}": "'"
            case "\u{201C}", "\u{201D}", "\u{201E}", "\u{2033}": "\""
            case "\u{2010}"..."\u{2015}", "\u{2212}": "-"
            case "[": "("
            case "]": ")"
            case _ where scalar.properties.isWhitespace: " "
            case _ where [.control, .format].contains(scalar.properties.generalCategory): nil
            default: scalar
            }
            guard let next else { continue }
            if next == " " { if !space { out.unicodeScalars.append(" ") }; space = true; continue }
            out.unicodeScalars.append(next)
            space = false
        }
        return space ? String(out.dropLast()) : out
    }

    /// True when `piece` appears in `text` as whole words. Both must already be plain.
    static func contains(_ text: String, _ piece: String) -> Bool { range(of: piece, in: text[...]) != nil }

    private static func range(of piece: String, in text: Substring) -> Range<String.Index>? {
        guard let first = piece.first, let last = piece.last else { return nil }
        var from = text.startIndex
        while let found = text.range(of: piece, options: .literal, range: from..<text.endIndex) {
            let before = found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
            let after = found.upperBound == text.endIndex ? nil : text[found.upperBound]
            let joined = { (a: Character, b: Character?) in a.isWordPart && (b?.isWordPart ?? false) }
            if !joined(first, before) && !joined(last, after) { return found }
            from = text.index(after: found.lowerBound)
        }
        return nil
    }

    /// Checks a quotation. An ellipsis or a bracketed insertion splits it into parts that must appear in order.
    static func quotes(_ quote: String, in passage: String) -> Bool {
        var text = quote.replacing("&lt;", with: "<").replacing("&gt;", with: ">").replacing("&amp;", with: "&")
        text = text.replacing(/\[[^\]]*\]/, with: "…").replacing("...", with: "…")
        let parts = text.split(separator: "…")
            .map { plain(String($0)).trimmingCharacters(in: CharacterSet(charactersIn: " .,;:!?\"'")) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return false }
        var rest = plain(passage)[...]
        for part in parts {
            guard let found = range(of: part, in: rest) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }
}

private extension Character {
    var isWordPart: Bool { isLetter || isNumber }
}

/// A reply as plain text runs with every citation checked against the passages that were sent.
///
/// The parser knows headings, lists, quotations, code and emphasis. Links and images become text,
/// so a reply can neither load nor open anything.
struct CitedReply: Sendable, Equatable {
    enum Finding: Sendable, Equatable {
        /// A heading, a question or a lead-in. There is nothing to check.
        case none
        /// Every quotation appears in a cited passage.
        case quoted
        /// The cited passages were sent. Whether they support the sentence is for the reader to judge.
        case cited
        case uncited
        case unknownPassage(String)
        case quoteMissing(String)
        case numberMissing(String)

        var problem: String? {
            switch self {
            case .none, .quoted, .cited: nil
            case .uncited: "No citation"
            case .unknownPassage(let label): "\(label) was not in the request"
            case .quoteMissing: "Quotation not found in the cited passage"
            case .numberMissing(let number): "\(number) is not in the cited passage"
            }
        }
    }

    enum Style: Sendable, Equatable { case plain, strong, emphasis, code }

    enum Run: Sendable, Equatable {
        case text(String, Style)
        case citation(String, CitationTarget?)
    }

    struct Claim: Sendable, Equatable, Identifiable {
        let id: Int
        let runs: [Run]
        let finding: Finding
        var text: String {
            runs.map { if case .text(let text, _) = $0 { text } else { "" } }.joined()
        }
        var targets: [CitationTarget] { runs.compactMap { if case .citation(_, let target) = $0 { target } else { nil } } }
    }

    struct Block: Sendable, Equatable, Identifiable {
        enum Kind: Sendable, Equatable { case heading(Int), paragraph, item(marker: String, depth: Int), quote, code, rule }
        let id: Int
        let kind: Kind
        let claims: [Claim]
    }

    static let limit = 1 << 20
    let blocks: [Block]
    var claims: [Claim] { blocks.flatMap(\.claims) }
    var problems: [Claim] { claims.filter { $0.finding.problem != nil } }
    /// Passages cited at least once, in the order they first appear.
    var cited: [CitationTarget] {
        var seen = Set<String>()
        return claims.flatMap(\.targets).filter { seen.insert($0.label).inserted }
    }

    init(_ reply: String, request: ContextRequest) throws {
        guard reply.utf8.count <= Self.limit else { throw Refusal("The reply is too long to show.") }
        var claims = 0
        blocks = Self.split(Self.safe(reply)).enumerated().map { id, block in
            let sentences: [[Run]] = switch block.kind {
            case .code: [[.text(block.text, .code)]]
            case .rule: []
            default: Self.sentences(Self.runs(block.text, request), whole: block.kind == .quote)
            }
            return Block(id: id, kind: block.kind, claims: sentences.map { runs in
                claims += 1
                return Claim(id: claims, runs: runs, finding: Self.check(runs, block.kind, request))
            })
        }
    }

    /// Removes characters that could hide or reorder text.
    static func safe(_ text: String) -> String {
        String(String.UnicodeScalarView(text.replacing("\r\n", with: "\n").unicodeScalars.filter {
            if $0 == "\n" || $0 == "\t" || $0 == "\u{200D}" || $0 == "\u{200C}" { return true }
            return ![.control, .format, .privateUse, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }))
    }

    // MARK: Blocks

    private static func split(_ text: String) -> [(kind: Block.Kind, text: String)] {
        var result: [(kind: Block.Kind, text: String)] = []
        var open: (kind: Block.Kind, lines: [String])?
        var fence: String?
        func close() {
            if let block = open { result.append((block.kind, block.lines.joined(separator: block.kind == .code ? "\n" : " "))) }
            open = nil
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let mark = fence {
                if trimmed == mark { fence = nil; close() } else { open?.lines.append(line) }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                close()
                fence = String(trimmed.prefix(3))
                open = (.code, [])
            } else if trimmed.isEmpty {
                close()
            } else if let match = trimmed.wholeMatch(of: /(#{1,6})\s+(.*?)\s*#*/) {
                close()
                result.append((.heading(match.1.count), String(match.2)))
            } else if trimmed.wholeMatch(of: /(\*\s*){3,}|(-\s*){3,}|(_\s*){3,}/) != nil {
                close()
                result.append((.rule, ""))
            } else if let match = line.wholeMatch(of: /(\s*)([-*+•]|\d{1,3}[.)])\s+(.*)/) {
                close()
                let marker = match.2.first!.isNumber ? String(match.2) : "•"
                open = (.item(marker: marker, depth: min(3, match.1.count / 2)), [String(match.3)])
            } else if trimmed.hasPrefix(">") {
                let text = trimmed.drop { $0 == ">" || $0 == " " }
                if open?.kind == .quote { open?.lines.append(String(text)) } else { close(); open = (.quote, [String(text)]) }
            } else if open != nil {
                open?.lines.append(trimmed)
            } else {
                open = (.paragraph, [trimmed])
            }
        }
        close()
        return result
    }

    // MARK: Runs

    private static func runs(_ text: String, _ request: ContextRequest) -> [Run] {
        var text = text
        // ![alt](address) and [label](address) would load or open. Say what they were instead.
        text = text.replacing(/!\[([^\]]*)\]\(([^)]*)\)/) { "\($0.1) (image not loaded: \($0.2))" }
        text = text.replacing(/\[([^\]]+)\]\(([^)]*)\)/) { "\($0.1) (\($0.2))" }
        var runs: [Run] = [], style = Style.plain, plain = ""
        func flush() {
            if !plain.isEmpty { runs.append(.text(plain, style)) }
            plain = ""
        }
        var rest = text[...]
        while let character = rest.first {
            if character == "[", let match = rest.prefixMatch(of: /\[\s*(S\d{1,6}\s*:\s*p\d{1,7}(?:\s*[,;]\s*S\d{1,6}\s*:\s*p\d{1,7})*)\s*\]/) {
                flush()
                for label in match.1.split(whereSeparator: { ",;".contains($0) }) {
                    let parts = label.split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces) }
                    let found = request.passage(parts[0], parts[1])
                    runs.append(.citation(parts.joined(separator: ":"), found.map { CitationTarget($0.0, $0.1) }))
                }
                rest = rest[match.range.upperBound...]
            } else if character == "`" {
                if style != .code, rest.dropFirst().contains("`") { flush(); style = .code } else if style == .code { flush(); style = .plain } else { plain.append("`") }
                rest = rest.dropFirst()
            } else if style != .code, rest.hasPrefix("**") || rest.hasPrefix("__"),
                      style == .strong || rest.dropFirst(2).contains(rest.prefix(2)) {
                flush()
                style = style == .strong ? .plain : .strong
                rest = rest.dropFirst(2)
            } else if style != .code, character == "*", style == .emphasis || (style == .plain && rest.dropFirst().first?.isWhitespace == false && rest.dropFirst().contains("*")) {
                flush()
                style = style == .emphasis ? .plain : .emphasis
                rest = rest.dropFirst()
            } else {
                plain.append(character)
                rest = rest.dropFirst()
            }
        }
        flush()
        return runs
    }

    private static let abbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "prof", "st", "no", "vs", "e.g", "i.e", "etc", "fig", "approx", "inc", "ltd", "co", "u.s", "u.k", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec"]

    /// Citations that follow a full stop belong to the sentence before it.
    private static func sentences(_ runs: [Run], whole: Bool) -> [[Run]] {
        if whole { return [runs] }
        var result: [[Run]] = [], sentence: [Run] = [], ended = false
        func finish() {
            if sentence.contains(where: { if case .text(let text, _) = $0 { !text.trimmingCharacters(in: .whitespaces).isEmpty } else { true } }) {
                result.append(sentence)
            }
            sentence = []
            ended = false
        }
        for run in runs {
            guard case .text(let text, let style) = run else { sentence.append(run); continue }
            if style == .code { if ended { finish() }; sentence.append(run); continue }
            var piece = ""
            let characters = Array(text)
            for (index, character) in characters.enumerated() {
                if ended && !character.isWhitespace && !".!?\"”’')".contains(character) {
                    if !piece.isEmpty { sentence.append(.text(piece, style)); piece = "" }
                    finish()
                }
                piece.append(character)
                guard ".!?".contains(character) else { continue }
                let next = index + 1 < characters.count ? characters[index + 1] : " "
                guard next.isWhitespace || "\"”’')".contains(next) else { continue }
                let word = characters[..<index].reversed().prefix { !$0.isWhitespace && $0 != "(" }.reversed()
                let initial = word.count == 1 && word.first!.isUppercase && word.first != "I"
                if character != "." || !(initial || abbreviations.contains(String(word).lowercased())) { ended = true }
            }
            if !piece.isEmpty { sentence.append(.text(piece, style)) }
        }
        finish()
        return result
    }

    // MARK: Checks

    private static func check(_ runs: [Run], _ kind: Block.Kind, _ request: ContextRequest) -> Finding {
        let text = runs.map { if case .text(let text, let style) = $0, style != .code { text } else { " " } }.joined()
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for case .citation(let label, nil) in runs { return .unknownPassage(label) }
        let targets = runs.compactMap { if case .citation(_, let target) = $0 { target } else { nil } }
        if targets.isEmpty {
            switch kind {
            case .heading, .code, .rule: return .none
            default:
                let words = trimmed.split { !$0.isLetter && !$0.isNumber }.count
                let numbers = trimmed.contains(where: \.isNumber)
                return trimmed.hasSuffix(":") || trimmed.hasSuffix("?") || (words < 4 && !numbers) || words == 0 ? .none : .uncited
            }
        }
        var quotes = trimmed.matches(of: /“([^”]+)”|"([^"]+)"/).map { String($0.1 ?? $0.2 ?? "") }.filter { $0.count > 1 }
        if kind == .quote { quotes = [trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "“”\""))] }
        for quote in quotes where !targets.contains(where: { TextMatch.quotes(quote, in: $0.text) }) { return .quoteMissing(quote) }
        let known = Set(targets.flatMap { Self.numbers($0.text) })
        for number in Self.numbers(trimmed) where !known.contains(number) {
            if let small = Int(number), small <= 12, targets.contains(where: { TextMatch.contains(TextMatch.plain($0.text), words[small]) }) { continue }
            return .numberMissing(number)
        }
        return quotes.isEmpty ? .cited : .quoted
    }

    private static let words = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve"]

    static func numbers(_ text: String) -> [String] {
        text.precomposedStringWithCompatibilityMapping.matches(of: /\d+(?:,\d{3})*(?:\.\d+)?/).map {
            let number = $0.output.replacing(",", with: "")
            guard number.contains(".") else { return String(number) }
            return String(number.reversed().drop { $0 == "0" }.drop { $0 == "." }.reversed())
        }
    }
}

// MARK: Export

extension CitedReply {
    /// Markdown with numbered references. Reply text is escaped, so opening the file loads nothing.
    func markdown(title: String, request: ContextRequest, reply: ProviderReply) -> String {
        let order = cited
        var lines = ["# \(Self.escaped(title))", ""]
        for block in blocks {
            let text = block.claims.map { claim in
                let body = claim.runs.map { run in
                    switch run {
                    case .text(let text, .code) where block.kind == .code: text
                    case .text(let text, .code): "`\(text.replacing("`", with: "'"))`"
                    case .text(let text, .strong): "**\(Self.escaped(text))**"
                    case .text(let text, .emphasis): "*\(Self.escaped(text))*"
                    case .text(let text, .plain): Self.escaped(text)
                    case .citation(let label, let target):
                        target.flatMap { target in order.firstIndex { $0.label == target.label } }.map { "[\($0 + 1)]" } ?? "[\(label)?]"
                    }
                }.joined()
                return body + (claim.finding.problem.map { " _(Not verified. \(Self.escaped($0)).)_" } ?? "")
            }.joined()
            switch block.kind {
            case .heading(let level): lines += [String(repeating: "#", count: min(6, level + 1)) + " " + text, ""]
            case .paragraph: lines += [text, ""]
            case .item(let marker, let depth): lines += [String(repeating: "  ", count: depth) + (marker == "•" ? "-" : marker) + " " + text]
            case .quote: lines += ["> " + text, ""]
            case .code: lines += ["````", text, "````", ""]
            case .rule: lines += ["---", ""]
            }
        }
        lines += ["", "## Sources", ""]
        for (index, target) in order.enumerated() {
            let captured = request.sources.first { $0.id == target.source }?.captured.formatted(.iso8601) ?? ""
            lines.append("\(index + 1). \(Self.escaped(target.title)), \(Self.escaped(target.url.sharedAddress)), passage \(target.passage), captured \(captured)")
        }
        lines += ["", "Written by \(Self.escaped(reply.model)) from passages the reader selected. Citations were checked by Ichor. A checked citation shows that the passage exists and that quotations match. It does not show that the passage supports the sentence."]
        return lines.joined(separator: "\n") + "\n"
    }

    private static func escaped(_ text: String) -> String {
        text.reduce(into: "") { out, character in
            if "\\`*_[]<>!#|".contains(character) { out.append("\\") }
            out.append(character)
        }
    }
}
