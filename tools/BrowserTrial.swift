#if canImport(IchorCore)
import BloodletterWeb
import IchorCore
import IchorMetal
import IchorReader
import IchorUI
#endif
import AppKit
import Foundation
import Metal
import QuartzCore

/// Measures the native Metal + Bloodletter build from the inside. Zero WebKit, zero SwiftUI.
@MainActor enum Trial {
    static let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ICHOR_TRIAL"]!)
    static let origin = ProcessInfo.processInfo.environment["ICHOR_ORIGIN"]!
    static var started = false

    static func say(_ name: String, _ value: Any) {
        let line = try! JSONSerialization.data(withJSONObject: ["name": name, "value": value], options: [.fragmentsAllowed])
        FileHandle.standardOutput.write(line + Data([10]))
    }

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

    static var controller: BrowserWindowController? {
        NSApp.windows.compactMap { $0.windowController as? BrowserWindowController }.first
    }

    /// Time through the main loop's next before-waiting observer after a
    /// forced draw. This includes drawable waits but excludes display latency.
    static func commit(_ action: () -> Void) async -> Double {
        let start = now()
        action()
        controller?.hostView.renderNow()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_001) { _, _ in done.resume() }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        return now() - start
    }

    /// Milliseconds until the geometry after a draw satisfies `done`.
    static func until(_ what: String, _ action: () -> Void, _ done: () -> Bool) async throws -> Double {
        let begin = now()
        _ = await commit(action)
        while !done() {
            guard now() - begin < 2000 else { throw Message("Timed out: " + what) }
            try await Task.sleep(for: .microseconds(200))
            _ = await commit {}
        }
        return now() - begin
    }

    /// Asks the runner to record memory and energy, and waits for it.
    static func sample(_ name: String) async throws {
        try await Task.sleep(for: .milliseconds(700))
        let flag = folder.appending(path: "ack")
        say("sample", name)
        while !FileManager.default.fileExists(atPath: flag.path) { try await Task.sleep(for: .milliseconds(10)) }
        try FileManager.default.removeItem(at: flag)
    }

    static func sinceLaunch() -> Double {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        sysctl(&name, 4, &info, &size, nil, 0)
        let start = info.kp_proc.p_starttime
        return (Date().timeIntervalSince1970 - Double(start.tv_sec) - Double(start.tv_usec) / 1e6) * 1000
    }

    static func open(_ browser: Browser, _ path: String, title: String) async throws -> WebPage {
        browser.address = origin + path
        browser.submit()
        let deadline = now() + 15000
        while browser.selected.title != title || browser.selected.web?.loading != false || browser.selected.web?.painted != true {
            guard now() < deadline else { throw Message("Timed out at \(path) (title=\(browser.selected.title))") }
            try await Task.sleep(for: .milliseconds(1))
        }
        controller?.hostView.renderNow()
        return browser.selected.web!
    }

    static func start(_ browser: Browser) {
        guard !started else { return }
        started = true
        Task {
            _ = await commit {}
            say("launch_ms", sinceLaunch())
            Focus.simulate()
            if let win = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeKey }) {
                Focus.move(to: win)
            }
            say("pid", getpid())
            do {
                for phase in ProcessInfo.processInfo.environment["ICHOR_PHASES"]!.split(separator: ",") { try await run(String(phase), browser) }
                say("done", true)
            } catch { say("error", error.localizedDescription) }
            exit(0)
        }
    }

    static func run(_ phase: String, _ browser: Browser) async throws {
        let parts = phase.split(separator: ":"), count = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        switch parts[0] {
        case "sample": try await sample(String(parts[1]))
        case "navigate":
            for index in 0..<11 {
                let begin = now()
                let page = try await open(browser, "/n/\(index)", title: "Page \(index)")
                guard (page.layout?.blocks.count ?? 0) >= 800, page.scene != nil else {
                    throw Message("The page did not lay out 800 articles (got \(page.layout?.blocks.count ?? 0))")
                }
                say(index == 0 ? "first_navigation_ms" : "repeat_navigation_ms", now() - begin)
            }
        case "tabs":
            for index in 0..<count {
                // The two forced frames can contend for the same drawable pool.
                // Report the complete open as well as the blank tab alone.
                let needsTab = browser.selected.url != nil
                let start = now()
                if needsTab { say("new_tab_ms", await commit { browser.newTab() }) }
                _ = try await open(browser, "/t/\(index)", title: "Tab \(index)")
                if needsTab { say("new_tab_and_page_ms", now() - start) }
            }
        case "switch":
            for index in 0..<count {
                let live = browser.tabs.filter { $0.web != nil && $0 !== browser.selected }
                let next = live[index % live.count]
                let taken = try await until("tab on screen", { browser.selected = next }) {
                    browser.selected === next && (controller?.paneRect(for: next.id)?.width ?? 0) > 300
                }
                say("switch_ms", taken)
                try await Task.sleep(for: .milliseconds(25))
            }
        case "scroll":
            let page = try await open(browser, "/n/0", title: "Page 0")
            guard let host = controller?.hostView else { throw Message("No Metal host view") }
            let atlasBefore = MetalContext.shared.stats.totalAtlasUploads
            var gaps: [Double] = []
            var cpuUs: [Double] = []
            var gpuUs: [Double] = []
            var last = now()
            for _ in 0..<240 {
                page.scrollBy(24)
                host.renderNow()
                let t = now()
                gaps.append(t - last)
                last = t
                let st = MetalContext.shared.stats
                cpuUs.append(st.lastCpuEncodeUs)
                if st.lastGpuUs > 0 { gpuUs.append(st.lastGpuUs) }
                try await Task.sleep(for: .milliseconds(4))
            }
            guard page.scrollY >= 2000 else { throw Message("did not scroll: \(page.scrollY)") }
            say("frame_gaps", gaps)
            say("scroll_cpu_encode_us", cpuUs)
            say("scroll_gpu_us", gpuUs)
            say("scroll_atlas_uploads", MetalContext.shared.stats.totalAtlasUploads - atlasBefore)
            // Lazy upload is expected when a new glyph first enters the viewport.
            // Revisit exactly the same pixels without navigating or reflowing.
            let warm = MetalContext.shared.stats.totalAtlasUploads
            let end = page.scrollY
            for step in [-24.0, 24.0] {
                for _ in 0..<240 {
                    page.scrollBy(step)
                    host.renderNow()
                    try await Task.sleep(for: .milliseconds(4))
                }
            }
            guard page.scrollY == end else { throw Message("Scroll range changed during replay") }
            say("warm_scroll_atlas_uploads", MetalContext.shared.stats.totalAtlasUploads - warm)
        case "close":
            while browser.tabs.count > 1 { browser.close(browser.tabs.last!) }
            browser.selected.visit(nil)
            try await Task.sleep(for: .seconds(3))
        case "wait": try await Task.sleep(for: .seconds(count))
        default: try await runExtra(phase, browser)
        }
    }
}
