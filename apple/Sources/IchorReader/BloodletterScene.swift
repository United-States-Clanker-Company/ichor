import Foundation

/// Validated BLSC v1 data. The identity stays stable for this layout across viewport changes.
public struct BloodletterScene: Sendable {
    public let identity = UUID()
    static let magic: UInt32 = 0x424C5343 // "BLSC"
    static let version: UInt32 = 1
    static let maximumPixelHeight = 2_000_000

    public struct Rect: Sendable {
        public let x: Int32, y: Int32, w: Int32, h: Int32, rgb: UInt32
    }

    public struct Plate: Sendable {
        public let pictureID: UInt32
        public let x: Int32, y: Int32, w: Int32, h: Int32
    }

    public struct Glyph: Sendable {
        public let x: Int32, y: Int32
        public let w: UInt16, h: UInt16
        public let maskID: UInt32
        public let rgb: UInt32
    }

    public struct MaskPayload: Sendable {
        public let maskID: UInt32
        public let width: UInt16
        public let height: UInt16
        public let coverage: Data
    }

    public let pixelWidth: Int
    public let pixelHeight: Int
    public let paperRGB: UInt32
    public let epoch: UInt32
    public let resetAtlas: Bool
    public let bgRects: [Rect]
    public let plates: [Plate]
    public let inlineBgRects: [Rect]
    public let glyphs: [Glyph]
    let runs: [GlyphRun]
    public let fgRects: [Rect]
    public let newMasks: [MaskPayload]
    let maskIndex: [UInt32: Int]

    // Glyphs arrive in paint order, which need not be sorted vertically. Retain a bound for
    // each short run so scrolling can skip off-screen text without reordering overlapping marks.
    struct GlyphRun: Sendable {
        let indices: Range<Int>
        let top: Int
        let bottom: Int

        static func index(_ glyphs: [Glyph]) -> [GlyphRun] {
            let size = 128
            return stride(from: 0, to: glyphs.count, by: size).map { start in
                let range = start..<min(start + size, glyphs.count)
                var top = Int.max, bottom = Int.min
                for glyph in glyphs[range] {
                    top = min(top, Int(glyph.y))
                    bottom = max(bottom, Int(glyph.y) + Int(glyph.h))
                }
                return GlyphRun(indices: range, top: top, bottom: bottom)
            }
        }
    }

    public struct Invalid: LocalizedError {
        public let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    /// Strict untrusted boundary parser. Rejects truncated buffers, oversized counts, or bad masks.
    public static func decode(_ data: Data) throws -> BloodletterScene {
        guard data.count <= 64 << 20 else { throw Invalid("Scene exceeds 64 MiB") }
        return try data.withUnsafeBytes { try decode(bytes: $0) }
    }

    private static func decode(bytes: UnsafeRawBufferPointer) throws -> BloodletterScene {
        var at = 0
        let end = bytes.count

        func readU32() throws -> UInt32 {
            guard at + 4 <= end else { throw Invalid("Truncated scene u32") }
            defer { at += 4 }
            return UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self))
        }
        func readI32() throws -> Int32 { Int32(bitPattern: try readU32()) }
        func readU16() throws -> UInt16 {
            guard at + 2 <= end else { throw Invalid("Truncated scene u16") }
            defer { at += 2 }
            return UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt16.self))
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
        guard (1...16384).contains(pw), (1...maximumPixelHeight).contains(ph) else { throw Invalid("Scene dimensions out of range") }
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
        guard maskCount <= 500_000, maskCount * 8 <= end - at else { throw Invalid("Invalid mask count") }
        var masks: [MaskPayload] = []
        masks.reserveCapacity(maskCount)
        var index = [UInt32: Int](minimumCapacity: maskCount)
        for _ in 0..<maskCount {
            let id = try readU32()
            let mw = try readU16()
            let mh = try readU16()
            let byteCount = Int(mw) * Int(mh)
            guard mw > 0, mh > 0, mw <= 4096, mh <= 4096, at + byteCount <= end,
                  index.updateValue(masks.count, forKey: id) == nil else {
                throw Invalid("Invalid mask payload")
            }
            let slice = Data(bytes[at..<(at + byteCount)])
            at += byteCount
            masks.append(MaskPayload(maskID: id, width: mw, height: mh, coverage: slice))
        }
        guard at == end else { throw Invalid("Trailing bytes in BLSC payload") }
        // Classic HTML scenes scale a small bitmap mask to several glyph sizes.
        if resetAtlas && !glyphs.allSatisfy({ index[$0.maskID] != nil }) {
            throw Invalid("Incomplete glyph masks after atlas reset")
        }
        return BloodletterScene(pixelWidth: pw, pixelHeight: ph, paperRGB: paperRGB, epoch: epoch,
                                resetAtlas: resetAtlas, bgRects: bgRects, plates: plates,
                                inlineBgRects: inlineBg, glyphs: glyphs, runs: GlyphRun.index(glyphs),
                                fgRects: fgRects, newMasks: masks, maskIndex: index)
    }
}
