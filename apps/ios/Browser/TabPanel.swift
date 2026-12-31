import IchorCore
import IchorReader
import UIKit

extension BrowserPanel {
    func tabRows() -> [Row] {
        var result: [Row] = []
        let filter = Fuzzy(query)
        for section in browser.workspace.sections {
            let tabs = filter.isEmpty ? section.tabs : section.tabs.filter {
                filter.score(.init($0.title + " " + ($0.publicAddress?.absoluteString ?? $0.sourceLabel ?? ""))) != nil
            }
            if tabs.isEmpty && !filter.isEmpty { continue }
            switch section.kind {
            case .pinned:
                if tabs.isEmpty { continue }
                result.append(Row("tabs.pinned", "Pinned", icon: "pin", header: true))
            case .group(let group):
                if !filter.isEmpty {
                    result.append(Row("tabs.group.\(group.id)", group.name, detail: String(tabs.count), header: true))
                    break
                }
                let closed = group.collapsed
                var header = Row("tabs.group.\(group.id)", group.name, icon: closed ? "chevron.right" : "chevron.down",
                                 detail: String(tabs.count), header: true,
                                 label: "\(group.name), \(closed ? "collapsed" : "expanded")") { [weak self] in
                    self?.browser.update(group.id) { $0.collapsed.toggle() }
                    self?.reload()
                }
                header.menu = { [weak self] in
                    UIMenu(children: [
                        UIAction(title: "Rename group", image: UIImage(systemName: "pencil")) { [weak self] _ in
                            self?.ask("Rename group", value: group.name, accept: "Rename") { [weak self] name in
                                self?.browser.update(group.id) { $0.name = name }
                                self?.reload()
                            }
                        },
                        UIAction(title: "Ungroup tabs", image: UIImage(systemName: "folder.badge.minus")) { [weak self] _ in
                            self?.browser.ungroup(group.id)
                            self?.reload()
                        }
                    ])
                }
                result.append(header)
                if closed { continue }
            case .loose:
                if !result.isEmpty && !tabs.isEmpty {
                    result.append(Row("tabs.loose", "Tabs", detail: String(tabs.count), header: true))
                }
            }
            for tab in tabs {
                let saved = tab.url?.snapshotID != nil
                let detail = tab.isPassage ? (saved ? "Saved passage" : "Passage") : saved ? "Saved" : nil
                var row = Row("tab.\(tab.id)", tab.title, site: tab.publicAddress ?? tab.url,
                              detail: detail, selected: tab === browser.selected,
                              resting: tab.isResting, tab: tab.id, label: tabLabel(tab)) { [weak self] in
                    guard let self else { return }
                    browser.select(tab)
                    finish()
                }
                row.menu = { [weak self] in self?.tabMenu(tab) ?? UIMenu() }
                row.deleteTitle = "Close"
                row.remove = { [weak self] in self?.closeTab(tab) }
                result.append(row)
            }
        }
        if result.isEmpty { result.append(Row("tabs.empty", "No matching tabs", icon: "magnifyingglass")) }
        return result
    }

    private func tabLabel(_ tab: Tab) -> String {
        [tab.title, tab.isPassage ? "Recall passage" : nil, tab.sourceLabel,
         tab.pinned ? "Pinned" : nil, tab.isResting ? "Resting" : nil,
         tab.keptAwake ? "Kept awake" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private func closeTab(_ tab: Tab) {
        browser.closeTab(tab)
        // Closing the last private tab dismisses the whole sheet.
        if !isBeingDismissed { reload() }
    }

    private func tabMenu(_ tab: Tab) -> UIMenu {
        var actions: [UIMenuElement] = [
            UIAction(title: tab.pinned ? "Unpin tab" : "Pin tab", image: UIImage(systemName: tab.pinned ? "pin.slash" : "pin")) { [weak self] _ in
                self?.browser.togglePin(tab)
                self?.reload()
            },
            UIAction(title: "New group", image: UIImage(systemName: "folder.badge.plus")) { [weak self] _ in
                self?.ask("New tab group") { [weak self] name in
                    guard let self, browser.workspace[tab.id] === tab else { return }
                    browser.workspace.group([tab], named: name)
                    browser.saveLater()
                    browser.notifyChange()
                    reload()
                }
            }
        ]
        var groups: [UIAction] = browser.workspace.groups.compactMap { group in
            guard group.id != tab.group else { return nil }
            return UIAction(title: group.name) { [weak self] _ in
                self?.browser.move(tab, to: .group(group.id))
                self?.browser.update(group.id) { $0.collapsed = false }
                self?.reload()
            }
        }
        if tab.group != nil {
            groups.append(UIAction(title: "Remove from group") { [weak self] _ in
                self?.browser.move(tab, to: .loose)
                self?.reload()
            })
        }
        if !groups.isEmpty { actions.append(UIMenu(title: "Move to group", image: UIImage(systemName: "folder"), children: groups)) }
        actions.append(UIAction(title: "Keep awake", image: UIImage(systemName: "moon"), state: tab.keptAwake ? .on : .off) { [weak self] _ in
            tab.keptAwake.toggle()
            self?.browser.saveLater()
            self?.reload()
        })
        if let url = tab.publicAddress {
            actions.append(UIAction(title: "Copy address", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                guard self?.browser.workspace[tab.id] === tab, tab.publicAddress == url else { return }
                UIPasteboard.general.url = url
            })
        }
        actions.append(UIAction(title: "Close tab", image: UIImage(systemName: "xmark"), attributes: .destructive) { [weak self] _ in
            self?.closeTab(tab)
        })
        return UIMenu(title: tab.title, children: actions)
    }

    func move(_ row: Row, nextTo target: Row, after: Bool) {
        let tabs = browser.tabs
        guard let source = row.tab, let tab = browser.workspace[source], let id = target.tab,
              let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let other = tabs[index]
        let destination: Workspace.Destination = other.pinned ? .pinned : other.group.map(Workspace.Destination.group) ?? .loose
        let before = after ? tabs.dropFirst(index + 1).first : other
        browser.move(tab, to: destination, before: before)
        Task { [weak self] in self?.reload() }
    }

    func closedRows(_ items: [ClosedTab]) -> [Row] {
        let context = browser.workspace.context
        guard !items.isEmpty else { return [Row("closed.empty", "No recently closed tabs", icon: "clock")] }
        return items.map { item in
            Row("closed.tab", item.tab.title, subtitle: item.closed.formatted(.relative(presentation: .named)), site: item.tab.url) { [weak self] in
                guard let self else { return }
                Task { [browser] in
                    guard browser === self.browser, browser.workspace.context === context,
                          browser.home(ofClosed: item) === context else { return }
                    await browser.reopenClosed(item)
                    if browser === self.browser, browser.workspace.context === context { finish() }
                }
            }
        }
    }
}

extension BrowserPanel {
    func workspaceRows() -> [Row] {
        var rows: [Row] = []
        for profile in browser.profiles {
            let spaces = browser.workspaces.filter { $0.context.profile.id == profile.id }
            if browser.profiles.count > 1 && !spaces.isEmpty {
                rows.append(Row("workspace.profile", profile.name, header: true))
            }
            for space in spaces {
                var row = Row("workspace.\(space.id)", space.name, icon: "square.stack", detail: String(space.tabs.count),
                              selected: space === browser.workspace) { [weak self] in
                    guard let self else { return }
                    browser.open(space)
                    reset()
                }
                row.menu = { [weak self] in
                    UIMenu(children: [UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { [weak self] _ in
                        self?.ask("Rename workspace", value: space.name, accept: "Rename") { [weak self] name in
                            self?.browser.rename(space, to: name)
                            self?.reload()
                        }
                    }])
                }
                if browser.workspaces.count > 1 {
                    row.remove = { [weak self] in
                        self?.confirm("Delete \(space.name) and its tabs?", action: "Delete") { [weak self] in
                            self?.browser.delete(space)
                            self?.reload()
                        }
                    }
                }
                rows.append(row)
            }
        }
        rows.append(Row("workspace.new", "New workspace", icon: "plus", accent: true) { [weak self] in
            self?.ask("New workspace") { [weak self] name in
                self?.browser.newWorkspace(named: name)
                self?.reset()
            }
        })
        if !browser.isPrivate {
            rows.append(Row("workspace.profiles", "Profiles", icon: "person.crop.circle", disclosure: true) { [weak self] in
                self?.push(.profiles)
            })
        }
        return rows
    }

    func profileRows() -> [Row] {
        var rows: [Row] = browser.profiles.map { profile in
            var row = Row("profile.\(profile.id)", profile.name, icon: "person.crop.circle",
                          selected: profile.id == browser.workspace.context.profile.id) { [weak self] in
                guard let self else { return }
                if let space = browser.workspaces.first(where: { $0.context.profile.id == profile.id }) {
                    browser.open(space)
                } else { browser.newWorkspace(named: profile.name, profile: profile) }
                reset()
            }
            row.menu = { [weak self] in
                UIMenu(children: [UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { [weak self] _ in
                    self?.ask("Rename profile", value: profile.name, accept: "Rename") { [weak self] name in
                        self?.browser.rename(profile, to: name)
                        self?.reload()
                    }
                }])
            }
            if browser.profiles.count > 1 {
                row.remove = { [weak self] in
                    self?.confirm("Delete \(profile.name)?", action: "Delete", detail: "This removes its workspaces, website data, Recall history and saved pages.") { [weak self] in
                        guard let self else { return }
                        Task {
                            await browser.delete(profile)
                            reload()
                        }
                    }
                }
            }
            return row
        }
        rows.append(Row("profile.new", "New profile", subtitle: "Separate website data and Recall", icon: "plus", accent: true) { [weak self] in
            self?.ask("New profile") { [weak self] name in
                guard let self else { return }
                Task {
                    let profile = await browser.newProfile(named: name)
                    browser.newWorkspace(named: name, profile: profile)
                    reset()
                }
            }
        })
        return rows
    }
}
