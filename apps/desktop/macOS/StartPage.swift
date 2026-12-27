import SwiftUI

struct StartPage: View {
    let browser: Browser
    @State private var overOpen = false

    var body: some View {
        GeometryReader { area in
            let compact = area.size.width < 600
            let condensed = compact || area.size.height < 520
            let samples = compact ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 18))
            ScrollView {
                VStack(spacing: 0) {
                    HStack(spacing: condensed ? 4 : 6) {
                        Artwork(name: "Mark").scaledToFit()
                            .frame(height: condensed ? 51 : 80)
                            .shadow(color: .red.opacity(0.24), radius: 14)
                            .accessibilityHidden(true)
                        Text("Ichor")
                            .font(.custom("GrenzeGotisch-Regular", fixedSize: condensed ? 68 : 106))
                            .fixedSize()
                            .foregroundStyle(LinearGradient(colors: [.white, Color(hex: 0xDDDAD5), Color(hex: 0x989899)],
                                                           startPoint: .top, endPoint: .bottom))
                            .offset(y: condensed ? -7 : -11)
                            .accessibilityAddTraits(.isHeader)
                    }
                    .frame(height: condensed ? 72 : 112)
                    .shadow(color: .black, radius: 10)

                    openFile(showShortcut: area.size.width >= 400)
                        .padding(.top, condensed ? 18 : 27)
                    Text("or drop a file on this page")
                        .font(.system(size: 14)).shadow(color: .black, radius: 3)
                        .padding(.top, 12)
                    Text("Sample pages").font(.system(size: 15, weight: .semibold))
                        .shadow(color: .black, radius: 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, condensed ? 24 : 56).padding(.bottom, 15)
                    samples {
                        ForEach(Sample.allCases, id: \.self) { sample in
                            SampleButton(sample: sample, compact: compact) {
                                guard let url = sample.url
                                else { browser.message = "This sample is missing from the app."; return }
                                browser.open(url)
                            }
                        }
                    }
                }
                .frame(maxWidth: compact ? 482 : 682)
                .padding(.horizontal, compact ? 20 : 40).padding(.vertical, condensed ? 18 : 36)
                .frame(maxWidth: .infinity, minHeight: area.size.height)
            }
            .background {
                Backdrop().scaledToFill()
                    .frame(width: area.size.width, height: area.size.height, alignment: .top)
                    .clipped()
                    .overlay {
                        let shade = Color.black.opacity(compact ? 0.76 : 0.62)
                        LinearGradient(colors: [.clear, .black.opacity(0.24), shade, shade, .clear],
                                       startPoint: .init(x: 0.5, y: 0.28), endPoint: .bottom)
                    }
                    .accessibilityHidden(true).allowsHitTesting(false)
            }
        }
    }

    private func openFile(showShortcut: Bool) -> some View {
        Button { browser.chooseFile() } label: {
            HStack(spacing: 14) {
                Image(systemName: "folder").font(.system(size: 17, weight: .medium)).foregroundStyle(Color.garnet)
                Text("Open a local HTML file").font(.system(size: 16, weight: .medium))
                    .lineLimit(1).minimumScaleFactor(0.85).layoutPriority(1)
                Spacer(minLength: 0)
                if showShortcut {
                    Text("⌘ O").font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 19).frame(maxWidth: 488).frame(height: 55)
            .background(Color(hex: overOpen ? 0x24292E : 0x14171A), in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(overOpen ? Color.garnet : .white.opacity(0.3)))
            .shadow(color: .black.opacity(0.6), radius: 14, y: 6)
        }
        .buttonStyle(.plain).onHover { overOpen = $0 }
    }
}

private struct SampleButton: View {
    let sample: Sample
    let compact: Bool
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        let card = compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 10))
        let border = RoundedRectangle(cornerRadius: compact ? 7 : 12)
        Button(action: open) {
            card {
                Artwork(name: sample.rawValue).scaledToFit()
                    .frame(width: compact ? 86 : nil)
                    .clipShape(border)
                    .overlay(border.strokeBorder(hovered ? Color.garnet : .white.opacity(0.76), lineWidth: 1.25))
                    .accessibilityHidden(true)
                HStack {
                    Text(sample.title).font(.system(size: 15, weight: .medium))
                    Spacer(minLength: 2)
                    Image(systemName: "arrow.up.right").font(.system(size: 13, weight: .medium))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 2).shadow(color: .black, radius: 3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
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

// Keep the decoded background only while the start page is visible.
private struct Backdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        if let url = Bundle.main.url(forResource: "Pass", withExtension: "jpg") {
            view.image = NSImage(contentsOf: url)
            view.image?.cacheMode = .never
        }
        view.imageScaling = .scaleAxesIndependently
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: nsView.image?.size ?? .zero)
    }

    func updateNSView(_ view: NSImageView, context: Context) {}
}
