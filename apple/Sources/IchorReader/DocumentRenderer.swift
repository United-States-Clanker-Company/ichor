import CoreGraphics
import Foundation
import IchorCore

/// Draws one `PageDocument` with Bloodletter using the host transport.
///
///     // Given a renderer initialized with fonts and the platform transport
///     try await renderer.open(document, pictures: pictures)
///     let layout = try await renderer.layout(style)                       // points and device pixels
///     let image = try await renderer.band(of: layout, top: 0, rows: 1600) // device rows
///     let pieces = try await renderer.geometry(of: layout, top: 0, rows: 1600)
///     let pdf = try await renderer.exportPDF()
///
/// `Failure.unsupported` means the document cannot be drawn faithfully.
/// `Failure.failed` ends the current renderer session.
/// `Failure.superseded` means a newer `layout` replaced the one passed in.
/// Calls run in order. A cancelled call throws once the request ahead of it ends. Releasing the
/// renderer or calling `close()` ends the session.
public actor DocumentRenderer {
    public enum Failure: LocalizedError, Equatable {
        case unsupported(String), failed(String), superseded

        public var errorDescription: String? {
            switch self {
            case .unsupported(let reason): "This page needs the full browser. \(reason)"
            case .failed(let reason): "The reader stopped. \(reason)"
            case .superseded: "The page was laid out again."
            }
        }
    }

    /// Font files by the part they play. A part without a font borrows another one.
    public struct Fonts: Sendable {
        public var body: Data
        public var italic, bold, boldItalic, mono, display, symbols: Data?

        public static func bundled(in folder: URL) throws -> Fonts {
            func font(_ name: String) throws -> Data {
                try Data(contentsOf: folder.appendingPathComponent(name + ".ttf"), options: .mappedIfSafe)
            }
            return try Fonts(body: font("Literata-Regular"), italic: font("Literata-Italic"), bold: font("Literata-Bold"),
                             boldItalic: font("Literata-BoldItalic"), mono: font("JetBrainsMono-Regular"),
                             display: font("GrenzeGotisch"), symbols: font("IchorSymbols-Regular"))
        }

        fileprivate var roles: [Data?] { [body, italic, bold, boldItalic, mono, display, symbols] }
    }

    /// Decoded pixels for the picture whose block names `id`, packed as RGB.
    public struct Picture: Sendable {
        public var id: Int
        public var width: Int
        public var height: Int
        public var rgb: Data

        public init(id: Int, width: Int, height: Int, rgb: Data) {
            self.id = id
            self.width = width
            self.height = height
            self.rgb = rgb
        }

        var hasValidPixels: Bool {
            (1...16384).contains(width) && (1...16384).contains(height) && rgb.count == width * height * 3
        }
    }

    /// Colors are written as "#RRGGBB".
    public struct Colors: Encodable, Sendable, Equatable {
        public var paper = "#FAF7F2", ink = "#1C1917", muted = "#6B625C", link = "#8B1E2D", rule = "#D9D2C7"
        public var codeInk = "#1C1917", codePaper = "#F0EBE1", mark = "#F3E3A6"

        public init(paper: String = "#FAF7F2", ink: String = "#1C1917", muted: String = "#6B625C",
                    link: String = "#8B1E2D", rule: String = "#D9D2C7", codeInk: String = "#1C1917",
                    codePaper: String = "#F0EBE1", mark: String = "#F3E3A6") {
            self.paper = paper
            self.ink = ink
            self.muted = muted
            self.link = link
            self.rule = rule
            self.codeInk = codeInk
            self.codePaper = codePaper
            self.mark = mark
        }

        enum CodingKeys: String, CodingKey {
            case paper, ink, muted, link, rule, mark, codeInk = "code_ink", codePaper = "code_paper"
        }
    }

    /// Lengths are in points. `measure` caps the text column, which is centered in `width`.
    public struct Style: Encodable, Sendable, Equatable {
        public var width: Double
        public var scale: Double
        public var size = 18.0
        public var measure = 640.0
        public var margin = 32.0
        public var leading = 1.55
        public var colors = Colors()

        public init(width: Double, scale: Double, size: Double = 18, measure: Double = 640, margin: Double = 32,
                    leading: Double = 1.55, colors: Colors = Colors()) {
            self.width = width
            self.scale = scale
            self.size = size
            self.measure = measure
            self.margin = margin
            self.leading = leading
            self.colors = colors
        }
    }

    public struct Sheet: Encodable, Sendable, Equatable {
        public var width = 612.0, height = 792.0, margin = 60.0, size = 11.0, leading = 1.5
        public var colors = Colors(paper: "#FFFFFF")

        public init() {}

        enum CodingKeys: String, CodingKey {
            case width = "page_width", height = "page_height", margin, size, leading, colors
        }
    }

    /// Where each block landed. The title and byline appear as blocks named "title" and "byline".
    public struct Layout: Sendable, Equatable {
        public struct Block: Sendable, Equatable {
            public var id: String
            public var y: Double
            public var height: Double
        }
        // Two sessions can both be on revision one and have identical dimensions.
        fileprivate var session = UUID()
        public fileprivate(set) var revision = 0
        public var height: Double
        public var pixelWidth: Int
        public var pixelHeight: Int
        public var blocks: [Block]
    }

    /// A stretch of drawn text, or a picture. `range` counts UTF-16 units of the block's `ownText`.
    /// `carets` holds the offset from `frame.minX` before each unit and after the last.
    public struct Piece: Sendable, Equatable {
        public var block: String
        public var range: NSRange
        public var frame: CGRect
        public var carets: [Double]
        public var link: String?
        public var picture: Int?
    }

    private let transport: Transport
    private let session = UUID()
    private var current: Layout?
    private var revision = 0
    private var documentRevision: Int?
    private var suppliedPictures = false

    #if os(macOS)
    public init(helper url: URL, fonts: Fonts, deadline: TimeInterval = 5) throws {
        try self.init(transport: Transport(url, deadline: deadline), fonts: fonts)
    }
    #else
    private typealias Transport = NativeSession

    public init(fonts: Fonts) throws {
        try self.init(transport: NativeSession(), fonts: fonts)
    }

    /// Extracting inert HTML does not require loading any typefaces.
    public static func extractHTML(_ html: Data, baseURL: URL) async throws -> ExtractedWebPage {
        let renderer = try DocumentRenderer(transport: NativeSession(), fonts: nil)
        return try await renderer.extractHTML(html, baseURL: baseURL)
    }
    #endif

    private init(transport: Transport, fonts: Fonts?) {
        self.transport = transport
        guard let fonts else { return }
        // Replies are read later, in order, so the helper loads fonts while the host prepares the page.
        for (role, data) in fonts.roles.enumerated() {
            guard let data else { continue }
            transport.send("F", Data([UInt8(role)]) + data, expecting: "K", limit: 0) { _ in }
        }
    }

    /// A text-only document can be replaced. Pictures are registered by ID for
    /// the lifetime of the session, so use a new renderer after supplying any.
    public func open(_ document: PageDocument, pictures: [Picture] = []) async throws {
        current = nil
        documentRevision = nil
        revision += 1
        let mine = revision
        guard !suppliedPictures else {
            throw transport.reject("Open a new renderer before replacing an illustrated document.")
        }
        for picture in pictures {
            guard UInt32(exactly: picture.id) != nil, picture.hasValidPixels else {
                throw Failure.failed("A picture has invalid dimensions.")
            }
            var payload = Data(capacity: 12 + picture.rgb.count)
            for value in [picture.id, picture.width, picture.height] { payload.append(big: value) }
            payload.append(picture.rgb)
            // Cancellation can discard an acknowledgement after the session stored the pixels.
            suppliedPictures = true
            _ = try await ask("I", payload, expecting: "K", limit: 0)
            guard mine == revision else { throw Failure.superseded }
        }
        let data = try document.encoded()
        guard data.count <= 4 << 20 else { throw Failure.unsupported("It is larger than 4 MiB.") }
        _ = try await ask("D", data, expecting: "K", limit: 0)
        guard mine == revision else { throw Failure.superseded }
        documentRevision = mine
    }

    public func layout(_ style: Style) async throws -> Layout {
        guard documentRevision != nil else { throw Failure.failed("Open a document before laying it out.") }
        current = nil
        revision += 1
        let mine = revision
        let reply = try await ask("L", JSONEncoder().encode(style), expecting: "M", limit: 8 << 20)
        guard mine == revision else { throw Failure.superseded }
        guard let summary = try? JSONDecoder().decode(Summary.self, from: reply),
              summary.pixel_width == Int(exactly: (style.width * style.scale).rounded()),
              (1...Int(UInt32.max)).contains(summary.pixel_height), summary.height.isFinite,
              summary.blocks.allSatisfy({ $0.y.isFinite && $0.height.isFinite && $0.height >= 0 }),
              zip(summary.blocks, summary.blocks.dropFirst()).allSatisfy({ $0.y <= $1.y })
        else { throw transport.reject("It described an impossible layout.") }
        if summary.missing > 0 {
            let sample = String(String.UnicodeScalarView(summary.unknown.prefix(8).compactMap(Unicode.Scalar.init)))
            throw Failure.unsupported("Its fonts lack \(summary.missing) characters, such as \(sample).")
        }
        let layout = Layout(session: session, revision: mine, height: summary.height, pixelWidth: summary.pixel_width,
                            pixelHeight: summary.pixel_height, blocks: summary.blocks)
        current = layout
        return layout
    }

    /// Emits a validated binary retained GPU scene (`BLSC` v1) for `[top, top + rows)` (or the
    /// entire document when `rows == 0`) with delta 8-bit glyph masks for direct Metal drawing.
    /// Request a new layout after cancelling a scene, since its masks may have been consumed.
    public func gpuScene(of layout: Layout, top: Int = 0, rows: Int = 0) async throws -> BloodletterScene {
        guard layout == current else { throw Failure.superseded }
        // Even a range carries the full document height in the BLSC header.
        // Refuse before allocating the scene and leave CPU bands and reflow usable.
        guard layout.pixelHeight <= BloodletterScene.maximumPixelHeight else {
            throw Failure.unsupported("This document is too tall at this size. Try smaller text.")
        }
        let first = rows == 0 ? 0 : min(max(0, top), layout.pixelHeight - 1)
        let count = rows == 0 ? 0 : min(max(1, rows), layout.pixelHeight - first)
        var payload = Data()
        payload.append(big: first)
        payload.append(big: count)
        do {
            let reply = try await ask("S", payload, expecting: "S", limit: 64 << 20)
            guard layout == current else { throw Failure.superseded }
            let scene = try BloodletterScene.decode(reply)
            try Task.checkCancellation()
            return scene
        } catch is CancellationError {
            if layout == current { current = nil }
            throw CancellationError()
        } catch let error as BloodletterScene.Invalid {
            throw transport.reject("It returned an invalid GPU scene: \(error.localizedDescription)")
        }
    }

    /// Parses untrusted UTF-8 HTML through Bloodletter into cleaned and full
    /// `PageDocument`s, pictures, forms and interactive controls.
    public func extractHTML(_ html: Data, baseURL: URL) async throws -> ExtractedWebPage {
        let urlBytes = Data(baseURL.absoluteString.utf8)
        guard urlBytes.count <= 4096, html.count <= 4 << 20 else {
            throw Failure.unsupported("Page exceeds the 4 MiB HTML limit.")
        }
        var payload = Data(capacity: 4 + urlBytes.count + html.count)
        payload.append(big: urlBytes.count)
        payload.append(urlBytes)
        payload.append(html)
        let reply = try await ask("H", payload, expecting: "H", limit: 32 << 20)
        guard let decoded = try? JSONDecoder().decode(ExtractedWebPage.self, from: reply) else {
            throw transport.reject("It returned invalid extracted HTML.")
        }
        return decoded
    }

    /// Draws `rows` device rows from `top`. Both are clipped to the page.
    public func band(of layout: Layout, top: Int, rows: Int) async throws -> CGImage {
        let (range, count) = try span(layout, top, rows)
        let size = layout.pixelWidth * count * 3
        let reply = try await ask("B", range, expecting: "P", limit: size + 8)
        guard layout == current else { throw Failure.superseded }
        guard reply.count == size + 8, reply.big(at: 0) == layout.pixelWidth, reply.big(at: 4) == count,
              let pixels = CGDataProvider(data: reply.dropFirst(8) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: layout.pixelWidth, height: count, bitsPerComponent: 8, bitsPerPixel: 24,
                                  bytesPerRow: layout.pixelWidth * 3, space: space, bitmapInfo: [], provider: pixels,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw transport.reject("It returned an invalid image.") }
        return image
    }

    /// Describes the text and pictures between device rows, in document order and in points.
    public func geometry(of layout: Layout, top: Int, rows: Int) async throws -> [Piece] {
        let (range, _) = try span(layout, top, rows)
        let reply = try await ask("G", range, expecting: "T", limit: 34 << 20)
        guard layout == current else { throw Failure.superseded }
        // Turn the newline-delimited records into one array. Rewrite line
        // endings in the destination so a large document needs no [UInt8] copy.
        var list = Data(capacity: reply.count + 2)
        list.append(91)
        list.append(reply)
        list.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in bytes.indices where bytes[i] == 10 { bytes[i] = 44 }
        }
        if list.last == 44 { list.removeLast() }
        list.append(93)
        guard let records = try? JSONDecoder().decode([Record].self, from: list),
              records.allSatisfy(\.isValid) else { throw transport.reject("It returned invalid geometry.") }
        try Task.checkCancellation()
        return records.map {
            Piece(block: $0.b, range: NSRange(location: $0.o, length: $0.n),
                  frame: CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h), carets: $0.c ?? [], link: $0.l, picture: $0.p)
        }
    }

    /// The same document, pictures and sheet always give the same bytes.
    public func exportPDF(_ sheet: Sheet = Sheet()) async throws -> Data {
        guard let documentRevision else { throw Failure.failed("Open a document before exporting it.") }
        let data = try await ask("X", JSONEncoder().encode(sheet), expecting: "X", limit: 512 << 20)
        guard documentRevision == self.documentRevision else { throw Failure.superseded }
        guard data.starts(with: Data("%PDF-".utf8)) else { throw transport.reject("It returned an invalid PDF.") }
        return data
    }

    public func close() {
        current = nil
        documentRevision = nil
        revision += 1
        transport.end("It was closed.")
    }

    private func span(_ layout: Layout, _ top: Int, _ rows: Int) throws -> (Data, Int) {
        guard layout == current else { throw Failure.superseded }
        let first = min(max(0, top), layout.pixelHeight - 1)
        let count = min(max(1, rows), layout.pixelHeight - first)
        var data = Data()
        data.append(big: first)
        data.append(big: count)
        return (data, count)
    }

    private func ask(_ kind: Character, _ payload: Data, expecting reply: Character, limit: Int) async throws -> Data {
        try Task.checkCancellation()
        let result = await withCheckedContinuation { continuation in
            transport.send(kind, payload, expecting: reply, limit: limit) { continuation.resume(returning: $0) }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    static func refusal(_ payload: Data, reject: (String) -> Failure) -> Failure {
        struct Refusal: Decodable { var code: String, reason: String }
        guard let reply = try? JSONDecoder().decode(Refusal.self, from: payload) else {
            return reject("It broke the reply format.")
        }
        switch reply.code {
        case "unsupported", "limit": return .unsupported(reply.reason.prefix(200) + ".")
        case "framing": return reject(reply.reason)
        default: return .failed(String(reply.reason.prefix(200)))
        }
    }

    private struct Summary: Decodable {
        var height: Double
        var pixel_width: Int
        var pixel_height: Int
        var missing: Int
        var unknown: [UInt32]
        var blocks: [Layout.Block]
    }

    private struct Record: Decodable {
        var b: String
        var o: Int, n: Int
        var x: Double, y: Double, w: Double, h: Double
        var c: [Double]?
        var l: String?
        var p: Int?

        var isValid: Bool {
            o >= 0 && n >= 0 && o <= 4 << 20 && n <= 4 << 20 && w >= 0 && h >= 0 &&
                [x, y, w, h].allSatisfy(\.isFinite) &&
                (c.map { $0.count == n + 1 && $0.allSatisfy(\.isFinite) } ?? (p != nil))
        }
    }
}

extension DocumentRenderer.Layout.Block: Decodable {
    public init(from decoder: Decoder) throws {
        var row = try decoder.unkeyedContainer()
        self.init(id: try row.decode(String.self), y: try row.decode(Double.self), height: try row.decode(Double.self))
    }
}

#if os(macOS)
/// The helper process and its two pipes. One queue writes requests and another reads replies in
/// the same order, so neither side can block the other when both pipes fill.
private final class Transport: @unchecked Sendable {
    typealias Failure = DocumentRenderer.Failure

    /// Nothing but this executable may run, and it may open nothing. The system loader lists "/"
    /// before the first instruction. Files, sockets, services and new processes are all refused.

    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let writes = DispatchQueue(label: "ichor.reader.write", qos: .userInitiated)
    private let reads = DispatchQueue(label: "ichor.reader.read", qos: .userInitiated)
    private let watch = DispatchQueue(label: "ichor.reader.watch", qos: .userInitiated)
    private let deadline: TimeInterval
    private let lock = NSLock()
    private var ended: String?

    init(_ url: URL, deadline: TimeInterval) throws {
        self.deadline = deadline
        guard process.confine(url) else { throw Failure.failed("Its helper is missing.") }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch { throw Failure.failed("It could not start.") }
    }

    deinit { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }

    /// Kills the helper. The first reason given is the one that later requests report.
    func end(_ reason: String) {
        lock.withLock { if ended == nil { ended = reason } }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    func reject(_ reason: String) -> Failure {
        end(reason)
        return .failed(reason)
    }

    /// Queues a request. Callers on one actor get replies in the order they asked.
    func send(_ kind: Character, _ payload: Data, expecting: Character, limit: Int,
              then finish: @escaping @Sendable (Result<Data, Failure>) -> Void) {
        writes.async { [self] in
            var header = Data()
            header.append(big: payload.count)
            header.append(kind.asciiValue!)
            // A write only fails when the helper is gone, which the read below reports.
            let handle = input.fileHandleForWriting
            do {
                try handle.write(contentsOf: header)
                try handle.write(contentsOf: payload)
            } catch {}
        }
        reads.async { [self] in
            let timer = DispatchWorkItem { [weak self] in self?.end("It took longer than its deadline.") }
            watch.asyncAfter(deadline: .now() + deadline, execute: timer)
            let result = receive(expecting, limit)
            timer.cancel()
            finish(result)
        }
    }

    private func receive(_ expected: Character, _ limit: Int) -> Result<Data, Failure> {
        guard let header = read(5) else { return .failure(gone()) }
        let size = header.big(at: 0), kind = Character(Unicode.Scalar(header[4]))
        guard size <= (kind == "E" ? 1 << 16 : limit), kind == "E" || kind == expected else {
            return .failure(reject("It broke the reply format."))
        }
        guard let payload = read(size) else { return .failure(gone()) }
        guard kind == "E" else { return .success(payload) }
        return .failure(DocumentRenderer.refusal(payload, reject: reject))
    }

    private func read(_ count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        let descriptor = output.fileHandleForReading.fileDescriptor
        let complete = data.withUnsafeMutableBytes { buffer in
            var at = 0
            while at < count {
                let n = Darwin.read(descriptor, buffer.baseAddress! + at, count - at)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                at += n
            }
            return true
        }
        return complete ? data : nil
    }

    private func gone() -> Failure {
        lock.withLock {
            if ended == nil { ended = "It stopped unexpectedly." }
            return .failed(ended!)
        }
    }
}

#endif

private extension Data {
    mutating func append(big value: Int) {
        Swift.withUnsafeBytes(of: UInt32(value).bigEndian) { append(contentsOf: $0) }
    }

    func big(at offset: Int) -> Int {
        dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | Int($1) }
    }
}
