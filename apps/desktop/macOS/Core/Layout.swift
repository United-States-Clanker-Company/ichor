import Foundation

/// The panes of a window. Every pane shows one tab, no tab appears twice and one pane has focus.
struct Layout: Codable, Equatable, Sendable {
    enum Axis: String, Codable, Sendable { case row, column }

    struct Split: Codable, Equatable, Sendable, Identifiable {
        var id = UUID()
        var axis: Axis
        var fraction: Double
        var first: Node
        var second: Node
    }

    indirect enum Node: Codable, Equatable, Sendable {
        case tab(UUID), split(Split)

        var tabs: [UUID] {
            switch self {
            case .tab(let id): [id]
            case .split(let split): split.first.tabs + split.second.tabs
            }
        }

        fileprivate func replacing(_ id: UUID, with node: Node) -> Node {
            switch self {
            case .tab(let current): return current == id ? node : self
            case .split(var split):
                split.first = split.first.replacing(id, with: node)
                split.second = split.second.replacing(id, with: node)
                return .split(split)
            }
        }

        fileprivate func removing(_ id: UUID) -> Node? {
            switch self {
            case .tab(let current): return current == id ? nil : self
            case .split(var split):
                guard let first = split.first.removing(id) else { return split.second }
                guard let second = split.second.removing(id) else { return first }
                split.first = first
                split.second = second
                return .split(split)
            }
        }

        fileprivate func resizing(_ id: UUID, to fraction: Double) -> Node {
            guard case .split(var split) = self else { return self }
            if split.id == id {
                split.fraction = min(0.85, max(0.15, fraction))
            } else {
                split.first = split.first.resizing(id, to: fraction)
                split.second = split.second.resizing(id, to: fraction)
            }
            return .split(split)
        }
    }

    static let maximumPanes = 4
    private(set) var root: Node
    private(set) var focus: UUID

    init(_ tab: UUID) {
        root = .tab(tab)
        focus = tab
    }

    var tabs: [UUID] { root.tabs }
    var isSplit: Bool { tabs.count > 1 }

    /// Focuses the pane already showing the tab, or shows it in the focused pane.
    mutating func show(_ tab: UUID) {
        if !tabs.contains(tab) { root = root.replacing(focus, with: .tab(tab)) }
        focus = tab
    }

    /// Opens a pane beside the focused one. Returns false when the tab is visible or there is no room.
    @discardableResult
    mutating func split(_ axis: Axis, showing tab: UUID) -> Bool {
        guard !tabs.contains(tab), tabs.count < Self.maximumPanes else { return false }
        root = root.replacing(focus, with: .split(Split(axis: axis, fraction: 0.5, first: .tab(focus), second: .tab(tab))))
        focus = tab
        return true
    }

    /// Closes a tab's pane. The last pane shows `fallback` instead.
    mutating func remove(_ tab: UUID, fallback: UUID) {
        guard tabs.contains(tab) else { return }
        let index = tabs.firstIndex(of: tab)!
        root = root.removing(tab) ?? .tab(fallback)
        if focus == tab { focus = tabs[min(index, tabs.count - 1)] }
    }

    mutating func resize(_ split: UUID, to fraction: Double) { root = root.resizing(split, to: fraction) }

    mutating func focusNext(_ step: Int) {
        let all = tabs
        guard let index = all.firstIndex(of: focus) else { return }
        focus = all[(index + step + all.count) % all.count]
    }

    /// Repairs a saved layout against the tabs that still exist.
    static func restored(_ saved: Layout?, tabs: [UUID]) -> Layout {
        let known = Set(tabs)
        guard var layout = saved, Set(layout.tabs).count == layout.tabs.count, layout.tabs.count <= maximumPanes else {
            return Layout(tabs[0])
        }
        for id in layout.tabs where !known.contains(id) {
            guard layout.isSplit else { return Layout(tabs[0]) }
            layout.remove(id, fallback: tabs[0])
        }
        if !layout.tabs.contains(layout.focus) { layout.focus = layout.tabs[0] }
        return layout
    }
}
