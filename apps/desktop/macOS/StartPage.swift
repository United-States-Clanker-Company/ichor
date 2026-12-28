import AVFoundation
import SwiftUI

struct StartPage: View {
    let browser: Browser
    @State private var overEntry = false
    @State private var recent: [HistoryEntry] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                Backdrop(reduceMotion: reduceMotion).scaledToFill()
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

enum EtchingPlayback: Equatable {
    case still, paused, playing

    struct Viewer: Equatable {
        var visible: Bool
        var reduceMotion: Bool
    }

    static func forViewer(_ viewer: Viewer, failed: Bool) -> EtchingPlayback {
        if failed || viewer.reduceMotion { return .still }
        return viewer.visible ? .playing : .paused
    }

    static func shared(for viewers: [Viewer], failed: Bool) -> EtchingPlayback {
        if failed { return .still }
        if viewers.isEmpty { return .paused }
        if viewers.contains(where: { $0.visible && !$0.reduceMotion }) { return .playing }
        if viewers.contains(where: { !$0.reduceMotion }) { return .paused }
        return .still
    }
}

/// The etching, decoded once off the main thread and scaled by the GPU, with its looping animation layered on top.
@MainActor enum Etching {
    static let url = Bundle.main.url(forResource: "Pass", withExtension: "jpg")
    static let videoURL = Bundle.main.url(forResource: "Pass", withExtension: "mp4")
    static let size: CGSize = {
        guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? Double, let height = facts[kCGImagePropertyPixelHeight] as? Double else { return CGSize(width: 1, height: 1) }
        return CGSize(width: width, height: height)
    }()
    private static let cache = NSCache<NSString, CGImage>()
    private static let viewers = NSHashTable<BackdropView>.weakObjects()
    private static var player: AVQueuePlayer?
    private static var looper: AVPlayerLooper?
    private static var playerStatus: NSKeyValueObservation?
    private static var looperStatus: NSKeyValueObservation?
    private static var videoFailed = false

    static var decoded: CGImage? { cache.object(forKey: "etching") }
    static var isPlaying: Bool { (player?.rate ?? 0) > 0 }
    static var hasPlayer: Bool { player != nil }

    private static var release: Task<Void, Never>?

    /// Frees the decoded picture, 16 MB, and video player once start pages have been out of sight for a while.
    static func scheduleRelease() {
        guard release == nil, activeViewers.isEmpty, decoded != nil || player != nil else { return }
        release = Task {
            defer { release = nil }
            guard (try? await Task.sleep(for: .seconds(20))) != nil else { return }
            guard activeViewers.isEmpty else { return }
            cache.removeAllObjects()
            releasePlayer()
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

    private static var activeViewers: [BackdropView] {
        viewers.allObjects.filter { $0.window != nil }
    }

    fileprivate static func register(_ view: BackdropView) {
        release?.cancel()
        viewers.add(view)
        syncPlayback()
    }

    fileprivate static func unregister(_ view: BackdropView) {
        viewers.remove(view)
        syncPlayback()
    }

    fileprivate static func syncPlayback() {
        let live = activeViewers
        let unavailable = videoFailed || videoURL == nil
        let state = EtchingPlayback.shared(for: live.map(\.playbackInput), failed: unavailable)
        switch state {
        case .still:
            releasePlayer()
        case .paused:
            player?.pause()
            if live.isEmpty { scheduleRelease() }
        case .playing:
            release?.cancel()
            ensurePlayer()
            player?.play()
        }
        for view in live {
            let mode = EtchingPlayback.forViewer(view.playbackInput, failed: unavailable)
            view.apply(player: mode == .still ? nil : player, mode: mode)
        }
    }

    private static func ensurePlayer() {
        guard player == nil, !videoFailed, let videoURL else { return }
        let queue = AVQueuePlayer()
        queue.isMuted = true
        queue.preventsDisplaySleepDuringVideoPlayback = false
        let template = AVPlayerItem(url: videoURL)
        let loop = AVPlayerLooper(player: queue, templateItem: template)
        player = queue
        looper = loop
        playerStatus = queue.observe(\.status, options: [.new]) { player, _ in
            if player.status == .failed { Task { @MainActor in Self.handleFailure() } }
        }
        looperStatus = loop.observe(\.status, options: [.new]) { looper, _ in
            if looper.status == .failed { Task { @MainActor in Self.handleFailure() } }
        }
    }

    private static func handleFailure() {
        videoFailed = true
        syncPlayback()
    }

    private static func releasePlayer() {
        playerStatus = nil
        looperStatus = nil
        player?.pause()
        looper?.disableLooping()
        player?.removeAllItems()
        looper = nil
        player = nil
    }
}

@MainActor private final class BackdropView: NSView {
    var reduceMotion = false { didSet { if reduceMotion != oldValue { Etching.syncPlayback() } } }
    private let videoLayer = AVPlayerLayer()
    private var readyWatch: NSKeyValueObservation?
    private var windowWatches: [NSObjectProtocol] = []
    private var appWatches: [NSObjectProtocol] = []
    private var mode: EtchingPlayback = .still

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resize
        layer?.backgroundColor = .black
        videoLayer.videoGravity = .resizeAspectFill
        videoLayer.opacity = 0
        layer?.addSublayer(videoLayer)
        // `load` also cancels a pending release.
        layer?.contents = Etching.decoded
        Task { [weak self] in self?.layer?.contents = await Etching.load() }
        readyWatch = videoLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.updateVisibility() }
        }
        let center = NotificationCenter.default
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            appWatches.append(center.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.sync() }
            })
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    var playbackInput: EtchingPlayback.Viewer {
        guard let window else { return .init(visible: false, reduceMotion: reduceMotion) }
        let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible) && !NSApp.isHidden
        return .init(visible: visible, reduceMotion: reduceMotion)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default
        for watch in windowWatches { center.removeObserver(watch) }
        windowWatches.removeAll()
        if newWindow == nil {
            videoLayer.player = nil
            Etching.unregister(self)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            let center = NotificationCenter.default
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification, NSWindow.didBecomeKeyNotification] {
                windowWatches.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.sync() }
                })
            }
            Etching.register(self)
        } else {
            Etching.syncPlayback()
        }
    }

    func tearDown() {
        readyWatch = nil
        let center = NotificationCenter.default
        for watch in windowWatches + appWatches { center.removeObserver(watch) }
        windowWatches.removeAll()
        appWatches.removeAll()
        videoLayer.player = nil
        Etching.unregister(self)
    }

    func apply(player: AVQueuePlayer?, mode: EtchingPlayback) {
        self.mode = mode
        if videoLayer.player !== player { videoLayer.player = player }
        updateVisibility()
    }

    private func sync() { Etching.syncPlayback() }

    private func updateVisibility() {
        let show = mode != .still && videoLayer.player != nil && videoLayer.isReadyForDisplay
        let target: Float = show ? 1 : 0
        guard videoLayer.opacity != target else { return }
        CATransaction.begin()
        if !show {
            CATransaction.setDisableActions(true)
        } else {
            CATransaction.setAnimationDuration(0.25)
        }
        videoLayer.opacity = target
        CATransaction.commit()
    }
}

private struct Backdrop: NSViewRepresentable {
    let reduceMotion: Bool

    func makeNSView(context: Context) -> BackdropView {
        let view = BackdropView()
        view.reduceMotion = reduceMotion
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: BackdropView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: Etching.size)
    }

    func updateNSView(_ view: BackdropView, context: Context) {
        view.reduceMotion = reduceMotion
    }

    static func dismantleNSView(_ view: BackdropView, coordinator: ()) {
        view.tearDown()
    }
}
