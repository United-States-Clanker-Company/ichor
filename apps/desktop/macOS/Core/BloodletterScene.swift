import Foundation

/// Decoded, boundary-validated retained scene emitted by sandboxed Bloodletter (`BLSC` v1).
/// Pure Foundation data — Bloodletter and DocumentRenderer remain independent of Metal/AppKit.
struct BloodletterScene: Sendable {
    static let magic: UInt32 = 0x424C5343 // "BLSC"
    static let version: UInt32 = 1

    struct Rect: Sendable {
        var x: Int32, y: Int32, w: Int32, h: Int32, rgb: UInt32
    }

    struct Plate: Sendable {
        var pictureID: UInt32
        var x: Int32, y: Int32, w: Int32, h: Int32
    }

    struct Glyph: Sendable {
        var x: Int32, y: Int32
        var w: UInt16, h: UInt16
        var maskID: UInt32
        var rgb: UInt32
    }

    struct MaskPayload: Sendable {
        var maskID: UInt32
        var width: UInt16
        var height: UInt16
        var coverage: Data
    }

    var pixelWidth: Int
    var pixelHeight: Int
    var paperRGB: UInt32
    var epoch: UInt32
    var resetAtlas: Bool
    var bgRects: [Rect]
    var plates: [Plate]
    var inlineBgRects: [Rect]
    var glyphs: [Glyph]
    var fgRects: [Rect]
    var newMasks: [MaskPayload]

    struct Invalid: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    /// Strict untrusted boundary parser. Rejects truncated buffers, oversized counts, or bad masks.
    static func decode(_ data: Data) throws -> BloodletterScene {
        var at = 0
        let end = data.count

        func readU32() throws -> UInt32 {
            guard at + 4 <= end else { throw Invalid("Truncated scene u32") }
            let v = (UInt32(data[at]) << 24) | (UInt32(data[at + 1]) << 16) | (UInt32(data[at + 2]) << 8) | UInt32(data[at + 3])
            at += 4
            return v
        }
        func readI32() throws -> Int32 { Int32(bitPattern: try readU32()) }
        func readU16() throws -> UInt16 {
            guard at + 2 <= end else { throw Invalid("Truncated scene u16") }
            let v = (UInt16(data[at]) << 8) | UInt16(data[at + 1])
            at += 2
            return v
        }
        func readRects(limit: Int) throws -> [Rect] {
            let count = Int(try readU32())
            guard count >= 0, count <= limit, at + count * 20 <= end else { throw Invalid("Invalid rect count \(count)") }
            var out: [Rect] = []
            out.reserveCapacity(count)
            for _ in 0..<count {
                out.append(Rect(x: try readI32(), y: try readI32(), w: try readI32(), h: try readI32(), rgb: try readU32()))
            }
            return out
        }

        guard try readU32() == Self.magic else { throw Invalid("Bad BLSC magic") }
        let flags = try readU32()
        guard (flags & 0xFF) == Self.version else { throw Invalid("Unsupported BLSC version") }
        let resetAtlas = (flags & 0x100) != 0
        let pw = Int(try readU32())
        let ph = Int(try readU32())
        guard (1...16384).contains(pw), (1...2_000_000).contains(ph) else { throw Invalid("Scene dimensions out of range") }
        let paperRGB = try readU32()
        let epoch = try readU32()

        let bgRects = try readRects(limit: 2_000_000)

        let plateCount = Int(try readU32())
        guard plateCount <= 4096, at + plateCount * 20 <= end else { throw Invalid("Invalid plate count") }
        var plates: [Plate] = []
        plates.reserveCapacity(plateCount)
        for _ in 0..<plateCount {
            plates.append(Plate(pictureID: try readU32(), x: try readI32(), y: try readI32(), w: try readI32(), h: try readI32()))
        }

        let inlineBg = try readRects(limit: 2_000_000)

        let glyphCount = Int(try readU32())
        guard glyphCount <= 4_000_000, at + glyphCount * 20 <= end else { throw Invalid("Invalid glyph count") }
        var glyphs: [Glyph] = []
        glyphs.reserveCapacity(glyphCount)
        for _ in 0..<glyphCount {
            glyphs.append(Glyph(x: try readI32(), y: try readI32(), w: try readU16(), h: try readU16(),
                                maskID: try readU32(), rgb: try readU32()))
        }

        let fgRects = try readRects(limit: 2_000_000)

        let maskCount = Int(try readU32())
        guard maskCount <= 500_000 else { throw Invalid("Invalid mask count") }
        var masks: [MaskPayload] = []
        masks.reserveCapacity(maskCount)
        for _ in 0..<maskCount {
            let id = try readU32()
            let mw = try readU16()
            let mh = try readU16()
            let byteCount = Int(mw) * Int(mh)
            guard mw <= 4096, mh <= 4096, byteCount <= 16 << 20, at + byteCount <= end else {
                throw Invalid("Invalid mask payload")
            }
            let slice = data.subdata(in: at..<(at + byteCount))
            at += byteCount
            masks.append(MaskPayload(maskID: id, width: mw, height: mh, coverage: slice))
        }
        guard at == end else { throw Invalid("Trailing bytes in BLSC payload") }
        return BloodletterScene(pixelWidth: pw, pixelHeight: ph, paperRGB: paperRGB, epoch: epoch,
                                resetAtlas: resetAtlas, bgRects: bgRects, plates: plates,
                                inlineBgRects: inlineBg, glyphs: glyphs, fgRects: fgRects, newMasks: masks)
    }
}
