import IchorCore
import IchorReader
import UIKit

extension BrowserPanel {
    private func option(_ id: String, _ title: String, _ icon: String, _ enabled: Bool,
                        subtitle: String? = nil, set: @escaping (BrowserPanel) -> Void) -> Row {
        Row(id, title, subtitle: subtitle, icon: icon, detail: enabled ? "On" : "Off") { [weak self] in
            if let self { set(self) }
        }
    }

    func settingsRows() -> [Row] {
        let settings = browser.settings
        var rows = [
            link("settings.engine", "Web search", "magnifyingglass", to: .engine, detail: settings.searchEngine.title),
            option("settings.motion", "Animate Etching", "moon.stars", settings.animatesStartPage,
                   subtitle: "Respects motion and power settings") {
                $0.browser.settings.animatesStartPage.toggle()
                $0.reload()
            },
            option("settings.rest", "Rest idle tabs", "moon", settings.suspendsIdleTabs) {
                $0.browser.settings.suspendsIdleTabs.toggle()
                $0.reload()
            }
        ]
        if browser.isPrivate {
            rows.append(Row("settings.private", "Private browsing", subtitle: "Settings last until you close all private tabs.", icon: "eyeglasses"))
        } else {
            rows += [
                option("settings.reopen", "Restore tabs at launch", "rectangle.on.rectangle", settings.reopensTabs) {
                    $0.browser.settings.reopensTabs.toggle()
                    $0.reload()
                },
                Row("settings.profile", "Browsing data", header: true),
                link("settings.profiles", "Profiles", "person.crop.circle", to: .profiles, detail: browser.workspace.context.profile.name),
                link("settings.recall", "Recall", "clock.arrow.circlepath", to: .recall)
            ]
        }
        rows.append(Row("settings.remove", "Clear website data", subtitle: "Cookies and storage in this profile", icon: "trash") { [weak self] in
            guard let self else { return }
            let context: any PageContext = browser.workspace.context
            confirm("Clear website data?", action: "Clear", detail: "This may sign you out of websites. History and saved pages will be kept.") { [weak self, browser] in
                self?.finish {
                    Task {
                        do {
                            try await context.clearWebsiteData(since: .distantPast)
                            if browser.workspace.context === context { browser.confirmation?("Website data cleared") }
                        } catch {
                            if browser.workspace.context === context { browser.message = error.localizedDescription }
                        }
                    }
                }
            }
        })
        rows.append(link("settings.privacy", "Privacy in Ichor", "hand.raised", to: .privacy))
        return rows
    }

    func privacyRows() -> [Row] {
        [
            Row("privacy.search", "Search", subtitle:
                "Ichor looks up tabs, history and passages on this device. It sends your query to the search engine you chose when you submit a web search.", icon: "magnifyingglass"),
            Row("privacy.web", "Websites", subtitle:
                "Opening a page contacts the site and can load content from other sites. They can see your requests and may store cookies. Clear website data in Settings for the current profile.", icon: "globe"),
            Row("privacy.recall", "Recall", subtitle:
                "Each profile keeps its own history, passages and saved pages. In Settings, open Recall to stop recording, exclude a site or clear the profile’s history and copies. Open tabs, downloads and website data have separate controls.", icon: "clock.arrow.circlepath"),
            Row("privacy.private", "Private browsing", subtitle:
                "Private tabs stay in memory when you switch back to regular browsing. Close all private tabs to end the session. Private pages stay out of Recall. Sites and your network can still see your activity.", icon: "eyeglasses"),
            Row("privacy.share", "Sharing", subtitle:
                "Anyone you share with can keep what you send. Links added from other apps wait on this device until you discard them or save them to a regular profile.", icon: "square.and.arrow.up"),
            Row("privacy.files", "Files", subtitle:
                "Downloads stay in the profile until you remove them. Removing a file from Ichor leaves copies you saved elsewhere. Private tabs can’t save pages or download files.", icon: "arrow.down.circle")
        ]
    }

    func engineRows() -> [Row] {
        SearchEngine.allCases.map { engine in
            Row("engine.\(engine.rawValue)", engine.title, icon: engine == browser.settings.searchEngine ? "checkmark" : "globe",
                selected: engine == browser.settings.searchEngine) { [weak self] in
                self?.browser.settings.searchEngine = engine
                self?.back()
            }
        }
    }

    func recallRows() -> [Row] {
        readRows { panel, recall in
            let policy = await recall.policy
            let excluded = await recall.excludedSites
            var rows = [
                panel.option("recall.keep", "Remember pages", "clock", policy.collects, subtitle: "History and passages on this device") {
                    $0.togglePolicy(\.collects)
                },
                panel.option("recall.autoSave", "Keep recent copies", "doc.on.doc", policy.savesSnapshots,
                             subtitle: "Automatically save text from indexed pages") { $0.togglePolicy(\.savesSnapshots) },
                Row("recall.exclusions", "Excluded sites", header: true)
            ]
            for host in excluded {
                rows.append(Row("recall.include", host, icon: "eye.slash", detail: "Allow") { [weak panel] in
                    panel?.changeMemory { browser, context, _ in try await browser.include(host, in: context) }
                })
            }
            rows.append(Row("recall.exclude", "Exclude a site", icon: "plus", accent: true) { [weak panel] in
                panel?.ask("Exclude a site", value: panel?.browser.selected.publicAddress?.host ?? "", accept: "Next", domain: true) {
                    [weak panel] site in panel?.exclude(site)
                }
            })
            rows.append(Row("recall.clear", "Clear Recall", subtitle: "History, passages and saved copies for this profile", icon: "trash") { [weak panel] in
                panel?.forget(.everything, title: "Clear Recall for this profile?")
            })
            return rows
        }
    }
    private func togglePolicy(_ key: WritableKeyPath<RecallPolicy, Bool>) {
        changeMemory { _, _, memory in
            var policy = await memory.policy
            policy[keyPath: key].toggle()
            try await memory.setPolicy(policy)
        }
    }

    func forget(_ scope: RecallScope, title: String, detail: String? = nil) {
        let explanation = [detail, "This also removes matching passages and saved copies from this profile."].compactMap { $0 }.joined(separator: "\n\n")
        confirm(title, action: "Forget", detail: explanation) { [weak self] in
            self?.changeMemory { browser, context, _ in
                guard await browser.forget(scope, in: context) else {
                    throw Message(browser.message ?? "Couldn’t clear Recall for this profile.")
                }
            }
        }
    }

    func exclude(_ site: String) {
        guard let domain = Recall.host(from: site) else {
            let alert = UIAlertController(title: "Enter a website domain", message: "For example, example.org", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        confirm("Exclude \(domain)?", action: "Exclude", detail: "Recall will forget this site, its subdomains and their saved copies.") { [weak self] in
            self?.changeMemory { browser, context, _ in
                try await browser.exclude(domain, in: context)
            }
        }
    }
}
