import SwiftUI
import WebKit

/// Keeps one native container per pane and swaps web views inside it, so switching tabs rebuilds nothing.
struct WebContent: NSViewRepresentable {
    let view: WKWebView
    var zoom = 100
    var takesFocus = false

    final class Container: NSView {
        private(set) weak var page: WKWebView?

        func show(_ view: WKWebView, focus: Bool) {
            // SwiftUI can update a pane it is about to remove. The newer pane keeps the view.
            if page === view, view.superview is Container { return }
            if page?.superview === self { page?.removeFromSuperview() }
            page = view
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
            if focus { window?.makeFirstResponder(view) }
        }
    }

    func makeNSView(context: Context) -> Container { Container() }

    func updateNSView(_ container: Container, context: Context) {
        container.show(view, focus: takesFocus)
        let scale = CGFloat(zoom) / 100
        if view.pageZoom != scale { view.pageZoom = scale }
    }

    static func dismantleNSView(_ container: Container, coordinator: ()) {
        if let page = container.page, page.superview === container { page.removeFromSuperview() }
    }
}

/// Marks where a pane is, so a click anywhere in it can focus it.
struct PaneAnchor: NSViewRepresentable {
    let tab: UUID

    final class Marker: NSView { var tab: UUID? }
    @MainActor private static let markers = NSHashTable<Marker>.weakObjects()

    @MainActor static func tab(at event: NSEvent) -> UUID? {
        markers.allObjects.first { $0.window != nil && $0.window === event.window && $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) }?.tab
    }

    func makeNSView(context: Context) -> Marker {
        let marker = Marker()
        Self.markers.add(marker)
        return marker
    }
    func updateNSView(_ marker: Marker, context: Context) { marker.tab = tab }
}

struct PaneTree: View {
    let node: Layout.Node
    let browser: Browser
    let renderer: Renderer

    var body: some View {
        switch node {
        case .tab(let id):
            if let tab = browser.workspace[id] { Pane(tab: tab, browser: browser, renderer: renderer) }
        case .split(let split):
            SplitPanes(split: split, browser: browser, renderer: renderer)
        }
    }
}

private struct SplitPanes: View {
    let split: Layout.Split
    let browser: Browser
    let renderer: Renderer
    @State private var start: Double?
    private static let gap: CGFloat = 7

    var body: some View {
        GeometryReader { area in
            let row = split.axis == .row
            let length = max(1, (row ? area.size.width : area.size.height) - Self.gap)
            let first = length * split.fraction
            let layout = row ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                PaneTree(node: split.first, browser: browser, renderer: renderer)
                    .frame(width: row ? first : nil, height: row ? nil : first)
                Rectangle().fill(Color.ink)
                    .frame(width: row ? Self.gap : nil, height: row ? nil : Self.gap)
                    .overlay { Capsule().fill(.white.opacity(0.22)).frame(width: row ? 2 : 32, height: row ? 32 : 2) }
                    .contentShape(Rectangle())
                    .onHover { inside in inside ? (row ? NSCursor.resizeLeftRight : .resizeUpDown).push() : NSCursor.pop() }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let from = start ?? split.fraction
                            start = from
                            browser.resize(split.id, to: from + Double(row ? drag.translation.width : drag.translation.height) / Double(length))
                        }
                        .onEnded { _ in start = nil })
                    .accessibilityElement().accessibilityLabel("Pane divider").accessibilityValue("\(Int(split.fraction * 100)) percent")
                    .accessibilityAdjustableAction { browser.resize(split.id, to: split.fraction + ($0 == .increment ? 0.05 : -0.05)) }
                PaneTree(node: split.second, browser: browser, renderer: renderer)
            }
        }
    }
}

struct Pane: View {
    let tab: Tab
    let browser: Browser
    let renderer: Renderer
    @State private var dropping = false
    @Environment(\.accessibilityReduceMotion) private var still
    private var isFocused: Bool { browser.workspace.layout.focus == tab.id }

    var body: some View {
        VStack(spacing: 0) {
            if browser.workspace.layout.isSplit { header }
            GeometryReader { area in
                let width = max(1, min(4096, Int(area.size.width * 100 / CGFloat(tab.zoom))))
                content(size: area.size)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: LocalRender(revision: tab.revision, width: width)) { await tab.render(width: width, using: renderer) }
            }
            .overlay { if let preview = tab.preview, tab.web?.painted != true, tab.reader == nil { waking(preview) } }
            .overlay(alignment: .top) { if let prompt = tab.web?.prompts.first, let page = tab.web { PromptCard(prompt: prompt, page: page).id(prompt.id).padding(16) } }
            .overlay(alignment: .topTrailing) { if isFocused && browser.isFinding { FindBar(browser: browser, tab: tab).padding(12).padding(.top, tab.reader == nil ? 0 : 32) } }
            .overlay { if dropping { RoundedRectangle(cornerRadius: 10).stroke(Color.garnet, lineWidth: 3).padding(6).allowsHitTesting(false) } }
        }
        .background(PaneAnchor(tab: tab.id))
        .background(Color.chrome)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            browser.select(tab)
            browser.open(url)
            return true
        } isTargeted: { dropping = $0 }
    }

    private struct LocalRender: Hashable { var revision: UUID; var width: Int }

    private var header: some View {
        HStack(spacing: 8) {
            Initial(tab: tab).scaleEffect(0.8)
            Text(tab.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
            Spacer()
            Button { browser.select(tab); browser.closePane() } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).frame(width: 24, height: 24).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Close Pane").accessibilityLabel("Close pane showing \(tab.title)")
        }
        .padding(.leading, 8).padding(.trailing, 4).frame(height: 28)
        .foregroundStyle(.white.opacity(isFocused ? 0.95 : 0.55))
        .background(Color.chrome)
        .overlay(alignment: .bottom) { Rectangle().fill(isFocused ? Color.garnet : .white.opacity(0.08)).frame(height: 1.5) }
        .contentShape(Rectangle())
        .onTapGesture { browser.select(tab) }
    }

    private func waking(_ preview: CGImage) -> some View {
        Image(preview, scale: 1, label: Text("Picture of \(tab.title) while it loads"))
            .resizable().aspectRatio(contentMode: .fill)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top).clipped()
            .overlay(alignment: .bottom) {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Waking this tab…").font(.system(size: 12, weight: .medium)) }
                    .padding(.horizontal, 14).frame(height: 32).background(Color.ink.opacity(0.92), in: Capsule()).padding(.bottom, 18)
            }
            .allowsHitTesting(false).transition(still ? .identity : .opacity)
    }

    @ViewBuilder private func content(size: CGSize) -> some View {
        if let reader = tab.reader {
            ReaderView(reader: reader, zoom: tab.zoom, isFocused: isFocused && browser.panel == nil, openLink: { browser.newTab($0, after: tab) }, leave: { browser.leaveReader(tab) }).id(reader.id)
        } else { page(size: size) }
    }

    @ViewBuilder private func page(size: CGSize) -> some View {
        switch tab.content {
        case .start:
            StartPage(browser: browser)
        case .loading:
            ProgressView("Rendering \(tab.title)…")
        case .suspended, .archived:
            Color.chrome
        case .web(let web):
            if let error = web.failure?.message {
                failure(error)
            } else {
                WebContent(view: web.view, zoom: tab.zoom, takesFocus: isFocused && browser.panel == nil && web.prompts.isEmpty).onChange(of: ObjectIdentifier(web), initial: true) { web.start() }
            }
        case .failed(let error):
            failure(error)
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

    private func failure(_ error: String) -> some View {
        ContentUnavailableView {
            Label("Couldn’t open \(tab.title)", systemImage: tab.web == nil ? "doc.badge.ellipsis" : "wifi.exclamationmark")
        } description: {
            Text(error).textSelection(.enabled).lineLimit(6)
        } actions: {
            Button("Try Again") { tab.reload() }
            if tab.web != nil {
                Button("Open Location") { browser.focusRequest += 1 }
            } else {
                Button("Open With WebKit") { tab.openWithWebKit() }
                Button("Open Another File…") { browser.chooseFile() }
            }
        }
    }
}

struct FindBar: View {
    @Bindable var browser: Browser
    let tab: Tab
    @FocusState private var focused: Bool

    private var status: String {
        if let reader = tab.reader { return browser.findText.isEmpty ? "" : reader.matches.isEmpty ? "Not found" : "\(reader.match + 1) of \(reader.matches.count)" }
        guard !browser.findText.isEmpty, let result = tab.web?.finder else { return "" }
        guard let count = result.count else { return result.found ? "Found" : "Not found" }
        return count == 0 ? "Not found" : "\(result.current) of \(count)" + (result.capped ? "+" : "")
    }

    var body: some View {
        HStack(spacing: 4) {
            TextField("Find in page", text: $browser.findText)
                .textFieldStyle(.plain).font(.system(size: 13)).frame(width: 170).focused($focused)
                .onSubmit { browser.find(step: NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? -1 : 1) }
                .onExitCommand { browser.endFind() }
            Text(status).font(.system(size: 12).monospacedDigit()).foregroundStyle(status == "Not found" ? Color.garnet : .secondary)
                .frame(minWidth: 62, alignment: .trailing).accessibilityLabel(status.isEmpty ? "" : "Match \(status)")
            Tool("chevron.up", "Previous Match", hint: "⇧↩") { browser.find(step: -1) }.disabled(browser.findText.isEmpty)
            Tool("chevron.down", "Next Match", hint: "↩") { browser.find(step: 1) }.disabled(browser.findText.isEmpty)
            Tool("xmark", "Done", hint: "⎋") { browser.endFind() }
        }
        .padding(.leading, 14).padding(.trailing, 5).frame(height: 40)
        .background(Color.ink, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(focused ? Color.garnet : .white.opacity(0.18)))
        .shadow(color: .black.opacity(0.5), radius: 12, y: 5)
        .onChange(of: browser.findRequest, initial: true) { focused = true }
        .task(id: browser.findText) {
            guard (try? await Task.sleep(for: .milliseconds(90))) != nil else { return }
            if let reader = tab.reader { reader.find(browser.findText, step: 0) } else { await tab.web?.find(browser.findText) }
        }
    }
}

struct PromptCard: View {
    let prompt: PagePrompt
    let page: WebPage
    @State private var text = ""
    @State private var user = ""
    @State private var remember = false
    /// A page can raise a question while the user is typing. Keys pressed for the page must not answer it.
    @State private var armed = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 14, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            if let detail { ScrollView { Text(verbatim: detail).font(.system(size: 13)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 180).fixedSize(horizontal: false, vertical: true) }
            fields
            HStack {
                if case .permission = prompt.kind, !prompt.origin.contains("embedded") { Toggle("Remember for this site", isOn: $remember).toggleStyle(.checkbox).font(.system(size: 12)) }
                Spacer()
                if hasCancel { Button(cancelTitle) { page.answer(prompt, isPermission && remember ? .remember(.deny) : .cancel) }.keyboardShortcut(.cancelAction) }
                // Return never grants anything. ⌘Return does.
                Button(acceptTitle, action: accept).keyboardShortcut(isGrant ? KeyboardShortcut(.return, modifiers: .command) : .defaultAction)
                    .help(isGrant ? "\(acceptTitle) (⌘↩)" : acceptTitle)
            }
            .disabled(!armed)
        }
        .task { try? await Task.sleep(for: .milliseconds(500)); armed = true }
        .padding(18).frame(maxWidth: 440)
        .background(Color.ink, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.white.opacity(0.18)))
        .shadow(color: .black.opacity(0.6), radius: 24, y: 10)
        .onAppear {
            if case .text(_, let initial) = prompt.kind { text = initial }
            // The page would otherwise receive Return and Escape.
            NSApp.keyWindow?.makeFirstResponder(nil)
            focused = true
        }
        .accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    private var isPermission: Bool { if case .permission = prompt.kind { true } else { false } }
    private var isGrant: Bool {
        switch prompt.kind {
        case .permission, .externalApp: true
        default: false
        }
    }
    private var hasCancel: Bool { if case .alert = prompt.kind { false } else { true } }
    private var cancelTitle: String { isPermission ? "Don’t Allow" : "Cancel" }
    private var acceptTitle: String {
        switch prompt.kind {
        case .permission: "Allow"
        case .signIn: "Sign In"
        case .externalApp(let name, _): "Open \(name)"
        default: "OK"
        }
    }
    private var title: String {
        switch prompt.kind {
        case .alert, .confirm, .text: "\(prompt.origin) says"
        case .permission(let wanted): "Allow \(prompt.origin) to use your \(wanted.map { $0.title.lowercased() }.joined(separator: " and "))?"
        case .signIn(let realm, let failed): (failed ? "That didn’t work. " : "") + "Sign in to \(prompt.origin)" + (realm.isEmpty ? "" : " (\(realm.prefix(80)))")
        case .externalApp(let name, _): "\(prompt.origin) wants to open \(name)"
        }
    }
    private var detail: String? {
        switch prompt.kind {
        case .alert(let text), .confirm(let text), .text(let text, _): String(text.prefix(4000))
        case .signIn: prompt.origin.hasPrefix("http:") ? "This connection isn’t encrypted. Others on the network could read your password. Ichor forgets it when you quit." : "Ichor forgets this password when you quit."
        case .externalApp(_, let url): String(url.absoluteString.prefix(300))
        case .permission: nil
        }
    }

    @ViewBuilder private var fields: some View {
        switch prompt.kind {
        case .text: TextField("Answer", text: $text).textFieldStyle(.roundedBorder).focused($focused)
        case .signIn:
            TextField("User name", text: $user).textFieldStyle(.roundedBorder).textContentType(.username).focused($focused)
            SecureField("Password", text: $text).textFieldStyle(.roundedBorder).textContentType(.password)
        default: EmptyView()
        }
    }

    private func accept() {
        switch prompt.kind {
        case .text: page.answer(prompt, .text(text))
        case .signIn: page.answer(prompt, .credentials(user: user, password: text))
        case .permission: page.answer(prompt, remember ? .remember(.allow) : .accept)
        default: page.answer(prompt, .accept)
        }
    }
}
