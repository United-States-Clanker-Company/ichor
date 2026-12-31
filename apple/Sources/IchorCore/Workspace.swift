import Foundation

/// Tabs, groups and panes that belong together, all using one profile.
@MainActor public final class BrowserWorkspace<Context: PageContext, Reader: ReadingSession, Frame: LocalFrame>: Identifiable {
    public typealias Tab = BrowserTab<Context, Reader, Frame>

    public struct Section: Identifiable {
        public enum Kind: Hashable { case pinned, group(TabGroup), loose }
        public var kind: Kind
        public var tabs: [Tab]
        public var id: Kind { kind }
    }

    public let id: UUID
    public var name: String
    public let context: Context
    /// Always in display order: pinned tabs, then each group's tabs, then the rest.
    public private(set) var tabs: [Tab]
    public private(set) var groups: [TabGroup]
    public var layout: Layout

    public init(name: String, context: Context) {
        id = UUID()
        self.name = name
        self.context = context
        let first = Tab(context: context)
        tabs = [first]
        groups = []
        layout = Layout(first.id)
        first.owner = self
    }

    public init(_ record: WorkspaceRecord, tabs saved: [TabRecord], context: Context) {
        id = record.id
        name = record.name
        self.context = context
        var groupIDs = Set<UUID>(), tabIDs = Set<UUID>()
        groups = record.groups.filter { groupIDs.insert($0.id).inserted }
        var restored = saved.filter {
            record.profile == context.profile.id && $0.workspace == record.id && tabIDs.insert($0.id).inserted
        }.map { Tab(context: context, record: $0) }
        if restored.isEmpty { restored.append(Tab(context: context)) }
        tabs = restored
        layout = .restored(record.layout, tabs: restored.map(\.id))
        for tab in restored { tab.owner = self }
        arrange()
    }

    public var record: WorkspaceRecord {
        WorkspaceRecord(id: id, name: name, profile: context.profile.id, groups: groups, layout: layout)
    }

    public var focused: Tab { self[layout.focus] ?? tabs[0] }
    public var visible: [Tab] { layout.tabs.compactMap { self[$0] } }
    public subscript(id: UUID) -> Tab? { tabs.first { $0.id == id } }

    public var sections: [Section] {
        var result = [Section(kind: .pinned, tabs: [])]
        var index: [UUID: Int] = [:]
        for group in groups {
            index[group.id] = result.count
            result.append(Section(kind: .group(group), tabs: []))
        }
        let loose = result.count
        result.append(Section(kind: .loose, tabs: []))
        for tab in tabs {
            let section = tab.pinned ? 0 : tab.group.flatMap { index[$0] } ?? loose
            result[section].tabs.append(tab)
        }
        return result
    }

    private func arrange() {
        let known = Set(groups.map(\.id))
        for tab in tabs {
            if let group = tab.group, tab.pinned || !known.contains(group) { tab.group = nil }
        }
        tabs = sections.flatMap(\.tabs)
    }

    public func insert(_ tab: Tab, after other: Tab? = nil) {
        guard !tab.isClosed, tab.owner == nil, tab.context === context, self[tab.id] == nil else { return }
        tab.owner = self
        if let other, let index = tabs.firstIndex(where: { $0 === other }) {
            tab.group = other.group
            tabs.insert(tab, at: index + 1)
            if !other.pinned && !tab.pinned { return }
        } else {
            tabs.append(tab)
            if !tab.pinned && tab.group == nil { return }
        }
        arrange()
    }

    /// Removes a tab from the list and its pane. The workspace always keeps one tab.
    public func remove(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: index)
        tab.owner = nil
        if tabs.isEmpty {
            let first = Tab(context: context)
            first.owner = self
            tabs = [first]
        }
        guard layout.tabs.contains(tab.id) else { return }
        // Only removing the last visible pane needs a replacement.
        layout.remove(tab.id, fallback: tabs[min(index, tabs.count - 1)].id)
    }

    public enum Destination { case pinned, loose, group(UUID) }

    /// Moves a tab into a section, before `other` or at the end.
    public func move(_ tab: Tab, to destination: Destination, before other: Tab? = nil) {
        guard tab !== other, let from = tabs.firstIndex(where: { $0 === tab }) else { return }
        if let other, other.owner !== self { return }
        if case .group(let id) = destination, !groups.contains(where: { $0.id == id }) { return }
        tabs.remove(at: from)
        switch destination {
        case .pinned: tab.pinned = true; tab.group = nil
        case .loose: tab.pinned = false; tab.group = nil
        case .group(let id): tab.pinned = false; tab.group = id
        }
        let index = other.flatMap { other in tabs.firstIndex { $0 === other } } ?? tabs.count
        tabs.insert(tab, at: index)
        arrange()
    }

    /// Moves a tab one place within its section.
    public func nudge(_ tab: Tab, by step: Int) {
        guard let from = tabs.firstIndex(where: { $0 === tab }), step >= -from, step < tabs.count - from else { return }
        let other = tabs[from + step]
        guard other.pinned == tab.pinned, other.group == tab.group else { return }
        tabs.swapAt(from, from + step)
    }

    @discardableResult
    public func group(_ members: [Tab], named name: String) -> TabGroup {
        let group = TabGroup(name: name)
        groups.append(group)
        for tab in members where tab.owner === self { tab.pinned = false; tab.group = group.id }
        arrange()
        return group
    }

    public func update(_ group: UUID, _ change: (inout TabGroup) -> Void) {
        guard let index = groups.firstIndex(where: { $0.id == group }) else { return }
        var updated = groups[index]
        change(&updated)
        updated.id = group
        groups[index] = updated
    }

    public func ungroup(_ group: UUID) {
        groups.removeAll { $0.id == group }
        arrange()
    }
}
