#if os(macOS)
import AppKit
private typealias PlatformFont = NSFont
#else
import UIKit
private typealias PlatformFont = UIFont
#endif
import CoreGraphics
import CoreText
import Foundation
import Metal
import simd

public enum Typeface: Hashable, Sendable {
    case regular, medium, semibold, bold
    case named(String)
}

/// Persistent 2048x2048 R8Unorm shelf-packed Metal texture atlas shared by
/// document coverage masks and user interface text & icons.
@MainActor public final class GlyphAtlas {
    static let dimension = 2048

    public struct Entry {
        let texture: MTLTexture
        var uv: SIMD4<Float> // u0, v0, u1, v1
        var width: Int
        var height: Int
        var bearingX: Int    // left offset from pen in device px
        var bearingY: Int    // top offset from baseline in device px (negative = above baseline)
    }

    struct MaskKey: Hashable {
        var session: UUID
        var epoch: UInt32
        var maskID: UInt32
    }

    // A shaped run may use a different font than the request. Core Text's
    // font identity includes fallback faces, variations and point size.
    struct ChromeGlyphKey: Hashable {
        var font: CTFont
        var scale: CGFloat
        var glyph: CGGlyph
        var phase: UInt8
    }

    private struct FontKey: Hashable {
        var role: Typeface
        var size: CGFloat
    }

    struct IconKey: Hashable {
        var name: String
        var sizePx: Int
    }

    private var texture: MTLTexture
    #if targetEnvironment(simulator)
    var allocated: ((any MTLResource) -> Void)? { didSet { allocated?(texture) } }
    #endif
    public private(set) var generation: UInt64 = 1
    public private(set) var uploadCount: UInt64 = 0

    private var shelfX = 1
    private var shelfY = 1
    private var shelfH = 0
    private var masks: [MaskKey: Entry] = [:]
    private var uploadedScenes: [UUID: UUID] = [:]
    private var chromeMap: [ChromeGlyphKey: Entry] = [:]
    private var iconMap: [IconKey: Entry] = [:]
    private var ctFonts: [FontKey: CTFont] = [:]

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

    /// Retained commands and in-flight frames keep their old texture. Never
    /// overwrite a region while another frame may still be sampling it.
    @discardableResult
    public func reset() -> Bool {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: Self.dimension, height: Self.dimension, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let next = texture.device.makeTexture(descriptor: desc) else { return false }
        next.label = texture.label
        texture = next
        #if targetEnvironment(simulator)
        allocated?(next)
        #endif
        shelfX = 1
        shelfY = 1
        shelfH = 0
        masks.removeAll(keepingCapacity: true)
        uploadedScenes.removeAll(keepingCapacity: true)
        chromeMap.removeAll(keepingCapacity: true)
        ctFonts.removeAll(keepingCapacity: true)
        iconMap.removeAll(keepingCapacity: true)
        generation &+= 1
        return true
    }

    /// Removes all cached masks belonging to a closed document session.
    public func evict(session: UUID) {
        masks = masks.filter { $0.key.session != session }
        uploadedScenes.removeValue(forKey: session)
    }

    public func hasUploaded(session: UUID, scene: UUID) -> Bool {
        uploadedScenes[session] == scene
    }

    public func markUploaded(session: UUID, scene: UUID) {
        uploadedScenes[session] = scene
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
            guard reset() else { return nil }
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
        return Entry(texture: texture, uv: uv, width: width, height: height, bearingX: bearingX, bearingY: bearingY)
    }

    // MARK: Coverage Masks

    public func insertMask(session: UUID, epoch: UInt32, maskID: UInt32, width: Int, height: Int, coverage: UnsafePointer<UInt8>) -> Entry? {
        let key = MaskKey(session: session, epoch: epoch, maskID: maskID)
        if let existing = masks[key] { return existing }
        guard let entry = upload(coverage, width: width, height: height, bearingX: 0, bearingY: 0) else { return nil }
        masks[key] = entry
        return entry
    }

    public func mask(session: UUID, epoch: UInt32, maskID: UInt32) -> Entry? {
        masks[MaskKey(session: session, epoch: epoch, maskID: maskID)]
    }

    // MARK: Chrome Fonts & Glyphs

    public func ctFont(role: Typeface, size: CGFloat) -> CTFont {
        let key = FontKey(role: role, size: size)
        if let cached = ctFonts[key] { return cached }
        let font: CTFont
        switch role {
        case .regular: font = PlatformFont.systemFont(ofSize: size, weight: .regular) as CTFont
        case .medium: font = PlatformFont.systemFont(ofSize: size, weight: .medium) as CTFont
        case .semibold: font = PlatformFont.systemFont(ofSize: size, weight: .semibold) as CTFont
        case .bold: font = PlatformFont.systemFont(ofSize: size, weight: .bold) as CTFont
        case .named(let name):
            font = (PlatformFont(name: name, size: size) ?? PlatformFont.systemFont(ofSize: size, weight: .bold)) as CTFont
        }
        if ctFonts.count >= 128 { ctFonts.removeAll(keepingCapacity: true) }
        ctFonts[key] = font
        return font
    }

    func chromeGlyph(font: CTFont, scale: CGFloat, glyph: CGGlyph, phase: UInt8) -> Entry? {
        let key = ChromeGlyphKey(font: font, scale: scale, glyph: glyph, phase: phase & 3)
        if let existing = chromeMap[key] { return existing }
        var g = glyph
        var bbox = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .default, &g, &bbox, 1)
        guard bbox.width > 0.001, bbox.height > 0.001 else {
            let empty = Entry(texture: texture, uv: .zero, width: 0, height: 0, bearingX: 0, bearingY: 0)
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
        #if os(macOS)
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let configuration = NSImage.SymbolConfiguration(pointSize: CGFloat(s) * 0.72, weight: .medium)
        let configured = image.withSymbolConfiguration(configuration) ?? image
        guard let cg = configured.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #else
        let configuration = UIImage.SymbolConfiguration(pointSize: CGFloat(s), weight: .medium)
        guard let image = UIImage(systemName: name, withConfiguration: configuration) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let raster = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.withTintColor(.white, renderingMode: .alwaysOriginal).draw(at: .zero)
        }
        guard let cg = raster.cgImage else { return nil }
        #endif
        let factor = CGFloat(s) * 0.84 / CGFloat(max(cg.width, cg.height))
        let size = CGSize(width: CGFloat(cg.width) * factor, height: CGFloat(cg.height) * factor)
        let rect = CGRect(x: (CGFloat(s) - size.width) / 2, y: (CGFloat(s) - size.height) / 2, width: size.width, height: size.height)
        var rgba = [UInt8](repeating: 0, count: s * s * 4)
        guard let ctx = CGContext(data: &rgba, width: s, height: s, bitsPerComponent: 8, bytesPerRow: s * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: rect)
        for index in buf.indices { buf[index] = rgba[index * 4 + 3] }
        guard let entry = buf.withUnsafeBufferPointer({ ptr in
            upload(ptr.baseAddress!, width: s, height: s, bearingX: 0, bearingY: 0)
        }) else { return nil }
        iconMap[key] = entry
        return entry
    }
}
