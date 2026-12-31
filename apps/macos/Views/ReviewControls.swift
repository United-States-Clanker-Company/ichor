import AppKit
import IchorMetal
import IchorUI

/// The Research panel and Automation drawer use the same review surface. Only the
/// application's controls are interactive. Text from an untrusted page or reply
/// can never supply an action or a destination.
@MainActor struct ReviewControls {
    let layer: DesktopLayer
    let active, hovered: String?
    let action: DesktopLayer.ControlAction

    func button(_ id: String, _ label: String, _ frame: CGRect, accent: Bool = false, enabled: Bool = true, selected: Bool = false) {
        let hot = hovered == id && enabled
        layer.fillRect(frame, color: accent && enabled ? .garnet : hot ? .divider : .raised,
                       radius: 7, borderWidth: 1, borderColor: hot ? .bone : .borderSubtle)
        layer.drawText(label, at: CGPoint(x: frame.midX, y: frame.midY - 7), role: .semibold, size: 13,
                       color: !enabled ? .secondary : accent ? .ink : .bone, maxWidth: frame.width - 6, centered: true)
        if enabled {
            layer.addControl(HitTarget(frame: frame, kind: .button(id: id), cursor: .pointingHand),
                             id: id, role: .button, label: label, selected: selected, action: action)
        } else {
            layer.a11yNodes.append(A11yNode(id: id, role: .button, label: label, frame: frame, enabled: false))
        }
    }

    func label(_ id: String, _ value: String, _ frame: CGRect, color: RGBA = .secondary, size: CGFloat = 13) {
        layer.drawText(value, at: CGPoint(x: frame.minX, y: frame.midY - size * 0.55), role: .medium,
                       size: size, color: color, maxWidth: frame.width)
        layer.a11yNodes.append(A11yNode(id: id, role: .staticText, label: value, frame: frame))
    }

    func field(_ field: MetalTextField, _ frame: CGRect) {
        let focused = active == field.id
        layer.fillRect(frame, color: .nightPaper, radius: 7, borderWidth: 1, borderColor: focused ? .garnet : .borderSubtle)
        field.draw(into: layer, frame: frame.insetBy(dx: 9, dy: 2), focused: focused)
        layer.addControl(HitTarget(frame: frame, kind: .textField(id: field.id), cursor: .iBeam),
                         id: field.id, role: .textField, label: field.placeholder, value: field.text, action: action)
    }
}

/// Paginate by measured lines so the last passage, a long value and the complete
/// wire representation are all reachable, even at the smallest window size.
@MainActor final class ReviewText {
    private struct Line {
        let text: String
        let color: RGBA
        let id: String?
        let label: String
        let checked: Bool?
    }
    private var lines: [Line] = []
    private var stamp: UUID?
    private var offset: CGFloat = 0
    private var retainingOffset = false
    private var count = 1
    private(set) var frame: CGRect = .zero
    private var targets: [String: CitationTarget] = [:]
    private var tables: [DataTable] = []
    private let prefix: String
    private var exact = false

    init(_ prefix: String) { self.prefix = prefix }

    func keepPosition() { retainingOffset = true }

    func reset() {
        stamp = nil
        exact = false
        frame = .zero
        offset = 0
        retainingOffset = false
        clear()
    }

    private func clear() {
        lines = []
        targets = [:]
        tables = []
    }

    func scroll(_ dy: CGFloat) {
        offset = min(max(0, offset + dy / 21), CGFloat(max(0, lines.count - count)))
    }

    func press(_ id: String, key: UUID, open: ((CitationTarget) -> Void)? = nil) -> Bool {
        guard stamp == key else { return false }
        switch id {
        case prefix + ".next": scroll(CGFloat(count) * 21)
        case prefix + ".previous": scroll(-CGFloat(count) * 21)
        case prefix + ".exact": exact.toggle(); stamp = nil
        default:
            if let target = targets[id], let open { open(target) }
            else if id.hasPrefix(prefix + ".csv."), let index = Int(id.split(separator: ".").last ?? ""), tables.indices.contains(index) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(tables[index].csv(), forType: .string)
            } else { return false }
        }
        return true
    }

    /// Keep leading and trailing spaces. Concatenating the JSON lines must give
    /// precisely the UTF-8 string that the helper prepared.
    func add(_ string: String, _ color: RGBA = .bone, id: String? = nil, checked: Bool? = nil) {
        guard !string.isEmpty else { return }
        let font = MetalContext.shared.atlas.ctFont(role: .regular, size: 13)
        let text = NSAttributedString(string: string, attributes: [.font: font])
        let setter = CTTypesetterCreateWithAttributedString(text)
        let value = string as NSString
        var i = 0
        while i < value.length {
            let n = CTTypesetterSuggestLineBreak(setter, i, max(1, frame.width - (checked == nil ? 20 : 44)))
            let end = n > 0 ? i + n : NSMaxRange(value.rangeOfComposedCharacterSequence(at: i))
            let line = value.substring(with: NSRange(location: i, length: end - i))
            lines.append(Line(text: line, color: color, id: id, label: id == nil ? line : string, checked: checked))
            i = end
        }
    }

    func draw(_ rect: CGRect, _ controls: ReviewControls, key: UUID, build: () -> Void) {
        let resize = frame.width != rect.width
        frame = rect
        if resize || stamp != key {
            if stamp != key && !retainingOffset { offset = 0 }
            retainingOffset = false
            stamp = key
            clear()
            build()
        }
        let layer = controls.layer
        count = max(1, Int((rect.height - 42) / 21))
        scroll(0)
        let start = Int(offset), end = min(lines.count, start + count)
        let top = rect.minY + 5
        layer.fillRect(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - 36), color: .nightPaper, radius: 8)
        for index in start..<end {
            let line = lines[index]
            var row = CGRect(x: rect.minX + 4, y: top + CGFloat(index - start) * 21, width: rect.width - 8, height: 21)
            if let id = line.id, index == start || lines[index - 1].id != id {
                var limit = index + 1
                while limit < end && lines[limit].id == id { limit += 1 }
                row.size.height *= CGFloat(limit - index)
                if controls.hovered == id { layer.fillRect(row, color: .divider, radius: 4) }
                if let checked = line.checked {
                    let box = CGRect(x: row.minX + 4, y: row.minY + 2, width: 16, height: 16)
                    layer.fillRect(box, color: checked ? .garnet : .chrome, radius: 4, borderWidth: 1, borderColor: .borderSubtle)
                    if checked { layer.drawIcon("checkmark", in: box.insetBy(dx: 2, dy: 2), color: .ink) }
                }
                let role: NSAccessibility.Role = line.checked != nil ? .checkBox : id.contains(".csv.") ? .button : .link
                layer.addControl(HitTarget(frame: row, kind: .button(id: id), cursor: .pointingHand), id: id,
                                 role: role, label: line.label, value: line.checked.map { $0 ? "1" : "0" } ?? "",
                                 selected: line.checked == true, action: controls.action)
            } else if line.id == nil {
                layer.a11yNodes.append(A11yNode(id: "\(prefix).line.\(index)", role: .staticText, label: line.text, frame: row))
            }
            layer.drawText(line.text, at: CGPoint(x: row.minX + (line.checked == nil ? 5 : 29), y: row.minY + 4),
                           size: 13, color: line.color)
        }
        guard lines.count > count else { return }
        let bottom = rect.maxY - 29
        controls.button(prefix + ".previous", "Previous", CGRect(x: rect.maxX - 155, y: bottom, width: 80, height: 28), enabled: start > 0)
        controls.button(prefix + ".next", "Next", CGRect(x: rect.maxX - 68, y: bottom, width: 68, height: 28), enabled: end < lines.count)
        controls.label(prefix + ".range", "\(start + 1)–\(end) of \(lines.count)", CGRect(x: rect.minX, y: bottom, width: rect.width - 161, height: 28))
    }

    func cite(_ target: CitationTarget, label: String? = nil, id: String? = nil) {
        let link = id ?? "\(prefix).citation.\(targets.count)"
        targets[link] = target
        add(label ?? "\(target.label)  ·  \(target.title)", .reviewLink, id: link)
    }

    func table(_ table: DataTable, citations: Bool) {
        add(table.title, .white)
        add(table.columns.joined(separator: "   ·   "), .secondary)
        for row in table.rows {
            add(row.cells.map { $0.found ? $0.text : "\($0.text) [unverified]" }.joined(separator: "   ·   "))
            if citations, let target = row.target { cite(target) }
        }
        for issue in table.rejected { add("Row \(issue.row) omitted. \(issue.reason)", .reviewLink) }
        add("Copy CSV", .reviewLink, id: "\(prefix).csv.\(tables.count)")
        tables.append(table)
    }

    func review(_ reviewed: ReviewedRequest, hasKey: Bool, rect: CGRect, controls: ReviewControls, key: UUID) {
        let request = reviewed.request
        let destination = "\(request.provider.destination)  ·  \(reviewed.model)  ·  \(reviewed.body.count) bytes"
        controls.label(prefix + ".destination", destination, CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 26), color: .white)
        let bottom = rect.maxY - 32
        controls.button(prefix + ".back", "Edit", CGRect(x: rect.minX, y: bottom, width: 62, height: 32))
        controls.button(prefix + ".exact", exact ? "Summary" : "Exact JSON", CGRect(x: rect.minX + 70, y: bottom, width: 98, height: 32))
        controls.button(prefix + ".send." + reviewed.digest, "Send to \(request.provider.name)",
                        CGRect(x: rect.maxX - 136, y: bottom, width: 136, height: 32), accent: true, enabled: hasKey)
        if !hasKey {
            controls.label(prefix + ".no-key", "Add a key in Settings → Providers, then review again.",
                           CGRect(x: rect.minX, y: bottom - 25, width: rect.width, height: 22))
        }
        let body = CGRect(x: rect.minX, y: rect.minY + 31, width: rect.width, height: rect.height - (hasKey ? 70 : 95))
        draw(body, controls, key: key) {
            if exact { add(reviewed.text); return }
            add(request.question, .white)
            if !request.columns.isEmpty { add(request.columns.joined(separator: " · ")) }
            for site in request.sites { add(site.description) }
            for source in request.sources {
                add("\(source.id)  ·  \(source.title)", .white)
                add(source.address, .secondary)
                add("Captured \(source.captured.formatted(.iso8601))  ·  \(source.passages.count) of \(source.available) passages", .secondary)
                for passage in source.passages {
                    cite(CitationTarget(source, passage), label: "\(passage.id)   \(passage.text)",
                         id: "research.passage.\(source.offer.id).\(passage.id)")
                    if let note = passage.note { add(note) }
                }
            }
            for gap in request.leftOut { add("\(gap.source) omitted for length  ·  \(gap.ranges)", .secondary) }
        }
    }
}

extension RGBA {
    static let reviewLink = RGBA(hex: 0xFF8996)
}
