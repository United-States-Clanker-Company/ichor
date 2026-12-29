import AppKit
import Foundation
import Metal

/// Renders Ichor's browser chrome (sidebar, toolbar, split panes, Bloodletter documents,
/// interactive form controls, find bar, prompt cards, automation drawer, and toast notices)
/// directly into `RetainedLayer`s for Metal submission.
@MainActor enum ChromeRenderer {

    // MARK: Site Initial Badge

    static func drawInitial(into layer: RetainedLayer, tab: Tab, in rect: CGRect, dimmed: Bool = false) {
        let alpha: Float = dimmed ? 0.6 : 1.0
        if tab.url == nil {
            if let tex = MetalArtwork.texture(named: "Mark") {
                let inset = rect.insetBy(dx: 2, dy: 1)
                let aspect = CGFloat(tex.width) / max(1, CGFloat(tex.height))
                let w = min(inset.width, inset.height * aspect)
                let h = w / max(0.1, aspect)
                layer.drawImage(tex, in: CGRect(x: rect.midX - w * 0.5, y: rect.midY - h * 0.5, width: w, height: h), opacity: alpha)
            }
            return
        }
        layer.fillRect(rect, color: RGBA.badgeBg.opacity(alpha), radius: 4)
        if let url = tab.url, !url.isFileURL {
            let host = url.host?.replacingOccurrences(of: "www.", with: "", options: .anchored) ?? ""
            if let ch = host.first(where: { $0.isLetter || $0.isNumber }) {
                let s = String(ch).uppercased()
                layer.drawText(s, at: CGPoint(x: rect.midX, y: rect.minY - 1), role: .gothic, size: rect.height * 0.85,
                               color: RGBA.bone.opacity(alpha), centered: true)
                return
            }
        }
        layer.drawIcon("doc.text", in: rect.insetBy(dx: 3, dy: 3), color: RGBA.bone.opacity(alpha))
    }

    // MARK: Sidebar

    static func renderSidebar(into layer: RetainedLayer, rect: CGRect, browser: Browser,
                              scrollY: CGFloat, hoveredID: String?) -> CGFloat {
        let collapsed = browser.settings.sidebarCollapsed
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
        if !browser.isPrivate {
            layer.hitTargets.append(HitTarget(frame: headerRect, kind: .button(id: "sidebar.workspace"), cursor: .pointingHand))
        }
        layer.a11yNodes.append(A11yNode(id: "sidebar.workspace", role: .popUpButton,
                                        label: "Workspace, \(browser.workspace.name)", frame: headerRect))

        // Tab list area (clipped visually via y-culling between y=84 and footerTop)
        let footerH: CGFloat = collapsed ? 112 : 44
        let listTop = rect.minY + 84
        let listBottom = rect.maxY - footerH
        var y = listTop - scrollY
        let startY = y

        for section in browser.workspace.sections {
            switch section.kind {
            case .pinned:
                for tab in section.tabs {
                    if y + 34 >= listTop && y <= listBottom {
                        drawTabRow(into: layer, tab: tab, x: rect.minX + 8, y: y, width: rect.width - 16,
                                   collapsed: collapsed, hoveredID: hoveredID, browser: browser)
                    }
                    y += 34
                }
                if !section.tabs.isEmpty {
                    if y >= listTop && y <= listBottom {
                        layer.fillRect(CGRect(x: rect.minX + 16, y: y + 4, width: rect.width - 32, height: 1), color: .divider)
                    }
                    y += 11
                }
            case .group(let group):
                y += 8
                let ghRect = CGRect(x: rect.minX + 8, y: y, width: rect.width - 16, height: 28)
                if y + 28 >= listTop && y <= listBottom {
                    layer.drawIcon(group.collapsed ? "chevron.right" : "chevron.down",
                                   in: CGRect(x: ghRect.minX + 6, y: ghRect.midY - 6, width: 12, height: 12), color: .garnet)
                    if !collapsed {
                        layer.drawText(group.name, at: CGPoint(x: ghRect.minX + 24, y: ghRect.minY + 6),
                                       role: .semibold, size: 12, color: RGBA.white.opacity(0.85), maxWidth: ghRect.width - 52)
                    }
                    if group.collapsed {
                        layer.drawText("\(section.tabs.count)", at: CGPoint(x: ghRect.maxX - 18, y: ghRect.minY + 7),
                                       role: .regular, size: 11, color: .secondary)
                    }
                    layer.hitTargets.append(HitTarget(frame: ghRect, kind: .groupHeader(group.id), cursor: .pointingHand))
                    layer.a11yNodes.append(A11yNode(id: "group.\(group.id)", role: .button,
                                                    label: "\(group.name), \(section.tabs.count) tabs",
                                                    value: group.collapsed ? "collapsed" : "expanded", frame: ghRect))
                }
                y += 30
                if !group.collapsed {
                    let indent: CGFloat = collapsed ? 0 : 8
                    for tab in section.tabs {
                        if y + 34 >= listTop && y <= listBottom {
                            drawTabRow(into: layer, tab: tab, x: rect.minX + 8 + indent, y: y,
                                       width: rect.width - 16 - indent, collapsed: collapsed, hoveredID: hoveredID, browser: browser)
                        }
                        y += 34
                    }
                }
            case .loose:
                for tab in section.tabs {
                    if y + 34 >= listTop && y <= listBottom {
                        drawTabRow(into: layer, tab: tab, x: rect.minX + 8, y: y, width: rect.width - 16,
                                   collapsed: collapsed, hoveredID: hoveredID, browser: browser)
                    }
                    y += 34
                }
            }
        }
        let contentHeight = y - startY + 8

        // Mask top/bottom overflow of tab list cleanly before drawing header/footer chrome
        layer.fillRect(CGRect(x: rect.minX, y: listBottom, width: rect.width, height: footerH), color: .ink)

        // Footer buttons (+, Downloads with progress ring, Collapse Sidebar)
        let footY = listBottom + 7
        if collapsed {
            let cx = rect.midX - 15
            drawToolButton(into: layer, id: "cmd.tab.new", icon: "plus",
                           frame: CGRect(x: cx, y: footY, width: 30, height: 30), hoveredID: hoveredID, enabled: true)
            drawDownloadsButton(into: layer, browser: browser,
                                frame: CGRect(x: cx, y: footY + 34, width: 30, height: 30), hoveredID: hoveredID)
            drawToolButton(into: layer, id: "cmd.view.sidebar", icon: "sidebar.left",
                           frame: CGRect(x: cx, y: footY + 68, width: 30, height: 30), hoveredID: hoveredID, enabled: true)
        } else {
            drawToolButton(into: layer, id: "cmd.tab.new", icon: "plus",
                           frame: CGRect(x: rect.minX + 8, y: footY, width: 30, height: 30), hoveredID: hoveredID, enabled: true)
            drawDownloadsButton(into: layer, browser: browser,
                                frame: CGRect(x: rect.maxX - 72, y: footY, width: 30, height: 30), hoveredID: hoveredID)
            drawToolButton(into: layer, id: "cmd.view.sidebar", icon: "sidebar.left",
                           frame: CGRect(x: rect.maxX - 38, y: footY, width: 30, height: 30), hoveredID: hoveredID, enabled: true)
        }
        layer.hitTargets.append(HitTarget(frame: CGRect(x: rect.minX, y: listTop, width: rect.width, height: max(1, listBottom - listTop)),
                                          kind: .scrollArea(id: "sidebar")))
        return contentHeight
    }

    private static func drawTabRow(into layer: RetainedLayer, tab: Tab, x: CGFloat, y: CGFloat, width: CGFloat,
                                   collapsed: Bool, hoveredID: String?, browser: Browser) {
        let rowRect = CGRect(x: x, y: y, width: width, height: 32)
        let isFocused = tab.isFocused
        let rowKey = "tab.\(tab.id.uuidString)"
        let hovered = hoveredID == rowKey || hoveredID == "close.\(tab.id.uuidString)"
        let bg: RGBA = isFocused ? .raised : tab.isVisible ? .chrome : hovered ? RGBA.white.opacity(0.05) : .clear
        if bg.a > 0 { layer.fillRect(rowRect, color: bg, radius: 7) }
        if isFocused {
            layer.fillRect(CGRect(x: rowRect.minX + 1, y: rowRect.midY - 9, width: 2.5, height: 18), color: .garnet, radius: 1.25)
        }

        let iconRect = collapsed
            ? CGRect(x: rowRect.midX - 10, y: rowRect.midY - 10, width: 20, height: 20)
            : CGRect(x: rowRect.minX + 10, y: rowRect.midY - 10, width: 20, height: 20)
        if tab.web?.loading == true {
            layer.drawIcon("arrow.triangle.2.circlepath", in: iconRect.insetBy(dx: 2, dy: 2), color: .garnet)
        } else {
            drawInitial(into: layer, tab: tab, in: iconRect, dimmed: tab.isResting)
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
                layer.hitTargets.append(HitTarget(frame: closeRect, kind: .closeTab(tab.id), cursor: .pointingHand))
                layer.a11yNodes.append(A11yNode(id: "close.\(tab.id)", role: .button, label: "Close \(tab.title)", frame: closeRect) {
                    browser.close(tab)
                })
            }
        }
        layer.hitTargets.append(HitTarget(frame: rowRect, kind: .tab(tab.id), cursor: .pointingHand))
        layer.a11yNodes.append(A11yNode(id: rowKey, role: .button, label: tab.title,
                                        value: tab.isResting ? "resting" : "", frame: rowRect, selected: isFocused) {
            browser.select(tab)
        })
    }

    private static func drawDownloadsButton(into layer: RetainedLayer, browser: Browser, frame: CGRect, hoveredID: String?) {
        let hovered = hoveredID == "cmd.view.downloads"
        if hovered { layer.fillRect(frame, color: RGBA.white.opacity(0.09), radius: 8) }
        if !browser.downloads.running.isEmpty {
            layer.fillRect(frame.insetBy(dx: 3, dy: 3), color: .clear, radius: 12, borderWidth: 2, borderColor: .garnet)
        }
        layer.drawIcon("arrow.down", in: frame.insetBy(dx: 7, dy: 7), color: RGBA.white.opacity(0.85))
        layer.hitTargets.append(HitTarget(frame: frame, kind: .button(id: "cmd.view.downloads"), cursor: .pointingHand))
        layer.a11yNodes.append(A11yNode(id: "cmd.view.downloads", role: .button, label: "Downloads", frame: frame) {
            Commands.run("view.downloads", in: browser)
        })
    }

    static func drawToolButton(into layer: RetainedLayer, id: String, icon: String, frame: CGRect,
                               hoveredID: String?, enabled: Bool, tint: RGBA = RGBA.white.opacity(0.88)) {
        if enabled && hoveredID == id {
            layer.fillRect(frame, color: RGBA.white.opacity(0.09), radius: 8)
        }
        let color = enabled ? tint : RGBA.white.opacity(0.30)
        layer.drawIcon(icon, in: frame.insetBy(dx: 7, dy: 7), color: color)
        if enabled {
            layer.hitTargets.append(HitTarget(frame: frame, kind: .button(id: id), cursor: .pointingHand))
        }
    }

    // MARK: Toolbar

    static func renderToolbar(into layer: RetainedLayer, rect: CGRect, browser: Browser,
                              addressField: MetalTextField, editingAddress: Bool, hoveredID: String?) {
        layer.fillRect(rect, color: .chrome)
        let tab = browser.selected
        let padL: CGFloat = browser.settings.sidebarCollapsed ? 34 : 10
        var x = rect.minX + padL
        let btnY = rect.midY - 15

        drawToolButton(into: layer, id: "cmd.go.back", icon: "arrow.left",
                       frame: CGRect(x: x, y: btnY, width: 30, height: 30), hoveredID: hoveredID, enabled: tab.canGoBack)
        x += 34
        drawToolButton(into: layer, id: "cmd.go.forward", icon: "arrow.right",
                       frame: CGRect(x: x, y: btnY, width: 30, height: 30), hoveredID: hoveredID, enabled: tab.canGoForward)
        x += 34
        let isLoading = tab.web?.loading == true
        drawToolButton(into: layer, id: isLoading ? "cmd.go.stop" : "cmd.go.reload",
                       icon: isLoading ? "xmark" : "arrow.clockwise",
                       frame: CGRect(x: x, y: btnY, width: 30, height: 30), hoveredID: hoveredID, enabled: true)
        x += 38

        // Right-side tools
        var rightX = rect.maxX - 10
        let menuRect = CGRect(x: rightX - 28, y: btnY, width: 28, height: 30)
        drawToolButton(into: layer, id: "toolbar.options", icon: "ellipsis", frame: menuRect, hoveredID: hoveredID, enabled: true)
        rightX -= 32

        let researchRect = CGRect(x: rightX - 30, y: btnY, width: 30, height: 30)
        drawToolButton(into: layer, id: "cmd.ai.research", icon: "sparkles", frame: researchRect, hoveredID: hoveredID, enabled: true)
        rightX -= 34

        let readerRect = CGRect(x: rightX - 30, y: btnY, width: 30, height: 30)
        drawToolButton(into: layer, id: "cmd.page.reader",
                       icon: tab.reader == nil ? "text.book.closed" : "text.book.closed.fill",
                       frame: readerRect, hoveredID: hoveredID, enabled: tab.web != nil,
                       tint: tab.reader == nil ? RGBA.white.opacity(0.88) : .garnet)
        rightX -= 34

        if browser.isPrivate {
            let badgeW: CGFloat = 78
            let badgeRect = CGRect(x: rightX - badgeW - 4, y: rect.midY - 13, width: badgeW, height: 26)
            layer.fillRect(badgeRect, color: .badgeBg, radius: 13)
            layer.drawIcon("eyeglasses", in: CGRect(x: badgeRect.minX + 8, y: badgeRect.midY - 6, width: 14, height: 12), color: .bone)
            layer.drawText("Private", at: CGPoint(x: badgeRect.minX + 26, y: badgeRect.minY + 5), role: .medium, size: 12, color: .bone)
            rightX -= badgeW + 10
        }

        // Address bar capsule
        let pillRect = CGRect(x: x + 4, y: rect.midY - 16, width: max(120, rightX - x - 12), height: 32)
        layer.fillRect(pillRect, color: .ink, radius: 16, borderWidth: 1,
                       borderColor: editingAddress ? .garnet : RGBA.white.opacity(0.13))

        let siteIcon: String
        let iconColor: RGBA
        if let url = tab.url {
            if url.isFileURL { siteIcon = "doc.text"; iconColor = .secondary }
            else if url.scheme == "http" { siteIcon = "lock.open"; iconColor = .garnet }
            else { siteIcon = "lock"; iconColor = .secondary }
        } else {
            siteIcon = "magnifyingglass"; iconColor = .secondary
        }
        layer.drawIcon(siteIcon, in: CGRect(x: pillRect.minX + 12, y: pillRect.midY - 7, width: 14, height: 14), color: iconColor)

        var textMaxX = pillRect.maxX - 12
        if tab.zoom != 100 && tab.url != nil {
            let zLabel = "\(tab.zoom)%"
            let zw = RetainedLayer.measureText(zLabel, role: .regular, size: 11).width + 8
            let zRect = CGRect(x: textMaxX - zw, y: pillRect.midY - 9, width: zw, height: 18)
            layer.drawText(zLabel, at: CGPoint(x: zRect.minX + 4, y: zRect.minY + 2), role: .regular, size: 11, color: .secondary)
            layer.hitTargets.append(HitTarget(frame: zRect, kind: .button(id: "cmd.view.actualSize"), cursor: .pointingHand))
            textMaxX -= zw + 6
        }

        let fieldRect = CGRect(x: pillRect.minX + 32, y: pillRect.minY + 2, width: max(40, textMaxX - (pillRect.minX + 32)), height: pillRect.height - 4)
        addressField.draw(into: layer, frame: fieldRect, focused: editingAddress)

        if let web = tab.web, web.loading {
            let progW = max(8, (pillRect.width - 28) * CGFloat(max(0.05, web.progress)))
            layer.fillRect(CGRect(x: pillRect.minX + 14, y: pillRect.maxY - 2, width: progW, height: 2), color: .garnet, radius: 1)
        }

        layer.hitTargets.append(HitTarget(frame: pillRect, kind: .textField(id: "address"), cursor: .iBeam))
        layer.a11yNodes.append(A11yNode(id: "toolbar.address", role: .textField, label: "Location",
                                        value: addressField.text, frame: pillRect))
    }

    // MARK: Bloodletter Document & Interactive Web Controls

    static func renderWebPage(into layer: RetainedLayer, page: WebPage, rect: CGRect, zoom: Int,
                              hoveredID: String?, activeControlField: MetalTextField?) {
        let scale = layer.scale
        var contentRect = rect

        // Subtle compatibility notice strip if scripts/media were skipped
        if let note = page.unsupportedNote {
            let barH: CGFloat = 24
            let barRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: barH)
            layer.fillRect(barRect, color: RGBA(hex: 0x181D22))
            layer.drawText(note, at: CGPoint(x: barRect.minX + 12, y: barRect.minY + 4),
                           role: .regular, size: 11, color: .secondary, maxWidth: barRect.width - 24)
            layer.fillRect(CGRect(x: barRect.minX, y: barRect.maxY - 1, width: barRect.width, height: 1), color: .divider)
            contentRect = CGRect(x: rect.minX, y: rect.minY + barH, width: rect.width, height: max(1, rect.height - barH))
        }

        page.viewportHeight = Double(contentRect.height)

        if let err = page.failure?.message {
            renderFailure(into: layer, rect: contentRect, title: page.url.host ?? page.url.absoluteString,
                          error: err, isLocal: false, hoveredID: hoveredID)
            return
        }

        if let scene = page.scene {
            let originPx = CGPoint(x: contentRect.minX * scale, y: contentRect.minY * scale)
            let scrollYPx = Int((page.scrollY * Double(scale)).rounded())
            scene.populate(layer: layer, session: page.id, originPx: originPx, scrollYPx: scrollYPx,
                           viewportHeightPx: Int((contentRect.height * scale).rounded()),
                           pictures: page.pictureTextures)

            // Passage reveal & find-in-page highlights
            if let hlBlock = page.passageHighlight,
               let b = page.layout?.blocks.first(where: { $0.id == hlBlock }) {
                let y = contentRect.minY + CGFloat(b.y - page.scrollY)
                layer.fillRect(CGRect(x: contentRect.minX + 16, y: y - 2, width: contentRect.width - 32, height: CGFloat(b.height) + 4),
                               color: RGBA(hex: 0xFFC9CF, alpha: 0.45), radius: 4)
            }
            if !page.findMatches.isEmpty {
                for (mi, m) in page.findMatches.enumerated() {
                    guard let piece = page.pieces.first(where: { $0.block == m.block && NSLocationInRange(m.range.location, $0.range) }) else { continue }
                    let localStart = max(0, m.range.location - piece.range.location)
                    let localEnd = min(piece.carets.count - 1, localStart + m.range.length)
                    guard piece.carets.indices.contains(localStart), piece.carets.indices.contains(localEnd) else { continue }
                    let x0 = contentRect.minX + piece.frame.minX + CGFloat(piece.carets[localStart])
                    let x1 = contentRect.minX + piece.frame.minX + CGFloat(piece.carets[localEnd])
                    let y = contentRect.minY + piece.frame.minY - CGFloat(page.scrollY)
                    guard y + piece.frame.height >= contentRect.minY && y <= contentRect.maxY else { continue }
                    let col = mi == page.findIndex ? RGBA.garnet.opacity(0.65) : RGBA(hex: 0xFFD9A0, alpha: 0.55)
                    layer.fillRect(CGRect(x: x0, y: y, width: max(4, x1 - x0), height: piece.frame.height), color: col, radius: 2)
                }
            }

            // Link hit targets + accessibility nodes from exact Bloodletter geometry
            for piece in page.pieces {
                let fy = contentRect.minY + piece.frame.minY - CGFloat(page.scrollY)
                let frame = CGRect(x: contentRect.minX + piece.frame.minX, y: fy, width: piece.frame.width, height: piece.frame.height)
                guard frame.maxY >= contentRect.minY && frame.minY <= contentRect.maxY else { continue }
                if let href = piece.link, let u = URL(string: href) {
                    layer.hitTargets.append(HitTarget(frame: frame, kind: .documentLink(u, pane: page.id), cursor: .pointingHand))
                }
            }

            // Interactive form controls panel rendered at the bottom of the document if the page has form inputs/buttons
            if let controls = page.extracted?.controls.filter({ $0.visible && ($0.isField || $0.tag == "button" || ($0.tag == "input" && $0.type == "submit")) }),
               !controls.isEmpty {
                var cy = contentRect.minY + CGFloat((page.layout?.height ?? 60) - page.scrollY) + 8
                let cx = contentRect.minX + 24
                let cw = min(460, contentRect.width - 48)
                for ctrl in controls {
                    let rowH: CGFloat = ctrl.tag == "textarea" ? 72 : 34
                    if cy + rowH >= contentRect.minY && cy <= contentRect.maxY {
                        if !ctrl.label.isEmpty && ctrl.isField {
                            layer.drawText(ctrl.label, at: CGPoint(x: cx, y: cy - 16), role: .medium, size: 12, color: RGBA(hex: 0x24292E))
                        }
                        let box = CGRect(x: cx, y: cy, width: ctrl.isField ? cw : min(200, cw), height: rowH)
                        if ctrl.isTextField {
                            let isFocused = page.focusedControlID == ctrl.id
                            layer.fillRect(box, color: RGBA(hex: 0xF6F8FA), radius: 6, borderWidth: isFocused ? 1.5 : 1,
                                           borderColor: isFocused ? .garnet : RGBA(hex: 0xD0D7DE))
                            if isFocused, let field = activeControlField {
                                field.textColor = RGBA(hex: 0x111519)
                                field.draw(into: layer, frame: box.insetBy(dx: 8, dy: 4), focused: true)
                            } else {
                                let v = page.controlValues[ctrl.id] ?? ctrl.value
                                let shown = ctrl.type == "password" ? String(repeating: "•", count: v.count) : (v.isEmpty ? ctrl.placeholder : v)
                                layer.drawText(shown, at: CGPoint(x: box.minX + 8, y: box.minY + 8), role: .regular, size: 13,
                                               color: v.isEmpty ? RGBA(hex: 0x6B7280) : RGBA(hex: 0x111519), maxWidth: box.width - 16)
                            }
                            layer.hitTargets.append(HitTarget(frame: box, kind: .documentControl(id: ctrl.id, pane: page.id), cursor: .iBeam))
                        } else if ctrl.tag == "select" {
                            layer.fillRect(box, color: RGBA(hex: 0xF6F8FA), radius: 6, borderWidth: 1, borderColor: RGBA(hex: 0xD0D7DE))
                            let idx = page.controlSelectedIndex[ctrl.id] ?? 0
                            let txt = ctrl.options.indices.contains(idx) ? ctrl.options[idx].text : ""
                            layer.drawText(txt, at: CGPoint(x: box.minX + 10, y: box.minY + 9), role: .regular, size: 13, color: RGBA(hex: 0x111519), maxWidth: box.width - 30)
                            layer.drawIcon("chevron.up.chevron.down", in: CGRect(x: box.maxX - 20, y: box.midY - 6, width: 12, height: 12), color: RGBA(hex: 0x586069))
                            layer.hitTargets.append(HitTarget(frame: box, kind: .documentControl(id: ctrl.id, pane: page.id), cursor: .pointingHand))
                        } else if ctrl.type == "checkbox" || ctrl.type == "radio" {
                            let chk = page.controlChecked[ctrl.id] ?? ctrl.checked
                            let cb = CGRect(x: cx, y: cy + 7, width: 18, height: 18)
                            layer.fillRect(cb, color: chk ? .garnet : RGBA(hex: 0xF6F8FA), radius: ctrl.type == "radio" ? 9 : 4,
                                           borderWidth: 1, borderColor: chk ? .garnet : RGBA(hex: 0x8B949E))
                            if chk { layer.drawIcon("checkmark", in: cb.insetBy(dx: 3, dy: 3), color: .white) }
                            layer.hitTargets.append(HitTarget(frame: box, kind: .documentControl(id: ctrl.id, pane: page.id), cursor: .pointingHand))
                        } else {
                            layer.fillRect(box, color: .garnet, radius: 7)
                            layer.drawText(ctrl.label.isEmpty ? "Submit" : ctrl.label,
                                           at: CGPoint(x: box.midX, y: box.minY + 9), role: .medium, size: 13, color: .white, centered: true)
                            layer.hitTargets.append(HitTarget(frame: box, kind: .documentControl(id: ctrl.id, pane: page.id), cursor: .pointingHand))
                        }
                    }
                    cy += rowH + (ctrl.isField ? 28 : 14)
                }
            }

            // Document accessibility headings & blocks
            if let blocks = page.layout?.blocks, let doc = page.extracted?.full_document {
                let byID = Dictionary(uniqueKeysWithValues: doc.blocksInOrder.map { ($0.id, $0) })
                for b in blocks {
                    let fy = contentRect.minY + CGFloat(b.y - page.scrollY)
                    guard fy + CGFloat(b.height) >= contentRect.minY && fy <= contentRect.maxY else { continue }
                    let txt = b.id == "title" ? doc.title : (byID[b.id]?.ownText ?? "")
                    guard !txt.isEmpty else { continue }
                    let isHead = b.id == "title" || byID[b.id]?.kind == .heading
                    layer.a11yNodes.append(A11yNode(
                        id: "doc.\(b.id)", role: .staticText,
                        subrole: isHead ? NSAccessibility.Subrole(rawValue: "AXHeading") : nil,
                        label: txt, value: txt,
                        frame: CGRect(x: contentRect.minX, y: fy, width: contentRect.width, height: CGFloat(b.height))
                    ))
                }
            }

            // Vertical scrollbar thumb
            if let docH = page.layout?.height, docH > Double(contentRect.height) + 1 {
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

    static func renderReader(into layer: RetainedLayer, reader: ReaderPage, rect: CGRect, hoveredID: String?,
                             leave: @escaping @MainActor () -> Void) {
        let barRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 30)
        let bodyRect = CGRect(x: rect.minX, y: barRect.maxY, width: rect.width, height: max(1, rect.height - 30))

        switch reader.surface {
        case .preparing:
            layer.fillRect(bodyRect, color: .nightPaper)
            layer.drawText("Preparing reader…", at: CGPoint(x: bodyRect.midX, y: bodyRect.midY - 8),
                           role: .regular, size: 14, color: .secondary, centered: true)
        case .failed(let reason):
            layer.fillRect(bodyRect, color: .nightPaper)
            renderFailure(into: layer, rect: bodyRect, title: reader.document.title, error: reason, isLocal: false, hoveredID: hoveredID)
        case .bloodletter(_, let scene):
            let scale = layer.scale
            scene.populate(layer: layer, session: reader.id,
                           originPx: CGPoint(x: bodyRect.minX * scale, y: bodyRect.minY * scale),
                           scrollYPx: Int((reader.scrollY * Double(scale)).rounded()),
                           viewportHeightPx: Int((bodyRect.height * scale).rounded()),
                           pictures: reader.pictureTextures)
            // Find highlights
            for (mi, m) in reader.matches.enumerated() {
                guard let piece = reader.pieces.first(where: { $0.block == m.block && NSLocationInRange(m.range.location, $0.range) }) else { continue }
                let s0 = max(0, m.range.location - piece.range.location)
                let s1 = min(piece.carets.count - 1, s0 + m.range.length)
                guard piece.carets.indices.contains(s0), piece.carets.indices.contains(s1) else { continue }
                let x0 = bodyRect.minX + piece.frame.minX + CGFloat(piece.carets[s0])
                let x1 = bodyRect.minX + piece.frame.minX + CGFloat(piece.carets[s1])
                let y = bodyRect.minY + piece.frame.minY - CGFloat(reader.scrollY)
                guard y + piece.frame.height >= bodyRect.minY && y <= bodyRect.maxY else { continue }
                let col = mi == reader.match ? RGBA.garnet.opacity(0.70) : RGBA.garnet.opacity(0.32)
                layer.fillRect(CGRect(x: x0, y: y, width: max(4, x1 - x0), height: piece.frame.height), color: col, radius: 2)
            }
            for piece in reader.pieces {
                guard let href = piece.link, let u = URL(string: href) else { continue }
                let fy = bodyRect.minY + piece.frame.minY - CGFloat(reader.scrollY)
                let f = CGRect(x: bodyRect.minX + piece.frame.minX, y: fy, width: piece.frame.width, height: piece.frame.height)
                if f.maxY >= bodyRect.minY && f.minY <= bodyRect.maxY {
                    layer.hitTargets.append(HitTarget(frame: f, kind: .documentLink(u, pane: reader.id), cursor: .pointingHand))
                }
            }
        }

        // Draw opaque Reader top bar (30 pt) on top so scrolled content clips cleanly underneath.
        layer.fillRect(barRect, color: .chrome)
        layer.fillRect(CGRect(x: barRect.minX, y: barRect.maxY - 1, width: barRect.width, height: 1), color: .divider)
        layer.drawIcon("text.book.closed", in: CGRect(x: barRect.minX + 14, y: barRect.midY - 7, width: 14, height: 14), color: .garnet)

        var parts: [String] = []
        if case .saved(let date) = reader.origin { parts.append("Saved \(date.formatted(date: .abbreviated, time: .shortened))") }
        else { parts.append("Reader") }
        let left = reader.document.omitted.filter { $0.count > 0 }.map { "\($0.count) \($0.kind)" }
        let missing = reader.document.blocksInOrder.filter { $0.kind == .figure }.count - reader.pictures.count
        let all = left + (missing > 0 ? ["\(missing) picture\(missing == 1 ? "" : "s")"] : [])
        if !all.isEmpty { parts.append("Not shown: " + all.joined(separator: ", ")) }
        let note = parts.joined(separator: "  ·  ")
        layer.drawText(note, at: CGPoint(x: barRect.minX + 36, y: barRect.minY + 8),
                       role: .regular, size: 12, color: .secondary, maxWidth: barRect.width - 160)

        let leaveLabel = reader.origin == .live ? "Show Original" : "Open Live Page"
        let lw = RetainedLayer.measureText(leaveLabel, role: .medium, size: 12).width
        let leaveRect = CGRect(x: barRect.maxX - lw - 20, y: barRect.minY + 3, width: lw + 12, height: 24)
        layer.drawText(leaveLabel, at: CGPoint(x: leaveRect.minX + 6, y: leaveRect.minY + 5), role: .medium, size: 12, color: .bone)
        layer.hitTargets.append(HitTarget(frame: leaveRect, kind: .button(id: "reader.leave"), cursor: .pointingHand))
        layer.a11yNodes.append(A11yNode(id: "reader.leave", role: .button, label: leaveLabel, frame: leaveRect, onPress: leave))
    }

    static func renderLocalFrame(into layer: RetainedLayer, frame: Frame, rect: CGRect, scrollY: Double, zoom: Int) {
        let scale = layer.scale
        let z = CGFloat(zoom) / 100.0 * scale
        frame.scene.populate(layer: layer, session: frame.id,
                             originPx: CGPoint(x: rect.minX * scale, y: rect.minY * scale),
                             scrollYPx: Int((scrollY * Double(scale)).rounded()),
                             viewportHeightPx: Int((rect.height * scale).rounded()),
                             pictures: [:], zoom: z)
    }

    static func renderFailure(into layer: RetainedLayer, rect: CGRect, title: String, error: String,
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

    static func renderFindBar(into layer: RetainedLayer, paneRect: CGRect, browser: Browser, tab: Tab,
                              findField: MetalTextField, focused: Bool, hoveredID: String?) {
        let w: CGFloat = 330, h: CGFloat = 40
        let topOffset: CGFloat = tab.reader == nil ? 12 : 42
        let bar = CGRect(x: paneRect.maxX - w - 12, y: paneRect.minY + topOffset, width: w, height: h)
        layer.shadow(bar, color: RGBA.black.opacity(0.5), radius: 10, blur: 12, offsetY: 5)
        layer.fillRect(bar, color: .ink, radius: 10, borderWidth: 1, borderColor: focused ? .garnet : RGBA.white.opacity(0.18))

        let fieldRect = CGRect(x: bar.minX + 12, y: bar.minY + 6, width: 156, height: 28)
        findField.draw(into: layer, frame: fieldRect, focused: focused)
        layer.hitTargets.append(HitTarget(frame: fieldRect, kind: .textField(id: "find"), cursor: .iBeam))

        let status: String
        if let reader = tab.reader {
            status = browser.findText.isEmpty ? "" : reader.matches.isEmpty ? "Not found" : "\(reader.match + 1) of \(reader.matches.count)"
        } else if let res = tab.web?.finder, !browser.findText.isEmpty {
            if let c = res.count { status = c == 0 ? "Not found" : "\(res.current) of \(c)" + (res.capped ? "+" : "") }
            else { status = res.found ? "Found" : "Not found" }
        } else { status = "" }
        layer.drawText(status, at: CGPoint(x: bar.minX + 174, y: bar.minY + 12), role: .regular, size: 12,
                       color: status == "Not found" ? .garnet : .secondary, maxWidth: 66)

        drawToolButton(into: layer, id: "find.prev", icon: "chevron.up",
                       frame: CGRect(x: bar.maxX - 88, y: bar.minY + 5, width: 26, height: 30), hoveredID: hoveredID, enabled: !browser.findText.isEmpty)
        drawToolButton(into: layer, id: "find.next", icon: "chevron.down",
                       frame: CGRect(x: bar.maxX - 60, y: bar.minY + 5, width: 26, height: 30), hoveredID: hoveredID, enabled: !browser.findText.isEmpty)
        drawToolButton(into: layer, id: "find.close", icon: "xmark",
                       frame: CGRect(x: bar.maxX - 32, y: bar.minY + 5, width: 26, height: 30), hoveredID: hoveredID, enabled: true)
    }

    static func renderPromptCard(into layer: RetainedLayer, paneRect: CGRect, prompt: PagePrompt,
                                 userField: MetalTextField, passField: MetalTextField, activeFieldID: String?, hoveredID: String?) {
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
            userField.draw(into: layer, frame: uRect.insetBy(dx: 8, dy: 4), focused: activeFieldID == "prompt.user")
            layer.hitTargets.append(HitTarget(frame: uRect, kind: .textField(id: "prompt.user"), cursor: .iBeam))
            y += 38
            let pRect = CGRect(x: card.minX + 18, y: y, width: w - 36, height: 30)
            layer.fillRect(pRect, color: .chrome, radius: 6, borderWidth: 1, borderColor: activeFieldID == "prompt.pass" ? .garnet : .borderSubtle)
            passField.draw(into: layer, frame: pRect.insetBy(dx: 8, dy: 4), focused: activeFieldID == "prompt.pass")
            layer.hitTargets.append(HitTarget(frame: pRect, kind: .textField(id: "prompt.pass"), cursor: .iBeam))
            y += 38
        } else if hasFields {
            let tRect = CGRect(x: card.minX + 18, y: y, width: w - 36, height: 30)
            layer.fillRect(tRect, color: .chrome, radius: 6, borderWidth: 1, borderColor: activeFieldID == "prompt.user" ? .garnet : .borderSubtle)
            userField.draw(into: layer, frame: tRect.insetBy(dx: 8, dy: 4), focused: activeFieldID == "prompt.user")
            layer.hitTargets.append(HitTarget(frame: tRect, kind: .textField(id: "prompt.user"), cursor: .iBeam))
            y += 38
        }

        let acceptRect = CGRect(x: card.maxX - 98, y: card.maxY - 42, width: 80, height: 28)
        layer.fillRect(acceptRect, color: .garnet, radius: 7)
        layer.drawText(isSignIn ? "Sign In" : "OK", at: CGPoint(x: acceptRect.midX, y: acceptRect.minY + 6),
                       role: .medium, size: 13, color: .white, centered: true)
        layer.hitTargets.append(HitTarget(frame: acceptRect, kind: .button(id: "prompt.accept"), cursor: .pointingHand))

        let cancelRect = CGRect(x: acceptRect.minX - 88, y: card.maxY - 42, width: 80, height: 28)
        layer.fillRect(cancelRect, color: .raised, radius: 7, borderWidth: 1, borderColor: .borderSubtle)
        layer.drawText("Cancel", at: CGPoint(x: cancelRect.midX, y: cancelRect.minY + 6),
                       role: .medium, size: 13, color: .bone, centered: true)
        layer.hitTargets.append(HitTarget(frame: cancelRect, kind: .button(id: "prompt.cancel"), cursor: .pointingHand))
    }

    // MARK: Automation Drawer

    static func renderAutomationDrawer(into layer: RetainedLayer, rect: CGRect, session: AutomationSession, hoveredID: String?) {
        layer.fillRect(rect, color: .chrome)
        layer.fillRect(CGRect(x: rect.minX, y: rect.minY, width: 1, height: rect.height), color: .ink)
        layer.drawText("Automation", at: CGPoint(x: rect.minX + 16, y: rect.minY + 14), role: .semibold, size: 15, color: .white)
        layer.fillRect(CGRect(x: rect.minX, y: rect.minY + 44, width: rect.width, height: 1), color: .divider)

        var y = rect.minY + 60
        let x = rect.minX + 18
        let w = rect.width - 36
        switch session.phase {
        case .editing:
            layer.drawText("Sites: \(session.sites.isEmpty ? "(none)" : session.sites)", at: CGPoint(x: x, y: y), role: .regular, size: 13, color: .secondary, maxWidth: w)
            y += 24
            layer.drawText("Plan: \(session.title.isEmpty ? "Untitled" : session.title) (\(session.steps.count) steps)", at: CGPoint(x: x, y: y), role: .medium, size: 13, color: .white, maxWidth: w)
            y += 28
            for (i, s) in session.steps.prefix(12).enumerated() {
                layer.drawText("\(i + 1). \(s.kind.rawValue) \(s.first)", at: CGPoint(x: x + 8, y: y), role: .regular, size: 12, color: .bone, maxWidth: w - 16)
                y += 20
            }
        case .preparing:
            layer.drawText("Preparing plan…", at: CGPoint(x: x, y: y), role: .regular, size: 13, color: .secondary)
        case .review(let rev), .sending(let rev):
            layer.drawText("Review request (\(rev.body.count) bytes)", at: CGPoint(x: x, y: y), role: .semibold, size: 14, color: .white)
        case .plan(let plan):
            layer.drawText(plan.title, at: CGPoint(x: x, y: y), role: .semibold, size: 14, color: .white, maxWidth: w)
            y += 24
            for (i, s) in plan.steps.enumerated() {
                layer.drawText("\(i + 1). \(s.description)", at: CGPoint(x: x, y: y), role: .regular, size: 12, color: .bone, maxWidth: w)
                y += 20
            }
            let runBtn = CGRect(x: x, y: y + 12, width: 120, height: 30)
            layer.fillRect(runBtn, color: .garnet, radius: 7)
            layer.drawText("Run This Plan", at: CGPoint(x: runBtn.midX, y: runBtn.minY + 7), role: .medium, size: 13, color: .white, centered: true)
            layer.hitTargets.append(HitTarget(frame: runBtn, kind: .button(id: "auto.approve"), cursor: .pointingHand))
        case .run(let run):
            layer.drawText(run.plan.title, at: CGPoint(x: x, y: y), role: .semibold, size: 14, color: .white, maxWidth: w)
            y += 26
            for (i, step) in run.plan.steps.enumerated() {
                let st = run.states[i]
                let badge: String = switch st {
                case .waiting: "○"
                case .running: "…"
                case .needsApproval: "!"
                case .done: "✓"
                case .failed: "✕"
                case .skipped: "–"
                }
                let col: RGBA = switch st { case .needsApproval, .failed: .garnet; default: .bone }
                layer.drawText("\(badge) \(step.description)", at: CGPoint(x: x, y: y), role: .regular, size: 13, color: col, maxWidth: w)
                y += 22
                if let approval = run.approval, approval.step == i {
                    layer.fillRect(CGRect(x: x + 6, y: y, width: 2, height: CGFloat(56 + approval.facts.count * 18)), color: .garnet)
                    layer.drawText(approval.reason, at: CGPoint(x: x + 16, y: y), role: .semibold, size: 13, color: .white, maxWidth: w - 20)
                    y += 20
                    for fact in approval.facts.prefix(8) {
                        layer.drawText("\(fact.name): \(fact.value)", at: CGPoint(x: x + 16, y: y), role: .regular, size: 12, color: .secondary, maxWidth: w - 20)
                        y += 18
                    }
                    let denyBtn = CGRect(x: x + 16, y: y + 6, width: 100, height: 28)
                    let allowBtn = CGRect(x: x + 124, y: y + 6, width: 120, height: 28)
                    layer.fillRect(denyBtn, color: .raised, radius: 6, borderWidth: 1, borderColor: .borderSubtle)
                    layer.drawText("Don’t Allow", at: CGPoint(x: denyBtn.midX, y: denyBtn.minY + 6), role: .medium, size: 12, color: .bone, centered: true)
                    layer.fillRect(allowBtn, color: .garnet, radius: 6)
                    layer.drawText("Allow This Step", at: CGPoint(x: allowBtn.midX, y: allowBtn.minY + 6), role: .medium, size: 12, color: .white, centered: true)
                    layer.hitTargets.append(HitTarget(frame: denyBtn, kind: .button(id: "auto.deny"), cursor: .pointingHand))
                    layer.hitTargets.append(HitTarget(frame: allowBtn, kind: .button(id: "auto.allow"), cursor: .pointingHand))
                    y += 44
                }
            }
            if let outcome = run.outcome {
                layer.drawText("Outcome: \(outcome)", at: CGPoint(x: x, y: y + 10), role: .medium, size: 13, color: .secondary)
            }
        }
        if let err = session.failure {
            layer.drawText(err, at: CGPoint(x: x, y: rect.maxY - 40), role: .regular, size: 12, color: .garnet, maxWidth: w)
        }
    }

    // MARK: Notice Capsule

    static func renderNotice(into layer: RetainedLayer, size: CGSize, text: String) {
        let w = RetainedLayer.measureText(text, role: .medium, size: 13).width + 36
        let rect = CGRect(x: (size.width - w) * 0.5, y: size.height - 60, width: w, height: 36)
        layer.fillRect(rect, color: .ink, radius: 18, borderWidth: 1, borderColor: RGBA.white.opacity(0.18))
        layer.drawText(text, at: CGPoint(x: rect.midX, y: rect.minY + 10), role: .medium, size: 13, color: .white, centered: true)
    }
}
