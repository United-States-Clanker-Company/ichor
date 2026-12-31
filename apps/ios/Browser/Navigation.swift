import IchorCore
import UIKit

// The edge of the article may be beside a sidebar, far from the screen edge.
private final class PageEdgePan: UIPanGestureRecognizer {
    let back: Bool

    init(back: Bool, target: Any, action: Selector) {
        self.back = back
        super.init(target: target, action: action)
        maximumNumberOfTouches = 1
    }
}

extension BrowserController: UIGestureRecognizerDelegate {
    func installGestures() {
        let tabs = UIPanGestureRecognizer(target: self, action: #selector(switchTab(_:)))
        tabs.maximumNumberOfTouches = 1
        tabs.delegate = self
        toolbar.address.addGestureRecognizer(tabs)

        for back in [true, false] {
            let edge = PageEdgePan(back: back, target: self, action: #selector(edge(_:)))
            edge.delegate = self
            body.addGestureRecognizer(edge)
        }
        prioritizePageEdges(over: document.scroll)
    }

    func prioritizePageEdges(over scrollView: UIScrollView) {
        for case let edge as PageEdgePan in body.gestureRecognizers ?? [] {
            scrollView.panGestureRecognizer.require(toFail: edge)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let pan = gestureRecognizer as? PageEdgePan else { return true }
        let point = touch.location(in: body)
        let offset = pan.back ? point.x - contentFrame.minX : contentFrame.maxX - point.x
        return offset <= 20 && point.y < toolbar.frame.minY
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard search == nil, finder == nil, presentedViewController == nil,
              let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let travel = pan.translation(in: body)
        guard abs(travel.x) > abs(travel.y) * 1.4 else { return false }
        guard let edge = pan as? PageEdgePan else { return browser.tabs.count > 1 }
        guard edge.back == (travel.x > 0) else { return false }

        let tab = browser.selected
        return edge.back ? tab.canGoBack : tab.canGoForward
    }

    @objc private func switchTab(_ pan: UIPanGestureRecognizer) {
        let x = pan.translation(in: body).x
        let velocity = pan.velocity(in: body).x
        let threshold = min(86, body.bounds.width * 0.17)
        if pan.state == .changed {
            let delta = max(-threshold, min(threshold, x))
            if !UIAccessibility.isReduceMotionEnabled { toolbar.transform = CGAffineTransform(translationX: delta * 0.32, y: 0) }
        } else if [.ended, .failed, .cancelled].contains(pan.state) {
            if pan.state == .ended && (abs(x) > threshold || abs(x) > 15 && abs(velocity) > 380) {
                browser.cycle(x < 0 ? 1 : -1)
            }
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18, delay: 0,
                           options: [.beginFromCurrentState, .curveEaseOut]) { self.toolbar.transform = .identity }
        }
    }

    func cancelPageSwipe() {
        gestureOrigin = nil
        gestureSurface?.transform = .identity
        gestureSurface = nil
    }

    @objc private func edge(_ pan: PageEdgePan) {
        let back = pan.back
        let direction: CGFloat = back ? 1 : -1
        let distance = max(0, pan.translation(in: body).x * direction)
        let speed = pan.velocity(in: body).x * direction
        let target = contentFrame.width * 0.32
        let page: UIView = visibleLiveView ?? (notice.isHidden ? (document.isHidden ? start : document) : notice)
        switch pan.state {
        case .began:
            gestureOrigin = (browser.selected.id, browser.selected.web?.visit)
            gestureSurface = page
        case .changed:
            if gestureSurface === page, !UIAccessibility.isReduceMotionEnabled {
                page.transform = CGAffineTransform(translationX: min(distance, target) * direction * 0.58, y: 0)
            }
        case .ended, .failed, .cancelled:
            let original = gestureSurface
            let complete = pan.state == .ended && gestureOrigin?.tab == browser.selected.id
                && gestureOrigin?.visit == browser.selected.web?.visit && original === page
                && (distance > target || speed > 490 && distance > 20)
            gestureOrigin = nil
            gestureSurface = nil
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18, delay: 0,
                           options: [.beginFromCurrentState, .curveEaseOut]) { original?.transform = .identity }
            if complete {
                if back { goBack() } else { navigate { $0.forward() } }
            }
        default: break
        }
    }

    var browserCommands: [UIKeyCommand] {
        guard search == nil, presentedViewController == nil else { return [] }
        func key(_ text: String, _ label: String, _ flags: UIKeyModifierFlags = .command) -> UIKeyCommand {
            let item = UIKeyCommand(input: text, modifierFlags: flags, action: #selector(handleKey(_:)))
            item.discoverabilityTitle = label
            if #available(iOS 26.0, *), ["s", "t", "n"].contains(text) {
                item.repeatBehavior = .nonRepeatable
            }
            return item
        }
        if finder != nil {
            return [key("g", "Next match"), key("g", "Previous match", [.shift, .command])]
        }
        var items = [
            key("t", "New tab"), key("l", "Open address"),
            key("t", "Reopen closed tab", [.command, .shift]),
            key("[", "Back"), key("]", "Forward"),
            key("n", "Switch private browsing", [.command, .shift]),
            key("b", "Show or hide tabs", [.command, .control]), key(",", "Settings"),
            key(UIKeyCommand.inputRightArrow, "Next tab", [.command, .alternate]),
            key(UIKeyCommand.inputLeftArrow, "Previous tab", [.command, .alternate])
        ]
        if #unavailable(iOS 26.0) { items.append(key("w", "Close tab")) }
        let tab = browser.selected
        if !tab.isDownloadOnly {
            if tab.reader == nil, tab.web != nil { items.append(key("r", "Reload")) }
            if browser.canFind { items.append(key("f", "Find on page")) }
            if tab.reader != nil || tab.web?.supportsArticleCapture == true {
                items.append(key("r", "Reader", [.command, .shift]))
                if !browser.isPrivate, tab.web != nil { items.append(key("s", "Save offline")) }
            }
        }
        if tab.reader != nil {
            items += [key("=", "Larger text"), key("-", "Smaller text"), key("0", "Default text size")]
        }
        for n in 1...9 { items.append(key(String(n), "Tab \(n)")) }
        return items
    }

    @objc private func handleKey(_ key: UIKeyCommand) {
        guard search == nil, presentedViewController == nil, finder == nil || key.input == "g" else { return }
        if key.input == UIKeyCommand.inputRightArrow { browser.cycle(1); return }
        if key.input == UIKeyCommand.inputLeftArrow { browser.cycle(-1); return }
        let shift = key.modifierFlags.contains(.shift)
        switch key.input?.lowercased() {
        case "l": enterAddress()
        case "t" where shift:
            let context = browser.workspace.context
            if let item = browser.recentlyClosed.first {
                Task { [weak self] in
                    guard let self, browser.workspace.context === context else { return }
                    await browser.reopenClosed(item)
                }
            }
        case "t": browser.newTab(); enterAddress()
        case "w": browser.closeTab(browser.selected)
        case "[": goBack()
        case "]": navigate { $0.forward() }
        case "b": showTabs()
        case "n": switchPrivacy()
        case "f": showFind()
        case "g": finder?.advance(shift ? -1 : 1)
        case "s": browser.saveOffline(browser.selected)
        case ",": showPanel(.settings)
        case "r" where shift: readerAction()
        case "r" where !browser.selected.isDownloadOnly: navigate { $0.reload() }
        case "=": resizeText(10)
        case "-": resizeText(-10)
        case "0": resizeText(0)
        default:
            if let input = key.input, let number = Int(input) { browser.select(number: number) }
        }
    }
}
