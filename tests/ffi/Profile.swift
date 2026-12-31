import Darwin
import Foundation
import IchorCore
import IchorMetal
import IchorReader

extension ReaderTest {
    // Time preparation of the commands independently of GPU execution and presentation.
    static func profile(fonts: DocumentRenderer.Fonts, corpus: URL) async throws {
        let atlas = MetalContext.shared.atlas
        func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e3 }
        for name in ["article-short", "article-long"] {
            let file = corpus.appendingPathComponent(name + ".json")
            let page = try PageDocument.validated(Data(contentsOf: file))
            let reader = try makeReader(fonts)
            let session = UUID()
            try await reader.open(page)
            let start = now()
            let layout = try await reader.layout(.init(width: 390, scale: 3, margin: 20))
            let laidOut = now()
            let scene = try await reader.gpuScene(of: layout)
            print(name, "layout", laidOut - start, "us, GPU scene", now() - laidOut, "us")
            let rows = min(1800, layout.pixelHeight)
            let frame = CGRect(x: 0, y: 0, width: 390, height: CGFloat(rows) / 3)
            let layer = RetainedLayer(clipRect: frame, scale: 3)
            precondition(atlas.reset())
            let before = atlas.uploadCount
            var samples: [Double] = []
            for i in 0..<1024 {
                let top = 16 * i % max(1, layout.pixelHeight - rows)
                layer.clear(clipRect: frame, scale: 3)
                let start = now()
                scene.populate(layer: layer, session: session, originPx: .zero, scrollYPx: top,
                               viewportHeightPx: rows, pictures: [:])
                let time = now() - start
                if i == 0 { print(name, "first", time, "us", atlas.uploadCount - before, "initial uploads") }
                if i >= 24 { samples.append(time) }
            }
            samples.sort()
            print(name, scene.glyphs.count, "glyphs", atlas.uploadCount - before, "uploads in 1024 viewports,",
                  "p50", samples[500], "p95", samples[950], "us")
            await reader.close()
            atlas.evict(session: session)
        }
    }

    // Run in a fresh process so the atlas and GPU validation do not affect session costs.
    static func profileLifetimes(fonts: DocumentRenderer.Fonts, corpus: URL) async throws {
        let small = try PageDocument.validated(Data(contentsOf: corpus.appendingPathComponent("article-short.json")))
        let large = try PageDocument.validated(Data(contentsOf: corpus.appendingPathComponent("article-long.json")))
        func render(_ iteration: Int) async throws {
            let renderer = try makeReader(fonts)
            try await renderer.open(iteration % 10 == 0 ? large : small)
            let layout = try await renderer.layout(.init(width: iteration % 2 == 0 ? 390 : 520, scale: 3, margin: 20))
            let scene = try await renderer.gpuScene(of: layout)
            precondition(!scene.glyphs.isEmpty)
            await renderer.close()
        }
        for iteration in 0...500 {
            if iteration > 0 { try await render(iteration) }
            guard iteration == 1 || iteration % 50 == 0 else { continue }
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            precondition(status == KERN_SUCCESS)
            print("sessions", iteration, "footprint", info.phys_footprint, "resident", info.resident_size,
                  "peak resident", info.resident_size_peak, "bytes")
        }
    }
}
