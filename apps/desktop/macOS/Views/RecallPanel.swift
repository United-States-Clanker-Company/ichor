import SwiftUI

/// Finds anything this profile has read, by what was remembered about it.
struct RecallPanel: View {
    let browser: Browser
    @State private var text = ""
    @State private var results: [RecallResult] = []
    @State private var days: [HistoryDay] = []
    @State private var next: HistoryPage.Cursor?
    @State private var saved: [SnapshotInfo] = []
    @State private var showsSaved = false
    @State private var selection = 0
    @State private var searching = false
    @State private var answered = ""
    @FocusState private var focused: Bool

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Rows of different lists never share an identity, or one list would show another's rows.
    private func rowID(_ index: Int) -> String { (!query.isEmpty ? "result " : showsSaved ? "saved " : "visit ") + String(index) }
    private var height: CGFloat {
        let rows = !query.isEmpty ? results.reduce(0) { $0 + ($1.excerpt == nil ? 62 : 97) } : showsSaved ? saved.count * 43 : visits.count * 43 + days.count * 37
        return rows == 0 ? 150 : min(520, CGFloat(rows) + 18)
    }
    private var visits: [HistoryEntry] { days.flatMap(\.entries) }

    var body: some View {
        PanelSurface(width: 780) {
            HStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath").foregroundStyle(Color.garnet).font(.system(size: 15, weight: .semibold)).accessibilityHidden(true)
                TextField("What do you remember? Words, a site, or when you read it", text: $text)
                    .textFieldStyle(.plain).font(.system(size: 18)).focused($focused).accessibilityLabel("Search history")
                    .onSubmit { open(selection) }.onExitCommand { browser.panel = nil }
                    .onKeyPress(.downArrow) { move(1) }.onKeyPress(.upArrow) { move(-1) }
                Button(showsSaved ? "History" : "Saved Pages") { showsSaved.toggle(); selection = 0 }.buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.bone)
                    .disabled(!query.isEmpty)
            }
            .padding(.horizontal, 18).frame(height: 56)
            Divider().overlay(.white.opacity(0.1))
            ScrollViewReader { proxy in
                ScrollView { LazyVStack(alignment: .leading, spacing: 1) { list }.padding(8) }
                    .frame(maxHeight: height)
                    .onChange(of: selection) { proxy.scrollTo(rowID(selection)) }
            }
        }
        .task { focused = true; await load() }
        .task(id: query) { await search() }
    }

    @ViewBuilder private var list: some View {
        if !query.isEmpty {
            if results.isEmpty && answered == query {
                EmptyNote(title: "Nothing matches", detail: "Try fewer words, a site such as wikipedia.org, or a time such as last week. Private windows and excluded sites are never remembered.")
            }
            ForEach(Array(results.enumerated()), id: \.offset) { index, result in
                ResultRow(result: result, selected: index == selection, browser: browser) { browser.reopen(result, continuing: $0) } forget: { forget(.page(result.url)) }
                    .id(rowID(index)).onTapGesture { browser.reopen(result, continuing: false) }
            }
        } else if showsSaved {
            if saved.isEmpty { EmptyNote(title: "No saved pages", detail: "Save Page Offline keeps a copy that opens without a connection.") }
            ForEach(Array(saved.enumerated()), id: \.element.id) { index, item in
                row(item.title, "\(item.url.host ?? "") · saved \(item.captured.formatted(date: .abbreviated, time: .shortened)) · \(item.bytes.formatted(.byteCount(style: .file)))", index: index) {
                    Tool("trash", "Delete Saved Copies of This Page") { forget(.page(item.url)) }
                }.id(rowID(index)).onTapGesture { Task { await browser.openSnapshot(item.id) } }
            }
        } else if days.isEmpty {
            EmptyNote(title: "Your history starts here", detail: "Pages you read appear here and become searchable by any phrase in them. Everything stays on this Mac.")
        } else {
            let positions = Dictionary(uniqueKeysWithValues: visits.enumerated().map { ($1.id, $0) })
            ForEach(days) { day in
                Text(day.id.formatted(.dateTime.weekday(.wide).day().month(.wide))).font(.gothic(20)).foregroundStyle(Color.bone).padding(.leading, 10).padding(.top, 10)
                    .accessibilityAddTraits(.isHeader)
                ForEach(day.entries) { entry in
                    row(entry.title.isEmpty ? entry.url.absoluteString : entry.title, "\(entry.site) · \(entry.date.formatted(date: .omitted, time: .shortened))", index: positions[entry.id] ?? 0) {
                        Tool("xmark", "Forget This Page") { forget(.page(entry.url)) }
                    }.id(rowID(positions[entry.id] ?? 0)).onTapGesture { open(positions[entry.id] ?? 0) }
                }
            }
            if next != nil { Color.clear.frame(height: 1).onAppear { Task { await more() } } }
        }
    }

    private func row(_ title: String, _ detail: String, index: Int, @ViewBuilder tools: () -> some View) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 14)).lineLimit(1)
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if index == selection { tools() }
        }
        .padding(.horizontal, 10).frame(height: 42).contentShape(Rectangle())
        .background(index == selection ? Color.raised : .clear, in: RoundedRectangle(cornerRadius: 8))
        .onHover { if $0 { selection = index } }
        .accessibilityElement(children: .contain).accessibilityAddTraits(index == selection ? [.isButton, .isSelected] : .isButton)
    }

    private var count: Int { !query.isEmpty ? results.count : showsSaved ? saved.count : visits.count }

    private func move(_ step: Int) -> KeyPress.Result {
        if count > 0 { selection = min(count - 1, max(0, selection + step)) }
        return .handled
    }

    private func open(_ index: Int) {
        if !query.isEmpty {
            // Return can arrive before the search for the last letter has answered.
            guard answered == query else { Task { await search(); if results.indices.contains(0) { browser.reopen(results[0], continuing: false) } }; return }
            if results.indices.contains(index) { browser.reopen(results[index], continuing: NSApp.currentEvent?.modifierFlags.contains(.option) == true) }
        } else if showsSaved {
            if saved.indices.contains(index) { let id = saved[index].id; Task { await browser.openSnapshot(id) } }
        } else if visits.indices.contains(index) {
            browser.panel = nil
            if browser.selected.url == nil { browser.open(visits[index].url) } else { browser.newTab(visits[index].url) }
        }
    }

    private func load() async {
        guard let memory = await browser.memory(of: browser.workspace.context) else { return }
        if let page = try? await memory.history() { days = page.days; next = page.next }
        saved = (try? await memory.snapshots()) ?? []
    }

    private func more() async {
        guard let cursor = next, let memory = await browser.memory(of: browser.workspace.context), let page = try? await memory.history(after: cursor), next == cursor else { return }
        for day in page.days {
            if let index = days.firstIndex(where: { $0.id == day.id }) { days[index] = HistoryDay(id: day.id, entries: days[index].entries + day.entries) } else { days.append(day) }
        }
        next = page.next
    }

    private func search() async {
        selection = 0
        let words = query
        guard !words.isEmpty else { results = []; answered = ""; return }
        guard (try? await Task.sleep(for: .milliseconds(70))) != nil, let memory = await browser.memory(of: browser.workspace.context) else { return }
        let found = (try? await memory.search(words, limit: 30)) ?? []
        guard words == query, !Task.isCancelled else { return }
        results = found
        answered = words
    }

    private func forget(_ scope: RecallScope) {
        Task { await browser.forget(scope, in: browser.workspace.context); await load(); await search() }
    }
}

private struct ResultRow: View {
    let result: RecallResult
    let selected: Bool
    let browser: Browser
    let open: (_ continuing: Bool) -> Void
    let forget: () -> Void

    private var detail: String {
        var parts = [result.site]
        if let visited = result.visited { parts.append(visited.formatted(.dateTime.weekday(.wide).day().month().hour().minute())) }
        let words = result.reasons.compactMap { if case .words(let words) = $0 { words.joined(separator: ", ") } else { nil } }
        if let words = words.first, !words.isEmpty { parts.append("matches \(words)") }
        return parts.joined(separator: " · ")
    }

    private var passage: AttributedString? {
        guard let excerpt = result.excerpt else { return nil }
        var text = AttributedString(excerpt.text.replacingOccurrences(of: "\n", with: " "))
        for range in excerpt.highlights {
            if let range = Range(range, in: text) { text[range].foregroundColor = .garnet; text[range].font = .system(size: 13, weight: .semibold) }
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(result.title.isEmpty ? result.url.absoluteString : result.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                Spacer(minLength: 8)
                if selected {
                    if let position = result.position, position.fraction > 0.02 { Button("Continue at \(Int(position.fraction * 100))%") { open(true) }.controlSize(.small) }
                    if result.hasSnapshot { Button("Saved Copy") { openSaved() }.controlSize(.small) }
                    Tool("xmark", "Forget This Page", action: forget)
                }
            }.frame(height: 24)
            if let passage { Text(passage).font(.system(size: 13)).foregroundStyle(.white.opacity(0.78)).lineLimit(2) }
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 8).contentShape(Rectangle())
        .background(selected ? Color.raised : .clear, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain).accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func openSaved() {
        Task {
            guard let memory = await browser.memory(of: browser.workspace.context), let newest = try? await memory.snapshots(of: result.url).first else { return }
            await browser.openSnapshot(newest.id, at: result.excerpt?.passage)
        }
    }
}

struct MemorySettings: View {
    let browser: Browser
    @State private var profile: UUID
    @State private var policy = RecallPolicy()
    @State private var storage: RecallStorage?
    @State private var excluded: [String] = []
    @State private var site = ""
    @State private var clearing = false
    @State private var working = false

    init(browser: Browser) {
        self.browser = browser
        _profile = State(initialValue: browser.workspace.context.profile.id)
    }

    private var context: WebContext { browser.context(for: browser.profiles.first { $0.id == profile } ?? browser.profiles[0]) }

    var body: some View {
        Form {
            if browser.profiles.count > 1 { Picker("Profile", selection: $profile) { ForEach(browser.profiles) { Text($0.name).tag($0.id) } } }
            Section {
                Toggle("Remember pages I read", isOn: $policy.collects)
                Picker("Keep history for", selection: $policy.historyDays) {
                    Text("Until I delete it").tag(Int?.none); Text("30 days").tag(Int?(30)); Text("90 days").tag(Int?(90)); Text("One year").tag(Int?(365))
                }
                Toggle("Save an offline copy of every article", isOn: $policy.savesSnapshots)
                Picker("Limit offline copies to", selection: $policy.snapshotBytes) {
                    Text("250 MB").tag(250 << 20); Text("1 GB").tag(1 << 30); Text("5 GB").tag(5 << 30)
                }
                Text("Everything stays on this Mac. Ichor never remembers private windows, form contents, or the text of pages that ask for a password or card.").font(.callout).foregroundStyle(.secondary)
            }
            Section("Never remember these sites") {
                ForEach(excluded, id: \.self) { host in LabeledContent(host) { Button("Remove") { change { try await $0.include(host) } } } }
                HStack {
                    TextField("example.com", text: $site).textFieldStyle(.roundedBorder).labelsHidden().onSubmit(exclude)
                    Button("Exclude", action: exclude).disabled(site.isEmpty)
                }
                Text("Excluding a site also deletes what is already stored about it and its subdomains.").font(.callout).foregroundStyle(.secondary)
            }
            if let storage {
                Section("Stored now") {
                    LabeledContent("Pages", value: "\(storage.pages.formatted()) pages, \(storage.visits.formatted()) visits")
                    LabeledContent("Offline copies", value: "\(storage.snapshots.formatted()) · \(storage.snapshotBytes.formatted(.byteCount(style: .file)))")
                    LabeledContent("On disk", value: storage.fileBytes.formatted(.byteCount(style: .file)))
                    DisclosureGroup("Sites") {
                        ForEach(storage.sites) { item in
                            LabeledContent { Button("Delete") { forget(.site(item.id)) } } label: { Text(item.id); Text("\(item.pages) pages, \(item.visits) visits") }
                        }
                    }
                    HStack {
                        Menu("Delete Recent…") {
                            Button("Last Hour") { forget(.dates(DateInterval(start: .now.addingTimeInterval(-3600), end: .now.addingTimeInterval(60)))) }
                            Button("Today") { forget(.dates(DateInterval(start: Calendar.current.startOfDay(for: .now), end: .now.addingTimeInterval(60)))) }
                            Button("Last Seven Days") { forget(.dates(DateInterval(start: .now.addingTimeInterval(-7 * 86400), end: .now.addingTimeInterval(60)))) }
                        }.fixedSize()
                        Spacer()
                        if working { ProgressView().controlSize(.small) }
                        Button("Delete Everything…", role: .destructive) { clearing = true }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task(id: profile) { await load() }
        .onChange(of: policy) { let policy = policy; change { try await $0.setPolicy(policy) } }
        .confirmationDialog("Delete all history for \(context.profile.name)?", isPresented: $clearing) {
            Button("Delete Everything", role: .destructive) { forget(.everything) }
        } message: { Text("This deletes visits, searchable text, reading positions, offline copies and closed tabs. It can’t be undone.") }
    }

    private func load() async {
        guard let memory = await browser.memory(of: context) else { return }
        policy = await memory.policy
        excluded = await memory.excludedSites
        storage = try? await memory.storage()
    }

    private func change(_ body: @escaping (Recall) async throws -> Void) {
        Task {
            guard let memory = await browser.memory(of: context) else { return }
            do { try await body(memory) } catch { browser.message = error.localizedDescription }
            await load()
        }
    }

    private func exclude() {
        let host = site
        site = ""
        change { _ in try await browser.exclude(host, in: context) }
    }

    private func forget(_ scope: RecallScope) { working = true; Task { await browser.forget(scope, in: context); await load(); working = false } }
}
