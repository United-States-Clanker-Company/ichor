import CryptoKit
import Foundation

/// The versioned document shared by live pages, Reader and Recall.
///
/// It holds prose, tables, code and figures. It cannot express scripts, styles, forms, event
/// handlers or resource loads, so nothing downstream can act on them. Search, snapshots, reader
/// mode, AI context and Bloodletter all consume this one value.
public struct PageDocument: Codable, Sendable, Equatable {
    public static let version = 1

    public struct Span: Codable, Sendable, Equatable {
        public enum Mark: String, Codable, Sendable { case strong, em, code, sub, sup, mark, strike }
        public var t: String
        public var m: [Mark]?
        public var h: String?

        public init(t: String, m: [Mark]? = nil, h: String? = nil) {
            self.t = t
            self.m = m
            self.h = h
        }
    }

    public struct Cell: Codable, Sendable, Equatable {
        public var spans: [Span]
        public var header: Bool?
        public var colspan: Int?
        public var rowspan: Int?

        public init(spans: [Span], header: Bool? = nil, colspan: Int? = nil, rowspan: Int? = nil) {
            self.spans = spans
            self.header = header
            self.colspan = colspan
            self.rowspan = rowspan
        }
    }

    public struct Picture: Codable, Sendable, Equatable {
        public var id: Int?
        public var width: Int
        public var height: Int
        public var alt: String

        public init(id: Int? = nil, width: Int, height: Int, alt: String) {
            self.id = id
            self.width = width
            self.height = height
            self.alt = alt
        }
    }

    public struct Block: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable { case heading, paragraph, list, item, quote, code, table, figure, rule }
        public var id: String
        public var kind: Kind
        public var level: Int?
        public var ordered: Bool?
        public var start: Int?
        public var spans: [Span]?
        public var text: String?
        public var language: String?
        public var rows: [[Cell]]?
        public var image: Picture?
        public var blocks: [Block]?

        public init(id: String, kind: Kind, level: Int? = nil, ordered: Bool? = nil, start: Int? = nil, spans: [Span]? = nil,
                    text: String? = nil, language: String? = nil, rows: [[Cell]]? = nil, image: Picture? = nil, blocks: [Block]? = nil) {
            self.id = id
            self.kind = kind
            self.level = level
            self.ordered = ordered
            self.start = start
            self.spans = spans
            self.text = text
            self.language = language
            self.rows = rows
            self.image = image
            self.blocks = blocks
        }
    }

    public struct Omission: Codable, Sendable, Equatable {
        public var kind: String
        public var count: Int

        public init(kind: String, count: Int) {
            self.kind = kind
            self.count = count
        }
    }

    public var ichorDocument: Int
    public var title: String
    public var byline: String?
    public var site: String?
    public var language: String?
    public var direction: String?
    public var source: String
    public var captured: Double
    public var omitted: [Omission]
    public var blocks: [Block]

    public init(ichorDocument: Int = PageDocument.version, title: String, byline: String? = nil, site: String? = nil,
                language: String? = nil, direction: String? = nil, source: String, captured: Double, omitted: [Omission], blocks: [Block]) {
        self.ichorDocument = ichorDocument
        self.title = title
        self.byline = byline
        self.site = site
        self.language = language
        self.direction = direction
        self.source = source
        self.captured = captured
        self.omitted = omitted
        self.blocks = blocks
    }

    enum CodingKeys: String, CodingKey {
        case ichorDocument = "ichor_document"
        case title, byline, site, language, direction, source, captured, omitted, blocks
    }

    public struct Limits: Sendable {
        public var bytes: Int
        public var blocks: Int
        public var depth: Int
        public var columns: Int
        public var text: Int

        public init(bytes: Int = 4 << 20, blocks: Int = 20_000, depth: Int = 16, columns: Int = 64, text: Int = 2 << 20) {
            self.bytes = bytes
            self.blocks = blocks
            self.depth = depth
            self.columns = columns
            self.text = text
        }
    }

    public struct Rejected: LocalizedError, Equatable, Sendable {
        public let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    /// The only way in for bytes from a page. Block identities are reassigned here, never trusted.
    public static func validated(_ data: Data, limits: Limits = Limits()) throws -> PageDocument {
        guard data.count <= limits.bytes else { throw Rejected("This page is too large to save as a document.") }
        guard let document = try? JSONDecoder().decode(PageDocument.self, from: data) else {
            throw Rejected("This page’s content could not be read as a document.")
        }
        return try validated(document, limits: limits)
    }

    public static func validated(_ untrusted: PageDocument, limits: Limits = Limits()) throws -> PageDocument {
        var document = untrusted
        guard document.ichorDocument == version else { throw Rejected("Unsupported document version.") }
        guard document.captured.isFinite else { throw Rejected("The document has an invalid capture time.") }
        guard let url = URL(string: document.source), url.isFileURL || ["http", "https"].contains(url.scheme) else {
            throw Rejected("Documents need a web or file address.")
        }
        var count = 0, characters = 0
        func clean(_ text: String) -> String {
            characters += text.utf8.count
            // Most pages arrive already clean. Only C0, DEL and C1 scalars
            // can be controls, so avoid copying every paragraph on indexing.
            guard text.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) else {
                return text
            }
            return String(String.UnicodeScalarView(text.unicodeScalars.filter {
                $0 == "\n" || $0 == "\t" || $0.properties.generalCategory != .control
            }))
        }
        func link(_ text: String?) -> String? {
            guard let text, text.utf8.count <= 4096, let url = URL(string: text),
                  ["http", "https", "mailto"].contains(url.scheme?.lowercased()) else { return nil }
            return text
        }
        func spans(_ list: [Span]?) -> [Span]? {
            list?.map { Span(t: clean($0.t), m: $0.m, h: link($0.h)) }
        }
        func walk(_ list: [Block], depth: Int) throws -> [Block] {
            guard depth <= limits.depth else { throw Rejected("This page nests its content too deeply.") }
            return try list.map { block in
                count += 1
                guard count <= limits.blocks else { throw Rejected("This page has too many blocks.") }
                var next = block
                next.id = "p\(count)"
                next.level = block.level.map { min(6, max(1, $0)) }
                next.start = block.start.map { min(1_000_000, max(0, $0)) }
                next.spans = spans(block.spans)
                next.text = block.text.map(clean)
                next.language = block.language.map { String(clean($0).prefix(32)) }
                next.rows = try block.rows?.map { row in
                    guard row.count <= limits.columns else { throw Rejected("This page has a table that is too wide.") }
                    return row.map {
                        Cell(spans: spans($0.spans) ?? [], header: $0.header,
                             colspan: $0.colspan.map { min(limits.columns, max(1, $0)) },
                             rowspan: $0.rowspan.map { min(1000, max(1, $0)) })
                    }
                }
                if let image = block.image {
                    if let id = image.id, UInt32(exactly: id) == nil {
                        throw Rejected("This page has an invalid image identifier.")
                    }
                    guard (0...100_000).contains(image.width), (0...100_000).contains(image.height) else {
                        throw Rejected("This page has an image with invalid dimensions.")
                    }
                    next.image = Picture(id: image.id, width: image.width, height: image.height, alt: clean(image.alt))
                }
                next.blocks = try block.blocks.map { try walk($0, depth: depth + 1) }
                return next
            }
        }
        document.title = String(clean(document.title).prefix(1000))
        document.byline = document.byline.map { String(clean($0).prefix(500)) }
        document.site = document.site.map { String(clean($0).prefix(200)) }
        document.omitted = document.omitted.prefix(32).map { Omission(kind: String(clean($0.kind).prefix(40)), count: max(0, $0.count)) }
        document.blocks = try walk(document.blocks, depth: 1)
        guard characters <= limits.text else { throw Rejected("This page has too much text to save as a document.") }
        return document
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// A stretch of text that can be searched, excerpted and cited. Its id is the block's id.
    public struct Passage: Sendable, Equatable, Identifiable, Codable {
        public let id: String
        public let kind: Block.Kind
        public let text: String

        public init(id: String, kind: Block.Kind, text: String) {
            self.id = id
            self.kind = kind
            self.text = text
        }
    }

    private func forEachBlock(_ visit: (Block) -> Void) {
        func walk(_ list: [Block]) {
            for block in list {
                visit(block)
                if let nested = block.blocks { walk(nested) }
            }
        }
        walk(blocks)
    }

    public var blocksInOrder: [Block] {
        var result: [Block] = []
        forEachBlock { result.append($0) }
        return result
    }

    public var hasPassages: Bool {
        func hasText(_ block: Block) -> Bool {
            block.passage != nil || block.blocks?.contains(where: hasText) == true
        }
        return blocks.contains(where: hasText)
    }

    public var passages: [Passage] {
        var result: [Passage] = []
        forEachBlock { block in
            if let passage = block.passage { result.append(passage) }
        }
        return result
    }

    /// A saved edition must agree on block IDs, links, table cells and figure
    /// slots as well as text. Capture time and source address are not content.
    public var revision: String {
        var content = self
        content.captured = 0
        content.source = ""
        guard let bytes = try? content.encoded() else { return textRevision }
        return "d2-" + SHA256.hash(data: bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Older profiles joined snapshots to the text index with this key.
    var textRevision: String {
        var hash = SHA256()
        hash.update(data: Data(title.utf8))
        for passage in passages {
            hash.update(data: Data([0]))
            hash.update(data: Data(passage.kind.rawValue.utf8))
            hash.update(data: Data([0]))
            hash.update(data: Data(passage.text.utf8))
        }
        return hash.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

extension PageDocument.Block {
    fileprivate var passage: PageDocument.Passage? {
        let text = ownText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : .init(id: id, kind: kind, text: text)
    }

    /// Text belonging to this block, without its nested blocks.
    public var ownText: String {
        switch kind {
        case .code: text ?? ""
        case .table: (rows ?? []).map { $0.map { $0.spans.map(\.t).joined() }.joined(separator: " | ") }.joined(separator: "\n")
        case .figure: [image?.alt ?? "", (spans ?? []).map(\.t).joined()].filter { !$0.isEmpty }.joined(separator: "\n")
        default: (spans ?? []).map(\.t).joined()
        }
    }
}
