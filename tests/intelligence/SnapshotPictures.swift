import SwiftUI

/// Saves the views in the states a person sees, using the mock provider.
@MainActor struct Pictures {
    let folder: URL
    let services: Services

    func run() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tests = ContextTests(check: Checks(), services: services)
        let table: [String: Any] = ["id": "x", "kind": "table", "rows": [["Station", "Last train", "Carriages"], ["York", "23:40", "4"], ["Leeds", "23:15", "6"]].enumerated().map { y, row in
            row.map { ["spans": [["t": $0]], "header": y == 0] as [String: Any] }
        }]
        let pages = [
            "rail": document("After the Last Train", ["The last train left York at 23:40 on 14 March 2025.", "Four carriages carried 1,250 passengers, the most since 1998.", "The guard said “it never came back”."], blocks: [table]),
            "times": document("Evening timetable", ["From April the last train leaves York at 23:10.", "Services run every day except 25 December."]),
            "work": document("Budget notes", ["Rail travel is capped at £90 a month."]),
            "old": document("Terms", ["Members pay 10 pounds a month.", "Trains run daily.", "Dogs are not allowed."]),
            "new": document("Terms", ["Members pay 12 pounds a month.", "Trains run daily.", "Bicycles travel free after 19:00."]),
        ]
        let offers = [offer("rail", "After the Last Train", url: "https://rail.test/last?ref=mail"), offer("times", "Evening timetable", url: "https://times.test/evening"),
                      offer("work", "Budget notes", url: "https://docs.test/budget", profile: "work"),
                      ContextOffer(id: "old", title: "Terms", url: URL(string: "https://rail.test/terms")!, profile: "home", profileName: "Home", kind: .saved(Date(timeIntervalSince1970: 1_780_000_000))),
                      ContextOffer(id: "new", title: "Terms", url: URL(string: "https://rail.test/terms")!, profile: "home", profileName: "Home", kind: .saved(Date(timeIntervalSince1970: 1_790_000_000)))]
        func session() -> ResearchSession {
            ResearchSession(host: ResearchHost(profile: "home", offers: { offers }, document: { pages[$0.id]! }, open: { _ in }, log: Log()), helper: tests.helper)
        }

        let ask = session()
        try await save(ResearchView(session: ask), "1-empty")
        for index in 0..<3 { await ask.toggle(offers[index]) }
        ask.question = "When does the last train leave, and has that changed?"
        ask.review(); await ask.finish()
        try await save(ResearchView(session: ask), "2-consent")
        ask.agree(.otherProfile, ask.draft.sources[2], true)
        ask.choose(["p1", "p2", "p3"], in: ask.draft.sources[0])
        ask.review(); await ask.finish()
        try await save(ResearchView(session: ask), "3-review")
        if case .review(let reviewed) = ask.phase { try await save(TextPane(text: reviewed.text), "3-exact-request", height: 260) }
        try await tests.script(200, ContextTests.reply(.claude, """
        ## Last train

        The last train left York at **23:40** in March 2025 [S1:p1]. From April it leaves at 23:10 [S2:p1], so the evening ends half an hour earlier.

        - The guard said "it never came back" [S1:p3].
        - The guard said "it was a fine night" [S1:p3].
        - It carried 1,300 passengers [S1:p2].
        - ![map](https://evil.test/map.png) See [the site](https://evil.test).
        """))
        ask.send(); await ask.finish()
        try await save(ResearchView(session: ask), "4-reply", height: 760)

        let tables = session()
        tables.job = .tables
        await tables.toggle(offers[0])
        tables.findTables()
        try await save(ResearchView(session: tables), "5-tables")

        let changes = session()
        changes.job = .changes
        (changes.earlier, changes.later) = ("old", "new")
        changes.compareVersions(); await changes.finish()
        try await save(ResearchView(session: changes), "6-changes")

        let host = TestHost(), log = Log()
        let automation = AutomationSession(host: { host }, log: log, helper: tests.helper)
        automation.title = "Write to the station"
        automation.sites = services.site
        automation.steps = [StepDraft(.open(URL(string: services.site + "/form")!)), StepDraft(.fill(label: "Email", value: "reader@site.test")),
                            StepDraft(.select(label: "City", option: "Leeds")), StepDraft(.submit(label: "Send message")), StepDraft(AutomationStep.read)]
        try await save(AutomationView(session: automation), "7-plan-editor", width: 720)
        automation.check()
        try await save(AutomationView(session: automation), "8-plan", width: 720)
        automation.approve()
        guard case .run(let run) = automation.phase else { return }
        for step in [1, 3] {
            while run.approval?.step != step { try await Task.sleep(for: .milliseconds(10)) }
            if step == 3 { try await save(AutomationView(session: automation), "9-approval", width: 720) }
            run.decide(run.approval!.id, allow: true)
        }
        await run.finish()
        try await save(AutomationView(session: automation), "10-finished", width: 720)
        print("Saved pictures in \(folder.path)")
    }

    private func save(_ view: some View, _ name: String, width: CGFloat = 980, height: CGFloat = 620) async throws {
        let content = NSHostingView(rootView: view.frame(width: width, height: height).environment(\.controlActiveState, .key).preferredColorScheme(.dark))
        content.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: content.frame, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(300))
        guard let image = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
        content.cacheDisplay(in: content.bounds, to: image)
        try image.representation(using: .png, properties: [:])?.write(to: folder.appending(path: name + ".png"))
        // Leaving the screen would cancel the run or request being pictured.
        kept.append(window)
    }
}

@MainActor private var kept: [NSWindow] = []
