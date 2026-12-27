import SwiftUI

/// The site's initial, cut like a manuscript capital. It needs no network request, so it reveals nothing.
struct Initial: View {
    let tab: Tab

    private var letter: String? {
        guard let url = tab.url, !url.isFileURL else { return nil }
        let host = url.host?.replacingOccurrences(of: "www.", with: "", options: .anchored) ?? ""
        return host.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() }
    }

    var body: some View {
        Group {
            if tab.url == nil {
                Artwork(name: "Mark").scaledToFit().padding(1)
            } else if let letter {
                Text(letter).font(.gothic(17)).foregroundStyle(Color.bone).offset(y: -1)
            } else {
                Image(systemName: "doc.text").font(.system(size: 11)).foregroundStyle(Color.bone)
            }
        }
        .frame(width: 20, height: 20)
        .background(tab.url == nil ? .clear : Color(hex: 0x3A0F17), in: RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
    }
}

private struct TabMark: View {
    let tab: Tab

    var body: some View {
        if tab.web?.loading == true { ProgressView().controlSize(.mini).frame(width: 20, height: 20) }
        else { Initial(tab: tab).opacity(tab.isResting ? 0.6 : 1) }
    }
}

private struct TabRow: View {
    let tab: Tab
    let browser: Browser
    let collapsed: Bool
    @State private var hovered = false
    @State private var targeted = false

    private var isFocused: Bool { tab.isFocused }

    private var status: String {
        var parts: [String] = []
        if tab.pinned { parts.append("pinned") }
        if tab.isResting { parts.append("resting") }
        if tab.web?.loading == true { parts.append("loading") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 2) {
            Button { browser.select(tab) } label: {
                HStack(spacing: 9) {
                    TabMark(tab: tab)
                    if !collapsed {
                        Text(tab.title).font(.system(size: 13, weight: isFocused ? .medium : .regular)).lineLimit(1)
                        Spacer(minLength: 0)
                        if tab.keptAwake { Image(systemName: "sun.min").font(.system(size: 10)).foregroundStyle(.secondary).accessibilityHidden(true) }
                    }
                }
                .padding(.leading, collapsed ? 0 : 10).frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: collapsed ? .center : .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tab.title).accessibilityValue(status)
            .accessibilityAddTraits(isFocused ? .isSelected : [])
            if !collapsed && (hovered || isFocused) {
                Button { browser.close(tab) } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 24, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Close Tab").accessibilityLabel("Close " + tab.title)
            }
        }
        .padding(.trailing, collapsed ? 0 : 4)
        .foregroundStyle(.white.opacity(isFocused ? 0.96 : tab.isResting ? 0.5 : 0.74))
        .background(isFocused ? Color.raised : tab.isVisible ? Color.chrome : hovered ? .white.opacity(0.05) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .leading) {
            if isFocused { Capsule().fill(Color.garnet).frame(width: 2.5, height: 18).padding(.leading, 1) }
        }
        .overlay(alignment: .top) { if targeted { Capsule().fill(Color.garnet).frame(height: 2) } }
        .help(collapsed ? tab.title : "")
        .onHover { hovered = $0 }
        .draggable(tab.id.uuidString) { Text(tab.title).lineLimit(1).padding(8) }
        .dropDestination(for: String.self) { ids, _ in
            guard let moved = ids.first.flatMap(UUID.init(uuidString:)).flatMap({ browser.workspace[$0] }) else { return false }
            browser.move(moved, to: tab.pinned ? .pinned : tab.group.map { .group($0) } ?? .loose, before: tab)
            return true
        } isTargeted: { targeted = $0 }
        .contextMenu {
            Button(tab.pinned ? "Unpin Tab" : "Pin Tab") { browser.togglePin(tab) }
            Menu("Move to Group") {
                ForEach(browser.workspace.groups) { group in Button(group.name) { browser.move(tab, to: .group(group.id)) } }
                if !browser.workspace.groups.isEmpty { Divider() }
                Button("New Group") { browser.select(tab); browser.groupSelected() }
                if tab.group != nil { Button("No Group") { browser.move(tab, to: .loose) } }
            }
            Button("Open in Split") { browser.split(.row, with: tab) }.disabled(tab.isVisible)
            Button(tab.keptAwake ? "Allow Tab to Rest" : "Keep Tab Awake") { tab.keptAwake.toggle(); browser.saveLater() }
            Divider()
            Button("Close Tab") { browser.close(tab) }
        }
    }
}

private struct GroupHeader: View {
    let group: TabGroup
    let count: Int
    let browser: Browser
    let collapsed: Bool
    @State private var name = ""
    @State private var renaming = false
    @State private var targeted = false
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 7) {
            Button { browser.update(group.id) { $0.collapsed.toggle() } } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).rotationEffect(.degrees(group.collapsed ? 0 : 90))
                        .foregroundStyle(Color.garnet)
                    if !collapsed && !renaming { Text(group.name).font(.system(size: 12, weight: .semibold)).lineLimit(1) }
                    if group.collapsed { Text("\(count)").font(.system(size: 11)).foregroundStyle(.secondary) }
                    if !renaming { Spacer(minLength: 0) }
                }.frame(maxWidth: renaming ? nil : .infinity, minHeight: 28, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("\(group.name), \(count) tabs").accessibilityValue(group.collapsed ? "collapsed" : "expanded")
            if renaming {
                TextField("Group name", text: $name).textFieldStyle(.plain).font(.system(size: 12, weight: .semibold)).focused($editing)
                    .onSubmit { commit() }.onExitCommand { renaming = false }
                    .onChange(of: editing) { if !editing { commit() } }
            }
        }
        .padding(.horizontal, collapsed ? 8 : 9)
        .background(targeted ? Color.garnet.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .help(collapsed ? group.name : "")
        .dropDestination(for: String.self) { ids, _ in
            guard let moved = ids.first.flatMap(UUID.init(uuidString:)).flatMap({ browser.workspace[$0] }) else { return false }
            browser.move(moved, to: .group(group.id))
            return true
        } isTargeted: { targeted = $0 }
        .contextMenu {
            Button("Rename Group") { name = group.name; renaming = true; editing = true }
            Button("Ungroup Tabs") { browser.ungroup(group.id) }
            Button("Close Group") { for tab in browser.tabs where tab.group == group.id { browser.close(tab) }; browser.ungroup(group.id) }
        }
    }

    private func commit() {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if renaming && !clean.isEmpty { browser.update(group.id) { $0.name = String(clean.prefix(60)) } }
        renaming = false
    }
}

/// Watches the selection on its own, so a change does not rebuild the list.
private struct SelectionFollower: View {
    let browser: Browser
    let show: (UUID) -> Void

    var body: some View { Color.clear.onChange(of: browser.selected.id, initial: true) { show(browser.selected.id) } }
}

struct Sidebar: View {
    @Bindable var browser: Browser
    private var collapsed: Bool { browser.settings.sidebarCollapsed }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 40)
            header
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 2) {
                        ForEach(browser.workspace.sections) { section in
                            switch section.kind {
                            case .group(let group):
                                GroupHeader(group: group, count: section.tabs.count, browser: browser, collapsed: collapsed).padding(.top, 8)
                                if !group.collapsed { rows(section.tabs).padding(.leading, collapsed ? 0 : 8) }
                            case .pinned:
                                rows(section.tabs)
                                if !section.tabs.isEmpty { Divider().overlay(.white.opacity(0.1)).padding(.vertical, 5).padding(.horizontal, 8) }
                            case .loose:
                                rows(section.tabs).padding(.top, 0)
                            }
                        }
                    }
                    .padding(.horizontal, 8).padding(.bottom, 8)
                }
                .background(SelectionFollower(browser: browser) { proxy.scrollTo($0) })
            }
            footer
        }
        .background(Color.ink)
        .accessibilityElement(children: .contain).accessibilityLabel("Tabs")
    }

    private func rows(_ tabs: [Tab]) -> some View {
        ForEach(tabs) { TabRow(tab: $0, browser: browser, collapsed: collapsed).id($0.id) }
    }

    private var header: some View {
        Menu {
            ForEach(browser.workspaces) { item in
                Button { browser.open(item) } label: {
                    if item === browser.workspace { Label(item.name, systemImage: "checkmark") } else { Text(item.name) }
                }
            }
            if !browser.isPrivate {
                Divider()
                CommandButton(id: "workspace.new", browser: browser)
                CommandButton(id: "workspace.manage", browser: browser)
            }
        } label: {
            if collapsed {
                Text(String(browser.workspace.name.prefix(1))).font(.gothic(24)).foregroundStyle(Color.bone).frame(maxWidth: .infinity)
            } else {
                HStack(spacing: 7) {
                    Text(browser.workspace.name).font(.gothic(25)).foregroundStyle(Color.bone).lineLimit(1)
                    if browser.profiles.count > 1 { Text(browser.workspace.context.profile.name).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
            }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .padding(.horizontal, collapsed ? 0 : 8).frame(height: 40).padding(.bottom, 4)
        .accessibilityLabel("Workspace, \(browser.workspace.name)").help("Switch Workspace")
        .disabled(browser.isPrivate)
    }

    private var footer: some View {
        let layout = collapsed ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            CommandTool(id: "tab.new", icon: "plus", browser: browser)
            if !collapsed { Spacer() }
            Button { Commands.run("view.downloads", in: browser) } label: {
                ZStack {
                    if !browser.downloads.running.isEmpty {
                        Circle().stroke(.white.opacity(0.16), lineWidth: 2)
                        Circle().trim(from: 0, to: browser.downloads.fraction ?? 0.25).stroke(Color.garnet, lineWidth: 2).rotationEffect(.degrees(-90))
                    }
                    Image(systemName: "arrow.down").font(.system(size: 12, weight: .semibold))
                }
                .frame(width: 24, height: 24).frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Downloads").accessibilityLabel("Downloads")
            .accessibilityValue(browser.downloads.running.isEmpty ? "" : "\(browser.downloads.running.count) in progress")
            CommandTool(id: "view.sidebar", icon: "sidebar.left", browser: browser)
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .foregroundStyle(.white.opacity(0.8))
    }
}
