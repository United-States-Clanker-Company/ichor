import AppKit
import IchorCore
import IchorMetal

/// Interactive hit target aligned with the presented scene geometry.
struct HitTarget {
    enum Kind {
        case button(id: String)
        case textField(id: String)
        case tab(UUID)
        case closeTab(UUID)
        case groupHeader(UUID)
        case sidebarDivider
        case splitDivider(UUID, axis: Layout.Axis, length: CGFloat, fraction: Double)
        case documentLink(URL, owner: UUID)
        case documentControl(id: Int, visit: UUID)
        case prompt(UUID, control: String)
        case backdropDismiss
        case scrollArea(id: String)
    }
    var frame: CGRect // window coordinates, top-left origin, points
    var kind: Kind
    var cursor: NSCursor = .arrow
    var tooltip: String = ""
}

/// Accessibility node emitted alongside visual geometry so AX matches the presented frame.
struct A11yNode {
    var id: String
    var role: NSAccessibility.Role
    var subrole: NSAccessibility.Subrole?
    var label: String
    var value: String = ""
    var frame: CGRect // window coordinates, top-left origin, points
    var selected: Bool = false
    var enabled: Bool = true
    var onPress: (@MainActor () -> Void)?
}

@MainActor final class DesktopLayer: RetainedLayer {
    var pane: UUID?
    var modal = false
    var hitTargets: [HitTarget] = []
    var a11yNodes: [A11yNode] = []

    typealias ControlAction = @MainActor (HitTarget.Kind, CGPoint) -> Void

    func addControl(_ hit: HitTarget, id: String, role: NSAccessibility.Role, label: String, value: String = "",
                    enabled: Bool = true, selected: Bool = false, action: @escaping ControlAction) {
        let visible = hit.frame.intersection(clipRect)
        guard !visible.isEmpty else { return }
        hitTargets.append(hit)
        var node = A11yNode(id: id, role: role, label: label, value: value, frame: visible,
                            selected: selected, enabled: enabled)
        if enabled {
            node.onPress = { action(hit.kind, CGPoint(x: visible.midX, y: visible.midY)) }
        }
        a11yNodes.append(node)
    }

    override func clear(clipRect: CGRect, scale: CGFloat) {
        super.clear(clipRect: clipRect, scale: scale)
        pane = nil
        modal = false
        hitTargets.removeAll(keepingCapacity: true)
        a11yNodes.removeAll(keepingCapacity: true)
    }
}
