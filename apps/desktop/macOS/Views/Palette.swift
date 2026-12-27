import SwiftUI

/// One place to find any command, tab, workspace or address.
struct Palette: View {
    struct Entry: Identifiable {
        enum Action { case command(Command), tab(Tab), workspace(Workspace), go(String), closed(ClosedTab), page(URL) }
        var id: String
        var title: String
        var detail: String
        var icon: String
        var shortcut: String?
        var score: Int
        var action: Action
    }

    let browser: Browser
    @State private var text = ""
    @State private var entries: [Entry] = []
    @State private var index: [(Fuzzy.Prepared, Entry)] = []
    @State private var selection = 0
    @State private var remembered: [Entry] = []
    @FocusState private var focused: Bool

    var body: some View {
        PanelSurface(width: 660) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.garnet).font(.system(size: 15, weight: .semibold)).accessibilityHidden(true)
                TextField("Search tabs, commands, history or the web", text: $text)
                    .textFieldStyle(.plain).font(.system(size: 18)).focused($focused)
                    .accessibilityLabel("Command palette")
                    .onSubmit { run(inNewTab: NSApp.currentEvent?.modifierFlags.contains(.command) == true) }
                    .onExitCommand { browser.panel = nil }
                    .onKeyPress(.downArrow) { move(1) }
                    .onKeyPress(.upArrow) { move(-1) }
                    .onKeyPress(keys: ["n", "p"]) { press in
                        press.modifiers == .control ? move(press.key == "n" ? 1 : -1) : .ignored
                    }
            }
            .padding(.horizontal, 18).frame(height: 56)
            Divider().overlay(.white.opacity(0.1))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { position, entry in
                            row(entry, selected: position == selection)
                                .id(entry.id)
                                .onTapGesture { selection = position; run(inNewTab: false) }
                        }
                    }.padding(8)
                }
                .frame(maxHeight: min(420, CGFloat(max(1, entries.count)) * 43 + 16))
                .onChange(of: selection) { if entries.indices.contains(selection) { proxy.scrollTo(entries[selection].id) } }
            }
        }
        .onAppear { build(); search(); focused = true }
        .onChange(of: text) { remembered = []; search() }
        .task(id: text) { await remember() }
    }

    private func row(_ entry: Entry, selected: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.icon).frame(width: 18).foregroundStyle(selected ? Color.garnet : .secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title).font(.system(size: 14)).lineLimit(1)
                if !entry.detail.isEmpty { Text(entry.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            if let shortcut = entry.shortcut { Text(shortcut).font(.system(size: 12, design: .rounded)).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 10).frame(height: 42).contentShape(Rectangle())
        .background(selected ? Color.raised : .clear, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine).accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !entries.isEmpty else { return .handled }
        selection = (selection + step + entries.count) % entries.count
        return .handled
    }

    private func build() {
        var all: [Entry] = []
        for workspace in browser.workspaces {
            for tab in workspace.tabs where tab !== browser.selected && tab.url != nil {
                let place = workspace === browser.workspace ? "" : workspace.name + " · "
                all.append(Entry(id: "tab-" + tab.id.uuidString, title: tab.title, detail: place + (tab.url?.host ?? tab.url?.path ?? ""),
                                 icon: tab.isResting ? "moon" : "square.on.square", score: 14, action: .tab(tab)))
            }
            if workspace !== browser.workspace {
                all.append(Entry(id: "workspace-" + workspace.id.uuidString, title: workspace.name, detail: "Workspace, \(workspace.tabs.count) tabs",
                                 icon: "square.stack", score: 10, action: .workspace(workspace)))
            }
        }
        for command in Commands.all where command.id != "palette" && command.enabled(browser) {
            all.append(Entry(id: command.id, title: command.title(browser), detail: "", icon: "command", shortcut: Commands.shortcut(for: command, in: browser.settings)?.label,
                             score: 6, action: .command(command)))
        }
        for item in browser.closed.prefix(30) {
            all.append(Entry(id: "closed-" + item.id.uuidString, title: item.tab.title, detail: "Closed tab · " + (item.tab.url?.host ?? ""), icon: "arrow.uturn.backward",
                             score: 0, action: .closed(item)))
        }
        index = all.map { entry in
            var words = entry.title + " " + entry.detail
            if case .command(let command) = entry.action { words = entry.title + " " + command.keywords }
            return (Fuzzy.Prepared(words), entry)
        }
    }

    /// Pages from history join a moment later, below whatever already matched, so nothing moves under the cursor.
    private func remember() async {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.count > 1, let memory = await browser.memory(of: browser.workspace.context),
              let found = try? await memory.suggestions(words), !Task.isCancelled else { return }
        let open = Set(entries.compactMap { if case .tab(let tab) = $0.action { tab.url } else { nil } })
        remembered = found.filter { !open.contains($0.url) }.map {
            Entry(id: "page-\($0.id)", title: $0.title.isEmpty ? $0.url.absoluteString : $0.title, detail: $0.url.absoluteString, icon: "clock", score: 0, action: .page($0.url))
        }
        entries = entries.filter { !$0.id.hasPrefix("page-") } + remembered
    }

    private func search() {
        selection = 0
        let query = Fuzzy(text)
        guard !query.isEmpty else {
            let recent = index.map(\.1).filter { if case .tab = $0.action { true } else { false } }
                .sorted { a, b in lastActive(a) > lastActive(b) }.prefix(6)
            let common = ["tab.new", "go.location", "pane.right", "workspace.manage", "tab.reopen", "page.find"]
            entries = recent + index.map(\.1).filter { common.contains($0.id) }
            return
        }
        var found = index.compactMap { prepared, entry -> Entry? in
            guard let score = query.score(prepared) else { return nil }
            var entry = entry
            entry.score += score
            return entry
        }
        found.sort { $0.score == $1.score ? $0.title.count < $1.title.count : $0.score > $1.score }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch Address(typed) {
        case .open(let url):
            found.insert(Entry(id: "go", title: "Open \(url.isFileURL ? url.path : url.absoluteString)", detail: "", icon: "arrow.right", score: 0, action: .go(typed)), at: 0)
        case .search:
            let entry = Entry(id: "go", title: "Search \(browser.settings.searchEngine.title) for “\(typed)”", detail: "", icon: "magnifyingglass", score: 0, action: .go(typed))
            found.insert(entry, at: min(found.count, found.first.map { $0.score > 25 } == true ? min(5, found.count) : 0))
        default: break
        }
        entries = Array(found.prefix(60))
    }

    private func lastActive(_ entry: Entry) -> Date { if case .tab(let tab) = entry.action { tab.lastActive } else { .distantPast } }

    private func run(inNewTab: Bool) {
        guard entries.indices.contains(selection) else { return }
        browser.panel = nil
        switch entries[selection].action {
        case .command(let command): Commands.run(command.id, in: browser)
        case .tab(let tab): browser.select(tab)
        case .workspace(let workspace): browser.open(workspace)
        case .go(let text): browser.go(text, inNewTab: inNewTab)
        case .closed(let item): Task { await browser.reopenClosed(item) }
        case .page(let url): if inNewTab { browser.newTab(url) } else { browser.open(url) }
        }
    }
}
