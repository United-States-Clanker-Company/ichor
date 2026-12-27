import QuartzCore
import SwiftUI
import WebKit

/// Measures one build from the inside. It uses only what both the baseline and the current source offer,
/// except in phases the caller asks for by name.
@MainActor enum Trial {
    static let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ICHOR_TRIAL"]!)
    static let origin = ProcessInfo.processInfo.environment["ICHOR_ORIGIN"]!
    static var started = false

    static func say(_ name: String, _ value: Any) {
        let line = try! JSONSerialization.data(withJSONObject: ["name": name, "value": value], options: [.fragmentsAllowed])
        FileHandle.standardOutput.write(line + Data([10]))
    }

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

    /// Milliseconds from an action until Core Animation has committed the resulting frame on the main thread.
    /// The window server and display add at most one refresh after this.
    static func commit(_ action: () -> Void) async -> Double {
        let start = now()
        action()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            // Core Animation commits at order 2,000,000 of the same activity.
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_001) { _, _ in done.resume() }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        return now() - start
    }

    /// Milliseconds until `done` holds on a committed frame. A single commit can precede SwiftUI's own update.
    static func until(_ what: String, _ action: () -> Void, _ done: () -> Bool) async throws -> Double {
        let begin = now()
        _ = await commit(action)
        while !done() {
            guard now() - begin < 1000 else { throw Message("Timed out: " + what) }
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

    static func open(_ browser: Browser, _ path: String, title: String) async throws -> WKWebView {
        browser.address = origin + path
        browser.submit()
        let deadline = now() + 15000
        while browser.selected.title != title || browser.selected.web?.loading != false {
            guard now() < deadline else { throw Message("Timed out at \(path)") }
            try await Task.sleep(for: .milliseconds(1))
        }
        return browser.selected.web!.view
    }

    static func start(_ browser: Browser) {
        guard !started else { return }
        started = true
        Task {
            _ = await commit {}
            say("launch_ms", sinceLaunch())
            Focus.simulate()
            Focus.move(to: NSApp.windows.first { $0.isVisible && $0.canBecomeKey }!)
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
            // Address submission to a page that has laid out and answered a click.
            for index in 0..<11 {
                let begin = now()
                let view = try await open(browser, "/n/\(index)", title: "Page \(index)")
                guard let reply = try await view.evaluateJavaScript("""
                    (() => { const nav = performance.getEntriesByType('navigation')[0]; document.querySelector('button').click();
                    return [document.querySelectorAll('article').length, +document.querySelector('output').textContent, nav.responseEnd - nav.requestStart] })()
                    """) as? [Double], reply[0] == 800, reply[1] == 1 else { throw Message("The page did not answer") }
                say(index == 0 ? "first_navigation_ms" : "repeat_navigation_ms", now() - begin)
                say("network_ms", reply[2])
            }
        case "tabs":
            for index in 0..<count {
                if browser.selected.url != nil { say("new_tab_ms", await commit { browser.newTab() }) }
                _ = try await open(browser, "/t/\(index)", title: "Tab \(index)")
            }
        case "switch":
            // Only between tabs that are still live, checked before each switch.
            for index in 0..<count {
                let live = browser.tabs.filter { $0.web != nil && $0 !== browser.selected }
                let next = live[index % live.count]
                // Until the chosen page itself is in the window, however many frames that takes.
                let taken = try await until("tab on screen", { browser.selected = next }) { next.web?.view.window != nil && next.web!.view.bounds.width > 300 }
                say("switch_ms", taken)
                try await Task.sleep(for: .milliseconds(25))
            }
        case "scroll":
            let view = try await open(browser, "/n/0", title: "Page 0")
            let gaps = try await view.callAsyncJavaScript("""
                const gaps = []; let last = await new Promise(requestAnimationFrame);
                for (let n = 0; n < 240; n++) { scrollBy(0, 24); const t = await new Promise(requestAnimationFrame); gaps.push(t - last); last = t }
                if (scrollY < 2000) throw Error('did not scroll'); return gaps
                """, arguments: [:], in: nil, contentWorld: .page) as! [Double]
            say("frame_gaps", gaps)
        case "close":
            while browser.tabs.count > 1 { browser.close(browser.tabs.last!) }
            browser.selected.visit(nil)
            try await Task.sleep(for: .seconds(3))
        case "wait": try await Task.sleep(for: .seconds(count))
        default: try await runExtra(phase, browser)
        }
    }
}
