import SwiftUI

struct SettingsView: View {
    @Bindable var browser: Browser

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gearshape") }
            ShortcutSettings(browser: browser).tabItem { Label("Shortcuts", systemImage: "command") }
            MemorySettings(browser: browser).tabItem { Label("Memory", systemImage: "clock.arrow.circlepath") }
            KeySettings(helper: browser.helper).tabItem { Label("Providers", systemImage: "sparkles") }
            WebsiteSettings(browser: browser).tabItem { Label("Websites", systemImage: "globe") }
        }
        .frame(width: 600, height: 520).preferredColorScheme(.dark).tint(.garnet)
    }

    private var general: some View {
        Form {
            Picker("Search with", selection: $browser.settings.searchEngine) { ForEach(SearchEngine.allCases) { Text($0.title).tag($0) } }
            Toggle("Reopen tabs when Ichor starts", isOn: $browser.settings.reopensTabs)
            Section {
                Toggle("Rest idle tabs to free memory", isOn: $browser.settings.suspendsIdleTabs)
                Text("A resting tab keeps its address, back history and scroll position, and reloads when you return. Tabs with unsaved text, media, calls or downloads stay awake.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Downloads") {
                LabeledContent("Save files to") {
                    Button(browser.downloads.folder.lastPathComponent) { chooseFolder() }
                }
                Toggle("Ask where to save each file", isOn: $browser.settings.askWhereToSave)
            }
            Section("Default browser") {
                LabeledContent(isDefault ? "Ichor opens web links on this Mac." : "Open web links from other apps in Ichor.") {
                    Button("Make Default…") { makeDefault() }.disabled(isDefault)
                }
            }
        }.formStyle(.grouped)
    }

    private var isDefault: Bool {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.org")!)?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }

    private func makeDefault() {
        Task {
            do { try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "https") }
            catch { browser.message = error.localizedDescription }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { browser.settings.downloadFolder = url.path }
    }
}

private struct ShortcutSettings: View {
    @Bindable var browser: Browser
    @State private var recording: String?
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            TextField("Filter commands", text: $filter).textFieldStyle(.roundedBorder).padding(12)
            List {
                ForEach(Command.Section.allCases, id: \.self) { section in
                    let shown = Commands.all.filter { $0.section == section && (filter.isEmpty || $0.title(browser).localizedCaseInsensitiveContains(filter)) }
                    if !shown.isEmpty { Section(section.rawValue) { ForEach(shown) { row($0) } } }
                }
            }
            HStack {
                Text("Click a shortcut, then press new keys. Delete clears it.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Restore Defaults") { browser.settings.shortcuts = [:] }.disabled(browser.settings.shortcuts.isEmpty)
            }.padding(12)
        }
        .background(ShortcutRecorder(active: recording != nil) { shortcut in
            guard let id = recording else { return }
            if let shortcut { Commands.assign(shortcut.key == "delete" && shortcut.modifiers.isEmpty ? nil : shortcut, to: Commands[id], in: &browser.settings) }
            recording = nil
        })
    }

    private func row(_ command: Command) -> some View {
        HStack {
            Text(command.title(browser))
            Spacer()
            Button(recording == command.id ? "Type keys…" : Commands.shortcut(for: command, in: browser.settings)?.label ?? "None") {
                recording = recording == command.id ? nil : command.id
            }
            .buttonStyle(.plain).foregroundStyle(recording == command.id ? Color.garnet : .secondary).frame(minWidth: 90, alignment: .trailing)
            .accessibilityLabel("Shortcut for \(command.title(browser))")
        }
    }
}

/// Reads one key press while recording. Escape cancels.
struct ShortcutRecorder: NSViewRepresentable {
    /// Every key belongs to the recorder while it waits for one.
    @MainActor private(set) static var isRecording = false
    let active: Bool
    let done: (Shortcut?) -> Void

    @MainActor final class Coordinator { var monitor: Any?; var watch: (any NSObjectProtocol)? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        if let monitor = context.coordinator.monitor { NSEvent.removeMonitor(monitor); context.coordinator.monitor = nil }
        if let watch = context.coordinator.watch { NotificationCenter.default.removeObserver(watch); context.coordinator.watch = nil }
        Self.isRecording = active
        guard active else { return }
        // Leaving the window ends recording. Keys meant for other windows are not ours to take.
        context.coordinator.watch = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: view.window, queue: .main) { _ in MainActor.assumeIsolated { done(nil) } }
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view] event in
            guard event.window === view?.window else { return event }
            guard let shortcut = Shortcut(event) else { return nil }
            if shortcut.key == "escape" { done(nil) }
            else if shortcut.isUsable || shortcut.key == "delete" { done(shortcut) }
            return nil
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        isRecording = false
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        if let watch = coordinator.watch { NotificationCenter.default.removeObserver(watch) }
    }
}

private struct KeySettings: View {
    let helper: ProviderHelper
    @State private var typed: [AIProvider: String] = [:]
    @State private var problem: String?
    @State private var changes = 0

    var body: some View {
        Form {
            Section {
                Text("Ichor sends pages to a provider only after you review the exact request. Your key stays in the macOS Keychain. Providers may charge for requests.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(AIProvider.allCases, id: \.self) { provider in
                Section(provider.name) {
                    switch helper.keys.place(of: provider) {
                    case .environment: Text("Using the key in \(provider.keyVariable).").foregroundStyle(.secondary)
                    case .keychain: LabeledContent("Key saved in your Keychain") { Button("Remove Key") { attempt { try helper.keys.delete(provider) } } }
                    case nil:
                        HStack {
                            SecureField("API key", text: Binding(get: { typed[provider] ?? "" }, set: { typed[provider] = $0 })).textFieldStyle(.roundedBorder)
                            Button("Save") { attempt { try helper.keys.save(typed[provider] ?? "", for: provider); typed[provider] = nil } }.disabled((typed[provider] ?? "").isEmpty)
                        }
                    }
                }.id("\(provider)\(changes)")
            }
            if let problem { Text(problem).foregroundStyle(Color.garnet) }
        }.formStyle(.grouped)
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work(); problem = nil } catch { problem = error.localizedDescription }
        changes += 1
    }
}

private struct WebsiteSettings: View {
    let browser: Browser
    @State private var clearing: Profile?
    @State private var cleared: String?

    var body: some View {
        Form {
            ForEach(browser.profiles) { profile in
                let context = browser.context(for: profile)
                Section(profile.name) {
                    if context.decisions.isEmpty { Text("No website permissions saved.").foregroundStyle(.secondary) }
                    ForEach(context.decisions, id: \.self) { decision in
                        LabeledContent {
                            HStack { Text(decision.answer == .allow ? "Allowed" : "Denied").foregroundStyle(.secondary); Button("Forget") { context.forget(decision) } }
                        } label: { Text(decision.origin); Text(decision.permission.title) }
                    }
                    LabeledContent("Cookies, storage and caches") { Button("Clear…") { clearing = profile } }
                    if cleared == profile.name { Text("Cleared.").foregroundStyle(.secondary) }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Clear website data for \(clearing?.name ?? "")?", isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }), presenting: clearing) { profile in
            Button("Clear Website Data", role: .destructive) { Task { await browser.context(for: profile).clearWebsiteData(); cleared = profile.name } }
        } message: { _ in Text("You’ll be signed out of websites in this profile.") }
    }
}
