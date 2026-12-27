import AppKit

@main
struct DesktopTests {
    @MainActor static func checkArtwork(in app: Bundle) {
        guard let path = app.object(forInfoDictionaryKey: "ATSApplicationFontsPath") as? String,
              let url = app.resourceURL?.appending(path: path),
              let provider = CGDataProvider(url: url as CFURL),
              CGFont(provider)?.postScriptName as String? == "GrenzeGotisch-Regular"
        else { fatalError("Missing or incorrect Grenze Gotisch font in app bundle") }
        for name in ["Mark", "Pass", "field", "solar", "orbit", "ChatGPT"] {
            guard let image = app.image(forResource: name),
                  image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil
            else { fatalError("Cannot load bundled artwork \(name)") }
        }
        guard let name = app.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
              let icon = app.image(forResource: name)
        else { fatalError("Missing app icon") }
        let sizes = icon.representations.filter { $0.pixelsWide == $0.pixelsHigh }.map(\.pixelsWide)
        precondition(sizes.sorted() == [16, 32, 32, 64, 128, 256, 256, 512, 512, 1024])
        print("Bundled artwork decoded and all ten app icon sizes found")
    }

    @MainActor static func main() async throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let app = Bundle(url: url) else { fatalError("Missing desktop app") }
        checkArtwork(in: app)
        let renderer = Renderer(executable: url.appending(path: "Contents/MacOS/Bloodletter"))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appending(path: "first page.html")
        let second = folder.appending(path: "second.html")
        let broken = folder.appending(path: "broken.html")
        try Data("<p>Original</p>".utf8).write(to: page)
        try Data("<script>unsupported</script>".utf8).write(to: broken)

        let browser = Browser()
        let tab = browser.selected
        precondition(!browser.chatGPT.isPresented && browser.chatGPT.webView == nil)
        precondition(ChatGPTSession.home.absoluteString == "https://chatgpt.com/")
        for address in ["https://chatgpt.com/c/123", "https://auth.openai.com/log-in"] {
            precondition(ChatGPTSession.destination(for: URL(string: address)!, clicked: false) == .sidebar)
        }
        for address in ["https://example.org", "https://chatgpt.com.example.org", "http://chatgpt.com",
                        "https://chatgpt.com:8443"] {
            let url = URL(string: address)!
            precondition(ChatGPTSession.destination(for: url, clicked: true) == .browser)
            precondition(ChatGPTSession.destination(for: url, clicked: false) == .blocked)
        }
        for address in ["file:///tmp/page.html", "ichor://start", "https://example.org@chatgpt.com"] {
            precondition(ChatGPTSession.destination(for: URL(string: address)!, clicked: true) == .blocked)
        }
        print("ChatGPT sidebar starts offline and restricts top-level navigation")

        for address in ["https://example.invalid", "file://remote.invalid/page.html"] {
            browser.address = address
            browser.submit()
            precondition(browser.message != nil && tab.url == nil && !tab.canGoBack)
            browser.message = nil
        }
        browser.address = page.absoluteString
        browser.submit()
        precondition(tab.url?.path == page.path)
        browser.open(second)
        tab.back()
        precondition(tab.url?.path == page.path && tab.canGoForward)
        tab.forward()
        precondition(tab.url == second)
        tab.back()
        browser.open(broken)
        precondition(!tab.canGoForward)
        tab.back()

        browser.newTab()
        let other = browser.selected
        precondition(other.url == nil && !other.canGoBack)
        browser.open(second)
        browser.cycle(-1)
        precondition(browser.selected === tab && tab.url?.path == page.path)
        browser.close(tab)
        precondition(browser.selected === other && other.url == second)
        browser.close(other)
        precondition(browser.tabs.count == 1 && browser.selected.url == nil)

        let active = browser.selected
        browser.open(page)
        await active.render(width: 256, using: renderer)
        precondition(active.frame?.image.width == 256)
        try Data("<p>Changed</p>".utf8).write(to: page)
        await active.render(width: 160, using: renderer)
        guard let resized = active.frame else { fatalError("No resized frame") }
        precondition(resized.image.width == 160)
        for provider in ["chatgpt", "claude"] {
            let preview = try await renderer.ask(resized.page.bytes, width: resized.image.width,
                                                provider: provider, question: "What changed?", send: false)
            precondition(preview.contains("Original") && !preview.contains("Changed"))
        }
        active.reload()
        await active.render(width: 160, using: renderer)
        precondition(active.frame?.page.bytes == Data("<p>Changed</p>".utf8))

        // Navigate as soon as the pending resize yields the main actor.
        let navigation = Task { active.visit(broken) }
        await active.render(width: 200, using: renderer)
        await navigation.value
        precondition(active.url == broken && active.frame == nil)
        await active.render(width: 200, using: renderer)
        guard case .failed = active.content else { fatalError("Unsupported markup did not fail") }
        precondition(active.frame == nil)
        active.back()
        await active.render(width: 200, using: renderer)
        precondition(active.frame?.page.url == page && active.frame?.image.width == 200)
        precondition(browser.chatGPT.webView == nil)
        print("Desktop navigation, rendering, snapshots, both previews and error recovery passed")
    }
}
