import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fetches and decodes page pictures with strict size/time bounds and zero cookies, using
/// ImageIO off the main actor. Zero WebKit, zero OffscreenCanvas.
@MainActor final class PictureReader {
    static let most = 40
    nonisolated static let widest = 1400
    private nonisolated static let largest = 12 << 20
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 8
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    /// Downloads and decodes up to `most` pictures within a 48 MiB total decoded RGB budget and
    /// 15-second deadline. Oversized or endless streams are cancelled immediately.
    func read(_ wanted: [WebPage.Capture.Picture], from page: WebPage) async -> [DocumentRenderer.Picture] {
        var result: [DocumentRenderer.Picture] = []
        var budget = 48 << 20
        let deadline = ContinuousClock.now + .seconds(15)
        for (id, picture) in wanted.prefix(Self.most).enumerated() {
            guard !Task.isCancelled, ContinuousClock.now < deadline, let url = URL(string: picture.src) else { break }
            guard let data = await download(url) else { continue }
            guard let decoded = await Task.detached(priority: .utility, operation: {
                Self.decodeBounded(data, id: id, widest: Self.widest)
            }).value else { continue }
            budget -= decoded.rgb.count
            guard budget > 0 else { break }
            result.append(decoded)
        }
        return result
    }

    private final class BoundedLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let limit: Int
        private var data = Data()
        private var continuation: CheckedContinuation<Data?, Never>?
        private var finished = false

        init(limit: Int) { self.limit = limit }

        func finish(_ result: Data?) {
            guard !finished else { return }
            finished = true
            continuation?.resume(returning: result)
            continuation = nil
        }

        func run(request: URLRequest, session: URLSession) async -> Data? {
            let task = session.dataTask(with: request)
            return await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    self.continuation = cont
                    task.resume()
                }
            } onCancel: {
                task.cancel()
                self.finish(nil)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let kind = response.mimeType, kind.hasPrefix("image/"),
                  response.expectedContentLength <= Int64(limit) else {
                completionHandler(.cancel)
                finish(nil)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            if data.count + chunk.count > limit {
                dataTask.cancel()
                finish(nil)
                return
            }
            data.append(chunk)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(error == nil ? data : nil)
        }
    }

    private func download(_ url: URL) async -> Data? {
        guard url.isWebAddress else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpShouldHandleCookies = false
        let loader = BoundedLoader(limit: Self.largest)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 8
        config.httpShouldSetCookies = false
        let sess = URLSession(configuration: config, delegate: loader, delegateQueue: nil)
        defer { sess.invalidateAndCancel() }
        return await loader.run(request: request, session: sess)
    }

    nonisolated static func decodeBounded(_ data: Data, id: Int, widest: Int) -> DocumentRenderer.Picture? {
        guard data.count <= largest,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Int,
              let ph = props[kCGImagePropertyPixelHeight] as? Int,
              pw > 0, ph > 0, pw <= 16384, ph <= 16384, pw * ph <= 36_000_000 else { return nil }

        let scale = min(1.0, Double(widest) / Double(pw))
        let w = max(1, Int((Double(pw) * scale).rounded()))
        let h = max(1, Int((Double(ph) * scale).rounded()))
        guard w * h <= 12_000_000 else { return nil }

        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h),
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) ??
                CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let dw = min(w, image.width), dh = min(h, image.height)
        guard dw > 0, dh > 0,
              let context = CGContext(data: nil, width: dw, height: dh, bitsPerComponent: 8, bytesPerRow: dw * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: dw, height: dh))
        context.draw(image, in: CGRect(x: 0, y: 0, width: dw, height: dh))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var rgb = Data(count: dw * dh * 3)
        rgb.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            let out = out.bindMemory(to: UInt8.self)
            for i in 0..<(dw * dh) {
                out[i * 3] = pixels[i * 4]
                out[i * 3 + 1] = pixels[i * 4 + 1]
                out[i * 3 + 2] = pixels[i * 4 + 2]
            }
        }
        return DocumentRenderer.Picture(id: id, width: dw, height: dh, rgb: rgb)
    }

    nonisolated static func compress(_ picture: DocumentRenderer.Picture) -> Data? {
        guard let provider = CGDataProvider(data: picture.rgb as CFData),
              let image = CGImage(width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 24,
                                  bytesPerRow: picture.width * 3, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    nonisolated static func expand(_ data: Data, id: Int) -> DocumentRenderer.Picture? {
        decodeBounded(data, id: id, widest: 4096)
    }
}
