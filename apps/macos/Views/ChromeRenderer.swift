import AppKit
import BloodletterWeb
import Foundation
import IchorCore
import IchorMetal
import IchorReader
import IchorUI
import Metal

/// Renders Ichor's browser chrome (sidebar, toolbar, split panes, Bloodletter documents,
/// interactive form controls, find bar, prompt cards, automation drawer, and toast notices)
/// directly into `DesktopLayer`s for Metal submission.
@MainActor enum ChromeRenderer {

    // MARK: Sidebar

    static func renderSidebar(into layer: DesktopLayer, list: DesktopLayer, rect: CGRect, browser: Browser,
                              canExpand: Bool, scrollY: inout CGFloat, hoveredID: String?,
                              action: @escaping DesktopLayer.ControlAction) -> CGFloat {
        let collapsed = !canExpand || browser.settings.sidebarCollapsed
        layer.fillRect(rect, color: .ink)

        // Workspace header below traffic lights (y = 40..80)
        let headerRect = CGRect(x: rect.minX + (collapsed ? 0 : 8), y: rect.minY + 40,
                                width: rect.width - (collapsed ? 0 : 16), height: 40)
        if collapsed {
            let letter = String(browser.workspace.name.prefix(1))
            layer.drawText(letter, at: CGPoint(x: headerRect.midX, y: headerRect.minY + 4),
                           role: .gothic, size: 24, color: .bone, centered: true)
        } else {
            let nameW = layer.drawText(browser.workspace.name, at: CGPoint(x: headerRect.minX + 10, y: headerRect.minY + 4),
                                       role: .gothic, size: 25, color: .bone, maxWidth: headerRect.width - 42)
            if browser.profiles.count > 1 {
                layer.drawText(browser.workspace.context.profile.name,
                               at: CGPoint(x: headerRect.minX + 17 + nameW, y: headerRect.minY + 14),
                               role: .regular, size: 11, color: .secondary,
                               maxWidth: max(0, headerRect.width - 46 - nameW))
            }
            if !browser.isPrivate {
                layer.drawIcon("chevron.up.chevron.down",
                               in: CGRect(x: headerRect.maxX - 22, y: headerRect.midY - 7, width: 12, height: 14),
                               color: .secondary)
            }
        }
        let heading = "Workspace, \(browser.workspace.name)"
        if browser.isPrivate {
            layer.a11yNodes.append(A11yNode(id: "sidebar.workspace", role: .staticText, label: heading, frame: headerRect))
        } else {
            layer.addControl(HitTarget(frame: headerRect, kind: .button(id: "sidebar.workspace"), cursor: .pointingHand),
                             id: "sidebar.workspace", role: .popUpButton, label: heading, action: action)
        }

        // The list scrolls independently of the workspace heading and footer.
        let footerH: CGFloat = collapsed ? (canExpand ? 112 : 78) : 44
        let listTop = rect.minY + 84
        let listBottom = rect.maxY - footerH
        let viewport = CGRect(x: rect.minX, y: listTop, width: rect.width, height: max(1, listBottom - listTop))
        list.clear(clipRect: viewport, scale: layer.scale)
        let row: CGFloat = 34, groupGap: CGFloat = 8, groupHeader: CGFloat = 30, pinGap: CGFloat = 11
        let sections = browser.workspace.sections
        let height = sections.reduce(CGFloat(8)) { sum, section in
            let tabs = CGFloat(section.tabs.count) * row
            switch section.kind {
            case .pinned: return sum + tabs + (section.tabs.isEmpty ? 0 : pinGap)
            case .group(let group): return sum + groupGap + groupHeader + (group.collapsed ? 0 : tabs)
            case .loose: return sum + tabs
            }
        }
        let limit = max(0, height - viewport.height)
        scrollY = min(scrollY, limit)
        var y = listTop - scrollY
        for section in sections {
            switch section.kind {
            case .pinned:
                for tab in section.tabs {
                    if y + row >= listTop && y <= listBottom {
                        drawTabRow(into: list, tab: tab, x: rect.minX + 8, y: y, width: rect.width - 16,
                                   collapsed: collapsed, hoveredID: hoveredID, action: action)
                    }
                    y += row
                }
                if !section.tabs.isEmpty {
                    if y >= listTop && y <= listBottom {
                        list.fillRect(CGRect(x: rect.minX + 16, y: y + 4, width: rect.width - 32, height: 1), color: .divider)
                    }
                    y += pinGap
                }
            case .group(let group):
                y += groupGap
                let ghRect = CGRect(x: rect.minX + 8, y: y, width: rect.width - 16, height: 28)
                if y + 28 >= listTop && y <= listBottom {
                    list.drawIcon(group.collapsed ? "chevron.right" : "chevron.down",
                                   in: CGRect(x: ghRect.minX + 6, y: ghRect.midY - 6, width: 12, height: 12), color: .garnet)
                    if !collapsed {
                        list.drawText(group.name, at: CGPoint(x: ghRect.minX + 24, y: ghRect.minY + 6),
                                       role: .semibold, size: 12, color: RGBA.white.opacity(0.85), maxWidth: ghRect.width - 52)
                    }
                    if group.collapsed {
                        list.drawText("\(section.tabs.count)", at: CGPoint(x: ghRect.maxX - 18, y: ghRect.minY + 7),
                                       role: .regular, size: 11, color: .secondary)
                    }
                    list.addControl(HitTarget(frame: ghRect, kind: .groupHeader(group.id), cursor: .pointingHand),
                                    id: "group.\(group.id)", role: .button, label: "\(group.name), \(section.tabs.count) tabs",
                                    value: group.collapsed ? "collapsed" : "expanded", action: action)
                }
                y += groupHeader
                if !group.collapsed {
                    let indent: CGFloat = collapsed ? 0 : 8
                    for tab in section.tabs {
                        if y + row >= listTop && y <= listBottom {
                            drawTabRow(into: list, tab: tab, x: rect.minX + 8 + indent, y: y,
                                       width: rect.width - 16 - indent, collapsed: collapsed, hoveredID: hoveredID, action: action)
                        }
                        y += row
                    }
                }
            case .loose:
                for tab in section.tabs {
                    if y + row >= listTop && y <= listBottom {
                        drawTabRow(into: list, tab: tab, x: rect.minX + 8, y: y, width: rect.width - 16,
                                   collapsed: collapsed, hoveredID: hoveredID, action: action)
                    }
                    y += row
                }
            }
        }

        let tools = Tools(layer: layer, browser: browser, hovered: hoveredID, action: action)
        let footY = listBottom + 7
        func footer(_ index: CGFloat, _ x: CGFloat) -> CGRect {
            CGRect(x: collapsed ? rect.midX - 15 : x, y: footY + (collapsed ? index * 34 : 0), width: 30, height: 30)
        }
        tools.command("tab.new", "plus", footer(0, rect.minX + 8))
        let downloads = footer(1, rect.maxX - 72)
        tools.command("view.downloads", "arrow.down", downloads)
        if browser.downloads.running.contains(where: { $0.record.profile == browser.workspace.context.profile.id }) {
            layer.fillRect(downloads.insetBy(dx: 3, dy: 3), color: .clear, radius: 12, borderWidth: 2, borderColor: .garnet)
        }
        if canExpand { tools.command("view.sidebar", "sidebar.left", footer(2, rect.maxX - 38)) }
        return limit
    }

    static func drawTabBadge(into layer: DesktopLayer, tab: Tab, in rect: CGRect) {
        let address = tab.desktopAddress
        if address == nil, tab.url?.snapshotID != nil {
            layer.drawIcon("doc.text", in: rect.insetBy(dx: 2, dy: 2), color: .secondary)
        } else {
            layer.siteBadge(address, in: rect, dimmed: tab.isResting)
        }
    }

    private static func drawTabRow(into layer: DesktopLayer, tab: Tab, x: CGFloat, y: CGFloat, width: CGFloat,
                                   collapsed: Bool, hoveredID: String?, action: @escaping DesktopLayer.ControlAction) {
        let rowRect = CGRect(x: x, y: y, width: width, height: 32)
        let isFocused = tab.isFocused
        let rowKey = "tab.\(tab.id.uuidString)"
        let hovered = hoveredID == rowKey || hoveredID == "close.\(tab.id.uuidString)"
        layer.tabBackground(in: rowRect, selected: isFocused, visible: tab.isVisible, highlighted: hovered)

        layer.addControl(HitTarget(frame: rowRect, kind: .tab(tab.id), cursor: .pointingHand),
                         id: rowKey, role: .button, label: tab.title, value: tab.isResting ? "resting" : "",
                         selected: isFocused, action: action)

        let iconRect = collapsed
            ? CGRect(x: rowRect.midX - 10, y: rowRect.midY - 10, width: 20, height: 20)
            : CGRect(x: rowRect.minX + 10, y: rowRect.midY - 10, width: 20, height: 20)
        if tab.web?.loading == true {
            layer.drawIcon("arrow.triangle.2.circlepath", in: iconRect.insetBy(dx: 2, dy: 2), color: .garnet)
        } else {
            drawTabBadge(into: layer, tab: tab, in: iconRect)
        }

        let textColor = RGBA.white.opacity(isFocused ? 0.96 : tab.isResting ? 0.50 : 0.74)
        if !collapsed {
            let showClose = hovered || isFocused
            let titleMaxW = max(10, rowRect.width - 42 - (showClose ? 26 : 6))
            layer.drawText(tab.title, at: CGPoint(x: iconRect.maxX + 9, y: rowRect.minY + 8),
                           role: isFocused ? .medium : .regular, size: 13, color: textColor, maxWidth: titleMaxW)
            if showClose {
                let closeRect = CGRect(x: rowRect.maxX - 28, y: rowRect.minY + 2, width: 24, height: 28)
                if hoveredID == "close.\(tab.id.uuidString)" {
                    layer.fillRect(closeRect.insetBy(dx: 2, dy: 4), color: RGBA.white.opacity(0.09), radius: 5)
                }
                layer.drawIcon("xmark", in: CGRect(x: closeRect.midX - 5, y: closeRect.midY - 5, width: 10, height: 10), color: textColor)
                layer.addControl(HitTarget(frame: closeRect, kind: .closeTab(tab.id), cursor: .pointingHand),
                                 id: "close.\(tab.id)", role: .button, label: "Close \(tab.title)", action: action)
            }
        }
    }

    @MainActor private struct Tools {
        let layer: DesktopLayer
        let browser: Browser
        let hovered: String?
        let action: DesktopLayer.ControlAction

        func command(_ key: String, _ icon: String, _ frame: CGRect, tint: RGBA = .white.opacity(0.88)) {
            let command = Commands[key]
            button("cmd." + key, command.title(browser), icon, frame, enabled: command.enabled(browser), tint: tint)
        }

        func button(_ id: String, _ label: String, _ icon: String, _ frame: CGRect,
                    enabled: Bool = true, tint: RGBA = .white.opacity(0.88)) {
            layer.toolButton(icon, in: frame, inset: 7, highlighted: hovered == id, enabled: enabled, tint: tint)
            if enabled {
                layer.addControl(HitTarget(frame: frame, kind: .button(id: id), cursor: .pointingHand),
                                 id: id, role: .button, label: label, action: action)
            } else {
                layer.a11yNodes.append(A11yNode(id: id, role: .button, label: label, frame: frame, enabled: false))
            }
        }
    }

    // MARK: Toolbar

    static func renderToolbar(into layer: DesktopLayer, rect: CGRect, browser: Browser,
                              addressField: MetalTextField, editingAddress: Bool, hoveredID: String?,
                              action: @escaping DesktopLayer.ControlAction) -> [String] {
        layer.fillRect(rect, color: .chrome)
        let tab = browser.selected
        let padL = max(10, 89 - rect.minX)
        var x = rect.minX + padL
        let btnY = rect.midY - 15

        let tools = Tools(layer: layer, browser: browser, hovered: hoveredID, action: action)
        func next(_ spacing: CGFloat = 34) -> CGRect {
            defer { x += spacing }
            return CGRect(x: x, y: btnY, width: 30, height: 30)
        }
        let isLoading = tab.web?.loading == true
        // Reserve the options menu and an editable address. Move other
        // commands into that menu as space runs out.
        let badgeW: CGFloat = browser.isPrivate ? (rect.width - padL >= 436 ? 78 : 30) : 0
        let space = rect.width - padL - 54 - 102 - (browser.isPrivate ? badgeW + 10 : 0)
        let refresh = isLoading ? "go.stop" : "go.reload"
        var overflow: [String] = []
        if space >= 34 { tools.command("go.back", "arrow.left", next()) }
        else { overflow.append("go.back") }
        if space >= 140 { tools.command("go.forward", "arrow.right", next()) }
        else { overflow.append("go.forward") }
        if space >= 106 { tools.command(refresh, isLoading ? "xmark" : "arrow.clockwise", next(38)) }
        else { overflow.append(refresh) }

        var rightX = rect.maxX - 10
        func trailing(_ width: CGFloat = 30) -> CGRect {
            defer { rightX -= width + 4 }
            return CGRect(x: rightX - width, y: btnY, width: width, height: 30)
        }
        tools.button("toolbar.options", "Page options", "ellipsis", trailing(28))
        if space >= 174 { tools.command("ai.research", "sparkles", trailing()) }
        else { overflow.append("ai.research") }
        if space >= 68 {
            tools.command("page.reader", tab.reader == nil ? "text.book.closed" : "text.book.closed.fill",
                          trailing(), tint: tab.reader == nil ? .white.opacity(0.88) : .garnet)
        } else {
            overflow.append("page.reader")
        }

        if browser.isPrivate {
            let badgeRect = CGRect(x: rightX - badgeW - 4, y: rect.midY - 13, width: badgeW, height: 26)
            layer.fillRect(badgeRect, color: .badgeBg, radius: 13)
            layer.drawIcon("eyeglasses", in: CGRect(x: badgeRect.minX + 8, y: badgeRect.midY - 6, width: 14, height: 12), color: .bone)
            if badgeW > 30 {
                layer.drawText("Private", at: CGPoint(x: badgeRect.minX + 26, y: badgeRect.minY + 5), role: .medium, size: 12, color: .bone)
            }
            layer.a11yNodes.append(A11yNode(id: "toolbar.private", role: .staticText, label: "Private browsing", frame: badgeRect))
            rightX -= badgeW + 10
        }

        // Address bar capsule
        let pillRect = CGRect(x: x + 4, y: rect.midY - 16, width: max(1, rightX - x - 12), height: 32)
        layer.addressBackground(pillRect, focused: editingAddress, radius: 16, progress: isLoading ? tab.web?.progress : nil,
                                fill: .ink, border: RGBA.white.opacity(0.13))

        let siteIcon: String
        let iconColor: RGBA
        if let url = tab.url {
            if url.isFileURL || url.snapshotID != nil { siteIcon = "doc.text"; iconColor = .secondary }
            else if url.scheme == "http" { siteIcon = "lock.open"; iconColor = .garnet }
            else { siteIcon = "lock"; iconColor = .secondary }
        } else {
            siteIcon = "magnifyingglass"; iconColor = .secondary
        }
        layer.drawIcon(siteIcon, in: CGRect(x: pillRect.minX + 12, y: pillRect.midY - 7, width: 14, height: 14), color: iconColor)

        var textMaxX = pillRect.maxX - 12
        if tab.zoom != 100 && tab.url != nil && pillRect.width >= 135 {
            let zLabel = "\(tab.zoom)%"
            let zw = DesktopLayer.measureText(zLabel, role: .regular, size: 11).width + 8
            let zRect = CGRect(x: textMaxX - zw, y: pillRect.midY - 9, width: zw, height: 18)
            layer.drawText(zLabel, at: CGPoint(x: zRect.minX + 4, y: zRect.minY + 2), role: .regular, size: 11, color: .secondary)
            layer.addControl(HitTarget(frame: zRect, kind: .button(id: "cmd.view.actualSize"), cursor: .pointingHand),
                             id: "cmd.view.actualSize", role: .button, label: "Reset zoom", value: zLabel, action: action)
            textMaxX -= zw + 6
        }

        let fieldRect = CGRect(x: pillRect.minX + 32, y: pillRect.minY + 2, width: max(1, textMaxX - (pillRect.minX + 32)), height: pillRect.height - 4)
        addressField.draw(into: layer, frame: fieldRect, focused: editingAddress)

        let hit = CGRect(x: pillRect.minX, y: pillRect.minY, width: textMaxX - pillRect.minX + 6, height: pillRect.height)
        layer.addControl(HitTarget(frame: hit, kind: .textField(id: "address"), cursor: .iBeam),
                         id: "toolbar.address", role: .textField, label: "Location", value: addressField.text, action: action)
        return overflow
    }

    // MARK: Bloodletter Document & Interactive Web Controls

    /// Preserve document reading order and link geometry across scrolling.
    /// This index lives with the visible pane, never with a closed tab.
    struct DocumentIndex {
        struct Row {
            let block: DocumentRenderer.Layout.Block
            let text: String
            let heading: Bool
            let links: [DocumentRenderer.Piece]
        }
        let scene: UUID
        let rows: [Row]
        let figures: Int

        init(scene: UUID, layout: DocumentRenderer.Layout, document: PageDocument, pieces: [DocumentRenderer.Piece]) {
            self.scene = scene
            let links = Dictionary(grouping: pieces.filter { $0.link != nil }, by: \.block)
            let blocks = document.blocksInOrder
            let source = Dictionary(uniqueKeysWithValues: blocks.map { ($0.id, $0) })
            figures = blocks.count { $0.kind == .figure }
            rows = layout.blocks.compactMap { block in
                let item = source[block.id]
                let words: String
                switch block.id {
                case "title": words = document.title
                case "byline": words = [document.byline, document.site].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                default: words = item?.ownText ?? ""
                }
                guard !words.isEmpty || links[block.id] != nil else { return nil }
                return Row(block: block, text: words, heading: block.id == "title" || item?.kind == .heading, links: links[block.id] ?? [])
            }
        }

        @MainActor func addTargets(to layer: DesktopLayer, offset: Double, owner: UUID, action: @escaping DesktopLayer.ControlAction) {
            let body = layer.clipRect
            let origin = body.minY - (offset * layer.scale).rounded() / layer.scale
            for row in rows {
                let y = origin + row.block.y
                if y >= body.maxY { break }
                guard y + row.block.height > body.minY else { continue }
                if !row.text.isEmpty {
                    let frame = CGRect(x: body.minX, y: y, width: body.width, height: row.block.height)
                    layer.a11yNodes.append(A11yNode(id: "doc.\(row.block.id)", role: .staticText,
                        subrole: row.heading ? NSAccessibility.Subrole(rawValue: "AXHeading") : nil,
                        label: row.text, value: row.text, frame: frame))
                }
                for piece in row.links {
                    let frame = piece.frame.offsetBy(dx: body.minX, dy: origin)
                    guard frame.intersects(body), let href = piece.link, let url = URL(string: href) else { continue }
                    let label = Range(piece.range, in: row.text).map { String(row.text[$0]) } ?? ""
                    layer.addControl(HitTarget(frame: frame, kind: .documentLink(url, owner: owner), cursor: .pointingHand),
                        id: "link.\(row.block.id).\(piece.range.location)", role: .link, label: label.isEmpty ? href : label, action: action)
                }
            }
        }
    }

    private static func rowHeight(_ control: ExtractedWebPage.Control) -> CGFloat {
        control.tag == "textarea" ? 72 : 34
    }

    private static func rowSpacing(_ control: ExtractedWebPage.Control) -> CGFloat {
        control.isField && !control.label.isEmpty ? 28 : 12
    }

    static func formHeight(_ controls: [ExtractedWebPage.Control]) -> Double {
        var height = 0.0
        for control in controls where control.visible && control.isFormControl {
            height += rowSpacing(control) + rowHeight(control)
        }
        return height == 0 ? 0 : height + 24
    }

    static func renderPreview(_ texture: MTLTexture, into layer: DesktopLayer, rect: CGRect, tab: UUID) {
        // Keep the first line anchored and crop without flattening glyphs.
        // Continue the web page's white paper below short documents.
        let height = rect.width * CGFloat(texture.height) / CGFloat(texture.width)
        var frame = rect
        frame.size.height = min(height, rect.height)
        layer.fillRect(rect, color: .white)
        layer.drawImage(texture, in: frame, uv: SIMD4(0, 0, 1, Float(frame.height / height)))

        let label = "Waking this tab…"
        let pill = CGRect(x: rect.midX - 80, y: rect.maxY - 50, width: 160, height: 32)
        layer.fillRect(pill, color: RGBA.ink.opacity(0.92), radius: 16)
        layer.drawText(label, at: CGPoint(x: pill.midX, y: pill.minY + 8), role: .medium, size: 12, color: .white, centered: true)
        layer.a11yNodes.append(A11yNode(id: "preview.\(tab)", role: .staticText, label: label, frame: pill))
    }

    static func renderWebPage(into layer: DesktopLayer, chrome: DesktopLayer, page: WebPage, rect: CGRect,
                              index: inout DocumentIndex?, action: @escaping DesktopLayer.ControlAction,
                              hoveredID: String?, activeControlField: MetalTextField?) {
        let scale = layer.scale
        var contentRect = rect

        // Subtle compatibility notice strip if scripts/media were skipped
        if let note = page.unsupportedNote {
            let barH: CGFloat = 24
            let barRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: barH)
            chrome.fillRect(barRect, color: RGBA(hex: 0x181D22))
            chrome.drawText(note, at: CGPoint(x: barRect.minX + 12, y: barRect.minY + 4),
                           role: .regular, size: 11, color: .secondary, maxWidth: barRect.width - 24)
            chrome.fillRect(CGRect(x: barRect.minX, y: barRect.maxY - 1, width: barRect.width, height: 1), color: .divider)
            contentRect = CGRect(x: rect.minX, y: rect.minY + barH, width: rect.width, height: max(0, rect.height - barH))
        }

        layer.clipRect = contentRect
        if index?.scene != page.scene?.identity { index = nil }
        guard !contentRect.isEmpty else { return }
        page.viewportHeight = Double(contentRect.height)

        if let err = page.failure?.message {
            renderFailure(into: layer, rect: contentRect, title: page.url.host ?? page.url.absoluteString,
                          error: err, isLocal: false, hoveredID: hoveredID)
            return
        }

        if let scene = page.scene {
            let originPx = CGPoint(x: contentRect.minX * scale, y: contentRect.minY * scale)
            let scrollYPx = Int((page.scrollY * Double(scale)).rounded())
            scene.populate(layer: layer, session: page.sceneSession, originPx: originPx, scrollYPx: scrollYPx,
                           viewportHeightPx: Int((contentRect.height * scale).rounded()),
                           pictures: page.pictureTextures,
                           highlights: DocumentGeometry.highlights(in: page.pieces, passage: page.passageHighlight,
                               matches: page.findMatches.map { ($0.block, $0.range) }, selected: page.findIndex))

            if index == nil, let layout = page.layout, let document = page.extracted?.full_document {
                index = DocumentIndex(scene: scene.identity, layout: layout, document: document, pieces: page.pieces)
            }
            index?.addTargets(to: layer, offset: page.scrollY, owner: page.visit, action: action)

            // Interactive form controls panel rendered at the bottom of the document if the page has form inputs/buttons
            if let controls = page.extracted?.controls.filter({ $0.visible && $0.isFormControl }),
               !controls.isEmpty {
                var cy = contentRect.minY + CGFloat((page.layout?.height ?? 0) - page.scrollY)
                let cx = contentRect.minX + 24
                let cw = min(460, max(1, contentRect.width - 48))
                for ctrl in controls {
                    cy += rowSpacing(ctrl)
                    let rowH = rowHeight(ctrl)
                    if cy + rowH >= contentRect.minY && cy <= contentRect.maxY {
                        if !ctrl.label.isEmpty && ctrl.isField {
                            layer.drawText(ctrl.label, at: CGPoint(x: cx, y: cy - 16), role: .medium, size: 12, color: RGBA(hex: 0x24292E))
                        }
                        let box = CGRect(x: cx, y: cy, width: ctrl.isField ? cw : min(200, cw), height: rowH)
                        let kind = HitTarget.Kind.documentControl(id: ctrl.id, visit: page.visit)
                        let id = "form.\(ctrl.id)"
                        let label = [ctrl.label, ctrl.placeholder, ctrl.name].first { !$0.isEmpty } ?? ctrl.type
                        if ctrl.isTextField {
                            let isFocused = activeControlField != nil && page.focusedControlID == ctrl.id
                            layer.fillRect(box, color: RGBA(hex: 0xF6F8FA), radius: 6, borderWidth: isFocused ? 1.5 : 1,
                                           borderColor: isFocused ? .garnet : RGBA(hex: 0xD0D7DE))
                            if isFocused, let field = activeControlField {
                                field.textColor = RGBA(hex: 0x111519)
                                field.draw(into: layer, frame: box.insetBy(dx: 8, dy: 4), focused: true)
                            } else {
                                let v = page.controlValues[ctrl.id] ?? ctrl.value
                                let shown = ctrl.type == "password" ? String(repeating: "•", count: v.count) : (v.isEmpty && ctrl.label != ctrl.placeholder ? ctrl.placeholder : v)
                                layer.drawText(shown, at: CGPoint(x: box.minX + 8, y: box.minY + 8), role: .regular, size: 13,
                                               color: v.isEmpty ? RGBA(hex: 0x6B7280) : RGBA(hex: 0x111519), maxWidth: box.width - 16)
                            }
                            let value = ctrl.type == "password" ? "" : page.controlValues[ctrl.id] ?? ctrl.value
                            layer.addControl(HitTarget(frame: box, kind: kind, cursor: .iBeam), id: id,
                                             role: ctrl.tag == "textarea" ? .textArea : .textField, label: label,
                                             value: value, enabled: !ctrl.disabled && !ctrl.readonly, action: action)
                        } else if ctrl.tag == "select" {
                            layer.fillRect(box, color: RGBA(hex: 0xF6F8FA), radius: 6, borderWidth: 1, borderColor: RGBA(hex: 0xD0D7DE))
                            let idx = page.controlSelectedIndex[ctrl.id] ?? 0
                            let txt = ctrl.options.indices.contains(idx) ? ctrl.options[idx].text : ""
                            layer.drawText(txt, at: CGPoint(x: box.minX + 10, y: box.minY + 9), role: .regular, size: 13, color: RGBA(hex: 0x111519), maxWidth: box.width - 30)
                            layer.drawIcon("chevron.up.chevron.down", in: CGRect(x: box.maxX - 20, y: box.midY - 6, width: 12, height: 12), color: RGBA(hex: 0x586069))
                            layer.addControl(HitTarget(frame: box, kind: kind, cursor: .pointingHand), id: id, role: .popUpButton,
                                             label: label, value: txt, enabled: !ctrl.disabled, action: action)
                        } else if ctrl.type == "checkbox" || ctrl.type == "radio" {
                            let chk = page.controlChecked[ctrl.id] ?? ctrl.checked
                            let cb = CGRect(x: cx, y: cy + 7, width: 18, height: 18)
                            layer.fillRect(cb, color: chk ? .garnet : RGBA(hex: 0xF6F8FA), radius: ctrl.type == "radio" ? 9 : 4,
                                           borderWidth: 1, borderColor: chk ? .garnet : RGBA(hex: 0x8B949E))
                            if chk { layer.drawIcon("checkmark", in: cb.insetBy(dx: 3, dy: 3), color: .white) }
                            layer.addControl(HitTarget(frame: box, kind: kind, cursor: .pointingHand), id: id,
                                             role: ctrl.type == "radio" ? .radioButton : .checkBox, label: label,
                                             value: chk ? "1" : "0", enabled: !ctrl.disabled, action: action)
                        } else {
                            let enabled = !ctrl.disabled && (ctrl.submitsForm || ctrl.type == "reset" && ctrl.form >= 0)
                            let text = ctrl.label.isEmpty ? (ctrl.submitsForm ? "Submit" : ctrl.type == "reset" ? "Reset" : "Button") : ctrl.label
                            layer.fillRect(box, color: enabled ? RGBA(hex: 0xAF1F35) : .raised, radius: 7)
                            layer.drawText(text, at: CGPoint(x: box.midX, y: box.minY + 9), role: .medium, size: 13,
                                           color: enabled ? .white : .muted, maxWidth: box.width - 12, centered: true)
                            layer.addControl(HitTarget(frame: box, kind: kind, cursor: enabled ? .pointingHand : .arrow),
                                             id: id, role: .button, label: text, enabled: enabled, action: action)
                        }
                    }
                    cy += rowH
                }
            }

            // Vertical scrollbar thumb
            let docH = page.contentHeight
            if docH > Double(contentRect.height) + 1 {
                let frac = CGFloat(page.scrollY / max(1, docH - Double(contentRect.height)))
                let thumbH = max(32, contentRect.height * CGFloat(Double(contentRect.height) / docH))
                let thumbY = contentRect.minY + frac * (contentRect.height - thumbH)
                layer.fillRect(CGRect(x: contentRect.maxX - 8, y: thumbY, width: 5, height: thumbH),
                               color: RGBA(hex: 0x000000, alpha: 0.28), radius: 2.5)
            }
        } else {
            layer.fillRect(contentRect, color: .chrome)
            layer.drawText(page.loading ? "Loading \(page.url.host ?? page.url.absoluteString)…" : "Empty page",
                           at: CGPoint(x: contentRect.midX, y: contentRect.midY - 8),
                           role: .regular, size: 14, color: .secondary, centered: true)
        }
    }

    static func readerBody(in rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: rect.minY + 30, width: rect.width, height: max(0, rect.height - 30))
    }

    static func renderReader(into layer: DesktopLayer, chrome: DesktopLayer, reader: ReaderPage, passage: String?, rect: CGRect, hoveredID: String?,
                             index: inout DocumentIndex?, action: @escaping DesktopLayer.ControlAction,
                             leave: @escaping @MainActor () -> Void) {
        let bodyRect = readerBody(in: rect)
        let barRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: bodyRect.minY - rect.minY)

        layer.clipRect = bodyRect
        switch reader.surface {
        case .preparing:
            index = nil
            layer.fillRect(bodyRect, color: .nightPaper)
            layer.drawText("Preparing reader…", at: CGPoint(x: bodyRect.midX, y: bodyRect.midY - 8),
                           role: .regular, size: 14, color: .secondary, centered: true)
        case .failed(let reason):
            index = nil
            layer.fillRect(bodyRect, color: .nightPaper)
            renderFailure(into: layer, rect: bodyRect, title: reader.document.title, error: reason, isLocal: false, hoveredID: hoveredID)
        case .bloodletter(_, let scene):
            let scale = layer.scale
            scene.populate(layer: layer, session: reader.id,
                           originPx: CGPoint(x: bodyRect.minX * scale, y: bodyRect.minY * scale),
                           scrollYPx: Int((reader.scrollY * Double(scale)).rounded()),
                           viewportHeightPx: Int((bodyRect.height * scale).rounded()),
                           pictures: reader.pictureTextures,
                           highlights: DocumentGeometry.highlights(in: reader.pieces, passage: passage,
                               matches: reader.matches.map { ($0.block, $0.range) }, selected: reader.match))
            if index?.scene != scene.identity, let layout = reader.layout {
                index = DocumentIndex(scene: scene.identity, layout: layout, document: reader.document, pieces: reader.pieces)
            }
            index?.addTargets(to: layer, offset: reader.scrollY, owner: reader.id, action: action)
        }

        chrome.fillRect(barRect, color: .chrome)
        chrome.fillRect(CGRect(x: barRect.minX, y: barRect.maxY - 1, width: barRect.width, height: 1), color: .divider)
        chrome.drawIcon("text.book.closed", in: CGRect(x: barRect.minX + 14, y: barRect.midY - 7, width: 14, height: 14), color: .garnet)

        var parts: [String] = []
        if case .saved(let date) = reader.origin { parts.append("Saved \(date.formatted(date: .abbreviated, time: .shortened))") }
        else { parts.append("Reader") }
        let left = reader.document.omitted.filter { $0.count > 0 }.map { "\($0.count) \($0.kind)" }
        let missing = (index?.figures ?? reader.document.blocksInOrder.count { $0.kind == .figure }) - reader.pictures.count
        let all = left + (missing > 0 ? ["\(missing) picture\(missing == 1 ? "" : "s")"] : [])
        if !all.isEmpty { parts.append("Not shown: " + all.joined(separator: ", ")) }
        let note = parts.joined(separator: "  ·  ")
        chrome.drawText(note, at: CGPoint(x: barRect.minX + 36, y: barRect.minY + 8),
                       role: .regular, size: 12, color: .secondary, maxWidth: barRect.width - 160)

        let leaveLabel = reader.origin == .live ? "Show Original" : "Open Live Page"
        let lw = DesktopLayer.measureText(leaveLabel, role: .medium, size: 12).width
        let leaveRect = CGRect(x: barRect.maxX - lw - 20, y: barRect.minY + 3, width: lw + 12, height: 24)
        chrome.drawText(leaveLabel, at: CGPoint(x: leaveRect.minX + 6, y: leaveRect.minY + 5), role: .medium, size: 12, color: .bone)
        chrome.hitTargets.append(HitTarget(frame: leaveRect, kind: .button(id: "reader.leave"), cursor: .pointingHand))
        chrome.a11yNodes.append(A11yNode(id: "reader.leave", role: .button, label: leaveLabel, frame: leaveRect, onPress: leave))
    }

    static func renderLocalFrame(into layer: DesktopLayer, frame: Frame, rect: CGRect, scrollY: Double, zoom: Int) {
        let scale = layer.scale
        let z = CGFloat(zoom) / 100.0 * scale
        frame.scene.populate(layer: layer, session: frame.id,
                             originPx: CGPoint(x: rect.minX * scale, y: rect.minY * scale),
                             scrollYPx: Int((scrollY * Double(scale)).rounded()),
                             viewportHeightPx: Int((rect.height * scale).rounded()),
                             pictures: [:], zoom: z)
    }

    static func renderFailure(into layer: DesktopLayer, rect: CGRect, title: String, error: String,
                              isLocal: Bool, hoveredID: String?) {
        layer.fillRect(rect, color: .chrome)
        let cx = rect.midX
        var y = rect.midY - 70
        layer.drawIcon(isLocal ? "doc.badge.ellipsis" : "wifi.exclamationmark",
                       in: CGRect(x: cx - 18, y: y, width: 36, height: 36), color: .garnet)
        y += 46
        layer.drawText("Couldn’t open \(title)", at: CGPoint(x: cx, y: y), role: .semibold, size: 17, color: .white, centered: true)
        y += 28
        layer.drawText(error, at: CGPoint(x: cx, y: y), role: .regular, size: 13, color: .secondary,
                       maxWidth: min(460, rect.width - 48), centered: true)
        y += 38
        let tryRect = CGRect(x: cx - 108, y: y, width: 100, height: 30)
        layer.fillRect(tryRect, color: hoveredID == "fail.retry" ? .garnet : .raised, radius: 7,
                       borderWidth: 1, borderColor: .borderSubtle)
        layer.drawText("Try Again", at: CGPoint(x: tryRect.midX, y: tryRect.minY + 7), role: .medium, size: 13, color: .white, centered: true)
        layer.hitTargets.append(HitTarget(frame: tryRect, kind: .button(id: "fail.retry"), cursor: .pointingHand))

        let altID = isLocal ? "fail.file" : "fail.location"
        let altTitle = isLocal ? "Open File…" : "Open Location"
        let altRect = CGRect(x: cx + 8, y: y, width: 112, height: 30)
        layer.fillRect(altRect, color: hoveredID == altID ? .raised : .ink, radius: 7,
                       borderWidth: 1, borderColor: .borderSubtle)
        layer.drawText(altTitle, at: CGPoint(x: altRect.midX, y: altRect.minY + 7), role: .medium, size: 13, color: .bone, centered: true)
        layer.hitTargets.append(HitTarget(frame: altRect, kind: .button(id: altID), cursor: .pointingHand))
    }

    // MARK: Find Bar & Page Prompt Card

    static func renderFindBar(into layer: DesktopLayer, paneRect: CGRect, browser: Browser, tab: Tab,
                              findField: MetalTextField, focused: Bool, hoveredID: String?,
                              action: @escaping DesktopLayer.ControlAction) {
        let compact = paneRect.width < 354
        let edge: CGFloat = compact ? 6 : 12
        let w = min(330, paneRect.width - 2 * edge)
        let h: CGFloat = compact ? 72 : 40
        let topOffset: CGFloat = tab.reader == nil ? 12 : 42
        let bar = CGRect(x: paneRect.maxX - w - edge, y: paneRect.minY + topOffset, width: w, height: h)
        layer.shadow(bar, color: RGBA.black.opacity(0.5), radius: 10, blur: 12, offsetY: 5)
        layer.fillRect(bar, color: .ink, radius: 10, borderWidth: 1, borderColor: focused ? .garnet : RGBA.white.opacity(0.18))

        let fieldRect = CGRect(x: bar.minX + 12, y: bar.minY + 6, width: compact ? w - 24 : 156, height: 28)
        findField.draw(into: layer, frame: fieldRect, focused: focused)
        layer.addControl(HitTarget(frame: fieldRect, kind: .textField(id: "find"), cursor: .iBeam),
                         id: "find.input", role: .textField, label: "Find in page", value: findField.text, action: action)

        let status: String
        if let reader = tab.reader {
            status = browser.findText.isEmpty ? "" : reader.matches.isEmpty ? "Not found" : "\(reader.match + 1) of \(reader.matches.count)"
        } else if let res = tab.web?.finder, !browser.findText.isEmpty {
            if let c = res.count { status = c == 0 ? "Not found" : "\(res.current) of \(c)" + (res.capped ? "+" : "") }
            else { status = res.found ? "Found" : "Not found" }
        } else { status = "" }
        let statusX = bar.minX + (compact ? 10 : 174)
        let statusRect = CGRect(x: statusX, y: bar.maxY - 34, width: max(1, bar.maxX - 90 - statusX), height: 28)
        if !status.isEmpty {
            layer.drawText(status, at: CGPoint(x: statusX, y: statusRect.minY + 6), role: .regular, size: 12,
                           color: status == "Not found" ? .garnet : .secondary, maxWidth: statusRect.width)
            layer.a11yNodes.append(A11yNode(id: "find.status", role: .staticText, label: status, frame: statusRect))
        }
        let tools = Tools(layer: layer, browser: browser, hovered: hoveredID, action: action)
        func control(_ offset: CGFloat) -> CGRect {
            CGRect(x: bar.maxX - offset, y: bar.maxY - 35, width: 26, height: 30)
        }
        tools.button("find.prev", "Previous match", "chevron.up", control(88), enabled: !browser.findText.isEmpty)
        tools.button("find.next", "Next match", "chevron.down", control(60), enabled: !browser.findText.isEmpty)
        tools.button("find.close", "Close Find", "xmark", control(32))
    }

    static func renderPromptCard(into layer: DesktopLayer, paneRect: CGRect, prompt: PagePrompt,
                                 userField: MetalTextField?, passField: MetalTextField?, activeFieldID: String?,
                                 activate: @escaping @MainActor (String) -> Void) {
        let w = min(440, paneRect.width - 32)
        let hasFields: Bool
        let title: String
        let detail: String?
        switch prompt.kind {
        case .alert(let m): title = "\(prompt.origin) says"; detail = String(m.prefix(300)); hasFields = false
        case .confirm(let m): title = "\(prompt.origin) says"; detail = String(m.prefix(300)); hasFields = false
        case .text(let m, _): title = "\(prompt.origin) says"; detail = String(m.prefix(300)); hasFields = true
        case .permission(let p): title = "Allow \(prompt.origin) to use \(p.map(\.title).joined(separator: ", "))?"; detail = nil; hasFields = false
        case .signIn(let realm, let failed):
            title = (failed ? "That didn’t work. " : "") + "Sign in to \(prompt.origin)" + (realm.isEmpty ? "" : " (\(realm))")
            detail = "Ichor forgets this password when you quit."
            hasFields = true
        case .externalApp(let name, let url):
            title = "\(prompt.origin) wants to open \(name)"
            detail = String(url.absoluteString.prefix(200))
            hasFields = false
        }
        let isSignIn: Bool = if case .signIn = prompt.kind { true } else { false }
        let h: CGFloat = 110 + (detail != nil ? 28 : 0) + (hasFields ? (isSignIn ? 76 : 40) : 0)
        let card = CGRect(x: paneRect.midX - w * 0.5, y: paneRect.minY + 20, width: w, height: h)
        layer.a11yNodes.append(A11yNode(id: "prompt.title", role: .staticText,
                                       label: [title, detail].compactMap { $0 }.joined(separator: ". "), frame: card))
        layer.shadow(card, color: RGBA.black.opacity(0.6), radius: 13, blur: 24, offsetY: 10)
        layer.fillRect(card, color: .ink, radius: 13, borderWidth: 1, borderColor: RGBA.white.opacity(0.18))

        var y = card.minY + 18
        layer.drawText(title, at: CGPoint(x: card.minX + 18, y: y), role: .semibold, size: 14, color: .white, maxWidth: w - 36)
        y += 26
        if let detail {
            layer.drawText(detail, at: CGPoint(x: card.minX + 18, y: y), role: .regular, size: 13, color: .secondary, maxWidth: w - 36)
            y += 26
        }
        if isSignIn {
            let uRect = CGRect(x: card.minX + 18, y: y, width: w - 36, height: 30)
            layer.fillRect(uRect, color: .chrome, radius: 6, borderWidth: 1, borderColor: activeFieldID == "prompt.user" ? .garnet : .borderSubtle)
            userField?.draw(into: layer, frame: uRect.insetBy(dx: 8, dy: 4), focused: activeFieldID == "prompt.user")
            layer.hitTargets.append(HitTarget(frame: uRect, kind: .prompt(prompt.id, control: "prompt.user"), cursor: .iBeam))
            layer.a11yNodes.append(A11yNode(id: "prompt.user", role: .textField, label: "User name", value: userField?.text ?? "",
                                           frame: uRect) { activate("prompt.user") })
            y += 38
            let pRect = CGRect(x: card.minX + 18, y: y, width: w - 36, height: 30)
            layer.fillRect(pRect, color: .chrome, radius: 6, borderWidth: 1, borderColor: activeFieldID == "prompt.pass" ? .garnet : .borderSubtle)
            passField?.draw(into: layer, frame: pRect.insetBy(dx: 8, dy: 4), focused: activeFieldID == "prompt.pass")
            layer.hitTargets.append(HitTarget(frame: pRect, kind: .prompt(prompt.id, control: "prompt.pass"), cursor: .iBeam))
            layer.a11yNodes.append(A11yNode(id: "prompt.pass", role: .textField, subrole: .secureTextField,
                                           label: "Password", frame: pRect) { activate("prompt.pass") })
            y += 38
        } else if hasFields {
            let tRect = CGRect(x: card.minX + 18, y: y, width: w - 36, height: 30)
            layer.fillRect(tRect, color: .chrome, radius: 6, borderWidth: 1, borderColor: activeFieldID == "prompt.user" ? .garnet : .borderSubtle)
            userField?.draw(into: layer, frame: tRect.insetBy(dx: 8, dy: 4), focused: activeFieldID == "prompt.user")
            layer.hitTargets.append(HitTarget(frame: tRect, kind: .prompt(prompt.id, control: "prompt.user"), cursor: .iBeam))
            layer.a11yNodes.append(A11yNode(id: "prompt.user", role: .textField, label: "Response", value: userField?.text ?? "",
                                           frame: tRect) { activate("prompt.user") })
            y += 38
        }

        let acceptRect = CGRect(x: card.maxX - 98, y: card.maxY - 42, width: 80, height: 28)
        layer.fillRect(acceptRect, color: .garnet, radius: 7)
        layer.drawText(isSignIn ? "Sign In" : "OK", at: CGPoint(x: acceptRect.midX, y: acceptRect.minY + 6),
                       role: .medium, size: 13, color: .white, centered: true)
        layer.hitTargets.append(HitTarget(frame: acceptRect, kind: .prompt(prompt.id, control: "prompt.accept"), cursor: .pointingHand))

        let cancelRect = CGRect(x: acceptRect.minX - 88, y: card.maxY - 42, width: 80, height: 28)
        layer.fillRect(cancelRect, color: .raised, radius: 7, borderWidth: 1, borderColor: .borderSubtle)
        layer.drawText("Cancel", at: CGPoint(x: cancelRect.midX, y: cancelRect.minY + 6),
                       role: .medium, size: 13, color: .bone, centered: true)
        layer.hitTargets.append(HitTarget(frame: cancelRect, kind: .prompt(prompt.id, control: "prompt.cancel"), cursor: .pointingHand))
        layer.a11yNodes.append(A11yNode(id: "prompt.cancel", role: .button, label: "Cancel", frame: cancelRect) {
            activate("prompt.cancel")
        })
        layer.a11yNodes.append(A11yNode(id: "prompt.accept", role: .button, label: isSignIn ? "Sign In" : "OK", frame: acceptRect) {
            activate("prompt.accept")
        })
    }

    // MARK: Messages

    static func renderMessage(into layer: DesktopLayer, size: CGSize, text: String, hoveredID: String?,
                              dismiss: @escaping @MainActor () -> Void) {
        let width = min(560, size.width - 44)
        guard width > 66, size.height > 84 else { return }
        let lines = DesktopLayer.wrappedLines(text, width: width - 66, size: 13,
                                              limit: min(8, Int((size.height - 60) / 19)), role: .medium)
        guard !lines.isEmpty else { return }
        let body = min(width - 66, ceil(lines.map { DesktopLayer.measureText($0, role: .medium, size: 13).width }.max() ?? 0))
        let height = CGFloat(lines.count) * 19
        let rect = CGRect(x: floor((size.width - body - 66) / 2), y: size.height - height - 48,
                          width: body + 66, height: height + 24)
        layer.fillRect(rect, color: .ink, radius: 14, borderWidth: 1, borderColor: RGBA.white.opacity(0.22))
        let label = CGRect(x: rect.minX + 17, y: rect.minY + 12, width: body, height: height)
        for (index, line) in lines.enumerated() {
            layer.drawText(line, at: CGPoint(x: label.minX, y: label.minY + 1 + CGFloat(index) * 19),
                           role: .medium, size: 13, color: .bone, maxWidth: body)
        }
        layer.a11yNodes.append(A11yNode(id: "message.body", role: .staticText, label: text, frame: label))
        let close = CGRect(x: rect.maxX - 39, y: rect.midY - 16, width: 32, height: 32)
        layer.toolButton("xmark", in: close, inset: 10, highlighted: hoveredID == "message.close")
        layer.hitTargets.append(HitTarget(frame: rect, kind: .button(id: "message.close"), cursor: .pointingHand))
        layer.a11yNodes.append(A11yNode(id: "message.close", role: .button, label: "Dismiss message",
                                        frame: close, onPress: dismiss))
    }

    static func renderNotice(into layer: DesktopLayer, size: CGSize, text: String) {
        let w = DesktopLayer.measureText(text, role: .medium, size: 13).width + 36
        let rect = CGRect(x: (size.width - w) * 0.5, y: size.height - 60, width: w, height: 36)
        layer.fillRect(rect, color: .ink, radius: 18, borderWidth: 1, borderColor: RGBA.white.opacity(0.18))
        layer.drawText(text, at: CGPoint(x: rect.midX, y: rect.minY + 10), role: .medium, size: 13, color: .white, centered: true)
        layer.a11yNodes.append(A11yNode(id: "notice", role: .staticText, label: text, frame: rect))
    }
}
