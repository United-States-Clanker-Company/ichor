#if canImport(IchorCore)
import BloodletterWeb
import IchorCore
import IchorMetal
import IchorReader
import IchorUI
#endif
import AppKit
import Foundation

/// Extra Metal-native benchmark phases: archived wake, palette, chrome, resize, edits, idle silence.
extension Trial {
    static func runExtra(_ phase: String, _ browser: Browser) async throws {
        let parts = phase.split(separator: ":"), count = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        switch parts[0] {
        case "rest": await browser.sweep(.critical)
        case "keep": browser.policy.maximumTabs = 1000; browser.policy.maximumBytes = .max
        case "archived":
            let resting = browser.tabs.filter { $0.lifecycle == .archived }
            guard resting.count >= count else { throw Message("Only \(resting.count) archived tabs") }
            for tab in resting.prefix(count) {
                let begin = now()
                browser.selected = tab
                while tab.preview == nil && tab.web?.painted != true { await Task.yield() }
                _ = await commit {}
                say(tab.preview == nil ? "preview_missing" : "preview_ms", now() - begin)
                while tab.web?.painted != true { try await Task.sleep(for: .milliseconds(1)) }
                controller?.hostView.renderNow()
                say("wake_ms", now() - begin)
            }
        case "palette":
            for index in 0..<count {
                let opened = try await until("palette", { browser.panel = .palette }) {
                    browser.panel == .palette && controller?.activeTextField()?.id == "panel.search"
                }
                say("palette_open_ms", opened)
                try await Task.sleep(for: .milliseconds(20))
                guard let host = controller?.hostView else { throw Message("No host view") }
                for key in "page" {
                    let typed = await commit {
                        host.insertText(String(key), replacementRange: NSRange(location: NSNotFound, length: 0))
                    }
                    say("palette_key_ms", typed)
                }
                browser.panel = nil
                _ = await commit {}
                try await Task.sleep(for: .milliseconds(20 + index % 3))
            }
        case "chrome":
            guard let ctrl = controller else { throw Message("No window controller") }
            for _ in 0..<count {
                let beforeW = ctrl.paneRect(for: browser.selected.id)?.width ?? 0
                say("sidebar_ms", try await until("sidebar width", { browser.settings.sidebarCollapsed.toggle() }) {
                    (ctrl.paneRect(for: browser.selected.id)?.width ?? 0) != beforeW
                })
                try await Task.sleep(for: .milliseconds(15))
                let targetID = browser.selected.id
                let whole = ctrl.paneRect(for: targetID)?.width ?? 0
                say("split_ms", try await until("split", { browser.split(.row) }) {
                    (ctrl.paneRect(for: targetID)?.width ?? whole) < whole * 0.7
                })
                try await Task.sleep(for: .milliseconds(15))
                say("unsplit_ms", try await until("unsplit", { browser.close(browser.selected) }) {
                    (ctrl.paneRect(for: targetID)?.width ?? 0) > whole * 0.9
                })
                try await Task.sleep(for: .milliseconds(15))
            }
        case "resize":
            guard let win = controller?.window else { throw Message("No window") }
            for i in 0..<max(10, count) {
                let w = 900.0 + Double((i % 10) * 36)
                let h = 680.0 + Double((i % 5) * 24)
                let ms = await commit { win.setContentSize(NSSize(width: w, height: h)) }
                say("resize_ms", ms)
            }
            win.setContentSize(NSSize(width: 1240, height: 800))
        case "edits":
            guard let ctrl = controller else { throw Message("No window controller") }
            browser.focusRequest += 1
            _ = await commit {}
            for ch in "https://example.org/metal/bench/0123456789" {
                let ms = await commit {
                    ctrl.hostView.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0))
                }
                say("edit_ms", ms)
            }
            ctrl.addressField.onCancel?()
        case "idle":
            _ = try await open(browser, "/t/0", title: "Tab 0")
            try await Task.sleep(for: .milliseconds(300))
            let before = MetalContext.shared.stats.framesSubmitted
            try await Task.sleep(for: .seconds(1))
            say("idle_frames_delta", MetalContext.shared.stats.framesSubmitted - before)
        default: throw Message("Unknown phase \(phase)")
        }
    }
}
