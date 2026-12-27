import SwiftUI

struct StartPage: View {
    let browser: Browser
    @State private var overEntry = false
    @State private var recent: [HistoryEntry] = []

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

                    entry(showShortcut: area.size.width >= 400)
                        .padding(.top, condensed ? 18 : 27)
                    Button { browser.chooseFile() } label: { Text("or open a file, or drop one here").font(.system(size: 14)).shadow(color: .black, radius: 3) }
                        .buttonStyle(.plain).padding(.top, 12)
                    HStack {
                        Text(recent.isEmpty ? "Sample pages" : "Recently read").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        if !recent.isEmpty {
                            Button { Commands.run("recall", in: browser) } label: { Text("Search history  ⌘Y").font(.system(size: 13)) }.buttonStyle(.plain).foregroundStyle(Color.bone)
                        }
                    }
                    .shadow(color: .black, radius: 3)
                    .padding(.top, condensed ? 24 : 56).padding(.bottom, 15)
                    if recent.isEmpty {
                        samples {
                            ForEach(Sample.allCases, id: \.self) { sample in
                                SampleButton(sample: sample, compact: compact) {
                                    guard let url = sample.url
                                    else { browser.message = "This sample is missing from the app."; return }
                                    browser.open(url)
                                }
                            }
                        }
                    } else {
                        VStack(spacing: 8) { ForEach(recent) { entry in RecentButton(entry: entry) { browser.open(entry.url) } } }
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

    private func entry(showShortcut: Bool) -> some View {
        Button { Commands.run("go.location", in: browser) } label: {
            HStack(spacing: 14) {
                Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium)).foregroundStyle(Color.garnet)
                Text("Search or enter an address").font(.system(size: 16, weight: .medium))
                    .lineLimit(1).minimumScaleFactor(0.85).layoutPriority(1)
                Spacer(minLength: 0)
                if showShortcut {
                    Text("⌘ L").font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 19).frame(maxWidth: 488).frame(height: 55)
            .background(Color(hex: overEntry ? 0x24292E : 0x14171A), in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(overEntry ? Color.garnet : .white.opacity(0.3)))
            .shadow(color: .black.opacity(0.6), radius: 14, y: 6)
        }
        .buttonStyle(.plain).onHover { overEntry = $0 }
        .task { recent = await browser.recentlyRead(3) }
    }
}

private struct RecentButton: View {
    let entry: HistoryEntry
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                Text(entry.site.first.map { String($0).uppercased() } ?? "").font(.gothic(22)).foregroundStyle(Color.bone)
                    .frame(width: 34, height: 34).background(Color(hex: 0x3A0F17), in: RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title.isEmpty ? entry.url.absoluteString : entry.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                    Text("\(entry.site) · \(entry.date.formatted(.relative(presentation: .named)))").font(.system(size: 12)).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).frame(height: 54)
            .background(Color(hex: hovered ? 0x24292E : 0x101316).opacity(0.94), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(hovered ? Color.garnet : .white.opacity(0.16)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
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

/// The etching, decoded once off the main thread and scaled by the GPU. The system may drop it when memory is short.
@MainActor enum Etching {
    static let url = Bundle.main.url(forResource: "Pass", withExtension: "jpg")
    static let size: CGSize = {
        guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? Double, let height = facts[kCGImagePropertyPixelHeight] as? Double else { return CGSize(width: 1, height: 1) }
        return CGSize(width: width, height: height)
    }()
    private static let cache = NSCache<NSString, CGImage>()

    static var decoded: CGImage? { cache.object(forKey: "etching") }

    private static var release: Task<Void, Never>?

    /// Frees the decoded picture, 16 MB, once start pages have been out of sight for a while.
    static func scheduleRelease() {
        guard release == nil, decoded != nil else { return }
        release = Task {
            defer { release = nil }
            guard (try? await Task.sleep(for: .seconds(20))) != nil else { return }
            cache.removeAllObjects()
        }
    }

    static func load() async -> CGImage? {
        release?.cancel()
        if let decoded { return decoded }
        guard let url else { return nil }
        let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }.value
        if let image { cache.setObject(image, forKey: "etching") }
        return image
    }
}

private struct Backdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resize
        view.layer?.backgroundColor = .black
        // `load` also cancels a pending release.
        view.layer?.contents = Etching.decoded
        Task { [weak view] in view?.layer?.contents = await Etching.load() }
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: Etching.size)
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
