import Foundation
import Metal
import QuartzCore

/// Immutable, device-specific state that can compile before the first view exists.
/// Swift's once-only static initialization also handles a synchronous first draw.
struct MetalPipelines: Sendable {
    static let shared = MetalPipelines()

    let device: MTLDevice
    let rect: MTLRenderPipelineState
    let glyph: MTLRenderPipelineState
    let image: MTLRenderPipelineState
    #if targetEnvironment(simulator)
    let deviceMs: Double
    let libraryMs: Double
    let shaderMs: Double
    #endif

    private static func pipeline(_ library: any MTLLibrary, _ vs: String, _ fs: String) -> MTLRenderPipelineDescriptor {
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: vs)
        desc.fragmentFunction = library.makeFunction(name: fs)
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        desc.colorAttachments[0].sourceAlphaBlendFactor = .one
        desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return desc
    }

    private static var archiveURL: URL? {
        #if targetEnvironment(simulator)
        // MTLLoader has no simulator architecture for binary archives. Under
        // validation, serializing one aborts the process before it can throw.
        return nil
        #else
        guard ProcessInfo.processInfo.environment["MTL_SHADER_VALIDATION"] == nil else { return nil }
        let directory = URL.cachesDirectory.appending(path: Bundle.main.bundleIdentifier ?? "IchorMetal")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: "shaders-v2.metallib")
        #endif
    }

    private init() {
        #if targetEnvironment(simulator)
        let began = CACurrentMediaTime()
        #endif
        guard let device = MTLCreateSystemDefaultDevice() else {
            fatalError("Ichor requires a Metal-capable GPU.")
        }
        self.device = device
        #if targetEnvironment(simulator)
        let created = CACurrentMediaTime()
        #endif

        let archiveURL = Self.archiveURL
        var binaryArchive: MTLBinaryArchive?
        if let url = archiveURL, FileManager.default.fileExists(atPath: url.path) {
            let desc = MTLBinaryArchiveDescriptor()
            desc.url = url
            binaryArchive = try? device.makeBinaryArchive(descriptor: desc)
        }

        let library: MTLLibrary
        do {
            if let url = Bundle.main.url(forResource: "Ichor", withExtension: "metallib"),
               let compiled = try? device.makeLibrary(URL: url) {
                library = compiled
            } else {
                // SwiftPM embeds the same source for standalone clients and
                // hosts built without the optional offline Metal compiler.
                let source = String(decoding: PackageResources.Ichor_metal, as: UTF8.self)
                library = try device.makeLibrary(source: source, options: nil)
            }
        } catch {
            fatalError("Failed to compile Ichor Metal shaders: \(error)")
        }

        #if targetEnvironment(simulator)
        libraryMs = (CACurrentMediaTime() - created) * 1_000
        #endif

        func makePSO(_ label: String, _ vs: String, _ fs: String) -> MTLRenderPipelineState {
            let desc = Self.pipeline(library, vs, fs)
            desc.label = label
            if let binaryArchive { desc.binaryArchives = [binaryArchive] }
            do {
                return try device.makeRenderPipelineState(descriptor: desc)
            } catch {
                fatalError("Failed to create Metal pipeline \(vs)/\(fs): \(error)")
            }
        }

        self.rect = makePSO("Ichor.RectPSO", "ichor_rect_vs", "ichor_rect_fs")
        self.glyph = makePSO("Ichor.GlyphPSO", "ichor_glyph_vs", "ichor_glyph_fs")
        self.image = makePSO("Ichor.ImagePSO", "ichor_image_vs", "ichor_image_fs")
        #if targetEnvironment(simulator)
        deviceMs = (created - began) * 1_000
        shaderMs = (CACurrentMediaTime() - created) * 1_000
        #endif

        if binaryArchive == nil, let url = archiveURL {
            Task.detached(priority: .utility) { [device, library] in
                guard let arch = try? device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor()) else { return }
                for (vs, fs) in [("ichor_rect_vs", "ichor_rect_fs"), ("ichor_glyph_vs", "ichor_glyph_fs"), ("ichor_image_vs", "ichor_image_fs")] {
                    let desc = Self.pipeline(library, vs, fs)
                    try? arch.addRenderPipelineFunctions(descriptor: desc)
                }
                try? arch.serialize(to: url)
            }
        }
    }
}
