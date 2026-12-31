import UIKit
import XCTest

extension XCUIApplication {
    /// An orientation notification can arrive while the window and Metal
    /// surface are still presenting the intermediate rotation transform.
    @MainActor func rotate(to orientation: UIDeviceOrientation, watching content: XCUIElement,
                           file: StaticString = #filePath, line: UInt = #line) {
        let window = windows.firstMatch
        XCUIDevice.shared.orientation = orientation
        let deadline = Date.now.addingTimeInterval(6)
        while Date.now < deadline {
            let bounds = window.frame
            if (bounds.width > bounds.height) == orientation.isLandscape, content.exists {
                let viewport = content.frame
                RunLoop.current.run(until: .now.addingTimeInterval(0.2))
                if window.frame == bounds && content.exists && content.frame == viewport { return }
            } else {
                RunLoop.current.run(until: .now.addingTimeInterval(0.1))
            }
        }
        XCTFail("Window failed to settle after rotation: \(window.frame)", file: file, line: line)
    }
}

// Install each scenario in a fresh simulator sandbox. Tests use the ordinary
// application interface and a loopback HTTP fixture.
@MainActor final class BrowserTests: XCTestCase {
    private let app = XCUIApplication()
    private var site = ""

    override func setUp() async throws {
        continueAfterFailure = false
        guard let url = ProcessInfo.processInfo.environment["ICHOR_ORIGIN"], let parts = URLComponents(string: url),
              parts.scheme == "http", parts.host == "127.0.0.1", parts.port != nil else {
            throw XCTSkip("Use tools/check-ios.sh to supply the disposable library and loopback fixture.")
        }
        site = url
        XCUIDevice.shared.orientation = .portrait
        if name.contains("testProcessLaunch") { return }
        if name.contains("testPerformance") || name.contains("testLargeCollection") ||
            name.contains("testToolbarMotion") || name.contains("testArtworkLifecycle") {
            app.launchEnvironment["ICHOR_MEASURE"] = "1"
            if name.contains("testPerformance"), ProcessInfo.processInfo.environment["ICHOR_CAPTURE"] == "1" {
                app.launchEnvironment["MTL_CAPTURE_ENABLED"] = "1"
                app.launchEnvironment["ICHOR_CAPTURE"] = "1"
            }
        }
        if !name.contains("testPerformance") && !name.contains("testToolbarMotion") {
            app.launchEnvironment["METAL_DEVICE_WRAPPER_TYPE"] = "1"
            app.launchEnvironment["MTL_DEBUG_LAYER"] = "1"
        }
        app.launch()
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func label(_ part: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", part)).firstMatch
    }

    private func prefixed(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", id)).firstMatch
    }

    @discardableResult private func visible(_ element: XCUIElement, timeout: Double = 10, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(element.exists || element.waitForExistence(timeout: timeout), String(app.debugDescription.prefix(10_000)), file: file, line: line)
        return element
    }

    @discardableResult private func appears(_ id: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        visible(element(id), file: file, line: line)
    }

    private func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = appears(id, file: file, line: line)
        if !button.isHittable, element("panel.list").exists { element("panel.list").swipeUp() }
        XCTAssertTrue(button.isHittable || button.wait(for: \.isHittable, toEqual: true, timeout: 4),
                      "\(id) is inaccessible\n\(app.debugDescription)", file: file, line: line)
        button.tap()
        if id == "address.cancel" {
            XCTAssertTrue(button.waitForNonExistence(timeout: 3), "Search did not close", file: file, line: line)
        }
    }

    private func capture(_ title: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = title
        image.lifetime = .keepAlways
        add(image)
    }

    private func type(_ text: String, into id: String = "address.input") {
        let field = appears(id)
        field.typeText(text)
        XCTAssertEqual(field.value as? String, text)
    }

    private func waitForKeyboard(above input: String = "address.input") {
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        let screen = app.frame
        let deadline = Date.now.addingTimeInterval(5)
        while Date.now < deadline {
            let frame = keyboard.frame
            if frame.height > 100 && frame.maxY <= screen.maxY + 1 && element(input).frame.maxY <= frame.minY {
                RunLoop.current.run(until: .now.addingTimeInterval(0.25))
                if keyboard.frame == frame { return }
            }
            RunLoop.current.run(until: .now.addingTimeInterval(0.1))
        }
        XCTFail("Unsettled keyboard \(keyboard.frame) in \(screen) under \(element(input).frame)")
    }

    private func enter(_ path: String, start: Bool = true) {
        tap(start ? "start.entry" : "toolbar.address")
        type(site + path)
        tap("search.submit")
    }

    private func openWithKeyboard(_ path: String) {
        appears("start.entry")
        app.typeKey("l", modifierFlags: .command)
        type(site + path)
        element("address.input").typeText("\n")
    }

    private func closeWithKeyboard() {
        // A modifier alone doesn't attach XCTest's temporary hardware keyboard.
        // F13 is unbound in Ichor and the fixtures. It connects the keyboard
        // before SpringBoard routes the single Command-W.
        let tabs = appears("toolbar.tabs")
        let count = tabs.value as? String
        XCTAssertNotNil(count)
        app.typeKey(.F13, modifierFlags: [])
        XCTAssertEqual(tabs.value as? String, count)
        app.typeKey("w", modifierFlags: .command)
    }

    private func openTabs() {
        if !element("workspace.switch").exists { tap("toolbar.tabs") }
        appears("tabs.new")
    }

    private func newAddress() {
        openTabs()
        tap("tabs.new")
        appears("address.input")
    }

    private func dismissTabs() {
        if element("panel.done").exists { tap("panel.done") }
    }

    private var live: XCUIElement {
        #if EXPERIMENTAL
        element("document")
        #else
        app.webViews.firstMatch
        #endif
    }

    func testStartAndBrowsing() {
        appears("start.entry")
        XCTAssertTrue(app.buttons["After the Last Train"].exists)
        XCTAssertTrue(app.buttons["Solar Silence"].exists)
        XCTAssertTrue(app.buttons["Blue Orbit"].exists)
        capture("start")
        let opening = XCUIScreen.main.screenshot().pngRepresentation
        RunLoop.current.run(until: .now.addingTimeInterval(0.8))
        XCTAssertNotEqual(opening, XCUIScreen.main.screenshot().pngRepresentation)
        capture("etching")
        tap("start.entry")
        appears("address.input")
        waitForKeyboard()
        capture("keyboard")
        type(site + "/redirect")
        capture("address")
        tap("search.submit")
        visible(live)
        visible(label("Under the index"))
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        RunLoop.current.run(until: .now.addingTimeInterval(0.25))
        capture("live")
        live.swipeUp()
        XCTAssertTrue(element("toolbar.tabs").waitForNonExistence(timeout: 4))
        XCTAssertTrue(appears("toolbar.address").isHittable)
        capture("contracted")
        tap("toolbar.address")
        appears("toolbar.reader")
        capture("expanded")
        tap("toolbar.reader")
        appears("document")
        visible(label("Reader settings"))
        capture("reader")
        tap("toolbar.reader")
        tap("reader.increase")
        visible(label("Text size"))
        XCTAssertEqual(label("Text size").value as? String, "110%")
        capture("reader-size")
        tap("panel.done")
        capture("larger-text")
        tap("toolbar.actions")
        tap("page.find")
        type("cinnamon", into: "find.input")
        visible(app.staticTexts["1/1"])
        // XCTest briefly attaches a hardware keyboard for typeText. The
        // selected line must still be visible when the software keys return.
        waitForKeyboard(above: "find.input")
        let result = visible(label("The clustered cinnamon llama"))
        XCTAssertGreaterThanOrEqual(result.frame.minY, appears("document").frame.minY - 1)
        XCTAssertLessThan(result.frame.minY + 30, appears("find.done").frame.minY)
        XCTAssertTrue(result.isHittable)
        capture("find")
        tap("find.done")
        tap("toolbar.back")
        visible(label("Show Reader"))
        tap("toolbar.back")
        appears("start.entry")
        visible(label("Under the index"))
        capture("recent")
        tap("start.entry")
        waitForKeyboard()
        for letter in "under" { app.keyboards.keys[String(letter)].firstMatch.tap() }
        XCTAssertEqual(appears("address.input").value as? String, "under")
        visible(label("Under the index"))
        capture("suggestions")
        tap("address.cancel")
        tap("start.entry")
        type("clustered cinnamon")
        let passage = visible(prefixed("recall.passage."))
        XCTAssertTrue(passage.label.localizedCaseInsensitiveContains("cinnamon"))
        capture("recall")
        passage.tap()
        visible(live)
        visible(label("clustered cinnamon llama"))
        RunLoop.current.run(until: .now.addingTimeInterval(0.5))
        capture("passage")
    }

    func testRecentlyRead() {
        enter("/read?utm_campaign=local")
        visible(label("At first glance"))
        newAddress()
        type(site + "/index")
        tap("search.submit")
        visible(label("Storage engines"))
        newAddress()
        type(site + "/article")
        tap("search.submit")
        visible(label("How storage engines find rows"))
        newAddress()
        tap("address.cancel")
        for (index, title) in ["How storage engines find rows", "The archive", "Under the index"].enumerated() {
            let row = visible(app.buttons.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@",
                                                               "start.row.\(index)", title)).firstMatch)
            XCTAssertTrue(row.isHittable)
            XCTAssertTrue(row.label.contains("127.0.0.1"))
        }
        capture("recently-read")
        tap("start.row.2")
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        tap("toolbar.address")
        XCTAssertEqual(appears("address.input").value as? String, site + "/read?utm_campaign=local")
    }

    func testArtworkLifecycle() {
        func pause(_ interval: TimeInterval) { RunLoop.current.run(until: .now.addingTimeInterval(interval)) }
        func background() {
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
            pause(1.2)
        }

        enter("/read")
        visible(label("At first glance"))
        for cycle in 0..<3 {
            tap("toolbar.back")
            XCTAssertTrue(appears("start.entry").isHittable)
            let recent = visible(app.buttons.matching(NSPredicate(format: "identifier == 'start.row.0' AND label CONTAINS 'Under the index'")).firstMatch)
            XCTAssertTrue(recent.isHittable)
            // Cover a full 9.05-second loop with warmup and playback after the seam.
            pause(cycle == 0 ? 11.5 : 0.7)
            if cycle == 1 {
                background()
                app.activate()
                XCTAssertTrue(app.wait(for: .runningForeground, timeout: 6))
                // The scene is foreground before SpringBoard finishes its transition.
                let entry = appears("start.entry")
                let ready = expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: entry)
                wait(for: [ready], timeout: 6)
                XCTAssertTrue(entry.isHittable)
                pause(0.7)
                capture("artwork-after-background")
            }
            app.typeKey("]", modifierFlags: .command)
            XCTAssertTrue(visible(label("At first glance")).isHittable)
            pause(2)
        }
        background()
    }

    func testRotatingSearch() {
        tap("start.entry")
        waitForKeyboard()
        let input = appears("address.input")
        type("that database article last Tuesday")
        app.rotate(to: .landscapeLeft, watching: input)
        waitForKeyboard()
        XCTAssertEqual(input.value as? String, "that database article last Tuesday")
        let submit = appears("search.submit")
        XCTAssertTrue(submit.label.hasPrefix("Search "))
        XCTAssertTrue(submit.isHittable)
        XCTAssertLessThanOrEqual(submit.frame.maxY, input.frame.minY)
        XCTAssertTrue(appears("address.cancel").isHittable)
        capture("landscape-search")
        tap("address.cancel")
        XCTAssertTrue(appears("start.entry").isHittable)
        capture("landscape-start")
        tap("start.entry")
        waitForKeyboard()
        type(site + "/index")
        app.rotate(to: .portrait, watching: input)
        waitForKeyboard()
        XCTAssertEqual(input.value as? String, site + "/index")
        tap("search.submit")
        XCTAssertTrue(visible(label("Download notes")).isHittable)
    }

    func testAddressWithOpenTab() {
        enter("/index")
        visible(label("Download notes"))
        newAddress()
        waitForKeyboard()
        for letter in "archive" { app.keyboards.keys[String(letter)].firstMatch.tap() }
        XCTAssertEqual(appears("address.input").value as? String, "archive")
        waitForKeyboard()
        let submit = appears("search.submit")
        let target = submit.frame
        let tab = visible(prefixed("search.tab."))
        XCTAssertTrue(tab.label.contains("The archive"))
        let history = appears("history.page")
        XCTAssertTrue(history.label.contains("The archive"))
        XCTAssertTrue(submit.label.hasPrefix("Search "))
        XCTAssertTrue(submit.isHittable)
        XCTAssertEqual(submit.frame, target)
        XCTAssertLessThanOrEqual(submit.frame.maxY, tab.frame.minY)
        capture("title-with-history")
        let visibleHistory = history.frame.intersection(appears("search.results").frame)
        XCTAssertGreaterThanOrEqual(visibleHistory.height, 44)
        XCTAssertEqual(visibleHistory.height, history.frame.height, accuracy: 1)
        XCTAssertTrue(history.isHittable)
        history.tap()
        XCTAssertTrue(visible(label("Download notes")).isHittable)
        XCTAssertEqual(appears("toolbar.tabs").value as? String, "2")
        appears("toolbar.address").swipeLeft()
        tap("start.entry")
        waitForKeyboard()
        type(site + "/index")
        let passage = visible(prefixed("recall.passage."))
        XCTAssertTrue(passage.label.contains("Under the index"))
        XCTAssertTrue(submit.label.hasPrefix("Open address"))
        XCTAssertTrue(submit.isHittable)
        XCTAssertEqual(submit.frame, target)
        let openTab = visible(prefixed("search.tab."))
        XCTAssertLessThanOrEqual(submit.frame.maxY, openTab.frame.minY)
        capture("address-with-matches")
        XCTAssertLessThan(passage.frame.height, 2 * openTab.frame.height,
                          "A single-line passage reserved space for another full tab row")
        let fragment = "#" + String(repeating: "multi-column-indexes-and-key-order-", count: 3)
        appears("address.input").typeText(fragment)
        XCTAssertTrue(submit.label.hasSuffix(fragment))
        XCTAssertGreaterThan(submit.frame.height, target.height)
        XCTAssertTrue(submit.isHittable)
        capture("wrapped-address")
        tap("address.cancel")
        tap("start.entry")
        waitForKeyboard()
        type(site + "/read")
        XCTAssertEqual(submit.frame, target)
        XCTAssertTrue(submit.label.contains(site + "/read"))
        // Press the same place while local matches and the explicit action
        // compete for the recycled cells. Only the requested page may load.
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: target.midX, dy: target.midY)).press(forDuration: 0.16)
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        XCTAssertEqual(appears("toolbar.tabs").value as? String, "2")
    }

    func testAdaptiveWindow() {
        enter("/read")
        let passage = visible(label("At first glance"))
        let sidebar = element("workspace.switch")
        let window = app.windows.firstMatch
        let control = CGVector(dx: 42, dy: 32)
        func zoom() {
            window.coordinate(withNormalizedOffset: .zero).withOffset(control).tap()
            let controls = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let button = controls.buttons["Zoom"]
            XCTAssertTrue(button.waitForExistence(timeout: 3))
            button.tap()
            XCTAssertTrue(visible(sidebar).isHittable)
        }
        if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .pad, window.frame.width < 780 {
            zoom()
        }
        let width = window.frame.width
        let content = live.frame
        if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertTrue(sidebar.isHittable)
            func dragCorner(to point: CGPoint) {
                let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
                    .withOffset(CGVector(dx: -6, dy: -6))
                let target = window.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: point.x - window.frame.minX, dy: point.y - window.frame.minY))
                corner.press(forDuration: 0.12, thenDragTo: target)
            }
            let original = window.frame
            dragCorner(to: CGPoint(x: original.maxX * 0.55, y: original.maxY * 0.7))
            XCTAssertTrue(sidebar.waitForNonExistence(timeout: 5))
            capture("window-narrow")
            XCTAssertLessThan(window.frame.width, width)
            XCTAssertGreaterThan(live.frame.minY, window.frame.minY + control.dy)
            XCTAssertEqual(live.frame.minX, window.frame.minX, accuracy: 2)
            XCTAssertEqual(live.frame.width, window.frame.width, accuracy: 2)
            XCTAssertTrue(appears("toolbar.tabs").isHittable)
            XCTAssertTrue(passage.isHittable)
            tap("toolbar.tabs")
            appears("tabs.list")
            dismissTabs()
            zoom()
        } else {
            app.rotate(to: .landscapeLeft, watching: live)
            XCTAssertGreaterThan(visible(live).frame.width, content.width)
            if UIDevice.current.userInterfaceIdiom == .phone {
                XCTAssertFalse(sidebar.exists)
                XCTAssertTrue(appears("toolbar.tabs").isHittable)
                XCTAssertGreaterThan(live.frame.width, window.frame.width * 0.8)
            }
            XCTAssertTrue(appears("toolbar.address").isHittable)
            XCTAssertTrue(passage.isHittable)
            capture("window-landscape")
            app.rotate(to: .portrait, watching: live)
        }
        XCTAssertEqual(visible(live).frame.width, content.width, accuracy: 2)
        XCTAssertTrue(passage.isHittable)
        capture("window-restored")
        tap("toolbar.reader")
        visible(label("Reader settings"))
        XCTAssertTrue(visible(label("At first glance")).isHittable)
    }

    func testReturnFromReader() {
        enter("/read")
        visible(label("At first glance"))
        tap("toolbar.reader")
        appears("document")
        visible(label("Reader settings"))
        tap("toolbar.back")
        visible(label("Show Reader"))
        capture("return-to-live")
        #if !EXPERIMENTAL
        XCTAssertTrue(element("document").waitForNonExistence(timeout: 3))
        #endif
        visible(app.links["Archive"]).tap()
        visible(label("Download notes"))
    }

    private func swipeFromPageEdge(_ surface: XCUIElement, back: Bool) {
        let start = surface.coordinate(withNormalizedOffset: CGVector(dx: back ? 0 : 1, dy: 0.45))
            .withOffset(CGVector(dx: back ? 2 : -2, dy: 0))
        let end = surface.coordinate(withNormalizedOffset: CGVector(dx: back ? 0.68 : 0.32, dy: 0.45))
        start.press(forDuration: 0.08, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.1)
    }

    func testLiveEdgeNavigation() {
        enter("/index")
        visible(label("Download notes"))
        visible(app.links["Under the index"]).tap()
        visible(label("At first glance"))
        let left = live.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.45))
            .withOffset(CGVector(dx: 2, dy: 0))
        left.press(forDuration: 0.08, thenDragTo: left.withOffset(CGVector(dx: 44, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.25)
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        swipeFromPageEdge(live, back: true)
        XCTAssertTrue(visible(label("Download notes")).isHittable)
        swipeFromPageEdge(live, back: false)
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        app.rotate(to: .landscapeLeft, watching: live)
        swipeFromPageEdge(live, back: true)
        XCTAssertTrue(visible(app.links["Under the index"]).isHittable)
        swipeFromPageEdge(live, back: false)
        XCTAssertTrue(visible(app.links["Archive"]).isHittable)
        app.rotate(to: .portrait, watching: live)
    }

    func testReaderEdgeNavigation() {
        enter("/index")
        visible(label("Download notes"))
        visible(app.links["Under the index"]).tap()
        visible(label("At first glance"))
        tap("toolbar.reader")
        let article = appears("document")
        visible(label("Reader settings"))
        // The live page has its own back item. While Reader covers it,
        // the first edge gesture must return to the same article.
        swipeFromPageEdge(article, back: true)
        visible(label("Show Reader"), timeout: 4)
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        capture("reader-edge-return")
        tap("toolbar.reader")
        visible(label("Reader settings"))
        app.rotate(to: .landscapeLeft, watching: appears("document"))
        swipeFromPageEdge(appears("document"), back: true)
        visible(label("Show Reader"), timeout: 4)
        XCTAssertTrue(visible(app.links["Archive"]).isHittable)
        app.rotate(to: .portrait, watching: live)
        tap("toolbar.back")
        XCTAssertTrue(visible(label("Download notes")).isHittable)
    }

    func testVerticalScrollAtReaderEdge() {
        enter("/long-read")
        visible(label("At first glance"))
        tap("toolbar.reader")
        let article = appears("document")
        visible(label("Reader settings"))
        let heading = visible(label("Reading in order"))
        let before = heading.frame.minY
        let lower = article.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.7))
            .withOffset(CGVector(dx: 2, dy: 0))
        let upper = lower.withOffset(CGVector(dx: 0, dy: -170))
        lower.press(forDuration: 0.08, thenDragTo: upper, withVelocity: .fast, thenHoldForDuration: 0.2)
        XCTAssertLessThan(heading.frame.minY, before - 100)
        upper.press(forDuration: 0.08, thenDragTo: lower, withVelocity: .fast, thenHoldForDuration: 0.2)
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        XCTAssertTrue(appears("document").isHittable)
        visible(label("Reader settings"))
    }

    func testFindWhileEditing() {
        enter("/find")
        visible(label("At first glance"))
        func find(_ word: String, in surface: XCUIElement, captureAs name: String) {
            tap("toolbar.actions")
            tap("page.find")
            type(word, into: "find.input")
            visible(app.staticTexts["1/1"])
            let match = visible(app.links[word])
            let bar = appears("find.done").frame
            let keyboard = visible(app.keyboards.firstMatch)
            XCTAssertGreaterThan(keyboard.frame.height, 100)
            XCTAssertLessThanOrEqual(bar.maxY, keyboard.frame.minY)
            capture(name)
            XCTAssertGreaterThanOrEqual(match.frame.minY, surface.frame.minY)
            XCTAssertLessThan(match.frame.maxY, bar.minY)
            XCTAssertTrue(match.isHittable)
            tap("find.done")
            XCTAssertTrue(visible(match).isHittable)
        }
        find("Juniper", in: live, captureAs: "find-long-paragraph")
        if !element("toolbar.reader").exists { tap("toolbar.address") }
        tap("toolbar.reader")
        visible(label("Reader settings"))
        find("Hazelnut", in: appears("document"), captureAs: "find-at-end")
    }

    func testReaderLineThroughRotation() {
        enter("/measure")
        visible(label("At first glance"))
        tap("toolbar.reader")
        appears("document")
        visible(label("Reader settings"))
        tap("toolbar.actions")
        tap("page.find")
        type("Juniper", into: "find.input")
        visible(app.staticTexts["1/1"])
        tap("find.done")
        let marker = visible(app.links["Juniper"])
        XCTAssertTrue(marker.isHittable)
        let y = marker.frame.minY
        capture("line-before-rotation")
        for _ in 0..<4 {
            app.rotate(to: .landscapeLeft, watching: element("document"))
            XCTAssertTrue(visible(marker).isHittable)
            app.rotate(to: .portrait, watching: element("document"))
            XCTAssertTrue(visible(marker).isHittable)
            XCTAssertEqual(marker.frame.minY, y, accuracy: 1)
        }
        capture("line-after-rotation")
        marker.tap()
        // WebKit also labels the full, several-screens-tall document
        // with its title. Target the heading itself.
        let destination = visible(app.staticTexts["How storage engines find rows"])
        capture("destination-after-rotation")
        XCTAssertTrue(destination.isHittable || destination.wait(for: \.isHittable, toEqual: true, timeout: 4),
                      String(app.debugDescription.prefix(5000)))
        let home = visible(app.links["Home"])
        XCTAssertTrue(home.isHittable)
        home.tap()
        XCTAssertTrue(visible(app.links["Next page"]).isHittable)
    }

    func testReaderRestoration() {
        enter("/index")
        visible(app.links["Under the index"]).tap()
        visible(label("At first glance"))
        tap("toolbar.reader")
        appears("document")
        visible(label("Reader settings"))
        tap("toolbar.actions")
        tap("page.find")
        type("llama", into: "find.input")
        visible(app.staticTexts["1/1"])
        tap("find.done")
        let passage = visible(label("clustered cinnamon llama"))
        XCTAssertTrue(passage.isHittable)
        let top = passage.frame.minY
        capture("reader-place")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
        app.terminate()
        app.launch()
        appears("document")
        visible(label("Reader settings"))
        let restored = visible(label("clustered cinnamon llama"))
        XCTAssertTrue(restored.isHittable)
        XCTAssertEqual(restored.frame.minY, top, accuracy: 32)
        capture("reader-restored")
        tap("toolbar.back")
        visible(label("Show Reader"))
        tap("toolbar.back")
        visible(label("Download notes"))
    }

    func testRestingReader() {
        enter("/read")
        visible(label("At first glance"))
        tap("toolbar.reader")
        visible(label("Reader settings"))
        tap("toolbar.actions")
        tap("page.find")
        type("llama", into: "find.input")
        visible(app.staticTexts["1/1"])
        tap("find.done")
        let passage = label("clustered cinnamon llama")
        XCTAssertTrue(visible(passage).isHittable)
        let top = passage.frame.minY
        newAddress()
        type(site + "/index")
        tap("search.submit")
        visible(label("Download notes"))
        openTabs()
        let archive = label("The archive, 127.0.0.1")
        visible(archive).press(forDuration: 0.8)
        visible(app.buttons["Keep awake"]).tap()
        visible(label("Kept awake"))
        newAddress()
        type(site + "/storage")
        tap("search.submit")
        visible(label("No cookie"))
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 6))
        // The accessibility tree is present while SpringBoard is still
        // zooming the window in. Wait for its touch coordinates to settle.
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        visible(label("No cookie"))
        openTabs()
        let sidebar = !element("panel.done").exists
        let sleeping = visible(label("Under the index, 127.0.0.1, Resting"))
        XCTAssertFalse(visible(archive).label.contains("Resting"))
        capture("asleep")
        sleeping.tap()
        if sidebar {
            XCTAssertTrue(visible(label("Under the index, 127.0.0.1")).isSelected)
        }
        visible(label("Reader settings"))
        XCTAssertTrue(visible(passage).isHittable)
        XCTAssertEqual(passage.frame.minY, top, accuracy: 32)
        capture("awake")
    }

    func testSampleRestoration() {
        visible(app.buttons["Blue Orbit"]).tap()
        appears("document")
        visible(label("Reader settings"))
        tap("toolbar.reader")
        for _ in 0..<6 { tap("reader.increase") }
        XCTAssertEqual(appears("reader.size").value as? String, "160%")
        tap("panel.done")
        tap("toolbar.actions")
        tap("page.find")
        type("shadow", into: "find.input")
        visible(app.staticTexts["1/1"])
        tap("find.done")
        let text = "The instruments kept calling"
        let paragraph = visible(label(text))
        XCTAssertTrue(paragraph.isHittable)
        let top = paragraph.frame.minY
        capture("sample-place")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
        app.terminate()
        app.launch()
        appears("document")
        let restored = visible(label(text))
        XCTAssertTrue(restored.isHittable)
        XCTAssertEqual(restored.frame.minY, top, accuracy: 32)
        capture("sample-restored")
        tap("toolbar.reader")
        XCTAssertEqual(appears("reader.size").value as? String, "160%")
    }

    func testSaveWhileRestingOtherTabs() {
        enter("/index")
        visible(label("Download notes"))
        openTabs()
        visible(label("The archive, 127.0.0.1")).press(forDuration: 0.8)
        visible(app.buttons["Keep awake"]).tap()
        visible(label("Kept awake"))
        tap("tabs.new")
        type(site + "/slow-copy")
        tap("search.submit")
        visible(label("At first glance"))
        visible(label("The late illustration"))
        tap("toolbar.actions")
        tap("page.save")
        newAddress()
        tap("address.cancel")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8) || app.state == .runningBackgroundSuspended)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 8))
        RunLoop.current.run(until: .now.addingTimeInterval(7))
        app.terminate()
        app.launch()
        tap("toolbar.actions")
        tap("actions.saved")
        XCTAssertTrue(appears("saved.page").label.contains("The late illustration"))
        tap("saved.page")
        appears("document")
        visible(label("Open live page"))
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        capture("background-save")
    }

    func testSavedDocumentReturnsOffline() throws {
        enter("/once")
        visible(label("Offline edition"))
        visible(label("At first glance"))
        tap("toolbar.actions")
        tap("page.save")
        visible(label("Saved for offline reading"))
        tap("toolbar.actions")
        tap("actions.saved")
        appears("saved.page")
        capture("saved-pages")
        tap("saved.page")
        let document = appears("document")
        visible(label("Offline edition"))
        XCTAssertTrue(appears("toolbar.address").value.debugDescription.contains("Saved copy"))
        capture("offline")
        openTabs()
        let copy = visible(app.cells.matching(NSPredicate(format: "label CONTAINS %@", "Saved copy · 127.0.0.1")).firstMatch)
        XCTAssertTrue(copy.isSelected)
        capture("offline-tabs")
        dismissTabs()
        document.swipeUp()
        if !element("toolbar.tabs").waitForExistence(timeout: 0.3) { tap("toolbar.address") }
        tap("toolbar.actions")
        tap("page.find")
        type("llama", into: "find.input")
        visible(app.staticTexts["1/1"])
        tap("find.done")
        let nearEnd = visible(label("clustered cinnamon llama"))
        XCTAssertTrue(nearEnd.isHittable)
        capture("offline-position")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
        app.terminate()
        app.launch()
        appears("document")
        visible(label("Open live page"))
        XCTAssertTrue(visible(label("clustered cinnamon llama")).isHittable)
        capture("offline-restored")
        try checkOfflinePhoto()
    }

    /// The source is a sideways 160×300 photo without HTML dimensions.
    /// Measure the solid red area in the restored Metal view, in points.
    private func checkOfflinePhoto() throws {
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        let width = Int(app.frame.width.rounded()), height = Int(app.frame.height.rounded())
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        var rows = 0, widest = 0
        for y in 0..<height {
            var count = 0
            for x in 0..<width {
                let i = (y * width + x) * 4
                if pixels[i] > 160, pixels[i + 1] < 70, pixels[i + 2] < 110 { count += 1 }
            }
            if count > 250 { rows += 1 }
            widest = max(widest, count)
        }
        XCTAssertEqual(widest, 300, accuracy: 3)
        XCTAssertEqual(rows, 160, accuracy: 3)
    }
}

extension BrowserTests {
    func testFormAfterRotation() {
        enter("/edition")
        visible(label("Browse editions"))
        func reach(_ item: XCUIElement) -> XCUIElement {
            visible(item)
            if !item.isHittable {
                // The default swipe starts over the floating address bar
                // on compact landscape phones. Drag in the page margin
                // clear of the independently scrollable text area.
                let start = live.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.62))
                let end = live.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.07))
                start.press(forDuration: 0.08, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.08)
            }
            XCTAssertTrue(item.isHittable || item.wait(for: \.isHittable, toEqual: true, timeout: 3))
            return item
        }
        let notes = live.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "Include notes")).firstMatch
        let reset = live.buttons["Reset filters"].firstMatch
        let submit = live.buttons["Show editions"].firstMatch
        let entry = reach(live.textViews.firstMatch)
        XCTAssertEqual(entry.value as? String, "Maps")
        capture("form-before")
        entry.tap()
        entry.typeText("Atlas")
        XCTAssertTrue((entry.value as? String)?.contains("Atlas") == true)
        #if EXPERIMENTAL
        waitForKeyboard(above: entry.identifier)
        let done = visible(app.toolbars.buttons["Done"].firstMatch)
        XCTAssertTrue(done.isHittable)
        XCTAssertLessThanOrEqual(entry.frame.maxY, done.frame.minY + 1)
        #endif
        capture("form-edited")
        #if EXPERIMENTAL
        done.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        entry.tap()
        waitForKeyboard(above: entry.identifier)
        let format = reach(live.buttons["Format"].firstMatch)
        XCTAssertEqual(format.value as? String, "Cloth")
        format.tap()
        visible(app.buttons["Paperback"].firstMatch).tap()
        XCTAssertEqual(format.value as? String, "Paperback")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        #endif
        reach(notes).tap()
        #if EXPERIMENTAL
        XCTAssertTrue(notes.isSelected)
        #endif
        app.rotate(to: .landscapeLeft, watching: live)
        XCTAssertTrue((entry.value as? String)?.contains("Atlas") == true)
        reach(reset).tap()
        XCTAssertEqual(entry.value as? String, "Maps")
        #if EXPERIMENTAL
        XCTAssertFalse(notes.isSelected)
        XCTAssertEqual(format.value as? String, "Cloth")
        #endif
        capture("form-reset")
        app.rotate(to: .portrait, watching: live)
        reach(notes).tap()
        capture("form-checked")
        reach(submit).tap()
        visible(label("Available editions"))
    }

    func testFormDestinations() {
        enter("/catalog/order")
        let reserve = visible(app.buttons["Reserve linen"])
        #if EXPERIMENTAL
        visible(app.buttons["Other edition"]).tap()
        visible(label("This form has an invalid destination."))
        capture("form-refused")
        visible(app.alerts.buttons["OK"]).tap()
        #endif
        XCTAssertTrue(reserve.isHittable)
        reserve.tap()
        visible(label("Linen edition reserved"))
        capture("form-reserved")
    }

    func testFormsAndDownloads() {
        enter("/index")
        visible(label("Under the index"))
        capture("archive")
        #if EXPERIMENTAL
        let field = visible(app.textFields.firstMatch)
        #else
        let field = visible(live.textFields.firstMatch)
        #endif
        if !field.isHittable { live.swipeUp() }
        field.tap()
        RunLoop.current.run(until: .now.addingTimeInterval(0.55))
        capture("form-focused")
        if app.keyboards.firstMatch.exists {
            XCTAssertLessThanOrEqual(field.frame.maxY, app.keyboards.firstMatch.frame.minY + 1)
        }
        field.typeText("storage")
        XCTAssertEqual(field.value as? String, "storage")
        capture("form-input")
        let submit = visible(app.buttons["Look up"])
        if !submit.isHittable { live.swipeUp() }
        submit.tap()
        visible(label("Matching topics"))
        capture("form-result")
        tap("toolbar.back")
        let download = visible(app.links["Download notes"])
        if !download.isHittable { live.swipeUp() }
        download.tap()
        visible(label("Downloaded quick.txt"))
        tap("toolbar.actions")
        tap("actions.downloads")
        let file = appears("download.file")
        XCTAssertTrue(file.label.contains("quick.txt"))
        capture("downloads")
        tap("panel.done")
        tap("toolbar.actions")
        tap("page.share")
        visible(label("Copy"))
        capture("share")
    }

    func testDirectAttachment() {
        enter("/quick.txt")
        visible(label("Downloaded quick.txt"))
        appears("start.entry")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8) || app.state == .runningBackgroundSuspended)
        app.terminate()
        app.launch()
        appears("start.entry")
        tap("toolbar.actions")
        tap("actions.downloads")
        XCTAssertTrue(appears("download.file").label.contains("quick.txt"))
        XCTAssertEqual(app.cells.matching(identifier: "download.file").count, 1)
        capture("attachment-after-restore")
    }

    func testInterruptedAttachment() async throws {
        // Synchronize with actual bytes on disk. The server keeps the
        // response open through process termination and restoration.
        func inspect(_ state: String) async throws {
            let url = try XCTUnwrap(URL(string: site + "/inspect-transfer?" + state))
            let (_, response) = try await URLSession.shared.data(from: url)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, state)
        }

        enter("/quick.txt")
        visible(label("Downloaded quick.txt"))
        appears("start.entry")
        #if EXPERIMENTAL
        enter("/waiting-file")
        try await inspect("before-clear")
        tap("toolbar.actions")
        tap("actions.settings")
        tap("settings.remove")
        visible(app.alerts.buttons["Clear"]).tap()
        visible(label("Website data cleared"))
        XCTAssertTrue(appears("start.entry").isHittable)
        try await inspect("empty")
        #endif
        enter("/waiting-file")
        try await inspect("before-quit")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8) || app.state == .runningBackgroundSuspended)
        app.terminate()
        app.launch()
        XCTAssertTrue(appears("start.entry").isHittable)
        tap("toolbar.actions")
        tap("actions.downloads")
        XCTAssertTrue(appears("download.file").label.contains("quick.txt"))
        XCTAssertEqual(app.cells.matching(identifier: "download.file").count, 1)
        capture("interrupted-attachment")
    }

    func testSharedAttachment() {
        tap("inbox.save")
        visible(label("This link downloads a file"))
        app.alerts.buttons["OK"].tap()
        appears("start.entry")
        tap("toolbar.actions")
        tap("actions.inbox")
        tap("inbox.link")
        XCTAssertTrue(appears("inbox.save").isEnabled)
        tap("inbox.discard")
        appears("inbox.empty")
        tap("panel.back")
        tap("actions.saved")
        appears("saved.empty")
    }

    func testPostDownload() {
        enter("/export")
        visible(app.buttons["Export note"]).tap()
        visible(label("Downloaded edition.txt"))
        visible(label("Export a note"))
        tap("toolbar.actions")
        tap("actions.downloads")
        XCTAssertTrue(appears("download.file").label.contains("edition.txt"))
        capture("post-download")
    }

    func testLastPrivateTab() {
        openWithKeyboard("/index")
        visible(label("Download notes"))
        for action in ["Swipe", "Keyboard"] {
            openTabs()
            tap("tabs.private")
            enter("/storage")
            visible(label("No cookie"))
            tap("toolbar.actions")
            tap("page.reload")
            visible(label("Cookie active"))
            if action == "Swipe" {
                openTabs()
                let tab = visible(prefixed("tab."))
                tab.swipeLeft()
                let close = app.buttons["Close"]
                if close.exists { close.tap() }
            } else {
                closeWithKeyboard()
            }
            visible(label("Download notes"))
        }
    }

    func testUnavailableLibrary() {
        visible(label("Couldn’t open your library"))
        app.alerts.buttons["OK"].tap()
        for closeAll in [true, false] {
            enter("/storage")
            visible(label("No cookie"))
            tap("toolbar.actions")
            tap("page.reload")
            visible(label("Cookie active"))
            openTabs()
            XCTAssertEqual(appears("tabs.private").label, "Leave private browsing")
            if closeAll {
                tap("tabs.closed")
                visible(app.alerts.buttons["Close tabs"]).tap()
            } else {
                visible(prefixed("tab.")).swipeLeft()
                if app.buttons["Close"].exists { app.buttons["Close"].tap() }
            }
            appears("start.entry")
        }
        enter("/storage")
        visible(label("No cookie"))
        capture("recovered-private-session")
    }

    func testPrivateExport() {
        openTabs()
        tap("tabs.private")
        tap("start.row.0")
        appears("document")
        tap("toolbar.actions")
        tap("page.pdf")
        visible(label("Copy"))
        capture("private-export")
        app.terminate()
        app.launch()
        appears("start.entry")
        XCTAssertTrue(appears("toolbar.library").isHittable)
    }

    func testPrivateBrowsing() {
        enter("/storage")
        visible(label("No cookie"))
        tap("toolbar.actions")
        tap("page.reload")
        visible(label("Cookie active"))
        openTabs()
        tap("tabs.private")
        appears("start.entry")
        XCTAssertFalse(element("toolbar.library").exists)
        RunLoop.current.run(until: .now.addingTimeInterval(0.35))
        capture("private-start")
        enter("/storage")
        visible(label("No cookie"))
        enter("/sensitive?hidden-violet-743", start: false)
        visible(label("amber narwhal"))
        capture("private")
        openTabs()
        capture("private-tabs")
        tap("tabs.closed")
        visible(app.alerts.buttons["Close tabs"]).tap()
        visible(label("Cookie active"))
        tap("toolbar.actions")
        tap("actions.history")
        appears("history.visit")
        XCTAssertFalse(label("Private violet voyage").exists)
        tap("panel.done")
        XCUIDevice.shared.press(.home)
        _ = app.wait(for: .runningBackground, timeout: 5)
        app.terminate()
        app.launch()
        visible(label("Cookie active"))
        newAddress()
        type("amber narwhal")
        appears("search.submit")
        XCTAssertFalse(prefixed("recall.passage.").waitForExistence(timeout: 1.0))
    }

    func testPrivateTermination() throws {
        func background() {
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
        }

        enter("/index")
        visible(label("Download notes"))
        openTabs()
        tap("tabs.private")
        enter("/storage")
        visible(label("No cookie"))
        tap("toolbar.actions")
        tap("page.reload")
        visible(label("Cookie active"))
        enter("/sensitive?hidden-violet-743", start: false)
        let passage = visible(label("amber narwhal"))
        XCTAssertTrue(passage.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let original = try XCTUnwrap(passage.screenshot().image.pngData())
        background()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 6))
        XCTAssertTrue(passage.wait(for: \.isHittable, toEqual: true, timeout: 5))
        // The accessibility tree can be ready while SpringBoard is still
        // showing the privacy cover. Wait for the same visible text.
        let deadline = ContinuousClock.now + .seconds(5)
        while passage.screenshot().image.pngData() != original && .now < deadline {
            RunLoop.current.run(until: .now.addingTimeInterval(0.1))
        }
        XCTAssertEqual(passage.screenshot().image.pngData(), original)
        XCTAssertEqual(appears("toolbar.tabs").value as? String, "1, private")
        capture("private-resumed")

        // Leave the session open. There is no explicit close to clean up a
        // cookie or a private navigation accidentally written to the library.
        background()
        app.terminate()
        app.launch()
        XCTAssertTrue(visible(label("Download notes")).wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(appears("toolbar.tabs").value as? String, "1")
        XCTAssertFalse(label("Private violet voyage").exists)
        capture("regular-restored")
        enter("/storage", start: false)
        visible(label("No cookie"))
    }

    func testInlineDocument() async throws {
        #if EXPERIMENTAL
        enter(UIDevice.current.userInterfaceIdiom == .pad ? "/table-large" : "/table")
        appears("error.retry")
        visible(label("too many columns"))
        capture("table-refused")
        for _ in 0..<2 {
            app.rotate(to: .landscapeLeft, watching: element("toolbar.address"))
            XCTAssertTrue(visible(app.staticTexts["Travel times"]).isHittable)
            XCTAssertFalse(element("error.retry").exists)
            capture("table-recovered")
            app.rotate(to: .portrait, watching: element("toolbar.address"))
            XCTAssertTrue(appears("error.retry").isHittable)
            XCTAssertFalse(element("document").exists)
        }
        #else
        enter("/paper.pdf")
        visible(app.webViews.firstMatch)
        XCTAssertTrue(appears("toolbar.reader").wait(for: \.isEnabled, toEqual: false, timeout: 4))
        tap("toolbar.actions")
        appears("page.stop")
        let release = try XCTUnwrap(URL(string: site + "/release-pdf"))
        let (_, response) = try await URLSession.shared.data(from: release)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        appears("page.downloadPDF")
        XCTAssertFalse(element("page.stop").exists)
        XCTAssertFalse(element("page.save").exists)
        tap("page.downloadPDF")
        visible(label("Downloaded paper.pdf"))
        capture("inline-pdf")
        tap("toolbar.actions")
        tap("actions.downloads")
        XCTAssertTrue(appears("download.file").label.contains("paper.pdf"))
        capture("downloaded-pdf")
        #endif
    }

    func testProblems() {
        enter("/drop")
        appears("error.retry")
        capture("failure")
        tap("error.retry")
        appears("error.retry")
        enter("/cjk", start: false)
        #if !EXPERIMENTAL
        visible(label("漢字の歴史"))
        tap("toolbar.reader")
        #endif
        appears("error.retry")
        visible(label("Bloodletter cannot render"))
        capture("unsupported")
        #if !EXPERIMENTAL
        XCTAssertEqual(appears("error.retry").label, "Return to website")
        tap("toolbar.actions")
        appears("panel.done")
        XCTAssertFalse(element("page.find").exists)
        tap("panel.done")
        tap("error.retry")
        XCTAssertTrue(visible(label("漢字の歴史")).isHittable)
        XCTAssertFalse(element("error.retry").exists)
        tap("toolbar.reader")
        visible(label("Bloodletter cannot render"))
        #endif
        tap("toolbar.back")
        XCTAssertTrue(element("toolbar.address").exists || element("start.entry").exists)
    }
}

extension BrowserTests {
    func testTabsAndWorkspaces() {
        enter("/read")
        visible(label("Under the index"))
        newAddress()
        type(site + "/index")
        tap("search.submit")
        visible(label("Download notes"))
        openTabs()
        capture("tabs")
        let row = visible(label("Under the index, 127.0.0.1"))
        row.press(forDuration: 0.75)
        visible(app.buttons["Pin tab"]).tap()
        visible(label("Pinned"))
        prefixed("tab.").press(forDuration: 0.75)
        visible(app.buttons["Unpin tab"]).tap()
        let archive = visible(label("The archive, 127.0.0.1"))
        archive.press(forDuration: 0.75)
        visible(app.buttons["New group"]).tap()
        type("Reference", into: "panel.name")
        app.alerts.buttons["Create"].tap()
        let group = visible(prefixed("tabs.group."))
        capture("tab-group")
        group.tap()
        XCTAssertFalse(archive.exists)
        group.tap()
        visible(archive)
        archive.swipeLeft()
        let close = app.buttons["Close"]
        if close.exists { close.tap() }
        XCTAssertTrue(archive.waitForNonExistence(timeout: 5))
        capture("tabs-after-close")
        let edit = appears("tabs.edit")
        XCTAssertEqual(edit.label, "Reorder tabs")
        edit.tap()
        XCTAssertEqual(appears("tabs.edit").label, "Finish reordering")
        edit.tap()
        XCTAssertEqual(appears("tabs.edit").label, "Reorder tabs")
        tap("tabs.closed")
        tap("closed.tab")
        visible(label("Download notes"))
        openTabs()
        tap("workspace.switch")
        capture("workspaces")
        tap("workspace.new")
        type("Research", into: "panel.name")
        app.alerts.buttons["Create"].tap()
        XCTAssertEqual(appears("workspace.switch").value as? String, "Research")
        capture("new-workspace")
        dismissTabs()
        appears("start.entry")
        tap("start.entry")
        type("under")
        visible(prefixed("search.tab.")).tap()
        visible(label("Under the index"))
        openTabs()
        XCTAssertEqual(appears("workspace.switch").value as? String, "Home")
        dismissTabs()
        tap("toolbar.actions")
        tap("actions.settings")
        capture("settings")
        tap("settings.motion")
        XCTAssertEqual(appears("settings.motion").value as? String, "Off")
        tap("settings.engine")
        tap("engine.brave")
        XCTAssertEqual(appears("settings.engine").value as? String, "Brave Search")
        tap("panel.done")
        app.terminate()
        app.launch()
        visible(label("Under the index"))
        newAddress()
        type("a local query")
        XCTAssertEqual(appears("search.submit").label, "Search Brave Search, a local query")
        capture("search-engine")
    }

    func testWorkspaceDetailsAfterEdits() {
        appears("start.entry")
        let hasSidebar = element("workspace.switch").exists
        enter("/read")
        visible(label("At first glance"))
        newAddress()
        tap("address.cancel")
        let recent = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Under the index,'")).firstMatch
        visible(recent)
        tap("toolbar.actions")
        tap("actions.settings")
        tap("settings.profiles")
        tap("profile.new")
        type("Work", into: "panel.name")
        app.alerts.buttons["Create"].tap()
        XCTAssertEqual(appears("workspace.switch").value as? String, "Work")
        capture("work-start-behind-sheet")
        dismissTabs()
        visible(app.buttons["After the Last Train"])
        XCTAssertFalse(recent.exists)
        openTabs()
        tap("workspace.switch")
        visible(app.cells["Home"]).tap()
        dismissTabs()
        visible(recent)
        if hasSidebar {
            tap("workspace.switch")
            visible(app.cells["Work"])
        }
        tap("toolbar.actions")
        tap("actions.settings")
        tap("settings.profiles")
        let work = visible(app.cells["Work"])
        work.swipeLeft()
        if !app.alerts.firstMatch.exists && app.buttons["Delete"].exists { app.buttons["Delete"].tap() }
        visible(app.alerts.buttons["Delete"]).tap()
        XCTAssertTrue(work.waitForNonExistence(timeout: 10))
        tap("panel.done")
        if hasSidebar {
            visible(app.cells["Home"])
            XCTAssertFalse(work.exists)
            capture("updated-workspaces")
            tap("panel.back")
        }
        tap("toolbar.actions")
        tap("actions.workspaces")
        visible(app.cells["Home"]).press(forDuration: 0.75)
        visible(app.buttons["Rename"]).tap()
        let name = appears("panel.name")
        name.typeText("land")
        let renamed = name.value as? String
        XCTAssertNotEqual(renamed, "Home")
        app.alerts.buttons["Rename"].tap()
        tap("panel.done")
        openTabs()
        XCTAssertEqual(appears("workspace.switch").value as? String, renamed)
    }

    func testProfileHistoryInSameSheet() {
        openWithKeyboard("/index")
        visible(label("Download notes"))
        newAddress()
        type(site + "/storage")
        tap("search.submit")
        visible(label("No cookie"))
        closeWithKeyboard()
        visible(label("Download notes"))
        let hasSidebar = element("workspace.switch").exists
        if hasSidebar {
            tap("tabs.closed")
            XCTAssertTrue(appears("closed.tab").label.contains("Storage"))
        }
        tap("toolbar.actions")
        tap("actions.settings")
        tap("settings.profiles")
        tap("profile.new")
        type("Work", into: "panel.name")
        app.alerts.buttons["Create"].tap()
        XCTAssertEqual(appears("workspace.switch").value as? String, "Work")
        dismissTabs()
        if hasSidebar {
            XCTAssertEqual(appears("workspace.switch").value as? String, "Work")
            XCTAssertFalse(element("closed.tab").exists)
            tap("tabs.closed")
            appears("closed.empty")
            tap("panel.back")
        }
        enter("/read")
        visible(label("At first glance"))
        app.typeKey("t", modifierFlags: [.shift, .command])
        XCTAssertFalse(label("Cookie active").waitForExistence(timeout: 1))
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        tap("toolbar.actions")
        tap("actions.history")
        XCTAssertTrue(appears("history.visit").label.contains("Under the index"))
        tap("panel.back")
        tap("actions.settings")
        tap("settings.profiles")
        let work = visible(app.cells["Work"])
        work.swipeLeft()
        if !app.alerts.firstMatch.exists && app.buttons["Delete"].exists { app.buttons["Delete"].tap() }
        visible(app.alerts.buttons["Delete"]).tap()
        XCTAssertTrue(work.waitForNonExistence(timeout: 10))
        tap("panel.back")
        tap("panel.back")
        tap("actions.history")
        let visits = app.cells.matching(identifier: "history.visit")
        visible(visits.firstMatch)
        XCTAssertTrue(visits.allElementsBoundByIndex.contains { $0.label.contains("The archive") })
        XCTAssertFalse(visits.allElementsBoundByIndex.contains { $0.label.contains("Under the index") })
        capture("history-after-profile-removal")
        app.terminate()
        app.launch()
        visible(label("Download notes"))
        tap("toolbar.actions")
        tap("actions.history")
        visible(visits.firstMatch)
        XCTAssertFalse(visits.allElementsBoundByIndex.contains { $0.label.contains("Under the index") })
    }

    func testProfilesAndDeletion() {
        enter("/storage")
        visible(label("No cookie"))
        enter("/read", start: false)
        visible(label("Under the index"))
        tap("toolbar.actions")
        tap("actions.settings")
        tap("settings.profiles")
        tap("profile.new")
        type("Work", into: "panel.name")
        app.alerts.buttons["Create"].tap()
        XCTAssertEqual(appears("workspace.switch").value as? String, "Work")
        dismissTabs()
        enter("/storage")
        visible(label("No cookie"))
        newAddress()
        type("clustered cinnamon")
        XCTAssertFalse(prefixed("recall.passage.").waitForExistence(timeout: 1))
        tap("address.cancel")
        openTabs()
        tap("workspace.switch")
        capture("profiles")
        visible(app.cells["Home"]).tap()
        dismissTabs()
        newAddress()
        type("clustered cinnamon")
        visible(prefixed("recall.passage."))
        tap("address.cancel")
        tap("toolbar.actions")
        tap("actions.settings")
        tap("settings.recall")
        capture("recall-settings")
        tap("recall.exclude")
        type("127.0.0.1", into: "panel.name")
        app.alerts.buttons["Next"].tap()
        visible(app.alerts.buttons["Exclude"]).tap()
        visible(label("127.0.0.1"))
        capture("excluded")
        tap("panel.done")
        tap("start.entry")
        type("clustered cinnamon")
        XCTAssertFalse(prefixed("recall.passage.").waitForExistence(timeout: 1))
        tap("address.cancel")
        app.terminate()
        app.launch()
        appears("start.entry")
        tap("toolbar.actions")
        tap("actions.history")
        appears("history.empty")
    }
}

extension BrowserTests {
    func testLargeCollection() {
        XCTAssertEqual(appears("toolbar.tabs").value as? String, "1001")
        openTabs()
        let list = appears("tabs.list")
        if element("panel.done").exists {
            let title = appears("workspace.switch")
            let start = title.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: -0.16))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)))
        }
        list.swipeDown()
        RunLoop.current.run(until: .now.addingTimeInterval(0.4))
        capture("large-tabs")
        for _ in 0..<2 { list.swipeDown(velocity: .fast) }
        for _ in 0..<2 { list.swipeUp(velocity: .fast) }
        let filter = appears("tabs.filter")
        filter.tap()
        type("permafrost", into: "tabs.filter")
        let result = visible(label("Permafrost and the northern crossing"))
        XCTAssertTrue(result.label.contains("Resting"))
        XCTAssertTrue(result.isHittable)
        let group = visible(prefixed("tabs.group."))
        XCTAssertEqual(group.label, "Reading")
        capture("filtered-tabs")
        if element("panel.done").exists {
            app.rotate(to: .landscapeLeft, watching: filter)
            waitForKeyboard(above: "tabs.filter")
            XCTAssertTrue(result.isHittable)
            XCTAssertGreaterThanOrEqual(result.frame.minY, filter.frame.maxY)
            XCTAssertLessThanOrEqual(result.frame.maxY, app.keyboards.firstMatch.frame.minY + 1)
            capture("landscape-filtered-tabs")
            result.tap()
            app.rotate(to: .portrait, watching: live)
        } else {
            app.typeKey(.downArrow, modifierFlags: [])
            // On iPadOS 27.3 XCTest logs .return without dispatching a key.
            // A line feed through typeKey sends the second hardware event.
            app.typeKey("\n", modifierFlags: [])
        }
        visible(label("Page 775"))
        visible(label("Paragraph 0."))
        capture("restored-tab")
        openTabs()
        let awake = visible(app.cells.matching(NSPredicate(format: "label BEGINSWITH 'Page 775,'")).firstMatch)
        XCTAssertTrue(awake.isSelected)
        XCTAssertTrue(awake.isHittable)
        dismissTabs()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        app.terminate()
        app.launch()
        XCTAssertEqual(appears("toolbar.tabs").value as? String, "1001")
        visible(label("Page 775"))
        visible(label("Paragraph 0."))
    }

    func testRecallInOpenTab() {
        checkRecallInOpenTab("/read")
    }

    func testTrackedRecall() {
        checkRecallInOpenTab("/read?utm_source=fixture#intro")
        let end = visible(label("clustered cinnamon llama"))
        let position = end.frame.minY
        newAddress()
        tap("address.cancel")
        tap("toolbar.actions")
        tap("actions.history")
        tap("history.visit")
        XCTAssertTrue(visible(end).isHittable)
        XCTAssertEqual(end.frame.minY, position, accuracy: 4)
        tap("toolbar.address")
        XCTAssertEqual(appears("address.input").value as? String, site + "/read?utm_source=fixture#intro")
    }

    private func checkRecallInOpenTab(_ path: String) {
        enter(path)
        visible(label("At first glance"))
        let end = label("clustered cinnamon llama")
        for _ in 0..<6 {
            if end.exists && end.isHittable { break }
            live.swipeUp()
        }
        XCTAssertTrue(visible(end).isHittable)
        if !element("toolbar.tabs").exists { tap("toolbar.address") }
        let position = end.frame.minY
        newAddress()
        type("that database article today")
        let passage = visible(prefixed("recall.passage."))
        XCTAssertTrue(passage.label.contains("Under the index"))
        XCTAssertTrue(appears("search.submit").label.contains("Search"))
        let original = visible(prefixed("search.tab."))
        XCTAssertTrue(original.label.contains("Under the index"))
        capture("recall-and-open-tab")
        if !original.isHittable { appears("search.results").swipeUp() }
        XCTAssertTrue(original.isHittable)
        original.tap()
        XCTAssertTrue(appears("toolbar.address").isHittable)
        XCTAssertTrue(visible(end).isHittable)
        XCTAssertEqual(end.frame.minY, position, accuracy: 4)
        capture("original-reading-position")
    }

    func testPassageAfterSwitch() {
        enter("/delayed-passage")
        visible(label("At first glance"))
        openTabs()
        let original = visible(prefixed("tab.")).identifier
        tap("tabs.new")
        type("clustered cinnamon")
        visible(prefixed("recall.passage.")).tap()
        openTabs()
        let excerpt = visible(app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'tab.' AND identifier != %@", original)).firstMatch)
        XCTAssertTrue(excerpt.isSelected)
        let destination = excerpt.identifier
        tap(original)
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        RunLoop.current.run(until: .now.addingTimeInterval(7))
        openTabs()
        tap(destination)
        let passage = label("clustered cinnamon llama")
        let visibleMatch = NSPredicate(format: "hittable == true")
        let revealed = XCTNSPredicateExpectation(predicate: visibleMatch, object: passage)
        XCTAssertEqual(XCTWaiter.wait(for: [revealed], timeout: 6), .completed)
        capture("deferred-passage")
        openTabs()
        tap(original)
        XCTAssertTrue(visible(label("At first glance")).isHittable)
    }

    func testCoveredFailedPassage() {
        checkSavedPassage(path: "/vanished", behindSheet: true)
    }

    func testChangedPassage() {
        checkSavedPassage(path: "/changed", behindSheet: false)
    }

    func testOfflinePassageToLive() {
        checkReturnToLive(fromMenu: false)
    }

    func testOfflinePassageMenuToLive() {
        checkReturnToLive(fromMenu: true)
    }

    private func checkReturnToLive(fromMenu: Bool) {
        enter("/changed")
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        tap("toolbar.actions")
        tap("page.save")
        visible(label("Saved for offline reading"))
        newAddress()
        type("clustered cinnamon")
        XCTAssertTrue(visible(prefixed("recall.passage.")).label.contains("Open live page"))
        let saved = visible(prefixed("recall.saved."))
        if !saved.isHittable { appears("search.results").swipeUp() }
        XCTAssertTrue(saved.isHittable)
        saved.tap()
        appears("document")
        XCTAssertTrue(visible(label("clustered cinnamon llama")).isHittable)
        XCTAssertTrue(appears("toolbar.address").value.debugDescription.contains("Saved copy"))
        if fromMenu {
            tap("toolbar.actions")
            tap("page.typography")
            tap("reader.live")
        } else { tap("toolbar.reader") }
        let revised = visible(label("carefully revised example"))
        XCTAssertTrue(revised.wait(for: \.isHittable, toEqual: true, timeout: 6))
        capture("live-after-saved-passage")
        if !element("toolbar.tabs").exists { tap("toolbar.address") }
        openTabs()
        let passage = app.cells.matching(NSPredicate(format: "label CONTAINS 'passage' AND NOT (label CONTAINS 'Saved copy')"))
        XCTAssertTrue(visible(passage.firstMatch).isSelected)
        tap("tabs.new")
        tap("address.cancel")
        appears("start.entry")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
    }

    private func checkSavedPassage(path: String, behindSheet: Bool) {
        enter(path)
        visible(label("Under the index"))
        visible(label("At first glance"))
        tap("toolbar.actions")
        tap("page.save")
        visible(label("Saved for offline reading"))
        newAddress()
        type("clustered cinnamon")
        let result = visible(prefixed("recall.passage."))
        XCTAssertTrue(result.label.contains("Saved passage"))
        XCTAssertTrue(result.label.contains("Open live page"))
        XCTAssertTrue(visible(prefixed("recall.saved.")).label.contains("Read saved passage"))
        capture("remembered-copy")
        result.tap()
        if behindSheet {
            tap("toolbar.actions")
            appears("panel.done")
            RunLoop.current.run(until: .now.addingTimeInterval(5))
            XCTAssertFalse(app.alerts.firstMatch.exists)
            tap("panel.done")
        }
        let choose = visible(app.alerts.buttons["Read saved copy"])
        RunLoop.current.run(until: .now.addingTimeInterval(0.4))
        capture("changed-passage")
        choose.tap()
        appears("document")
        visible(label("Open live page"))
        XCTAssertTrue(visible(label("clustered cinnamon llama")).isHittable)
        capture("saved-passage")
        openTabs()
        let prior = app.cells.matching(NSPredicate(format: "label BEGINSWITH 'Under the index,' AND NOT (label CONTAINS 'passage') AND NOT (label CONTAINS 'Saved copy')"))
        XCTAssertEqual(prior.count, 1)
        XCTAssertTrue(app.cells.matching(NSPredicate(format: "label CONTAINS 'Saved copy' AND label CONTAINS 'passage'")).firstMatch.isSelected)
        if !behindSheet {
            let passage = app.cells.matching(NSPredicate(format: "label CONTAINS 'passage' AND NOT (label CONTAINS 'Saved copy')"))
            XCTAssertEqual(passage.count, 1)
            visible(passage.firstMatch).tap()
            visible(label("carefully revised example"))
            openTabs()
        }
        capture("distinct-passage-tabs")
        visible(prior.firstMatch).tap()
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        capture("original-position")
    }

    func testSharedLinkDuringSearch() async throws {
        tap("start.entry")
        type("local draft")
        waitForKeyboard()
        let cancelFrame = appears("address.cancel").frame
        XCTAssertGreaterThanOrEqual(cancelFrame.width, 44)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
        // The runner asks the fixture to deliver an extension record while
        // Ichor is in the background. No test channel is linked into the app.
        let url = try XCTUnwrap(URL(string: site + "/queue-link"))
        let (_, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        app.activate()
        // During the Home screen zoom, XCTest already reports Cancel as
        // hittable. Its scaled tap point can land on the field's clear button.
        waitForKeyboard()
        XCTAssertTrue(appears("address.cancel").wait(for: \.frame, toEqual: cancelFrame, timeout: 5),
                      "Expected Cancel at \(cancelFrame), found \(element("address.cancel").frame)")
        XCTAssertEqual(appears("address.input").value as? String, "local draft")
        XCTAssertFalse(element("inbox.save").exists)
        tap("address.cancel")
        let choice = appears("inbox.save")
        XCTAssertTrue(choice.label.hasPrefix("Open and save offline in Home"))
        capture("deferred-link")
        tap("panel.done")
        tap("toolbar.actions")
        XCTAssertEqual(appears("actions.inbox").value as? String, "1")
        tap("panel.done")
        XCTAssertTrue(appears("start.entry").isHittable)
        XCTAssertFalse(choice.exists)
    }

    func testFailedSharedLink() {
        tap("inbox.save")
        visible(app.alerts.buttons["OK"]).tap()
        visible(label("Temporarily unavailable"))
        tap("toolbar.actions")
        tap("actions.saved")
        appears("saved.empty")
        tap("panel.back")
        tap("actions.inbox")
        tap("inbox.link")
        tap("inbox.save")
        visible(label("Saved for offline reading"))
        tap("toolbar.actions")
        tap("actions.inbox")
        appears("inbox.empty")
        tap("panel.back")
        tap("actions.saved")
        XCTAssertEqual(app.cells.matching(identifier: "saved.page").count, 1)
        XCTAssertTrue(appears("saved.page").label.contains("Under the index"))
    }

    func testInterruptedSharedLink() {
        tap("inbox.save")
        tap("toolbar.actions")
        tap("actions.inbox")
        appears("inbox.saving")
        XCTAssertFalse(element("inbox.save").exists || element("inbox.link").exists)
        tap("panel.done")
        enter("/other-article", start: false)
        visible(label("Another article"))
        tap("toolbar.actions")
        tap("actions.saved")
        appears("saved.empty")
        tap("panel.back")
        tap("actions.inbox")
        tap("inbox.link")
        tap("inbox.url")
        XCTAssertTrue(String(describing: appears("inbox.address").value).contains(site + "/shared-delayed"))
        capture("interrupted-link")
    }

    func testImportSharedLink() {
        enter("/read")
        visible(label("Under the index"))
        visible(label("At first glance"))
        tap("toolbar.actions")
        tap("page.share")
        visible(label("Copy"))
        #if EXPERIMENTAL
        let product = "Ichor Experimental"
        #else
        let product = "Ichor"
        #endif
        let activity = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", product)).firstMatch
        visible(activity).tap()
        let addLink = visible(app.buttons["Add link"])
        RunLoop.current.run(until: .now.addingTimeInterval(0.7))
        capture("share-extension")
        addLink.tap()
        XCTAssertTrue(addLink.waitForNonExistence(timeout: 8))
        let destination = appears("inbox.save")
        RunLoop.current.run(until: .now.addingTimeInterval(0.5))
        capture("share-destination")
        tap("inbox.url")
        XCTAssertTrue(String(describing: appears("inbox.address").value).contains(site + "/read"))
        tap("panel.back")
        destination.tap()
        visible(label("Saved for offline reading"))
        tap("toolbar.actions")
        tap("actions.inbox")
        appears("inbox.empty")
        XCTAssertFalse(element("inbox.link").exists)
        tap("panel.back")
        tap("actions.saved")
        tap("saved.page")
        visible(label("Open live page"))
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        capture("imported-article")
    }

    func testExportPDF() {
        tap("start.row.0")
        appears("document")
        tap("toolbar.actions")
        tap("page.pdf")
        visible(label("After the Last Train"))
        visible(label("Copy"))
        capture("export-sheet")
        app.terminate()
    }
}

extension BrowserTests {
    func testProcessLaunch() {
        // XCTest launches a new process each time. The OS and its disk
        // cache stay warm after the first run.
        let options = XCTMeasureOptions()
        options.iterationCount = 4
        measure(metrics: [XCTApplicationLaunchMetric(), XCTApplicationLaunchMetric(waitUntilResponsive: true)],
                options: options) {
            app.launch()
        }
        XCTAssertTrue(appears("start.entry").isHittable)
        XCTAssertTrue(app.buttons["After the Last Train"].isHittable)
        capture("launch")
    }

    func testToolbarMotion() {
        enter("/long-read")
        visible(label("At first glance"))
        let address = appears("toolbar.address")
        let tabs = appears("toolbar.tabs")
        let width = address.frame.width
        let page = live
        RunLoop.current.run(until: .now.addingTimeInterval(1.75))
        for index in 0..<3 {
            page.swipeUp()
            XCTAssertTrue(tabs.waitForNonExistence(timeout: 4))
            XCTAssertTrue(address.isHittable)
            XCTAssertTrue(address.value.debugDescription.contains("127.0.0.1"))
            if index == 0 { capture("moving-down") }
            page.swipeDown()
            XCTAssertTrue(visible(tabs).isHittable)
            XCTAssertEqual(address.frame.width, width, accuracy: 1)
            if index == 0 { capture("moving-up") }
        }
        RunLoop.current.run(until: .now.addingTimeInterval(1.75))
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8) || app.state == .runningBackgroundSuspended)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
    }

    func testPerformance() {
        func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: .now.addingTimeInterval(seconds)) }
        func expand() {
            if !element("toolbar.tabs").exists { tap("toolbar.address") }
            appears("toolbar.reader")
        }
        func background() {
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
            pause(1.2)
        }
        func foreground() {
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 6))
            appears("document")
            pause(1)
        }

        appears("start.entry")
        pause(2)
        capture("animation")
        enter("/long-read")
        visible(live)
        visible(label("Under the index"))
        visible(label("At first glance"))
        pause(2.5)
        for _ in 0..<4 { live.swipeUp(velocity: .fast) }
        pause(0.6)
        expand()
        tap("toolbar.reader")
        appears("document")
        visible(label("Reader settings"))
        pause(2.5)
        let scroll = element("document")
        capture("before-scroll")
        for _ in 0..<4 { scroll.swipeUp(velocity: .fast) }
        for _ in 0..<4 { scroll.swipeDown(velocity: .fast) }
        pause(0.7)
        capture("after-scroll")
        expand()
        background()
        foreground()
        for _ in 0..<4 {
            expand()
            tap("toolbar.back")
            visible(label("Show Reader"))
            tap("toolbar.reader")
            appears("document")
            visible(label("Reader settings"))
            pause(1.8)
        }
        for _ in 0..<2 {
            XCUIDevice.shared.orientation = .landscapeLeft
            appears("document")
            pause(1.8)
            XCUIDevice.shared.orientation = .portrait
            appears("document")
            pause(1.8)
        }
        background()
        foreground()
        expand()
        tap("toolbar.back")
        visible(label("Show Reader"))
        newAddress()
        type(site + "/index")
        tap("search.submit")
        visible(label("Download notes"))
        pause(2.5)
        background()
    }
}

extension BrowserTests {
    func testReorderTabs() {
        enter("/index")
        visible(label("Download notes"))
        newAddress()
        type(site + "/read")
        tap("search.submit")
        visible(label("At first glance"))
        openTabs()
        if element("panel.done").exists {
            let heading = appears("workspace.switch")
            heading.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: -0.16)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)))
        }
        tap("tabs.edit")
        visible(label("Finish reordering"))
        let archive = app.cells.matching(NSPredicate(format: "label BEGINSWITH 'The archive,'")).firstMatch
        let article = app.cells.matching(NSPredicate(format: "label BEGINSWITH 'Under the index,'")).firstMatch
        XCTAssertLessThan(visible(archive).frame.midY, visible(article).frame.midY)
        capture("edit-tabs")
        let drag = archive.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -27, dy: 0))
        let destination = article.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.9)).withOffset(CGVector(dx: -27, dy: 0))
        drag.press(forDuration: 0.6, thenDragTo: destination, withVelocity: .slow, thenHoldForDuration: 0.6)
        tap("tabs.edit")
        capture("reordered")
        XCTAssertGreaterThan(archive.frame.midY, article.frame.midY)
        XCTAssertTrue(article.isSelected)
        dismissTabs()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8))
        app.terminate()
        app.launch()
        visible(label("At first glance"))
        openTabs()
        XCTAssertGreaterThan(visible(archive).frame.midY, visible(article).frame.midY)
        XCTAssertTrue(article.isSelected)
        if !element("panel.done").exists {
            // The iPad sidebar remains interactive alongside the active page.
            tap("tabs.edit")
            app.typeKey("2", modifierFlags: .command)
            visible(label("Download notes"))
            XCTAssertTrue(archive.isSelected)
            XCTAssertFalse(article.isSelected)
            XCTAssertEqual(appears("tabs.edit").label, "Reorder tabs")
            tap("tabs.edit")
            closeWithKeyboard()
            visible(label("At first glance"))
            XCTAssertTrue(archive.waitForNonExistence(timeout: 3))
            XCTAssertTrue(article.isSelected)
            XCTAssertEqual(appears("tabs.edit").label, "Reorder tabs")
        }
    }

    func testKeyboardAndGestures() {
        openWithKeyboard("/index")
        visible(label("Download notes"))
        visible(app.links["Under the index"]).tap()
        visible(label("At first glance"))
        app.typeKey("[", modifierFlags: .command)
        visible(label("Download notes"))
        app.typeKey("]", modifierFlags: .command)
        visible(label("At first glance"))
        app.typeKey("t", modifierFlags: .command)
        type(site + "/storage")
        tap("search.submit")
        visible(label("No cookie"))
        XCTAssertEqual(appears("toolbar.tabs").value as? String, "2")
        appears("toolbar.address").swipeRight()
        XCTAssertTrue(visible(label("At first glance")).isHittable)
        capture("previous-tab")
        appears("toolbar.address").swipeLeft()
        XCTAssertTrue(visible(label("No cookie")).isHittable)
        closeWithKeyboard()
        visible(label("At first glance"))
        XCTAssertEqual(appears("toolbar.tabs").value as? String, "1")
        app.typeKey("f", modifierFlags: .command)
        type("catalogue", into: "find.input")
        visible(app.staticTexts["1/1"])
        app.typeKey(".", modifierFlags: .command)
        XCTAssertTrue(element("find.input").waitForNonExistence(timeout: 4))
        app.typeKey("l", modifierFlags: .command)
        appears("address.input")
        app.typeKey(".", modifierFlags: .command)
        XCTAssertTrue(element("address.input").waitForNonExistence(timeout: 4))
    }

    func testLargeTypeAndPrivacy() throws {
        appears("start.entry")
        let audit: XCUIAccessibilityAuditType = [.elementDetection, .hitRegion, .sufficientElementDescription,
                                                 .trait, .textClipped, .contrast]
        XCTAssertTrue(visible(app.buttons["After the Last Train"]).isHittable)
        capture("large-type-start")
        tap("toolbar.actions")
        tap("actions.settings")
        visible(label("Animate Etching"))
        capture("large-type-settings")
        tap("settings.motion")
        XCTAssertEqual(appears("settings.motion").value as? String, "Off")
        tap("settings.privacy")
        XCTAssertTrue(appears("privacy.search").label.contains("on this device"))
        try app.performAccessibilityAudit(for: audit)
        capture("privacy")
        let last = appears("privacy.files")
        for _ in 0..<4 where !last.isHittable { element("panel.list").swipeUp() }
        XCTAssertTrue(last.isHittable)
        capture("privacy-end")
        tap("panel.done")
        appears("start.entry")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        func art() throws -> Data {
            let screen = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
            let band = CGRect(x: 0, y: screen.height / 8, width: screen.width, height: screen.height / 4)
            return try XCTUnwrap(UIImage(cgImage: XCTUnwrap(screen.cropping(to: band))).pngData())
        }
        let still = try art()
        RunLoop.current.run(until: .now.addingTimeInterval(0.75))
        XCTAssertEqual(try art(), still)
        capture("still")
        tap("start.row.2")
        appears("document")
        visible(label("Blue Orbit"))
        capture("large-type-reader")
    }

    func testAccessibility() throws {
        appears("start.entry")
        let audit: XCUIAccessibilityAuditType = .all
        func targets(_ ids: [String]) {
            let controls = ids.map { appears($0) }
            for item in controls {
                XCTAssertFalse(item.label.isEmpty)
                XCTAssertTrue(item.isHittable, item.label)
                XCTAssertGreaterThanOrEqual(item.frame.width, 44, item.label)
                XCTAssertGreaterThanOrEqual(item.frame.height, 44, item.label)
                XCTAssertTrue(app.frame.contains(item.frame), item.label)
            }
            for (a, b) in zip(controls, controls.dropFirst()) {
                XCTAssertLessThanOrEqual(a.frame.maxX, b.frame.minX + 0.5)
            }
        }
        targets(["toolbar.back", "toolbar.library", "toolbar.new", "toolbar.tabs", "toolbar.actions"])
        try app.performAccessibilityAudit(for: audit)
        capture("accessible-start")
        visible(app.buttons["Solar Silence"]).tap()
        appears("document")
        visible(label("Solar Silence"))
        targets(["toolbar.back", "toolbar.address", "toolbar.reader", "toolbar.tabs", "toolbar.actions"])
        try app.performAccessibilityAudit(for: audit)
        capture("accessible-reader")
        openTabs()
        let heading = ["workspace.switch", "tabs.edit"]
        targets(element("panel.done").exists ? heading + ["panel.done"] : heading)
        targets(["tabs.private", "tabs.new", "tabs.closed"])
        XCTAssertTrue(visible(prefixed("tab.")).isSelected)
        try app.performAccessibilityAudit(for: audit)
        capture("accessible-tabs")
    }
}
