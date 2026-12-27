import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit

/// Turns a page's pictures into plain pixels.
///
/// Picture files are untrusted, so WebKit's sandboxed process decodes them and Ichor only ever receives raw pixels.
@MainActor final class PictureReader {
    static let most = 40, widest = 1400
    private let view: WKWebView
    private nonisolated static let largest = 12 << 20
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // A server that keeps sending would otherwise never time out.
        configuration.timeoutIntervalForResource = 8
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        view = WKWebView(frame: .zero, configuration: configuration)
        view.loadHTMLString("<!doctype html>", baseURL: nil)
    }

    private static let draw = """
        const scale = Math.min(1, widest / picture.width), w = Math.max(1, Math.round(picture.width * scale)), h = Math.max(1, Math.round(picture.height * scale));
        if (w * h > 12e6) return null;
        const canvas = new OffscreenCanvas(w, h), context = canvas.getContext('2d');
        context.fillStyle = '#fff'; context.fillRect(0, 0, w, h); context.drawImage(picture, 0, 0, w, h);
        const pixels = context.getImageData(0, 0, w, h).data, rgb = new Uint8Array(w * h * 3);
        for (let from = 0, to = 0; from < pixels.length; from += 4) { rgb[to++] = pixels[from]; rgb[to++] = pixels[from + 1]; rgb[to++] = pixels[from + 2]; }
        let text = ''; for (let at = 0; at < rgb.length; at += 24576) text += String.fromCharCode(...rgb.subarray(at, at + 24576));
        return { w, h, data: btoa(text) };
        """

    /// Pictures that cannot be read are left out, and the document says so in their place.
    func read(_ wanted: [WebPage.Capture.Picture], from page: WebPage) async -> [DocumentRenderer.Picture] {
        var result: [DocumentRenderer.Picture] = []
        var budget = 48 << 20
        let deadline = ContinuousClock.now + .seconds(15)
        for (id, picture) in wanted.prefix(Self.most).enumerated() {
            guard !Task.isCancelled, ContinuousClock.now < deadline, let url = URL(string: picture.src) else { break }
            // The page can read its own pictures without another request. Others need one, sent without cookies.
            var reply = await run("""
                const source = [...document.images].find(i => i.currentSrc === src || i.src === src);
                if (!source || !source.complete || !source.naturalWidth) return null;
                try { const picture = await createImageBitmap(source); \(Self.draw) } catch { return null }
                """, ["src": picture.src, "widest": Self.widest], in: page.view)
            if reply == nil, let bytes = await download(url) {
                reply = await run("""
                    try {
                      const bytes = Uint8Array.from(atob(data), c => c.charCodeAt(0));
                      const picture = await createImageBitmap(new Blob([bytes], { type: kind })); \(Self.draw)
                    } catch { return null }
                    """, ["data": bytes.data.base64EncodedString(), "kind": bytes.kind, "widest": Self.widest], in: view)
            }
            guard let reply, let width = reply["w"] as? Int, let height = reply["h"] as? Int, let text = reply["data"] as? String,
                  let rgb = Data(base64Encoded: text), rgb.count == width * height * 3 else { continue }
            budget -= rgb.count
            guard budget > 0 else { break }
            result.append(DocumentRenderer.Picture(id: id, width: width, height: height, rgb: rgb))
        }
        return result
    }

    private func run(_ body: String, _ arguments: [String: Any], in view: WKWebView) async -> [String: Any]? {
        (try? await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: PageScript.world)) as? [String: Any]
    }

    private func download(_ url: URL) async -> (data: Data, kind: String)? {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpShouldHandleCookies = false
        guard url.isWebAddress, let (bytes, response) = try? await session.bytes(for: request) else { return nil }
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200, let kind = response.mimeType, kind.hasPrefix("image/"),
              response.expectedContentLength <= Self.largest else { return nil }
        // Off the main actor, and never holding more than the limit.
        let data = await Task.detached { () -> Data? in
            var data = Data()
            do { for try await byte in bytes { data.append(byte); if data.count > Self.largest { return nil } } } catch { return nil }
            return data
        }.value
        return data.map { ($0, kind) }
    }

    /// Compact copies for snapshots. Ichor makes these itself, so reading them back is safe.
    nonisolated static func compress(_ picture: DocumentRenderer.Picture) -> Data? {
        guard let provider = CGDataProvider(data: picture.rgb as CFData),
              let image = CGImage(width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: picture.width * 3,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    nonisolated static func expand(_ data: Data, id: Int) -> DocumentRenderer.Picture? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let (width, height) = (image.width, image.height)
        guard width * height <= 12_000_000, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var rgb = Data(count: width * height * 3)
        rgb.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            let out = out.bindMemory(to: UInt8.self)
            for index in 0..<width * height { for part in 0..<3 { out[index * 3 + part] = pixels[index * 4 + part] } }
        }
        return DocumentRenderer.Picture(id: id, width: width, height: height, rgb: rgb)
    }
}
