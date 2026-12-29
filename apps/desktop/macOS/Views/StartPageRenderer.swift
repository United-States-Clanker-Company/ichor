import AppKit
import Foundation
import Metal
import simd

enum Sample: String, CaseIterable {
    case field, solar, orbit

    var url: URL? { Bundle.main.url(forResource: rawValue, withExtension: "html", subdirectory: "Examples") }
    var address: String { "ichor://examples/" + rawValue + ".html" }

    var title: String {
        switch self {
        case .field: "After the Last Train"
        case .solar: "Solar Silence"
        case .orbit: "Blue Orbit"
        }
    }
}

/// Renders Ichor's animated Start Page directly through Metal, matching the exact visual identity
/// (animated Pass.mp4 etching backdrop, ruby drop Mark, Grenze Gotisch Ichor wordmark, search pill,
/// file-open link, and etched sample cards or recently read pages).
@MainActor enum StartPageRenderer {
    static func render(into layer: RetainedLayer, rect: CGRect, browser: Browser, recent: [HistoryEntry],
                       hoveredID: String?, reduceMotion: Bool, scrollY: CGFloat, onAssetReady: @escaping @MainActor () -> Void) {
        let compact = rect.width < 600
        let condensed = compact || rect.height < 520

        // 1. Animated Pass.mp4 / Pass.jpg etching backdrop (aspect-fill, top-aligned)
        layer.fillRect(rect, color: .black)
        if let tex = Etching.currentTexture(reduceMotion: reduceMotion, onReady: onAssetReady) {
            let tw = CGFloat(tex.width), th = CGFloat(tex.height)
            let imgAspect = tw / max(1, th)
            let viewAspect = rect.width / max(1, rect.height)
            let uv: SIMD4<Float>
            if viewAspect > imgAspect {
                let visH = Float(imgAspect / viewAspect)
                uv = SIMD4(0, 0, 1, min(1, visH))
            } else {
                let visW = Float(viewAspect / imgAspect)
                let pad = (1.0 - visW) * 0.5
                uv = SIMD4(pad, 0, 1.0 - pad, 1)
            }
            layer.drawImage(tex, in: rect, uv: uv, cornerRadius: 0, opacity: 1, premultiplied: false)
        }

        // 2. Dark readability vignette gradient matching SwiftUI StartPage
        let shadeAlpha: Float = compact ? 0.76 : 0.62
        let y28 = rect.minY + rect.height * 0.28
        let y52 = rect.minY + rect.height * 0.52
        let y78 = rect.minY + rect.height * 0.78
        layer.fillGradient(CGRect(x: rect.minX, y: y28, width: rect.width, height: y52 - y28),
                           top: RGBA(0, 0, 0, 0), bottom: RGBA(0, 0, 0, shadeAlpha))
        layer.fillRect(CGRect(x: rect.minX, y: y52, width: rect.width, height: y78 - y52),
                       color: RGBA(0, 0, 0, shadeAlpha))
        layer.fillGradient(CGRect(x: rect.minX, y: y78, width: rect.width, height: rect.maxY - y78),
                           top: RGBA(0, 0, 0, shadeAlpha), bottom: RGBA(0, 0, 0, 0.15))

        // 3. Centered content column
        let maxW: CGFloat = compact ? 482 : 682
        let padX: CGFloat = compact ? 20 : 40
        let colW = min(maxW, max(200, rect.width - padX * 2))
        let colX = rect.minX + (rect.width - colW) * 0.5

        let markH: CGFloat = condensed ? 51 : 80
        let titleSize: CGFloat = condensed ? 68 : 106
        let headerH: CGFloat = condensed ? 72 : 112
        let entryTop: CGFloat = condensed ? 18 : 27
        let sectionTop: CGFloat = condensed ? 24 : 56
        let cardsH: CGFloat = recent.isEmpty ? (compact ? 210 : 145) : CGFloat(recent.count) * 62
        let totalH = headerH + entryTop + 55 + 32 + sectionTop + 28 + cardsH
        var y = rect.minY + max(condensed ? 18 : 36, (rect.height - totalH) * 0.5) - scrollY

        // 4. Mark + "Ichor" Grenze Gotisch wordmark
        let titleMeasure = RetainedLayer.measureText("Ichor", role: .gothic, size: titleSize)
        let markTex = MetalArtwork.texture(named: "Mark")
        let markAspect = markTex.map { CGFloat($0.width) / max(1, CGFloat($0.height)) } ?? 0.65
        let markW = markH * markAspect
        let gap: CGFloat = condensed ? 4 : 6
        let groupW = markW + gap + titleMeasure.width
        let groupX = rect.midX - groupW * 0.5

        if let markTex {
            let markRect = CGRect(x: groupX, y: y + (headerH - markH) * 0.5, width: markW, height: markH)
            layer.shadow(markRect, color: RGBA.garnet.opacity(0.28), radius: 10, blur: 14)
            layer.drawImage(markTex, in: markRect)
        }
        let titleY = y + (headerH - titleMeasure.height) * 0.5 - (condensed ? 4 : 8)
        let titlePos = CGPoint(x: groupX + markW + gap, y: titleY)
        layer.drawText("Ichor", at: CGPoint(x: titlePos.x, y: titlePos.y + 3), role: .gothic, size: titleSize, color: RGBA.black.opacity(0.65))
        layer.drawText("Ichor", at: titlePos, role: .gothic, size: titleSize, color: RGBA.bone)
        layer.a11yNodes.append(A11yNode(id: "start.title", role: .staticText, subrole: NSAccessibility.Subrole(rawValue: "AXHeading"),
                                        label: "Ichor", value: "Ichor",
                                        frame: CGRect(x: groupX, y: y, width: groupW, height: headerH)))
        y += headerH + entryTop

        // 5. Search / address entry pill
        let entryW = min(488, colW)
        let entryRect = CGRect(x: rect.midX - entryW * 0.5, y: y, width: entryW, height: 55)
        let overEntry = hoveredID == "start.entry"
        layer.shadow(entryRect, color: RGBA.black.opacity(0.6), radius: 15, blur: 14, offsetY: 6)
        layer.fillRect(entryRect, color: RGBA(hex: overEntry ? 0x24292E : 0x14171A), radius: 15,
                       borderWidth: 1, borderColor: overEntry ? .garnet : RGBA.white.opacity(0.30))
        layer.drawIcon("magnifyingglass", in: CGRect(x: entryRect.minX + 18, y: entryRect.midY - 9, width: 18, height: 18), color: .garnet)
        layer.drawText("Search or enter an address", at: CGPoint(x: entryRect.minX + 48, y: entryRect.minY + 18),
                       role: .medium, size: 16, color: .white, maxWidth: entryW - 110)
        if rect.width >= 400 {
            let badgeRect = CGRect(x: entryRect.maxX - 56, y: entryRect.midY - 12, width: 38, height: 24)
            layer.fillRect(badgeRect, color: RGBA.white.opacity(0.09), radius: 6)
            layer.drawText("⌘ L", at: CGPoint(x: badgeRect.midX, y: badgeRect.minY + 4), role: .medium, size: 13, color: RGBA.white.opacity(0.85), centered: true)
        }
        layer.hitTargets.append(HitTarget(frame: entryRect, kind: .button(id: "start.entry"), cursor: .pointingHand))
        layer.a11yNodes.append(A11yNode(id: "start.entry", role: .button, label: "Search or enter an address", frame: entryRect) {
            Commands.run("go.location", in: browser)
        })
        y += 55 + 12

        // 6. "or open a file, or drop one here"
        let fileLabel = "or open a file, or drop one here"
        let fileW = RetainedLayer.measureText(fileLabel, role: .regular, size: 14).width
        let fileRect = CGRect(x: rect.midX - fileW * 0.5 - 6, y: y, width: fileW + 12, height: 24)
        layer.drawText(fileLabel, at: CGPoint(x: rect.midX, y: y + 2), role: .regular, size: 14,
                       color: hoveredID == "start.file" ? .white : RGBA.white.opacity(0.9), centered: true)
        layer.hitTargets.append(HitTarget(frame: fileRect, kind: .button(id: "start.file"), cursor: .pointingHand))
        layer.a11yNodes.append(A11yNode(id: "start.file", role: .button, label: fileLabel, frame: fileRect) {
            browser.chooseFile()
        })
        y += 24 + sectionTop

        // 7. Section header ("Sample pages" or "Recently read")
        let secTitle = recent.isEmpty ? "Sample pages" : "Recently read"
        layer.drawText(secTitle, at: CGPoint(x: colX, y: y), role: .semibold, size: 15, color: .white)
        if !recent.isEmpty {
            let histText = "Search history  ⌘Y"
            let hw = RetainedLayer.measureText(histText, role: .regular, size: 13).width
            let hr = CGRect(x: colX + colW - hw, y: y, width: hw, height: 20)
            layer.drawText(histText, at: CGPoint(x: hr.minX, y: y + 1), role: .regular, size: 13, color: .bone)
            layer.hitTargets.append(HitTarget(frame: hr, kind: .button(id: "start.history"), cursor: .pointingHand))
        }
        y += 28

        // 8. Sample cards OR Recent buttons
        if recent.isEmpty {
            if compact {
                for sample in Sample.allCases {
                    let cardRect = CGRect(x: colX, y: y, width: colW, height: 58)
                    let over = hoveredID == "sample.\(sample.rawValue)"
                    let imgRect = CGRect(x: cardRect.minX, y: cardRect.minY + 3, width: 86, height: 52)
                    if let tex = MetalArtwork.texture(named: sample.rawValue) {
                        layer.drawImage(tex, in: imgRect, cornerRadius: 7)
                    }
                    layer.fillRect(imgRect, color: .clear, radius: 7, borderWidth: 1.25,
                                   borderColor: over ? .garnet : RGBA.white.opacity(0.76))
                    layer.drawText(sample.title, at: CGPoint(x: imgRect.maxX + 12, y: cardRect.midY - 9),
                                   role: .medium, size: 15, color: .white, maxWidth: colW - 130)
                    layer.drawIcon("arrow.up.right", in: CGRect(x: cardRect.maxX - 18, y: cardRect.midY - 8, width: 15, height: 15), color: RGBA.white.opacity(0.9))
                    layer.hitTargets.append(HitTarget(frame: cardRect, kind: .button(id: "sample.\(sample.rawValue)"), cursor: .pointingHand))
                    layer.a11yNodes.append(A11yNode(id: "sample.\(sample.rawValue)", role: .button, label: sample.title, frame: cardRect) {
                        if let u = sample.url { browser.open(u) }
                    })
                    y += 70
                }
            } else {
                let cardGap: CGFloat = 18
                let cardW = (colW - cardGap * 2) / 3
                let imgH = cardW * 0.60
                for (idx, sample) in Sample.allCases.enumerated() {
                    let cx = colX + CGFloat(idx) * (cardW + cardGap)
                    let imgRect = CGRect(x: cx, y: y, width: cardW, height: imgH)
                    let cardRect = CGRect(x: cx, y: y, width: cardW, height: imgH + 30)
                    let over = hoveredID == "sample.\(sample.rawValue)"
                    if let tex = MetalArtwork.texture(named: sample.rawValue) {
                        layer.drawImage(tex, in: imgRect, cornerRadius: 12)
                    }
                    layer.fillRect(imgRect, color: .clear, radius: 12, borderWidth: 1.25,
                                   borderColor: over ? .garnet : RGBA.white.opacity(0.76))
                    layer.drawText(sample.title, at: CGPoint(x: cx + 2, y: imgRect.maxY + 9),
                                   role: .medium, size: 15, color: .white, maxWidth: cardW - 22)
                    layer.drawIcon("arrow.up.right", in: CGRect(x: cx + cardW - 16, y: imgRect.maxY + 10, width: 14, height: 14), color: RGBA.white.opacity(0.9))
                    layer.hitTargets.append(HitTarget(frame: cardRect, kind: .button(id: "sample.\(sample.rawValue)"), cursor: .pointingHand))
                    layer.a11yNodes.append(A11yNode(id: "sample.\(sample.rawValue)", role: .button, label: sample.title, frame: cardRect) {
                        if let u = sample.url { browser.open(u) }
                    })
                }
            }
        } else {
            for (idx, entry) in recent.prefix(3).enumerated() {
                let rowRect = CGRect(x: colX, y: y, width: colW, height: 54)
                let id = "recent.\(idx)"
                let over = hoveredID == id
                layer.fillRect(rowRect, color: RGBA(hex: over ? 0x24292E : 0x101316, alpha: 0.94), radius: 12,
                               borderWidth: 1, borderColor: over ? .garnet : RGBA.white.opacity(0.16))
                let badge = CGRect(x: rowRect.minX + 12, y: rowRect.midY - 17, width: 34, height: 34)
                layer.fillRect(badge, color: .badgeBg, radius: 6)
                let letter = entry.site.first.map { String($0).uppercased() } ?? ""
                layer.drawText(letter, at: CGPoint(x: badge.midX, y: badge.minY + 3), role: .gothic, size: 22, color: .bone, centered: true)
                let titleText = entry.title.isEmpty ? entry.url.absoluteString : entry.title
                layer.drawText(titleText, at: CGPoint(x: badge.maxX + 14, y: rowRect.minY + 10), role: .medium, size: 14, color: .white, maxWidth: colW - 76)
                let detail = "\(entry.site) · \(entry.date.formatted(.relative(presentation: .named)))"
                layer.drawText(detail, at: CGPoint(x: badge.maxX + 14, y: rowRect.minY + 29), role: .regular, size: 12, color: RGBA.white.opacity(0.65), maxWidth: colW - 76)
                layer.hitTargets.append(HitTarget(frame: rowRect, kind: .button(id: id), cursor: .pointingHand))
                y += 62
            }
        }
    }
}
