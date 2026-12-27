import AppKit

// Run swift Icon.swift in the output directory, then iconutil -c icns Ichor.iconset.
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    let values = [16, 8, 0].map { CGFloat(hex >> $0 & 255) / 255 } + [alpha]
    return CGColor(colorSpace: rgb, components: values)!
}

func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)!
}

func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
extension CGMutablePath {
    func start(_ x: CGFloat, _ y: CGFloat) { move(to: point(x, y)) }
    func curve(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        addCurve(to: point(x, y), control1: point(a, b), control2: point(c, d))
    }
}
extension CGContext {
    func behind(_ path: CGPath, _ draw: () -> Void) {
        saveGState()
        addPath(path)
        clip(using: .evenOdd)
        draw()
        restoreGState()
    }
    func wash(_ colors: [Int], _ start: CGPoint, _ end: CGPoint) {
        drawLinearGradient(gradient(colors.map { color($0) }), start: start, end: end,
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    func glow(_ hex: Int, _ alpha: CGFloat, _ center: CGPoint, _ r: CGFloat) {
        drawRadialGradient(gradient([color(hex, alpha), color(hex, alpha * 0.5), color(hex, 0)]),
                           startCenter: center, startRadius: 0, endCenter: center, endRadius: r, options: [])
    }
    func border(_ path: CGPath, _ hex: Int, _ alpha: CGFloat, _ width: CGFloat) {
        addPath(path)
        setStrokeColor(color(hex, alpha))
        setLineWidth(width)
        strokePath()
    }
    func shape(_ path: CGPath, _ fill: CGColor) {
        addPath(path)
        setFillColor(fill)
        fillPath(using: .evenOdd)
    }
}

func drawDrop(_ c: CGContext, onTile: Bool) {
    let silhouette = CGMutablePath()
    silhouette.start(495, 30)
    silhouette.curve(504, 14, 520, 14, 529, 30)
    silhouette.curve(653, 256, 883, 416, 883, 636)
    silhouette.curve(883, 835, 728, 1002, 512, 1002)
    silhouette.curve(296, 1002, 141, 835, 141, 636)
    silhouette.curve(141, 416, 371, 256, 495, 30)
    silhouette.closeSubpath()
    let cut = CGMutablePath()
    cut.addEllipse(in: CGRect(x: 481, y: 294, width: 152, height: 152))
    cut.start(399, 542)
    cut.curve(511, 433, 643, 479, 584, 630)
    cut.curve(555, 705, 491, 796, 641, 729)
    cut.curve(598, 811, 495, 879, 432, 818)
    cut.curve(356, 743, 550, 505, 399, 542)
    cut.closeSubpath()
    let mark = CGMutablePath()
    mark.addPath(silhouette)
    mark.addPath(cut)
    if onTile {
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -18), blur: 35, color: color(0x000000, 0.85))
        c.shape(mark, color(0x120409))
        c.restoreGState()
    }
    c.behind(mark) {
        c.wash([0xff7176, 0xff253f, 0xe00534, 0xb00131, 0x640428], point(340, 140), point(716, 936))
        c.glow(0xff8b6c, 0.8, point(275, 304), 318)
        c.glow(0x63001d, 0.82, point(232, 858), 380)
        c.glow(0xf90035, 0.95, point(844, 716), 320)
        let fold = CGMutablePath()
        fold.start(538, -20)
        fold.curve(850, 475, 67, 617, 424, 1042)
        fold.curve(795, 1092, 996, 754, 921, 393)
        fold.closeSubpath()
        c.behind(fold) {
            c.wash([0xff1c32, 0xc20123, 0x91001e, 0x59021f], point(455, 282), point(761, 945))
            c.glow(0xff2040, 0.96, point(807, 500), 319)
            c.glow(0xff3551, 0.84, point(610, 1080), 326)
        }
        let curl = CGMutablePath()
        curl.start(311, 987)
        curl.curve(587, 994, 953, 621, 712, 225)
        curl.curve(1100, 485, 953, 1162, 311, 987)
        c.behind(curl) {
            c.wash([0xff4a4e, 0xff002b, 0xa30736, 0x740425], point(714, 391), point(804, 974))
        }
        c.border(silhouette, 0xff99a0, 0.18, 10)
        c.border(cut, 0xff7086, 0.35, 8)
        let gleam = CGMutablePath()
        gleam.start(502, 72)
        gleam.curve(399, 247, 179, 434, 187, 623)
        gleam.curve(218, 412, 452, 218, 502, 72)
        c.behind(gleam) {
            c.glow(0xffedf1, 0.78, point(313, 345), 318)
        }
    }
}

func drawTile(_ c: CGContext) {
    let tile = CGMutablePath()
    tile.start(512, 101)
    tile.addLine(to: point(644, 101))
    tile.curve(862, 101, 923, 162, 923, 380)
    tile.addLine(to: point(923, 644))
    tile.curve(923, 862, 862, 923, 644, 923)
    tile.addLine(to: point(380, 923))
    tile.curve(162, 923, 101, 862, 101, 644)
    tile.addLine(to: point(101, 380))
    tile.curve(101, 162, 162, 101, 380, 101)
    tile.closeSubpath()
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: color(0, 0.36))
    c.shape(tile, color(0x101116))
    c.restoreGState()
    c.behind(tile) {
        c.wash([0x38373f, 0x1a191f, 0x0a090e], point(349, 98), point(591, 907))
        c.glow(0x6e172b, 0.33, point(489, 528), 411)
        c.border(tile, 0xffffff, 0.12, 6)
        c.border(tile, 0x000000, 0.4, 2)
    }
    c.translateBy(x: 512, y: 502)
    c.scaleBy(x: 0.62, y: 0.62)
    c.translateBy(x: -512, y: -512)
    drawDrop(c, onTile: true)
}

func save(_ path: String, size: Int, tile: Bool) throws {
    let n = max(1024, size * 2)
    func context(_ n: Int) -> CGContext {
        CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 4*n,
                  space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }
    let c = context(n)
    c.translateBy(x: 0, y: CGFloat(n))
    c.scaleBy(x: CGFloat(n)/1024, y: -CGFloat(n)/1024)
    if tile { drawTile(c) } else { drawDrop(c, onTile: false) }
    let out = context(size)
    out.interpolationQuality = .high
    out.draw(c.makeImage()!, in: CGRect(x: 0, y: 0, width: size, height: size))
    let png = NSBitmapImageRep(cgImage: out.makeImage()!).representation(using: .png, properties: [:])!
    try png.write(to: URL(fileURLWithPath: path))
}
try FileManager.default.createDirectory(atPath: "Ichor.iconset", withIntermediateDirectories: true)
try save("Mark.png", size: 1024, tile: false)
try save("Tile.png", size: 1024, tile: true)
for side in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let suffix = scale == 1 ? "" : "@2x"
        try save("Ichor.iconset/icon_\(side)x\(side)\(suffix).png", size: side * scale, tile: true)
    }
}
