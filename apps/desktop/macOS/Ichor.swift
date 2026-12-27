import SwiftUI
import WebKit

@main
struct Ichor: App {
    @State private var browser = Browser()
    private let renderer = Renderer(executable: Bundle.main.bundleURL.appending(path: "Contents/MacOS/Bloodletter"))

    var body: some Scene {
        Window("Ichor", id: "browser") {
            BrowserView(browser: browser, renderer: renderer)
                .frame(minWidth: 680, minHeight: 520)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    if browser.selected.url != nil { browser.newTab() }
                    browser.open(url)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1140, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Tab") { browser.newTab() }.keyboardShortcut("t")
                Button("Open File…") { browser.chooseFile() }.keyboardShortcut("o")
                Button("Close Tab") { browser.close(browser.selected) }.keyboardShortcut("w")
            }
            CommandGroup(replacing: .saveItem) {
                Button("Export PNG…") { browser.export() }.keyboardShortcut("s")
                    .disabled(browser.selected.frame == nil)
            }
            CommandMenu("Navigate") {
                Button("Open Location") { browser.focusRequest += 1 }.keyboardShortcut("l")
                Button("Back") { browser.selected.back() }.keyboardShortcut("[")
                    .disabled(!browser.selected.canGoBack)
                Button("Forward") { browser.selected.forward() }.keyboardShortcut("]")
                    .disabled(!browser.selected.canGoForward)
                Button("Reload") { browser.selected.reload() }.keyboardShortcut("r")
                Button("Start Page") { browser.selected.visit(nil) }.keyboardShortcut("h", modifiers: [.command, .shift])
                Divider()
                Button("Previous Tab") { browser.cycle(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
                Button("Next Tab") { browser.cycle(1) }.keyboardShortcut(.tab, modifiers: .control)
            }
            CommandGroup(after: .toolbar) {
                ZoomCommands(tab: browser.selected)
                Button(browser.chatGPT.toggleTitle) {
                    browser.chatGPT.isPresented.toggle()
                }.keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Ask About Page…") { browser.assistant = browser.selected.frame }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                    .disabled(browser.selected.frame == nil)
            }
        }
    }
}

private struct ZoomCommands: View {
    let tab: Tab

    var body: some View {
        Group {
            Button("Zoom In") { tab.zoom += 25 }.keyboardShortcut("+").disabled(tab.zoom >= 300)
            Button("Zoom Out") { tab.zoom -= 25 }.keyboardShortcut("-").disabled(tab.zoom <= 50)
            Button("Actual Size") { tab.zoom = 100 }.keyboardShortcut("0").disabled(tab.zoom == 100)
        }.disabled(tab.url == nil)
    }
}

struct Artwork: View {
    let name: String

    var body: some View {
        if let image = Bundle.main.image(forResource: name) {
            Image(nsImage: image).resizable()
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }

    static let ink = Color(hex: 0x06090C)
    static let chrome = Color(hex: 0x111519)
    static let garnet = Color(hex: 0xFF354C)
}

private struct Tool: View {
    let icon: String
    let name: String
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    init(_ icon: String, _ name: String, action: @escaping () -> Void) {
        self.icon = icon
        self.name = name
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
                .background(.white.opacity(hovered && enabled ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name).help(name)
        .onHover { hovered = $0 }
    }
}

struct BrowserView: View {
    @Bindable var browser: Browser
    let renderer: Renderer
    @FocusState private var editing: Bool
    @State private var dropping = false
    private var tab: Tab { browser.selected }
    private var path: String {
        guard let url = tab.url else { return "ichor://start" }
        if !url.isFileURL { return url.absoluteString }
        return Sample.allCases.first { $0.url == url }?.address ?? url.path
    }

    var body: some View {
        @Bindable var chatGPT = browser.chatGPT
        VStack(spacing: 0) {
            tabStrip
            toolbar
            Divider()
            pageArea.frame(minWidth: 300)
                .inspector(isPresented: $chatGPT.isPresented) {
                    ChatGPTSidebar(session: chatGPT)
                        .inspectorColumnWidth(min: 340, ideal: 380, max: 640)
                }
        }
        .background(Color.chrome)
        .ignoresSafeArea(.container, edges: .top)
        .tint(.garnet)
        .onChange(of: tab.revision, initial: true) {
            editing = false
            browser.address = path
        }
        .onChange(of: path) {
            if !editing { browser.address = path }
        }
        .onChange(of: browser.focusRequest) {
            editing = true
            DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
        }
        .onChange(of: editing) { if !editing { browser.address = path } }
        .sheet(item: $browser.assistant) { Assistant(frame: $0, renderer: renderer) }
        .alert("Ichor", isPresented: Binding(get: { browser.message != nil }, set: { if !$0 { browser.message = nil } })) {
            Button("OK") { browser.message = nil }
        } message: { Text(browser.message ?? "") }
    }

    private var pageArea: some View {
        GeometryReader { area in
            let width = max(1, min(4096, Int(area.size.width * 100 / CGFloat(tab.zoom))))
            let target = tab
            page(target, size: area.size)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: width) { await target.render(width: width, using: renderer) }
                .id(target.revision)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { editing = false })
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 16).stroke(Color.garnet, lineWidth: 3).padding(8)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            browser.open(url)
            return true
        } isTargeted: { dropping = $0 }
    }

    private var tabStrip: some View {
        HStack(spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(browser.tabs) { item in
                            HStack(spacing: 2) {
                                Button {
                                    browser.selected = item
                                } label: {
                                    HStack(spacing: 8) {
                                        if item.url == nil {
                                            Artwork(name: "Mark").scaledToFit().frame(width: 15, height: 19)
                                                .accessibilityHidden(true)
                                        } else {
                                            Image(systemName: item.web == nil ? "doc.text" : "globe").foregroundStyle(Color.garnet)
                                        }
                                        Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                        Spacer(minLength: 0)
                                    }.padding(.leading, 13).frame(height: 34).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                Button { browser.close(item) } label: {
                                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                                        .frame(width: 26, height: 30).contentShape(Rectangle())
                                }.buttonStyle(.plain).help("Close Tab").accessibilityLabel("Close " + item.title)
                            }
                            .padding(.trailing, 4).frame(width: 202)
                            .foregroundStyle(.white.opacity(item === tab ? 0.95 : 0.63))
                            .background(item === tab ? Color.chrome : .clear, in: UnevenRoundedRectangle(topLeadingRadius: 11, topTrailingRadius: 11))
                            .overlay(alignment: .bottom) {
                                if item === tab {
                                    LinearGradient(colors: [.garnet, .garnet, .clear], startPoint: .leading, endPoint: .trailing)
                                        .frame(height: 1.5).padding(.horizontal, 9).allowsHitTesting(false)
                                }
                            }
                            .id(item.id)
                        }
                        Tool("plus", "New Tab") { browser.newTab() }
                    }
                }.onChange(of: tab.id) { proxy.scrollTo(tab.id) }
            }
        }
        .padding(.leading, 88).padding(.trailing, 10).padding(.top, 7)
        .background(Color.ink)
    }

    private var toolbar: some View {
        HStack(spacing: 5) {
            Tool("arrow.left", "Back") { tab.back() }.disabled(!tab.canGoBack)
            Tool("arrow.right", "Forward") { tab.forward() }.disabled(!tab.canGoForward)
            Tool("arrow.clockwise", "Reload") { tab.reload() }.disabled(tab.url == nil)
            Tool("house", "Start Page") { tab.visit(nil) }
            HStack(spacing: 9) {
                if tab.web?.loading == true {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: tab.url?.isFileURL == true ? "doc.text" : "globe").foregroundStyle(.secondary)
                }
                TextField("Enter a web address or local path", text: $browser.address)
                    .textFieldStyle(.plain)
                    .focused($editing)
                    .accessibilityLabel("Location")
                    .onSubmit {
                        if let sample = Sample.allCases.first(where: { $0.address == browser.address }), let url = sample.url {
                            browser.open(url)
                        } else { browser.submit() }
                        editing = false
                    }
                    .onExitCommand { editing = false }
                if tab.zoom != 100 && tab.url != nil {
                    Button("\(tab.zoom)%") { tab.zoom = 100 }.buttonStyle(.plain).font(.caption)
                }
            }
            .padding(.horizontal, 13).frame(height: 33)
            .background(Color.ink, in: Capsule())
            .overlay(Capsule().stroke(editing ? Color.garnet : .white.opacity(0.13), lineWidth: 1))
            .padding(.horizontal, 9)
            Tool("folder", "Open File") { browser.chooseFile() }
            Tool("sparkles", "Ask About Page") { browser.assistant = tab.frame }.disabled(tab.frame == nil)
            Button {
                browser.chatGPT.isPresented.toggle()
            } label: {
                ChatGPTMark()
                    .frame(width: 32, height: 32)
                    .background(.white.opacity(browser.chatGPT.isPresented ? 0.15 : 0), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(browser.chatGPT.toggleTitle).help(browser.chatGPT.toggleTitle)
            Menu {
                ZoomCommands(tab: tab)
                Divider()
                Button("Export PNG…") { browser.export() }.disabled(tab.frame == nil)
                Button("Show in Finder") {
                    if let url = tab.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }.disabled(tab.url?.isFileURL != true)
            } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 30).contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.white)
                .fixedSize().help("Page Options").accessibilityLabel("Page Options")
        }
        .padding(.horizontal, 13).frame(height: 53)
    }

    @ViewBuilder private func page(_ tab: Tab, size: CGSize) -> some View {
        switch tab.content {
        case .start:
            StartPage(browser: browser)
        case .loading:
            ProgressView("Rendering \(tab.title)…")
        case .web(let web):
            if let error = web.failure?.message {
                failure(error, in: tab)
            } else {
                WebContent(view: web.view, zoom: tab.zoom).onAppear { web.start() }
            }
        case .failed(let error):
            failure(error, in: tab)
        case .ready(let frame):
            let scale = CGFloat(tab.zoom) / 100
            ScrollView([.vertical, .horizontal]) {
                Image(frame.image, scale: 1, label: Text("Rendered page, \(tab.title)"))
                    .resizable().interpolation(.none)
                    .frame(width: CGFloat(frame.image.width) * scale, height: CGFloat(frame.image.height) * scale)
                    .frame(minWidth: size.width, minHeight: size.height, alignment: .topLeading)
            }.background(.white)
        }
    }

    private func failure(_ error: String, in tab: Tab) -> some View {
        ContentUnavailableView {
            Label("Couldn’t open \(tab.title)", systemImage: tab.web == nil ? "doc.badge.ellipsis" : "wifi.exclamationmark")
        } description: {
            Text(error).textSelection(.enabled).lineLimit(6)
        } actions: {
            Button("Try Again") { tab.reload() }
            if tab.web != nil {
                Button("Open Location") { browser.focusRequest += 1 }
            } else {
                Button("Open Another File…") { browser.chooseFile() }
            }
        }
    }
}

private extension ChatGPTSession {
    var toggleTitle: String { isPresented ? "Hide ChatGPT" : "Show ChatGPT" }
}

private struct WebContent: NSViewRepresentable {
    let view: WKWebView
    var zoom = 100

    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ view: WKWebView, context: Context) {
        view.pageZoom = CGFloat(zoom) / 100
    }
}

private struct ChatGPTMark: View {
    var body: some View {
        Artwork(name: "ChatGPT").frame(width: 19, height: 19).accessibilityHidden(true)
    }
}

private struct ChatGPTSidebar: View {
    let session: ChatGPTSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ChatGPTMark().padding(.trailing, 4)
                Text("ChatGPT").font(.system(size: 14, weight: .semibold))
                Spacer()
                if case .loading = session.status { ProgressView().controlSize(.small).padding(.trailing, 6) }
                Tool("house", "ChatGPT Home", action: session.goHome)
                Tool("arrow.clockwise", "Reload ChatGPT", action: session.reload)
                Tool("xmark", "Close ChatGPT") { session.isPresented = false }
            }
            .padding(.leading, 8).frame(height: 42)
            ZStack {
                if let view = session.webView {
                    WebContent(view: view)
                }
                if case .failed(let message) = session.status {
                    ContentUnavailableView {
                        Label("Can’t open ChatGPT", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Try Again", action: session.reload)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.ink)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .padding([.horizontal, .bottom], 8)
        .background(Color.chrome)
    }
}
