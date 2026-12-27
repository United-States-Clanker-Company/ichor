import AppKit
import Observation
import UniformTypeIdentifiers

struct LocalPage: Sendable {
    let url: URL
    let bytes: Data

    private static func isLocal(_ url: URL) -> Bool {
        url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost") && url.path.hasPrefix("/")
    }

    static func resolve(_ text: String) throws -> URL {
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("/") || path.hasPrefix("~/") {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        guard let url = URL(string: path), isLocal(url) else {
            throw Message("Ichor opens local files. Enter an absolute path or a file URL.")
        }
        return url
    }

    static func read(_ url: URL) async throws -> LocalPage {
        guard isLocal(url) else {
            throw Message("Only local files can be opened.")
        }
        let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw Message("Choose a regular HTML file.") }
        guard let count = values.fileSize, count <= 65536 else { throw Message("Pages must be 64 KiB or smaller.") }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 65537) ?? Data()
        guard data.count <= 65536 else { throw Message("Pages must be 64 KiB or smaller.") }
        return LocalPage(url: url, bytes: data)
    }
}

struct Message: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

struct Frame: Identifiable {
    let id = UUID()
    let page: LocalPage
    let image: CGImage
}

@MainActor @Observable final class Tab: Identifiable {
    enum Content {
        case start, loading, ready(Frame), failed(String)
    }

    let id = UUID()
    private var history: [URL?] = [nil]
    private var position = 0
    private var page: LocalPage?
    private(set) var revision = UUID()
    private(set) var content: Content = .start
    var zoom = 100

    var url: URL? { history[position] }
    var title: String { url?.lastPathComponent ?? "Start Page" }
    var canGoBack: Bool { position > 0 }
    var canGoForward: Bool { position + 1 < history.count }
    var frame: Frame? {
        if case .ready(let frame) = content { return frame }
        return nil
    }

    func visit(_ target: URL?) {
        if url != target {
            history.removeSubrange((position + 1)...)
            history.append(target)
            position += 1
        }
        reload()
    }

    func back() { if canGoBack { position -= 1; reload() } }
    func forward() { if canGoForward { position += 1; reload() } }

    func reload() {
        revision = UUID()
        page = nil
        content = url == nil ? .start : .loading
    }

    func render(width: Int, using renderer: Renderer) async {
        guard let url else { return }
        let current = revision
        do {
            if frame?.image.width == width { return }
            if page != nil { try await Task.sleep(for: .milliseconds(90)) }
            let snapshot: LocalPage
            if let page { snapshot = page } else { snapshot = try await LocalPage.read(url) }
            guard !Task.isCancelled, current == revision else { return }
            page = snapshot
            let image = try await renderer.render(snapshot.bytes, width: width)
            guard !Task.isCancelled, current == revision else { return }
            content = .ready(Frame(page: snapshot, image: image))
        } catch {
            guard !Task.isCancelled, current == revision else { return }
            content = .failed(error.localizedDescription)
        }
    }
}

@MainActor @Observable final class Browser {
    private(set) var tabs: [Tab]
    var selected: Tab
    var address = ""
    var focusRequest = 0
    var message: String?
    var assistant: Frame?
    let chatGPT = ChatGPTSession()

    init() {
        let first = Tab()
        tabs = [first]
        selected = first
    }

    func newTab() {
        let tab = Tab()
        tabs.append(tab)
        selected = tab
    }

    func close(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: index)
        if tabs.isEmpty { newTab() }
        else if tab === selected { selected = tabs[min(index, tabs.count - 1)] }
    }

    func cycle(_ step: Int) {
        guard let index = tabs.firstIndex(where: { $0 === selected }) else { return }
        selected = tabs[(index + step + tabs.count) % tabs.count]
    }

    func open(_ url: URL) {
        selected.visit(url)
    }

    func submit() {
        do {
            if address == "ichor://start" { selected.visit(nil) }
            else { open(try LocalPage.resolve(address)) }
        } catch { message = error.localizedDescription }
    }

    func chooseFile() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html, .plainText]
        panel.prompt = "Open"
        panel.message = "Choose a trusted local HTML file up to 64 KiB."
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url { self.open(url) }
        }
    }

    func export() {
        guard let window = NSApp.keyWindow, let frame = selected.frame else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = frame.page.url.deletingPathExtension().lastPathComponent + ".png"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let bitmap = NSBitmapImageRep(cgImage: frame.image)
                guard let png = bitmap.representation(using: .png, properties: [:]) else {
                    throw Message("Couldn’t create the PNG image.")
                }
                try png.write(to: url, options: .atomic)
            } catch { self.message = error.localizedDescription }
        }
    }
}
