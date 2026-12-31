import IchorCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Bounded, cookie-free picture loading for live pages and saved documents.
public enum PictureReader {
    public static let most = 40
    public static let widest = 1400
    static let decodedBudget = 48 << 20
    private static let largest = 12 << 20
    private static let parallel = 4

    /// Overlap the network requests but decode only one image at a time,
    /// in document order. A slow early response blocks the window from
    /// advancing, so at most four encoded files can accumulate.
    public static func read(_ wanted: [PageCapture.Picture]) async -> [DocumentRenderer.Picture] {
        guard !wanted.isEmpty, !Task.isCancelled else { return [] }
        let deadline = ContinuousClock.now + .seconds(15)
        let count = min(wanted.count, most)
        return await withTaskGroup(of: (Int, Data?).self) { group in
            var result: [DocumentRenderer.Picture] = []
            var remaining = decodedBudget
            var ready: [Int: Data] = [:]
            var next = 0
            for id in 0..<min(parallel, count) {
                group.addTask { (id, await download(wanted[id].src, before: deadline)) }
            }
            defer { group.cancelAll() }
            for await (id, data) in group {
                ready[id] = data ?? Data()
                while let bytes = ready.removeValue(forKey: next) {
                    guard !Task.isCancelled, .now < deadline else { return result }
                    if !bytes.isEmpty, let image = decodeBounded(bytes, id: next, widest: widest, remainingBytes: remaining) {
                        remaining -= image.rgb.count
                        result.append(image)
                        guard remaining >= 3 else { return result }
                    }
                    let another = next + parallel
                    if another < count {
                        group.addTask { (another, await download(wanted[another].src, before: deadline)) }
                    }
                    next += 1
                }
            }
            return result
        }
    }

    private final class BoundedLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let limit: Int
        private var data = Data()
        private var continuation: CheckedContinuation<Data?, Never>?
        private var finished = false
        private let lock = NSLock()

        init(limit: Int) { self.limit = limit }

        func finish(_ result: Data?) {
            let waiting = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
                guard !finished else { return nil }
                finished = true
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: result)
        }

        func run(request: URLRequest, session: URLSession) async -> Data? {
            let task = session.dataTask(with: request)
            return await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    lock.withLock {
                        if finished { cont.resume(returning: nil) }
                        else {
                            continuation = cont
                            task.resume()
                        }
                    }
                }
            } onCancel: {
                task.cancel()
                self.finish(nil)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url?.isWebAddress == true ? request : nil)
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
            if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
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

    private static func download(_ src: String, before deadline: ContinuousClock.Instant) async -> Data? {
        let seconds = min(8, (deadline - .now) / .seconds(1))
        guard !Task.isCancelled, seconds > 0, let url = URL(string: src), url.isWebAddress else { return nil }
        var request = URLRequest(url: url, timeoutInterval: seconds)
        request.httpShouldHandleCookies = false
        let loader = BoundedLoader(limit: Self.largest)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = seconds
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: loader, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await loader.run(request: request, session: session)
    }

    public static func decodeBounded(_ data: Data, id: Int, widest: Int, remainingBytes: Int = .max) -> DocumentRenderer.Picture? {
        guard widest > 0, data.count <= largest,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Int,
              let ph = props[kCGImagePropertyPixelHeight] as? Int,
              pw > 0, ph > 0, pw <= 16384, ph <= 16384, pw * ph <= 36_000_000 else { return nil }

        // ImageIO applies the EXIF transform to the thumbnail. Bound the
        // displayed width, including photos stored sideways by the camera.
        let orientation = CGImagePropertyOrientation(rawValue: props[kCGImagePropertyOrientation] as? UInt32 ?? 1) ?? .up
        let rotated = [.left, .leftMirrored, .right, .rightMirrored].contains(orientation)
        let (width, height) = rotated ? (ph, pw) : (pw, ph)
        let w = min(widest, width)
        let h = max(1, (height * w + width / 2) / width)
        guard w * h <= 12_000_000, w * h * 3 <= remainingBytes else { return nil }

        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h),
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else { return nil }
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

    public static func compress(_ picture: DocumentRenderer.Picture) -> Data? {
        guard picture.hasValidPixels, let provider = CGDataProvider(data: picture.rgb as CFData),
              let image = CGImage(width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 24,
                                  bytesPerRow: picture.width * 3, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    public static func expand(_ data: Data, id: Int, remainingBytes: Int = .max) -> DocumentRenderer.Picture? {
        decodeBounded(data, id: id, widest: 4096, remainingBytes: remainingBytes)
    }
}
