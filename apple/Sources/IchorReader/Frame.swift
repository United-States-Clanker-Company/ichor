import CoreGraphics
import Foundation
import IchorCore
import IchorMetal

extension ReaderPage: ReadingSession {}

/// Retained Bloodletter scene for a local HTML fixture rendered directly on Metal.
public struct Frame: Identifiable, LocalFrame {
    public init(page: LocalPage, scene: BloodletterScene) {
        self.page = page
        self.scene = scene
    }

    @MainActor public func close() { MetalContext.shared.atlas.evict(session: id) }

    public let id = UUID()
    public let page: LocalPage
    public let scene: BloodletterScene

    public var width: Int { scene.pixelWidth }
    public var height: Int { scene.pixelHeight }

    @MainActor public func renderImage() -> CGImage? {
        let renderer = MetalRenderer()
        let layer = RetainedLayer(clipRect: CGRect(x: 0, y: 0, width: Double(width), height: Double(height)), scale: 1.0)
        scene.populate(layer: layer, session: id, originPx: .zero, scrollYPx: 0, viewportHeightPx: height, pictures: [:])
        let image = renderer.renderOffscreen(layers: [layer], width: width, height: height, clearColor: RGBA(hex: scene.paperRGB))
        MetalContext.shared.atlas.evict(session: id)
        return image
    }
}
