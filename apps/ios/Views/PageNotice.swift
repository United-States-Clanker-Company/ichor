import IchorMetal
import IchorUI
import UIKit

final class PageNotice: MetalCanvas {
    var message = "" { didSet { setNeedsLayout() } }
    lazy var retry = MetalButton("error.retry", "Try again", in: self)

    override func compose() {
        let width = min(bounds.width - 48, 430)
        let size = typeSize(17, maximum: 24)
        let lines = message.prefix(600).split(separator: " ").reduce(into: [""]) { words, word in
            let next = words.last!.isEmpty ? String(word) : words.last! + " " + word
            if words.last!.isEmpty || RetainedLayer.measureText(next, size: size).width <= width { words[words.count - 1] = next }
            else { words.append(String(word)) }
        }
        let room = bounds.height - 80 - safeAreaInsets.bottom
        let iconHeight: CGFloat = room < 260 ? 0 : 64
        let count = min(lines.count, max(1, Int((room - 84 - iconHeight) / (size * 1.45))))
        let titleY = max(8, (room - iconHeight - CGFloat(count) * size * 1.45 - 66) * 0.49)
        if iconHeight > 0 {
            content.drawIcon("exclamationmark.circle", in: CGRect(x: bounds.midX - 21, y: titleY, width: 42, height: 42), color: .garnet)
        }
        var y = titleY + iconHeight
        for line in lines.prefix(count) {
            content.drawText(line, at: CGPoint(x: bounds.midX, y: y), size: size, color: .bone, maxWidth: width, centered: true)
            y += size * 1.45
        }
        let title = retry.accessibilityLabel ?? "Try again"
        let buttonWidth = min(width, max(136, RetainedLayer.measureText(title, role: .semibold, size: size).width + 32))
        retry.frame = CGRect(x: bounds.midX - buttonWidth / 2, y: y + 18, width: buttonWidth, height: 48)
        content.addressBackground(retry.frame, focused: retry.active, radius: 14)
        content.drawText(title, at: CGPoint(x: bounds.midX, y: retry.frame.midY - size * 0.59), role: .semibold,
                         size: size, color: .bone, maxWidth: buttonWidth - 16, centered: true)
        let label = UIAccessibilityElement(accessibilityContainer: self)
        label.accessibilityLabel = message
        label.accessibilityTraits = .staticText
        label.accessibilityFrameInContainerSpace = CGRect(x: bounds.midX - width / 2, y: titleY, width: width, height: y - titleY)
        accessibilityElements = [label, retry]
    }
}

final class Confirmation: MetalCanvas {
    private var timeout: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isOpaque = false
        isUserInteractionEnabled = false
        clearColor = .clear
        isAccessibilityElement = true
        accessibilityIdentifier = "confirmation"
        accessibilityTraits = .staticText
    }

    func show(_ message: String) {
        timeout?.cancel()
        accessibilityLabel = message
        setNeedsLayout()
        isHidden = false
        UIAccessibility.post(notification: .announcement, argument: message)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.isHidden = true }
        }
    }

    override func compose() {
        guard let title = accessibilityLabel else { return }
        let size = typeSize(15, maximum: 21)
        let w = min(bounds.width, 62 + RetainedLayer.measureText(title, role: .medium, size: size).width)
        let bar = CGRect(x: bounds.midX - w / 2, y: 2, width: w, height: bounds.height - 4)
        content.fillRect(bar, color: .chrome, radius: 17, borderWidth: 1, borderColor: .borderSubtle)
        content.drawIcon("checkmark", in: CGRect(x: bar.minX + 15, y: bar.midY - 9, width: 18, height: 18), color: .garnet)
        content.drawText(title, at: CGPoint(x: bar.minX + 41, y: bar.midY - size * 0.59),
                         role: .medium, size: size, color: .bone, maxWidth: bar.width - 54)
    }
}
