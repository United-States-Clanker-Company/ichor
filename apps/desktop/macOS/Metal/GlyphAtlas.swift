import AppKit
import CoreGraphics
import CoreText
import Foundation
import Metal
import simd

/// Persistent 2048x2048 R8Unorm shelf-packed Metal texture atlas shared by BOTH Bloodletter
/// document coverage masks and browser chrome text & icons.
@MainActor final class GlyphAtlas {
    static let dimension = 2048

    struct Entry: Copyable {
        var uv: SIMD4<Float> // u0, v0, u1, v1
        var width: Int
        var height: Int
        var bearingX: Int    // left offset from pen in device px
        var bearingY: Int    // top offset from baseline in device px (negative = above baseline)
    }

    struct BloodletterKey: Hashable {
        var session: UUID
        var epoch: UInt32
        var maskID: UInt32
    }

    struct ChromeGlyphKey: Hashable {
        var fontID: UInt8   // 0=system, 1=systemMed, 2=systemSemi, 3=systemBold, 4=gothic, 5=mono
        var sizeTenths: Int
        var scaleHundredths: Int
        var glyph: CGGlyph
        var phase: UInt8    // 0..3 quarter-pixel horizontal phase
    }

    struct IconKey: Hashable {
        var name: String
        var sizePx: Int
    }

    let texture: MTLTexture
    private(set) var generation: UInt64 = 1
    private(set) var uploadCount: UInt64 = 0

    private var shelfX = 1
    private var shelfY = 1
    private var shelfH = 0
    private var blMap: [BloodletterKey: Entry] = [:]
    private var uploadedEpochs: [UUID: UInt32] = [:]
    private var chromeMap: [ChromeGlyphKey: Entry] = [:]
    private var iconMap: [IconKey: Entry] = [:]
    private var ctFonts: [UInt32: CTFont] = [:]

    init(device: MTLDevice) {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: Self.dimension, height: Self.dimension, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            fatalError("Failed to allocate Metal glyph atlas")
        }
        tex.label = "Ichor.GlyphAtlas.R8Unorm"
        self.texture = tex
        // Clear border pixel (0,0) to zero
        let zero: [UInt8] = [0]
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: zero, bytesPerRow: 1)
    }

    /// Resets the shelf allocator on full overflow. Callers observe `generation` to re-populate.
    func reset() {
        shelfX = 1
        shelfY = 1
        shelfH = 0
        blMap.removeAll(keepingCapacity: true)
        uploadedEpochs.removeAll(keepingCapacity: true)
        chromeMap.removeAll(keepingCapacity: true)
        iconMap.removeAll(keepingCapacity: true)
        generation &+= 1
    }

    /// Removes all cached Bloodletter masks belonging to a closed document session.
    func evict(session: UUID) {
        blMap = blMap.filter { $0.key.session != session }
        uploadedEpochs.removeValue(forKey: session)
    }

    func hasUploaded(session: UUID, epoch: UInt32) -> Bool {
        uploadedEpochs[session] == epoch
    }

    func markUploaded(session: UUID, epoch: UInt32) {
        uploadedEpochs[session] = epoch
    }

    private func allocate(width: Int, height: Int) -> (x: Int, y: Int)? {
        guard width > 0, height > 0, width < Self.dimension - 2, height < Self.dimension - 2 else { return nil }
        let pw = width + 1, ph = height + 1
        if shelfX + pw > Self.dimension - 1 {
            shelfX = 1
            shelfY += shelfH + 1
            shelfH = 0
        }
        if shelfY + ph > Self.dimension - 1 {
            reset()
        }
        let x = shelfX, y = shelfY
        shelfX += pw
        if ph > shelfH { shelfH = ph }
        return (x, y)
    }

    private func upload(_ bytes: UnsafePointer<UInt8>, width: Int, height: Int, bearingX: Int, bearingY: Int) -> Entry? {
        guard let pos = allocate(width: width, height: height) else { return nil }
        texture.replace(region: MTLRegionMake2D(pos.x, pos.y, width, height), mipmapLevel: 0, withBytes: bytes, bytesPerRow: width)
        uploadCount += 1
        let inv = 1.0 / Float(Self.dimension)
        let uv = SIMD4<Float>(Float(pos.x) * inv, Float(pos.y) * inv, Float(pos.x + width) * inv, Float(pos.y + height) * inv)
        return Entry(uv: uv, width: width, height: height, bearingX: bearingX, bearingY: bearingY)
    }

    // MARK: Bloodletter Coverage Masks

    func insertBloodletterMask(session: UUID, epoch: UInt32, maskID: UInt32, width: Int, height: Int, coverage: UnsafePointer<UInt8>) -> Entry? {
        let key = BloodletterKey(session: session, epoch: epoch, maskID: maskID)
        if let existing = blMap[key] { return existing }
        guard let entry = upload(coverage, width: width, height: height, bearingX: 0, bearingY: 0) else { return nil }
        blMap[key] = entry
        return entry
    }

    func bloodletterEntry(session: UUID, epoch: UInt32, maskID: UInt32) -> Entry? {
        blMap[BloodletterKey(session: session, epoch: epoch, maskID: maskID)]
    }

    // MARK: Chrome Fonts & Glyphs

    enum ChromeFontRole: UInt8 {
        case regular = 0, medium = 1, semibold = 2, bold = 3, gothic = 4, mono = 5
    }

    func ctFont(role: ChromeFontRole, size: CGFloat) -> CTFont {
        let key = (UInt32(role.rawValue) << 24) | UInt32(max(1, Int((size * 10).rounded())))
        if let cached = ctFonts[key] { return cached }
        let font: CTFont
        switch role {
        case .regular: font = NSFont.systemFont(ofSize: size, weight: .regular) as CTFont
        case .medium: font = NSFont.systemFont(ofSize: size, weight: .medium) as CTFont
        case .semibold: font = NSFont.systemFont(ofSize: size, weight: .semibold) as CTFont
        case .bold: font = NSFont.systemFont(ofSize: size, weight: .bold) as CTFont
        case .gothic:
            font = (NSFont(name: "GrenzeGotisch-Regular", size: size) ?? NSFont.systemFont(ofSize: size, weight: .bold)) as CTFont
        case .mono:
            font = (NSFont(name: "JetBrainsMono-Regular", size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)) as CTFont
        }
        ctFonts[key] = font
        return font
    }

    func chromeGlyph(font: CTFont, role: ChromeFontRole, sizePt: CGFloat, scale: CGFloat, glyph: CGGlyph, phase: UInt8) -> Entry? {
        let key = ChromeGlyphKey(fontID: role.rawValue, sizeTenths: Int((sizePt * 10).rounded()),
                                 scaleHundredths: Int((scale * 100).rounded()), glyph: glyph, phase: phase & 3)
        if let existing = chromeMap[key] { return existing }
        var g = glyph
        var bbox = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .default, &g, &bbox, 1)
        guard bbox.width > 0.001, bbox.height > 0.001 else {
            let empty = Entry(uv: .zero, width: 0, height: 0, bearingX: 0, bearingY: 0)
            chromeMap[key] = empty
            return empty
        }
        let shift = CGFloat(phase & 3) * 0.25
        let left = Int(floor(bbox.minX * scale + shift)) - 1
        let right = Int(ceil(bbox.maxX * scale + shift)) + 1
        let top = Int(floor(-bbox.maxY * scale)) - 1
        let bottom = Int(ceil(-bbox.minY * scale)) + 1
        let w = right - left, h = bottom - top
        guard w > 0, h > 0, w <= 512, h <= 512 else { return nil }

        var buf = [UInt8](repeating: 0, count: w * h)
        let gray = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(false)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        // CGContext has origin at bottom-left; baseline sits at y = bottom (distance from bottom edge)
        ctx.scaleBy(x: scale, y: scale)
        var pos = CGPoint(x: (shift - CGFloat(left)) / scale, y: CGFloat(bottom) / scale)
        CTFontDrawGlyphs(font, &g, &pos, 1, ctx)

        guard let entry = buf.withUnsafeBufferPointer({ ptr in
            upload(ptr.baseAddress!, width: w, height: h, bearingX: left, bearingY: top)
        }) else { return nil }
        chromeMap[key] = entry
        return entry
    }

    // MARK: Chrome Symbol Icons (rasterized into the same R8Unorm glyph atlas)

    func icon(named name: String, sizePx: Int) -> Entry? {
        let key = IconKey(name: name, sizePx: sizePx)
        if let existing = iconMap[key] { return existing }
        guard sizePx > 0, sizePx <= 256 else { return nil }
        let s = sizePx
        var buf = [UInt8](repeating: 0, count: s * s)
        let gray = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: &buf, width: s, height: s, bitsPerComponent: 8, bytesPerRow: s,
                                  space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // Render SF Symbol mask via NSImage (AppKit provides system symbols) into our R8 atlas
        if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: CGFloat(s) * 0.72, weight: .medium)
            let configured = img.withSymbolConfiguration(cfg) ?? img
            let repSize = configured.size
            let aspect = repSize.width > 0 && repSize.height > 0 ? repSize.width / repSize.height : 1.0
            let drawW = aspect >= 1 ? CGFloat(s) * 0.84 : CGFloat(s) * 0.84 * aspect
            let drawH = aspect >= 1 ? CGFloat(s) * 0.84 / aspect : CGFloat(s) * 0.84
            let rect = CGRect(x: (CGFloat(s) - drawW) * 0.5, y: (CGFloat(s) - drawH) * 0.5, width: drawW, height: drawH)
            if let cg = configured.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                // Use the symbol's alpha channel as coverage
                var rgba = [UInt8](repeating: 0, count: s * s * 4)
                let cs = CGColorSpaceCreateDeviceRGB()
                if let c2 = CGContext(data: &rgba, width: s, height: s, bitsPerComponent: 8, bytesPerRow: s * 4,
                                      space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    c2.draw(cg, in: rect)
                    for i in 0..<(s * s) { buf[i] = rgba[i * 4 + 3] }
                }
            }
        }
        guard let entry = buf.withUnsafeBufferPointer({ ptr in
            upload(ptr.baseAddress!, width: s, height: s, bearingX: 0, bearingY: 0)
        }) else { return nil }
        iconMap[key] = entry
        return entry
    }
}
