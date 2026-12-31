import Foundation

@main enum InboxTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ text: String) { description = text }
    }

    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message) }
    }

    static func validateAddresses() throws {
        for text in [
            "https://example.org/a?x=one&x=%20#section", "HTTP://EXAMPLE.ORG",
            "https://xn--caf-dma.example/%F0%9F%8C%B8", "http://[::1]:9090",
            "http://localhost", "https://127.0.0.1:65535/"
        ] {
            try check(ShareInbox.validated(text)?.absoluteString == text, "Rejected or rewrote \(text)")
        }
        for text in [
            "", "search terms", "//example.org", "/relative", "file:///tmp/index.html", "ichor://start",
            "javascript:void(0)", "data:text/plain,content", "mailto:test@example.org", "https:///orphan",
            "http://@example.org", "https://user:pw@site.example/", "http://user%3Akey@site.example/",
            "https://user%40example.org", "https://a%2Fb.example", "https://good.example\\@bad.example",
            "https://.test", "https://bad..test", "http://127.1", "https://[none]", "http://256.0.0.1",
            "https://example.org:", "http://example.org:0", "https://example.org:65536",
            "https://example.org:999999999999999999999999/", "http://example.org/a\nb",
            "https://example.org/a%0D%0A", "https://example.org/a%00", "https://example.org/a%xy",
            "https://example.org/\(String(repeating: "x", count: 16 * 1024))"
        ] {
            try check(ShareInbox.validated(text) == nil, "Accepted an invalid link")
        }
    }

    static func validateGroups() throws {
        for id in ["org.ichor.ios", "org.ichor.ios.experimental"] {
            let group = ShareInbox.group(for: id, extensionBundle: false)
            try check(group == "group." + id, "Wrong application group")
            try check(ShareInbox.group(for: id + ".share", extensionBundle: true) == group, "Group mismatch")
            try check(ShareInbox.group(for: id, extensionBundle: true) == nil, "Accepted an unknown extension")
        }
    }

    static func shared(_ attachments: [NSItemProvider]) async -> URL? {
        let item = NSExtensionItem()
        item.attachments = attachments
        return await withCheckedContinuation { reply in
            _ = loadSharedLink(from: [item]) { reply.resume(returning: $0) }
        }
    }

    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Share inbox test failed. \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        try validateGroups()
        try validateAddresses()

        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let folder = root.appending(component: "Links", directoryHint: .isDirectory)
        let sender = ShareInbox(folder: folder)
        let app = ShareInbox(folder: folder)
        let first = URL(string: "https://example.org/article?x=one#paragraph")!
        let second = URL(string: "https://example.org/new")!

        let provider = NSItemProvider(object: first as NSURL)
        let text = NSItemProvider(object: "https://text-only.example" as NSString)
        try check(await shared([provider, text]) == first, "Lost the original typed web link")
        try check(await shared([text]) == nil, "Reinterpreted selected text as a link")
        try check(await shared([provider, NSItemProvider(object: second as NSURL)]) == nil, "Accepted two links")
        try check(await shared([NSItemProvider(object: root as NSURL)]) == nil, "Accepted a local file")
        let user = URL(string: "https://person:secret@example.org")!
        try check(await shared([NSItemProvider(object: user as NSURL)]) == nil, "Accepted a credentialed address")

        let unavailable = ShareInbox(folder: nil)
        try check(try await unavailable.pending().isEmpty, "Unavailable container returned links")
        do {
            try await unavailable.enqueue(first)
            throw Failure("Accepted a link without a container")
        } catch ShareInbox.Failure.unavailable {}
        for url in [URL(filePath: "/tmp"), URL(string: "https://name:password@example.org")!, URL(string: "/path", relativeTo: first)!] {
            do {
                try await sender.enqueue(url)
                throw Failure("Accepted a prohibited input")
            } catch ShareInbox.Failure.unsupported {}
        }

        try check(try await app.pending().isEmpty, "New queue was not empty")
        try check(!files.fileExists(atPath: folder.path), "Opening the app created the inbox")
        try await sender.enqueue(first)
        try await sender.enqueue(second)
        let links = try await app.pending()
        try check(links.map(\.url) == [first, second], "Lost or reordered confirmed links")
        try check(try await ShareInbox(folder: folder).pending() == links, "Reading consumed a pending link")
        try check(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true,
                  "Queue is eligible for backup")

        let other = ShareInbox(folder: root.appending(component: "Experimental"))
        try check(try await other.pending().isEmpty, "Isolated containers shared state")
        try await other.enqueue(second)
        let prefix = "https://example.org/"
        let limit = URL(string: prefix + String(repeating: "a", count: 16 * 1024 - prefix.utf8.count))!
        try await other.enqueue(limit)
        let longest = try await other.pending().last
        try check(longest?.url == limit, "Failed to round-trip a maximum length link")
        if let longest { try await other.remove(longest) }
        try await app.remove(links[0])
        try await app.remove(links[0])
        try check(try await app.pending() == [links[1]], "Discarding one link lost a different link")
        try check(try await other.pending().map(\.url) == [second], "Discard crossed containers")

        // Simulate partial writes, malformed storage, a valid plist with forbidden
        // contents, and a link to an item outside the queue. None should be opened.
        func path() -> URL { folder.appending(component: UUID().uuidString + ".link") }
        try Data("incomplete".utf8).write(to: path())
        try Data(repeating: 0, count: 128 * 1024).write(to: path())
        let invalid: [String: Any] = ["date": Date(), "address": "file:///tmp/not-web"]
        try PropertyListSerialization.data(fromPropertyList: invalid, format: .binary, options: 0).write(to: path())
        let valid = folder.appending(component: links[1].id.uuidString + ".link")
        let outside = root.appending(component: "outside")
        try files.copyItem(at: valid, to: outside)
        try files.createSymbolicLink(at: path(), withDestinationURL: outside)
        try check(try await app.pending() == [links[1]], "Imported a corrupt or untrusted record")
        try await app.remove(links[1])
        try check(files.fileExists(atPath: outside.path), "Following a symlink changed a file outside the queue")

        let redirect = root.appending(component: "Redirect", directoryHint: .isDirectory)
        try files.createSymbolicLink(at: redirect, withDestinationURL: folder)
        do {
            try await ShareInbox(folder: redirect).enqueue(first)
            throw Failure("Wrote through a redirected inbox")
        } catch ShareInbox.Failure.unavailable {}

        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 0..<48 {
                group.addTask {
                    let independent = ShareInbox(folder: folder)
                    try await independent.enqueue(first.appending(component: String(n)))
                }
            }
            try await group.waitForAll()
        }
        let batch = try await app.pending()
        try check(batch.count == 48 && Set(batch.map(\.url)).count == 48, "Concurrent writers lost or overwrote links")
        for link in batch { try await app.remove(link) }
        try check(try await app.pending().isEmpty, "Import left acknowledged links behind")
        print("Share inbox passed typed providers, URL validation, group isolation, backup exclusion, restart, discard, corruption and 48 simultaneous writes.")
    }
}
