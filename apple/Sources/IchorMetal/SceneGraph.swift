import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import Metal
import simd

/// Linear-friendly sRGB color tuple matching Ichor's dark palette.
public struct RGBA: Equatable, Sendable {
    public var r: Float, g: Float, b: Float, a: Float

    public init(_ r: Float, _ g: Float, _ b: Float, _ a: Float = 1) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    public init(hex: UInt32, alpha: Float = 1) {
        self.r = Float((hex >> 16) & 0xFF) / 255.0
        self.g = Float((hex >> 8) & 0xFF) / 255.0
        self.b = Float(hex & 0xFF) / 255.0
        self.a = alpha
    }

    public func opacity(_ alpha: Float) -> RGBA { RGBA(r, g, b, a * alpha) }
    public var vec: SIMD4<Float> { SIMD4(r, g, b, a) }

    public static let clear = RGBA(0, 0, 0, 0)
    public static let white = RGBA(1, 1, 1, 1)
    public static let black = RGBA(0, 0, 0, 1)
}

// GPU instance layouts matching the shader library.
struct RectInstance {
    var rect: SIMD4<Float>
    var color0: SIMD4<Float>
    var color1: SIMD4<Float>
    var borderColor: SIMD4<Float>
    var params: SIMD4<Float> // radius, borderWidth, shadowBlur, mode (0=vGrad, 1=hGrad, 2=shadow)
}

struct GlyphInstance {
    var rect: SIMD4<Float>
    var uv: SIMD4<Float>
    var color: SIMD4<Float>
}

struct ImageInstance {
    var rect: SIMD4<Float>
    var uv: SIMD4<Float>
    var tint: SIMD4<Float>
    var params: SIMD4<Float> // cornerRadius, premultiplied, 0, 0
}

struct ViewportUniform {
    var size: SIMD2<Float>
    var offset: SIMD2<Float>
}

/// The layer and its outstanding command buffers share one immutable frame.
/// Core Video may recycle the buffer if only the Metal texture survives.
public final class FrameTexture: @unchecked Sendable {
    public let texture: MTLTexture
    fileprivate let cache: VideoTextureCache?
    private var video: CVMetalTexture?

    public init(_ image: MTLTexture) {
        texture = image
        cache = nil
    }

    fileprivate init?(_ frame: CVMetalTexture, cache: VideoTextureCache) {
        guard let image = CVMetalTextureGetTexture(frame) else { return nil }
        texture = image
        self.cache = cache
        video = frame
    }

    deinit {
        // Finalizing the wrapper returns its backing to the cache. This can
        // run on Metal's completion queue after the player has gone away.
        withExtendedLifetime(cache) { video = nil }
    }
}

/// Give each video stream its own texture cache. Discard it along with
/// the decoder so inactive surfaces don't keep the frame pool alive.
@MainActor public final class VideoTextureCache {
    private let cache: CVMetalTextureCache

    public init?() {
        var result: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, MetalContext.shared.device, nil, &result) == kCVReturnSuccess,
              let result else { return nil }
        cache = result
    }

    public func frame(_ buffer: CVPixelBuffer) -> FrameTexture? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        var texture: CVMetalTexture?
        let result = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .bgra8Unorm,
                                                               CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer),
                                                               0, &texture)
        guard result == kCVReturnSuccess, let texture else { return nil }
        return FrameTexture(texture, cache: self)
    }
}

/// Ordered GPU draw commands within a single clipped & translated layer.
enum LayerCommand {
    case rects(Range<Int>)
    case glyphs(Range<Int>, linear: Bool, texture: MTLTexture)
    case image(index: Int, texture: MTLTexture)
}

/// Ordered drawing commands in a clipped region. Coordinates start at the top left.
/// Scrolling a document mutates only `scrollOffset` — no instance rebuilding or layout occurs.
@MainActor open class RetainedLayer {
    public var clipRect: CGRect // window points, top-left origin
    public var scrollOffset: CGPoint = .zero // device pixels added to all vertex positions in this layer
    var rects: [RectInstance] = []
    var glyphs: [GlyphInstance] = []
    var images: [ImageInstance] = []
    var commands: [LayerCommand] = []
    var videoFrames: [FrameTexture] = []
    public var scale: CGFloat

    public init(clipRect: CGRect, scale: CGFloat) {
        self.clipRect = clipRect
        self.scale = scale
    }

    open func clear(clipRect: CGRect, scale: CGFloat) {
        self.clipRect = clipRect
        self.scale = scale
        scrollOffset = .zero
        rects.removeAll(keepingCapacity: true)
        glyphs.removeAll(keepingCapacity: true)
        images.removeAll(keepingCapacity: true)
        commands.removeAll(keepingCapacity: true)
        videoFrames.removeAll(keepingCapacity: true)
    }

    private func appendRect(_ inst: RectInstance) {
        let idx = rects.count
        rects.append(inst)
        if case .rects(let range) = commands.last, range.upperBound == idx {
            commands[commands.count - 1] = .rects(range.lowerBound..<(idx + 1))
        } else {
            commands.append(.rects(idx..<(idx + 1)))
        }
    }

    public func fillRect(_ frame: CGRect, color: RGBA, radius: CGFloat = 0, borderWidth: CGFloat = 0, borderColor: RGBA = .clear) {
        let s = Float(scale)
        appendRect(RectInstance(
            rect: SIMD4(Float(frame.minX) * s, Float(frame.minY) * s, Float(frame.width) * s, Float(frame.height) * s),
            color0: color.vec, color1: color.vec, borderColor: borderColor.vec,
            params: SIMD4(Float(radius) * s, Float(borderWidth) * s, 0, 0)
        ))
    }

    public func fillGradient(_ frame: CGRect, top: RGBA, bottom: RGBA, radius: CGFloat = 0, horizontal: Bool = false) {
        let s = Float(scale)
        appendRect(RectInstance(
            rect: SIMD4(Float(frame.minX) * s, Float(frame.minY) * s, Float(frame.width) * s, Float(frame.height) * s),
            color0: top.vec, color1: bottom.vec, borderColor: .zero,
            params: SIMD4(Float(radius) * s, 0, 0, horizontal ? 1 : 0)
        ))
    }

    public func shadow(_ frame: CGRect, color: RGBA, radius: CGFloat, blur: CGFloat, offsetY: CGFloat = 0) {
        let s = Float(scale)
        appendRect(RectInstance(
            rect: SIMD4(Float(frame.minX) * s, Float(frame.minY + offsetY) * s, Float(frame.width) * s, Float(frame.height) * s),
            color0: color.vec, color1: color.vec, borderColor: .zero,
            params: SIMD4(Float(radius) * s, 0, Float(blur) * s, 2)
        ))
    }

    public func fillDeviceRect(x: Int, y: Int, w: Int, h: Int, rgb: UInt32, alpha: Float = 1) {
        let c = RGBA(hex: rgb, alpha: alpha).vec
        appendRect(RectInstance(
            rect: SIMD4(Float(x), Float(y), Float(w), Float(h)),
            color0: c, color1: c, borderColor: .zero, params: .zero
        ))
    }

    public func drawMask(_ mask: GlyphAtlas.Entry, rect: SIMD4<Float>, color: RGBA) {
        appendGlyph(GlyphInstance(rect: rect, uv: mask.uv, color: color.vec), texture: mask.texture)
    }

    private func appendGlyph(_ inst: GlyphInstance, texture: MTLTexture, linear: Bool = false) {
        let idx = glyphs.count
        glyphs.append(inst)
        if case .glyphs(let range, let prevLinear, let previous) = commands.last, range.upperBound == idx, prevLinear == linear, previous === texture {
            commands[commands.count - 1] = .glyphs(range.lowerBound..<(idx + 1), linear: linear, texture: texture)
        } else {
            commands.append(.glyphs(idx..<(idx + 1), linear: linear, texture: texture))
        }
    }

    public func drawImage(_ image: FrameTexture, in frame: CGRect, uv: SIMD4<Float> = SIMD4(0, 0, 1, 1)) {
        if image.cache != nil { videoFrames.append(image) }
        drawImage(image.texture, in: frame, uv: uv, premultiplied: false)
    }

    public func drawImage(_ texture: MTLTexture, in frame: CGRect, uv: SIMD4<Float> = SIMD4(0, 0, 1, 1),
                   cornerRadius: CGFloat = 0, opacity: Float = 1, tint: RGBA = .white, premultiplied: Bool = true) {
        let s = Float(scale)
        let idx = images.count
        images.append(ImageInstance(
            rect: SIMD4(Float(frame.minX) * s, Float(frame.minY) * s, Float(frame.width) * s, Float(frame.height) * s),
            uv: uv, tint: tint.opacity(opacity).vec,
            params: SIMD4(Float(cornerRadius) * s, premultiplied ? 1 : 0, 0, 0)
        ))
        commands.append(.image(index: idx, texture: texture))
    }

    public func drawDeviceImage(_ texture: MTLTexture, x: Int, y: Int, w: Int, h: Int) {
        let idx = images.count
        images.append(ImageInstance(
            rect: SIMD4(Float(x), Float(y), Float(w), Float(h)),
            uv: SIMD4(0, 0, 1, 1), tint: RGBA.white.vec, params: SIMD4(0, 0, 0, 0)
        ))
        commands.append(.image(index: idx, texture: texture))
    }

    public func drawIcon(_ name: String, in frame: CGRect, color: RGBA, atlas: GlyphAtlas = MetalContext.shared.atlas) {
        let s = scale
        let sizePx = max(8, Int((min(frame.width, frame.height) * s).rounded()))
        guard let entry = atlas.icon(named: name, sizePx: sizePx), entry.width > 0 else { return }
        let x = Float(frame.midX * s) - Float(entry.width) * 0.5
        let y = Float(frame.midY * s) - Float(entry.height) * 0.5
        appendGlyph(GlyphInstance(
            rect: SIMD4(x.rounded(), y.rounded(), Float(entry.width), Float(entry.height)),
            uv: entry.uv, color: color.vec
        ), texture: entry.texture, linear: false)
    }

    /// Draws single-line shaped text via CoreText + the shared R8Unorm GlyphAtlas. Returns advance width in points.
    @discardableResult
    public func drawText(_ text: String, at origin: CGPoint, role: Typeface = .regular, size: CGFloat,
                  color: RGBA, maxWidth: CGFloat? = nil, centered: Bool = false, truncation: CTLineTruncationType = .end,
                  atlas: GlyphAtlas = MetalContext.shared.atlas) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let font = atlas.ctFont(role: role, size: size)
        let attr = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        var line = CTLineCreateWithAttributedString(attr)
        var width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        if let maxWidth, width > maxWidth {
            guard maxWidth > 0 else { return 0 }
            let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
            guard let truncated = CTLineCreateTruncatedLine(line, Double(maxWidth), truncation, ellipsis) else { return 0 }
            line = truncated
            width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            guard width <= maxWidth else { return 0 }
        }
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let startX = centered ? origin.x - width * 0.5 : origin.x
        let baselineY = (origin.y + ascent) * scale

        let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let runAttrs = CTRunGetAttributes(run) as NSDictionary
            let runFont = (runAttrs[kCTFontAttributeName] as! CTFont?) ?? font
            var glyphsBuf = [CGGlyph](repeating: 0, count: count)
            var posBuf = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphsBuf)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &posBuf)
            for i in 0..<count {
                let gxPx = (startX + posBuf[i].x) * scale
                let quarter = Int((gxPx * 4.0).rounded())
                let phase = UInt8(quarter & 3)
                guard let entry = atlas.chromeGlyph(font: runFont, scale: scale,
                                                    glyph: glyphsBuf[i], phase: phase),
                      entry.width > 0 else { continue }
                let x = Float((quarter >> 2) + entry.bearingX)
                let y = Float(Int(baselineY.rounded()) + entry.bearingY)
                appendGlyph(GlyphInstance(
                    rect: SIMD4(x, y, Float(entry.width), Float(entry.height)),
                    uv: entry.uv, color: color.vec
                ), texture: entry.texture, linear: false)
            }
        }
        return width
    }

    /// Shape short labels and passage previews using the font in drawText.
    /// Leave the remainder on the final line for ellipsis at the actual edge.
    public static func wrappedLines(_ text: String, width: CGFloat, size: CGFloat, limit: Int,
                                    role: Typeface = .regular,
                                    atlas: GlyphAtlas = MetalContext.shared.atlas) -> [String] {
        guard !text.isEmpty, width > 0, limit > 0 else { return [] }
        let font = atlas.ctFont(role: role, size: size)
        let label = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let typesetter = CTTypesetterCreateWithAttributedString(label)
        let value = text as NSString
        var lines: [String] = []
        var index = 0
        while index < value.length {
            if lines.count == limit - 1 {
                lines.append(value.substring(from: index).trimmingCharacters(in: .whitespacesAndNewlines))
                break
            }
            let count = CTTypesetterSuggestLineBreak(typesetter, index, width)
            let end = max(index + count, NSMaxRange(value.rangeOfComposedCharacterSequence(at: index)))
            let line = value.substring(with: NSRange(location: index, length: end - index))
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { lines.append(trimmed) }
            index = end
        }
        return lines
    }

    /// Measures single-line text width and baseline ascent in points.
    public static func measureText(_ text: String, role: Typeface = .regular, size: CGFloat,
                            atlas: GlyphAtlas = MetalContext.shared.atlas) -> (width: CGFloat, height: CGFloat, ascent: CGFloat) {
        let font = atlas.ctFont(role: role, size: size)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return (w, ascent + descent, ascent)
    }

    /// Returns the x-offset in points of character index `utf16Offset` in `text`.
    public static func caretX(in text: String, utf16Offset: Int, role: Typeface = .regular, size: CGFloat,
                       atlas: GlyphAtlas = MetalContext.shared.atlas) -> CGFloat {
        let font = atlas.ctFont(role: role, size: size)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        let clamped = min(max(0, utf16Offset), (text as NSString).length)
        return CTLineGetOffsetForStringIndex(line, clamped, nil)
    }

    /// Returns the UTF-16 character offset closest to point `x` in `text`.
    public static func charIndex(in text: String, atX x: CGFloat, role: Typeface = .regular, size: CGFloat,
                          atlas: GlyphAtlas = MetalContext.shared.atlas) -> Int {
        let font = atlas.ctFont(role: role, size: size)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        let idx = CTLineGetStringIndexForPosition(line, CGPoint(x: max(0, x), y: 0))
        return idx == kCFNotFound ? (text as NSString).length : idx
    }
}
