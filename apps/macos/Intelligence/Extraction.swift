import BloodletterWeb
import Foundation
import IchorCore
import IchorReader

/// Rows from a page or a provider. Each row says which passage it came from.
struct DataTable: Sendable, Equatable {
    struct Cell: Sendable, Equatable {
        let text: String
        /// False when a provider gave a value that its cited passage does not contain.
        var found = true
    }

    struct Row: Sendable, Equatable, Identifiable {
        let id: Int
        let cells: [Cell]
        let target: CitationTarget?
        var verified: Bool { cells.allSatisfy(\.found) }
    }

    struct Rejected: Sendable, Equatable { let row: Int; let reason: String }

    let title: String
    let columns: [String]
    let rows: [Row]
    var rejected: [Rejected] = []

    // MARK: From a page

    /// Every table with its spans filled in the way HTML lays them out. No provider is involved.
    static func tables(in source: ContextSource, of document: PageDocument) -> [DataTable] {
        var found: [DataTable] = []
        func walk(_ blocks: [PageDocument.Block]) {
            for block in blocks {
                if block.kind == .table, let rows = block.rows,
                   let passage = source.passages.first(where: { $0.id == block.id }),
                   let table = DataTable(rows, target: CitationTarget(source, passage), number: found.count + 1) { found.append(table) }
                walk(block.blocks ?? [])
            }
        }
        walk(document.blocks)
        return found
    }

    static func tables(in document: PageDocument, offer: ContextOffer) -> [DataTable] {
        var draft = ContextDraft(profile: offer.profile)
        guard (try? draft.add(offer, document, passages: Set(document.passages.map(\.id)))) != nil else { return [] }
        return tables(in: draft.sources[0], of: document)
    }

    init(title: String, columns: [String], rows: [Row], rejected: [Rejected] = []) {
        self.title = title
        self.columns = columns
        self.rows = rows
        self.rejected = rejected
    }

    private init?(_ rows: [[PageDocument.Cell]], target: CitationTarget, number: Int) {
        var grid = [[(text: String, header: Bool)?]](repeating: [], count: rows.count)
        for (y, row) in rows.enumerated() {
            var x = 0
            for cell in row {
                while x < grid[y].count, grid[y][x] != nil { x += 1 }
                let text = cell.spans.map(\.t).joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
                // A span ends with the table, as in HTML.
                for down in y..<min(rows.count, y + max(1, cell.rowspan ?? 1)) {
                    for across in x..<min(1024, x + max(1, cell.colspan ?? 1)) {
                        while grid[down].count <= across { grid[down].append(nil) }
                        if grid[down][across] == nil { grid[down][across] = (text, cell.header == true) }
                    }
                }
                x += max(1, cell.colspan ?? 1)
            }
        }
        let width = grid.map(\.count).max() ?? 0
        guard width > 0 else { return nil }
        let heads = grid.prefix { row in !row.isEmpty && row.allSatisfy { $0?.header ?? true } && row.contains { $0 != nil } }.count
        columns = (0..<width).map { x in
            var parts: [String] = []
            for y in 0..<heads {
                if x < grid[y].count, let text = grid[y][x]?.text, !text.isEmpty, parts.last != text { parts.append(text) }
            }
            return parts.isEmpty ? "Column \(x + 1)" : parts.joined(separator: " / ")
        }
        self.rows = grid.dropFirst(heads).enumerated().filter { $0.element.contains { $0 != nil } }.map { index, row in
            Row(id: index, cells: (0..<width).map { Cell(text: ($0 < row.count ? row[$0]?.text : nil) ?? "") }, target: target)
        }
        title = "Table \(number)"
    }

    // MARK: From a provider

    /// Accepts only the agreed shape. A row whose passage was not sent is rejected, never repaired.
    init(reply: String, request: ContextRequest) throws {
        let malformed = Refusal("The reply was not the table Ichor asked for.")
        guard reply.utf8.count <= CitedReply.limit,
              let root = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any],
              Set(root.keys) == ["rows"], let list = root["rows"] as? [Any] else { throw malformed }
        guard list.count <= 5000 else { throw Refusal("The reply has more than 5,000 rows.") }
        var rows: [Row] = [], rejected: [Rejected] = []
        for (index, item) in list.enumerated() {
            guard let row = item as? [String: Any], Set(row.keys) == ["values", "source"],
                  let values = row["values"] as? [String], let source = row["source"] as? String else { throw malformed }
            guard values.count == request.columns.count else {
                rejected.append(.init(row: index + 1, reason: "It has \(values.count) values for \(request.columns.count) fields."))
                continue
            }
            let parts = source.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).split(separator: ":").map(String.init)
            guard parts.count == 2, let (origin, passage) = request.passage(parts[0], parts[1]) else {
                rejected.append(.init(row: index + 1, reason: "It cites \(CitedReply.safe(String(source.prefix(40)))), which was not in the request."))
                continue
            }
            let text = TextMatch.plain(passage.text)
            rows.append(Row(id: index, cells: values.map { value in
                let value = CitedReply.safe(value), plain = TextMatch.plain(value)
                return Cell(text: value, found: plain.isEmpty || TextMatch.contains(text, plain))
            }, target: CitationTarget(origin, passage)))
        }
        self.init(title: "Extracted rows", columns: request.columns, rows: rows, rejected: rejected)
    }

    // MARK: Export

    func csv() -> String {
        // A leading =, +, @ or - can run as a formula when a spreadsheet opens the file.
        func field(_ text: String) -> String {
            var text = text
            if let first = text.first, "=+-@\t".contains(first), Double(text.replacing(",", with: "")) == nil { text = "'" + text }
            return text.contains { ",\"\n\r".contains($0) } ? "\"" + text.replacing("\"", with: "\"\"") + "\"" : text
        }
        let head = columns + ["Source", "Passage", "Verified"]
        let body = rows.map { row in
            row.cells.map(\.text) + [row.target?.url.sharedAddress ?? "", row.target?.passage ?? "", row.verified ? "yes" : "no"]
        }
        return ([head] + body).map { $0.map(field).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    func json() -> Data {
        struct Value: Encodable { let column, value: String; let verified: Bool }
        struct Item: Encodable { let values: [Value]; let source, passage: String? }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Columns can repeat, so values are a list and not an object.
        return try! encoder.encode(rows.map { row in
            Item(values: zip(columns, row.cells).map { Value(column: $0, value: $1.text, verified: $1.found) },
                 source: row.target?.url.sharedAddress, passage: row.target?.passage)
        })
    }
}
