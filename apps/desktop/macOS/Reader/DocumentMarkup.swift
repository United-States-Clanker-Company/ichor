import Foundation

extension PageDocument {
    /// Plain HTML with no scripts, forms, styles from the page or addresses to load. Pictures are embedded or described.
    func markup(pictures: [Int: Data] = [:], style: String) -> String {
        func safe(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let tags: [Span.Mark: String] = [.strong: "strong", .em: "em", .code: "code", .sub: "sub", .sup: "sup", .mark: "mark", .strike: "s"]
        func inline(_ spans: [Span]?) -> String {
            (spans ?? []).map { span in
                var text = safe(span.t).replacingOccurrences(of: "\n", with: "<br>")
                for mark in span.m ?? [] { text = "<\(tags[mark]!)>\(text)</\(tags[mark]!)>" }
                return span.h.map { "<a href=\"\(safe($0))\">\(text)</a>" } ?? text
            }.joined()
        }
        func write(_ blocks: [Block]?) -> String {
            (blocks ?? []).map { block in
                let inner = inline(block.spans)
                switch block.kind {
                case .heading: return "<h\(min(6, (block.level ?? 2) + 1)) id=\"\(block.id)\">\(inner)</h\(min(6, (block.level ?? 2) + 1))>"
                case .paragraph: return "<p id=\"\(block.id)\">\(inner)</p>"
                case .list:
                    let tag = block.ordered == true ? "ol" : "ul"
                    return "<\(tag)\(block.start.map { " start=\"\($0)\"" } ?? "")>\(write(block.blocks))</\(tag)>"
                case .item: return "<li id=\"\(block.id)\">\(inner)\(write(block.blocks))</li>"
                case .quote: return "<blockquote>\(inner)\(write(block.blocks))</blockquote>"
                case .code: return "<pre id=\"\(block.id)\"><code>\(safe(block.text ?? ""))</code></pre>"
                case .rule: return "<hr>"
                case .table:
                    let rows = (block.rows ?? []).map { row in
                        "<tr>" + row.map { cell in
                            let tag = cell.header == true ? "th" : "td"
                            return "<\(tag) colspan=\"\(cell.colspan ?? 1)\" rowspan=\"\(cell.rowspan ?? 1)\">\(inline(cell.spans))</\(tag)>"
                        }.joined() + "</tr>"
                    }.joined()
                    return "<table id=\"\(block.id)\">\(inner.isEmpty ? "" : "<caption>\(inner)</caption>")\(rows)</table>"
                case .figure:
                    let alt = safe(block.image?.alt ?? "")
                    let picture = block.image?.id.flatMap { pictures[$0] }.map { "<img alt=\"\(alt)\" src=\"data:image/jpeg;base64,\($0.base64EncodedString())\">" }
                    return "<figure id=\"\(block.id)\">\(picture ?? "<p class=\"missing\">Picture not included\(alt.isEmpty ? "" : ": \(alt)")</p>")\(inner.isEmpty ? "" : "<figcaption>\(inner)</figcaption>")</figure>"
                }
            }.joined(separator: "\n")
        }
        let direction = self.direction == "rtl" ? " dir=\"rtl\"" : ""
        return """
        <!doctype html><html lang="\(safe(language ?? ""))"\(direction)><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <title>\(safe(title))</title><style>\(style)</style>
        <main><h1>\(safe(title))</h1>\(byline.map { "<p class=\"byline\">\(safe($0))</p>" } ?? "")
        \(write(blocks))</main></html>
        """
    }

    static let nightStyle = """
        body{background:#0b0e11;color:#dddad5;font:18px/1.55 'Literata',Georgia,serif;margin:0}main{max-width:640px;margin:0 auto;padding:44px 32px 90px}
        h1{font-size:2em;line-height:1.15}a{color:#ff7d8b}pre{background:#161b20;padding:14px;overflow:auto;font-size:.82em}table{border-collapse:collapse}
        td,th{border:1px solid #343a40;padding:6px 10px;vertical-align:top}img{max-width:100%;height:auto}blockquote{border-left:3px solid #ff354c;margin-left:0;padding-left:18px}
        .missing,.byline,figcaption{color:#9a9a97;font-size:.85em}
        """
}
