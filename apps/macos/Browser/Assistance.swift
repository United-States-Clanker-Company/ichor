import BloodletterWeb
import Foundation
import IchorCore
import IchorReader

/// Keeps the activity history. A private window's history stays in memory and goes with it.
@MainActor final class ActivityHistory: ActivityLog {
    private let library: Library?
    private var kept: [ActivityEntry] = []

    init(library: Library?) { self.library = library }

    func record(_ entry: ActivityEntry) {
        guard let library else { kept.insert(entry, at: 0); return }
        Task { try? await library.record(ActivityRecord(id: entry.id, run: entry.run, at: entry.time, kind: entry.step, target: entry.target, outcome: entry.outcome)) }
    }

    func recent(limit: Int) async -> [ActivityEntry] {
        guard let library else { return Array(kept.prefix(limit)) }
        return ((try? await library.activity(limit: limit)) ?? []).map {
            ActivityEntry(id: $0.id, run: $0.run, time: $0.at, step: $0.kind, target: $0.target, outcome: $0.outcome)
        }
    }
}

/// Lets an approved plan drive one native Bloodletter `WebPage`. Zero WebKit, zero injected JS.
extension WebPage: AutomationHost {
    var automationURL: URL? { url }
    var automationExtracted: ExtractedWebPage? { extracted }

    func automationOpen(_ url: URL) async throws {
        guard !isClosed else { throw CancellationError() }
        load(url)
        try await automationSettle()
    }

    func automationSettle() async throws {
        try await Task.sleep(for: .milliseconds(30))
        while loading && !isClosed { try await Task.sleep(for: .milliseconds(10)) }
        if isClosed { throw CancellationError() }
        if let failure { throw Message(failure.message) }
    }

    func automationScroll(_ pages: Int) async throws {
        scrollBy(Double(pages) * max(300, viewportHeight) * 0.9)
    }

    func automationControlValue(_ id: Int) -> String {
        controlValues[id] ?? extracted?.controls.first(where: { $0.id == id })?.value ?? ""
    }

    func automationControlChecked(_ id: Int) -> Bool {
        controlChecked[id] ?? extracted?.controls.first(where: { $0.id == id })?.checked ?? false
    }

    func automationControlSelectedIndex(_ id: Int) -> Int {
        controlSelectedIndex[id] ?? 0
    }

    func automationFill(_ id: Int, value: String) throws {
        updateControlValue(id, value: value)
    }

    func automationSelect(_ id: Int, optionIndex: Int) throws {
        selectControlOption(id, index: optionIndex)
    }

    func automationClick(_ control: ExtractedWebPage.Control) async throws {
        if control.tag == "a", let dest = URL(string: control.href) {
            load(dest)
            try await automationSettle()
        } else if control.type == "checkbox" || control.type == "radio" {
            toggleControlCheck(control.id)
        } else if control.submitsForm {
            try submitForm(control.form, submitControl: control)
            try await automationSettle()
        } else if control.form >= 0 && (control.tag == "button" || control.tag == "input") {
            throw Refusal("This form control is unsupported.")
        }
    }

    func automationSubmit(_ control: ExtractedWebPage.Control) async throws {
        guard control.submitsForm else { throw Refusal("“\(control.label)” does not submit a form.") }
        try submitForm(control.form, submitControl: control)
        try await automationSettle()
    }

    func automationDocument() async throws -> PageDocument { try await capture().document }
}

extension Browser {
    var research: ResearchSession {
        if let made = madeResearch { return made }
        let host = ResearchHost(profile: workspace.context.profile.id.uuidString,
                                offers: { [weak self] in self?.offers ?? [] },
                                document: { [weak self] offer in
                                    guard let self else { throw CancellationError() }
                                    return try await self.document(for: offer)
                                },
                                open: { [weak self] target in self?.open(target) }, log: activity)
        let made = ResearchSession(host: host, helper: helper)
        madeResearch = made
        return made
    }

    var automation: AutomationSession {
        if let made = madeAutomation { return made }
        let made = AutomationSession(host: { [weak self] in self?.automationPage }, log: activity, helper: helper)
        made.onChange = { [weak self] in self?.notifyChange() }
        madeAutomation = made
        return made
    }

    private var automationPage: (any AutomationHost)? {
        if let page = selected.web { return page }
        let tab = Tab(context: workspace.context, blankPage: true)
        insert(tab)
        return tab.web
    }

    func invalidateResearch(in profile: Profile) {
        let key = profile.id.uuidString
        savedOffers.removeAll { $0.profile == key }
        // A reviewed request can contain text from a forgotten document.
        // Retire it before another click could submit it.
        if let session = madeResearch, session.draft.sources.contains(where: { $0.offer.profile == key }) {
            session.cancel()
            madeResearch = nil
        }
        if panel == .research, workspace.context.profile.id != profile.id { onRecallChange?() }
    }

    private static func savedKey(_ id: SnapshotID, in profile: Profile) -> String {
        "saved/\(profile.id.uuidString)/\(id.value)"
    }

    private func savedCopy(_ key: String) -> (WebContext, SnapshotID)? {
        let parts = key.split(separator: "/")
        guard parts.count == 3, parts[0] == "saved", let profile = UUID(uuidString: String(parts[1])),
              let context = contexts[profile], !context.isPrivate, let number = Int64(parts[2]), number > 0 else { return nil }
        return (context, SnapshotID(value: number))
    }

    // One offer per saved edition even when several tabs show that edition.
    // Keep it in tab order, distinct from a live tab at the very same URL.
    private var offers: [ContextOffer] {
        let indexed = Dictionary(uniqueKeysWithValues: savedOffers.map { ($0.id, $0) })
        var seen = Set<String>()
        var pages: [ContextOffer] = []
        for space in workspaces {
            let profile = space.context.profile
            for tab in space.tabs {
                if let id = tab.url?.snapshotID {
                    let key = Self.savedKey(id, in: profile)
                    guard !seen.contains(key) else { continue }
                    if let saved = indexed[key] { pages.append(saved) }
                    else if let url = tab.publicAddress, case .saved(let date) = tab.reader?.origin {
                        pages.append(ContextOffer(id: key, title: tab.title, url: url, profile: profile.id.uuidString,
                                                  profileName: profile.name, kind: .saved(date)))
                    } else { continue }
                    seen.insert(key)
                } else if let url = tab.desktopAddress {
                    pages.append(ContextOffer(id: tab.id.uuidString, title: tab.title, url: url, profile: profile.id.uuidString,
                                              profileName: profile.name, isPrivate: isPrivate))
                }
            }
        }
        return pages + savedOffers.filter { !seen.contains($0.id) }
    }

    func refreshSavedOffers() async {
        let revisions = historyRevision
        var found: [ContextOffer] = []
        for profile in profiles where !isPrivate {
            guard !Task.isCancelled else { return }
            guard let context = contexts[profile.id], let memory = await memory(of: context),
                  var saved = try? await memory.snapshots(limit: 60) else { continue }
            // An archived tab can predate the most recent sixty editions.
            // Reading its metadata must not silently read the page itself.
            var known = Set(saved.map(\.id))
            for space in workspaces where space.context === context {
                for tab in space.tabs {
                    guard let id = tab.url?.snapshotID, known.insert(id).inserted else { continue }
                    guard !Task.isCancelled else { return }
                    if let info = try? await memory.snapshotInfo(id) { saved.append(info) }
                }
            }
            found += saved.map {
                ContextOffer(id: Self.savedKey($0.id, in: profile), title: $0.title, url: $0.url,
                             profile: profile.id.uuidString, profileName: profile.name, kind: .saved($0.captured))
            }
        }
        let current = Set(profiles.filter { revisions[$0.id] == historyRevision[$0.id] }.map { $0.id.uuidString })
        if !Task.isCancelled { savedOffers = found.filter { current.contains($0.profile) } }
    }

    private func document(for offer: ContextOffer) async throws -> PageDocument {
        if case .saved = offer.kind {
            guard let (context, id) = savedCopy(offer.id), context.profile.id.uuidString == offer.profile else {
                throw Message("This saved copy is gone.")
            }
            let revision = historyRevision[context.profile.id]
            guard let document = try await memory(of: context)?.snapshot(id), !Task.isCancelled,
                  contexts[context.profile.id] === context, historyRevision[context.profile.id] == revision else {
                throw Message("This saved copy is gone.")
            }
            return document
        }
        guard let id = UUID(uuidString: offer.id), let tab = tab(id), tab.context.profile.id.uuidString == offer.profile,
              tab.url?.snapshotID == nil else { throw Message("This tab is closed.") }
        guard tab.desktopAddress == offer.url else { throw Message("This tab has navigated to another page.") }
        let document = try await document(of: tab)
        guard tab.desktopAddress == offer.url else { throw Message("This tab changed during capture.") }
        return document
    }

    /// Reads a tab as a `PageDocument`. Local HTML files are parsed inside sandboxed
    /// `BloodletterReader` ('H') with zero network access and zero WebKit.
    func document(of tab: Tab) async throws -> PageDocument {
        let revision = tab.revision
        if let url = tab.url, url.isFileURL {
            let local = try await LocalPage.read(url)
            guard !Task.isCancelled, tab.revision == revision else { throw CancellationError() }
            let renderer = try ReaderPage.makeRenderer()
            defer { Task { await renderer.close() } }
            let parsed = try await renderer.extractHTML(local.bytes, baseURL: url)
            guard !Task.isCancelled, tab.revision == revision else { throw CancellationError() }
            return try PageDocument.validated(parsed.document)
        }
        if let page = tab.web, page.failure == nil {
            try await page.settle()
            let visit = page.visit
            let document = try await page.capture().document
            guard !Task.isCancelled, tab.web === page, page.visit == visit, tab.revision == revision else { throw CancellationError() }
            return document
        }
        if tab.isResting { return try await wakeInBackground(tab).capture().document }
        throw Message("This tab has no page to read.")
    }

    private func open(_ target: CitationTarget) {
        panel = nil
        if target.offer.hasPrefix("saved/") {
            guard let (context, id) = savedCopy(target.offer),
                  let owner = workspaces.first(where: { $0.context === context }) else {
                message = "This saved copy is gone."
                return
            }
            if workspace.context !== context { open(owner) }
            Task { [weak self] in
                guard let self, workspace.context === context else { return }
                await openSnapshot(id, at: target.passage)
            }
            return
        }
        if let id = UUID(uuidString: target.offer), let tab = tab(id) {
            select(tab)
            if tab.url?.absoluteString == target.url.absoluteString, let page = tab.web { return page.arrive(at: .passage(target.text)) }
        }
        newTab(target.url).web?.arrive(at: .passage(target.text))
    }
}
