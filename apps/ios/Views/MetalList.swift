import IchorMetal
import IchorUI
import UIKit

/// UIKit moves the already-rendered cells during scrolling, swipes, menu
/// previews and reordering. Only newly exposed or changed rows need Metal.
final class MetalList: UIView, UITableViewDataSource, UITableViewDelegate {
    struct Row {
        let id: String
        let title: String
        var subtitle: String?
        var icon: String?
        var site: URL?
        var detail: String?
        var passage: String?
        var accent = false
        var selected = false
        var resting = false
        var header = false
        var tab: UUID?
        var disclosure = false
        var label: String?
        var select: (() -> Void)?
        var remove: (() -> Void)?
        var deleteTitle = "Delete"
        var menu: (() -> UIMenu)?

        init(_ id: String, _ title: String, subtitle: String? = nil, icon: String? = nil, site: URL? = nil,
             detail: String? = nil, passage: String? = nil, accent: Bool = false, selected: Bool = false,
             resting: Bool = false, header: Bool = false, tab: UUID? = nil, disclosure: Bool = false,
             label: String? = nil, select: (() -> Void)? = nil) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.icon = icon
            self.site = site
            self.detail = detail
            self.passage = passage
            self.accent = accent
            self.selected = selected
            self.resting = resting
            self.header = header
            self.tab = tab
            self.disclosure = disclosure
            self.label = label
            self.select = select
        }
    }

    final class RowTable: UITableView {
        override func layoutSubviews() {
            super.layoutSubviews()
            // UIKit may ask for hundreds of cells between two distant
            // offsets, including willDisplay. Attach surfaces only to the
            // rows that intersect the viewport after UIKit has laid it out.
            guard let list = dataSource as? MetalList else { return }
            for path in indexPathsForVisibleRows ?? [] {
                guard let cell = cellForRow(at: path) as? ListCell,
                      cell.canvas?.row == nil, list.rows.indices.contains(path.row),
                      bounds.intersects(cell.frame) else { continue }
                cell.show(list.rows[path.row], in: list, chosen: path.row == list.keyboardIndex)
            }
        }
    }

    let table = RowTable(frame: .zero, style: .plain)
    private(set) var rows: [Row] = []
    var compact = false {
        didSet { if oldValue != compact { table.reloadData() } }
    }
    var move: ((Row, Row, Bool) -> Void)?
    var scrollChanged: (() -> Void)?
    private var sizingCategory: UIContentSizeCategory?
    private var lastWidth: CGFloat = 0
    var keyboardIndex: Int? {
        didSet {
            guard oldValue != keyboardIndex else { return }
            for index in [oldValue, keyboardIndex].compactMap({ $0 }) {
                let path = IndexPath(row: index, section: 0)
                (table.cellForRow(at: path) as? ListCell)?.canvas?.chosen = index == keyboardIndex
            }
        }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        let color = RGBA.nightPaper
        backgroundColor = UIColor(red: CGFloat(color.r), green: CGFloat(color.g), blue: CGFloat(color.b), alpha: 1)
        table.contentInsetAdjustmentBehavior = .never
        table.separatorStyle = .none
        table.backgroundColor = .clear
        table.indicatorStyle = .white
        table.showsVerticalScrollIndicator = true
        table.estimatedRowHeight = 0
        table.rowHeight = 54
        table.sectionHeaderTopPadding = 0
        table.delegate = self
        table.dataSource = self
        table.register(ListCell.self, forCellReuseIdentifier: "row")
        table.keyboardDismissMode = .interactive
        table.allowsSelectionDuringEditing = false
        addSubview(table)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (view: MetalList, _: UITraitCollection) in view.setNeedsLayout()
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func display(_ items: [Row], reset: Bool = false) {
        let restore = !reset ? keyboardIndex.flatMap { rows.indices.contains($0) ? rows[$0].id : nil } : nil
        rows = items
        keyboardIndex = restore.flatMap { id in items.firstIndex { $0.id == id && $0.select != nil } }
        table.reloadData()
        if reset { table.contentOffset = .zero }
        setNeedsLayout()
    }

    func replaceFirst(_ item: Row) {
        precondition(rows.first?.id == item.id)
        keyboardIndex = nil
        rows[0] = item
        table.contentOffset = .zero
        UIView.performWithoutAnimation {
            table.reconfigureRows(at: [IndexPath(row: 0, section: 0)])
        }
    }

    /// Results that arrive after the local matches must not replace the
    /// cell under a finger, keyboard selection or VoiceOver focus.
    func append(_ items: [Row]) {
        guard !items.isEmpty else { return }
        UIView.performWithoutAnimation {
            table.performBatchUpdates {
                let start = rows.count
                rows += items
                table.insertRows(at: (start..<rows.count).map { IndexPath(row: $0, section: 0) }, with: .none)
            }
        }
    }

    func scrollToSelected() {
        guard let i = rows.firstIndex(where: { $0.selected }) else { return }
        table.scrollToRow(at: IndexPath(row: i, section: 0), at: .middle, animated: false)
    }

    func step(_ direction: Int) {
        let choices = rows.indices.filter { rows[$0].select != nil }
        guard !choices.isEmpty else { return }
        let current = keyboardIndex.flatMap { choices.firstIndex(of: $0) } ?? (direction > 0 ? -1 : 0)
        let next = choices[(current + choices.count + direction) % choices.count]
        keyboardIndex = next
        table.scrollToRow(at: IndexPath(row: next, section: 0), at: .none, animated: false)
    }

    func activate() -> Bool {
        guard let i = keyboardIndex, rows.indices.contains(i), let choose = rows[i].select else { return false }
        choose()
        return true
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = rows[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath) as! ListCell
        cell.backgroundColor = .clear
        cell.backgroundConfiguration = .clear()
        cell.contentView.backgroundColor = .clear
        cell.selectionStyle = .none
        cell.showsReorderControl = move != nil && row.tab != nil
        cell.isAccessibilityElement = true
        cell.accessibilityIdentifier = row.id
        cell.accessibilityLabel = row.label ?? [row.title, row.subtitle, row.passage].compactMap { $0 }.joined(separator: ", ")
        cell.accessibilityValue = row.detail
        var traits: UIAccessibilityTraits = row.select == nil ? .staticText : .button
        if row.header { traits.insert(.header) }
        if row.selected { traits.insert(.selected) }
        cell.accessibilityTraits = traits
        cell.accessibilityCustomActions = row.remove.map { remove in
            [UIAccessibilityCustomAction(name: row.deleteTitle) { _ in remove(); return true }]
        }
        // Reconfiguration preserves the current cell and skips prepareForReuse.
        if cell.canvas?.row != nil { cell.canvas?.row = row }
        return cell
    }

    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt path: IndexPath) {
        (cell as? ListCell)?.canvas?.row = nil
    }

    private var primary: CGFloat { typeSize(16, maximum: 25) }
    private var secondary: CGFloat { typeSize(13, maximum: 20) }
    private var quote: CGFloat { typeSize(15, maximum: 22) }

    private func subtitleLines(_ row: Row, width: CGFloat) -> [String] {
        guard let text = row.subtitle else { return [] }
        guard row.icon != nil, row.site == nil, row.passage == nil else { return [text] }
        let suffix = row.detail.map { min(width * 0.4, RetainedLayer.measureText($0, size: secondary).width + 2) + 12 } ?? 0
        let available = max(24, width - 81 - suffix - (row.disclosure ? 25 : 0))
        return RetainedLayer.wrappedLines(String(text.prefix(420)), width: available, size: secondary, limit: row.select == nil ? 32 : 3)
    }

    private struct Body {
        let subtitles: [String]
        let badge: CGFloat
        let textX: CGFloat
        let titleHeight: CGFloat
        let passage: [String]
        let lineHeight: CGFloat
        var passageHeight: CGFloat { passage.isEmpty ? 0 : CGFloat(passage.count) * lineHeight + 8 }
    }

    /// Use the same measure for table sizing and drawing the quotation.
    private func body(_ row: Row, width: CGFloat) -> Body {
        let normal: CGFloat
        if row.subtitle == nil {
            normal = max(50, primary * 1.3 + 24)
        } else {
            let tight = compact && row.icon == nil
            normal = max(tight ? 54 : 60, primary * 1.32 + secondary * 1.34 + (tight ? 15 : 20))
        }
        let subtitles = subtitleLines(row, width: width)
        let titleHeight = normal + CGFloat(max(0, subtitles.count - 1)) * secondary * 1.34
        let badge: CGFloat = row.site != nil || row.tab != nil ? (titleHeight >= 60 ? 32 : 26) : 0
        let textX: CGFloat = 21 + (row.icon != nil ? 39 : badge > 0 ? badge + 13 : 0)
        let passage = row.passage.map { Self.lines($0, width: max(20, width - 34 - textX), size: quote) } ?? []
        return Body(subtitles: subtitles, badge: badge, textX: textX, titleHeight: titleHeight,
                    passage: passage, lineHeight: quote * 1.3)
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        let row = rows[indexPath.row]
        if row.header {
            if row.select != nil { return max(46, secondary + 26) }
            return compact ? max(26, secondary + 13) : max(38, secondary + 22)
        }
        let layout = body(row, width: tableView.bounds.width)
        return (layout.titleHeight + layout.passageHeight).rounded(.up)
    }

    func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool { rows[indexPath.row].select != nil }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        rows[indexPath.row].select?()
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard let make = rows[indexPath.row].menu, !tableView.isEditing else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in make() }
    }

    func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        rows[indexPath.row].remove != nil || move != nil && rows[indexPath.row].tab != nil
    }
    func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        tableView.isEditing ? .none : .delete
    }
    func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool { false }
    func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        move != nil && rows[indexPath.row].tab != nil
    }
    func tableView(_ tableView: UITableView, targetIndexPathForMoveFromRowAt source: IndexPath, toProposedIndexPath target: IndexPath) -> IndexPath {
        rows.indices.contains(target.row) && rows[target.row].tab != nil ? target : source
    }
    func tableView(_ tableView: UITableView, moveRowAt source: IndexPath, to target: IndexPath) {
        guard source != target else { return }
        let destination = rows[target.row]
        let row = rows.remove(at: source.row)
        rows.insert(row, at: target.row)
        move?(row, destination, target.row > source.row)
        setNeedsLayout()
    }
    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let row = rows[indexPath.row]
        guard let remove = row.remove else { return nil }
        let action = UIContextualAction(style: .destructive, title: row.deleteTitle) { _, _, done in
            remove()
            done(true)
        }
        action.backgroundColor = UIColor(red: 0.60, green: 0.10, blue: 0.18, alpha: 1)
        action.image = UIImage(systemName: row.tab == nil ? "trash" : "xmark")
        return UISwipeActionsConfiguration(actions: [action])
    }

    #if targetEnvironment(simulator)
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if rows.count > 500 { Performance.recording?.mark("tabs.drag") }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if rows.count > 500 { Performance.recording?.mark("tabs.stopped") }
    }
    #endif

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        #if targetEnvironment(simulator)
        if rows.count > 500 { Performance.recording?.scrolledList() }
        #endif
        if scrollView.isDragging { scrollChanged?() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if table.frame != bounds { table.frame = bounds }
        if lastWidth != bounds.width || sizingCategory != traitCollection.preferredContentSizeCategory {
            lastWidth = bounds.width
            sizingCategory = traitCollection.preferredContentSizeCategory
            table.reloadData()
        }
    }

    fileprivate func draw(_ row: Row, in frame: CGRect, active: Bool, on content: RetainedLayer) {
        var x = frame.minX + 21
        var right = frame.maxX - 21
        let secondaryColor: RGBA = traitCollection.accessibilityContrast == .high ? .bone : .muted
        if row.header {
            if active { content.fillRect(frame.insetBy(dx: 8, dy: 1), color: .raised, radius: 12) }
            if let icon = row.icon {
                content.drawIcon(icon, in: CGRect(x: x, y: frame.midY - 7, width: 14, height: 14), color: secondaryColor)
                x += 22
            }
            if let detail = row.detail {
                let w = RetainedLayer.measureText(detail, size: secondary).width
                right -= w
                content.drawText(detail, at: .init(x: right, y: frame.midY - secondary * 0.58), size: secondary, color: secondaryColor)
            }
            content.drawText(row.title, at: .init(x: x, y: frame.midY - secondary * 0.58),
                             role: .semibold, size: secondary, color: row.accent ? .garnet : secondaryColor, maxWidth: right - x - 7)
            return
        }
        let rect = frame.insetBy(dx: 8, dy: 2)
        content.tabBackground(in: rect, selected: row.selected, highlighted: active)
        let layout = body(row, width: frame.width)
        let normal = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height - layout.passageHeight)
        let mid = normal.midY
        let tint: RGBA = row.accent ? .garnet : .bone
        if let icon = row.icon {
            content.drawIcon(icon, in: CGRect(x: x + 3, y: mid - 10, width: 20, height: 20), color: row.accent ? tint : .bone)
        } else if layout.badge > 0 {
            let h = layout.badge
            content.siteBadge(row.site, in: CGRect(x: x, y: mid - h / 2, width: h, height: h), dimmed: row.resting)
        }
        x = frame.minX + layout.textX
        if row.disclosure || row.resting {
            content.drawIcon(row.resting ? "moon" : "chevron.right", in: CGRect(x: right - 15, y: mid - 8, width: 15, height: 16), color: secondaryColor)
            right -= 25
        }
        if let value = row.detail {
            let w = min(frame.width * 0.4, RetainedLayer.measureText(value, size: secondary).width + 2)
            right -= w
            content.drawText(value, at: CGPoint(x: right, y: mid - secondary * 0.56), size: secondary,
                             color: row.accent ? .garnet : secondaryColor, maxWidth: w)
            right -= 12
        }
        let lines = layout.subtitles
        let baseline = mid - CGFloat(max(0, lines.count - 1)) * secondary * 0.67
        let titleY = baseline - primary * 0.59 - (lines.isEmpty ? 0 : secondary * 0.66 + 1.5)
        content.drawText(row.title, at: CGPoint(x: x, y: titleY), role: row.selected ? .semibold : .medium,
                         size: primary, color: row.resting ? .bone.opacity(0.77) : tint, maxWidth: max(16, right - x))
        for (index, detail) in lines.enumerated() {
            let y = baseline + primary * 0.64 - secondary * 0.60 + 1.5 + CGFloat(index) * secondary * 1.34
            content.drawText(detail, at: CGPoint(x: x, y: y),
                             size: secondary, color: secondaryColor, maxWidth: max(16, right - x))
        }
        if !layout.passage.isEmpty {
            let line = layout.lineHeight
            let y = normal.maxY
            let rule = CGRect(x: x, y: y, width: 2, height: line * CGFloat(layout.passage.count) - 4)
            content.fillRect(rule, color: RGBA(hex: 0xA33146), radius: 1)
            let width = max(20, frame.maxX - 34 - x)
            for (i, text) in layout.passage.enumerated() {
                content.drawText(text, at: .init(x: x + 12, y: y + CGFloat(i) * line), size: quote,
                                 color: .bone, maxWidth: width)
            }
        }
    }

    private static func lines(_ text: String, width: CGFloat, size: CGFloat) -> [String] {
        let label = text.prefix(420).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return RetainedLayer.wrappedLines(label, width: width, size: size, limit: 3)
    }
}

private final class RowCanvas: MetalCanvas {
    weak var list: MetalList?
    var row: MetalList.Row? { didSet { setNeedsLayout() } }
    var chosen = false { didSet { if oldValue != chosen { setNeedsLayout() } } }
    var active = false { didSet { if oldValue != active { setNeedsLayout() } } }

    override func compose() {
        if let row { list?.draw(row, in: bounds, active: active || chosen, on: content) }
    }

    override func present() {
        if row != nil { super.present() }
    }
}

private final class ListCell: UITableViewCell {
    private(set) var canvas: RowCanvas?

    func show(_ row: MetalList.Row, in list: MetalList, chosen: Bool) {
        if canvas == nil {
            let view = RowCanvas(frame: contentView.bounds)
            // UIKit can move a recycled cell before an independently
            // presented drawable replaces the previous row's pixels.
            view.surface.presentsWithTransaction = true
            view.isUserInteractionEnabled = false
            view.clearColor = .nightPaper
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            contentView.addSubview(view)
            canvas = view
        }
        canvas?.list = list
        canvas?.row = row
        canvas?.chosen = chosen
        canvas?.active = isHighlighted || isFocused
    }

    override func setHighlighted(_ highlighted: Bool, animated: Bool) {
        super.setHighlighted(highlighted, animated: animated)
        canvas?.active = highlighted || isFocused
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        canvas?.active = isHighlighted || isFocused
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        canvas?.row = nil
        canvas?.active = false
    }
}
