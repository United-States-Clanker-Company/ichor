import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pictures of resting tabs, one small file each. Private windows have none.
actor Previews {
    private let folder: URL?

    init(folder: URL?) { self.folder = folder }

    private func file(_ tab: UUID) -> URL? { folder?.appending(path: "\(tab.uuidString).jpg") }

    func save(_ image: CGImage, for tab: UUID) {
        guard let folder, let file = file(tab) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        if CGImageDestinationFinalize(target) { try? (data as Data).write(to: file, options: .atomic) }
    }

    /// Decodes fully before returning, so showing the picture costs the main thread nothing.
    func load(_ tab: UUID) -> CGImage? {
        guard let file = file(tab), let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    func remove(_ tabs: [UUID]) {
        for tab in tabs { if let file = file(tab) { try? FileManager.default.removeItem(at: file) } }
    }

    /// Deletes pictures whose tabs are gone.
    func prune(keeping tabs: Set<UUID>) {
        guard let folder, let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for file in files where !(UUID(uuidString: file.deletingPathExtension().lastPathComponent).map(tabs.contains) ?? false) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
