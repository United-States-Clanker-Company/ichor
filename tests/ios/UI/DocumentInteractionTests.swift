import XCTest

/// Both applications open the illustrated samples through the same Reader.
@MainActor final class DocumentInteractionTests: XCTestCase {
    private func capture(_ title: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = title
        image.lifetime = .keepAlways
        add(image)
    }

    private func openPrivateWorkspace() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launchEnvironment["MTL_DEBUG_LAYER"] = "1"
        app.launch()
        // A new private workspace always offers the three bundled samples,
        // independent of the regular workspace's history and restored tabs.
        let privacy = app.buttons["tabs.private"]
        if !privacy.exists { app.buttons["toolbar.tabs"].tap() }
        XCTAssertTrue(privacy.waitForExistence(timeout: 5))
        privacy.tap()
        return app
    }

    func testReaderSelectionAndRotation() throws {
        let app = openPrivateWorkspace()
        let sample = app.buttons["After the Last Train"]
        let paragraph = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "The doors closed.")).firstMatch
        XCTAssertTrue(sample.waitForExistence(timeout: 5), app.debugDescription)
        sample.tap()
        XCTAssertTrue(paragraph.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.images["After the Last Train"].exists)
        XCTAssertTrue(app.staticTexts["After the Last Train"].exists)
        XCTAssertTrue(paragraph.isHittable)
        capture("illustrated-document")
        let point = paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.19, dy: 0.14))
        point.press(forDuration: 1.0)
        let copy = app.menuItems["Copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        capture("native-selection")
        let sentence = paragraph.label
        copy.tap()
        app.buttons["toolbar.address"].tap()
        let field = app.textFields["address.input"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.press(forDuration: 0.8)
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 3), app.debugDescription)
        paste.tap()
        capture("pasted-selection")
        let word = try XCTUnwrap(field.value as? String)
        XCTAssertFalse(word.isEmpty)
        XCTAssertTrue(sentence.contains(word), "Expected a word from the paragraph, received \(word)")
        app.buttons["address.cancel"].tap()
        point.press(forDuration: 1.0)
        let selectAll = app.menuItems["Select All"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 2))
        selectAll.tap()
        capture("select-all")
        app.rotate(to: .landscapeLeft, watching: app.scrollViews["document"])
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        capture("landscape-document")
        let scroll = app.scrollViews["document"]
        if paragraph.frame.maxY > app.frame.height - 74 {
            scroll.swipeUp()
            XCTAssertTrue(paragraph.isHittable)
            capture("landscape-scrolled")
        }
    }

    func testReaderLinkAfterReflow() throws {
        guard let site = ProcessInfo.processInfo.environment["ICHOR_ORIGIN"],
              let origin = URLComponents(string: site), origin.scheme == "http",
              origin.host == "127.0.0.1", origin.port != nil else {
            throw XCTSkip("This scenario requires the local site from tools/check-ios.sh.")
        }
        let app = openPrivateWorkspace()
        func element(_ id: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        func tap(_ id: String, line: UInt = #line) {
            let control = element(id)
            XCTAssertTrue(control.exists || control.waitForExistence(timeout: 5), app.debugDescription, line: line)
            control.tap()
        }
        tap("start.entry")
        let field = element("address.input")
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.typeText(site + "/read")
        tap("search.submit")
        let title = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Under the index'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), app.debugDescription)
        tap("toolbar.reader")
        XCTAssertTrue(app.buttons["Reader settings"].waitForExistence(timeout: 8), app.debugDescription)
        tap("toolbar.actions")
        tap("page.find")
        let find = element("find.input")
        XCTAssertTrue(find.waitForExistence(timeout: 3))
        find.typeText("storage engine notes")
        XCTAssertTrue(app.staticTexts["1/1"].waitForExistence(timeout: 4))
        tap("find.done")
        let link = app.links["storage engine notes"]
        XCTAssertTrue(link.waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertTrue(link.isHittable)
        tap("toolbar.reader")
        tap("reader.increase")
        tap("panel.done")
        XCTAssertTrue(link.isHittable)
        capture("reflowed-link")
        link.tap()
        let destination = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'How storage engines find rows'")).firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 10), app.debugDescription)
        capture("followed-link")
    }
}
