import CoreGraphics
import IchorReader
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class PictureTests: XCTestCase {
    /// Two vertical stripes let us check pixel order as well as dimensions.
    private func jpeg(_ orientation: CGImagePropertyOrientation) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 480,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 60, y: 0, width: 60, height: 80))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let properties = [kCGImagePropertyOrientation: orientation.rawValue] as CFDictionary
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), properties)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data, nil))
        let tags = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertEqual(tags?[kCGImagePropertyOrientation] as? UInt32 ?? 1, orientation.rawValue)
        return data as Data
    }

    func testOrientationAndOfflineRoundTrip() throws {
        let orientations: [CGImagePropertyOrientation] = [
            .up, .upMirrored, .down, .downMirrored, .leftMirrored, .right, .rightMirrored, .left
        ]
        for orientation in orientations {
            let data = try jpeg(orientation)
            let portrait = orientation.rawValue >= 5
            let redFirst = [.up, .downMirrored, .leftMirrored, .right].contains(orientation)
            for limit in [60, PictureReader.widest] {
                let picture = try XCTUnwrap(PictureReader.decodeBounded(data, id: 7, widest: limit))
                let saved = try XCTUnwrap(PictureReader.compress(picture))
                let restored = try XCTUnwrap(PictureReader.expand(saved, id: 7))
                for p in [picture, restored] {
                    let width = min(limit, portrait ? 80 : 120)
                    let label = "EXIF \(orientation.rawValue) width limit \(limit)"
                    XCTAssertEqual(p.id, 7)
                    XCTAssertEqual(p.width, width, label)
                    XCTAssertEqual(p.height, portrait ? width * 3 / 2 : width * 2 / 3, label)
                    XCTAssertEqual(p.rgb.count, p.width * p.height * 3)
                    for quarter in [1, 3] {
                        let x = portrait ? p.width / 2 : p.width * quarter / 4
                        let y = portrait ? p.height * quarter / 4 : p.height / 2
                        let offset = (y * p.width + x) * 3
                        let red = (quarter == 1) == redFirst
                        XCTAssertGreaterThan(p.rgb[offset + (red ? 0 : 2)], 200, label)
                        XCTAssertLessThan(p.rgb[offset + (red ? 2 : 0)], 40, label)
                    }
                }
            }
        }
    }

    func testRejectInvalidSizeAndData() throws {
        let data = try jpeg(.right)
        XCTAssertNil(PictureReader.decodeBounded(data, id: 0, widest: 0))
        XCTAssertNil(PictureReader.decodeBounded(data, id: 0, widest: -1))
        XCTAssertNil(PictureReader.decodeBounded(data, id: 0, widest: 60, remainingBytes: 60 * 90 * 3 - 1))
        XCTAssertEqual(PictureReader.decodeBounded(data, id: 0, widest: 60, remainingBytes: 60 * 90 * 3)?.rgb.count, 60 * 90 * 3)
        XCTAssertNil(PictureReader.decodeBounded(Data("Not a picture".utf8), id: 0, widest: 300))
        XCTAssertNil(PictureReader.decodeBounded(data + Data(count: 12 << 20), id: 0, widest: 300))
        XCTAssertNil(PictureReader.compress(.init(id: 0, width: .max, height: 1, rgb: Data())))
        XCTAssertNil(PictureReader.compress(.init(id: 0, width: 120, height: 80, rgb: Data(count: 80))))
    }
}
