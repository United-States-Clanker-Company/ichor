import Foundation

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
        } else if control.form >= 0 && (control.type == "submit" || control.tag == "button") {
            try submitForm(control.form, submitControl: control)
            try await automationSettle()
        }
    }

    func automationSubmit(_ control: ExtractedWebPage.Control) async throws {
        guard control.form >= 0 else { throw Refusal("“\(control.label)” does not submit a form.") }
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
        madeAutomation = made
        return made
    }

    private var automationPage: (any AutomationHost)? {
        if let page = selected.web { return page }
        let tab = Tab(context: workspace.context, blankPage: true)
        insert(tab)
        return tab.web
    }

    private var offers: [ContextOffer] { openOffers + savedOffers }

    func refreshSavedOffers() async {
        var found: [ContextOffer] = []
        for profile in profiles where !isPrivate {
            guard let memory = await memory(of: context(for: profile)), let saved = try? await memory.snapshots(limit: 60) else { continue }
            found += saved.map {
                ContextOffer(id: "saved/\(profile.id.uuidString)/\($0.id.value)", title: $0.title, url: $0.url, profile: profile.id.uuidString, profileName: profile.name, kind: .saved($0.captured))
            }
        }
        savedOffers = found
    }

    private var openOffers: [ContextOffer] {
        workspaces.flatMap { space in
            space.tabs.compactMap { tab in
                tab.url.map {
                    ContextOffer(id: tab.id.uuidString, title: tab.title, url: $0, profile: space.context.profile.id.uuidString,
                                 profileName: space.context.profile.name, isPrivate: isPrivate)
                }
            }
        }
    }

    private func document(for offer: ContextOffer) async throws -> PageDocument {
        let parts = offer.id.split(separator: "/")
        if parts.count == 3, let profile = profiles.first(where: { $0.id.uuidString == parts[1] }), let number = Int64(parts[2]) {
            guard let document = try await memory(of: context(for: profile))?.snapshot(SnapshotID(value: number)) else { throw Message("This saved copy is gone.") }
            return document
        }
        guard let id = UUID(uuidString: offer.id), let tab = tab(id) else { throw Message("This tab is closed.") }
        return try await document(of: tab)
    }

    /// Reads a tab as a `PageDocument`. Local HTML files are parsed inside sandboxed
    /// `BloodletterReader` ('H') with zero network access and zero WebKit.
    func document(of tab: Tab) async throws -> PageDocument {
        if let page = tab.web, page.failure == nil {
            try await page.settle()
            return try await page.capture().document
        }
        if tab.isResting { return try await wakeInBackground(tab).capture().document }
        guard let url = tab.url, url.isFileURL else { throw Message("This tab has no page to read.") }
        let bytes = try Data(contentsOf: url)
        let dr = try DocumentRenderer(helper: Bundle.main.bundleURL.appending(path: "Contents/MacOS/BloodletterReader"), fonts: try ReaderPage.fonts())
        defer { Task { await dr.close() } }
        let parsed = try await dr.extractHTML(bytes, baseURL: url)
        return try PageDocument.validated(parsed.document)
    }

    private func open(_ target: CitationTarget) {
        panel = nil
        if let id = UUID(uuidString: target.offer), let tab = tab(id) {
            select(tab)
            if tab.url?.absoluteString == target.url.absoluteString, let page = tab.web { return page.arrive(at: .passage(target.text)) }
        }
        newTab(target.url).web?.arrive(at: .passage(target.text))
    }
}
