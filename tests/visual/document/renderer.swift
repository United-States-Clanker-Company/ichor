import AppKit
import Foundation
import IchorCore
import IchorReader
import PDFKit

// Exercises DocumentRenderer against the real helper. Build it with DocumentRenderer.swift and
// PageDocument.swift and Confinement.swift. usage: renderer HELPER FONTS_DIR CORPUS_DIR STUCK_HELPER

func check(_ condition: Bool, _ what: String) {
    guard condition else { print("FAILED \(what)"); exit(1) }
    print("ok \(what)")
}

func failure(_ work: @Sendable () async throws -> Void) async -> DocumentRenderer.Failure? {
    do { try await work(); return nil } catch { return error as? DocumentRenderer.Failure }
}

@main struct Tests {
    static func main() async throws {
        let arguments = CommandLine.arguments
        let helper = URL(fileURLWithPath: arguments[1])
        let fonts = try DocumentRenderer.Fonts.bundled(in: URL(fileURLWithPath: arguments[2]))
        let corpus = URL(fileURLWithPath: arguments[3])
        func document(_ name: String) throws -> PageDocument {
            try PageDocument.validated(Data(contentsOf: corpus.appendingPathComponent(name + ".json")))
        }
        let style = DocumentRenderer.Style(width: 704, scale: 2)

        let renderer = try DocumentRenderer(helper: helper, fonts: fonts)
        let page = try document("docs-page")
        try await renderer.open(page)
        let layout = try await renderer.layout(style)
        check(layout.pixelWidth == 1408 && layout.blocks.contains { $0.id == "title" }, "layout names its blocks")
        let image = try await renderer.band(of: layout, top: 0, rows: 1200)
        check(image.width == 1408 && image.height == 1200, "band has the requested size")
        let last = try await renderer.band(of: layout, top: layout.pixelHeight - 10, rows: 500)
        check(last.height == 10, "band is clipped to the page")

        let pieces = try await renderer.geometry(of: layout, top: 0, rows: layout.pixelHeight)
        let texts = Dictionary(uniqueKeysWithValues: page.passages.map { ($0.id, $0.text) })
        func own(_ blocks: [PageDocument.Block]) -> [String: String] {
            blocks.reduce(into: [:]) { $0[$1.id] = $1.ownText; $0.merge(own($1.blocks ?? [])) { a, _ in a } }
        }
        let full = own(page.blocks)
        var drawn: [String: String] = [:]
        for piece in pieces where full[piece.block] != nil {
            drawn[piece.block, default: ""] += (full[piece.block]! as NSString).substring(with: piece.range)
        }
        let bare = { (text: String) in text.filter { !$0.isWhitespace && $0 != "|" } }
        check(texts.keys.allSatisfy { bare(full[$0]!) == bare(drawn[$0] ?? "") }, "ranges cover every block's own text")
        check(pieces.contains { $0.link == "https://example.com/ichor" }, "links carry their target")

        let first = try await renderer.exportPDF(), second = try await renderer.exportPDF()
        check(first == second && first.count > 10_000, "export repeats byte for byte")
        let file = PDFDocument(data: first)
        let words = { (text: String) in Set(text.split { !$0.isLetter }.map(String.init)) }
        check(words(full.values.joined(separator: " ")).subtracting(words(file?.string ?? "")).isEmpty, "every word can be selected in the PDF")
        let links = (0..<(file?.pageCount ?? 0)).flatMap { file!.page(at: $0)!.annotations.compactMap(\.url?.absoluteString) }
        check(links == ["https://example.com/ichor"], "links survive in the PDF")

        let narrower = try await renderer.layout(.init(width: 500, scale: 2))
        check(await failure { _ = try await renderer.band(of: layout, top: 0, rows: 10) } == .superseded, "an old layout is refused")
        _ = try await renderer.band(of: narrower, top: 0, rows: 10)

        // Concurrent calls keep their own replies.
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for i in 0..<40 {
                group.addTask {
                    if i % 2 == 0 { return try await renderer.band(of: narrower, top: i, rows: i + 1).height == i + 1 }
                    return try await !renderer.geometry(of: narrower, top: 100, rows: 400).isEmpty
                }
            }
            for try await good in group where !good { check(false, "concurrent replies") }
        }
        check(true, "concurrent calls keep their own replies")

        let cancelled = Task { try await renderer.band(of: narrower, top: 0, rows: 900) }
        cancelled.cancel()
        do { _ = try await cancelled.value; check(false, "cancellation") } catch { check(error is CancellationError, "a cancelled call throws CancellationError") }
        check(try await renderer.band(of: narrower, top: 0, rows: 5).height == 5, "the renderer survives cancellation")

        try await renderer.open(document("cjk"))
        if case .unsupported = await failure({ _ = try await renderer.layout(style) }) { check(true, "missing characters are unsupported") }
        else { check(false, "missing characters are unsupported") }
        try await renderer.open(document("table-columns"))
        if case .unsupported = await failure({ _ = try await renderer.layout(style) }) { check(true, "a table that cannot fit is unsupported") }
        else { check(false, "a table that cannot fit is unsupported") }
        try await renderer.open(page)
        _ = try await renderer.layout(style)
        check(true, "the session continues after a refusal")

        await renderer.close()
        check(await failure { try await renderer.open(page) } == .failed("It was closed."), "a closed renderer fails")

        let stuck = try DocumentRenderer(helper: URL(fileURLWithPath: arguments[4]), fonts: fonts, deadline: 0.3)
        let started = Date()
        check(await failure { try await stuck.open(page) } == .failed("It took longer than its deadline."), "a stuck helper is killed at its deadline")
        check(Date().timeIntervalSince(started) < 2, "the deadline is prompt")

        check(await failure { _ = try DocumentRenderer(helper: URL(fileURLWithPath: "/nonexistent"), fonts: fonts) }
              == .failed("Its helper is missing."), "a missing helper fails")
        print("DocumentRenderer passed")
    }
}
