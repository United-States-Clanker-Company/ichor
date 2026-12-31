import CoreGraphics
import Foundation
import IchorCore
import IchorMetal
import IchorReader
import IchorUI
import Metal

/// Verifies deterministic pixel equivalence between Bloodletter's CPU software renderer
/// (`Scene.band` and `Bloodletter render`) and Ichor's direct Metal renderer (`BloodletterScene`
/// + `MetalRenderer` + `GlyphAtlas`) on fixed fonts, viewports and scale factors.
@main struct VerifyMetalParity {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        guard args.count >= 5 else {
            fatalError("Usage: verify_metal_parity READER BLOODLETTER FONTS_DIR CORPUS_DIR EXAMPLES_DIR")
        }
        let readerURL = URL(fileURLWithPath: args[1])
        let bloodletterURL = URL(fileURLWithPath: args[2])
        let fontsDir = URL(fileURLWithPath: args[3])
        let corpusDir = URL(fileURLWithPath: args[4])
        let examplesDir = URL(fileURLWithPath: args[5])

        let fonts = try DocumentRenderer.Fonts.bundled(in: fontsDir)
        let metalRenderer = MetalRenderer()

        // 1. Compare Bloodletter document corpus: CPU Scene.band vs Metal GPU Scene
        let docs = ["article-short", "docs-page", "code-docs", "table-prose", "lists-nested", "quotes", "headings", "inline-mix"]
        var worstMaxDiff = 0
        var worstMeanDiff = 0.0
        for name in docs {
            let docData = try Data(contentsOf: corpusDir.appendingPathComponent("\(name).json"))
            let doc = try PageDocument.validated(docData)
            let dr = try DocumentRenderer(helper: readerURL, fonts: fonts)
            defer { Task { await dr.close() } }
            try await dr.open(doc)
            let style = DocumentRenderer.Style(width: 704, scale: 2, colors: DocumentRenderer.Colors(
                paper: "#0B0E11", ink: "#DDDAD5", muted: "#96958F", link: "#FF7D8B", rule: "#2C3238",
                codeInk: "#DDDAD5", codePaper: "#161B20", mark: "#5A2530"))
            let layout = try await dr.layout(style)
            let rows = min(1600, layout.pixelHeight)
            let cpuImage = try await dr.band(of: layout, top: 0, rows: rows)
            let gpuScene = try await dr.gpuScene(of: layout, top: 0, rows: rows)

            let session = UUID()
            let layer = RetainedLayer(clipRect: CGRect(x: 0, y: 0, width: Double(layout.pixelWidth) / 2.0, height: Double(rows) / 2.0), scale: 2.0)
            gpuScene.populate(layer: layer, session: session, originPx: .zero, scrollYPx: 0, viewportHeightPx: rows, pictures: [:])
            guard let gpuBGRA = metalRenderer.renderOffscreenBGRA(layers: [layer], width: layout.pixelWidth, height: rows,
                                                                  clearColor: RGBA(hex: gpuScene.paperRGB)) else {
                fatalError("Metal offscreen render failed for \(name)")
            }
            MetalContext.shared.atlas.evict(session: session)

            guard let cpuData = cpuImage.dataProvider?.data as Data? else { fatalError("No CPU pixels") }
            let count = layout.pixelWidth * rows
            var maxDiff = 0
            var sumDiff = 0
            var exactPixels = 0
            cpuData.withUnsafeBytes { cRaw in
                gpuBGRA.withUnsafeBytes { gRaw in
                    let c = cRaw.bindMemory(to: UInt8.self)
                    let g = gRaw.bindMemory(to: UInt8.self)
                    for i in 0..<count {
                        let cr = Int(c[i * 3]), cg = Int(c[i * 3 + 1]), cb = Int(c[i * 3 + 2])
                        let gb = Int(g[i * 4]), gg = Int(g[i * 4 + 1]), gr = Int(g[i * 4 + 2])
                        let dr = abs(cr - gr), dg = abs(cg - gg), db = abs(cb - gb)
                        let m = max(dr, max(dg, db))
                        if m == 0 { exactPixels += 1 }
                        if m > maxDiff { maxDiff = m }
                        sumDiff += dr + dg + db
                    }
                }
            }
            let meanDiff = Double(sumDiff) / Double(count * 3)
            let exactPct = Double(exactPixels) / Double(count) * 100.0
            print(String(format: "doc %-14s %4dx%-4d  maxDiff=%d/255  meanDiff=%.6f  exact=%.3f%%  glyphs=%d masks=%d",
                         (name as NSString).utf8String!, layout.pixelWidth, rows, maxDiff, meanDiff, exactPct,
                         gpuScene.glyphs.count, gpuScene.newMasks.count))
            worstMaxDiff = max(worstMaxDiff, maxDiff)
            worstMeanDiff = max(worstMeanDiff, meanDiff)
            // Tolerance: integer (u*(255-a)+o*a+127)/255 vs GPU float blend differs by at most 1 LSB (1/255)
            precondition(maxDiff <= 1, "\(name): GPU vs CPU max channel diff \(maxDiff) exceeded 1/255 tolerance")
        }

        // 2. Compare classic Bloodletter HTML fixtures: `Bloodletter render 960` vs `Bloodletter scene 960`
        let classic = Renderer(executable: bloodletterURL)
        for sample in ["field", "solar", "orbit"] {
            let html = try Data(contentsOf: examplesDir.appendingPathComponent("\(sample).html"))
            let cpuImg = try await classic.render(html, width: 960)
            let gpuScene = try await classic.scene(html, width: 960)
            let session = UUID()
            let layer = RetainedLayer(clipRect: CGRect(x: 0, y: 0, width: Double(gpuScene.pixelWidth), height: Double(gpuScene.pixelHeight)), scale: 1.0)
            gpuScene.populate(layer: layer, session: session, originPx: .zero, scrollYPx: 0, viewportHeightPx: gpuScene.pixelHeight, pictures: [:])
            guard let gpuBGRA = metalRenderer.renderOffscreenBGRA(layers: [layer], width: gpuScene.pixelWidth, height: gpuScene.pixelHeight,
                                                                  clearColor: RGBA(hex: gpuScene.paperRGB)) else {
                fatalError("Metal render failed for \(sample)")
            }
            MetalContext.shared.atlas.evict(session: session)
            guard let cpuData = cpuImg.dataProvider?.data as Data? else { fatalError("No CPU pixels") }
            let count = gpuScene.pixelWidth * gpuScene.pixelHeight
            var maxDiff = 0
            cpuData.withUnsafeBytes { cRaw in
                gpuBGRA.withUnsafeBytes { gRaw in
                    let c = cRaw.bindMemory(to: UInt8.self)
                    let g = gRaw.bindMemory(to: UInt8.self)
                    for i in 0..<count {
                        let m = max(abs(Int(c[i * 3]) - Int(g[i * 4 + 2])),
                                    max(abs(Int(c[i * 3 + 1]) - Int(g[i * 4 + 1])), abs(Int(c[i * 3 + 2]) - Int(g[i * 4]))))
                        if m > maxDiff { maxDiff = m }
                    }
                }
            }
            print(String(format: "html %-13s %4dx%-4d  maxDiff=%d/255  (0 = bit-exact)",
                         (sample as NSString).utf8String!, gpuScene.pixelWidth, gpuScene.pixelHeight, maxDiff))
            precondition(maxDiff == 0, "\(sample): classic HTML fixture GPU output must be bit-exact (got maxDiff=\(maxDiff))")
        }

        print(String(format: "PASS Metal GPU vs Bloodletter CPU parity verified (worstMaxDiff=%d/255, worstMeanDiff=%.6f)", worstMaxDiff, worstMeanDiff))
    }
}
