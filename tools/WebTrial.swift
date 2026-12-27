import SwiftUI
import WebKit

@MainActor
func webTrial(_ browser: Browser) async {
    do {
        try await measure(browser)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
        exit(1)
    }
}

@MainActor
private func measure(_ browser: Browser) async throws {
    let folder = Bundle.main.bundleURL.deletingLastPathComponent()
    let base = try String(contentsOf: folder.appending(path: "origin"), encoding: .utf8)
    func report(_ name: String, _ data: Any) async throws {
        let path = folder.appending(path: name)
        try await Task.sleep(for: .milliseconds(500))
        try JSONSerialization.data(withJSONObject: data).write(to: path, options: .atomic)
        let deadline = ContinuousClock.now + .seconds(15)
        while FileManager.default.fileExists(atPath: path.path) {
            guard ContinuousClock.now < deadline else { throw Message("Memory sampler timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    try await report("idle", ["pid": getpid()])
    var rows = [[String: Double]]()
    for index in 0...10 {
        let url = base + "/\(index)"
        browser.address = url
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        browser.submit()
        let tab = browser.selected
        guard let web = tab.web else { throw Message("No web tab") }
        while web.loading || tab.title != "Ready \(index)" {
            if let failure = web.failure { throw Message(failure.message) }
            guard elapsed() < 10000 else { throw Message("Navigation timeout at \(index)") }
            try await Task.sleep(for: .milliseconds(1))
        }
        guard tab.url?.absoluteString == url, web.view.window != nil, web.view.bounds.width > 0,
              let metrics = try await web.view.evaluateJavaScript("""
                (() => {
                  const nav = performance.getEntriesByType('navigation')[0];
                  document.querySelector('button').click();
                  return [document.querySelectorAll('article').length,
                          Number(document.querySelector('output').textContent),
                          nav.responseStart - nav.requestStart];
                })()
                """) as? [Double], metrics[0] == 800, metrics[1] == Double(index + 1)
        else { throw Message("Page did not respond correctly") }
        rows.append(["ms": elapsed(), "wait_ms": metrics[2]])
        if index == 0 { try await report("first", rows) }
    }
    try await report("last", rows)
}
