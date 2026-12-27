import SwiftUI
import WebKit

/// Phases that need features the baseline lacks.
extension Trial {
    static func runExtra(_ phase: String, _ browser: Browser) async throws {
        let parts = phase.split(separator: ":"), count = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        switch parts[0] {
        case "rest": await browser.sweep(.critical)
        case "keep": browser.policy.maximumTabs = 1000; browser.policy.maximumBytes = .max
        case "archived":
            // From choosing a resting tab to its picture, then to a page that answers.
            let resting = browser.tabs.filter { $0.lifecycle == .archived }
            guard resting.count >= count else { throw Message("Only \(resting.count) archived tabs") }
            for tab in resting.prefix(count) {
                let begin = now()
                browser.selected = tab
                while tab.preview == nil && tab.web?.painted != true { await Task.yield() }
                _ = await commit {}
                say(tab.preview == nil ? "preview_missing" : "preview_ms", now() - begin)
                while tab.web?.painted != true { try await Task.sleep(for: .milliseconds(1)) }
                guard try await tab.web?.view.evaluateJavaScript("document.querySelector('button').click(); document.querySelector('output').textContent") as? String == "1" else { throw Message("The woken page did not answer") }
                say("wake_ms", now() - begin)
            }
        case "palette":
            for index in 0..<count {
                let drawn = Palette.searches
                say("palette_open_ms", try await until("palette", { browser.panel = .palette }) { Palette.searches > drawn && NSApp.keyWindow?.firstResponder is NSText })
                try await Task.sleep(for: .milliseconds(30))
                for key in "page" {
                    let editor = NSApp.keyWindow?.firstResponder as? NSText
                    guard let editor else { throw Message("The palette has no text field") }
                    let before = Palette.searches
                    say("palette_key_ms", try await until("palette results", { editor.insertText(String(key)) }) { Palette.searches > before })
                }
                browser.panel = nil
                try await Task.sleep(for: .milliseconds(20 + index % 3))
            }
        case "chrome":
            for _ in 0..<count {
                let width = browser.selected.web?.view.bounds.width ?? 0
                say("sidebar_ms", try await until("sidebar width", { browser.settings.sidebarCollapsed.toggle() }) { browser.selected.web?.view.bounds.width != width || browser.selected.web == nil })
                try await Task.sleep(for: .milliseconds(15))
                let page = browser.selected.web?.view
                let whole = page?.bounds.width ?? 0
                say("split_ms", try await until("split", { browser.split(.row) }) { page == nil || page!.window != nil && page!.bounds.width < whole * 0.7 })
                try await Task.sleep(for: .milliseconds(15))
                say("unsplit_ms", try await until("unsplit", { browser.close(browser.selected) }) { page == nil || page!.window != nil && page!.bounds.width > whole * 0.9 })
                try await Task.sleep(for: .milliseconds(15))
            }
        default: throw Message("Unknown phase \(phase)")
        }
    }
}
