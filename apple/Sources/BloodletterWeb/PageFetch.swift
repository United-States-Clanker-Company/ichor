import Foundation
import IchorCore

/// The original response is paused at its headers until a host supplies a
/// destination. Neither the request body nor its credentials need replaying.
@MainActor public final class WebDownload {
    public let response: HTTPURLResponse
    public let canRetry: Bool
    public private(set) var isCancelled = false
    private var started = false
    private let task: URLSessionDataTask
    private let delegate: PageFetch
    private let queue: OperationQueue

    fileprivate nonisolated init(_ response: HTTPURLResponse, task: URLSessionDataTask,
                                 delegate: PageFetch, queue: OperationQueue) {
        self.response = response
        self.task = task
        self.delegate = delegate
        self.queue = queue
        canRetry = task.originalRequest?.httpMethod == "GET" && task.currentRequest?.httpMethod == "GET"
    }

    public var filename: String {
        DownloadName.safe(DownloadName.filename(from: response, fallback: response.url?.lastPathComponent ?? "Download"))
    }

    /// The caller owns the handle, including closing it once this operation
    /// returns. Only the session's serial delegate queue writes its contents.
    public func write(to file: FileHandle, maximumBytes: Int64 = .max,
                      progress: @escaping @MainActor @Sendable (Int64) -> Void = { _ in }) async throws -> Int64 {
        guard !started, !isCancelled else { throw CancellationError() }
        started = true
        guard maximumBytes >= 0, response.expectedContentLength <= maximumBytes else {
            stop()
            throw PageFetch.downloadTooLarge
        }
        let count = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (result: CheckedContinuation<Int64, Error>) in
                queue.addOperation { [delegate] in
                    delegate.accept(file, limit: maximumBytes, progress: progress, result: result)
                }
            }
        } onCancel: { self.stop() }
        try Task.checkCancellation()
        guard !isCancelled else { throw CancellationError() }
        return count
    }

    public func cancel() {
        isCancelled = true
        stop()
    }

    private nonisolated func stop() {
        task.cancel()
        queue.addOperation { [delegate] in delegate.finishDownload(CancellationError()) }
    }

    deinit { stop() }
}

/// A single main-frame request. URLSession serializes all delegate calls on
/// its private operation queue. Only that queue owns the accumulating bytes.
/// The stream delivers one result, never an unbounded queue of network chunks.
final class PageFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Payload: Sendable {
        case page(Data, URL, status: Int?)
        case download(WebDownload)
    }

    static let limit = 4 << 20
    private let reply: AsyncThrowingStream<Payload, Error>.Continuation
    private let permits: @MainActor @Sendable (URL) -> Bool
    private let signIn: @MainActor @Sendable (String, String, Bool) async -> URLCredential?
    private let forceDownload: Bool
    private var bytes = Data()
    private enum Destination {
        case page
        case pending(@Sendable (URLSession.ResponseDisposition) -> Void)
        case writing(FileHandle, Int64, @MainActor @Sendable (Int64) -> Void, CheckedContinuation<Int64, Error>)
        case finished
    }
    private var destination = Destination.page
    private var received: Int64 = 0
    private var lastReport = ContinuousClock.now

    private init(reply: AsyncThrowingStream<Payload, Error>.Continuation, forceDownload: Bool,
                 permits: @escaping @MainActor @Sendable (URL) -> Bool,
                 signIn: @escaping @MainActor @Sendable (String, String, Bool) async -> URLCredential?) {
        self.reply = reply
        self.forceDownload = forceDownload
        self.permits = permits
        self.signIn = signIn
    }

    @MainActor static func load(_ request: URLRequest, in context: WebContext, from page: WebPage?,
                                forceDownload: Bool = false,
                                permits: @escaping @MainActor @Sendable (URL) -> Bool,
                                signIn: @escaping @MainActor @Sendable (String, String, Bool) async -> URLCredential?) async throws -> Payload {
        try Task.checkCancellation()
        let (stream, reply) = AsyncThrowingStream<Payload, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let delegate = PageFetch(reply: reply, forceDownload: forceDownload, permits: permits, signIn: signIn)
        let revision = context.dataRevision
        let session = context.makeSession(delegate: delegate)
        page?.requests.add(session)
        var transferred = false
        defer {
            page?.requests.remove(session)
            if transferred { session.finishTasksAndInvalidate() } else { session.invalidateAndCancel() }
        }
        session.dataTask(with: request).resume()
        for try await result in stream {
            try Task.checkCancellation()
            guard page?.isClosed != true, context.dataRevision == revision else { throw CancellationError() }
            if case .download(let download) = result {
                transferred = true
                context.downloads.add(download)
                page?.downloads.add(download)
            }
            return result
        }
        throw CancellationError()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard case .page = destination, let http = response as? HTTPURLResponse, http.url?.isWebAddress == true else {
            reply.finish(throwing: Message("The server returned an invalid response."))
            return completionHandler(.cancel)
        }
        let disposition = http.value(forHTTPHeaderField: "Content-Disposition")?.trimmingCharacters(in: .whitespaces).lowercased()
        let mime = http.mimeType?.lowercased() ?? "text/html"
        let renderable = mime.contains("html") || mime == "text/plain" || mime.contains("xml")
        if forceDownload || disposition?.hasPrefix("attachment") == true || !renderable {
            guard (200..<300).contains(http.statusCode) else {
                reply.finish(throwing: Message("The server returned HTTP \(http.statusCode)."))
                return completionHandler(.cancel)
            }
            if http.statusCode == 206, dataTask.originalRequest?.value(forHTTPHeaderField: "Range") == nil {
                reply.finish(throwing: Message("The server returned only part of the download."))
                return completionHandler(.cancel)
            }
            destination = .pending(completionHandler)
            reply.yield(.download(WebDownload(http, task: dataTask, delegate: self, queue: session.delegateQueue)))
            reply.finish()
            return
        }
        guard http.expectedContentLength <= Self.limit else {
            reply.finish(throwing: Self.tooLarge)
            return completionHandler(.cancel)
        }
        completionHandler(.allow)
    }

    private static let tooLarge = Message("This page exceeds Bloodletter’s 4 MiB HTML limit.")
    fileprivate static let downloadTooLarge = Message("This download exceeds the file size limit.")

    fileprivate func accept(_ file: FileHandle, limit: Int64,
                            progress: @escaping @MainActor @Sendable (Int64) -> Void,
                            result: CheckedContinuation<Int64, Error>) {
        guard case .pending(let decision) = destination else { return result.resume(throwing: CancellationError()) }
        destination = .writing(file, limit, progress, result)
        decision(.allow)
    }

    fileprivate func finishDownload(_ error: Error?) {
        let previous = destination
        destination = .finished
        switch previous {
        case .pending(let decision): decision(.cancel)
        case .writing(_, _, _, let completion):
            if let error { completion.resume(throwing: error) }
            else { completion.resume(returning: received) }
        case .page, .finished: break
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        switch destination {
        case .writing(let output, let limit, let progress, _):
            do {
                guard Int64(data.count) <= limit - received else { throw Self.downloadTooLarge }
                try output.write(contentsOf: data)
                received += Int64(data.count)
                if ContinuousClock.now - lastReport >= .milliseconds(60) {
                    lastReport = .now
                    Task { @MainActor [received] in progress(received) }
                }
            } catch {
                finishDownload(error)
                dataTask.cancel()
            }
        case .page:
            // Also bound unannounced, chunked and decompressed response bodies.
            guard data.count <= Self.limit - bytes.count else {
                reply.finish(throwing: Self.tooLarge)
                dataTask.cancel()
                return
            }
            bytes.append(data)
        case .pending, .finished: break
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, willCacheResponse response: CachedURLResponse,
                    completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void) {
        if case .page = destination { completionHandler(response) }
        else { completionHandler(nil) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard case .page = destination else { return finishDownload(error) }
        if let error {
            reply.finish(throwing: error)
        } else if let response = task.response as? HTTPURLResponse, let url = response.url, url.isWebAddress {
            reply.yield(.page(bytes, url, status: response.statusCode))
            reply.finish()
        } else {
            reply.finish(throwing: Message("The server did not return a web page."))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let target = request.url, await permits(target) else {
            // Returning nil alone makes URLSession deliver the redirect body as a page.
            reply.finish(throwing: CancellationError())
            return nil
        }
        if response.url?.scheme?.lowercased() == "https", target.scheme?.lowercased() != "https" {
            reply.finish(throwing: Message("The server redirected to an insecure address."))
            return nil
        }
        if let from = response.url, Self.sameOrigin(from, target) { return request }
        // A 307 or 308 must not silently hand a user's POST fields to a second site.
        guard ["GET", "HEAD"].contains(request.httpMethod), request.httpBody == nil,
              request.httpBodyStream == nil else {
            reply.finish(throwing: Message("The server tried to send form data to another site."))
            return nil
        }
        var clean = request
        for header in ["Authorization", "Proxy-Authorization", "Cookie", "Origin", "Referer"] {
            clean.setValue(nil, forHTTPHeaderField: header)
        }
        return clean
    }

    private static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        let scheme = a.scheme?.lowercased()
        let standardPort = scheme == "https" ? 443 : 80
        return scheme == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased()
            && (a.port ?? standardPort) == (b.port ?? standardPort)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        let methods = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM]
        guard methods.contains(space.authenticationMethod) else { return (.performDefaultHandling, nil) }
        let origin = "\(space.protocol ?? "https")://\(space.host):\(space.port)"
        guard !space.isProxy(), let credential = await signIn(origin, space.realm ?? "", challenge.previousFailureCount > 0)
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, credential)
    }
}
