import AppKit
import CoreGraphics
import CoreText
import Foundation
import Metal
import simd

/// Linear-friendly sRGB color tuple matching Ichor's dark palette.
struct RGBA: Equatable, Sendable {
    var r: Float, g: Float, b: Float, a: Float

    init(_ r: Float, _ g: Float, _ b: Float, _ a: Float = 1) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    init(hex: UInt32, alpha: Float = 1) {
        self.r = Float((hex >> 16) & 0xFF) / 255.0
        self.g = Float((hex >> 8) & 0xFF) / 255.0
        self.b = Float(hex & 0xFF) / 255.0
        self.a = alpha
    }

    func opacity(_ alpha: Float) -> RGBA { RGBA(r, g, b, a * alpha) }
    var vec: SIMD4<Float> { SIMD4(r, g, b, a) }

    // Ichor visual identity tokens (matching Views/Theme.swift exactly)
    static let clear = RGBA(0, 0, 0, 0)
    static let white = RGBA(1, 1, 1, 1)
    static let black = RGBA(0, 0, 0, 1)
    static let ink = RGBA(hex: 0x06090C)
    static let chrome = RGBA(hex: 0x111519)
    static let raised = RGBA(hex: 0x1A1F24)
    static let garnet = RGBA(hex: 0xFF354C)
    static let bone = RGBA(hex: 0xDDDAD5)
    static let nightPaper = RGBA(hex: 0x0B0E11)
    static let badgeBg = RGBA(hex: 0x3A0F17)
    static let secondary = RGBA(1, 1, 1, 0.56)
    static let muted = RGBA(hex: 0x96958F)
    static let divider = RGBA(1, 1, 1, 0.10)
    static let borderSubtle = RGBA(1, 1, 1, 0.16)
}

// GPU instance layouts matching MetalContext.shaderSource verbatim.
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

/// Ordered GPU draw commands within a single clipped & translated layer.
enum LayerCommand {
    case rects(Range<Int>)
    case glyphs(Range<Int>, linear: Bool)
    case image(index: Int, texture: MTLTexture)
}

/// Interactive hit target aligned with the presented scene geometry.
struct HitTarget {
    enum Kind {
        case button(id: String)
        case textField(id: String)
        case tab(UUID)
        case closeTab(UUID)
        case groupHeader(UUID)
        case sidebarDivider
        case splitDivider(UUID, axis: Layout.Axis)
        case pane(UUID)
        case documentLink(URL, pane: UUID)
        case documentControl(id: Int, pane: UUID)
        case backdropDismiss
        case scrollArea(id: String)
    }
    var frame: CGRect // window coordinates, top-left origin, points
    var kind: Kind
    var cursor: NSCursor = .arrow
    var tooltip: String = ""
}

/// Accessibility node emitted alongside visual geometry so AX matches the presented frame.
struct A11yNode {
    var id: String
    var role: NSAccessibility.Role
    var subrole: NSAccessibility.Subrole?
    var label: String
    var value: String = ""
    var frame: CGRect // window coordinates, top-left origin, points
    var selected: Bool = false
    var onPress: (@MainActor () -> Void)?
}

/// One retained visual layer (e.g., sidebar, toolbar, pane document, overlay panel).
/// Scrolling a document mutates only `scrollOffset` — no instance rebuilding or layout occurs.
@MainActor final class RetainedLayer {
    var clipRect: CGRect // window points, top-left origin
    var scrollOffset: CGPoint = .zero // device pixels added to all vertex positions in this layer
    var rects: [RectInstance] = []
    var glyphs: [GlyphInstance] = []
    var images: [ImageInstance] = []
    var commands: [LayerCommand] = []
    var hitTargets: [HitTarget] = []
    var a11yNodes: [A11yNode] = []
    var scale: CGFloat

    init(clipRect: CGRect, scale: CGFloat) {
        self.clipRect = clipRect
        self.scale = scale
    }

    func clear(clipRect: CGRect, scale: CGFloat) {
        self.clipRect = clipRect
        self.scale = scale
        scrollOffset = .zero
        rects.removeAll(keepingCapacity: true)
        glyphs.removeAll(keepingCapacity: true)
        images.removeAll(keepingCapacity: true)
        commands.removeAll(keepingCapacity: true)
        hitTargets.removeAll(keepingCapacity: true)
        a11yNodes.removeAll(keepingCapacity: true)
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

    func fillRect(_ frame: CGRect, color: RGBA, radius: CGFloat = 0, borderWidth: CGFloat = 0, borderColor: RGBA = .clear) {
        let s = Float(scale)
        appendRect(RectInstance(
            rect: SIMD4(Float(frame.minX) * s, Float(frame.minY) * s, Float(frame.width) * s, Float(frame.height) * s),
            color0: color.vec, color1: color.vec, borderColor: borderColor.vec,
            params: SIMD4(Float(radius) * s, Float(borderWidth) * s, 0, 0)
        ))
    }

    func fillGradient(_ frame: CGRect, top: RGBA, bottom: RGBA, radius: CGFloat = 0, horizontal: Bool = false) {
        let s = Float(scale)
        appendRect(RectInstance(
            rect: SIMD4(Float(frame.minX) * s, Float(frame.minY) * s, Float(frame.width) * s, Float(frame.height) * s),
            color0: top.vec, color1: bottom.vec, borderColor: .zero,
            params: SIMD4(Float(radius) * s, 0, 0, horizontal ? 1 : 0)
        ))
    }

    func shadow(_ frame: CGRect, color: RGBA, radius: CGFloat, blur: CGFloat, offsetY: CGFloat = 0) {
        let s = Float(scale)
        appendRect(RectInstance(
            rect: SIMD4(Float(frame.minX) * s, Float(frame.minY + offsetY) * s, Float(frame.width) * s, Float(frame.height) * s),
            color0: color.vec, color1: color.vec, borderColor: .zero,
            params: SIMD4(Float(radius) * s, 0, Float(blur) * s, 2)
        ))
    }

    func fillDeviceRect(x: Int, y: Int, w: Int, h: Int, rgb: UInt32, alpha: Float = 1) {
        let c = RGBA(hex: rgb, alpha: alpha).vec
        appendRect(RectInstance(
            rect: SIMD4(Float(x), Float(y), Float(w), Float(h)),
            color0: c, color1: c, borderColor: .zero, params: .zero
        ))
    }

    func appendGlyph(_ inst: GlyphInstance, linear: Bool = false) {
        let idx = glyphs.count
        glyphs.append(inst)
        if case .glyphs(let range, let prevLinear) = commands.last, range.upperBound == idx, prevLinear == linear {
            commands[commands.count - 1] = .glyphs(range.lowerBound..<(idx + 1), linear: linear)
        } else {
            commands.append(.glyphs(idx..<(idx + 1), linear: linear))
        }
    }

    func drawImage(_ texture: MTLTexture, in frame: CGRect, uv: SIMD4<Float> = SIMD4(0, 0, 1, 1),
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

    func drawDeviceImage(_ texture: MTLTexture, x: Int, y: Int, w: Int, h: Int) {
        let idx = images.count
        images.append(ImageInstance(
            rect: SIMD4(Float(x), Float(y), Float(w), Float(h)),
            uv: SIMD4(0, 0, 1, 1), tint: RGBA.white.vec, params: SIMD4(0, 0, 0, 0)
        ))
        commands.append(.image(index: idx, texture: texture))
    }

    func drawIcon(_ name: String, in frame: CGRect, color: RGBA, atlas: GlyphAtlas = MetalContext.shared.atlas) {
        let s = scale
        let sizePx = max(8, Int((min(frame.width, frame.height) * s).rounded()))
        guard let entry = atlas.icon(named: name, sizePx: sizePx), entry.width > 0 else { return }
        let x = Float(frame.midX * s) - Float(entry.width) * 0.5
        let y = Float(frame.midY * s) - Float(entry.height) * 0.5
        appendGlyph(GlyphInstance(
            rect: SIMD4(x.rounded(), y.rounded(), Float(entry.width), Float(entry.height)),
            uv: entry.uv, color: color.vec
        ), linear: false)
    }

    /// Draws single-line shaped text via CoreText + the shared R8Unorm GlyphAtlas. Returns advance width in points.
    @discardableResult
    func drawText(_ text: String, at origin: CGPoint, role: GlyphAtlas.ChromeFontRole = .regular, size: CGFloat,
                  color: RGBA, maxWidth: CGFloat? = nil, centered: Bool = false,
                  atlas: GlyphAtlas = MetalContext.shared.atlas) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let font = atlas.ctFont(role: role, size: size)
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        var line = CTLineCreateWithAttributedString(attr)
        var width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        if let maxWidth, width > maxWidth, maxWidth > 12 {
            let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [.font: font]))
            if let truncated = CTLineCreateTruncatedLine(line, Double(maxWidth), .end, ellipsis) {
                line = truncated
                width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            }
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
                guard let entry = atlas.chromeGlyph(font: runFont, role: role, sizePt: size, scale: scale,
                                                    glyph: glyphsBuf[i], phase: phase),
                      entry.width > 0 else { continue }
                let x = Float((quarter >> 2) + entry.bearingX)
                let y = Float(Int(baselineY.rounded()) + entry.bearingY)
                appendGlyph(GlyphInstance(
                    rect: SIMD4(x, y, Float(entry.width), Float(entry.height)),
                    uv: entry.uv, color: color.vec
                ), linear: false)
            }
        }
        return width
    }

    /// Measures single-line text width and baseline ascent in points.
    static func measureText(_ text: String, role: GlyphAtlas.ChromeFontRole = .regular, size: CGFloat,
                            atlas: GlyphAtlas = MetalContext.shared.atlas) -> (width: CGFloat, height: CGFloat, ascent: CGFloat) {
        let font = atlas.ctFont(role: role, size: size)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return (w, ascent + descent, ascent)
    }

    /// Returns the x-offset in points of character index `utf16Offset` in `text`.
    static func caretX(in text: String, utf16Offset: Int, role: GlyphAtlas.ChromeFontRole = .regular, size: CGFloat,
                       atlas: GlyphAtlas = MetalContext.shared.atlas) -> CGFloat {
        let font = atlas.ctFont(role: role, size: size)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let clamped = min(max(0, utf16Offset), (text as NSString).length)
        return CTLineGetOffsetForStringIndex(line, clamped, nil)
    }

    /// Returns the UTF-16 character offset closest to point `x` in `text`.
    static func charIndex(in text: String, atX x: CGFloat, role: GlyphAtlas.ChromeFontRole = .regular, size: CGFloat,
                          atlas: GlyphAtlas = MetalContext.shared.atlas) -> Int {
        let font = atlas.ctFont(role: role, size: size)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let idx = CTLineGetStringIndexForPosition(line, CGPoint(x: max(0, x), y: 0))
        return idx == kCFNotFound ? (text as NSString).length : idx
    }
}
