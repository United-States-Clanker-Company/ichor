import CryptoKit
import Foundation

/// The versioned form in which page content leaves WebKit.
///
/// It holds prose, tables, code and figures. It cannot express scripts, styles, forms, event
/// handlers or resource loads, so nothing downstream can act on them. Search, snapshots, reader
/// mode, AI context and Bloodletter all consume this one value.
struct PageDocument: Codable, Sendable, Equatable {
    static let version = 1

    struct Span: Codable, Sendable, Equatable {
        enum Mark: String, Codable, Sendable { case strong, em, code, sub, sup, mark, strike }
        var t: String
        var m: [Mark]?
        var h: String?
    }

    struct Cell: Codable, Sendable, Equatable {
        var spans: [Span]
        var header: Bool?
        var colspan: Int?
        var rowspan: Int?
    }

    struct Picture: Codable, Sendable, Equatable {
        var id: Int?
        var width: Int
        var height: Int
        var alt: String
    }

    struct Block: Codable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable { case heading, paragraph, list, item, quote, code, table, figure, rule }
        var id: String
        var kind: Kind
        var level: Int?
        var ordered: Bool?
        var start: Int?
        var spans: [Span]?
        var text: String?
        var language: String?
        var rows: [[Cell]]?
        var image: Picture?
        var blocks: [Block]?
    }

    struct Omission: Codable, Sendable, Equatable {
        var kind: String
        var count: Int
    }

    var ichorDocument = version
    var title: String
    var byline: String?
    var site: String?
    var language: String?
    var direction: String?
    var source: String
    var captured: Double
    var omitted: [Omission]
    var blocks: [Block]

    enum CodingKeys: String, CodingKey {
        case ichorDocument = "ichor_document"
        case title, byline, site, language, direction, source, captured, omitted, blocks
    }

    struct Limits: Sendable {
        var bytes = 4 << 20, blocks = 20_000, depth = 16, columns = 64, text = 2 << 20
    }

    struct Rejected: LocalizedError, Equatable, Sendable {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    /// The only way in for bytes from a page. Block identities are reassigned here, never trusted.
    static func validated(_ data: Data, limits: Limits = Limits()) throws -> PageDocument {
        guard data.count <= limits.bytes else { throw Rejected("This page is too large to save as a document.") }
        guard let document = try? JSONDecoder().decode(PageDocument.self, from: data) else {
            throw Rejected("This page’s content could not be read as a document.")
        }
        return try validated(document, limits: limits)
    }

    static func validated(_ untrusted: PageDocument, limits: Limits = Limits()) throws -> PageDocument {
        var document = untrusted
        guard document.ichorDocument == version else { throw Rejected("Unsupported document version.") }
        guard let url = URL(string: document.source), url.isFileURL || ["http", "https"].contains(url.scheme) else {
            throw Rejected("Documents need a web or file address.")
        }
        var count = 0, characters = 0
        func clean(_ text: String) -> String {
            characters += text.utf8.count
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

    func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try! encoder.encode(self)
    }

    /// A stretch of text that can be searched, excerpted and cited. Its id is the block's id.
    struct Passage: Sendable, Equatable, Identifiable, Codable {
        let id: String
        let kind: Block.Kind
        let text: String
    }

    var passages: [Passage] {
        var result: [Passage] = []
        func walk(_ blocks: [Block]) {
            for block in blocks {
                let text = block.ownText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { result.append(Passage(id: block.id, kind: block.kind, text: text)) }
                walk(block.blocks ?? [])
            }
        }
        walk(blocks)
        return result
    }

    /// Identifies this content. Capture time and address do not change it, so an unchanged page keeps its revision.
    var revision: String {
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
    /// Text belonging to this block, without its nested blocks.
    var ownText: String {
        switch kind {
        case .code: text ?? ""
        case .table: (rows ?? []).map { $0.map { $0.spans.map(\.t).joined() }.joined(separator: " | ") }.joined(separator: "\n")
        case .figure: [image?.alt ?? "", (spans ?? []).map(\.t).joined()].filter { !$0.isEmpty }.joined(separator: "\n")
        default: (spans ?? []).map(\.t).joined()
        }
    }
}
