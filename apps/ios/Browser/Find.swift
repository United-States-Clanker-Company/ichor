import IchorCore
import IchorReader
import UIKit

extension BrowserController {
    func showFind() {
        if let finder { finder.field.becomeFirstResponder(); return }
        let tab = browser.selected
        guard search == nil, browser.canFind else { return }
        let bar = FindBar(frame: .zero)
        finder = bar
        updateInteraction(covered: true)
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: body.safeAreaLayoutGuide.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: body.safeAreaLayoutGuide.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: 62)
        ])
        toolbar.isHidden = true
        let reader = tab.reader, page = tab.web, visit = page?.visit
        bar.find = { [weak self, weak bar] text, step in
            guard let self, let bar else { return }
            findJob?.cancel()
            findJob = Task {
                if step == 0 && !text.isEmpty { try? await Task.sleep(for: .milliseconds(90)) }
                guard !Task.isCancelled, tab === browser.selected, tab.reader === reader, tab.web === page, page?.visit == visit else { return }
                if let reader {
                    reader.find(text, step: step)
                    browser.recordPosition(of: tab)
                    bar.show(text.isEmpty ? nil : PageFindResult(count: reader.matches.count, current: reader.match + 1,
                                                                  capped: reader.matches.count >= DocumentMatch.limit))
                } else if let page {
                    await page.find(text, step: step)
                    guard !Task.isCancelled, page.visit == visit else { return }
                    bar.show(page.finder)
                }
                UIAccessibility.post(notification: .announcement, argument: bar.count.text)
                scheduleUpdate()
            }
        }
        bar.end = { [weak self, weak bar] in
            guard let self, let bar, bar === finder else { return }
            findJob?.cancel()
            finder = nil
            bar.field.resignFirstResponder()
            bar.removeFromSuperview()
            view.setNeedsLayout()
            toolbar.isHidden = false
            becomeFirstResponder()
            collapse(false)
            if let reader { reader.endFind() }
            else if let page, page.visit == visit { Task { await page.endFind() } }
            scheduleUpdate()
        }
        bar.field.becomeFirstResponder()
        UIAccessibility.post(notification: .layoutChanged, argument: bar.field)
    }
}
