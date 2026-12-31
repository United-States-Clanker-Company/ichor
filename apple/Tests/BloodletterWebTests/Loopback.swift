#if os(macOS)
import Foundation
import IchorCore
import IchorReader
import Network

/// A private, ephemeral HTTP origin. All requests, including redirects, stay on loopback.
final class Loopback: @unchecked Sendable {
    struct Request {
        let path: String
        let method: String
        let headers: [String: String]
        let body: String
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "ichor.native.loopback")
    private let lock = NSLock()
    private var requests: [Request] = []
    private var ended = Set<String>()
    private var sent = 0
    private var heldFigure: NWConnection?

    init() async throws {
        let configuration = NWParameters.tcp
        configuration.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: configuration)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            receive(connection, previous: Data())
        }
        listener.start(queue: queue)
        let deadline = ContinuousClock.now + .seconds(5)
        while listener.port?.rawValue ?? 0 == 0 {
            guard ContinuousClock.now < deadline else {
                listener.cancel()
                throw Message("Could not start the local HTTP site.")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func url(_ path: String, other: Bool = false) -> URL {
        URL(string: "http://\(other ? "localhost" : "127.0.0.1"):\(listener.port!.rawValue)\(path)")!
    }

    func hits(_ path: String) -> [Request] { lock.withLock { requests.filter { $0.path == path } } }
    var paths: [String] { lock.withLock { requests.map(\.path) } }
    func disconnected(_ path: String) -> Bool { lock.withLock { ended.contains(path) } }
    var bytesSent: Int { lock.withLock { sent } }
    func close() {
        listener.cancel()
        lock.withLock { heldFigure?.cancel(); heldFigure = nil }
    }

    var waitingForFigure: Bool { lock.withLock { heldFigure != nil } }

    func releaseFigure() {
        let held = lock.withLock { defer { heldFigure = nil }; return heldFigure }
        if let held { sendFigure(held) }
    }

    private func sendFigure(_ connection: NWConnection) {
        let picture = DocumentRenderer.Picture(id: 0, width: 80, height: 64, rgb: Data(repeating: 60, count: 80 * 64 * 3))
        guard let data = PictureReader.compress(picture) else { return connection.cancel() }
        let headers = "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(headers.utf8) + data, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func receive(_ connection: NWConnection, previous: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            guard let self, let data, error == nil else { return connection.cancel() }
            let raw = previous + data
            guard raw.count <= 65536 else { return connection.cancel() }
            guard let split = raw.range(of: Data("\r\n\r\n".utf8)) else {
                if done { return connection.cancel() }
                return receive(connection, previous: raw)
            }
            let lines = String(decoding: raw[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            guard let request = lines.first?.split(separator: " "), request.count == 3 else { return connection.cancel() }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2 { headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces) }
            }
            let body = raw[split.upperBound...]
            guard body.count >= (Int(headers["content-length"] ?? "") ?? 0) else {
                if done { return connection.cancel() }
                return receive(connection, previous: raw)
            }
            let input = Request(path: String(request[1]), method: String(request[0]), headers: headers,
                                body: String(decoding: body, as: UTF8.self))
            lock.withLock { requests.append(input) }
            respond(connection, to: input)
        }
    }

    private func respond(_ connection: NWConnection, to request: Request) {
        var status = "200 OK", mime = "text/html; charset=utf-8", extra = "", body = ""
        switch request.path {
        case "/timetable":
            body = """
            <title>Timetable</title><article><h1>Timetable</h1>
            <figure><img src="/figure.jpg" width="80" height="64" alt="Route"></figure>
            <table><tr>\(String(repeating: "<td>Travel</td>", count: 10))</tr></table>
            </article>
            """
        case "/illustrated":
            body = """
            <title>Blue cliffs</title><article><h1>Blue cliffs</h1>
            <figure><img src="/figure.jpg" width="80" height="64" alt="Cliffs"></figure>
            \(String(repeating: "<p>At the end of every winter the river carves a deeper channel through these rocks.</p>", count: 10))
            </article>
            """
        case "/figure.jpg":
            // Serve the live page, then hold just the first offline extraction.
            if hits(request.path).count == 2 { lock.withLock { heldFigure = connection } }
            else { sendFigure(connection) }
            return
        case "/image-redirect":
            status = "302 Found"
            extra = "Set-Cookie: picture=secret; Path=/\r\nLocation: /jetty.jpg\r\n"
        case "/image-user":
            status = "302 Found"
            extra = "Location: http://reader:sample@127.0.0.1:\(listener.port!.rawValue)/account.jpg\r\n"
        case "/jetty.jpg":
            return sendFigure(connection)
        case "/waiting.jpg", "/huge.jpg", "/endless.jpg":
            mime = "image/jpeg"
            // Otherwise URLSession may withhold even Content-Length while
            // waiting for 512 bytes to determine the type of an image.
            extra = "X-Content-Type-Options: nosniff\r\n"
            body = "x"
        case "/redirect":
            status = "302 Found"
            extra = "Location: /article\r\n"
        case "/maintenance-redirect":
            status = "302 Found"
            extra = "Location: /maintenance\r\n"
        case "/maintenance":
            status = "503 Service Unavailable"
            body = "<title>Maintenance</title><article><h1>Maintenance</h1><p id=details>Try again tomorrow.</p></article>"
        case "/expires":
            extra = "Cache-Control: no-store\r\n"
            if hits(request.path).count == 1 { body = "<title>Article</title><p>Available once.</p>" }
            else {
                status = "410 Gone"
                body = "<title>Expired</title><p>The article was removed.</p>"
            }
        case "/article":
            body = """
            <title>River</title><h1>River</h1><a href="/other">Next</a>
            \((1...45).map { "<p>The river carries grains of sand from site \($0) through the entire valley.</p>" }.joined())
            <p>Blue chalcedony and a distant shore.</p>
            """
        case "/trail":
            let stretch = String(repeating: "A café overlooks the winding river. ", count: 68)
            body = """
            <title>Trail</title><article><p>\(stretch)<a href="/east">Juniper</a> by the bend.
            \(stretch)<a href="/west">Juniper</a> across the water near the old bridge. \(stretch)</p></article>
            """
        case "/catalog/forms":
            body = """
            <head><base href="../books/editions/"><base href="/ignored/"></head>
            <article><h1>Order an edition</h1>
            <p><a href="../index">All books</a> and <a href="urn:example:books">Catalogue name</a></p>
            <input form=reserve type=hidden name=edition value=linen>
            <form id=reserve action="/fallback"><input form=missing type=hidden name=unrelated value=skip>
            <button name=order value=yes formaction="../reserve" formmethod=post>Reserve</button>
            <button formaction="data:,invalid">Other</button></form>
            <form action="data:,invalid" method=post><input name=note value=first><button>Send</button></form>
            <form action="urn:example:missing"><button>Lookup</button></form>
            <form action="/fallback" method=dialog><button>Dialog</button></form>
            <form action="/upload" method=post enctype="multipart/form-data"><button>Upload</button>
            <input type=submit value=Instead formenctype="application/x-www-form-urlencoded"></form>
            <form action=""><button>Default</button></form>
            <form id=search action="/lookup"><input required name=q></form><button form=search formnovalidate>All</button>
            </article>
            """
        case "/catalog/links":
            body = """
            <head><base href="../books/editions/"></head>
            <p hidden><a download href="../café">Cover</a></p>
            <p><a target="_BLANK" href="../café">Visit the café</a> · <a download href="日本.txt">Notes</a></p>
            """
        case "/implicit":
            body = """
            <title>Search</title>
            <form action="/fallback"><input name=one><input name=two></form>
            <form action="/fallback"><input name=q><button disabled>First</button><button>Second</button></form>
            <form action="/lookup"><input type=search name=q value=ants></form>
            """
        case "/form":
            body = """
            <title>Form</title>
            <form method="get" action="/search"><input name="q" required>
            <input type="checkbox" name="extra" required value="show">
            <button type="submit" name="go" value="yes">Send</button></form>
            <form action="/submit" method="post"><input type="hidden" name="token" value="t">
            <input name="key" required><select name="choice"><option value="west">West</option>
            <option value="east" selected>East</option></select>
            <input type="radio" name="branch" value="left" checked><input type="radio" name="branch" value="right">
            <button>Submit</button></form>
            """
        case "/save-cookie":
            extra = "Set-Cookie: marker=first; Path=/; HttpOnly; SameSite=Strict; Max-Age=86400\r\n"
            body = "<title>Stored</title><p>One</p>"
        case "/session-cookie":
            extra = "Set-Cookie: ephemeral=second; Path=/; HttpOnly\r\n"
            body = "<title>Session</title><p>Two</p>"
        case "/inflated":
            guard let payload = try? (Data(repeating: 32, count: (4 << 20) + 1) as NSData).compressed(using: .zlib) else {
                return connection.cancel()
            }
            let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Encoding: deflate\r\nContent-Length: \(payload.length)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(headers.utf8) + (payload as Data), completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        case "/embedded-user":
            status = "302 Found"
            var target = URLComponents(url: url("/private"), resolvingAgainstBaseURL: false)!
            target.user = "reader"
            target.password = "synthetic"
            extra = "Location: \(target.url!)\r\n"
        case "/login", "/private-redirect":
            if request.headers["authorization"] != "Basic " + Data("reader:synthetic".utf8).base64EncodedString() {
                status = "401 Unauthorized"
                extra = "WWW-Authenticate: Basic realm=\"Fixture\"\r\n"
            } else if request.path == "/private-redirect" {
                status = "302 Found"
                extra = "Location: \(url("/outside", other: true))\r\n"
            } else {
                body = "<title>Signed in</title><p>This request was authenticated.</p>"
            }
        case "/away", "/cross-post", "/same-post", "/post-then-get":
            switch request.path {
            case "/away": status = "302 Found"
            case "/post-then-get": status = "303 See Other"
            default: status = "307 Temporary Redirect"
            }
            extra = "Location: \(url("/outside", other: request.path != "/same-post"))\r\n"
        case "/export-form":
            body = """
            <title>Export</title>
            <form action="/export-redirect" method="post">
            <input name="format" value="text"><button>Export</button></form>
            """
        case "/export-redirect":
            status = "307 Temporary Redirect"
            extra = "Location: /export\r\n"
        case "/export":
            if request.method != "POST" {
                status = "405 Method Not Allowed"
            } else {
                mime = "application/octet-stream"
                extra = "Content-Disposition: attachment; filename=export.txt\r\n"
                body = "exported \(request.body)"
            }
        case "/download-redirect":
            status = "302 Found"
            extra = "Location: /quick.txt\r\n"
        case "/single-file":
            extra = "Content-Disposition: attachment; filename=\"../../report.txt\"\r\nCache-Control: public, max-age=600\r\n"
            if hits(request.path).count == 1 { body = "one use only" }
            else { status = "410 Gone" }
        case "/unsolicited-range":
            status = "206 Partial Content"
            extra = "Content-Range: bytes 0-1/4\r\n"
            body = "ha"
        case "/quick.txt":
            mime = "text/plain"
            if request.headers["range"] == "bytes=2-" {
                status = "206 Partial Content"
                extra = "Content-Range: bytes 2-4/5\r\n"
                body = "ick"
            } else {
                body = "quick"
            }
        case "/large-file", "/short-file":
            mime = "application/octet-stream"
        case "/attachment":
            mime = "application/octet-stream"
            extra = "Content-Disposition: attachment; filename=note.txt\r\n"
        case "/endless", "/huge", "/waiting":
            break
        case "/disconnect": return connection.cancel()
        default:
            body = "<title>Next</title><p>Next page for the new document.</p>"
        }
        let path = request.path
        let length: String
        switch path {
        case "/huge", "/attachment":
            // CFNetwork can defer its response callback until the first payload byte.
            // Never send the other 4 MiB, even if the client waits for the whole body.
            body = "x"
            length = "Content-Length: 4194305\r\n"
        case "/large-file":
            body = "x"
            length = "Content-Length: 268435457\r\n"
        case "/huge.jpg":
            length = "Content-Length: 12582913\r\n"
        case "/short-file":
            body = "x"
            length = "Content-Length: 1000\r\n"
        case "/waiting", "/waiting.jpg", "/endless", "/endless.jpg": length = ""
        default: length = "Content-Length: \(body.utf8.count)\r\n"
        }
        let headers = "HTTP/1.1 \(status)\r\nContent-Type: \(mime)\r\n\(extra)\(length)Connection: close\r\n\r\n"
        connection.send(content: Data((headers + body).utf8), completion: .contentProcessed { [weak self] error in
            guard let self else { return connection.cancel() }
            guard error == nil else {
                recordEnd(path)
                return connection.cancel()
            }
            if path == "/endless" || path == "/endless.jpg" {
                sendMore(connection, path: path)
            } else if ["/waiting", "/waiting.jpg", "/huge", "/huge.jpg", "/attachment", "/large-file"].contains(path) {
                // Hold the body open. A correct client stops on the headers or a user action.
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                    self?.recordEnd(path)
                    connection.cancel()
                }
            } else {
                connection.cancel()
            }
        })
    }

    private func recordEnd(_ path: String) {
        lock.withLock { _ = ended.insert(path) }
    }

    private func sendMore(_ connection: NWConnection, path: String) {
        let chunk = Data(repeating: 65, count: 65536)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                self?.recordEnd(path)
                return connection.cancel()
            }
            let total = lock.withLock { sent += chunk.count; return sent }
            // Bound fixture traffic too, so a regression cannot exhaust the test host.
            if total < 32 << 20 { sendMore(connection, path: path) } else { connection.cancel() }
        })
    }
}
#endif
