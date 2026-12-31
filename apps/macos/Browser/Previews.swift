import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One-use pictures of resting tabs. A restored tab ID can point to a
/// different document after navigation or recovery from the library backup.
actor Previews {
    private let folder: URL?
    private var sources: [UUID: URL]

    init(folder: URL?, restoring: [UUID: URL]) {
        self.folder = folder
        sources = restoring
    }

    private func file(_ tab: UUID) -> URL? {
        guard let folder, let source = sources[tab] else { return nil }
        // Never put the page address itself in the filename or JPEG metadata.
        let digest = SHA256.hash(data: Data("\(tab.uuidString)\n\(source.absoluteString)".utf8))
        let name = Data(digest).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return folder.appending(path: "\(name).jpg")
    }

    func save(_ image: CGImage, for tab: UUID, at source: URL) {
        remove([tab])
        sources[tab] = source
        guard let folder, let file = file(tab) else { return }
        // Saving a late picture must never recreate a profile that was deleted.
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        if CGImageDestinationFinalize(target) { try? (data as Data).write(to: file, options: .atomic) }
    }

    /// Decode off the main thread and retire the file even on a miss. A
    /// second wake needs a fresh capture from its own suspension.
    func take(_ tab: UUID, at address: URL?) -> CGImage? {
        defer { remove([tab]) }
        guard sources[tab] == address, let file = file(tab),
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    func remove(_ tabs: [UUID]) {
        for tab in tabs {
            if let file = file(tab) { try? FileManager.default.removeItem(at: file) }
            sources[tab] = nil
        }
    }

    /// Drop orphaned, mismatched and legacy UUID-only pictures on launch.
    func prune() {
        guard let folder else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        guard !files.isEmpty else { sources.removeAll(); return }
        let names = Set(files.map(\.lastPathComponent))
        var keep = Set<String>()
        for id in sources.keys {
            if let name = file(id)?.lastPathComponent, names.contains(name) { keep.insert(name) }
            else { sources[id] = nil }
        }
        for file in files where file.pathExtension == "jpg" && !keep.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
