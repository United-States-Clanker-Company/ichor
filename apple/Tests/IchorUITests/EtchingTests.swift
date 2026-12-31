#if os(macOS)
import AVFoundation
@testable import IchorUI
import QuartzCore
import XCTest

@MainActor final class EtchingTests: XCTestCase {
    func testStopDetachesOutputsFromEveryReplica() async throws {
        let clip: URL
        if let app = ProcessInfo.processInfo.environment["ICHOR_APP_BUNDLE"] {
            clip = URL(fileURLWithPath: app).appendingPathComponent("Contents/Resources/Pass.mp4")
        } else {
            let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            clip = here.appendingPathComponent("../../../assets/artwork/Etching/Pass.mp4").standardizedFileURL
        }
        weak var stopped: EtchingMovie?
        do {
            let movie = try XCTUnwrap(EtchingMovie(url: clip) { XCTFail("The bundled engraving failed to play") })
            stopped = movie
            movie.queue.play()
            let deadline = ContinuousClock.now + .seconds(8)
            while movie.sample(at: CACurrentMediaTime()) == nil && .now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotNil(movie.frame)
            let replicas = movie.looper.loopingPlayerItems
            XCTAssertGreaterThan(replicas.count, 1)
            XCTAssertTrue(replicas.allSatisfy { $0.outputs.count == 1 && $0.outputs.first is AVPlayerItemVideoOutput })

            movie.stop()
            XCTAssertNil(movie.frame)
            XCTAssertTrue(movie.queue.items().isEmpty)
            XCTAssertTrue(replicas.allSatisfy { $0.outputs.isEmpty })
        }
        XCTAssertNil(stopped)
    }
}
#endif
