import SwiftUI
import UniformTypeIdentifiers

struct DownloadsPanel: View {
    let browser: Browser

    var body: some View {
        PanelSurface(width: 560) {
            PanelTitle(text: "Downloads") { browser.panel = nil }
            Divider().overlay(.white.opacity(0.1))
            if browser.downloads.items.isEmpty {
                EmptyNote(title: "Nothing downloaded yet", detail: "Files you save go to \(browser.downloads.folder.lastPathComponent). Option-click a link to download it.")
            } else {
                ScrollView { LazyVStack(spacing: 0) { ForEach(browser.downloads.items) { DownloadRow(item: $0, browser: browser) } }.padding(8) }
                    .frame(maxHeight: min(400, CGFloat(browser.downloads.items.count) * 58 + 16))
                Divider().overlay(.white.opacity(0.1))
                HStack { Spacer(); Button("Clear List") { browser.downloads.clear() }.controlSize(.small) }.padding(10)
            }
        }
    }
}

private struct DownloadRow: View {
    let item: Downloads.Item
    let browser: Browser

    private var status: String {
        let received = item.record.received.formatted(.byteCount(style: .file))
        switch item.record.state {
        case .running: return item.record.expected > 0 ? "\(received) of \(item.record.expected.formatted(.byteCount(style: .file)))" : received
        case .finished: return received
        case .cancelled: return item.record.resume == nil ? "Cancelled" : "Paused at \(received)"
        case .interrupted: return "Stopped when Ichor quit"
        case .failed: return item.record.problem ?? "Failed"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: item.record.file.pathExtension) ?? .data)).resizable().frame(width: 28, height: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.record.file.lastPathComponent).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                if item.record.state == .running {
                    ProgressView(value: item.fraction).progressViewStyle(.linear).controlSize(.small).tint(.garnet)
                }
                Text(status).font(.system(size: 11).monospacedDigit()).foregroundStyle(item.record.state == .failed ? Color.garnet : .secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            switch item.record.state {
            case .running: Tool("xmark", "Cancel Download") { Task { await browser.downloads.cancel(item) } }
            case .finished:
                Tool("magnifyingglass", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.record.file]) }
            default:
                Tool("arrow.clockwise", item.record.resume == nil ? "Try Again" : "Resume") {
                    if let profile = browser.profiles.first(where: { $0.id == item.record.profile }) { browser.downloads.retry(item, in: browser.context(for: profile)) }
                }
                Tool("trash", "Remove") { browser.downloads.remove(item) }
            }
        }
        .padding(.horizontal, 8).frame(height: 58)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if item.record.state == .finished { NSWorkspace.shared.open(item.record.file) } }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Open") { if item.record.state == .finished { NSWorkspace.shared.open(item.record.file) } }
    }
}

struct WorkspacesPanel: View {
    let browser: Browser
    @State private var name = ""
    @State private var profile: UUID?
    @State private var newProfile = ""
    @State private var addingProfile = false
    @State private var deletingWorkspace: Workspace?
    @State private var deletingProfile: Profile?
    @FocusState private var focused: Bool

    var body: some View {
        PanelSurface(width: 560) {
            PanelTitle(text: "Workspaces") { browser.panel = nil }
            Divider().overlay(.white.opacity(0.1))
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(browser.workspaces) { WorkspaceRow(workspace: $0, browser: browser) { deletingWorkspace = $0 } }
                    HStack(spacing: 8) {
                        TextField("New workspace name", text: $name).textFieldStyle(.roundedBorder).focused($focused).onSubmit(create)
                        Picker("Profile", selection: $profile) {
                            ForEach(browser.profiles) { Text($0.name).tag(Optional($0.id)) }
                        }.labelsHidden().frame(width: 140).help("Tabs in this workspace use this profile’s sign-ins and history")
                        Button("Create", action: create).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 12)
                    Divider().overlay(.white.opacity(0.1))
                    Text("Profiles").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.top, 12)
                    Text("Each profile keeps its own sign-ins, website data and history.").font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 8)
                    ForEach(browser.profiles) { item in
                        HStack {
                            Text(item.name).font(.system(size: 13))
                            Text("\(browser.workspaces.filter { $0.context.profile.id == item.id }.count) workspaces").font(.system(size: 11)).foregroundStyle(.secondary)
                            Spacer()
                            Tool("trash", "Delete \(item.name)") { deletingProfile = item }.disabled(browser.profiles.count == 1)
                        }.padding(.horizontal, 8).frame(height: 32)
                    }
                    HStack(spacing: 8) {
                        TextField("New profile name", text: $newProfile).textFieldStyle(.roundedBorder).onSubmit(addProfile)
                        Button("Add Profile", action: addProfile).disabled(newProfile.trimmingCharacters(in: .whitespaces).isEmpty || addingProfile)
                    }.padding(.horizontal, 8).padding(.vertical, 8)
                }.padding(8)
            }.frame(maxHeight: 480).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { profile = browser.workspace.context.profile.id; focused = true }
        .confirmationDialog("Delete \(deletingWorkspace?.name ?? "")?", isPresented: Binding(get: { deletingWorkspace != nil }, set: { if !$0 { deletingWorkspace = nil } }), presenting: deletingWorkspace) { item in
            Button("Delete Workspace", role: .destructive) { browser.delete(item) }
        } message: { Text("Its \($0.tabs.count) tabs will close and can’t be reopened. Sign-ins and history stay in the profile.") }
        .confirmationDialog("Delete the \(deletingProfile?.name ?? "") profile?", isPresented: Binding(get: { deletingProfile != nil }, set: { if !$0 { deletingProfile = nil } }), presenting: deletingProfile) { item in
            Button("Delete Profile", role: .destructive) { Task { await browser.delete(item) } }
        } message: { _ in Text("This deletes its workspaces, sign-ins, website data and history from this Mac. It can’t be undone.") }
    }

    private func create() {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        browser.newWorkspace(named: String(clean.prefix(60)), profile: browser.profiles.first { $0.id == profile })
        browser.panel = nil
    }

    private func addProfile() {
        let clean = newProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !addingProfile else { return }
        addingProfile = true
        Task { profile = await browser.newProfile(named: String(clean.prefix(60))).id; newProfile = ""; addingProfile = false }
    }
}

private struct WorkspaceRow: View {
    let workspace: Workspace
    let browser: Browser
    let delete: (Workspace) -> Void
    @State private var name = ""

    var body: some View {
        HStack(spacing: 8) {
            Capsule().fill(workspace === browser.workspace ? Color.garnet : .clear).frame(width: 2.5, height: 20)
            TextField("Name", text: $name).textFieldStyle(.plain).font(.system(size: 14, weight: .medium))
                .onSubmit { browser.rename(workspace, to: name) }.accessibilityLabel("Workspace name")
            Text("\(workspace.tabs.count) tabs · \(workspace.context.profile.name)").font(.system(size: 12)).foregroundStyle(.secondary).fixedSize()
            Button("Open") { browser.open(workspace); browser.panel = nil }.controlSize(.small).disabled(workspace === browser.workspace)
            Tool("trash", "Delete \(workspace.name)") { delete(workspace) }.disabled(browser.workspaces.count == 1)
        }
        .padding(.trailing, 4).frame(height: 38)
        .onAppear { name = workspace.name }
        .onDisappear { if name != workspace.name { browser.rename(workspace, to: name) } }
    }
}
