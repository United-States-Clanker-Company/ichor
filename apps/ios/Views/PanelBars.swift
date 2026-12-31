import IchorMetal
import IchorUI
import UIKit

final class PanelHeading: MetalCanvas {
    lazy var back = MetalButton("panel.back", "Back", in: self)
    lazy var title = MetalButton("workspace.switch", "Switch workspace", in: self)
    private lazy var label = UIAccessibilityElement(accessibilityContainer: self)
    var titleElement: NSObject { workspace ? title : label }
    lazy var edit = MetalButton("tabs.edit", "Reorder tabs", in: self)
    lazy var done = MetalButton("panel.done", "Done", in: self)
    var name = ""
    var canGoBack = false
    var workspace = false
    var embedded = false
    var editing = false
    var privateMode = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        clearColor = .nightPaper
    }

    override func compose() {
        done.isHidden = embedded
        back.isHidden = !canGoBack
        edit.isHidden = !workspace
        let mid = bounds.midY
        let tint = privateMode ? RGBA(hex: 0xD5AAFF) : .bone
        var left: CGFloat = 21
        var right: CGFloat = bounds.width - 11
        if !done.isHidden {
            done.frame = CGRect(x: right - 48, y: mid - 24, width: 48, height: 48)
            content.fillRect(done.frame.insetBy(dx: 7, dy: 7), color: done.active ? .raised : .chrome, radius: 17)
            content.drawIcon("xmark", in: done.frame.insetBy(dx: 17, dy: 17), color: .bone)
            right -= 48
        }
        if !edit.isHidden {
            edit.accessibilityLabel = editing ? "Finish reordering" : "Reorder tabs"
            edit.frame = CGRect(x: right - 48, y: mid - 24, width: 48, height: 48)
            content.toolButton(editing ? "checkmark" : "arrow.up.arrow.down", in: edit.frame, inset: 15, highlighted: edit.active,
                               tint: editing ? .garnet : .bone)
            right -= 48
        }
        if !back.isHidden {
            back.frame = CGRect(x: 5, y: mid - 24, width: 48, height: 48)
            content.toolButton("chevron.left", in: back.frame, inset: 15, highlighted: back.active)
            left = back.frame.maxX + 1
        }
        title.frame = CGRect(x: left, y: mid - 28, width: max(1, right - left), height: 56)
        title.isHidden = !workspace
        title.accessibilityTraits = [.button, .header]
        title.accessibilityValue = name
        label.accessibilityFrameInContainerSpace = title.frame
        label.accessibilityIdentifier = "panel.title"
        label.accessibilityLabel = name
        label.accessibilityTraits = [.staticText, .header]
        let size = typeSize(36, maximum: 43)
        let used = content.drawText(name, at: CGPoint(x: left, y: mid - RetainedLayer.measureText(name, role: .gothic, size: size).height / 2 - 2),
                                    role: .gothic, size: size, color: title.active ? .garnet : tint,
                                    maxWidth: max(20, right - left - (workspace ? 27 : 5)))
        if workspace {
            content.drawIcon("chevron.down", in: CGRect(x: left + used + 9, y: mid - 7, width: 15, height: 15), color: .muted)
        }
        accessibilityElements = (canGoBack ? [back] : []) + [titleElement] + [edit, done].filter { !$0.isHidden }
    }
}

final class TabActions: MetalCanvas {
    lazy var mode = MetalButton("tabs.private", "Private browsing", in: self)
    lazy var newTab = MetalButton("tabs.new", "New tab", in: self)
    lazy var recent = MetalButton("tabs.closed", "Recently closed", in: self)
    var privateMode = false { didSet { if oldValue != privateMode { setNeedsLayout() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clearColor = .nightPaper
    }

    override func compose() {
        content.fillRect(CGRect(x: 18, y: 0, width: bounds.width - 36, height: 1 / scale), color: .borderSubtle)
        let mid = bounds.midY
        let privateTint = RGBA(hex: 0xD5AAFF)
        mode.accessibilityLabel = privateMode ? "Leave private browsing" : "Private browsing"
        mode.accessibilityTraits = privateMode ? [.button, .selected] : .button
        mode.frame = CGRect(x: 14, y: mid - 24, width: 48, height: 48)
        content.toolButton("eyeglasses", in: mode.frame, inset: 11, highlighted: mode.active, tint: privateMode ? privateTint : .bone)
        recent.frame = CGRect(x: bounds.width - 62, y: mid - 24, width: 48, height: 48)
        recent.accessibilityLabel = privateMode ? "Close all private tabs" : "Recently closed"
        content.toolButton(privateMode ? "trash" : "clock.arrow.circlepath", in: recent.frame, inset: 13, highlighted: recent.active)
        let width = min(bounds.width - 136, 170)
        newTab.frame = CGRect(x: bounds.midX - width / 2, y: mid - 24, width: width, height: 48)
        let color: RGBA = privateMode ? privateTint : .bone
        content.fillRect(newTab.frame, color: newTab.active ? .raised : .chrome, radius: 16, borderWidth: 1, borderColor: .borderSubtle)
        let size = typeSize(16, maximum: 21)
        let text = min(width - 46, RetainedLayer.measureText("New tab", role: .semibold, size: size).width)
        let left = midPointX(text + 26)
        content.drawIcon("plus", in: CGRect(x: left, y: mid - 10, width: 20, height: 20), color: privateMode ? privateTint : .garnet)
        content.drawText("New tab", at: CGPoint(x: left + 26, y: mid - size * 0.59), role: .semibold, size: size, color: color, maxWidth: width - 42)
        accessibilityElements = [mode, newTab, recent]
    }

    private func midPointX(_ width: CGFloat) -> CGFloat { bounds.midX - width / 2 }
}
