import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal

/// Pure-Metal artwork and animated etching video texture provider.
/// Decodes Pass.jpg into a cached MTLTexture and pulls Pass.mp4 video frames zero-copy via
/// AVPlayerItemVideoOutput + CVMetalTextureCache. Zero AVPlayerLayer, zero SwiftUI.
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

@MainActor enum MetalArtwork {
    private static var textures: [String: MTLTexture] = [:]

    static func texture(named name: String) -> MTLTexture? {
        if let cached = textures[name] { return cached }
        guard let img = Bundle.main.image(forResource: name),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let tex = MetalContext.shared.makeTexture(from: cg) else { return nil }
        textures[name] = tex
        return tex
    }
}

@MainActor enum Etching {
    static let url = Bundle.main.url(forResource: "Pass", withExtension: "jpg")
    static let videoURL = Bundle.main.url(forResource: "Pass", withExtension: "mp4")
    static let size: CGSize = {
        guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? Double,
              let height = facts[kCGImagePropertyPixelHeight] as? Double else { return CGSize(width: 1, height: 1) }
        return CGSize(width: width, height: height)
    }()

    private static var stillTexture: MTLTexture?
    private static var loadingStill = false
    private static var player: AVQueuePlayer?
    private static var looper: AVPlayerLooper?
    private static var videoOutput: AVPlayerItemVideoOutput?
    private static var currentCVTexture: CVMetalTexture?
    private static var currentVideoTexture: MTLTexture?
    private static var playerStatus: NSKeyValueObservation?
    private static var looperStatus: NSKeyValueObservation?
    private static var itemWatch: NSKeyValueObservation?
    private static var videoFailed = false
    private static var viewers: [ObjectIdentifier: EtchingPlayback.Viewer] = [:]
    private static var releaseTask: Task<Void, Never>?

    static var isPlaying: Bool { (player?.rate ?? 0) > 0 }
    static var hasPlayer: Bool { player != nil }
    static var stillReady: MTLTexture? { stillTexture }
    static var hasVideoFrame: Bool { currentVideoTexture != nil }
    static var isMuted: Bool { player?.isMuted ?? true }
    static var preventsDisplaySleep: Bool { player?.preventsDisplaySleepDuringVideoPlayback ?? false }
    static var currentTimeSeconds: Double { player?.currentTime().seconds ?? -1.0 }

    static func setViewer(_ id: ObjectIdentifier, viewer: EtchingPlayback.Viewer?) {
        if let viewer {
            releaseTask?.cancel()
            viewers[id] = viewer
        } else {
            viewers[id] = nil
        }
        syncPlayback()
    }

    static func scheduleRelease() {
        guard releaseTask == nil, viewers.isEmpty, stillTexture != nil || player != nil else { return }
        releaseTask = Task {
            defer { releaseTask = nil }
            guard (try? await Task.sleep(for: .seconds(20))) != nil else { return }
            guard viewers.isEmpty else { return }
            stillTexture = nil
            releasePlayer()
        }
    }

    static func ensureStill(onReady: @escaping @MainActor () -> Void) {
        if stillTexture != nil || loadingStill { return }
        guard let url else { return }
        loadingStill = true
        Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
                await MainActor.run { loadingStill = false }
                return
            }
            await MainActor.run {
                loadingStill = false
                stillTexture = MetalContext.shared.makeTexture(from: cg)
                onReady()
            }
        }
    }

    /// Returns the live video frame texture (zero-copy via CVMetalTextureCache) if playing and
    /// ready, or falls back to the decoded Pass.jpg still texture.
    static func currentTexture(reduceMotion: Bool, onReady: @escaping @MainActor () -> Void) -> MTLTexture? {
        ensureStill(onReady: onReady)
        guard !reduceMotion, !videoFailed, player != nil, let output = videoOutput,
              let cache = MetalContext.shared.videoTextureCache else {
            return stillTexture
        }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        if output.hasNewPixelBuffer(forItemTime: itemTime),
           let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) {
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil,
                                                                   .bgra8Unorm, w, h, 0, &cvTex)
            if status == kCVReturnSuccess, let cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) {
                currentCVTexture = cvTex
                currentVideoTexture = mtlTex
            }
        }
        return currentVideoTexture ?? stillTexture
    }

    private static func syncPlayback() {
        let live = Array(viewers.values)
        let unavailable = videoFailed || videoURL == nil
        let state = EtchingPlayback.shared(for: live, failed: unavailable)
        switch state {
        case .still:
            releasePlayer()
        case .paused:
            player?.pause()
            if live.isEmpty { scheduleRelease() }
        case .playing:
            releaseTask?.cancel()
            ensurePlayer()
            player?.play()
        }
    }

    private static func ensurePlayer() {
        guard player == nil, !videoFailed, let videoURL else { return }
        let queue = AVQueuePlayer()
        queue.isMuted = true
        queue.preventsDisplaySleepDuringVideoPlayback = false
        let template = AVPlayerItem(url: videoURL)
        let attrs: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        let loop = AVPlayerLooper(player: queue, templateItem: template)
        player = queue
        looper = loop
        videoOutput = out
        attachOutput(to: queue.currentItem)
        itemWatch = queue.observe(\.currentItem, options: [.new]) { q, _ in
            Task { @MainActor in Self.attachOutput(to: q.currentItem) }
        }
        playerStatus = queue.observe(\.status, options: [.new]) { q, _ in
            if q.status == .failed { Task { @MainActor in Self.videoFailed = true; Self.syncPlayback() } }
        }
        looperStatus = loop.observe(\.status, options: [.new]) { l, _ in
            if l.status == .failed { Task { @MainActor in Self.videoFailed = true; Self.syncPlayback() } }
        }
    }

    private static func attachOutput(to item: AVPlayerItem?) {
        guard let item, let out = videoOutput else { return }
        if !item.outputs.contains(out) { item.add(out) }
    }

    private static func releasePlayer() {
        playerStatus = nil
        looperStatus = nil
        itemWatch = nil
        player?.pause()
        looper?.disableLooping()
        player?.removeAllItems()
        looper = nil
        player = nil
        videoOutput = nil
        currentCVTexture = nil
        currentVideoTexture = nil
    }
}
