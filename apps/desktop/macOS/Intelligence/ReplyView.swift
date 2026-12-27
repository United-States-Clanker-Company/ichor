import SwiftUI

/// A checked reply. Citations are the only links, and they go to the host, not to the network.
struct ReplyView: View {
    let reply: CitedReply
    let open: (CitationTarget) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !reply.problems.isEmpty {
                ProblemNotice("\(reply.problems.count) of \(reply.claims.filter { $0.finding != .none }.count) statements could not be checked. They are marked below.")
            }
            ForEach(reply.blocks) { block in
                switch block.kind {
                case .heading(let level):
                    Text(text(block)).font(.system(size: level < 3 ? 15 : 14, weight: .semibold)).padding(.top, 6)
                        .accessibilityAddTraits(.isHeader)
                case .paragraph: Text(text(block))
                case .item(let marker, let depth):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker).foregroundStyle(.secondary)
                        Text(text(block))
                    }.padding(.leading, CGFloat(depth) * 18)
                case .quote:
                    Text(text(block)).padding(.leading, 12)
                        .overlay(alignment: .leading) { Rectangle().fill(.white.opacity(0.25)).frame(width: 2) }
                case .code:
                    Text(text(block)).font(.system(size: 12, design: .monospaced)).padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading).background(Color.ink)
                case .rule: Divider()
                }
            }
            if !reply.cited.isEmpty {
                Text("Every unmarked citation leads to a passage you sent, and quotations match it. Whether it supports the statement is for you to judge.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 14)).lineSpacing(3).textSelection(.enabled)
        .frame(maxWidth: 680, alignment: .leading)
        .environment(\.openURL, OpenURLAction { url in
            guard let target = reply.cited.first(where: { "ichor-citation:\($0.label)" == url.absoluteString }) else { return .discarded }
            open(target)
            return .handled
        })
    }

    private func text(_ block: CitedReply.Block) -> AttributedString {
        var result = AttributedString()
        for claim in block.claims {
            for run in claim.runs {
                switch run {
                case .text(let text, let style):
                    var piece = AttributedString(text)
                    switch style {
                    case .plain: break
                    case .strong: piece.inlinePresentationIntent = .stronglyEmphasized
                    case .emphasis: piece.inlinePresentationIntent = .emphasized
                    case .code: piece.inlinePresentationIntent = .code
                    }
                    if claim.finding.problem != nil { piece.underlineStyle = .init(pattern: .dot, color: .init(Color.garnet)) }
                    result += piece
                case .citation(let label, let target):
                    var piece = AttributedString("\u{2009}[\(label)]")
                    piece.font = .system(size: 12)
                    if target != nil {
                        piece.link = URL(string: "ichor-citation:\(label)")
                        piece.foregroundColor = .garnet
                    }
                    result += piece
                }
            }
            if let problem = claim.finding.problem {
                var note = AttributedString(" (\(problem)) ")
                note.font = .system(size: 12)
                note.foregroundColor = .garnet
                result += note
            }
        }
        return result
    }
}

struct DataTableView: View {
    let table: DataTable
    var open: ((CitationTarget) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(table.title).font(.system(size: 14, weight: .semibold))
                Text("\(table.rows.count) rows").foregroundStyle(.secondary)
                Spacer()
                Button("Copy CSV") { Sharing.copy(table.csv()) }
                Menu("Export") {
                    Button("CSV…") { Sharing.save(Data(table.csv().utf8), as: "\(table.title).csv") }
                    Button("JSON…") { Sharing.save(table.json(), as: "\(table.title).json") }
                }.fixedSize()
            }
            let doubtful = table.rows.filter { !$0.verified }.count
            if doubtful > 0 { ProblemNotice("\(doubtful) rows have a value that is not in the passage they cite. Those values are underlined.") }
            ForEach(table.rejected, id: \.row) { ProblemNotice("Row \($0.row) was left out. \($0.reason)") }
            ScrollView(.horizontal) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    Section {
                        ForEach(table.rows) { row in
                            line(row.cells.map { ($0.text, $0.found) }, target: row.target)
                            Divider()
                        }
                    } header: {
                        line(table.columns.map { ($0, true) }, target: nil).fontWeight(.semibold).background(Color.chrome)
                    }
                }.frame(width: CGFloat(table.columns.count) * 150 + 80, alignment: .leading)
            }.frame(maxHeight: 420)
        }.font(.system(size: 13))
    }

    private func line(_ cells: [(String, Bool)], target: CitationTarget?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                Text(verbatim: cell.0).underline(!cell.1, pattern: .dot, color: .garnet).lineLimit(3).textSelection(.enabled)
                    .accessibilityHint(cell.1 ? "" : "Not found in the cited passage")
                    .padding(.trailing, 12).frame(width: 150, alignment: .leading)
            }
            if let target, let open {
                Button(target.label) { open(target) }.buttonStyle(.plain).foregroundStyle(Color.garnet)
                    .help("Show the passage this row came from")
            }
        }.padding(.vertical, 5)
    }
}

struct ChangesView: View {
    let changes: PageChanges

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if changes.isEmpty { Text("The two versions have the same text.").foregroundStyle(.secondary) }
            if let titles = changes.titles {
                Text("Title changed from “\(titles.before)” to “\(titles.after)”.").padding(.bottom, 10)
            }
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(changes.changes) { change in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(change.kind.rawValue.capitalized).font(.system(size: 12)).foregroundStyle(.secondary)
                            .frame(width: 62, alignment: .leading)
                        Text(text(change)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }.accessibilityElement(children: .combine)
                }
            }
        }.font(.system(size: 13))
    }

    private func text(_ change: PageChanges.Change) -> AttributedString {
        let parts: [(text: String, change: PageChanges.Change.Kind?)] = switch (change.before, change.after) {
        case (let before?, let after?) where change.kind == .replaced: PageChanges.words(before.text, after.text)
        case (let before?, nil): [(before.text, .removed)]
        case (_, let after?): [(after.text, change.kind == .added ? .added : nil)]
        default: []
        }
        return parts.reduce(into: AttributedString()) { result, part in
            var piece = AttributedString(part.text + " ")
            if part.change == .removed { piece.strikethroughStyle = .single; piece.foregroundColor = .secondary }
            if part.change == .added { piece.underlineStyle = .single; piece.foregroundColor = .garnet }
            result += piece
        }
    }
}
