// Captures local pages in WebKit: a picture at the display's scale and where every line of text begins.
// usage: webkit OUTPUT_DIR READ_ACCESS_DIR WIDTH PAGE.html...
import AppKit
import WebKit

let script = """
await document.fonts.ready
const out = {}
for (const node of document.querySelectorAll('[data-b]')) {
  const box = node.getBoundingClientRect(), lines = [], range = document.createRange()
  let units = 0
  const cells = node.tagName == 'TABLE' ? [...node.querySelectorAll('td,th')] : [node]
  for (const cell of cells) {
    let bottom = -1e9, line = null
    const walk = document.createTreeWalker(cell, NodeFilter.SHOW_TEXT)
    while (walk.nextNode()) {
      const text = walk.currentNode.data
      for (let i = 0; i < text.length; i++) {
        range.setStart(walk.currentNode, i); range.setEnd(walk.currentNode, i + 1)
        const r = range.getBoundingClientRect()
        const space = /\\s/.test(text[i])
        const drawn = r.width > 0 && (!space || (node.tagName == 'PRE' && text[i] != '\\n'))
        // Raised and lowered text overlaps its line. A new line starts below the last one's middle.
        if (drawn && (!line || r.top + r.height / 2 > bottom)) {
          line = [units + i, r.left, r.right, r.top]; lines.push(line); bottom = r.bottom
        }
        if (drawn && !space) line[2] = Math.max(line[2], r.right)
      }
      units += text.length
    }
  }
  const previous = out[node.dataset.b]
  if (previous) previous.lines.push(...lines.map(l => [l[0] + 100000, l[1], l[2], l[3]]))
  else out[node.dataset.b] = { y: box.top + scrollY, h: box.height, lines }
}
return JSON.stringify({ height: document.querySelector('main').getBoundingClientRect().height, blocks: out })
"""

@MainActor final class Capture: NSObject, WKNavigationDelegate {
    var loaded: CheckedContinuation<Void, Error>?
    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { loaded?.resume(); loaded = nil }
    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { loaded?.resume(throwing: error); loaded = nil }

    func run() async throws {
        let arguments = CommandLine.arguments
        let output = URL(fileURLWithPath: arguments[1]), access = URL(fileURLWithPath: arguments[2])
        let width = Double(arguments[3])!
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 800))
        view.navigationDelegate = self
        for path in arguments.dropFirst(4) {
            let url = URL(fileURLWithPath: path), name = url.deletingPathExtension().lastPathComponent
            view.frame.size.height = 800
            try await withCheckedThrowingContinuation { loaded = $0; view.loadFileURL(url, allowingReadAccessTo: access) }
            let text = try await view.callAsyncJavaScript(script, arguments: [:], contentWorld: .defaultClient) as! String
            try text.write(to: output.appendingPathComponent(name + ".json"), atomically: true, encoding: .utf8)
            let height = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
            let shown = min(8000, ceil(height["height"] as! Double))
            view.frame.size.height = shown
            let configuration = WKSnapshotConfiguration()
            configuration.rect = CGRect(x: 0, y: 0, width: width, height: shown)
            let image = try await view.takeSnapshot(configuration: configuration)
            let bitmap = NSBitmapImageRep(cgImage: image.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
            try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name + ".png"))
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    do { try await Capture().run(); exit(0) } catch { print("capture failed: \(error)"); exit(1) }
}
app.run()
