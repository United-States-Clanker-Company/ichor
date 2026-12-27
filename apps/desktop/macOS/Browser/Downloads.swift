import Observation
import WebKit

/// Files being saved for one window's session. Finished files carry macOS's quarantine mark, so Gatekeeper checks them when opened.
@MainActor @Observable final class Downloads: NSObject, WKDownloadDelegate {
    @MainActor @Observable final class Item: Identifiable {
        let id: UUID
        fileprivate(set) var record: DownloadRecord
        @ObservationIgnored fileprivate var live: WKDownload?
        @ObservationIgnored fileprivate var origin: URL?
        @ObservationIgnored fileprivate weak var page: WebPage?

        init(_ record: DownloadRecord) {
            id = record.id
            self.record = record
        }

        var fraction: Double? {
            record.expected > 0 ? min(1, Double(record.received) / Double(record.expected)) : nil
        }
        /// This download's own unfinished file, once it has one.
        fileprivate var partial: URL? { record.hasFile == true ? record.file.appendingPathExtension("ichordownload") : nil }
        fileprivate func discardPartial() { if let partial { try? FileManager.default.removeItem(at: partial) } }
    }

    private(set) var items: [Item]
    @ObservationIgnored private let library: Library?
    @ObservationIgnored private var carriers: [UUID: WKWebView] = [:]
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored var settings: () -> Settings = { Settings() }

    init(library: Library?, records: [DownloadRecord] = []) {
        self.library = library
        items = records.map(Item.init)
    }

    var running: [Item] { items.filter { $0.record.state == .running } }

    /// Overall progress, or nil when nothing is running or no size is known.
    var fraction: Double? {
        let known = running.filter { $0.record.expected > 0 }
        guard !known.isEmpty else { return nil }
        return Double(known.reduce(0) { $0 + $1.record.received }) / Double(known.reduce(0) { $0 + $1.record.expected })
    }

    // MARK: Starting

    func adopt(_ download: WKDownload, from page: WebPage) {
        let source = download.originalRequest?.url
        let record = DownloadRecord(profile: page.context.profile.id, source: source, file: folder.appending(path: source?.lastPathComponent ?? "Download"), state: .running)
        let item = Item(record)
        item.origin = page.url
        item.page = page
        page.activeDownloads += 1
        items.insert(item, at: 0)
        follow(download, as: item)
    }

    private func follow(_ download: WKDownload, as item: Item) {
        item.live = download
        item.record.state = .running
        item.record.problem = nil
        download.delegate = self
        save(item)
        guard poll == nil else { return }
        poll = Task { [weak self] in
            while let self, !self.running.isEmpty {
                for item in self.running { self.measure(item) }
                try? await Task.sleep(for: .milliseconds(200))
            }
            self?.poll = nil
        }
    }

    private func measure(_ item: Item) {
        guard let progress = item.live?.progress else { return }
        if progress.completedUnitCount != item.record.received { item.record.received = progress.completedUnitCount }
        if progress.totalUnitCount > 0 && progress.totalUnitCount != item.record.expected { item.record.expected = progress.totalUnitCount }
    }

    /// Continues where the server allows it, and starts over otherwise.
    func retry(_ item: Item, in context: WebContext) {
        guard item.record.state != .running, item.record.state != .finished else { return }
        // A download belongs to a web view. This one shows nothing and lives until the transfer ends.
        let carrier = WKWebView(frame: .zero, configuration: context.configuration())
        carriers[item.id] = carrier
        item.record.state = .running
        Task {
            if let resume = item.record.resume, let partial = item.partial, FileManager.default.fileExists(atPath: partial.path) {
                item.record.resume = nil
                follow(await carrier.resumeDownload(fromResumeData: resume), as: item)
            } else if let source = item.record.source {
                item.discardPartial()
                item.record.hasFile = nil
                item.record.received = 0
                item.record.expected = 0
                follow(await carrier.startDownload(using: URLRequest(url: source)), as: item)
            } else {
                finish(item, .failed, problem: "The original address is unknown.")
            }
        }
    }

    // MARK: Ending

    func cancel(_ item: Item) async {
        guard item.record.state == .running, let live = item.live else { return }
        let resume = await live.cancel()
        guard item.record.state == .running else { return }
        item.record.resume = resume
        if resume == nil { item.discardPartial() }
        finish(item, .cancelled)
    }

    /// Stops everything at quit, keeping what can be resumed next time.
    func interruptAll() async {
        for item in running {
            let resume = await item.live?.cancel()
            // It may have finished in the meantime.
            guard item.record.state == .running else { continue }
            item.record.resume = resume
            finish(item, .interrupted)
            if let library { try? await library.save(item.record) }
        }
    }

    func remove(_ item: Item) {
        guard item.record.state != .running else { return }
        if item.record.state != .finished { item.discardPartial() }
        items.removeAll { $0 === item }
        if let library { Task { try? await library.remove(downloads: [item.id]) } }
    }

    /// Forgets an entry whose record is already gone.
    func drop(_ item: Item) {
        if item.record.state != .finished { item.discardPartial() }
        items.removeAll { $0 === item }
    }

    func clear() {
        for item in items where item.record.state != .running { remove(item) }
    }

    private func finish(_ item: Item, _ state: DownloadRecord.State, problem: String? = nil) {
        measure(item)
        item.record.state = state
        item.record.problem = problem
        item.live = nil
        item.page?.activeDownloads -= 1
        item.page = nil
        carriers[item.id] = nil
        save(item)
    }

    private func save(_ item: Item) {
        guard let library else { return }
        let record = item.record
        Task { try? await library.save(record) }
    }

    private func item(for download: WKDownload) -> Item? { items.first { $0.live === download } }

    // MARK: Files

    var folder: URL {
        settings().downloadFolder.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? URL.downloadsDirectory
    }

    /// Server-supplied names lose path parts, leading dots, control characters and direction overrides that can disguise an extension.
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

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let item = item(for: download) else { return nil }
        if response.expectedContentLength > 0 { item.record.expected = response.expectedContentLength }
        var file = folder.appending(path: Self.safeName(suggestedFilename))
        if settings().askWhereToSave {
            let panel = NSSavePanel()
            panel.directoryURL = folder
            panel.nameFieldStringValue = file.lastPathComponent
            let answer: NSApplication.ModalResponse
            if let window = item.page?.view.window ?? NSApp.keyWindow { answer = await panel.beginSheetModal(for: window) } else { answer = panel.runModal() }
            guard answer == .OK, let chosen = panel.url else {
                finish(item, .cancelled)
                return nil
            }
            // The panel already confirmed replacing a file.
            try? FileManager.default.removeItem(at: chosen)
            file = chosen
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            finish(item, .failed, problem: error.localizedDescription)
            return nil
        }
        item.record.file = Self.unused(file)
        item.record.hasFile = true
        save(item)
        return item.partial
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(for: download), let written = item.partial else { return }
        do {
            let file = FileManager.default.fileExists(atPath: item.record.file.path) ? Self.unused(item.record.file) : item.record.file
            var partial = written
            var marks = URLResourceValues()
            var properties: [String: Any] = [kLSQuarantineAgentNameKey as String: "Ichor", kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
            if library != nil {
                properties[kLSQuarantineDataURLKey as String] = item.record.source
                properties[kLSQuarantineOriginURLKey as String] = item.origin
            }
            marks.quarantineProperties = properties
            try partial.setResourceValues(marks)
            try FileManager.default.moveItem(at: partial, to: file)
            item.record.file = file
            measure(item)
            if let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64 {
                item.record.received = size
                item.record.expected = size
            }
            item.live = nil
            finish(item, .finished)
        } catch {
            finish(item, .failed, problem: error.localizedDescription)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = item(for: download) else { return }
        item.record.resume = resumeData
        finish(item, .failed, problem: error.localizedDescription)
    }
}
