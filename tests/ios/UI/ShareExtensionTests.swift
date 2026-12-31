import XCTest

/// Run with both simulator products and a disposable loopback fixture.
/// Never select an activity outside this pair of applications.
@MainActor final class ShareExtensionTests: XCTestCase {
    private var site = ""
    private let standard = XCUIApplication(bundleIdentifier: "org.ichor.ios")
    private let experimental = XCUIApplication(bundleIdentifier: "org.ichor.ios.experimental")

    override func setUp() async throws {
        continueAfterFailure = false
        guard let origin = ProcessInfo.processInfo.environment["ICHOR_SHARE_FIXTURE"],
              let url = URLComponents(string: origin), url.scheme == "http", url.host == "127.0.0.1",
              url.port != nil, url.user == nil, url.password == nil, url.path.isEmpty,
              url.query == nil, url.fragment == nil else {
            throw XCTSkip("Use the isolated loopback Share extension check.")
        }
        site = origin
    }

    private func item(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @discardableResult private func appeared(_ element: XCUIElement, in app: XCUIApplication,
                                            file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(element.exists || element.waitForExistence(timeout: 10),
                      String(app.debugDescription.prefix(16_000)), file: file, line: line)
        return element
    }

    private func tap(_ id: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let element = appeared(item(id, in: app), in: app, file: file, line: line)
        if !element.isHittable && item("panel.list", in: app).exists { item("panel.list", in: app).swipeUp() }
        XCTAssertTrue(element.isHittable || element.wait(for: \.isHittable, toEqual: true, timeout: 5),
                      app.debugDescription, file: file, line: line)
        element.tap()
    }

    private func label(_ part: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
    }

    private func capture(_ name: String) {
        RunLoop.current.run(until: .now.addingTimeInterval(0.35))
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func checkpoint(_ name: String) async throws {
        let url = try XCTUnwrap(URL(string: site + "/checkpoint/" + name))
        let (_, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, name)
    }

    private func share(from sender: XCUIApplication, into receiver: XCUIApplication, product: String, name: String) async throws {
        let address = site + "/" + name
        let article = name == "outbound" ? "Archive of lanterns" : "Return in winter"
        if name == "outbound" {
            tap("start.entry", in: sender)
        } else {
            tap("toolbar.address", in: sender)
        }
        let field = appeared(item("address.input", in: sender), in: sender)
        field.typeText(address)
        XCTAssertEqual(field.value as? String, address)
        tap("search.submit", in: sender)
        appeared(label(article, in: sender), in: sender)
        appeared(label("At first glance", in: sender), in: sender)
        try await checkpoint(name + "-live")

        let activity = sender.cells.matching(NSPredicate(format: "label == %@", product)).firstMatch
        func sheet() {
            tap("toolbar.actions", in: sender)
            tap("page.share", in: sender)
            appeared(label("Copy", in: sender), in: sender)
            capture(name + "-share-sheet")
        }
        func choose() {
            let choice = appeared(activity, in: sender)
            XCTAssertTrue(choice.isHittable, sender.debugDescription)
            choice.tap()
            let add = appeared(sender.buttons["Add link"], in: sender)
            XCTAssertTrue(add.isEnabled || add.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            appeared(label("Open \(product) to choose a profile", in: sender), in: sender)
            appeared(sender.staticTexts[address], in: sender)
        }
        sheet()
        try await checkpoint(name + "-sheet")
        choose()
        capture(name + "-extension")
        try await checkpoint(name + "-confirm")
        let cancel = appeared(sender.buttons["Cancel"], in: sender)
        XCTAssertTrue(cancel.isHittable)
        cancel.tap()
        XCTAssertTrue(sender.buttons["Add link"].waitForNonExistence(timeout: 6))
        try await checkpoint(name + "-cancel")
        capture(name + "-cancelled")
        if !activity.exists { sheet() }
        choose()
        sender.buttons["Add link"].tap()
        XCTAssertTrue(sender.buttons["Add link"].waitForNonExistence(timeout: 8))
        try await checkpoint(name + "-accept")
        if receiver.state == .notRunning { receiver.launch() }
        else { receiver.activate() }
        let save = appeared(item("inbox.save", in: receiver), in: receiver)
        XCTAssertTrue(save.label.contains("Open and save offline in"))
        capture(name + "-destination")
        tap("inbox.url", in: receiver)
        let full = appeared(item("inbox.address", in: receiver), in: receiver)
        XCTAssertTrue(String(describing: full.value).contains(address))
        capture(name + "-address")
        tap("panel.back", in: receiver)
        try await checkpoint(name + "-choose")
        tap("inbox.save", in: receiver)
        appeared(label("Saved for offline reading", in: receiver), in: receiver)
        tap("toolbar.actions", in: receiver)
        tap("actions.inbox", in: receiver)
        appeared(item("inbox.empty", in: receiver), in: receiver)
        tap("panel.back", in: receiver)
        tap("actions.saved", in: receiver)
        tap("saved.page", in: receiver)
        try await checkpoint(name + "-saved")
        checkSaved(in: receiver, name: name + "-saved")
    }

    private func checkSaved(in app: XCUIApplication, name: String) {
        appeared(item("document", in: app), in: app)
        let title = app === experimental ? "Archive of lanterns" : "Return in winter"
        appeared(label(title, in: app), in: app)
        appeared(label("Open live page", in: app), in: app)
        XCTAssertTrue(appeared(label("At first glance", in: app), in: app).isHittable)
        XCTAssertTrue(String(describing: item("toolbar.address", in: app).value).contains("Saved copy"))
        capture(name)
    }

    func testShareBothWays() async throws {
        standard.launch()
        try await share(from: standard, into: experimental, product: "Ichor Experimental", name: "outbound")
        try await share(from: experimental, into: standard, product: "Ichor", name: "return")
        // The server closes its listening socket before replying. Exercise
        // both the library route and launch-time restoration while offline.
        try await checkpoint("offline")
        experimental.activate()
        tap("toolbar.actions", in: experimental)
        tap("actions.saved", in: experimental)
        tap("saved.page", in: experimental)
        checkSaved(in: experimental, name: "experimental-offline")
        standard.activate()
        experimental.terminate()
        experimental.launch()
        checkSaved(in: experimental, name: "experimental-restored")
        standard.terminate()
        standard.launch()
        checkSaved(in: standard, name: "standard-restored")
    }
}
