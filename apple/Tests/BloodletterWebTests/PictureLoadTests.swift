#if os(macOS)
import IchorCore
import IchorReader
import XCTest

@MainActor final class PictureLoadTests: XCTestCase {
    private func picture(_ src: String) -> PageCapture.Picture {
        .init(src: src, width: 80, height: 64)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Message("Timed out waiting for the picture connection.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testMissingAndOversizedImagesPreserveDocumentIDs() async throws {
        let site = try await Loopback()
        defer { site.close() }
        let inputs = ["/huge.jpg", "/article", "/jetty.jpg", "/image-redirect"].map { picture(site.url($0).absoluteString) }
        XCTAssertNil(URL(string: "http://[bad"))
        let start = ContinuousClock.now
        let result = await PictureReader.read([picture("http://[bad")] + inputs)
        XCTAssertEqual(result.map(\.id), [3, 4])
        XCTAssertEqual(result.map(\.width), [80, 80])
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(4))
        try await waitFor { site.disconnected("/huge.jpg") }
        let hits = site.hits("/jetty.jpg")
        XCTAssertEqual(hits.count, 2)
        XCTAssertTrue(hits.allSatisfy { $0.headers["cookie"] == nil && $0.headers["authorization"] == nil })
    }

    func testPictureRedirectCannotSupplyCredentials() async throws {
        let site = try await Loopback()
        defer { site.close() }
        let result = await PictureReader.read([picture(site.url("/image-user").absoluteString)])
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(site.hits("/image-user").count, 1)
        XCTAssertTrue(site.hits("/account.jpg").isEmpty)
    }

    func testPictureWithoutContentLengthStopsAtTheByteLimit() async throws {
        let site = try await Loopback()
        defer { site.close() }
        let result = await PictureReader.read([picture(site.url("/endless.jpg").absoluteString)])
        XCTAssertTrue(result.isEmpty)
        try await waitFor { site.disconnected("/endless.jpg") }
        XCTAssertGreaterThanOrEqual(site.bytesSent, 12 << 20)
        XCTAssertLessThan(site.bytesSent, 32 << 20)
    }

    func testCancellingPicturesStopsTheStreamAndPendingRequests() async throws {
        let site = try await Loopback()
        defer { site.close() }
        let slow = picture(site.url("/waiting.jpg").absoluteString)
        let tail = picture(site.url("/jetty.jpg").absoluteString)
        let task = Task { await PictureReader.read(Array(repeating: slow, count: 8) + [tail]) }
        defer { task.cancel() }
        try await waitFor { site.hits("/waiting.jpg").count >= 4 }
        let start = ContinuousClock.now
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.isEmpty)
        try await waitFor { site.disconnected("/waiting.jpg") }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        XCTAssertEqual(site.hits("/waiting.jpg").count, 4)
        XCTAssertTrue(site.hits("/jetty.jpg").isEmpty)
    }

    func testCompletedImagesDoNotAdvancePastASlowFirstImage() async throws {
        let site = try await Loopback()
        defer { site.close() }
        let first = picture(site.url("/figure.jpg").absoluteString)
        _ = await PictureReader.read([first])
        let later = picture(site.url("/jetty.jpg").absoluteString)
        let task = Task { await PictureReader.read([first] + Array(repeating: later, count: 44)) }
        defer { task.cancel() }
        try await waitFor { site.waitingForFigure && site.hits("/jetty.jpg").count >= 3 }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(site.hits("/jetty.jpg").count, 3)
        site.releaseFigure()
        let result = await task.value
        XCTAssertEqual(result.map(\.id), Array(0..<40))
        XCTAssertEqual(site.hits("/jetty.jpg").count, 39)
    }
}
#endif
