import IchorCore
import IchorMetal
import IchorReader
import IchorUI
import UIKit

final class SearchController: UIViewController, UITextFieldDelegate {
    private typealias Row = MetalList.Row
    private let browser: MobileBrowser
    private let editor = AddressEditor(frame: .zero)
    private let list = MetalList(frame: .zero)
    private let tabs: [(Tab, String, Fuzzy.Prepared)]
    private let context: MobileContext
    private var results: Task<Void, Never>?
    private var closing = false
    var onClose: (() -> Void)?

    init(browser: MobileBrowser) {
        self.browser = browser
        context = browser.workspace.context
        let profile = browser.workspace.context
        tabs = browser.workspaces.filter { $0.context === profile }.flatMap { workspace in
            workspace.tabs.filter { $0.url != nil }.map {
                ($0, workspace.name, Fuzzy.Prepared($0.title + " " + ($0.publicAddress?.absoluteString ?? $0.sourceLabel ?? "") + " " + workspace.name))
            }
        }
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 11/255, green: 14/255, blue: 17/255, alpha: 1)
        view.accessibilityViewIsModal = true
        view.addSubview(list)
        view.addSubview(editor)
        list.table.accessibilityIdentifier = "search.results"
        editor.field.addTarget(self, action: #selector(changed), for: .editingChanged)
        editor.field.delegate = self
        editor.cancel.action = { [weak self] in self?.close() }
        editor.field.dismiss = editor.cancel.action
        editor.field.suggestions = list
        editor.translatesAutoresizingMaskIntoConstraints = false
        list.translatesAutoresizingMaskIntoConstraints = false
        let keyboard = view.keyboardLayoutGuide
        let safe: UILayoutGuide
        if #available(iOS 26.0, *) {
            safe = view.layoutGuide(for: .safeArea(cornerAdaptation: .vertical))
        } else {
            safe = view.safeAreaLayoutGuide
        }
        let width = editor.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -28)
        width.priority = .defaultHigh
        let dock = editor.bottomAnchor.constraint(equalTo: keyboard.topAnchor, constant: -8)
        dock.priority = .defaultHigh
        NSLayoutConstraint.activate([
            dock,
            editor.heightAnchor.constraint(equalToConstant: 58),
            width, editor.widthAnchor.constraint(lessThanOrEqualToConstant: 620),
            editor.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            list.topAnchor.constraint(equalTo: safe.topAnchor, constant: 4),
            list.leadingAnchor.constraint(equalTo: editor.leadingAnchor, constant: -12),
            list.trailingAnchor.constraint(equalTo: editor.trailingAnchor, constant: 12),
            list.bottomAnchor.constraint(equalTo: editor.topAnchor, constant: -6)
        ])
        editor.field.text = browser.selected.publicAddress?.absoluteString
        changed()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Make room for a tab, a passage and a history match above the
        // keyboard. Keep the address action fixed as the keyboard moves.
        list.compact = list.bounds.height < 400 && !traitCollection.preferredContentSizeCategory.isAccessibilityCategory
    }

    func open(in host: UIViewController, from origin: CGRect) {
        host.addChild(self)
        view.frame = host.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.addSubview(view)
        didMove(toParent: host)
        // Start at the field the user touched. Until the keyboard reaches
        // it, the layout guide sits below that field, especially on Start.
        if !origin.isEmpty, origin.midY > view.bounds.midY {
            editor.centerYAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor,
                                            constant: origin.midY - view.bounds.maxY).isActive = true
        }
        view.layoutIfNeeded()
        if !UIAccessibility.isReduceMotionEnabled {
            let dx = origin.isEmpty ? 0 : min(view.bounds.maxX - editor.frame.maxX, origin.minX - editor.frame.minX)
            editor.transform = CGAffineTransform(translationX: dx, y: 0)
            let background = view.backgroundColor
            view.backgroundColor = .clear
            list.alpha = 0
            UIView.animate(withDuration: 0.21, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                self.editor.transform = .identity
                self.view.backgroundColor = background
                self.list.alpha = 1
            }
        }
        editor.field.becomeFirstResponder()
        editor.field.selectAll(nil)
        UIAccessibility.post(notification: .screenChanged, argument: editor.field)
    }

    func close(animated: Bool = true) {
        guard !closing else { return }
        closing = true
        results?.cancel()
        view.isUserInteractionEnabled = false
        view.accessibilityViewIsModal = false
        view.accessibilityElementsHidden = true
        editor.field.resignFirstResponder()
        willMove(toParent: nil)
        // Let the keyboard layout guide carry the field back down while
        // revealing the page. A privacy change removes the editor at once.
        if animated && !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState]) {
                self.editor.alpha = 0
            }
            UIView.animate(withDuration: 0.23, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
                self.view.alpha = 0
            } completion: { _ in
                self.view.removeFromSuperview()
                self.removeFromParent()
            }
        } else {
            view.removeFromSuperview()
            removeFromParent()
        }
        onClose?()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if !list.activate() { submit(textField.text ?? "") }
        return true
    }

    private func submit(_ query: String) {
        guard !query.isEmpty, context === browser.workspace.context else { return }
        close()
        browser.open(query)
    }

    @objc private func changed() {
        results?.cancel()
        let query = (editor.field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let direct = matchingTabs(query)
        let local = localRows(query, direct)
        // The address changes on every edit. A run of keystrokes often
        // leaves the same open tabs below it, with the same presentation.
        if let action = local.first, !query.isEmpty, list.rows.first?.id == action.id,
           local.dropFirst().elementsEqual(list.rows.dropFirst(), by: {
               $0.id == $1.id && $0.title == $1.title && $0.subtitle == $1.subtitle &&
                   $0.site == $1.site && $0.resting == $1.resting
           }) {
            list.replaceFirst(action)
        } else {
            list.display(local, reset: true)
        }
        guard !browser.isPrivate else { return }
        results = Task { [weak self, browser, context] in
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(70)) }
            guard !Task.isCancelled, let memory = await browser.memory(of: context) else { return }
            let recent = query.isEmpty ? (try? await memory.recentlyRead(12)) ?? [] : []
            let suggestions = query.isEmpty ? [] : (try? await memory.suggestions(query, limit: 5)) ?? []
            guard !Task.isCancelled else { return }
            let recalled = query.isEmpty ? [] : (try? await memory.search(query, limit: 10)) ?? []
            guard !Task.isCancelled, let self, !closing, context === browser.workspace.context else { return }
            var rows: [Row] = []
            let hits = recalled.filter { $0.excerpt != nil }
            if !hits.isEmpty {
                rows.append(Row("recall.heading", "Recall", header: true))
                for hit in hits { rows += passageRows(hit) }
            }
            // A date or passage can identify an open article without
            // matching any word in its title, URL or workspace name.
            if direct.isEmpty, !recalled.isEmpty {
                let addresses = Set(recalled.map(\.url))
                let related = tabs.filter { tab, _, _ in
                    guard !tab.isPassage, let url = tab.publicAddress else { return false }
                    return addresses.contains(url) || KeptAddress(url).map { addresses.contains($0.url) } == true
                }.sorted { a, b in
                    let exactA = a.0.publicAddress.map(addresses.contains) == true
                    let exactB = b.0.publicAddress.map(addresses.contains) == true
                    return exactA == exactB ? a.0.lastActive > b.0.lastActive : exactA
                }
                if !related.isEmpty {
                    rows.append(Row("search.tabs", "Open tabs", header: true))
                    rows += related.prefix(4).map { tabRow($0.0, workspace: $0.1) }
                }
            }
            var seen = Set<URL>()
            var history: [Row] = []
            for item in recent where seen.insert(item.url).inserted {
                history.append(historyRow(item.url, title: item.title, site: item.site, date: item.date))
            }
            for item in suggestions where seen.insert(item.url).inserted {
                history.append(historyRow(item.url, title: item.title, site: item.site, date: item.lastVisit))
            }
            for item in recalled where item.excerpt == nil && seen.insert(item.url).inserted {
                history.append(historyRow(item.url, title: item.title, site: item.site, date: item.visited))
            }
            if !history.isEmpty {
                rows.append(Row("history.heading", "History", header: true))
                rows += history
            }
            list.append(rows)
        }
    }

    private func passageRows(_ result: RecallResult) -> [Row] {
        let extra = result.matchingSnapshot == nil ? "Remembered passage" : "Open live page"
        var row = Row("recall.passage.\(result.id)", result.title, subtitle: extra + " · " + result.site,
                      site: result.url, passage: result.excerpt?.text) { [weak self, browser] in
            guard let self, !closing, context === browser.workspace.context else { return }
            close()
            browser.openRecall(result)
        }
        guard let copy = result.matchingSnapshot else { return [row] }
        let readSaved = { [weak self, browser] in
            guard let self, !closing, context === browser.workspace.context else { return }
            close()
            browser.openSnapshot(copy, passage: result.excerpt?.passage)
        }
        row.label = [result.title, extra, result.site, "Saved passage available", result.excerpt?.text]
            .compactMap { $0 }.joined(separator: ", ")
        row.menu = {
            UIMenu(children: [UIAction(title: "Read saved passage", image: UIImage(systemName: "book")) { _ in readSaved() }])
        }
        let saved = Row("recall.saved.\(result.id)", "Read saved passage", icon: "book",
                        label: "Read saved passage, \(result.title)", select: readSaved)
        return [row, saved]
    }

    private func historyRow(_ url: URL, title: String, site: String, date: Date?) -> Row {
        let detail = site + (date.map { " · " + $0.formatted(.relative(presentation: .named)) } ?? "")
        return Row("history.page", title.isEmpty ? url.absoluteString : title, subtitle: detail, site: url) { [weak self, browser] in
            self?.close()
            browser.resume(url)
        }
    }

    private func matchingTabs(_ query: String) -> [Row] {
        let search = Fuzzy(query)
        let candidates = tabs.compactMap { item -> (Tab, String, Int)? in
            guard let score = search.score(item.2) else { return nil }
            return (item.0, item.1, score)
        }.sorted { a, b in query.isEmpty || a.2 == b.2 ? a.0.lastActive > b.0.lastActive : a.2 > b.2 }
        return candidates.prefix(query.isEmpty ? 4 : 10).map { tabRow($0.0, workspace: $0.1) }
    }

    private func tabRow(_ tab: Tab, workspace: String) -> Row {
        let detail = [tab.isPassage ? "Recall passage" : nil, workspace, tab.sourceLabel]
            .compactMap { $0 }.joined(separator: " · ")
        return Row("search.tab.\(tab.id)", tab.title, subtitle: detail,
                   site: tab.publicAddress ?? tab.url, resting: tab.isResting) { [weak self, browser] in
            guard let self, tab.context === browser.workspace.context else { return }
            close()
            browser.select(tab)
        }
    }

    private func localRows(_ query: String, _ matches: [Row]) -> [Row] {
        var rows: [Row] = []
        if !query.isEmpty {
            let title: String
            let icon: String
            switch Address(query) {
            case .open(let url) where url.isWebAddress:
                title = "Open address"
                icon = "arrow.up.right"
            case .start:
                title = "Open Start Page"
                icon = "house"
            case .search:
                title = "Search \(browser.settings.searchEngine.title)"
                icon = "magnifyingglass"
            default:
                title = "Enter a valid web address"
                icon = "exclamationmark.circle"
            }
            rows.append(Row("search.submit", title, subtitle: query, icon: icon, accent: true) { [weak self] in self?.submit(query) })
        }
        if !matches.isEmpty {
            rows.append(Row("search.tabs", "Open tabs", header: true))
            rows += matches
        }
        if rows.isEmpty {
            let text = browser.isPrivate ? "Private browsing" : "Search tabs, history and Recall"
            rows.append(Row("search.hint", text, subtitle: browser.isPrivate ? "Nothing is added to Recall" : "Suggestions stay on this device",
                            icon: browser.isPrivate ? "eyeglasses" : "clock"))
        }
        return rows
    }
}
