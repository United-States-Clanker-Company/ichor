import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import IchorMetal
import QuartzCore
import Metal

/// All visible windows share one decoder. A reduced-motion window always
/// displays the still, even when another window is playing the movie.
public enum EtchingPlayback: Equatable {
    case still, paused, playing

    public struct Viewer: Equatable {
        public let visible: Bool
        public let reduceMotion: Bool

        public init(visible: Bool, reduceMotion: Bool) {
            self.visible = visible
            self.reduceMotion = reduceMotion
        }
    }

    public static func forViewer(_ viewer: Viewer, failed: Bool) -> EtchingPlayback {
        if failed || viewer.reduceMotion { return .still }
        return viewer.visible ? .playing : .paused
    }

    public static func shared(for viewers: [Viewer], failed: Bool) -> EtchingPlayback {
        if failed { return .still }
        if viewers.isEmpty { return .paused }
        if viewers.contains(where: { $0.visible && !$0.reduceMotion }) { return .playing }
        if viewers.contains(where: { !$0.reduceMotion }) { return .paused }
        return .still
    }
}

@MainActor public enum MetalArtwork {
    private static var textures: [String: MTLTexture] = [:]

    public static func texture(named name: String) -> MTLTexture? {
        if let cached = textures[name] { return cached }
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let tex = MetalContext.shared.makeTexture(from: cg) else { return nil }
        textures[name] = tex
        return tex
    }
}

@MainActor public enum Etching {
    public static let url = Bundle.main.url(forResource: "Pass", withExtension: "jpg")
    public static let videoURL = Bundle.main.url(forResource: "Pass", withExtension: "mp4")
    public static let size: CGSize = {
        guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? Double,
              let height = facts[kCGImagePropertyPixelHeight] as? Double else { return CGSize(width: 1, height: 1) }
        return CGSize(width: width, height: height)
    }()

    private static var stillTexture: MTLTexture?
    private static var preview: MTLTexture?
    private static var loadingStill: Task<Void, Never>?
    private static var movie: EtchingMovie?
    private static var videoFailed = false
    private static var viewers: [ObjectIdentifier: (state: EtchingPlayback.Viewer, redraw: @MainActor () -> Void)] = [:]
    private static var releaseTask: Task<Void, Never>?

    public static var isPlaying: Bool { (movie?.queue.rate ?? 0) > 0 }
    public static var hasPlayer: Bool { movie != nil }
    public static var stillReady: MTLTexture? { stillTexture }
    public static var hasVideoFrame: Bool { movie?.frame != nil }
    public static var isMuted: Bool { movie?.queue.isMuted ?? true }
    public static var preventsDisplaySleep: Bool { movie?.queue.preventsDisplaySleepDuringVideoPlayback ?? false }
    public static var currentTimeSeconds: Double { movie?.queue.currentTime().seconds ?? -1.0 }

    public static func setViewer(_ id: ObjectIdentifier, viewer: EtchingPlayback.Viewer,
                                 redraw: @escaping @MainActor () -> Void) {
        releaseTask?.cancel()
        releaseTask = nil
        viewers[id] = (viewer, redraw)
        syncPlayback()
    }

    public static func removeViewer(_ id: ObjectIdentifier) {
        viewers[id] = nil
        syncPlayback()
    }

    public static func scheduleRelease() {
        guard releaseTask == nil, viewers.isEmpty, stillTexture != nil || movie != nil || loadingStill != nil else { return }
        releaseTask = Task {
            guard (try? await Task.sleep(for: .seconds(20))) != nil else { return }
            releaseTask = nil
            guard viewers.isEmpty else { return }
            releaseIfHidden()
        }
    }

    private static func ensureStill() {
        guard stillTexture == nil, loadingStill == nil, let url else { return }
        if preview == nil, let small = Bundle.main.url(forResource: "Pass-preview", withExtension: "jpg"),
           let source = CGImageSourceCreateWithURL(small as CFURL, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            preview = MetalContext.shared.makeTexture(from: image)
        }
        loadingStill = Task.detached(priority: .userInitiated) {
            let image = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap {
                CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                loadingStill = nil
                guard let image else { return }
                stillTexture = MetalContext.shared.makeTexture(from: image)
                if stillTexture != nil { preview = nil }
                // Another window can join during decode, or the initiating
                // view can close. Every remaining viewer needs the full still.
                for viewer in viewers.values { viewer.redraw() }
            }
        }
    }

    /// Returns the live video frame texture (zero-copy via CVMetalTextureCache) if playing and
    /// ready, or falls back to the decoded Pass.jpg still texture.
    public static func currentFrame(reduceMotion: Bool, at time: CFTimeInterval = CACurrentMediaTime()) -> FrameTexture? {
        ensureStill()
        if !reduceMotion, let frame = movie?.sample(at: time) {
            return frame
        }
        return (stillTexture ?? preview).map(FrameTexture.init)
    }

    private static func syncPlayback() {
        let live = viewers.values.map(\.state)
        let unavailable = videoFailed || videoURL == nil
        let state = EtchingPlayback.shared(for: live, failed: unavailable)
        switch state {
        case .still:
            releasePlayer()
            if live.isEmpty { scheduleRelease() }
        case .paused:
            movie?.queue.pause()
            if live.isEmpty { scheduleRelease() }
        case .playing:
            releaseTask?.cancel()
            if movie == nil, let videoURL {
                movie = EtchingMovie(url: videoURL) {
                    videoFailed = true
                    syncPlayback()
                }
                if movie == nil { videoFailed = true }
            }
            movie?.queue.play()
        }
    }

    public static func releaseIfHidden() {
        guard !viewers.values.contains(where: { $0.state.visible }) else { return }
        releaseTask?.cancel()
        releaseTask = nil
        loadingStill?.cancel()
        loadingStill = nil
        preview = nil
        stillTexture = nil
        releasePlayer()
    }

    private static func releasePlayer() {
        movie?.stop()
        movie = nil
    }
}

/// The queue, replicas, observations and texture pool share one lifetime.
/// A submitted frame keeps its own reference to the pool until GPU completion.
@MainActor final class EtchingMovie {
    let queue = AVQueuePlayer()
    let looper: AVPlayerLooper
    private let cache: VideoTextureCache
    private var observations: [NSKeyValueObservation] = []
    private var output: AVPlayerItemVideoOutput?
    private(set) var frame: FrameTexture?

    init?(url: URL, onFailure: @escaping @MainActor () -> Void) {
        guard let cache = VideoTextureCache() else { return nil }
        self.cache = cache
        queue.isMuted = true
        queue.preventsDisplaySleepDuringVideoPlayback = false
        looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
        let checkStatus = { @MainActor [weak self] in
            guard let self, !observations.isEmpty else { return }
            if queue.status == .failed || looper.status == .failed { onFailure() }
        }
        observations = [
            queue.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.prepareOutputs() }
            },
            queue.observe(\.status, options: [.initial, .new]) { _, _ in
                Task { @MainActor in checkStatus() }
            },
            looper.observe(\.status, options: [.initial, .new]) { _, _ in
                Task { @MainActor in checkStatus() }
            }
        ]
        prepareOutputs()
    }

    func sample(at time: CFTimeInterval) -> FrameTexture? {
        guard let output else { return frame }
        let itemTime = output.itemTime(forHostTime: time)
        if output.hasNewPixelBuffer(forItemTime: itemTime),
           let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil),
           let next = cache.frame(buffer) {
            frame = next
        }
        return frame
    }

    private func prepareOutputs() {
        guard !observations.isEmpty else { return }
        // AVPlayerLooper copies the template without its outputs. Attach one
        // to each replica while queued so decoding can start before the seam.
        func attach(to item: AVPlayerItem) -> AVPlayerItemVideoOutput {
            if let existing = item.outputs.first as? AVPlayerItemVideoOutput { return existing }
            let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            item.add(out)
            return out
        }
        for item in looper.loopingPlayerItems { _ = attach(to: item) }
        output = queue.currentItem.map(attach)
    }

    func stop() {
        observations.removeAll()
        queue.pause()
        output = nil
        // Clearing the queue alone leaves Core Media timebases registered
        // for each attached output. The looper still owns all replicas here.
        for item in looper.loopingPlayerItems {
            for output in item.outputs { item.remove(output) }
        }
        looper.disableLooping()
        queue.removeAllItems()
        frame = nil
    }
}
