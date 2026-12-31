import IchorCore
import IchorReader
import IchorUI
import UIKit

/// A native detented sheet on a phone. The same tab list stays open alongside
/// the page when a tablet window has enough room.
final class BrowserPanel: UIViewController, UIAdaptivePresentationControllerDelegate {
    enum Route: Equatable {
        case tabs, workspaces, profiles, closed, actions, reading, saved, history, downloads, settings, engine, recall
        case privacy, inbox, destination(ShareInbox.Link), address(ShareInbox.Link)
    }
    typealias Row = MetalList.Row
    unowned let host: BrowserController
    var browser: MobileBrowser { host.browser }
    let embedded: Bool
    let heading = PanelHeading(frame: .zero)
    let list = MetalList(frame: .zero)
    let filter = AddressEditor(frame: .zero)
    let footer = TabActions(frame: .zero)
    private let visibleArea = UIView()
    private var stack: [Route] = []
    private(set) var route: Route
    var query: String { filter.field.text ?? "" }
    var loading: Task<Void, Never>?
    private weak var displayedWorkspace: Workspace?
    private var closedIDs: [UUID] = []
    private var lastTab: UUID?
    private var lastActionVisit: UUID?
    private var lastTitle: String?
    private var lastAddress: URL?
    private var lastPassage = false
    private var lastCount = 0
    private var lastResting = 0
    private struct WorkspaceRow: Equatable {
        let id: UUID
        let name: String
        let count: Int
    }
    private var displayedProfiles: [Profile] = []
    private var displayedSpaces: [WorkspaceRow] = []
    private var spaceRows: [WorkspaceRow] {
        browser.workspaces.map { WorkspaceRow(id: $0.id, name: $0.name, count: $0.tabs.count) }
    }
    private var importStates: [UUID: Bool] = [:]
    private var inboxCount = 0
    private var fullAddress: UITextView?
    var showsSharedLinks: Bool {
        switch route {
        case .inbox, .destination, .address: true
        default: false
        }
    }

    init(host: BrowserController, route: Route, embedded: Bool = false) {
        self.host = host
        self.route = route
        self.embedded = embedded
        super.init(nibName: nil, bundle: nil)
        if !embedded && host.traitCollection.horizontalSizeClass == .regular {
            modalPresentationStyle = .formSheet
            preferredContentSize = CGSize(width: 544, height: 650)
        } else if !embedded {
            modalPresentationStyle = .pageSheet
            if let sheet = sheetPresentationController {
                sheet.prefersGrabberVisible = true
                sheet.prefersEdgeAttachedInCompactHeight = true
                sheet.preferredCornerRadius = 28
                sheet.detents = [.medium(), .large()]
                sheet.selectedDetentIdentifier = route == .tabs || route == .reading ? .medium : .large
            }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityViewIsModal = !embedded
        view.backgroundColor = UIColor(red: 11/255, green: 14/255, blue: 17/255, alpha: 1)
        // A sheet needs a view constrained to the keyboard guide for it to
        // keep tracking the visible viewport through rotation.
        visibleArea.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(visibleArea)
        for item in [heading, filter, list, footer] as [UIView] { visibleArea.addSubview(item) }
        NSLayoutConstraint.activate([
            visibleArea.topAnchor.constraint(equalTo: view.topAnchor),
            visibleArea.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            visibleArea.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            visibleArea.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        ])
        heading.embedded = embedded
        heading.done.action = { [weak self] in self?.finish() }
        heading.back.action = { [weak self] in self?.back() }
        heading.title.action = { [weak self] in self?.push(.workspaces) }
        heading.edit.action = { [weak self] in
            guard let self else { return }
            filter.field.resignFirstResponder()
            setEditing(!isEditing, animated: false)
            if !isEditing { reload() }
        }
        filter.standalone = true
        filter.field.returnKeyType = .done
        filter.field.enablesReturnKeyAutomatically = false
        filter.field.keyboardType = .default
        filter.field.placeholder = "Find a tab"
        filter.field.accessibilityLabel = "Find a tab"
        filter.field.accessibilityIdentifier = "tabs.filter"
        filter.field.suggestions = list
        filter.field.dismiss = { [weak self] in self?.filter.field.resignFirstResponder() }
        filter.field.addTarget(self, action: #selector(changed), for: .editingChanged)
        filter.field.addTarget(self, action: #selector(filterDone), for: .editingDidEndOnExit)
        filter.field.addTarget(self, action: #selector(expand), for: .editingDidBegin)
        footer.newTab.action = { [weak self] in
            guard let self else { return }
            browser.newTab()
            finish { [weak host] in host?.enterAddress() }
        }
        footer.mode.action = { [weak self] in
            guard let self else { return }
            finish { [weak host] in host?.switchPrivacy() }
        }
        footer.recent.action = { [weak self] in
            guard let self else { return }
            if browser.isPrivate {
                confirm("Close all private tabs?", action: "Close tabs") { [weak self, weak host] in
                    self?.finish { host?.endPrivateSession() }
                }
            } else { push(.closed) }
        }
        presentationController?.delegate = self
        reload(reset: true)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.bounds.inset(by: view.browserInsets)
        let x = safe.minX, width = safe.width
        let top = safe.minY + (embedded ? 2 : 12)
        let bottom = min(safe.maxY, visibleArea.bounds.maxY)
        // Keep a full group heading and its first result above a landscape keyboard.
        let short = !filter.isHidden && bottom < safe.maxY - 40 && bottom - top < 300
        heading.isHidden = short
        footer.isHidden = route != .tabs || short
        heading.frame = CGRect(x: x, y: top, width: width, height: 66)
        filter.frame = CGRect(x: x + 16, y: short ? top : heading.frame.maxY, width: width - 32, height: 52)
        let barHeight: CGFloat = footer.isHidden ? 0 : 68
        footer.frame = CGRect(x: x, y: bottom - barHeight, width: width, height: barHeight)
        let listTop = filter.isHidden ? heading.frame.maxY : filter.frame.maxY + 5
        list.frame = CGRect(x: x, y: listTop, width: width, height: max(0, footer.frame.minY - listTop))
        fullAddress?.frame = list.frame.insetBy(dx: 16, dy: 4)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if route == .tabs { list.scrollToSelected() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !embedded, isBeingDismissed || presentingViewController == nil {
            loading?.cancel()
            host.panelDidClose()
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { host.panelDidClose() }

    // A swipe temporarily puts the table in editing mode. Only the
    // panel's explicit reorder action should change the heading.
    override func setEditing(_ editing: Bool, animated: Bool) {
        super.setEditing(editing, animated: animated)
        list.table.setEditing(editing, animated: animated)
        heading.editing = editing
        heading.setNeedsLayout()
    }

    @objc private func expand() {
        if list.table.isEditing {
            setEditing(false, animated: false)
            reload()
        }
        guard !embedded, let sheet = sheetPresentationController else { return }
        sheet.animateChanges { sheet.selectedDetentIdentifier = .large }
    }

    @objc private func changed() { reload(reset: true) }
    @objc private func filterDone() {
        if !list.activate() { filter.field.resignFirstResponder() }
    }

    func finish(_ action: (() -> Void)? = nil) {
        if embedded {
            if route == .tabs && query.isEmpty {
                filter.field.resignFirstResponder()
                updateTabs()
            } else { reset() }
            action?()
            return
        }
        loading?.cancel()
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { [host] in
            host.panelDidClose()
            action?()
        }
    }

    func back() {
        guard let previous = stack.popLast() else { finish(); return }
        show(previous)
    }

    func push(_ next: Route) {
        stack.append(route)
        show(next)
    }

    func reset() {
        stack = []
        show(.tabs)
        list.scrollToSelected()
    }

    private func show(_ next: Route) {
        if next != .tabs && next != .reading { expand() }
        route = next
        setEditing(false, animated: false)
        filter.field.resignFirstResponder()
        filter.field.text = nil
        reload(reset: true)
        UIAccessibility.post(notification: .layoutChanged, argument: heading.titleElement)
    }

    func updateTabs() {
        guard isViewLoaded else { return }
        // The iPad sidebar and a presented sheet can display different
        // routes. Never leave an old workspace visible under a new one.
        guard displayedWorkspace === browser.workspace else {
            // Deleting the active profile or workspace in a sheet keeps
            // its picker open. Rebuild it with the replacement selection.
            if !embedded && (route == .profiles || route == .workspaces) { reload() }
            else { reset() }
            return
        }
        if route == .closed {
            if browser.recentlyClosed.map(\.id) != closedIDs { reload() }
            return
        }
        if route == .actions {
            // The response can finish (or become a download) underneath
            // the sheet. A changed visit also invalidates captured URLs.
            let tab = browser.selected
            if tab.id != lastTab || tab.web?.visit != lastActionVisit || tab.publicAddress != lastAddress ||
                !list.rows.elementsEqual(actionRows(), by: { $0.id == $1.id }) {
                reload()
            }
            return
        }
        if route == .workspaces || route == .profiles {
            if displayedProfiles != browser.profiles || displayedSpaces != spaceRows { reload() }
            return
        }
        guard route == .tabs else { return }
        let selected = browser.selected.id != lastTab
        if list.table.isEditing {
            guard selected || lastCount != browser.tabs.count else { return }
            setEditing(false, animated: false)
        }
        guard selected || browser.workspace.name != heading.name || browser.selected.isPassage != lastPassage ||
                browser.selected.title != lastTitle || browser.selected.publicAddress != lastAddress ||
                lastCount != browser.tabs.count ||
                lastResting != restingCount else { return }
        reload()
        if selected { list.scrollToSelected() }
    }

    private var restingCount: Int { browser.tabs.reduce(0) { $0 + ($1.isResting ? 1 : 0) } }

    func refreshInbox() {
        switch route {
        case .actions:
            if inboxCount != host.sharedLinks.count { reload() }
        case .inbox, .destination:
            let current = Dictionary(uniqueKeysWithValues: host.sharedLinks.map { ($0.id, browser.isImporting($0)) })
            if importStates != current { importStates = current; reload() }
        default: break
        }
    }

    func reload(reset: Bool = false) {
        loading?.cancel()
        displayedWorkspace = browser.workspace
        if route == .workspaces || route == .profiles {
            displayedProfiles = browser.profiles
            displayedSpaces = spaceRows
        } else {
            displayedProfiles = []
            displayedSpaces = []
        }
        fullAddress?.removeFromSuperview()
        fullAddress = nil
        list.isHidden = false
        let isTabs = route == .tabs
        heading.workspace = isTabs
        heading.privateMode = browser.isPrivate
        heading.canGoBack = !stack.isEmpty
        filter.isHidden = !isTabs || browser.tabs.count < 8 && query.isEmpty
        footer.privateMode = browser.isPrivate
        list.table.accessibilityIdentifier = isTabs ? "tabs.list" : "panel.list"
        list.move = nil
        let rows: [Row]
        switch route {
        case .tabs:
            lastTab = browser.selected.id
            lastTitle = browser.selected.title
            lastAddress = browser.selected.publicAddress
            lastPassage = browser.selected.isPassage
            lastCount = browser.tabs.count
            lastResting = restingCount
            heading.name = browser.workspace.name
            list.move = { [weak self] in self?.move($0, nextTo: $1, after: $2) }
            rows = tabRows()
        case .workspaces: heading.name = "Workspaces"; rows = workspaceRows()
        case .profiles: heading.name = "Profiles"; rows = profileRows()
        case .closed:
            let items = browser.recentlyClosed
            closedIDs = items.map(\.id)
            heading.name = "Recently closed"
            rows = closedRows(items)
        case .actions:
            lastTab = browser.selected.id
            lastActionVisit = browser.selected.web?.visit
            lastAddress = browser.selected.publicAddress
            inboxCount = host.sharedLinks.count
            heading.name = "Actions"
            rows = actionRows()
        case .reading: heading.name = "Reader"; rows = readerRows()
        case .saved: heading.name = "Saved pages"; rows = savedRows()
        case .history: heading.name = "History"; rows = historyRows()
        case .downloads: heading.name = "Downloads"; rows = downloadRows()
        case .settings: heading.name = "Settings"; rows = settingsRows()
        case .privacy: heading.name = "Privacy"; rows = privacyRows()
        case .engine: heading.name = "Search engine"; rows = engineRows()
        case .recall: heading.name = "Recall"; rows = recallRows()
        case .inbox: heading.name = "Shared links"; rows = inboxRows()
        case .destination(let link): heading.name = "Save in"; rows = destinationRows(link)
        case .address(let link):
            heading.name = "Full address"
            list.isHidden = true
            let text = UITextView()
            text.accessibilityIdentifier = "inbox.address"
            text.backgroundColor = .clear
            text.isEditable = false
            text.textContainer.lineBreakMode = .byCharWrapping
            text.font = .preferredFont(forTextStyle: .body)
            text.adjustsFontForContentSizeCategory = true
            text.text = link.url.absoluteString
            visibleArea.addSubview(text)
            fullAddress = text
            rows = []
        }
        heading.setNeedsLayout()
        list.display(rows, reset: reset)
        view.setNeedsLayout()
    }

    func ask(_ title: String, value: String = "", accept: String = "Create", domain: Bool = false, _ apply: @escaping (String) -> Void) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = value
            field.accessibilityIdentifier = "panel.name"
            field.placeholder = domain ? "example.org" : "Name"
            field.autocapitalizationType = domain ? .none : .words
            field.keyboardType = domain ? .URL : .default
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        let submit = UIAlertAction(title: accept, style: .default) { [weak alert] _ in
            let input = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !input.isEmpty { apply(String(input.prefix(domain ? 253 : 60))) }
        }
        alert.addAction(submit)
        alert.preferredAction = submit
        present(alert, animated: true)
    }

    func confirm(_ prompt: String, action: String, detail: String? = nil, perform: @escaping () -> Void) {
        let alert = UIAlertController(title: prompt, message: detail, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: action, style: .destructive) { _ in perform() })
        present(alert, animated: true)
    }
}
