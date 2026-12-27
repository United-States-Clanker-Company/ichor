import Observation
import UniformTypeIdentifiers
import WebKit

struct LocalPage: Sendable {
    let url: URL
    let bytes: Data

    static func isLocal(_ url: URL) -> Bool {
        url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost") && url.path.hasPrefix("/")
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
        case start, loading, ready(Frame), web(WebPage), failed(String)
    }

    let id = UUID()
    private var history: [URL?] = [nil]
    private var position = 0
    private var page: LocalPage?
    private(set) var revision = UUID()
    private(set) var content: Content = .start
    var zoom = 100

    var web: WebPage? {
        if case .web(let page) = content { return page }
        return nil
    }
    var url: URL? { web?.url ?? history[position] }
    var title: String {
        if let web {
            if web.failure == nil && !web.title.isEmpty { return web.title }
            return web.url.host ?? web.url.absoluteString
        }
        return url?.lastPathComponent ?? "Start Page"
    }
    var canGoBack: Bool { position > 0 || web?.canGoBack == true }
    var canGoForward: Bool {
        if let web, web.hasHistory { return web.canGoForward }
        return position + 1 < history.count
    }
    var frame: Frame? {
        if case .ready(let frame) = content { return frame }
        return nil
    }

    // Keep WebKit's live history while browsing, then save its URLs when leaving the view.
    private func saveWebHistory() {
        guard let web else { return }
        let list = web.view.backForwardList
        let back = list.backList.map(\.url)
        let forward = list.forwardList.map(\.url)
        // Following a link branches away from any previously saved forward entries.
        let end = web.hasHistory ? history.count : position + 1
        history.replaceSubrange(position..<end, with: back + [list.currentItem?.url ?? web.url] + forward)
        position += back.count
    }

    func visit(_ target: URL?) {
        if url == target { reload(); return }
        if let web, let target, target.isWebAddress, !web.loading,
           web.failure == nil, web.view.backForwardList.currentItem != nil {
            web.view.load(URLRequest(url: target))
            return
        }
        saveWebHistory()
        history.removeSubrange((position + 1)...)
        history.append(target)
        position += 1
        showCurrent()
    }

    func back() {
        if web?.back() == true { return }
        guard position > 0 else { return }
        saveWebHistory()
        position -= 1
        showCurrent()
    }

    func forward() {
        if let web, web.canGoForward { web.view.goForward(); return }
        guard canGoForward else { return }
        saveWebHistory()
        position += 1
        showCurrent()
    }

    func reload() {
        if let web { web.reload() } else { showCurrent() }
    }

    private func showCurrent() {
        revision = UUID()
        page = nil
        guard let target = history[position] else { content = .start; return }
        content = target.isFileURL ? .loading : .web(WebPage(url: target))
    }

    func render(width: Int, using renderer: Renderer) async {
        guard let url, url.isFileURL else { return }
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

    func open(_ url: URL?) {
        guard let url, LocalPage.isLocal(url) || url.isWebAddress else {
            message = "Enter a web address, an absolute path or a local file URL."
            return
        }
        selected.visit(url)
    }

    func submit() {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "ichor://start" { selected.visit(nil) }
        else { open(Self.resolve(text)) }
    }

    private static func resolve(_ text: String) -> URL? {
        if text.hasPrefix("/") || text.hasPrefix("~/") {
            return URL(fileURLWithPath: (text as NSString).expandingTildeInPath)
        }
        if let url = URL(string: text), url.isFileURL || url.host != nil { return url }
        guard let url = URL(string: "https://" + text), let host = url.host,
              host.contains(".") || host.contains(":") || host.lowercased() == "localhost" else { return nil }
        return url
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
