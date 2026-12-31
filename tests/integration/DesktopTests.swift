import AVFoundation
import AppKit
import Foundation
import IchorCore
import IchorReader

@main
struct DesktopTests {
    @MainActor static func checkDownloadReplacement(in folder: URL) throws {
        let target = folder.appending(path: "existing.txt")
        var incoming = target.appendingPathExtension("ichordownload")
        let before = Data("Keep until success".utf8)
        let after = Data("Downloaded contents".utf8)
        try before.write(to: target)
        guard let approved = try Downloads.Replacement(confirmed: target) else { fatalError("Missing destination") }
        try after.write(to: incoming)
        try FileManager.default.removeItem(at: incoming)
        guard try Data(contentsOf: target) == before else { fatalError("Cancellation removed the original") }
        do {
            _ = try approved.install(incoming)
            fatalError("Accepted a missing download")
        } catch {
            guard try Data(contentsOf: target) == before else { fatalError("Failed replacement damaged the original") }
        }
        try after.write(to: incoming)
        let updated = Data("Changed by its owner while the transfer was running".utf8)
        try updated.write(to: target, options: .atomic)
        do {
            _ = try approved.install(incoming)
            fatalError("Replaced a file that changed after permission")
        } catch {
            guard try Data(contentsOf: target) == updated else { fatalError("Concurrent edit was lost") }
        }
        var tag = URLResourceValues()
        tag.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Ichor",
                                    kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
        try incoming.setResourceValues(tag)
        guard let fresh = try Downloads.Replacement(confirmed: URL(fileURLWithPath: target.path)) else {
            fatalError("Updated file missing")
        }
        let installed = try fresh.install(incoming)
        guard installed.path == target.path, try Data(contentsOf: target) == after,
              try installed.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil,
              !FileManager.default.fileExists(atPath: incoming.path) else { fatalError("Replacement lost data or quarantine") }
    }

    @MainActor static func checkArtwork(in app: Bundle) async throws {
        guard let path = app.object(forInfoDictionaryKey: "ATSApplicationFontsPath") as? String,
              let url = app.resourceURL?.appending(path: path),
              let provider = CGDataProvider(url: url as CFURL),
              CGFont(provider)?.postScriptName as String? == "GrenzeGotisch-Regular"
        else { fatalError("Missing or incorrect Grenze Gotisch font in app bundle") }
        for name in ["Mark", "Pass", "field", "solar", "orbit"] {
            guard let image = app.image(forResource: name),
                  image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil
            else { fatalError("Cannot load bundled artwork \(name)") }
        }
        guard let video = app.url(forResource: "Pass", withExtension: "mp4") else { fatalError("Missing bundled Pass.mp4 animation") }
        let asset = AVURLAsset(url: video)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let size = try await tracks.first?.load(.naturalSize) ?? .zero
        precondition(duration.seconds > 1 && size.width > 0 && size.height > 0, "Invalid Pass.mp4 animation")
        guard let still = app.image(forResource: "Pass")?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { fatalError("Missing Pass.jpg") }
        let stillAspect = Double(still.width) / Double(still.height)
        let videoAspect = Double(size.width) / Double(size.height)
        precondition(abs(stillAspect - videoAspect) < 0.01, "Pass.mp4 aspect ratio \(videoAspect) does not match Pass.jpg \(stillAspect)")
        guard let name = app.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
              let icon = app.image(forResource: name)
        else { fatalError("Missing app icon") }
        let sizes = icon.representations.filter { $0.pixelsWide == $0.pixelsHigh }.map(\.pixelsWide)
        precondition(sizes.sorted() == [16, 32, 32, 64, 128, 256, 256, 512, 512, 1024])
        print("Bundled artwork, animation and all ten app icon sizes found")
    }

    @MainActor static func checkWeb(in browser: Browser, renderer: Renderer) async throws {
        let tab = browser.selected
        let file = tab.url
        browser.address = " www.chat.com "
        browser.submit()
        precondition(tab.url?.absoluteString == "https://www.chat.com" && tab.title == "www.chat.com")
        precondition(tab.web != nil && tab.frame == nil && !tab.canGoForward)
        await tab.render(width: 320, using: renderer)
        precondition(tab.web != nil && tab.frame == nil)
        tab.back()
        precondition(tab.url == file)

        browser.address = "https://example.org/"
        browser.submit()
        precondition(tab.url?.absoluteString == "https://example.org/")
        tab.back()
        browser.address = "example.org:8443/path?q=one%20two#top"
        browser.submit()
        precondition(tab.url?.absoluteString == "https://example.org:8443/path?q=one%20two#top")
        tab.back()

        let site = CommandLine.arguments[2]
        browser.address = site
        browser.submit()
        func waitFor(_ title: String, _ path: String) async throws {
            guard let web = tab.web else { throw Message("Expected a web page") }
            let deadline = ContinuousClock.now + .seconds(10)
            while web.loading || tab.title != title || tab.url?.path != path {
                if let failure = web.failure { throw Message(failure.message) }
                guard ContinuousClock.now < deadline else { throw Message("Timed out waiting for " + title) }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        tab.web?.start()
        try await waitFor("First", "/first")
        browser.open(file)
        tab.back()
        precondition(tab.canGoForward)
        guard let web = tab.web else { fatalError("Web history lost") }
        web.start()
        try await waitFor("First", "/first")
        guard let nextHref = web.extracted?.controls.first(where: { $0.tag == "a" && !$0.href.isEmpty })?.href,
              let nextURL = URL(string: nextHref) else { fatalError("Missing link on /first") }
        web.activateLink(nextURL)
        try await waitFor("Second", "/second")
        precondition(!tab.canGoForward)
        tab.back()
        try await waitFor("First", "/first")
        precondition(tab.canGoForward)
        tab.forward()
        try await waitFor("Second", "/second")
        tab.reload()
        try await waitFor("Second", "/second")

        guard let brokenHref = web.extracted?.controls.first(where: { $0.tag == "a" && !$0.href.isEmpty })?.href,
              let brokenURL = URL(string: brokenHref) else { fatalError("Missing link on /second") }
        web.activateLink(brokenURL)
        let deadline = ContinuousClock.now + .seconds(10)
        while web.failure == nil {
            guard ContinuousClock.now < deadline else { throw Message("Broken link did not fail") }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(tab.url?.path == "/broken")
        tab.back()
        try await waitFor("Second", "/second")

        browser.address = site + "first"
        browser.submit()
        try await waitFor("First", "/first")
        _ = web.back()
        try await waitFor("Second", "/second")
        precondition(tab.canGoForward)
        tab.visit(nil)
        tab.back()
        precondition(tab.url?.absoluteString == site + "second")
        tab.back()
        precondition(tab.url?.absoluteString == site + "first")
        tab.back()
        precondition(tab.url == file)
        print("Web addresses, redirects, links, reload and mixed history passed")
    }

    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let app = Bundle(url: url) else { fatalError("Missing desktop app") }
        ReaderPage.overrideBundleURL = url
        try await checkArtwork(in: app)
        let renderer = Renderer(executable: url.appending(path: "Contents/MacOS/Bloodletter"))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try checkDownloadReplacement(in: folder)
        let page = folder.appending(path: "first page.html")
        let second = folder.appending(path: "second.html")
        let broken = folder.appending(path: "broken.html")
        try Data("<p>Original</p>".utf8).write(to: page)
        try Data("<script>unsupported</script>".utf8).write(to: broken)

        let browser = Browser()
        let tab = browser.selected
        for address in ["file://remote.invalid/page.html", "https://", "ftp://example.org",
                        "javascript:alert(1)", "https://user@example.org", "relative/file.html",
                        "../file.html", "example.org:65536", "https://bad..host"] {
            browser.address = address
            browser.submit()
            precondition(browser.message != nil && tab.url == nil && !tab.canGoBack)
            browser.message = nil
        }
        browser.open(URL(string: "file://remote.invalid/file.html"))
        precondition(browser.message != nil && tab.url == nil && !tab.canGoBack)
        browser.message = nil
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
        precondition(active.frame?.width == 256)
        try Data("<p>Changed</p>".utf8).write(to: page)
        await active.render(width: 160, using: renderer)
        guard let resized = active.frame else { fatalError("No resized frame") }
        precondition(resized.width == 160)
        precondition(resized.page.bytes == Data("<p>Original</p>".utf8), "a resize must not read the file again")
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
        precondition(active.frame?.page.url == page && active.frame?.width == 200)
        try await checkWeb(in: browser, renderer: renderer)
        print("Desktop navigation, rendering, snapshots and error recovery passed")
    }
}
