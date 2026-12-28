import SwiftUI
import WebKit

/// Rules that need no window. Run with tests/unit/run.sh.
@main struct BrowserTests {
    nonisolated(unsafe) static var checks = 0

    static func expect(_ condition: Bool, _ what: @autoclosure () -> String, line: Int = #line) {
        checks += 1
        if !condition { print("FAIL line \(line): \(what())"); exit(1) }
    }

    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    @MainActor static func main() async throws {
        lifecycle()
        layout()
        addresses()
        fuzzy()
        shortcuts()
        settings()
        names()
        etching()
        documents()
        try await library()
        try await capture()
        print("\(checks) checks passed")
        exit(0)
    }

    static func lifecycle() {
        let legal: Set<[Lifecycle]> = [[.active, .warm], [.warm, .active], [.warm, .suspended], [.suspended, .active], [.suspended, .warm],
                                       [.suspended, .archived], [.archived, .active], [.archived, .warm]]
        for from in Lifecycle.allCases { for to in Lifecycle.allCases { expect(from.canBecome(to) == legal.contains([from, to]), "\(from) to \(to)") } }

        let now = Date(timeIntervalSince1970: 1_000_000)
        let policy = EvictionPolicy(maximumBytes: 1000 << 20, maximumTabs: 4, idleLimit: 1800)
        func tab(_ idle: Double, _ megabytes: Int, pinned: Bool = false, protected: Bool = false) -> EvictionPolicy.Candidate {
            .init(id: UUID(), lastActive: now.addingTimeInterval(-idle), bytes: megabytes << 20, pinned: pinned, protected: protected)
        }
        let few = [tab(60, 100), tab(120, 100)]
        expect(policy.evictions(from: few, pressure: .normal, now: now).isEmpty, "within budget nothing rests")
        let old = tab(1801, 1)
        expect(policy.evictions(from: few + [old], pressure: .normal, now: now) == [old.id], "an idle tab rests")
        expect(policy.evictions(from: [tab(9999, 1, pinned: true)], pressure: .normal, now: now).isEmpty, "a pinned tab does not expire")
        let kept = tab(9999, 900, protected: true)
        expect(policy.evictions(from: few + [kept], pressure: .critical, now: now) == few.sorted { $0.lastActive < $1.lastActive }.map(\.id), "protected tabs survive critical pressure")
        let large = tab(100, 900), small = tab(110, 10), recent = tab(5, 300)
        expect(policy.evictions(from: [small, recent, large], pressure: .normal, now: now).first == large.id, "a large tab leaves before a slightly older small one")
        let many = (0..<10).map { tab(Double($0 * 10 + 1), 10) }
        expect(policy.evictions(from: many, pressure: .normal, now: now) == many.suffix(6).reversed().map(\.id), "the oldest beyond the limit rest")
    }

    static func layout() {
        var random = Seeded(state: 42)
        for _ in 0..<300 {
            var tabs = (0..<Int.random(in: 1...8, using: &random)).map { _ in UUID() }
            var layout = Layout(tabs[0])
            for _ in 0..<60 {
                switch Int.random(in: 0..<6, using: &random) {
                case 0: layout.show(tabs.randomElement(using: &random)!)
                case 1, 2: layout.split(Bool.random(using: &random) ? .row : .column, showing: tabs.randomElement(using: &random)!)
                case 3:
                    let gone = tabs.randomElement(using: &random)!
                    if tabs.count == 1 { tabs.append(UUID()) }
                    tabs.removeAll { $0 == gone }
                    layout.remove(gone, fallback: tabs.first { !layout.tabs.contains($0) } ?? tabs[0])
                case 4: layout.focusNext(Bool.random(using: &random) ? 1 : -1)
                default:
                    if case .split(let split) = layout.root { layout.resize(split.id, to: Double.random(in: -1...2, using: &random)) }
                }
                let shown = layout.tabs
                expect(!shown.isEmpty && shown.count <= Layout.maximumPanes, "between one and four panes")
                expect(Set(shown).count == shown.count, "no tab twice")
                expect(shown.contains(layout.focus), "focus is visible")
                expect(Set(shown).isSubset(of: tabs), "only open tabs are shown")
                if case .split(let split) = layout.root { expect((0.15...0.85).contains(split.fraction), "a pane never vanishes") }
            }
            let saved = try! JSONDecoder().decode(Layout.self, from: JSONEncoder().encode(layout))
            expect(saved == layout, "a layout survives saving")
            let left = Array(tabs.shuffled(using: &random).prefix(max(1, tabs.count / 2)))
            let repaired = Layout.restored(saved, tabs: left)
            expect(Set(repaired.tabs).isSubset(of: left) && repaired.tabs.contains(repaired.focus), "a saved layout is repaired")
        }
    }

    static func addresses() {
        func open(_ text: String) -> Address { .open(URL(string: text)!) }
        let cases: [(String, Address)] = [
            ("example.org", open("https://example.org")), (" www.chat.com ", open("https://www.chat.com")), ("http://example.org/a?b=c#d", open("http://example.org/a?b=c#d")),
            ("example.org:8443/path?q=one%20two", open("https://example.org:8443/path?q=one%20two")), ("localhost:3000/app", open("http://localhost:3000/app")),
            ("127.0.0.1:8080", open("http://127.0.0.1:8080")), ("192.168.1.4", open("http://192.168.1.4")), ("[::1]:5173/", open("http://[::1]:5173/")), ("8.8.8.8", open("https://8.8.8.8")),
            ("how do b-trees work", .search("how do b-trees work")), ("rust", .search("rust")), ("node.js", .search("node.js")), ("Vec.new", .search("Vec.new")),
            ("node.js/docs", open("https://node.js/docs")), ("what is 1.5", .search("what is 1.5")), ("ichor://start", .start),
            ("", .invalid), ("javascript:alert(1)", .invalid), ("https://", .invalid), ("ftp://example.org", .invalid), ("https://user@example.org", .invalid),
            ("example.org:65536", .invalid), ("https://bad..host", .invalid), ("file://remote.invalid/page.html", .invalid), ("relative/file.html", .invalid),
            ("/tmp/a.html", .open(URL(fileURLWithPath: "/tmp/a.html"))),
        ]
        for (text, wanted) in cases { expect(Address(text) == wanted, "\(text) became \(Address(text))") }
        expect(SearchEngine.duckDuckGo.url(for: "a+b & c")?.absoluteString == "https://duckduckgo.com/?q=a%2Bb%20%26%20c", "search words are escaped")
        for engine in SearchEngine.allCases { expect(engine.url(for: "x")?.isWebAddress == true, engine.title) }
    }

    static func fuzzy() {
        func rank(_ query: String, _ texts: [String]) -> [String] {
            let query = Fuzzy(query)
            return texts.compactMap { text in query.score(Fuzzy.Prepared(text)).map { (text, $0) } }.sorted { $0.1 > $1.1 }.map(\.0)
        }
        expect(rank("split r", ["Split Down", "Split Right", "Respite larder"]).first == "Split Right", "words match in any part")
        expect(rank("ntb", ["Zoom Out", "New Tab"]).first == "New Tab", "initials match")
        expect(rank("cafe", ["Café Society", "Scarface"]).first == "Café Society", "accents fold")
        expect(rank("tabs new", ["New Tab open"]).isEmpty, "every word must match")
        expect(rank("xqz", ["New Tab", "Reload"]).isEmpty, "no match is no match")
        expect(rank("home", ["Welcome to the home page", "Home"]).first == "Home", "an earlier match wins")
    }

    @MainActor static func shortcuts() {
        var settings = Settings()
        var seen: [Shortcut: String] = [:]
        for command in Commands.all {
            guard let shortcut = command.shortcut else { continue }
            expect(shortcut.isUsable && shortcut.native != nil, "\(command.id) has an unusable shortcut")
            expect(seen[shortcut] == nil, "\(command.id) and \(seen[shortcut] ?? "") share \(shortcut.label)")
            seen[shortcut] = command.id
        }
        let reload = Commands["go.reload"], find = Commands["page.find"]
        Commands.assign(Shortcut("f"), to: reload, in: &settings)
        expect(Commands.command(using: Shortcut("f"), in: settings)?.id == "go.reload", "a shortcut moves to its new command")
        expect(Commands.shortcut(for: find, in: settings) == nil, "the old owner loses it")
        Commands.assign(nil, to: reload, in: &settings)
        expect(Commands.command(using: Shortcut("r"), in: settings) == nil, "a cleared shortcut does nothing")
        Commands.assign(Shortcut("r"), to: reload, in: &settings)
        expect(settings.shortcuts["go.reload"] == nil, "choosing the default stores nothing")
    }

    static func settings() {
        let odd = Data(#"{"searchEngine":"altavista","sidebarWidth":"wide","askWhereToSave":true,"fromTheFuture":[1,2]}"#.utf8)
        let read = try! JSONDecoder().decode(Settings.self, from: odd)
        expect(read.askWhereToSave && read.searchEngine == .duckDuckGo && read.sidebarWidth == 232, "one bad value does not lose the rest")
        var custom = Settings()
        custom.shortcuts = ["a": .removed, "b": .custom(Shortcut("k", [.command, .shift]))]
        expect(try! JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(custom)) == custom, "settings survive saving")
    }

    @MainActor static func names() {
        let cases = ["report.pdf": "report.pdf", "../../etc/passwd": "passwd", "..": "Download", ".bashrc": "bashrc", "a\u{202e}fdp.exe": "afdp.exe", "": "Download",
                     "bad\u{0}name\n.txt": "badname.txt", "C:\\Users\\x.doc": "x.doc", "  spaced .txt ": "spaced .txt"]
        for (given, wanted) in cases { expect(Downloads.safeName(given) == wanted, "\(given.debugDescription) became \(Downloads.safeName(given))") }
        let long = Downloads.safeName(String(repeating: "é", count: 400) + ".tar")
        expect(long.utf8.count < 255 && long.hasSuffix(".tar"), "long names keep their ending")
    }

    static func etching() {
        let shown = EtchingPlayback.Viewer(visible: true, reduceMotion: false)
        let hidden = EtchingPlayback.Viewer(visible: false, reduceMotion: false)
        let reduced = EtchingPlayback.Viewer(visible: true, reduceMotion: true)
        expect(EtchingPlayback.forViewer(shown, failed: false) == .playing, "visible start page animates")
        expect(EtchingPlayback.forViewer(hidden, failed: false) == .paused, "hidden start page pauses")
        expect(EtchingPlayback.forViewer(reduced, failed: false) == .still, "reduced motion keeps the still engraving")
        expect(EtchingPlayback.forViewer(shown, failed: true) == .still, "playback failure falls back to the still engraving")
        expect(EtchingPlayback.shared(for: [], failed: false) == .paused, "no start page pauses playback")
        expect(EtchingPlayback.shared(for: [shown, hidden], failed: false) == .playing, "one visible start page keeps animation running")
        expect(EtchingPlayback.shared(for: [hidden, hidden], failed: false) == .paused, "all hidden start pages pause playback")
        expect(EtchingPlayback.shared(for: [reduced], failed: false) == .still, "reduced motion tears down the player")
        expect(EtchingPlayback.shared(for: [shown], failed: true) == .still, "failure tears down the player")
    }

    static func documents() {
        func document(_ blocks: String, source: String = "https://a.test/") -> Data {
            Data(#"{"ichor_document":1,"title":"T\u0007","source":"\#(source)","captured":1,"omitted":[],"blocks":[\#(blocks)]}"#.utf8)
        }
        func rejects(_ data: Data, _ why: String) { expect((try? PageDocument.validated(data)) == nil, why) }
        expect(URL(string: "https://app.test/reset-password/eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.abcdefghijk?x=1#y")!.sharedAddress.contains("eyJ") == false, "tokens in a path stay here")
        expect(URL(string: "https://app.test/guide/intro?x=1#y")!.sharedAddress == "https://app.test/guide/intro", "ordinary addresses are shared without parameters")
        let good = try! PageDocument.validated(document(#"{"id":"evil","kind":"paragraph","spans":[{"t":"Hi\u0000","h":"javascript:x"},{"t":"ok","h":"https://b.test/"}]}"#))
        expect(good.blocks[0].id == "p1" && good.title == "T", "ids are reassigned and control characters dropped")
        expect(good.blocks[0].spans![0].h == nil && good.blocks[0].spans![1].h == "https://b.test/", "only safe links remain")
        rejects(document("", source: "javascript:alert(1)"), "script sources")
        rejects(document(#"{"id":"a","kind":"script"}"#), "unknown kinds")
        rejects(Data("{}".utf8), "missing fields")
        rejects(document(String(repeating: #"{"id":"a","kind":"quote","blocks":["#, count: 20) + #"{"id":"a","kind":"rule"}"# + String(repeating: "]}", count: 20)), "deep nesting")
        rejects(document(Array(repeating: #"{"id":"a","kind":"rule"}"#, count: 20_001).joined(separator: ",")), "too many blocks")
        rejects(document(#"{"id":"a","kind":"figure","image":{"width":-1,"height":5,"alt":""}}"#), "negative sizes")
        rejects(Data(repeating: 32, count: 5 << 20), "too many bytes")
        let markup = try! PageDocument.validated(document(#"{"id":"a","kind":"paragraph","spans":[{"t":"<img src=x onerror=alert(1)>"}]},{"id":"b","kind":"figure","image":{"width":9,"height":9,"alt":"\"><script>"}}"#)).markup(style: "")
        expect(!markup.contains("<script") && !markup.contains("<img"), "markup is escaped")
        expect(markup.contains("Picture not included"), "missing pictures are named")
        var later = good
        later.captured = 99
        expect(later.revision == good.revision, "capture time does not change the revision")
    }

    static func library() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ichor-unit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = Profile(name: "Personal")
        let space = WorkspaceRecord(id: UUID(), name: "Home", profile: profile.id, groups: [TabGroup(name: "Reading")], layout: nil)
        var tab = TabRecord(id: UUID(), workspace: space.id, title: "A", history: [nil, URL(string: "https://a.test/")!], cursor: 1, group: space.groups[0].id, lastActive: .now)
        do {
            let (library, session) = try Library.open(folder)
            expect(session.tabs.isEmpty && session.profiles.isEmpty, "a new library is empty")
            try await library.save(profile, position: 0)
            var changes = Library.Changes()
            changes.workspaces = [(space, 0)]
            changes.tabs = [(tab, 0, .replaced(Data([1, 2, 3])))]
            changes.current = space.id
            try await library.apply(changes)
            // An impossible change must leave nothing half done.
            var broken = Library.Changes()
            tab.title = "B"
            var lost = tab
            lost.id = UUID()
            lost.workspace = UUID()
            broken.tabs = [(tab, 0, .unchanged), (lost, 1, .unchanged)]
            expect((try? await library.apply(broken)) == nil, "a tab needs its workspace")
        }
        let (library, session) = try Library.open(folder)
        expect(session.tabs.map(\.title) == ["A"] && session.current == space.id, "the failed change was undone")
        expect(session.workspaces == [space], "groups and names return")
        expect(try await library.state(of: tab.id) == Data([1, 2, 3]), "page state returns")
        var closing = Library.Changes()
        closing.closedTabs = [tab.id]
        try await library.apply(closing)
        expect(try await library.state(of: tab.id) == nil, "a closed tab is not open")
        var reopening = Library.Changes()
        tab.title = "A"
        reopening.tabs = [(tab, 0, .unchanged)]
        reopening.reopenedTabs = [tab.id]
        try await library.apply(reopening)
        expect(try await library.state(of: tab.id) == Data([1, 2, 3]), "a reopened tab keeps its place")
        try await library.apply(closing)
        try await library.backUp()
        try await library.delete(profile: profile.id)
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where !file.hasDirectoryPath {
            expect(try Data(contentsOf: file).range(of: Data("a.test".utf8)) == nil, "a deleted profile remains in \(file.lastPathComponent)")
        }
    }

    @MainActor static func capture() async throws {
        let html = """
            <title>A Study of Rivers | Site</title><meta property="og:site_name" content="River Notes"><meta name="author" content="A. Writer">
            <nav><p>Navigation words that are long enough to look like a paragraph of prose</p></nav>
            <div class="share-buttons">Share this now</div>
            <article><h1>A Study of Rivers</h1><p>Rivers <em>carry</em> silt and <a href="/delta">form deltas</a> where they
              meet the sea, and <strong>the sorting of grains</strong> is a slow business indeed.</p>
            \(String(repeating: "<p>Water moves faster on the outside of a bend, so the bank wears away there and the river wanders further.</p>", count: 8))
            <p hidden>Hidden words</p><p style="display:none">Invisible words</p>
            <ul><li>One<ul><li>Nested</li></ul></li><li>Two</li></ul>
            <ol start=3><li>Third</li></ol><blockquote><p>Quoted</p></blockquote><pre><code class="language-swift">let a = 1
            let b = 2</code></pre>
            <table><caption>Flow</caption><tr><th>River<th>Rate<tr><td rowspan=2>Nile<td>2,830<tr><td>2,900</table>
            <figure><img width=300 height=100 alt="A bend"><figcaption>The bend</figcaption></figure><hr>
            <textarea>Unsaved secret</textarea><div contenteditable>Editable secret</div><input value="Typed secret">
            <video width=100 height=80></video><script>var hidden = "script secret"</script></article>
            <footer><p>Footer words that should not be part of the article at all, however long they are.</p></footer>
            """
        let context = WebContext(profile: Profile(name: "Test"), library: nil)
        let page = WebPage(.window(context.configuration()), context: context)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 900, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = page.view
        window.orderBack(nil)
        page.start()
        page.view.loadHTMLString(html, baseURL: URL(string: "https://rivers.test/study"))
        try await page.settle()
        while page.title.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let found = try await page.capture()
        let document = found.document, text = document.passages.map(\.text).joined(separator: "\n")
        expect(document.title == "A Study of Rivers" && document.site == "River Notes" && document.byline == "A. Writer", "\(document.title) \(document.site ?? "") \(document.byline ?? "")")
        for unwanted in ["secret", "Navigation", "Footer", "Share", "Hidden words", "Invisible"] { expect(!text.contains(unwanted), "\(unwanted) was captured") }
        expect(document.blocks.map(\.kind) == [.paragraph] + Array(repeating: .paragraph, count: 8) + [.list, .list, .quote, .code, .table, .figure, .rule], "\(document.blocks.map(\.kind))")
        let first = document.blocks[0].spans!
        expect(first.map(\.t).joined() == "Rivers carry silt and form deltas where they meet the sea, and the sorting of grains is a slow business indeed.", first.map(\.t).joined())
        expect(first.first { $0.h != nil } == .init(t: "form deltas", m: nil, h: "https://rivers.test/delta") && first.contains { $0.m == [.strong] }, "links and emphasis are kept")
        let list = document.blocks[9], numbered = document.blocks[10], code = document.blocks[12], table = document.blocks[13]
        expect(list.blocks![0].spans![0].t == "One" && list.blocks![0].blocks![0].blocks![0].spans![0].t == "Nested" && list.blocks!.count == 2, "lists nest")
        expect(numbered.ordered == true && numbered.start == 3, "numbering starts where it did")
        expect(code.language == "swift" && code.text!.contains("let a = 1\n") && code.text!.contains("let b = 2"), "code keeps its lines")
        expect(table.rows!.count == 3 && table.rows![1][0].rowspan == 2 && table.rows![0][0].header == true && table.spans![0].t == "Flow", "tables keep their shape")
        expect(document.omitted.contains(.init(kind: "video", count: 1)) && document.omitted.contains(.init(kind: "editable text", count: 1)), "\(document.omitted)")
        expect(found.readable && !found.sensitive, "an article is readable")
        expect(try await page.view.evaluateJavaScript("typeof ichor") as? String == "undefined", "the page cannot see Ichor's script")
        page.close()
    }
}
