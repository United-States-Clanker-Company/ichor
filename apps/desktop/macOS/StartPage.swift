import SwiftUI

struct StartPage: View {
    let browser: Browser
    @State private var hover: Sample?
    @State private var overOpen = false

    var body: some View {
        GeometryReader { area in
            let compact = area.size.width < 600
            let samples = compact ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 18))
            let card = compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 10))
            ScrollView {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        BrandMark().frame(width: 62, height: 78)
                            .shadow(color: .red.opacity(0.24), radius: 24)
                        Text("Ichor").font(.system(size: 73, weight: .semibold, design: .serif)).tracking(-3)
                    }
                    Button { browser.chooseFile() } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "folder").font(.system(size: 17, weight: .medium)).foregroundStyle(Color.rose)
                            Text("Open a local HTML file").font(.system(size: 16, weight: .medium))
                                .lineLimit(1).minimumScaleFactor(0.85).layoutPriority(1)
                            Spacer(minLength: 0)
                            if area.size.width >= 400 {
                                Text("⌘ O").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 7).padding(.vertical, 4)
                                    .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                        .padding(.horizontal, 19).frame(maxWidth: 482).frame(height: 55)
                        .background(Color(hex: overOpen ? 0x30282F : 0x242229), in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(overOpen ? Color.rose.opacity(0.65) : .white.opacity(0.15)))
                        .shadow(color: .black.opacity(0.22), radius: 16, y: 6)
                    }
                    .buttonStyle(.plain).onHover { overOpen = $0 }.padding(.top, compact ? 20 : 31)
                    Text("or drop a file on this page").font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 12)
                    Text("Sample pages").font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, compact ? 30 : 56).padding(.bottom, 15)
                    samples {
                        ForEach(Sample.allCases, id: \.self) { sample in
                            Button {
                                guard let url = sample.url
                                else { browser.message = "This sample is missing from the app."; return }
                                browser.open(url)
                            } label: {
                                card {
                                    Cover(sample: sample).aspectRatio(2.05, contentMode: .fit)
                                        .frame(width: compact ? 86 : nil)
                                        .clipShape(RoundedRectangle(cornerRadius: 13))
                                        .overlay(RoundedRectangle(cornerRadius: 13).stroke(.white.opacity(hover == sample ? 0.5 : 0.1)))
                                    HStack {
                                        Text(sample.title).font(.system(size: 14, weight: .medium))
                                        Spacer()
                                        Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(hover == sample ? .white : .secondary)
                                    }.padding(.horizontal, 3)
                                }
                            }
                            .buttonStyle(.plain).onHover { hover = $0 ? sample : nil }
                        }
                    }
                }
                .frame(maxWidth: compact ? 482 : 738).padding(.horizontal, compact ? 20 : 40).padding(.vertical, compact ? 20 : 36)
                .frame(maxWidth: .infinity, minHeight: area.size.height)
            }
        }
        .background {
            ZStack {
                Color(hex: 0x101014)
                RadialGradient(colors: [Color(hex: 0x37151F), .clear], center: .init(x: 0.5, y: 0.07),
                               startRadius: 0, endRadius: 560)
                Canvas { ctx, size in
                    let w = size.width, h = size.height
                    for i in 0..<50 {
                        let t = CGFloat(i) / 49
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: h * (0.03 + t * 0.47)))
                        path.addCurve(to: CGPoint(x: w, y: h * (0.47 - t * 0.4)),
                                      control1: CGPoint(x: w * 0.33, y: h * (0.62 - t * 0.52)),
                                      control2: CGPoint(x: w * 0.72, y: h * (0.08 + t * 0.45)))
                        ctx.stroke(path, with: .linearGradient(Gradient(colors: [.rose.opacity(0.24), .clear, .clear, .rose.opacity(0.27)]),
                                                               startPoint: .zero, endPoint: CGPoint(x: w, y: 0)), lineWidth: 0.6)
                    }
                }
            }
        }
    }
}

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

private struct Cover: View {
    let sample: Sample

    var body: some View {
        Canvas { ctx, size in
            ctx.scaleBy(x: size.width / 240, y: size.height / 120)
            let sky: [UInt32] = switch sample {
            case .field: [0x103336, 0x398078, 0xE1DC9E]
            case .solar: [0xBE3B39, 0xFF8349, 0xFFD382]
            case .orbit: [0x161638, 0x423B86, 0x857BE8]
            }
            func wash(_ colors: [UInt32], _ y: CGFloat, _ end: CGFloat) -> GraphicsContext.Shading {
                .linearGradient(Gradient(colors: colors.map { Color(hex: $0) }),
                                startPoint: CGPoint(x: 0, y: y), endPoint: CGPoint(x: 0, y: end))
            }
            func oval(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: x-r, y: y-r, width: r*2, height: r*2))
            }
            func ridge(_ base: Double, _ seed: Double, _ color: UInt32, _ amplitude: Double) {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: 120))
                for x in stride(from: 0.0, through: 240, by: 2) {
                    let n = sin(x / 37 + seed) + 0.38 * sin(x / 14 + seed) + 0.1 * cos(x / 2.6 + seed)
                    path.addLine(to: CGPoint(x: x, y: base + amplitude * n))
                }
                path.addLine(to: CGPoint(x: 240, y: 120))
                ctx.fill(path, with: .color(Color(hex: color)))
            }
            ctx.fill(Path(CGRect(x: 0, y: 0, width: 240, height: 120)), with: wash(sky, 0, 110))
            if sample != .solar {
                for i in 0..<100 {
                    let x = (i * 173 + i * i * 31) % 241
                    let y = (i * 71 + i * i * 3) % 113
                    ctx.fill(oval(CGFloat(x), CGFloat(y), i % 14 == 0 ? 0.95 : 0.43), with: .color(.white.opacity(0.75)))
                }
            }
            switch sample {
            case .field:
                ctx.fill(oval(161, 38, 21), with: .color(Color(hex: 0xFFFADB)))
                ridge(72, 2, 0x347069, 14)
                ridge(84, 5, 0x17504B, 12)
                let ink = GraphicsContext.Shading.color(Color(hex: 0x0B292C))
                ctx.fill(Path(CGRect(x: 0, y: 87, width: 240, height: 4)), with: ink)
                for i in stride(from: 10, through: 240, by: 24) {
                    ctx.fill(Path(CGRect(x: i, y: 90, width: 3, height: 30)), with: ink)
                }
                for i in 0..<4 {
                    ctx.fill(Path(roundedRect: CGRect(x: 55 + 31*i, y: 78, width: 30, height: 10), cornerRadius: 2), with: ink)
                    for j in 0..<5 {
                        ctx.fill(Path(CGRect(x: 58 + 31*i + j*5, y: 81, width: 3, height: 3)), with: .color(Color(hex: 0xFFE790)))
                    }
                }
                ridge(110, 4, 0x081F24, 12)
                for i in 0..<24 {
                    let x: CGFloat = i < 12 ? CGFloat(i) * 5 : 240 - CGFloat(i-12) * 4
                    let h: CGFloat = 28 + CGFloat((i * 23) % 30) + abs(x - 116) / 4
                    var pine = Path()
                    pine.move(to: CGPoint(x: x-11, y: 120))
                    pine.addLine(to: CGPoint(x: x, y: 120-h))
                    pine.addLine(to: CGPoint(x: x+11, y: 120))
                    ctx.fill(pine, with: ink)
                }
            case .solar:
                ctx.fill(oval(102, 58, 38), with: wash([0xFFFDC5, 0xFFD56E], 26, 82))
                for i in 0..<5 {
                    ctx.fill(Path(CGRect(x: 60, y: 56 + CGFloat(i)*6, width: 84, height: 1.3 + CGFloat(i)*0.5)), with: .color(Color(hex: 0xFF944F)))
                }
                ridge(78, 5, 0xE45D39, 11)
                ridge(83, 1, 0xBA4034, 12)
                ridge(97, 4, 0x7B2833, 17)
                ridge(111, 5.9, 0x401A2A, 14)
            case .orbit:
                ctx.translateBy(x: 124, y: 61)
                ctx.rotate(by: .degrees(-20))
                let ring = Path(ellipseIn: CGRect(x: -97, y: -17, width: 194, height: 34))
                ctx.stroke(ring, with: .color(.white.opacity(0.55)), lineWidth: 4)
                let planet = oval(0, 0, 44)
                ctx.fill(planet, with: .radialGradient(Gradient(colors: [Color(hex: 0xD6F5FF), Color(hex: 0x828BFF), Color(hex: 0x352D84), Color(hex: 0x18194F)]), center: CGPoint(x: -18, y: -42), startRadius: 0, endRadius: 82))
                ctx.fill(oval(66, -16, 7), with: wash([0xFCE1FA, 0x8062CD], -23, -11))
                ctx.clip(to: Path(CGRect(x: -103, y: 0, width: 206, height: 30)))
                ctx.stroke(ring, with: .color(Color(hex: 0xEBC5FB)), lineWidth: 4)
                ctx.stroke(Path(ellipseIn: CGRect(x: -103, y: -21, width: 206, height: 42)), with: .color(.white.opacity(0.62)), lineWidth: 1)
            }
        }
    }
}
