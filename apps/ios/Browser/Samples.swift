import Foundation
import IchorCore
import IchorReader
import IchorUI

extension Sample {
    @MainActor func open(_ file: URL) async throws -> ReaderPage {
        let html = try Data(contentsOf: file)
        let extracted = try await DocumentRenderer.extractHTML(html, baseURL: file)
        var page = extracted.full_document
        page.source = file.absoluteString
        // The posters split one headline across two h1s. Reader sets the full
        // title once and uses the bundled etching as an illustration.
        page.title = title
        page.blocks.removeAll { $0.kind == .heading && $0.level == 1 }
        var pictures: [DocumentRenderer.Picture] = []
        if let url = Bundle.main.url(forResource: rawValue, withExtension: "png"),
           let picture = await Self.illustration(url) {
            let image = PageDocument.Picture(id: picture.id, width: picture.width, height: picture.height, alt: title)
            page.blocks.insert(.init(id: "art", kind: .figure, image: image), at: 0)
            pictures = [picture]
        }
        return ReaderPage(try PageDocument.validated(page), pictures: pictures, origin: .live)
    }

    private static func illustration(_ url: URL) async -> DocumentRenderer.Picture? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return PictureReader.decodeBounded(data, id: 0, widest: 1200)
    }
}
