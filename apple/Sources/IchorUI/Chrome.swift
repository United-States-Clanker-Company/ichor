import CoreGraphics
import Foundation
import IchorMetal
import Metal

public extension Typeface {
    static let gothic = Typeface.named("GrenzeGotisch-Regular")
}

/// Shared visual controls. Hosts own their frames, input and accessibility.
@MainActor public extension RetainedLayer {
    @discardableResult
    func wordmark(in frame: CGRect, size: CGFloat, dropHeight: CGFloat, gap: CGFloat) -> CGRect {
        let measure = Self.measureText("Ichor", role: .gothic, size: size)
        let drop = MetalArtwork.texture(named: "Mark")
        let dropWidth = dropHeight * (drop.map { CGFloat($0.width) / CGFloat($0.height) } ?? 0.57)
        let width = dropWidth + gap + measure.width
        let x = frame.midX - width / 2
        if let drop {
            let rect = CGRect(x: x, y: frame.midY - dropHeight / 2, width: dropWidth, height: dropHeight)
            shadow(rect.insetBy(dx: dropWidth * 0.15, dy: dropHeight * 0.12), color: RGBA.garnet.opacity(0.22),
                   radius: dropWidth / 2, blur: dropHeight * 0.25)
            drawImage(drop, in: rect)
        }
        let origin = CGPoint(x: x + dropWidth + gap, y: frame.midY - measure.height / 2 - size * 0.067)
        drawText("Ichor", at: CGPoint(x: origin.x, y: origin.y + 3), role: .gothic, size: size, color: RGBA.black.opacity(0.65))
        drawText("Ichor", at: origin, role: .gothic, size: size, color: .bone)
        return CGRect(x: x, y: frame.minY, width: width, height: frame.height)
    }

    func siteBadge(_ url: URL?, in rect: CGRect, dimmed: Bool = false) {
        let alpha: Float = dimmed ? 0.62 : 1
        if url == nil, let texture = MetalArtwork.texture(named: "Mark") {
            let h = rect.height - 2
            let w = h * CGFloat(texture.width) / CGFloat(texture.height)
            drawImage(texture, in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h), opacity: alpha)
            return
        }
        fillRect(rect, color: RGBA.badgeBg.opacity(alpha), radius: rect.height * 0.2)
        let host = url?.host?.replacingOccurrences(of: "www.", with: "", options: .anchored) ?? ""
        if url?.scheme != "ichor", let ch = host.first(where: { $0.isLetter || $0.isNumber }) {
            drawText(String(ch).uppercased(), at: CGPoint(x: rect.midX, y: rect.minY - 1),
                     role: .gothic, size: rect.height * 0.85, color: RGBA.bone.opacity(alpha), centered: true)
        } else {
            drawIcon("doc.text", in: rect.insetBy(dx: 3, dy: 3), color: RGBA.bone.opacity(alpha))
        }
    }

    func tabBackground(in frame: CGRect, selected: Bool, visible: Bool = false, highlighted: Bool = false) {
        let color: RGBA = selected ? .raised : visible ? .chrome : highlighted ? RGBA.white.opacity(0.06) : .clear
        if color.a > 0 { fillRect(frame, color: color, radius: min(12, frame.height * 0.22)) }
        if selected {
            let h = frame.height * 0.56
            fillRect(CGRect(x: frame.minX + 1, y: frame.midY - h / 2, width: 2.5, height: h), color: .garnet, radius: 1.25)
        }
    }

    func toolButton(_ icon: String, in frame: CGRect, inset: CGFloat, highlighted: Bool, enabled: Bool = true,
                    tint: RGBA = RGBA.white.opacity(0.88), opacity: Float = 1) {
        if enabled && highlighted { fillRect(frame, color: RGBA.white.opacity(0.09 * opacity), radius: min(14, frame.height / 4)) }
        drawIcon(icon, in: frame.insetBy(dx: inset, dy: inset), color: (enabled ? tint : RGBA.white.opacity(0.30)).opacity(opacity))
    }

    func addressBackground(_ rect: CGRect, focused: Bool, radius: CGFloat, progress: Double? = nil,
                           fill: RGBA = RGBA(hex: 0x14171A), border: RGBA = RGBA.white.opacity(0.3)) {
        fillRect(rect, color: fill, radius: radius, borderWidth: 1, borderColor: focused ? .garnet : border)
        if let progress {
            let width = max(8, (rect.width - 28) * CGFloat(min(1, max(0.05, progress))))
            fillRect(CGRect(x: rect.minX + 14, y: rect.maxY - 2, width: width, height: 2), color: .garnet, radius: 1)
        }
    }
}
