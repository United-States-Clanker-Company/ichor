import AppKit
import Foundation
import Observation

/// Native downloads powered by URLSession with HTTP Range resume, safe filename sanitization,
/// partial `.ichordownload` files and macOS quarantine tagging. Zero WebKit.
@MainActor @Observable final class Downloads: NSObject {
    @MainActor @Observable final class Item: Identifiable {
        let id: UUID
        fileprivate(set) var record: DownloadRecord
        @ObservationIgnored fileprivate var task: Task<Void, Never>?
        @ObservationIgnored fileprivate var origin: URL?
        @ObservationIgnored fileprivate weak var page: WebPage?

        init(_ record: DownloadRecord) {
            id = record.id
            self.record = record
        }

        var fraction: Double? {
            record.expected > 0 ? min(1, Double(record.received) / Double(record.expected)) : nil
        }

        fileprivate var partial: URL? {
            record.hasFile == true ? record.file.appendingPathExtension("ichordownload") : nil
        }
        fileprivate func discardPartial() {
            if let partial { try? FileManager.default.removeItem(at: partial) }
        }
    }

    private(set) var items: [Item]
    @ObservationIgnored private let library: Library?
    @ObservationIgnored var settings: () -> Settings = { Settings() }
    @ObservationIgnored var onChange: (() -> Void)?

    init(library: Library?, records: [DownloadRecord] = []) {
        self.library = library
        items = records.map(Item.init)
    }

    var running: [Item] { items.filter { $0.record.state == .running } }

    var fraction: Double? {
        let known = running.filter { $0.record.expected > 0 }
        guard !known.isEmpty else { return nil }
        return Double(known.reduce(0) { $0 + $1.record.received }) / Double(known.reduce(0) { $0 + $1.record.expected })
    }

    // MARK: Starting

    func start(url: URL, from page: WebPage? = nil, context: WebContext, suggestedFilename: String? = nil, expectedLength: Int64 = 0) {
        let name = Self.safeName(suggestedFilename ?? url.lastPathComponent)
        let record = DownloadRecord(profile: context.profile.id, source: url, file: folder.appending(path: name), state: .running, expected: max(0, expectedLength))
        let item = Item(record)
        item.origin = page?.url
        item.page = page
        page?.activeDownloads += 1
        items.insert(item, at: 0)
        beginTransfer(item, context: context, resumeOffset: 0)
    }

    func retry(_ item: Item, in context: WebContext) {
        guard item.record.state != .running, item.record.state != .finished else { return }
        guard item.record.source != nil else {
            finish(item, .failed, problem: "The original address is unknown.")
            return
        }
        var offset: Int64 = 0
        if let partial = item.partial, let attrs = try? FileManager.default.attributesOfItem(atPath: partial.path),
           let size = attrs[.size] as? Int64, size > 0 {
            offset = size
        } else {
            item.discardPartial()
            item.record.hasFile = nil
            item.record.received = 0
            item.record.expected = 0
        }
        item.record.state = .running
        item.record.problem = nil
        beginTransfer(item, context: context, resumeOffset: offset)
    }

    private final class ChunkStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        enum Event: Sendable {
            case response(HTTPURLResponse)
            case data(Data)
        }
        private let continuation: AsyncThrowingStream<Event, Error>.Continuation
        private var ended = false

        init(continuation: AsyncThrowingStream<Event, Error>.Continuation) {
            self.continuation = continuation
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let http = response as? HTTPURLResponse {
                continuation.yield(.response(http))
                completionHandler(.allow)
            } else {
                completionHandler(.cancel)
                finish(throwing: Message("Unexpected download response."))
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            continuation.yield(.data(data))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(throwing: error)
        }

        private func finish(throwing error: Error?) {
            guard !ended else { return }
            ended = true
            if let error { continuation.finish(throwing: error) }
            else { continuation.finish() }
        }
    }

    private func beginTransfer(_ item: Item, context: WebContext, resumeOffset: Int64) {
        guard let source = item.record.source else {
            finish(item, .failed, problem: "The original address is unknown.")
            return
        }
        save(item)
        onChange?()

        let askWhere = settings().askWhereToSave
        let destFolder = folder

        item.task = Task { [weak self] in
            guard let self else { return }
            var req = URLRequest(url: source)
            if resumeOffset > 0 {
                req.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
            }
            var streamDelegate: ChunkStreamDelegate?
            let stream = AsyncThrowingStream<ChunkStreamDelegate.Event, Error> { cont in
                streamDelegate = ChunkStreamDelegate(continuation: cont)
            }
            let sess = context.makeSession(delegate: streamDelegate!)
            let dataTask = sess.dataTask(with: req)
            defer {
                dataTask.cancel()
                sess.invalidateAndCancel()
            }
            dataTask.resume()

            var handle: FileHandle?
            defer { try? handle?.close() }
            do {
                var received: Int64 = 0
                var lastReport = ContinuousClock.now
                var gotResponse = false

                for try await event in stream {
                    try Task.checkCancellation()
                    switch event {
                    case .response(let http):
                        guard (200...299).contains(http.statusCode) else {
                            throw Message("Server returned HTTP \(http.statusCode).")
                        }
                        gotResponse = true
                        let resumed = http.statusCode == 206 && resumeOffset > 0
                        let startOffset: Int64 = resumed ? resumeOffset : 0
                        if http.expectedContentLength > 0 {
                            item.record.expected = startOffset + http.expectedContentLength
                        }

                        if item.record.hasFile != true {
                            let suggested = Self.filename(from: http, fallback: source.lastPathComponent)
                            var file = destFolder.appending(path: Self.safeName(suggested))
                            if askWhere {
                                let panel = NSSavePanel()
                                panel.directoryURL = destFolder
                                panel.nameFieldStringValue = file.lastPathComponent
                                let answer: NSApplication.ModalResponse
                                if let window = NSApp.keyWindow { answer = await panel.beginSheetModal(for: window) }
                                else { answer = panel.runModal() }
                                guard answer == .OK, let chosen = panel.url else {
                                    self.finish(item, .cancelled)
                                    return
                                }
                                try? FileManager.default.removeItem(at: chosen)
                                file = chosen
                            }
                            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                            item.record.file = Self.unused(file)
                            item.record.hasFile = true
                            self.save(item)
                        }

                        guard let partial = item.partial else { throw Message("Missing destination path.") }
                        if !resumed || !FileManager.default.fileExists(atPath: partial.path) {
                            FileManager.default.createFile(atPath: partial.path, contents: nil)
                        }
                        let fh = try FileHandle(forWritingTo: partial)
                        if resumed {
                            try fh.seekToEnd()
                            received = startOffset
                        } else {
                            try fh.truncate(atOffset: 0)
                            received = 0
                            item.record.received = 0
                        }
                        handle = fh

                    case .data(let chunk):
                        guard let fh = handle else { continue }
                        try fh.write(contentsOf: chunk)
                        received += Int64(chunk.count)
                        let now = ContinuousClock.now
                        if now - lastReport >= .milliseconds(60) {
                            lastReport = now
                            item.record.received = received
                            self.onChange?()
                        }
                    }
                }

                try Task.checkCancellation()
                guard item.record.state == .running else { return }
                guard gotResponse, let partial = item.partial else { throw Message("The download ended unexpectedly.") }
                try handle?.close()
                handle = nil
                item.record.received = received
                item.record.resume = nil

                let finalFile = FileManager.default.fileExists(atPath: item.record.file.path)
                    ? Self.unused(item.record.file) : item.record.file
                var quarantined = partial
                var marks = URLResourceValues()
                var properties: [String: Any] = [
                    kLSQuarantineAgentNameKey as String: "Ichor",
                    kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                ]
                if self.library != nil {
                    properties[kLSQuarantineDataURLKey as String] = item.record.source
                    properties[kLSQuarantineOriginURLKey as String] = item.origin
                }
                marks.quarantineProperties = properties
                try quarantined.setResourceValues(marks)
                try FileManager.default.moveItem(at: quarantined, to: finalFile)
                item.record.file = finalFile
                if let size = try? FileManager.default.attributesOfItem(atPath: finalFile.path)[.size] as? Int64 {
                    item.record.received = size
                    item.record.expected = size
                }
                self.finish(item, .finished)
            } catch is CancellationError {
                if item.record.state == .running {
                    item.record.resume = Data("range".utf8)
                    self.finish(item, .cancelled)
                }
            } catch {
                if item.record.state == .running {
                    self.finish(item, .failed, problem: error.localizedDescription)
                }
            }
        }
    }

    // MARK: Ending

    func cancel(_ item: Item) async {
        guard item.record.state == .running else { return }
        item.record.resume = item.partial != nil ? Data("range".utf8) : nil
        item.task?.cancel()
        item.task = nil
        finish(item, .cancelled)
    }

    func interruptAll() async {
        for item in running {
            item.record.resume = item.partial != nil ? Data("range".utf8) : nil
            item.task?.cancel()
            item.task = nil
            finish(item, .interrupted)
            if let library { try? await library.save(item.record) }
        }
    }

    func remove(_ item: Item) {
        guard item.record.state != .running else { return }
        if item.record.state != .finished { item.discardPartial() }
        items.removeAll { $0 === item }
        if let library { Task { try? await library.remove(downloads: [item.id]) } }
        onChange?()
    }

    func drop(_ item: Item) {
        if item.record.state != .finished { item.discardPartial() }
        items.removeAll { $0 === item }
        onChange?()
    }

    func clear() {
        for item in items where item.record.state != .running { remove(item) }
    }

    private func finish(_ item: Item, _ state: DownloadRecord.State, problem: String? = nil) {
        item.record.state = state
        item.record.problem = problem
        item.task = nil
        item.page?.activeDownloads = max(0, (item.page?.activeDownloads ?? 1) - 1)
        item.page = nil
        save(item)
        onChange?()
    }

    private func save(_ item: Item) {
        guard let library else { return }
        let record = item.record
        Task { try? await library.save(record) }
    }

    // MARK: Files

    var folder: URL {
        settings().downloadFolder.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? URL.downloadsDirectory
    }

    static func filename(from response: HTTPURLResponse, fallback: String) -> String {
        if let disp = response.value(forHTTPHeaderField: "Content-Disposition") {
            if let range = disp.range(of: "filename=", options: .caseInsensitive) {
                var raw = String(disp[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if let semi = raw.firstIndex(of: ";") { raw = String(raw[..<semi]) }
                raw = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                // HTTP headers are ISO-8859-1; re-interpret UTF-8 bytes if needed
                if let latin = raw.data(using: .isoLatin1), let utf8 = String(data: latin, encoding: .utf8) {
                    return utf8
                }
                if !raw.isEmpty { return raw }
            }
        }
        return response.suggestedFilename ?? fallback
    }

    /// Server-supplied names lose path parts, leading dots, control characters and direction overrides.
    static func safeName(_ suggested: String) -> String {
        let last = suggested.split(whereSeparator: { "/\\:".contains($0) }).last.map(String.init) ?? ""
        let visible = last.unicodeScalars.filter { ![.control, .format].contains($0.properties.generalCategory) }
        let name = String(String.UnicodeScalarView(visible)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !name.isEmpty else { return "Download" }
        guard name.utf8.count > 200 else { return name }
        let suffix = (name as NSString).pathExtension.prefix(20)
        return String(name.prefix(60)) + (suffix.isEmpty ? "" : "." + suffix)
    }

    static func unused(_ file: URL) -> URL {
        let base = file.deletingPathExtension().lastPathComponent, suffix = file.pathExtension
        var candidate = file, number = 2
        while FileManager.default.fileExists(atPath: candidate.path) || FileManager.default.fileExists(atPath: candidate.path + ".ichordownload") {
            candidate = file.deletingLastPathComponent().appending(path: "\(base) \(number)" + (suffix.isEmpty ? "" : "." + suffix))
            number += 1
        }
        return candidate
    }
}
