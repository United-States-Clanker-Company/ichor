import Foundation
import IchorCore
import Testing

@Test func webAddressesValidateDecodedHostsAndEveryLabel() throws {
    for text in [
        "https://Example.ORG:443/path", "http://test_site-3.net./", "https://abc.test:65535",
        "http://127.0.0.1:1234/", "http://[::1]:5678/", "https://[2001:db8::12]/",
        "https://bücher.example/", "https://%C3%A9.site/", "https://%C3%A9%2Esite/"
    ] {
        let address = try #require(URL(string: text))
        #expect(address.isWebAddress, "Expected a web address for \(text)")
    }
    for text in [
        "https://.example.org", "https://a..b", "https://a%2E%2Eb/", "https://%C3%A9%2E.site/",
        "http://local%20host/", "https://a%2Fb.local/", "https://user:pw@site.test/",
        "https://user@host/", "https://example.com:0/", "https://bad.test:65536/", "file:///tmp/data"
    ] {
        let address = try #require(URL(string: text))
        #expect(!address.isWebAddress, "Unexpected web address for \(text)")
    }
}

@Test func documentValidationPreservesUnicodeAndCountsBytesBeforeRemovingControls() throws {
    let text = "François · 朝食 · 👩‍👩‍👧‍👦"
    let spans = (0...255).compactMap(Unicode.Scalar.init).map { PageDocument.Span(t: text + String($0)) }
    let page = PageDocument(title: "", source: "https://valid.example/", captured: 0, omitted: [],
                            blocks: [.init(id: "", kind: .paragraph, spans: spans)])
    let bytes = spans.reduce(0) { $0 + $1.t.utf8.count }
    let clean = try PageDocument.validated(page, limits: .init(text: bytes))
    let output = try #require(clean.blocks.first?.spans)
    #expect(output.map(\.t) == spans.map { span in
        String(String.UnicodeScalarView(span.t.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || $0.properties.generalCategory != .control
        }))
    })
    #expect(throws: PageDocument.Rejected.self) {
        try PageDocument.validated(page, limits: .init(text: bytes - 1))
    }
}

@Test func downloadNamesStayInOneDirectoryAndWithinFilesystemLimits() throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let combining = "x" + String(repeating: "\u{301}", count: 300)
    for raw in ["../\u{301}command.pdf", "a\u{202E}b.pdf", String(repeating: "🫐", count: 300) + ".pdf", combining + ".pdf"] {
        let safe = DownloadName.safe(raw)
        #expect(safe.utf8.count <= 200 && safe.hasSuffix(".pdf"))
        #expect(!safe.contains("\u{202E}"))
        let candidate = folder.appending(path: safe)
        #expect(candidate.deletingLastPathComponent().path == folder.path)
        try Data().write(to: candidate.appendingPathExtension("ichordownload"))
        let unique = DownloadName.unused(candidate)
        #expect(unique != candidate && unique.pathExtension == "pdf")
    }
}

@Test func pressureKeepsProtectedTabsAndReleasesOlderHiddenPages() {
    let now = Date()
    let policy = EvictionPolicy(maximumBytes: 5 << 20, maximumTabs: 5, idleLimit: 600)
    let tabs = (0..<500).map { age in
        EvictionPolicy.Candidate(id: UUID(), lastActive: now.addingTimeInterval(-Double(age)), bytes: 1 << 20, protected: age == 499)
    }
    let resting = policy.evictions(from: tabs, pressure: .normal, now: now)
    #expect(resting.count == 495 && resting.first == tabs[498].id)
    let critical = policy.evictions(from: tabs, pressure: .critical, now: now)
    #expect(critical.count == 499 && !critical.contains(tabs[499].id))
    #expect(!Lifecycle.active.canBecome(.suspended))
    #expect(Lifecycle.warm.canBecome(.suspended) && Lifecycle.suspended.canBecome(.archived))
}

@Test func filenamePrefersTheUnicodeParameterAndKeepsQuotedSemicolons() throws {
    let source = try #require(URL(string: "https://download.example/data"))
    for (header, expected) in [
        ("attachment; filename=report.pdf; filename*=UTF-8''caf%C3%A9.pdf", "café.pdf"),
        ("attachment; filename=\"Part 1; charts.pdf\"", "Part 1; charts.pdf"),
        ("attachment; filename=\"../../.report\u{202E}fdp.exe\"", "reportfdp.exe"),
    ] {
        let response = try #require(HTTPURLResponse(url: source, statusCode: 200, httpVersion: "HTTP/1.1",
                                                    headerFields: ["Content-Disposition": header]))
        let suggestion = DownloadName.filename(from: response, fallback: "data")
        #expect(DownloadName.safe(suggestion) == expected)
    }
}
