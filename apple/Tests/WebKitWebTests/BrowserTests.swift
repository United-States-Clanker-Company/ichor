#if os(iOS)
import IchorCore
import Network
import WebKit
@testable import WebKitWeb
import XCTest

@MainActor final class BrowserTests: XCTestCase {
    private func makeHost(profile: Profile = Profile(name: "Tests"), isPrivate: Bool = false) -> Host {
        let folder = URL.temporaryDirectory.appending(component: profile.id.uuidString)
        if !isPrivate {
            addTeardownBlock {
                try? FileManager.default.removeItem(at: folder)
                try await WebKitContext.deleteWebsiteData(for: profile.id)
            }
        }
        return Host(profile: profile, folder: isPrivate ? nil : folder)
    }

    func testLiveDOMAndPassage() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/redirect"))
        defer { page.close() }
        try await host.wait { host.finished == 1 && page.title == "Index" }
        XCTAssertEqual(page.url, site.url("/article"))
        let capture = try await page.capture()
        XCTAssertFalse(capture.sensitive)
        XCTAssertTrue(capture.readable)
        XCTAssertEqual(capture.document.source, page.url.absoluteString)
        let text = capture.document.passages.map(\.text).joined(separator: "\n")
        XCTAssertTrue(text.contains("Rendered after load"))
        XCTAssertFalse(text.contains("PRIVATE"))
        XCTAssertFalse(text.contains("HIDDEN"))
        XCTAssertTrue(capture.document.blocksInOrder.flatMap { $0.spans ?? [] }.contains { $0.h == site.url("/next").absoluteString })

        await page.find("index keys", step: 0)
        XCTAssertEqual(page.finder, PageFindResult(count: 36, current: 1))
        await page.find("index keys", step: -1)
        XCTAssertEqual(page.finder?.current, 36)
        await page.endFind()
        XCTAssertNil(page.finder)
        page.scroll(to: 0)
        let missing = await page.reveal("The forgotten passage does not occur in this revision")
        XCTAssertFalse(missing)
        let before = page.scrollView.contentOffset.y
        let found = await page.reveal("A closing passage crosses inline boundaries")
        XCTAssertTrue(found)
        try await host.wait { page.scrollView.contentOffset.y > before }
        let highlighted = try await page.webView.evaluateJavaScript("CSS.highlights.has('ichor-passage')")
        XCTAssertEqual(highlighted as? Bool, true)
        _ = try await page.webView.evaluateJavaScript("""
            document.body.insertAdjacentHTML('beforeend', '<p>café   <em>blue</em><br>water x.y [*] (a+b)? $^</p>')
            """)
        await page.find("CAFE blue water x.y [*] (a+b)? $^")
        XCTAssertEqual(page.finder, PageFindResult(count: 1, current: 1))
        await page.find("x.y [*] (a+b)? $^")
        XCTAssertEqual(page.finder, PageFindResult(count: 1, current: 1))
        await page.endFind()

        let previous = page.visit
        _ = try await page.webView.evaluateJavaScript("history.pushState({}, '', '/new')")
        try await host.wait { page.url == site.url("/new") }
        XCTAssertNotEqual(page.visit, previous)
        XCTAssertTrue(page.supportsArticleCapture)
        let changed = try await page.capture()
        XCTAssertEqual(changed.document.source, site.url("/new").absoluteString)
        page.load(site.url("/login"))
        try await host.wait { !page.loading && page.title == "Login" }
        let login = try await page.capture()
        XCTAssertTrue(login.sensitive)
        XCTAssertFalse(login.document.passages.contains(where: { $0.text.contains("PRIVATE") }))
    }

    func testFindKeepsWholeSyllablesAndCombiningMarkOffsets() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/next"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Next" }
        _ = try await page.webView.evaluateJavaScript("""
            document.body.innerHTML = '<p>가 고 가</p><p>Cafe\u{301} <em>bleu</em> café bleu 😺</p>'
            """)
        // WebKit caches separate HighlightRegistry wrappers in each
        // script world. Read back from the one that owns the ranges.
        func marks(_ name: String) async throws -> [String] {
            let result = try await page.webView.callAsyncJavaScript("""
                return Array.from(CSS.highlights.get(name) || [], r => r.toString())
                """, arguments: ["name": name], in: nil, contentWorld: PageScript.world)
            return try XCTUnwrap(result as? [String])
        }
        await page.find("고")
        XCTAssertEqual(page.finder, PageFindResult(count: 1, current: 1))
        let found = await page.reveal("고")
        XCTAssertTrue(found)
        let marked = try await marks("ichor-passage")
        XCTAssertEqual(marked, ["고"])
        await page.find("CAFE BLEU")
        XCTAssertEqual(page.finder, PageFindResult(count: 2, current: 1))
        let matches = try await marks("ichor-find")
        XCTAssertEqual(matches, ["Cafe\u{301} bleu", "café bleu"])
        await page.find("😺")
        let emoji = try await marks("ichor-current")
        XCTAssertEqual(emoji, ["😺"])
        await page.find(" \t ")
        XCTAssertNil(page.finder)
        let current = try await marks("ichor-current")
        let all = try await marks("ichor-find")
        XCTAssertTrue(current.isEmpty)
        XCTAssertTrue(all.isEmpty)
    }

    func testOpenShadowArticleCaptureFindAndPassage() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/article"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Index" }
        _ = try await page.webView.evaluateJavaScript("""
            const reader = document.createElement('reading-view');
            reader.attachShadow({mode:'open'}).append(document.querySelector('article'));
            const closed = document.createElement('closed-view');
            closed.attachShadow({mode:'closed'}).innerHTML = '<p>PRIVATE</p>';
            document.body.replaceChildren(reader, closed)
            """)
        let capture = try await page.capture()
        let phrase = "A closing passage crosses inline boundaries"
        let text = capture.document.passages.map(\.text).joined(separator: "\n")
        XCTAssertTrue(text.contains(phrase))
        XCTAssertFalse(text.contains("PRIVATE"))
        await page.find("PRIVATE")
        XCTAssertEqual(page.finder?.count, 0)
        await page.find("index keys")
        XCTAssertEqual(page.finder, PageFindResult(count: 36, current: 1))
        await page.endFind()
        let found = await page.reveal(phrase)
        XCTAssertTrue(found)
        try await host.wait { page.scrollView.contentOffset.y > 100 }
        let visible = try await page.webView.evaluateJavaScript("""
            const root = reader.shadowRoot;
            const hit = [...CSS.highlights.get('ichor-passage')][0];
            const rect = hit.getBoundingClientRect();
            hit.startContainer.getRootNode() === root && rect.top >= 0 && rect.bottom <= innerHeight &&
              root.adoptedStyleSheets.some(sheet => [...sheet.cssRules].some(rule => rule.cssText.includes('ichor-passage')))
            """)
        XCTAssertEqual(visible as? Bool, true)
    }

    func testNavigationFormDownloadAndRestore() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/form"))
        try await host.wait { page.title == "Form" && !page.loading }
        _ = try await page.webView.evaluateJavaScript("document.forms[0].requestSubmit()")
        try await host.wait { page.title == "Next" && !page.loading }
        XCTAssertEqual(page.url, site.url("/next?search=ichor"))
        XCTAssertEqual(page.backURLs, [site.url("/form")])
        _ = try await page.webView.evaluateJavaScript("document.querySelector('a').click()")
        try await host.wait { host.file != nil || host.error != nil }
        XCTAssertNil(host.error)
        XCTAssertEqual(host.file, Data("body".utf8))
        XCTAssertEqual(page.url.path, "/next")
        // The download callback can precede WebKit's cancelled navigation callback.
        // Persisting that provisional state would repeat the download on launch.
        let state = try XCTUnwrap(host.stateAtDownload)
        XCTAssertEqual(WebKitPage.sessionURLs(state), [site.url("/form"), site.url("/next?search=ichor")])
        page.close()
        XCTAssertEqual(page.bytes, 0)

        let restored = host.open(page.url, state: state)
        defer { restored.close() }
        try await host.wait { restored.title == "Next" && !restored.loading }
        XCTAssertTrue(restored.supportsArticleCapture)
        XCTAssertEqual(host.downloads, 1)
        XCTAssertTrue(restored.back())
        try await host.wait { restored.url.path == "/form" && !restored.loading }
        XCTAssertTrue(restored.supportsArticleCapture)
        XCTAssertTrue(restored.forward())
        try await host.wait { restored.url.path == "/next" && !restored.loading }
        XCTAssertTrue(restored.supportsArticleCapture)
        let visit = restored.visit
        restored.load(site.url("/article"))
        restored.stopLoading()
        restored.load(site.url("/login"))
        try await host.wait { !restored.loading && restored.title == "Login" }
        XCTAssertNotEqual(restored.visit, visit)
        XCTAssertNil(restored.failure)

        let different = makeHost()
        let fresh = different.open(page.url, state: state)
        defer { fresh.close() }
        try await different.wait { fresh.title == "Next" && !fresh.loading }
        XCTAssertFalse(fresh.canGoBack)
    }

    func testNewWindowKeepsPOSTAndOpenerSeparate() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        host.allowsWindow = true
        let opener = host.open(site.url("/new-window"))
        defer { host.child?.close(); opener.close() }
        try await host.wait { !opener.loading && opener.title == "Window" }
        _ = try await opener.webView.evaluateJavaScript("document.forms[0].requestSubmit()")
        try await host.wait { host.child?.title == "Received" && host.child?.loading == false }
        let child = try XCTUnwrap(host.child)
        XCTAssertTrue(child.context === opener.context)
        XCTAssertNotIdentical(child.webView.configuration.userContentController, opener.webView.configuration.userContentController)
        XCTAssertEqual(child.url, site.url("/submitted"))
        XCTAssertEqual(opener.url, site.url("/new-window"))
        XCTAssertFalse(opener.canGoBack)
        XCTAssertNil(child.session, "A POST body must not be restored from an opaque session.")
        child.close()
        _ = try await opener.webView.evaluateJavaScript("""
            document.querySelector('input').focus();
            document.execCommand('insertText', false, 'changed')
            """)
        let reasons = await opener.protections()
        XCTAssertTrue(reasons.contains(.editing))
    }

    func testStopReplacementAndSameDocumentHistory() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/article"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Index" }
        _ = try await page.webView.evaluateJavaScript("history.pushState({}, '', '/section')")
        try await host.wait { page.url == site.url("/section") && !page.loading }
        XCTAssertTrue(page.back())
        try await host.wait { page.url == site.url("/article") && !page.loading }
        XCTAssertTrue(page.forward())
        try await host.wait { page.url == site.url("/section") && !page.loading }

        page.load(site.url("/slow"))
        let protections = await page.protections()
        XCTAssertTrue(protections.contains(.loading))
        page.stopLoading()
        XCTAssertFalse(page.loading)
        XCTAssertEqual(page.url, site.url("/section"))
        for _ in 0..<5 {
            page.load(site.url("/slow"))
            page.load(site.url("/redirect"))
            page.stopLoading()
        }
        page.load(site.url("/next"))
        try await host.wait { !page.loading && page.title == "Next" }
        let visit = page.visit
        // Let all delayed replies arrive before checking the committed document.
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(page.visit, visit)
        XCTAssertEqual(page.url, site.url("/next"))
        XCTAssertNil(page.failure)
        let title = try await page.webView.evaluateJavaScript("document.title")
        XCTAssertEqual(title as? String, "Next")
    }

    func testHostHistoryGesturesStayExclusiveAcrossNavigation() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = Host(profile: Profile(name: "Edge"), folder: nil, nativeHistoryGestures: false)
        let url = site.url("/article")
        let page = host.open(url)
        defer { page.close() }
        let view = page.webView
        XCTAssertFalse(view.allowsBackForwardNavigationGestures)
        try await host.wait { !page.loading && page.title == "Index" }
        page.load(site.url("/next"))
        try await host.wait { !page.loading && page.title == "Next" }
        XCTAssertFalse(view.allowsBackForwardNavigationGestures)
        XCTAssertTrue(page.back())
        try await host.wait { !page.loading && page.url == url }
        XCTAssertTrue(page.forward())
        try await host.wait { !page.loading && page.title == "Next" }
        page.forgetHistory(containing: [url])
        XCTAssertFalse(page.canGoBack)
        XCTAssertFalse(view.allowsBackForwardNavigationGestures)
    }

    func testForgetBlocksNativeAndScriptHistoryWithoutReloadingTheForm() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let first = site.url("/article"), forgotten = site.url("/login"), current = site.url("/form")
        let page = host.open(first)
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Index" }
        page.load(forgotten)
        try await host.wait { !page.loading && page.title == "Login" }
        page.load(current)
        try await host.wait { !page.loading && page.title == "Form" }
        let view = page.webView
        XCTAssertTrue(view.allowsBackForwardNavigationGestures)
        XCTAssertNotNil(page.session)
        _ = try await view.evaluateJavaScript("""
            document.querySelector('input').select()
            document.execCommand('insertText', false, 'unsent')
            """)
        let visit = page.visit
        page.forgetHistory(containing: [forgotten])
        XCTAssertFalse(page.usesNativeHistoryGestures)
        XCTAssertFalse(view.allowsBackForwardNavigationGestures)
        XCTAssertEqual(page.backURLs, [first])
        XCTAssertNil(page.session)
        XCTAssertEqual(page.bytes, 0)
        view.goBack()
        try await Task.sleep(for: .milliseconds(200))
        _ = try await view.evaluateJavaScript("history.back()")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(page.visit, visit)
        XCTAssertEqual(page.url, current)
        XCTAssertEqual(view.url, current)
        XCTAssertEqual(view.backForwardList.currentItem?.url, current)
        let value = try await view.evaluateJavaScript("document.querySelector('input').value")
        XCTAssertEqual(value as? String, "unsent")
        XCTAssertTrue(page.back())
        try await host.wait { !page.loading && page.url == first }
        XCTAssertEqual(page.forwardURLs, [current])
        XCTAssertNil(page.session)
        _ = try await view.evaluateJavaScript("history.forward()")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(page.url, first)
        XCTAssertTrue(page.forward())
        try await host.wait { !page.loading && page.url == current }
        XCTAssertEqual(host.commits.map(\.url), [first, forgotten, current, first, current])
        page.forgetHistory(containing: [first, current])
        XCTAssertFalse(page.canGoBack)
        XCTAssertFalse(page.back())
        XCTAssertEqual(page.url, current)
        page.load(site.url("/next"))
        try await host.wait { !page.loading && page.title == "Next" }
        XCTAssertFalse(page.canGoBack)
        XCTAssertNil(page.session)
    }

    func testForgetSameDocumentTraversal() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let first = site.url("/form"), forgotten = site.url("/secret"), current = site.url("/open")
        let page = host.open(first)
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Form" }
        let view = page.webView
        _ = try await view.evaluateJavaScript("history.pushState(1, '', '/secret')")
        try await host.wait { page.url == forgotten }
        _ = try await view.evaluateJavaScript("history.pushState(2, '', '/open')")
        try await host.wait { page.url == current }
        page.forgetHistory(containing: [forgotten])
        XCTAssertEqual(page.backURLs, [first])
        XCTAssertNil(page.session)
        let visit = page.visit
        _ = try await view.evaluateJavaScript("history.back()")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(page.url, current)
        XCTAssertEqual(view.url, current)
        XCTAssertEqual(page.visit, visit)
        let state = try await view.evaluateJavaScript("history.state")
        XCTAssertEqual(state as? Int, 2)
        XCTAssertTrue(page.back())
        try await host.wait { !page.loading && page.url == first }
        XCTAssertEqual(page.forwardURLs, [current])
        XCTAssertTrue(page.forward())
        try await host.wait { !page.loading && page.url == current }
        XCTAssertEqual(host.commits.map(\.url), [first, forgotten, current, first, current])
    }

    func testNavigationIdentitySpansRedirectCommitAndRestore() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/redirect"))
        let first = page.navigationID
        try await host.wait { !page.loading && page.title == "Index" }
        XCTAssertEqual(host.commits.last?.id, first)
        XCTAssertEqual(page.navigationID, first)
        page.reload()
        let reloaded = page.navigationID
        XCTAssertNotEqual(reloaded, first)
        try await host.wait { !page.loading && host.commits.count == 2 }
        XCTAssertEqual(host.commits.last?.id, reloaded)
        _ = try await page.webView.evaluateJavaScript("document.querySelector('a').click()")
        try await host.wait { !page.loading && page.title == "Next" }
        XCTAssertNotEqual(page.navigationID, reloaded)
        XCTAssertEqual(host.commits.last?.id, page.navigationID)
        let state = try XCTUnwrap(page.session)
        page.close()
        let restored = host.open(site.url("/next"), state: state)
        defer { restored.close() }
        let restore = restored.navigationID
        try await host.wait { !restored.loading && restored.title == "Next" }
        XCTAssertEqual(host.commits.last?.id, restore)
        XCTAssertEqual(restored.navigationID, restore)
    }

    func testStoppedFailedAndDownloadedLoadsKeepTheDisplayedVisit() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/article"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Index" && page.scrollView.contentSize.height > 1000 }
        let visit = page.visit, first = page.navigationID
        page.load(site.url("/slow"))
        XCTAssertNotEqual(page.navigationID, first)
        page.stopLoading()
        XCTAssertEqual(page.visit, visit)
        XCTAssertTrue(page.supportsArticleCapture)
        host.expectedFailure = site.url("/disconnect")
        page.load(site.url("/disconnect"))
        try await host.wait { page.failure != nil && !page.loading }
        XCTAssertEqual(page.url, site.url("/disconnect"))
        XCTAssertEqual(page.title, "")
        XCTAssertFalse(page.supportsArticleCapture)
        XCTAssertTrue(page.back())
        XCTAssertEqual(page.title, "Index")
        XCTAssertTrue(page.supportsArticleCapture)
        XCTAssertEqual(page.visit, visit)

        page.load(site.url("/download"))
        let transfer = page.navigationID
        try await host.wait { !page.loading && host.file != nil }
        XCTAssertEqual(host.dispositions.map(\.request), [transfer])
        XCTAssertEqual(host.dispositions.map(\.empty), [false])
        XCTAssertEqual(page.visit, visit)
        XCTAssertTrue(host.departures.isEmpty)
        let title = try await page.webView.evaluateJavaScript("scrollTo(0, 500); document.title")
        XCTAssertEqual(title as? String, "Index")
        try await host.wait { page.scrollView.contentOffset.y > 400 }
        let place = await page.position()
        page.load(site.url("/next"))
        try await host.wait { !page.loading && page.title == "Next" }
        XCTAssertNotEqual(page.visit, visit)
        XCTAssertEqual(host.departures.map(\.visit), [visit])
        XCTAssertEqual(try XCTUnwrap(host.departures.first?.fraction), place.fraction, accuracy: 0.01)
        XCTAssertEqual(host.commits.map(\.url), [site.url("/article"), site.url("/next")])
    }

    func testRedirectSourceParticipatesInLiveAndSavedForgetting() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let initial = site.url("/redirect"), final = site.url("/article"), next = site.url("/next")
        let page = host.open(initial)
        defer { page.close() }
        try await host.wait { !page.loading && page.url == final }
        XCTAssertEqual(page.historyURLs, [initial, final])
        page.load(next)
        try await host.wait { !page.loading && page.url == next }
        XCTAssertEqual(page.backURLs, [final])
        XCTAssertEqual(page.historyURLs, [initial, final, next])
        let state = try XCTUnwrap(page.session)
        XCTAssertEqual(Set(try XCTUnwrap(WebKitPage.sessionURLs(state))), [initial, final, next])
        var legacy = try XCTUnwrap(try PropertyListSerialization.propertyList(from: state, format: nil) as? [String: Any])
        legacy.removeValue(forKey: "redirectSources")
        let old = try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
        XCTAssertNil(WebKitPage.sessionURLs(old))

        page.forgetHistory(containing: [initial])
        XCTAssertNil(page.session)
        XCTAssertFalse(page.canGoBack)
        XCTAssertTrue(page.backURLs.isEmpty)
        XCTAssertFalse(page.usesNativeHistoryGestures)
        _ = try await page.webView.evaluateJavaScript("history.back()")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(page.url, next)
        XCTAssertEqual(page.webView.url, next)
        XCTAssertEqual(host.commits.map(\.url), [final, next])
    }

    func testForgettingRedirectKeepsDirectVisitToSameDestination() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let initial = site.url("/redirect"), article = site.url("/article")
        let form = site.url("/form"), next = site.url("/next")
        let page = host.open(article)
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Index" }
        for (request, destination) in [(form, form), (initial, article), (next, next)] {
            page.load(request)
            try await host.wait { !page.loading && page.url == destination }
        }
        XCTAssertEqual(page.backURLs, [article, form, article])
        page.forgetHistory(containing: [initial])
        XCTAssertEqual(page.backURLs, [article, form])
        _ = try await page.webView.evaluateJavaScript("history.back()")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(page.webView.url, next)
        for destination in [form, article] {
            XCTAssertTrue(page.back())
            try await host.wait { !page.loading && page.url == destination }
        }
        XCTAssertEqual(page.forwardURLs, [form, next])
        for destination in [form, next] {
            XCTAssertTrue(page.forward())
            try await host.wait { !page.loading && page.url == destination }
        }
        XCTAssertEqual(host.commits.map(\.url), [article, form, article, next, form, article, form, next])
        _ = try await page.webView.evaluateJavaScript("history.go(-3)")
        try await host.wait { !page.loading && page.url == article }
        XCTAssertFalse(page.canGoBack)
        XCTAssertEqual(page.forwardURLs, [form, next])
    }

    func testMainHTTPStatusFollowsRedirectsAndIgnoresFrames() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/maintenance-redirect"))
        defer { page.close() }
        XCTAssertNil(page.responseStatus)
        try await host.wait { page.title == "Maintenance" && !page.loading }
        XCTAssertEqual(page.url, site.url("/maintenance"))
        XCTAssertEqual(host.commits.last?.status, 503)
        XCTAssertEqual(page.responseStatus, 503)
        XCTAssertNil(page.failure)
        let body = try await page.webView.evaluateJavaScript("document.querySelector('p').innerText")
        XCTAssertEqual(body as? String, "This article is temporarily unavailable.")
        let frame = try await page.webView.evaluateJavaScript("document.querySelector('iframe').contentDocument.title")
        XCTAssertEqual(frame as? String, "Next")

        page.load(site.url("/with-error-frame#visible"))
        XCTAssertNil(page.responseStatus)
        try await host.wait { page.title == "Loaded" && !page.loading }
        let error = try await page.webView.evaluateJavaScript("document.querySelector('iframe').contentDocument.title")
        XCTAssertEqual(error as? String, "Maintenance")
        XCTAssertEqual(host.commits.last?.status, 200)
        XCTAssertEqual(page.responseStatus, 200)
        _ = try await page.webView.evaluateJavaScript("history.pushState({}, '', '/route')")
        try await host.wait { page.url == site.url("/route") }
        XCTAssertEqual(page.responseStatus, 200)
        XCTAssertEqual(host.commits.last?.status, 200)
        XCTAssertTrue(page.back())
        try await host.wait { page.url.path == "/with-error-frame" && !page.loading }
        XCTAssertEqual(page.responseStatus, 200)
    }

    func testMainHTTPStatusAfterStopFailureAndHistoryTraversal() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/maintenance"))
        defer { page.close() }
        try await host.wait { page.title == "Maintenance" && !page.loading }
        XCTAssertEqual(page.responseStatus, 503)
        page.load(site.url("/slow"))
        XCTAssertNil(page.responseStatus)
        page.stopLoading()
        XCTAssertEqual(page.url, site.url("/maintenance"))
        XCTAssertEqual(page.responseStatus, 503)

        host.expectedFailure = site.url("/disconnect")
        page.load(site.url("/disconnect"))
        try await host.wait { page.failure != nil && !page.loading }
        XCTAssertNil(page.responseStatus)
        XCTAssertTrue(page.back())
        XCTAssertEqual(page.responseStatus, 503)
        page.load(site.url("/redirect"))
        try await host.wait { page.title == "Index" && !page.loading }
        XCTAssertEqual(page.responseStatus, 200)
        XCTAssertTrue(page.back())
        try await host.wait { page.title == "Maintenance" && !page.loading }
        XCTAssertEqual(page.responseStatus, 503)
        XCTAssertTrue(page.forward())
        try await host.wait { page.title == "Index" && !page.loading }
        XCTAssertEqual(page.responseStatus, 200)
        page.close()
        XCTAssertNil(page.responseStatus)
    }

    func testCoveredPageCannotPromptOrOpenANewWindow() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/form"))
        defer { page.close(); host.child?.close() }
        try await host.wait { !page.loading && page.title == "Form" }
        page.isInteractive = false
        let denied = try await page.webView.evaluateJavaScript("""
            alert('Covered')
            !confirm('Covered') && prompt('Covered') === null && window.open('/next') === null
            """)
        XCTAssertEqual(denied as? Bool, true)
        XCTAssertFalse(page.dialogs.presenting)
        XCTAssertNil(host.child)
        host.allowsWindow = true
        page.isInteractive = true
        _ = try await page.webView.evaluateJavaScript("window.open('/next'); true")
        try await host.wait { host.child?.title == "Next" }
        page.close()
        XCTAssertFalse(page.isInteractive)
    }

    func testPrivateWindowUsesTheSameEphemeralStoreAndCloses() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost(isPrivate: true)
        host.allowsWindow = true
        let opener = host.open(site.url("/form"))
        defer { host.child?.close(); opener.close() }
        try await host.wait { !opener.loading && opener.title == "Form" }
        _ = try await opener.webView.evaluateJavaScript("""
            document.cookie = 'marker=ephemeral; path=/'
            window.open('/next')
            true
            """)
        try await host.wait { host.child?.title == "Next" && host.child?.loading == false }
        let window = try XCTUnwrap(host.child)
        XCTAssertFalse(window.webView.configuration.websiteDataStore.isPersistent)
        let cookie = try await window.webView.evaluateJavaScript("document.cookie")
        XCTAssertEqual(cookie as? String, "marker=ephemeral")
        XCTAssertNil(window.session)
        _ = try? await window.webView.evaluateJavaScript("window.close()")
        try await host.wait { host.child == nil }
        XCTAssertTrue(window.isClosed)
        XCTAssertFalse(opener.isClosed)
    }

    func testSessionMetadataAndPrivateFallback() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/article"))
        try await host.wait { page.title == "Index" && !page.loading }
        page.load(site.url("/next"))
        try await host.wait { page.title == "Next" && !page.loading }
        let data = try XCTUnwrap(page.session)
        XCTAssertEqual(WebKitPage.sessionURLs(data), [site.url("/article"), site.url("/next")])
        XCTAssertGreaterThan(page.bytes, 0)
        page.close()

        var session = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        session["urls"] = []
        let damaged = try PropertyListSerialization.data(fromPropertyList: session, format: .binary, options: 0)
        XCTAssertNil(WebKitPage.sessionURLs(damaged))
        XCTAssertNil(WebKitPage.sessionURLs(Data(repeating: 0, count: (5 << 20) + 1)))
        let fallback = host.open(site.url("/next"), state: damaged)
        defer { fallback.close() }
        try await host.wait { fallback.title == "Next" && !fallback.loading }
        XCTAssertFalse(fallback.canGoBack)
        let privateHost = makeHost(profile: host.context.profile, isPrivate: true)
        let separate = privateHost.open(site.url("/next"), state: data)
        defer { separate.close() }
        try await privateHost.wait { separate.title == "Next" && !separate.loading }
        XCTAssertNil(separate.session)
        XCTAssertEqual(separate.bytes, 0)
        XCTAssertFalse(separate.canGoBack)
    }

    func testRedirectedAttachmentStaysInsideTemporaryDirectory() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/attachment-link"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Attachment" }
        _ = try await page.webView.evaluateJavaScript("document.querySelector('a').click()")
        try await host.wait { host.downloadedFile != nil || host.error != nil }
        XCTAssertNil(host.error)
        XCTAssertEqual(host.file, Data("body".utf8))
        XCTAssertEqual(page.url, site.url("/attachment-link"))
        XCTAssertEqual(host.dispositions.map(\.empty), [false])
        let file = try XCTUnwrap(host.downloadedFile)
        let folder = file.deletingLastPathComponent()
        XCTAssertNotNil(UUID(uuidString: folder.lastPathComponent))
        let profile = URL.temporaryDirectory.appending(component: page.context.profile.id.uuidString, directoryHint: .isDirectory)
        let staging = profile.appending(component: "IncomingDownloads", directoryHint: .isDirectory)
        XCTAssertEqual(folder.deletingLastPathComponent().standardizedFileURL, staging.standardizedFileURL)
        XCTAssertEqual(try staging.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
        XCTAssertEqual(file.lastPathComponent, DownloadName.safe(file.lastPathComponent))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testExplicitInlinePDFDownloadUsesCurrentDocument() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/article"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Index" }
        XCTAssertTrue(page.supportsArticleCapture)
        XCTAssertFalse(page.canDownloadPDF)
        page.load(site.url("/paper"))
        XCTAssertFalse(page.supportsArticleCapture)
        XCTAssertFalse(page.canDownloadPDF)
        try await host.wait { !page.loading && page.url == site.url("/paper") }
        XCTAssertTrue(page.isPDF)
        XCTAssertFalse(page.supportsArticleCapture)
        XCTAssertTrue(page.canDownloadPDF)
        XCTAssertEqual(host.downloads, 0)
        let visit = page.visit
        page.downloadPDF()
        try await host.wait { host.file != nil || host.error != nil }
        XCTAssertNil(host.error)
        XCTAssertEqual(host.file, Fixture.pdf)
        XCTAssertEqual(host.downloadedFile?.pathExtension.lowercased(), "pdf")
        XCTAssertEqual(page.visit, visit)
        XCTAssertTrue(host.dispositions.isEmpty)
        XCTAssertTrue(page.back())
        try await host.wait { !page.loading && page.title == "Index" }
        XCTAssertTrue(page.supportsArticleCapture)
        XCTAssertFalse(page.isPDF)
        XCTAssertTrue(page.forward())
        try await host.wait { !page.loading && page.isPDF }
        XCTAssertFalse(page.supportsArticleCapture)
        XCTAssertEqual(host.downloads, 1)
    }

    func testPrivateAndPostedPDFsCannotBeReissued() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let address = site.url("/paper")
        let host = makeHost()
        let page = host.open(site.url("/form"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Form" }
        _ = try await page.webView.evaluateJavaScript("""
            const form = document.forms[0];
            form.method = 'post'; form.action = '/paper'; form.submit()
            """)
        try await host.wait { !page.loading && page.url == address }
        let other = makeHost(isPrivate: true)
        let privatePage = other.open(address)
        defer { privatePage.close() }
        try await other.wait { !privatePage.loading }
        for (owner, item) in [(host, page), (other, privatePage)] {
            XCTAssertTrue(item.isPDF)
            XCTAssertFalse(item.canDownloadPDF)
            item.downloadPDF()
            XCTAssertNotNil(owner.error)
            XCTAssertFalse(item.downloads.active)
            XCTAssertNil(owner.file)
            XCTAssertNil(item.session)
        }
    }

    func testChangedPDFResponseIsNotSavedAsAFile() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/expires"))
        defer { page.close() }
        try await host.wait { !page.loading && page.isPDF }
        page.downloadPDF()
        try await host.wait { host.file != nil || host.error != nil }
        XCTAssertNil(host.file)
        XCTAssertTrue(host.error?.contains("complete PDF") == true)
        XCTAssertEqual(host.downloads, 0)
        XCTAssertTrue(page.isPDF)
    }

    func testClosingPDFPageImmediatelyCancelsItsDownload() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/paper"))
        try await host.wait { !page.loading && page.isPDF }
        XCTAssertTrue(page.canDownloadPDF)
        page.downloadPDF()
        XCTAssertTrue(page.downloads.active)
        page.close()
        XCTAssertFalse(page.isPDF)
        XCTAssertFalse(page.downloads.active)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertNil(host.file)
        XCTAssertNil(host.error)
        XCTAssertEqual(host.downloads, 0)
    }

    func testDirectDownloadDispositionPrecedesTransferOrPrivateRefusal() async throws {
        let site = try await Fixture()
        defer { site.close() }
        for isPrivate in [false, true] {
            let host = makeHost(isPrivate: isPrivate)
            let page = host.open(site.url("/attachment-redirect"))
            defer { page.close() }
            let request = page.navigationID
            try await host.wait { host.file != nil || host.error != nil }
            XCTAssertEqual(host.dispositions.map(\.request), [request])
            XCTAssertEqual(host.dispositions.map(\.empty), [true])
            XCTAssertEqual(host.dispositionsAtCompletion, 1)
            XCTAssertTrue(host.commits.isEmpty)
            if isPrivate {
                XCTAssertTrue(host.error?.contains("private") == true)
                XCTAssertNil(host.file)
            } else {
                XCTAssertNil(host.error)
                XCTAssertEqual(host.file, Data("body".utf8))
            }
        }
    }

    func testSubframeCannotHandOffAnAttachment() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/with-file-frame"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Main document" }
        XCTAssertTrue(host.dispositions.isEmpty)
        XCTAssertNil(host.file)
        XCTAssertNil(host.error)
        XCTAssertEqual(page.responseStatus, 200)
    }

    func testUnsolicitedPartialDownloadIsNotPresentedAsComplete() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/partial-file"))
        defer { page.close() }
        try await host.wait { host.file != nil || host.error != nil }
        XCTAssertNil(host.file)
        XCTAssertNil(host.downloadedFile)
        XCTAssertTrue(host.error?.contains("only part") == true)
        XCTAssertEqual(host.dispositions.map(\.empty), [true])
        let protections = await page.protections()
        XCTAssertFalse(protections.contains(.downloading))
    }

    func testDownloadRedirectBoundaries() throws {
        let source = try XCTUnwrap(URL(string: "https://files.example:443/document"))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://files.example/again")))
        request.setValue("synthetic", forHTTPHeaderField: "Authorization")
        XCTAssertTrue(WebDownloads.canRedirect(from: source, to: request))
        request.url = URL(string: "https://files.example:8443/another-port")
        XCTAssertFalse(WebDownloads.canRedirect(from: source, to: request))
        request.url = URL(string: "https://cdn.example/asset")
        for header in ["Authorization", "Cookie", "Proxy-Authorization"] {
            request.setValue("synthetic", forHTTPHeaderField: header)
            XCTAssertFalse(WebDownloads.canRedirect(from: source, to: request))
            request.setValue(nil, forHTTPHeaderField: header)
        }
        XCTAssertTrue(WebDownloads.canRedirect(from: source, to: request))
        request.httpMethod = "POST"
        request.httpBody = Data("synthetic".utf8)
        XCTAssertFalse(WebDownloads.canRedirect(from: source, to: request))
        for value in ["http://files.example/a", "https://user@files.example/b", "file:///tmp/file"] {
            let unsafe = URLRequest(url: try XCTUnwrap(URL(string: value)))
            XCTAssertFalse(WebDownloads.canRedirect(from: source, to: unsafe))
        }
    }

    func testBlobAndCancellationDuringStreaming() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/next"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Next" }
        _ = try await page.webView.evaluateJavaScript("""
            const link = document.querySelector('a')
            link.download = 'notes.txt'
            link.href = URL.createObjectURL(new Blob(['example'], {type:'text/plain'}))
            link.click()
            """)
        try await host.wait { host.file != nil || host.error != nil }
        XCTAssertNil(host.error)
        XCTAssertEqual(host.file, Data("example".utf8))
        _ = try await page.webView.evaluateJavaScript("link.href = '/stream'; link.click()")
        try await host.wait { page.downloads.active }
        let reasons = await page.protections()
        XCTAssertTrue(reasons.contains(.downloading))
        page.close()
        XCTAssertFalse(page.downloads.active)
        try await Task.sleep(for: .milliseconds(850))
        XCTAssertEqual(host.downloads, 1)
        XCTAssertNil(host.error)
    }

    func testProfileAndPrivateWebsiteData() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let profile = Profile(name: "First")
        let regular = makeHost(profile: profile)
        let other = makeHost()
        let ephemeral = makeHost(profile: profile, isPrivate: true)
        let address = site.url("/next")
        let page = regular.open(address)
        defer { page.close() }
        try await regular.wait { page.title == "Next" && !page.loading }
        _ = try await page.webView.evaluateJavaScript("document.cookie='marker=one; path=/'; localStorage.marker='one'")
        for host in [other, ephemeral, regular] {
            let next = host.open(address)
            try await host.wait { next.title == "Next" && !next.loading }
            let data = try await next.webView.evaluateJavaScript("[document.cookie, localStorage.marker || '']")
            XCTAssertEqual(data as? [String], host === regular ? ["marker=one", "one"] : ["", ""])
            if host === ephemeral {
                XCTAssertNil(next.session)
                XCTAssertFalse(next.webView.configuration.websiteDataStore.isPersistent)
                _ = try await next.webView.evaluateJavaScript("document.cookie='private=one; path=/'; localStorage.marker='private'")
                _ = try await next.webView.evaluateJavaScript("document.querySelector('a').click()")
                try await host.wait { host.file != nil || host.error != nil }
                XCTAssertNil(host.file)
                XCTAssertNotNil(host.error)
            }
            next.close()
        }
        let secondPrivate = makeHost(profile: profile, isPrivate: true)
        let separate = secondPrivate.open(address)
        defer { separate.close() }
        try await secondPrivate.wait { separate.title == "Next" && !separate.loading }
        let privateData = try await separate.webView.evaluateJavaScript("[document.cookie, localStorage.marker || '']")
        XCTAssertEqual(privateData as? [String], ["", ""])
        await regular.context.clearWebsiteData()
        let cleared = regular.open(address)
        defer { cleared.close() }
        try await regular.wait { cleared.title == "Next" && !cleared.loading }
        let data = try await cleared.webView.evaluateJavaScript("[document.cookie, localStorage.marker || '']")
        XCTAssertEqual(data as? [String], ["", ""])
    }

    func testWebsiteDataDeletionAfterClosingLastView() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let profile = Profile(name: "Temporary")
        let host = makeHost(profile: profile)
        weak var released: WebKitPage?
        do {
            let page = host.open(site.url("/next"))
            released = page
            try await host.wait { page.title == "Next" && !page.loading }
            _ = try await page.webView.evaluateJavaScript("localStorage.marker='one'")
            page.close()
        }
        try await host.wait { released == nil }
        await host.context.clearWebsiteData()
        try await WebKitContext.deleteWebsiteData(for: profile.id)
        try await WebKitContext.deleteWebsiteData(for: profile.id)
        // Removed workspaces can still hold their context while deletion finishes.
        XCTAssertEqual(host.context.profile.id, profile.id)
        let identifiers = await WKWebsiteDataStore.allDataStoreIdentifiers
        XCTAssertFalse(identifiers.contains(profile.id))
    }

    func testFailedRequestKeepsLastCommittedPage() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/next"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Next" }
        page.load(site.url("/broken-file"))
        try await host.wait { host.error != nil && !page.loading }
        XCTAssertTrue(host.error?.contains("404") == true)
        XCTAssertNil(host.file)
        XCTAssertEqual(page.url, site.url("/next"))
        host.expectedFailure = site.url("/disconnect")
        page.load(site.url("/disconnect"))
        try await host.wait { page.failure != nil && !page.loading }
        XCTAssertEqual(page.failure?.url, site.url("/disconnect"))
        XCTAssertTrue(page.canGoBack)
        XCTAssertNil(page.session)
        XCTAssertTrue(page.back())
        XCTAssertNil(page.failure)
        XCTAssertEqual(page.url, site.url("/next"))
        let title = try await page.webView.evaluateJavaScript("document.title")
        XCTAssertEqual(title as? String, "Next")
    }

    func testReaderHandoffBeforeNavigationSetsBackPosition() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/article"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Index" && page.scrollView.contentSize.height > 1000 }
        let visit = page.visit
        page.view.isHidden = true
        page.scroll(to: 0.6)
        page.load(site.url("/next"))
        page.view.isHidden = false
        try await host.wait { !page.loading && page.title == "Next" }
        let departure = try XCTUnwrap(host.departures.first { $0.visit == visit })
        XCTAssertEqual(try XCTUnwrap(departure.fraction), 0.6, accuracy: 0.01)
        XCTAssertTrue(page.back())
        try await host.wait { !page.loading && page.title == "Index" && page.readingFraction > 0.5 }
        XCTAssertEqual(page.readingFraction, 0.6, accuracy: 0.02)
    }

    func testReaderPositionsBelongToSpecificHistoryItems() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let article = site.url("/article")
        let page = host.open(article)
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Index" }
        // Leave each Reader and follow a link in the same turn. A new
        // visit to the same address must not consume an older Back position.
        page.scroll(to: 0.6)
        page.load(site.url("/next"))
        try await host.wait { !page.loading && page.title == "Next" }
        page.load(article)
        try await host.wait { !page.loading && page.title == "Index" }
        let height = try await page.webView.evaluateJavaScript("document.scrollingElement.scrollHeight * visualViewport.scale")
        let rendered = try XCTUnwrap(height as? Double)
        try await host.wait { abs(page.scrollView.contentSize.height - rendered) <= 1 }
        XCTAssertNil(page.readingPosition)
        XCTAssertEqual(page.readingFraction, 0, accuracy: 0.01)
        page.scroll(to: 0.3)
        page.load(site.url("/form"))
        try await host.wait { !page.loading && page.title == "Form" }
        func backToArticle(at fraction: Double) async throws {
            XCTAssertTrue(page.back())
            try await host.wait {
                !page.loading && page.title == "Index" && page.readingPosition == nil &&
                    abs(page.readingFraction - fraction) < 0.01
            }
            XCTAssertEqual(page.url, article)
        }
        try await backToArticle(at: 0.3)
        XCTAssertTrue(page.back())
        try await host.wait { !page.loading && page.title == "Next" }
        try await backToArticle(at: 0.6)
    }

    func testAddressRewriteDuringLoadDropsOriginalReadingPosition() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let initial = site.url("/rewrite")
        let page = host.context.makePage(.address(initial))
        defer { page.close() }
        page.view.frame = CGRect(x: 0, y: 0, width: 390, height: 740)
        XCTAssertTrue(page.prepareScrollRestore(0.6, at: initial))
        page.start()
        try await host.wait { !page.loading && page.url == site.url("/next") }
        XCTAssertNil(page.readingPosition)
        XCTAssertEqual(page.lastPosition?.fraction, 0)
    }

    func testSavedArticlePositionBeforeFirstScrollableLayout() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/next"))
        defer { page.close() }
        try await host.wait { !page.loading && page.title == "Next" }
        let scroll = page.scrollView
        scroll.contentInset.bottom = 70
        page.scroll(to: 0.25)
        page.scroll(to: 1)
        _ = try await page.webView.evaluateJavaScript("document.body.style.height = '8000px'")
        try await host.wait { scroll.contentSize.height > 2000 && page.readingPosition == nil }
        XCTAssertEqual(page.readingFraction, 1, accuracy: 0.01)
        // A second request must also win if the first is already being applied.
        page.scroll(to: 0.25)
        page.scroll(to: 0.75)
        try await host.wait { page.readingPosition == nil }
        XCTAssertEqual(page.readingFraction, 0.75, accuracy: 0.01)
    }

    func testReadingPositionSurvivesSuspension() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let article = site.url("/article")
        let page = host.open(article)
        try await host.wait { !page.loading && page.title == "Index" && page.scrollView.contentSize.height > 1000 }
        _ = try await page.webView.evaluateJavaScript("window.scrollTo(0, 500)")
        try await host.wait { page.scrollView.contentOffset.y > 400 }
        let before = await page.position()
        XCTAssertGreaterThan(before.fraction, 0)
        let state = try XCTUnwrap(page.session)
        let profile = page.context.profile.id
        XCTAssertEqual(WebKitPage.sessionScroll(state, at: article, in: profile), before.fraction)
        XCTAssertNil(WebKitPage.sessionScroll(state, at: article, in: UUID()))
        XCTAssertNil(WebKitPage.sessionScroll(state, at: site.url("/next"), in: profile))
        XCTAssertNil(WebKitPage.sessionScroll(Data(), at: article, in: profile))
        page.close()
        let restored = host.open(article, state: state)
        defer { restored.close() }
        try await host.wait { restored.title == "Index" && !restored.loading && restored.scrollView.contentSize.height > 1000 }
        XCTAssertTrue(restored.supportsArticleCapture)
        let reopened = try await restored.capture()
        XCTAssertTrue(reopened.readable)
        let after = await restored.position()
        XCTAssertEqual(before.fraction, after.fraction, accuracy: 0.01)
        XCTAssertEqual(before.anchor, after.anchor)
        try await host.wait { restored.scrollView.contentOffset.y > 400 }
    }

    func testAddressOnlyRestorationAfterPostPreservesLivePosition() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let article = site.url("/article")
        let page = host.open(site.url("/new-window"))
        try await host.wait { !page.loading && page.title == "Window" }
        _ = try await page.webView.evaluateJavaScript("document.forms[0].target = '_self'; document.forms[0].submit()")
        try await host.wait { !page.loading && page.title == "Received" }
        page.load(article)
        try await host.wait { !page.loading && page.title == "Index" && page.scrollView.contentSize.height > 1000 }
        _ = try await page.webView.evaluateJavaScript("window.scrollTo(0, 500)")
        try await host.wait { page.scrollView.contentOffset.y > 400 }
        let place = await page.position()
        XCTAssertNil(page.session)
        page.close()

        let restored = host.context.makePage(.address(article))
        defer { restored.close() }
        restored.view.frame = CGRect(x: 0, y: 0, width: 390, height: 740)
        XCTAssertFalse(restored.prepareScrollRestore(.nan, at: article))
        XCTAssertFalse(restored.prepareScrollRestore(place.fraction, at: site.url("/form")))
        XCTAssertTrue(restored.prepareScrollRestore(place.fraction, at: article))
        restored.start()
        XCTAssertEqual(restored.lastPosition?.fraction, place.fraction)
        XCTAssertFalse(restored.prepareScrollRestore(0.1, at: article))
        try await host.wait { !restored.loading && restored.scrollView.contentOffset.y > 400 && restored.readingPosition == nil }
        let after = await restored.position()
        XCTAssertEqual(place.fraction, after.fraction, accuracy: 0.01)
        XCTAssertEqual(place.anchor, after.anchor)
        XCTAssertEqual(restored.backURLs, [])

        let redirect = site.url("/redirect")
        let changed = host.context.makePage(.address(redirect))
        defer { changed.close() }
        changed.view.frame = restored.view.frame
        XCTAssertTrue(changed.prepareScrollRestore(place.fraction, at: redirect))
        changed.start()
        try await host.wait { !changed.loading && changed.title == "Index" && changed.scrollView.contentSize.height > 1000 }
        XCTAssertNil(changed.readingPosition)
        XCTAssertEqual(changed.readingFraction, 0, accuracy: 0.01)
    }

    func testEditingProtectionAndClose() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        weak var released: WebKitPage?
        do {
            let page = host.open(site.url("/form"))
            released = page
            try await host.wait { !page.loading && page.title == "Form" }
            _ = try await page.webView.evaluateJavaScript("""
                document.querySelector('input').focus();
                document.execCommand('insertText', false, 'changed')
                """)
            let protected = await page.protections()
            XCTAssertTrue(protected.contains(.editing))
            XCTAssertNil(page.session)
            _ = try await page.webView.evaluateJavaScript("""
                document.body.append(document.createElement('form'))
                document.forms[1].reset()
                """)
            let unrelated = await page.protections()
            XCTAssertTrue(unrelated.contains(.editing))
            _ = try await page.webView.evaluateJavaScript("document.forms[0].reset()")
            let reset = await page.protections()
            XCTAssertFalse(reset.contains(.editing))

            let visit = page.visit
            page.close()
            page.close()
            page.load(site.url("/next"))
            XCTAssertNotEqual(visit, page.visit)
            XCTAssertNil(page.session)
            XCTAssertNil(page.webView.navigationDelegate)
            XCTAssertNil(page.webView.uiDelegate)
            XCTAssertEqual(page.url, site.url("/form"))
        }
        try await host.wait { released == nil }
    }

    func testCaptureLimitsAndCancellation() async throws {
        let site = try await Fixture()
        defer { site.close() }
        let host = makeHost()
        let page = host.open(site.url("/article"))
        defer { page.close() }
        try await host.wait { page.title == "Index" && !page.loading }
        let capture = Task { try await page.capture() }
        capture.cancel()
        do {
            _ = try await capture.value
            XCTFail("Returned a document from a cancelled capture")
        } catch is CancellationError {}

        _ = try await page.webView.evaluateJavaScript("document.body.textContent = 'x'.repeat(4194305); true")
        do {
            _ = try await page.capture()
            XCTFail("Crossed the HTML size limit")
        } catch let error as IchorCore.Message {
            XCTAssertTrue(error.localizedDescription.contains("too large"))
        }
        page.load(site.url("/form"))
        try await host.wait { page.title == "Form" && !page.loading }
        XCTAssertNil(page.failure)
    }
}

@MainActor private final class Host: WebKitHost {
    let context: WebKitContext
    var commits: [(url: URL, id: UUID, status: Int?)] = []
    var departures: [(visit: UUID, fraction: Double?)] = []
    var dispositions: [(request: UUID, empty: Bool)] = []
    var dispositionsAtCompletion = 0
    var finished = 0
    var file: Data?
    var downloadedFile: URL?
    var allowsWindow = false
    var child: WebKitPage?
    var stateAtDownload: Data?
    var downloads = 0
    var error: String?
    var expectedFailure: URL?

    init(profile: Profile, folder: URL?, nativeHistoryGestures: Bool = true) {
        context = WebKitContext(profile: profile, profileFolder: folder, nativeHistoryGestures: nativeHistoryGestures)
        context.host = self
    }

    func open(_ url: URL, state: Data? = nil) -> WebKitPage {
        let page = context.makePage(state.map { .session($0, url) } ?? .address(url))
        page.view.frame = CGRect(x: 0, y: 0, width: 390, height: 740)
        page.isInteractive = true
        page.start()
        return page
    }

    func wait(file: StaticString = #filePath, line: UInt = #line, _ test: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !test() {
            guard ContinuousClock.now < deadline else {
                XCTFail("WebKit did not finish the expected action.", file: file, line: line)
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func pageChanged(_ page: WebKitPage) {
        if let failure = page.failure, failure.url != expectedFailure { XCTFail(failure.message) }
    }
    func pageLeft(_ page: WebKitPage) { departures.append((page.visit, page.lastPosition?.fraction)) }
    func pageCommitted(_ page: WebKitPage) { commits.append((page.url, page.navigationID, page.responseStatus)) }
    func pageBecameDownload(_ page: WebKitPage, empty: Bool) { dispositions.append((page.navigationID, empty)) }
    func pageFinished(_ page: WebKitPage) { finished += 1 }
    func pageLostProcess(_ page: WebKitPage) { XCTFail("Web process terminated") }
    func openWindow(from page: WebKitPage) -> WebKitPage? {
        guard allowsWindow, child == nil else { XCTFail("Unexpected popup"); return nil }
        child = context.makePage(.blank)
        return child
    }
    func pageWantsToClose(_ page: WebKitPage) {
        XCTAssertTrue(page === child)
        page.close()
        child = nil
    }
    func page(_ page: WebKitPage, scrolledTo y: CGFloat) {}
    func page(_ page: WebKitPage, downloaded file: URL) {
        dispositionsAtCompletion = dispositions.count
        downloads += 1
        stateAtDownload = page.session
        downloadedFile = file
        self.file = try? Data(contentsOf: file)
        try? FileManager.default.removeItem(at: file)
    }
    func page(_ page: WebKitPage, downloadFailed message: String) {
        dispositionsAtCompletion = dispositions.count
        error = message
    }
}

/// A real HTTP origin, scoped to loopback and the lifetime of one test.
private struct Fixture {
    static let pdf: Data = {
        let data = NSMutableData()
        var frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        let consumer = CGDataConsumer(data: data)!
        let context = CGContext(consumer: consumer, mediaBox: &frame, nil)!
        context.beginPDFPage(nil)
        context.fill(frame.insetBy(dx: 20, dy: 20))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }()

    let listener: NWListener
    let port: UInt16

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "ichor.tests.web")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Self.serve(connection, received: Data())
        }
        listener.start(queue: queue)
        let deadline = ContinuousClock.now + .seconds(5)
        while (listener.port?.rawValue ?? 0) == 0 {
            guard ContinuousClock.now < deadline else {
                listener.cancel()
                throw Message("Could not start the loopback site.")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        port = try XCTUnwrap(listener.port?.rawValue)
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
    func close() { listener.cancel() }

    static func serve(_ connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, done, error in
            guard let data, error == nil else { return connection.cancel() }
            let request = received + data
            guard let delimiter = request.range(of: Data("\r\n\r\n".utf8)) else {
                guard !done, request.count < 16384 else { return connection.cancel() }
                return serve(connection, received: request)
            }
            let headerLines = String(decoding: request[..<delimiter.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let length = headerLines.first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
            let payload = request[delimiter.upperBound...]
            guard payload.count >= length else {
                guard !done, length <= 16384 else { return connection.cancel() }
                return serve(connection, received: request)
            }
            let path = headerLines.first?.split(separator: " ").dropFirst().first
            let body: String
            var status = "200 OK", headers = "Content-Type: text/html; charset=utf-8"
            switch path {
            case "/redirect":
                status = "302 Found"
                headers = "Location: /article"
                body = ""
            case "/maintenance-redirect":
                status = "302 Found"
                headers = "Location: /maintenance"
                body = ""
            case "/maintenance":
                status = "503 Service Unavailable"
                body = "<title>Maintenance</title><p>This article is temporarily unavailable.</p><iframe src='/next'></iframe>"
            case "/with-error-frame":
                body = "<title>Loaded</title><iframe src='/maintenance'></iframe>"
            case "/with-file-frame":
                body = "<title>Main document</title><iframe src='/download'></iframe>"
            case "/rewrite":
                body = "<title>Next</title><script>history.replaceState(null, '', '/next')</script>"
            case "/article":
                body = """
                <meta name=viewport content="width=device-width"><title>Index</title>
                <article><h1>Retrieval</h1><p hidden>HIDDEN</p><p contenteditable>PRIVATE</p>
                <textarea>PRIVATE</textarea><a href="/next">Continue</a>
                \(String(repeating: "<p>Sort index keys by value to make a range scan efficient over consecutive rows.</p>", count: 36))
                <p>A closing passage crosses <em>inline</em> boundaries</p>
                <script>document.write('<p>Rendered after load</p>')</script></article>
                """
            case "/login": body = "<title>Login</title><input type=password value=PRIVATE><p>Sign in</p>"
            case "/form": body = "<title>Form</title><form action='/next'><input name=search value=ichor></form>"
            case "/new-window":
                body = "<title>Window</title><form method='post' target='_blank' action='/submitted'><input name=q value=ichor></form>"
            case "/submitted":
                let valid = headerLines.first?.hasPrefix("POST ") == true && String(decoding: payload, as: UTF8.self) == "q=ichor"
                body = valid ? "<title>Received</title>" : "<title>Lost submission</title>"
            case "/slow": body = "<title>Stale</title>"
            case "/paper", "/expires":
                if path == "/expires", headerLines.contains(where: { $0.lowercased() == "accept: application/pdf" }) {
                    body = "<title>Sign in again</title>"
                    break
                }
                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/pdf\r\nContent-Disposition: inline; filename=paper.pdf\r\nCache-Control: no-store\r\nContent-Length: \(pdf.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + pdf, completion: .contentProcessed { _ in connection.cancel() })
                return
            case "/stream":
                let start = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\nConnection: close\r\n\r\nb"
                connection.send(content: Data(start.utf8), completion: .contentProcessed { _ in
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(650)) {
                        connection.send(content: Data("ody".utf8), completion: .contentProcessed { _ in connection.cancel() })
                    }
                })
                return
            case "/attachment-link":
                body = "<title>Attachment</title><a download href='/attachment-redirect'>Save</a>"
            case "/attachment-redirect":
                status = "302 Found"
                headers = "Location: /attachment"
                body = ""
            case "/attachment":
                headers = "Content-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"../../folder:name.txt\""
                body = "body"
            case "/disconnect": return connection.cancel()
            case "/partial-file":
                status = "206 Partial Content"
                headers = "Content-Type: application/octet-stream\r\nContent-Range: bytes 0-3/16\r\nContent-Disposition: attachment; filename=test.txt"
                body = "part"
            case "/download", "/broken-file":
                if path == "/broken-file" { status = "404 Not Found" }
                headers = "Content-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=test.txt"
                body = "body"
            default: body = "<title>Next</title><a href='/download'>Save</a>"
            }
            let response = "HTTP/1.1 \(status)\r\n\(headers)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            let delay: DispatchTimeInterval = .milliseconds(path == "/slow" ? 350 : 0)
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}
#endif
