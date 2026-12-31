#if targetEnvironment(simulator)
import Darwin
import IchorMetal
import IchorUI
import UIKit

/// Opt-in counters for the simulator integration suite. No URLs, search
/// strings, navigation state, screenshots or user identifiers enter the log.
@MainActor final class Performance {
    static let recording = ProcessInfo.processInfo.environment["ICHOR_MEASURE"] == "1" ? Performance() : nil

    private struct Frame: Encodable {
        let layer: String
        let time: Double
        let composition: Double
        let inFlight: Double
        let drawable: Double
        let encode: Double
        let total: Double
        let uploads: UInt64
        var gpu: Double?
        var gpuEnd: Double?
    }

    private struct Checkpoint: Encodable {
        let event: String
        let phase: Int
        let sample: Int
        let time: Double
        let resident: UInt64
        let footprint: UInt64
        let metal: Int
        let resources: Int
        let allocated: Int
        let buffers: Int
        let textures: Int
        let artworkTextures: Int
        let hasArtwork: Bool
        let cpu: Double
        let frames: UInt64
        let uploads: UInt64
    }

    private struct Samples: Encodable {
        var points: [Checkpoint] = []
        var frames: [Frame] = []
        var failedSubmissions: [String: Int] = [:]
        var webScroll: [Double] = []
        var listScroll: [Double] = []
        var layout: [Double] = []
        var etching: Double?
        var fullArtwork: Double?
        var launch: [String: Double] = [:]
        var metalSetup: [String: Double] = [:]
    }

    private let began = CACurrentMediaTime()
    private var phase = 0
    private var sample = 0
    private var idle: Task<Void, Never>?
    private var log = Samples()
    private let resources = NSHashTable<AnyObject>.weakObjects()
    // AVPlayer also lends textures through Core Video. They bypass our
    // allocator, so observe their lifetimes separately without retaining them.
    private let artworkTextures = NSHashTable<AnyObject>(options: [.weakMemory, .objectPointerPersonality])
    private let directory = FileManager.default.temporaryDirectory
    private var capture = ProcessInfo.processInfo.environment["ICHOR_CAPTURE"] == "1"

    var now: Double { (CACurrentMediaTime() - began) * 1_000 }

    func stage(_ step: String) { log.launch[step] = now }

    func trackMetal() {
        let context = MetalContext.shared
        log.metalSetup = context.startup
        context.allocated = { [weak self] resource in self?.resources.add(resource) }
    }

    func mark(_ event: String) {
        guard log.points.count < 2_000 else { return }
        switch event {
        case "reader", "live", "start", "inactive", "background", "address", "panel", "active":
            idle?.cancel()
            phase += 1
        case "layout", "finished":
            idle?.cancel()
            sample += 1
        default: break
        }
        var info = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size) }
        }
        guard result == KERN_SUCCESS else { return }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return }
        func ms(_ time: timeval) -> Double { Double(time.tv_sec) * 1_000 + Double(time.tv_usec) / 1_000 }
        let context = MetalContext.shared
        var buffers = 0, textures = 0, allocated = 0
        let live = resources.allObjects
        for case let item as any MTLResource in live {
            allocated += item.allocatedSize
            if let buffer = item as? any MTLBuffer { buffers += buffer.length }
            if let texture = item as? any MTLTexture {
                textures += texture.width * texture.height * (texture.pixelFormat == .r8Unorm ? 1 : 4)
            }
        }
        log.points.append(Checkpoint(event: event, phase: phase, sample: sample, time: now, resident: info.resident_size, footprint: info.phys_footprint,
                                     metal: context.device.currentAllocatedSize, resources: live.count,
                                     allocated: allocated, buffers: buffers, textures: textures,
                                     artworkTextures: artworkTextures.allObjects.count,
                                     hasArtwork: Etching.hasPlayer || Etching.hasVideoFrame || Etching.stillReady != nil,
                                     cpu: ms(usage.ru_utime) + ms(usage.ru_stime),
                                     frames: context.stats.framesSubmitted, uploads: context.atlas.uploadCount))
        if event == "layout" || event == "finished" {
            idle = Task {
                guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
                mark("settled")
                guard (try? await Task.sleep(for: .milliseconds(1_200))) != nil else { return }
                mark("rest")
            }
        }
    }

    func frame(_ canvas: MetalCanvas, surface: CAMetalLayer, since start: Double) -> Bool {
        let composition = now - start
        let slot = log.frames.count
        let context = MetalContext.shared
        let capturing = capture && canvas is DocumentView && context.startCapture(to: directory.appending(component: "Document.gputrace"))
        if capturing { capture = false }
        let success = canvas.renderer.render(layers: canvas.layers, to: surface, clearColor: canvas.clearColor) { [weak self] first, last in
            guard last >= first, first > 0, last.isFinite else { return }
            Task { @MainActor in
                guard let self, self.log.frames.indices.contains(slot) else { return }
                self.log.frames[slot].gpu = (last - first) * 1_000
                self.log.frames[slot].gpuEnd = (last - self.began) * 1_000
            }
        }
        if capturing { context.stopCapture() }
        let surfaceName = String(describing: type(of: canvas))
        guard success else {
            log.failedSubmissions[surfaceName, default: 0] += 1
            return false
        }
        guard slot < 15_000 else { return true }
        let time = now
        let stats = context.stats
        log.frames.append(Frame(layer: surfaceName, time: time, composition: composition,
                                inFlight: stats.lastInFlightWaitUs / 1_000, drawable: stats.lastDrawableWaitUs / 1_000,
                                encode: stats.lastCpuEncodeUs / 1_000,
                                total: time - start, uploads: stats.totalAtlasUploads))
        return true
    }

    func artwork(_ texture: MTLTexture) {
        artworkTextures.add(texture)
        if log.etching == nil { log.etching = now }
        if log.fullArtwork == nil, Etching.stillReady != nil || Etching.hasVideoFrame { log.fullArtwork = now }
    }
    func scrolled() { if log.webScroll.count < 20_000 { log.webScroll.append(now) } }
    func scrolledList() { if log.listScroll.count < 20_000 { log.listScroll.append(now) } }
    func laidOut(since start: Double) { if log.layout.count < 500 { log.layout.append(now - start) } }

    func write() {
        do {
            let data = try JSONEncoder().encode(log)
            try data.write(to: directory.appending(component: "IchorMetrics.json"), options: .atomic)
        } catch { print("Could not save simulator measurements", error) }
    }
}
#endif
