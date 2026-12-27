// Times DocumentRenderer and its sandboxed helper. Build it with DocumentRenderer.swift and
// PageDocument.swift and Confinement.swift. usage: measure HELPER FONTS_DIR DOCUMENT.json RUNS
// Prints medians with their range. CPU is the helper's own time, which other load barely moves.
import Foundation

struct Usage { var cpu = 0.0, peak = 0.0 }

func usage(_ pid: pid_t) -> Usage {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    guard status == 0 else { return Usage() }
    var base = mach_timebase_info()
    mach_timebase_info(&base)
    let ticks = Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom)
    return Usage(cpu: ticks / 1e6, peak: Double(info.ri_lifetime_max_phys_footprint) / 1_048_576)
}

func child() -> pid_t {
    var list = [pid_t](repeating: 0, count: 16)
    let count = proc_listchildpids(getpid(), &list, Int32(list.count * MemoryLayout<pid_t>.size))
    return count > 0 ? list[0] : 0
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

@main struct Measure {
    static func main() async throws {
        let arguments = CommandLine.arguments
        let helper = URL(fileURLWithPath: arguments[1]), folder = URL(fileURLWithPath: arguments[2])
        let data = try Data(contentsOf: URL(fileURLWithPath: arguments[3])), runs = Int(arguments[4])!
        var samples: [(String, String, [Double])] = []
        func add(_ name: String, _ unit: String, _ value: Double) {
            if let i = samples.firstIndex(where: { $0.0 == name }) { samples[i].2.append(value) } else { samples.append((name, unit, [value])) }
        }
        for run in 0...runs {
            // The first pass warms the file cache and is not counted.
            func note(_ name: String, _ unit: String, _ value: Double) { if run > 0 { add(name, unit, value) } }
            let start = now()
            let page = try PageDocument.validated(data)
            let validated = now()
            let renderer = try DocumentRenderer(helper: helper, fonts: .bundled(in: folder))
            try await renderer.open(page)
            let opened = now()
            let layout = try await renderer.layout(.init(width: 704, scale: 2))
            let laid = now()
            _ = try await renderer.band(of: layout, top: 0, rows: 1600)
            let shown = now(), pid = child(), first = usage(pid)
            note("launch to first band", "ms", shown - start)
            note("  validate in Swift", "ms", validated - start)
            note("  launch, fonts, document", "ms", opened - validated)
            note("  first layout", "ms", laid - opened)
            note("  first band 1408x1600", "ms", shown - laid)
            note("  helper CPU to first band", "ms", first.cpu)
            func timed(_ name: String, _ work: () async throws -> Void) async throws {
                let before = usage(pid).cpu, began = now()
                try await work()
                note(name, "ms", now() - began)
                note(name + " (helper CPU)", "ms", usage(pid).cpu - before)
            }
            var other = layout
            try await timed("relayout at 560 points") { other = try await renderer.layout(.init(width: 560, scale: 2)) }
            other = try await renderer.layout(.init(width: 704, scale: 2))
            let middle = max(0, other.pixelHeight / 2 - 800)
            try await timed("band after a jump") { _ = try await renderer.band(of: other, top: middle, rows: 1600) }
            try await timed("same band, glyphs cached") { _ = try await renderer.band(of: other, top: middle, rows: 1600) }
            try await timed("geometry for one screen") { _ = try await renderer.geometry(of: other, top: middle, rows: 1600) }
            note("helper peak memory, reading", "MiB", usage(pid).peak)
            var size = 0
            try await timed("PDF export") { size = try await renderer.exportPDF().count }
            note("PDF size", "KiB", Double(size) / 1024)
            note("helper peak memory, after export", "MiB", usage(pid).peak)
            note("lines", "", Double(try await renderer.geometry(of: other, top: 0, rows: other.pixelHeight).count))
            await renderer.close()
            while child() != 0 { try await Task.sleep(for: .milliseconds(2)) }
        }
        for (name, unit, values) in samples {
            let sorted = values.sorted()
            print(String(format: "%@ %8.2f %@ (%.2f-%.2f)", name.padding(toLength: 44, withPad: " ", startingAt: 0),
                         sorted[sorted.count / 2], unit, sorted.first!, sorted.last!))
        }
    }
}
