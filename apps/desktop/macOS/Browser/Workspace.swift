import Foundation
import Observation

/// Tabs, groups and panes that belong together, all using one profile.
@MainActor @Observable final class Workspace: Identifiable {
    struct Section: Identifiable {
        enum Kind: Hashable { case pinned, group(TabGroup), loose }
        var kind: Kind
        var tabs: [Tab]
        var id: Kind { kind }
    }

    let id: UUID
    var name: String
    let context: WebContext
    /// Always in display order: pinned tabs, then each group's tabs, then the rest.
    private(set) var tabs: [Tab]
    private(set) var groups: [TabGroup]
    var layout: Layout

    init(name: String, context: WebContext) {
        id = UUID()
        self.name = name
        self.context = context
        let first = Tab(context: context)
        tabs = [first]
        groups = []
        layout = Layout(first.id)
    }

    init(_ record: WorkspaceRecord, tabs saved: [TabRecord], context: WebContext) {
        id = record.id
        name = record.name
        self.context = context
        groups = record.groups
        let restored = saved.isEmpty ? [Tab(context: context)] : saved.map { Tab(context: context, record: $0) }
        tabs = restored
        layout = .restored(record.layout, tabs: restored.map(\.id))
        arrange()
    }

    var record: WorkspaceRecord {
        WorkspaceRecord(id: id, name: name, profile: context.profile.id, groups: groups, layout: layout)
    }

    var focused: Tab { self[layout.focus] ?? tabs[0] }
    var visible: [Tab] { layout.tabs.compactMap { self[$0] } }
    subscript(id: UUID) -> Tab? { tabs.first { $0.id == id } }

    var sections: [Section] {
        var result = [Section(kind: .pinned, tabs: tabs.filter(\.pinned))]
        result += groups.map { group in Section(kind: .group(group), tabs: tabs.filter { $0.group == group.id }) }
        result.append(Section(kind: .loose, tabs: tabs.filter { !$0.pinned && $0.group == nil }))
        return result
    }

    private func arrange() {
        let known = Set(groups.map(\.id))
        for tab in tabs where tab.pinned || tab.group.map({ !known.contains($0) }) ?? false { tab.group = nil }
        tabs = tabs.filter(\.pinned) + groups.flatMap { group in tabs.filter { $0.group == group.id } } + tabs.filter { !$0.pinned && $0.group == nil }
    }

    func insert(_ tab: Tab, after other: Tab? = nil) {
        if let other, let index = tabs.firstIndex(where: { $0 === other }) {
            tab.group = other.group
            tabs.insert(tab, at: index + 1)
        } else {
            tabs.append(tab)
        }
        arrange()
    }

    /// Removes a tab from the list and its pane. The workspace always keeps one tab.
    func remove(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: index)
        if tabs.isEmpty { tabs = [Tab(context: context)] }
        let hidden = tabs.filter { !layout.tabs.contains($0.id) }
        // Stay near the closed tab, and never show a tab in two panes.
        let next = tabs[min(index, tabs.count - 1)]
        let fallback = hidden.contains { $0 === next } ? next : hidden.first ?? next
        layout.remove(tab.id, fallback: fallback.id)
    }

    enum Destination { case pinned, loose, group(UUID) }

    /// Moves a tab into a section, before `other` or at the end.
    func move(_ tab: Tab, to destination: Destination, before other: Tab? = nil) {
        guard tab !== other, let from = tabs.firstIndex(where: { $0 === tab }) else { return }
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
    func nudge(_ tab: Tab, by step: Int) {
        guard let section = sections.first(where: { $0.tabs.contains { $0 === tab } }),
              let index = section.tabs.firstIndex(where: { $0 === tab }), section.tabs.indices.contains(index + step),
              let a = tabs.firstIndex(where: { $0 === tab }), let b = tabs.firstIndex(where: { $0 === section.tabs[index + step] }) else { return }
        tabs.swapAt(a, b)
    }

    @discardableResult
    func group(_ members: [Tab], named name: String) -> TabGroup {
        let group = TabGroup(name: name)
        groups.append(group)
        for tab in members { tab.pinned = false; tab.group = group.id }
        arrange()
        return group
    }

    func update(_ group: UUID, _ change: (inout TabGroup) -> Void) {
        if let index = groups.firstIndex(where: { $0.id == group }) { change(&groups[index]) }
    }

    func ungroup(_ group: UUID) {
        groups.removeAll { $0.id == group }
        arrange()
    }
}
