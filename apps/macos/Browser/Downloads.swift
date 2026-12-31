import AppKit
import BloodletterWeb
import Foundation
import IchorCore
import Observation

/// Native downloads powered by URLSession with HTTP Range resume, safe filename sanitization,
/// partial `.ichordownload` files and macOS quarantine tagging. Zero WebKit.
@MainActor @Observable final class Downloads: NSObject {
    @MainActor @Observable final class Item: Identifiable {
        let id: UUID
        fileprivate(set) var record: DownloadRecord
        @ObservationIgnored fileprivate var task: Task<Void, Never>?
        @ObservationIgnored fileprivate weak var transfer: WebDownload?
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

    func start(url: URL, from page: WebPage? = nil, context: WebContext, transfer: WebDownload? = nil) {
        // The download manager owns the response from this point on.
        // The profile can still cancel it when deleting website data.
        if let transfer { page?.detachDownload(transfer) }
        let name = transfer?.filename ?? DownloadName.safe(url.lastPathComponent)
        // Never persist a resumable GET for a non-replayable form response.
        let retryURL = transfer?.canRetry == false ? nil : url
        let record = DownloadRecord(profile: context.profile.id, source: retryURL, file: folder.appending(path: name),
                                    state: .running, expected: max(0, transfer?.response.expectedContentLength ?? 0))
        let item = Item(record)
        item.origin = page?.url
        item.page = page
        page?.activeDownloads += 1
        items.insert(item, at: 0)
        beginTransfer(item, context: context, resumeOffset: 0, pending: transfer)
    }

    func retry(_ item: Item, in context: WebContext) {
        guard item.record.profile == context.profile.id, items.contains(where: { $0 === item }) else { return }
        guard item.record.state != .running, item.record.state != .finished else { return }
        guard item.record.source != nil else {
            finish(item, .failed, problem: "Start this download again from the original page.")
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

    private func beginTransfer(_ item: Item, context: WebContext, resumeOffset: Int64, pending: WebDownload? = nil) {
        guard let source = pending?.response.url ?? item.record.source else {
            finish(item, .failed, problem: "Start this download again from the original page.")
            return
        }
        save(item)
        onChange?()
        let askWhere = settings().askWhereToSave
        let destFolder = folder
        item.task = Task { [weak self] in
            guard let self else { return }
            var handle: FileHandle?
            defer { try? handle?.close() }
            do {
                try Task.checkCancellation()
                let transfer: WebDownload
                if let pending { transfer = pending }
                else { transfer = try await context.download(source, offset: resumeOffset) }
                try Task.checkCancellation()
                guard !transfer.isCancelled else { throw CancellationError() }
                item.transfer = transfer
                let http = transfer.response
                let resumed = http.statusCode == 206 && resumeOffset > 0
                let startOffset = resumed ? resumeOffset : 0
                if resumed, http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(startOffset)-") != true {
                    throw Message("The server did not confirm the requested range.")
                }
                if http.expectedContentLength > 0, http.expectedContentLength <= Int64.max - startOffset {
                    item.record.expected = startOffset + http.expectedContentLength
                }

                var replacement: Replacement?
                if item.record.hasFile != true {
                    var file = destFolder.appending(path: transfer.filename)
                    if askWhere {
                        let panel = NSSavePanel()
                        panel.directoryURL = destFolder
                        panel.nameFieldStringValue = file.lastPathComponent
                        let answer: NSApplication.ModalResponse
                        if let window = NSApp.keyWindow { answer = await panel.beginSheetModal(for: window) }
                        else { answer = panel.runModal() }
                        try Task.checkCancellation()
                        guard !transfer.isCancelled else { throw CancellationError() }
                        guard answer == .OK, let chosen = panel.url else {
                            self.finish(item, .cancelled)
                            return
                        }
                        replacement = try Replacement(confirmed: chosen)
                        file = chosen
                    }
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    item.record.file = replacement == nil ? DownloadName.unused(file) : file
                    try Data().write(to: item.record.file.appendingPathExtension("ichordownload"), options: .withoutOverwriting)
                    item.record.hasFile = true
                    self.save(item)
                }

                guard let partial = item.partial else { throw Message("Missing destination path.") }
                let fh = try FileHandle(forWritingTo: partial)
                handle = fh
                if resumed {
                    guard try fh.seekToEnd() == UInt64(startOffset) else { throw Message("The partial download changed.") }
                } else {
                    try fh.truncate(atOffset: 0)
                    item.record.received = 0
                }
                let count = try await transfer.write(to: fh, maximumBytes: Int64.max - startOffset) { [weak transfer] bytes in
                    guard let transfer, item.transfer === transfer, item.record.state == .running else { return }
                    item.record.received = startOffset + bytes
                    self.onChange?()
                }
                try Task.checkCancellation()
                guard !transfer.isCancelled, item.record.state == .running else { throw CancellationError() }
                try fh.close()
                handle = nil
                item.record.received = startOffset + count
                item.record.resume = nil

                var quarantined = partial
                var marks = URLResourceValues()
                var properties: [String: Any] = [
                    kLSQuarantineAgentNameKey as String: "Ichor",
                    kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                ]
                if self.library != nil {
                    properties[kLSQuarantineDataURLKey as String] = source
                    properties[kLSQuarantineOriginURLKey as String] = item.origin
                }
                marks.quarantineProperties = properties
                try quarantined.setResourceValues(marks)
                let finalFile: URL
                if let replacement {
                    finalFile = try replacement.install(quarantined)
                } else {
                    finalFile = FileManager.default.fileExists(atPath: item.record.file.path)
                        ? DownloadName.unused(item.record.file) : item.record.file
                    try FileManager.default.moveItem(at: quarantined, to: finalFile)
                }
                item.record.source = source
                item.record.file = finalFile
                if let size = try? FileManager.default.attributesOfItem(atPath: finalFile.path)[.size] as? Int64 {
                    item.record.received = size
                    item.record.expected = size
                }
                self.finish(item, .finished)
            } catch {
                guard !Task.isCancelled, item.record.state == .running else { return }
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    self.finish(item, .cancelled)
                } else {
                    self.finish(item, .failed, problem: error.localizedDescription)
                }
            }
        }
    }

    // MARK: Ending

    func cancel(_ item: Item) async {
        await stop(item, state: .cancelled)
    }

    private func stop(_ item: Item, state: DownloadRecord.State) async {
        guard item.record.state == .running else { return }
        let task = item.task
        task?.cancel()
        item.transfer?.cancel()
        // A retry must not start until the previous writer has released the partial.
        if item.record.hasFile == true { await task?.value }
        if item.record.state == .running { finish(item, state) }
    }

    func interruptAll() async {
        for item in running {
            await stop(item, state: .interrupted)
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
        if state != .finished, item.record.source == nil {
            item.discardPartial()
            item.record.hasFile = nil
        }
        if state == .interrupted || state == .cancelled {
            item.record.resume = item.partial != nil ? Data("range".utf8) : nil
        }
        item.transfer = nil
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
        Task { [weak self, weak item] in
            guard let self, let item, item.record == record, items.contains(where: { $0 === item }) else { return }
            try? await library.save(record)
            if !items.contains(where: { $0 === item }) {
                try? await library.remove(downloads: [record.id])
            }
        }
    }

    // MARK: Files

    /// One save-panel confirmation covers one version of an existing file.
    /// A cancelled transfer or a retry never inherits replacement permission.
    struct Replacement {
        private let destination: URL
        private let original: URLResourceValues
        private static let keys: Set<URLResourceKey> = [
            .fileResourceIdentifierKey, .contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey
        ]

        init?(confirmed url: URL) throws {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            destination = url
            original = try url.resourceValues(forKeys: Self.keys)
            guard original.isRegularFile == true, original.isSymbolicLink == false,
                  original.fileResourceIdentifier != nil else { throw Message("Choose a different file to replace.") }
        }

        func install(_ complete: URL) throws -> URL {
            var target = destination
            target.removeAllCachedResourceValues()
            let now = try target.resourceValues(forKeys: Self.keys)
            guard now.isRegularFile == true, now.isSymbolicLink == false,
                  original.fileResourceIdentifier?.isEqual(now.fileResourceIdentifier) == true,
                  original.contentModificationDate == now.contentModificationDate, original.fileSize == now.fileSize else {
                throw Message("That file changed during the download. The original was kept.")
            }
            // Both files are siblings. Preserve the new file's quarantine.
            _ = try FileManager.default.replaceItemAt(target, withItemAt: complete, options: .usingNewMetadataOnly)
            return target
        }
    }

    var folder: URL {
        settings().downloadFolder.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? URL.downloadsDirectory
    }
}
