import SwiftUI
import WebKit

struct BrowserView: View {
    @Bindable var browser: Browser
    let renderer: Renderer
    @State private var sidebarStart: Double?

    private var sidebarWidth: CGFloat { browser.settings.sidebarCollapsed ? 54 : browser.settings.sidebarWidth }

    var body: some View {
        @Bindable var chatGPT = browser.chatGPT
        HStack(spacing: 0) {
            Sidebar(browser: browser).frame(width: sidebarWidth).ignoresSafeArea(.container, edges: .top)
            divider
            VStack(spacing: 0) {
                Toolbar(browser: browser)
                PaneTree(node: browser.workspace.layout.root, browser: browser, renderer: renderer)
                    .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea(.container, edges: .top)
            if browser.showsAutomation {
                Rectangle().fill(Color.ink).frame(width: 1)
                AutomationView(session: browser.automation).frame(width: 430).transition(.identity)
            }
        }
        .inspector(isPresented: $chatGPT.isPresented) {
            ChatGPTSidebar(session: chatGPT)
                .inspectorColumnWidth(min: 340, ideal: 380, max: 640)
        }
        .background(Color.chrome)
        .overlay { panels }
        .overlay(alignment: .bottom) { if let notice = browser.notice { NoticeView(text: notice).task(id: notice) { try? await Task.sleep(for: .seconds(2.2)); browser.notice = nil } } }
        .ignoresSafeArea(.container, edges: .top)
        .tint(.garnet)
        .alert("Ichor", isPresented: Binding(get: { browser.message != nil }, set: { if !$0 { browser.message = nil } })) {
            Button("OK") { browser.message = nil }
        } message: { Text(browser.message ?? "") }
    }

    private var divider: some View {
        Rectangle().fill(Color.ink).frame(width: 1)
            .overlay {
                Color.clear.frame(width: 9).contentShape(Rectangle())
                    .onHover { $0 ? NSCursor.resizeLeftRight.push() : NSCursor.pop() }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            guard !browser.settings.sidebarCollapsed else { return }
                            let start = sidebarStart ?? browser.settings.sidebarWidth
                            sidebarStart = start
                            browser.settings.sidebarWidth = min(420, max(170, start + drag.translation.width))
                        }
                        .onEnded { _ in sidebarStart = nil })
            }
            .zIndex(1)
    }

    @ViewBuilder private var panels: some View {
        if let panel = browser.panel {
            ZStack(alignment: .top) {
                Color.black.opacity(0.38).contentShape(Rectangle()).onTapGesture { browser.panel = nil }
                    .accessibilityLabel("Close panel").accessibilityAddTraits(.isButton)
                Group {
                    switch panel {
                    case .palette: Palette(browser: browser)
                    case .downloads: DownloadsPanel(browser: browser)
                    case .workspaces: WorkspacesPanel(browser: browser)
                    case .research:
                        PanelSurface(width: 1060) {
                            PanelTitle(text: "Ask About Pages") { browser.panel = nil }
                            ResearchView(session: browser.research, refresh: browser.refreshSavedOffers)
                        }.frame(maxHeight: 760)
                    case .recall: RecallPanel(browser: browser)
                    }
                }
                .padding(.horizontal, 24).padding(.top, 72).padding(.bottom, 24)
            }
            .onExitCommand { browser.panel = nil }
            // No fade. Reopening during one would bring back the closing panel with its old text.
            .transition(.identity)
        }
    }

}

/// Navigation state changes many times during a load. Reading it here keeps the rest of the window still.
private struct Toolbar: View {
    @Bindable var browser: Browser
    @FocusState private var editing: Bool

    private var tab: Tab { browser.selected }
    private var path: String {
        guard let url = tab.url else { return "ichor://start" }
        if !url.isFileURL { return url.absoluteString }
        return Sample.allCases.first { $0.url == url }?.address ?? url.path
    }

    var body: some View {
        bar
            // Text typed for one tab must never be submitted in another.
            .onChange(of: tab.id, initial: true) {
                editing = false
                browser.address = path
            }
            .onChange(of: path) {
                if !editing { browser.address = path }
            }
            .onChange(of: browser.focusRequest) {
                browser.panel = nil
                // A new tab asks for focus in the same update that clears it.
                DispatchQueue.main.async {
                    editing = true
                    DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
                }
            }
            .onChange(of: editing) { if !editing { browser.address = path } }
    }

    private var bar: some View {
        HStack(spacing: 4) {
            CommandTool(id: "go.back", icon: "arrow.left", browser: browser)
            CommandTool(id: "go.forward", icon: "arrow.right", browser: browser)
            LoadTool(browser: browser)
            HStack(spacing: 9) {
                Image(systemName: siteIcon).font(.system(size: 12)).foregroundStyle(tab.web?.url.scheme == "http" ? Color.garnet : .secondary)
                    .help(siteNote).accessibilityLabel(siteNote)
                TextField("Search or enter an address", text: $browser.address)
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
                    Button("\(tab.zoom)%") { tab.zoom = 100 }.buttonStyle(.plain).font(.caption).help("Reset Zoom")
                }
            }
            .padding(.horizontal, 13).frame(height: 32)
            .background(Color.ink, in: Capsule())
            .overlay(alignment: .bottomLeading) {
                ProgressLine(tab: tab)
            }
            .overlay(Capsule().stroke(editing ? Color.garnet : .white.opacity(0.13), lineWidth: 1))
            .padding(.horizontal, 8)
            if browser.isPrivate {
                Label("Private", systemImage: "eyeglasses").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.bone)
                    .padding(.horizontal, 10).frame(height: 26).background(Color(hex: 0x3A0F17), in: Capsule())
                    .help("This window keeps no history, cookies or pictures after it closes.")
            }
            CommandTool(id: "page.reader", icon: tab.reader == nil ? "text.book.closed" : "text.book.closed.fill", browser: browser)
            CommandTool(id: "ai.research", icon: "sparkles", browser: browser)
            if !browser.isPrivate {
                Button { Commands.run("chatgpt.toggle", in: browser) } label: {
                    ChatGPTMark()
                        .frame(width: 30, height: 30)
                        .background(.white.opacity(browser.chatGPT.isPresented ? 0.15 : 0), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Commands["chatgpt.toggle"].title(browser)).help(Commands["chatgpt.toggle"].title(browser))
            }
            Menu {
                ForEach(["page.find", "view.zoomIn", "view.zoomOut", "view.actualSize"], id: \.self) { CommandButton(id: $0, browser: browser) }
                Divider()
                ForEach(["pane.right", "pane.down", "pane.close"], id: \.self) { CommandButton(id: $0, browser: browser) }
                Divider()
                ForEach(["page.save", "page.pdf", "page.copy", "page.print", "page.export", "page.reveal", "page.passwords"], id: \.self) { CommandButton(id: $0, browser: browser) }
            } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 30).contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.white)
                .fixedSize().help("Page Options").accessibilityLabel("Page Options")
        }
        // The window buttons overhang a collapsed sidebar.
        .padding(.leading, browser.settings.sidebarCollapsed ? 34 : 10).padding(.trailing, 10).frame(height: 48)
    }

    private var siteIcon: String {
        guard let url = tab.url else { return "magnifyingglass" }
        if url.isFileURL { return "doc.text" }
        guard url.isWebAddress else { return "questionmark.circle" }
        return url.scheme == "http" ? "lock.open" : "lock"
    }
    private var siteNote: String {
        guard let url = tab.url else { return "Start page" }
        if url.isFileURL { return "Local file" }
        guard url.isWebAddress else { return "A page made by another page" }
        return url.scheme == "http" ? "Not encrypted" : "Encrypted connection"
    }
}

/// Loading progress, redrawn alone.
private struct ProgressLine: View {
    let tab: Tab

    var body: some View {
        if let web = tab.web, web.loading {
            GeometryReader { area in Rectangle().fill(Color.garnet).frame(width: area.size.width * web.progress, height: 2) }
                .frame(height: 2).clipShape(Capsule()).padding(.horizontal, 14).accessibilityHidden(true)
        }
    }
}

private struct LoadTool: View {
    let browser: Browser

    var body: some View {
        if browser.selected.web?.loading == true { CommandTool(id: "go.stop", icon: "xmark", browser: browser) }
        else { CommandTool(id: "go.reload", icon: "arrow.clockwise", browser: browser) }
    }
}

private struct NoticeView: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 13, weight: .medium)).padding(.horizontal, 16).frame(height: 36)
            .background(Color.ink, in: Capsule()).overlay(Capsule().strokeBorder(.white.opacity(0.18))).padding(.bottom, 24)
            .onAppear { AccessibilityNotification.Announcement(text).post() }
    }
}

struct ChatGPTMark: View {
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
