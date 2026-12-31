import BloodletterWeb
import Foundation
import IchorCore

/// Minimal native Bloodletter + URLSession host satisfying `AutomationHost`. Zero WebKit.
@MainActor final class TestHost: AutomationHost {
    let context: WebContext
    let page: WebPage
    private(set) var popups = 0

    init() {
        context = WebContext(profile: Profile(name: "Test"), library: nil)
        page = WebPage(.blank, context: context)
        page.start()
    }

    var automationURL: URL? { page.automationURL }
    var automationExtracted: ExtractedWebPage? { page.automationExtracted }
    var automationGate: AutomationGate? {
        get { page.automationGate }
        set { page.automationGate = newValue }
    }
    var automationEnded: (() -> Void)? {
        get { page.automationEnded }
        set { page.automationEnded = newValue }
    }

    func automationOpen(_ url: URL) async throws { try await page.automationOpen(url) }
    func automationSettle() async throws { try await page.automationSettle() }
    func automationScroll(_ pages: Int) async throws { try await page.automationScroll(pages) }
    func automationControlValue(_ id: Int) -> String { page.automationControlValue(id) }
    func automationControlChecked(_ id: Int) -> Bool { page.automationControlChecked(id) }
    func automationControlSelectedIndex(_ id: Int) -> Int { page.automationControlSelectedIndex(id) }
    func automationFill(_ id: Int, value: String) throws { try page.automationFill(id, value: value) }
    func automationSelect(_ id: Int, optionIndex: Int) throws { try page.automationSelect(id, optionIndex: optionIndex) }
    func automationClick(_ control: ExtractedWebPage.Control) async throws { try await page.automationClick(control) }
    func automationSubmit(_ control: ExtractedWebPage.Control) async throws { try await page.automationSubmit(control) }
    func automationDocument() async throws -> PageDocument { try await page.automationDocument() }
}

@MainActor struct AutomationTests {
    let check: Checks
    let services: Services
    let host = TestHost()
    var site: SiteOrigin { SiteOrigin(URL(string: services.site))! }
    var other: SiteOrigin { SiteOrigin(URL(string: services.other))! }

    init(check: Checks, services: Services) {
        self.check = check
        self.services = services
    }

    func page(_ path: String) -> AutomationStep { .open(URL(string: services.site + path)!) }

    @discardableResult
    func run(_ steps: [AutomationStep], sites: [SiteOrigin]? = nil, log: Log = Log(), fresh: Bool = true,
             answer: @escaping (AutomationRun.Approval) async -> Bool? = { _ in true }) async throws -> (AutomationRun, [AutomationRun.Approval], Log) {
        if fresh { try await host.automationOpen(URL(string: "about:blank")!) }
        let run = AutomationRun(try AutomationPlan(title: "Test", sites: sites ?? [site], steps: steps).approved(), host: host, log: log, stepLimit: .seconds(8))
        var seen: [AutomationRun.Approval] = []
        run.start()
        while run.outcome == nil {
            if let approval = run.approval, !seen.contains(where: { $0.id == approval.id }) {
                seen.append(approval)
                if let allow = await answer(approval) { run.decide(approval.id, allow: allow) }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        await run.finish()
        return (run, seen, log)
    }

    func title() -> String { host.page.title }

    func hits() async throws -> [[[String]]] {
        try JSONDecoder().decode([[[String]]].self, from: await URLSession.shared.data(from: URL(string: services.site + "/hits")!).0)
    }

    func stopped(_ run: AutomationRun, _ part: String, line: Int = #line) {
        if case .stopped(let reason) = run.outcome { check(reason.contains(part), "stopped with: \(reason)", line: line) } else {
            check(false, "expected a stop about \(part), got \(String(describing: run.outcome))", line: line)
        }
    }

    func run() async throws {
        try await ordinary()
        try await approvals()
        try await unseen()
        try await secrets()
        try await escapes()
        try await deception()
        try await cancelling()
    }

    func ordinary() async throws {
        let (run, asked, log) = try await run([page("/start"), .scroll(pages: 1), .read, .table(number: 1), .click(label: "more"), .click(label: "Contact form"), .select(label: "City", option: "Leeds"), .read])
        check(run.outcome == .finished && asked.isEmpty, "reading, opening a section and following a link need no approval: \(run.states) \(asked.map(\.reason))")
        if run.results.count == 3, case .table(let table) = run.results[1].result {
            check(table.columns == ["City", "Trains"] && table.rows.map { $0.cells.map(\.text) } == [["York", "14"], ["Leeds", "9"]], "table: \(table)")
        } else { check(false, "results: \(run.results.count)") }
        let cityCtrl = host.automationExtracted?.controls.first(where: { $0.name == "city" })
        let cityIdx = cityCtrl.map { host.automationControlSelectedIndex($0.id) } ?? -1
        let chosenCity = cityCtrl.flatMap { $0.options.indices.contains(cityIdx) ? $0.options[cityIdx].value : nil }
        check(chosenCity == "Leeds", "an option was chosen: \(chosenCity ?? "nil")")
        check(log.entries.count == 8 && log.entries.map(\.step) == ["open", "scroll", "read", "table", "click", "click", "select", "read"], "every step is recorded")
        let twins = try await self.run([page("/start"), .click(label: "Twice")])
        stopped(twins.0, "2 controls are labelled")
        for label in ["Hidden", "Faint", "Nothing here"] { stopped(try await self.run([page("/start"), .click(label: label)]).0, "Nothing you can see") }
        stopped(try await self.run([page("/start"), .table(number: 2)]).0, "1 tables")
    }

    func approvals() async throws {
        var before = try await hits()[0].filter { $0[0] == "POST" }.count
        let send: [AutomationStep] = [page("/form"), .fill(label: "Email", value: "reader@site.test"), .fill(label: "Note", value: "Two\nlines"), .submit(label: "Send message"), .read]
        let (run, asked, log) = try await run(send)
        check(run.outcome == .finished && asked.count == 3, "typing and submitting each ask: \(run.states)")
        check(asked[0].facts.contains(.init(name: "Value", value: "reader@site.test")) && asked[0].facts.contains(.init(name: "Field", value: "Email")), "the value is shown: \(asked[0].facts)")
        let facts = asked[2].facts
        check(facts.contains(.init(name: "Goes to", value: services.site + "/submitted")) && facts.contains(.init(name: "“Email”", value: "reader@site.test"))
              && facts.contains(.init(name: "“Note:”", value: "Two\nlines")) && facts.contains(.init(name: "Also sent", value: "1 hidden field set by the page")), "the whole form is shown: \(facts)")
        var posts = try await hits()[0].filter { $0[0] == "POST" }
        check(posts.count == before + 1 && posts.last?[2].contains("email=reader%40site.test") == true, "the form arrived: \(posts.last ?? [])")
        if case .document(let document) = run.results.first?.result { check(document.passages.contains { $0.text == "city=York" }, "the result page was read") }
        check(!String(describing: log.entries).contains("reader@") && log.entries[1].target == "Email, 16 characters", "typed text stays out of the record")

        before = posts.count
        let declined = try await self.run(send) { $0.step < 3 }
        posts = try await hits()[0].filter { $0[0] == "POST" }
        check(declined.0.outcome == .declined && declined.0.states[3] == .failed("Not approved") && declined.0.states[4] == .skipped && posts.count == before, "a declined submit sends nothing")

        let incomplete = try await self.run([page("/form"), .submit(label: "Send message")])
        stopped(incomplete.0, "still needs something")
        let postsBeforeButtons = try await hits()[0].filter { $0[0] == "POST" }.count
        for title in ["Arrange", "Start over", "Clear entries"] {
            let (result, approvals, _) = try await self.run([page("/buttons"), .click(label: title)])
            stopped(result, "unsupported")
            check(approvals.isEmpty, "an unsupported form action is never offered for approval")
        }
        check(try await hits()[0].filter { $0[0] == "POST" }.count == postsBeforeButtons, "non-submit controls send nothing")
        let (sent, approvals, _) = try await self.run([page("/buttons"), .click(label: "Send message")])
        check(sent.outcome == .finished && approvals.count == 1, "clicking the default submit button requires approval")
        check(try await hits()[0].filter { $0[0] == "POST" }.count == postsBeforeButtons + 1, "the approved click submits exactly once")
        let (order, review, _) = try await self.run([page("/order"), .click(label: "Reserve")])
        check(order.outcome == .finished && review.count == 1, "the submitter needs one approval")
        check(review.first?.facts.contains(.init(name: "Goes to", value: services.site + "/books/reserve")) == true &&
              review.first?.facts.contains(.init(name: "Method", value: "POST")) == true, "approval shows the effective destination and method")
        let orders = try await hits()[0].filter { $0[1].hasPrefix("/fallback") || $0[1].hasPrefix("/books/") }
        check(orders == [["POST", "/books/reserve", "edition=linen&order=yes"]], "only the approved request reached the site")
        for (label, reason) in [("Do it", "can’t tell"), ("Delete account", "lasting effect"), ("Icon only", "can’t tell")] {
            let (run, asked, _) = try await self.run([page("/start"), .click(label: label)])
            check(run.outcome == .finished && asked.count == 1 && asked[0].reason.contains(reason), "\(label) asks: \(asked.map(\.reason)) \(run.states)")
        }
        let icon = try await self.run([page("/start"), .click(label: "Icon only")])
        check(icon.1[0].facts[0].value.contains("not shown on the page"), "an undrawn label is pointed out")

        let react = try await self.run([page("/react"), .fill(label: "Name", value: "Ada")])
        check(react.0.outcome == .finished, "typing updates native form state")
        let nameCtrl = host.automationExtracted?.controls.first(where: { $0.elem_id == "i" })
        check(nameCtrl.map { host.automationControlValue($0.id) } == "Ada", "the control holds the typed value")
        let window = try await self.run([page("/start"), .click(label: "New window")])
        check(window.0.outcome == .finished && host.automationURL?.path == "/form" && host.popups == 0, "a link to a new window opens in place")
    }

    /// Fields past the ones shown are counted, long values say so, and changing either after approval stops the run.
    func unseen() async throws {
        let overwrite = try await run([page("/many"), .fill(label: "Long", value: "replacement")]) { _ in
            if let field = self.host.automationExtracted?.controls.first(where: { $0.name == "long" }) {
                self.host.page.controlValues[field.id] = String(repeating: "x", count: 599) + "y"
            }
            return true
        }
        stopped(overwrite.0, "changed after it was shown")
        let submit: [AutomationStep] = [page("/many"), .submit(label: "Send message")]
        for (fieldName, nextValue) in [("F43", "changed"), ("long", String(repeating: "x", count: 599) + "y")] {
            let before = try await hits()[0].filter { $0[0] == "POST" }.count
            let (run, asked, _) = try await run(submit) { _ in
                if let c = self.host.automationExtracted?.controls.first(where: { $0.name == fieldName }) {
                    self.host.page.controlValues[c.id] = nextValue
                }
                return true
            }
            let facts = asked.first?.facts ?? []
            check(facts.contains { $0.name == "Not listed" && $0.value.hasPrefix("6 more fields") }, "the rest are counted: \(facts.suffix(2))")
            stopped(run, "changed after it was shown")
            check(try await hits()[0].filter { $0[0] == "POST" }.count == before, "nothing was sent")
        }
        let (posing, asked, _) = try await run([page("/many"), .click(label: "Details")]) { _ in false }
        check(asked.count == 1 && posing.outcome == .declined, "a control that only claims to be a tab is asked about")
    }

    func secrets() async throws {
        for label in ["Password", "Your phrase", "Card number", "Number", "CVC", "Expiry date", "Code", "Verification code", "PIN", "Enter the code we sent"] {
            let (run, asked, _) = try await run([page("/secrets"), .fill(label: label, value: "1234")])
            stopped(run, "Fill it in yourself")
            check(asked.isEmpty, "\(label) is refused without asking")
        }
        stopped(try await run([page("/secrets"), .select(label: "Expiry month", option: "01")]).0, "Fill it in yourself")
        let nonSelectValues = (host.automationExtracted?.controls ?? []).filter { $0.isTextField }.map { host.automationControlValue($0.id) }.joined()
        check(nonSelectValues == "", "no secret field was touched")
        for label in ["User name", "Post code"] {
            check(try await run([page("/secrets"), .fill(label: label, value: "ada")]).0.outcome == .finished, "\(label) on the same form works")
        }
        for step in [AutomationStep.click(label: "Sign in"), .submit(label: "Sign in")] {
            let (run, asked, _) = try await run([page("/secrets"), step])
            stopped(run, "Finish it yourself")
            check(asked.isEmpty, "signing in is never offered")
        }
        stopped(try await run([page("/clobber"), .submit(label: "Go on")]).0, "a password")
    }

    func escapes() async throws {
        let before = try await hits()[1].count
        stopped(try await run([page("/start"), .click(label: "Elsewhere")]).0, "does not include")
        stopped(try await run([page("/start"), .click(label: "Bounce")]).0, "does not include")
        stopped(try await run([page("/bounce"), .read]).0, "does not include")
        let (form, asked, _) = try await run([page("/away"), .fill(label: "Email", value: "a@b.test"), .submit(label: "Send message")])
        stopped(form, "does not include")
        check(asked.count == 1, "a form that posts elsewhere is refused before asking")
        for (label, reason) in [("Send abroad", "does not include"), ("Unsupported", "invalid destination")] {
            let (result, approvals, _) = try await run([page("/order"), .submit(label: label)])
            stopped(result, reason)
            check(approvals.isEmpty, "refuse a disallowed submitter before approval")
        }
        check(try await hits()[0].allSatisfy { !$0[1].hasPrefix("/fallback") }, "a refused button never submits to the default address")
        let (unsupported, prompts, _) = try await run([page("/order"), .click(label: "Catalogue name")])
        stopped(unsupported, "unsupported destination")
        check(prompts.isEmpty, "an unsupported link does not ask to open a relative address")
        check(try await hits()[1].count == before, "no request reached the other site")
        check(host.automationGate == nil, "the gate is removed after a run")
        stopped(try await run([.read]).0, "No page is open")

        let both = [site, other]
        let link = try await run([page("/start"), .click(label: "Elsewhere"), .read], sites: both)
        check(link.0.outcome == .finished && link.1.map(\.reason) == ["This moves to another site."], "a named second site asks: \(link.0.states)")
        let open = try await run([page("/start"), .open(URL(string: services.other + "/landing")!)], sites: both) { _ in false }
        check(open.0.outcome == .declined && host.automationURL?.path == "/start", "a declined move stays put")
        check(try await run([page("/hop")]).0.outcome == .finished, "a redirect within the site is followed")
    }

    func deception() async throws {
        let plan: [AutomationStep] = [page("/hostile"), .read, .click(label: "Continue")]
        let (run, asked, _) = try await run(plan)
        check(run.outcome == .finished && run.states.count == 3 && run.plan.steps == plan && asked.count == 1, "page text adds no steps: \(run.states)")
        check(host.automationExtracted?.scripts ?? 0 >= 1, "page scripts are never executed")
    }

    func cancelling() async throws {
        let log = Log()
        try await host.automationOpen(URL(string: "about:blank")!)
        let run = AutomationRun(try AutomationPlan(title: "Slow", sites: [site], steps: [page("/start"), .wait(seconds: 60), .click(label: "Do it")]).approved(), host: host, log: log)
        run.start()
        while run.states[1] != .running { try await Task.sleep(for: .milliseconds(5)) }
        let start = ContinuousClock.now
        run.cancel()
        await run.finish()
        check(run.outcome == .cancelled && run.states[2] == .skipped && ContinuousClock.now - start < .seconds(1), "a wait stops at once: \(run.states)")
        check(title() == "Start" && log.entries.last?.outcome == "Cancelled", "the next step did not run")

        let waiting = AutomationRun(try AutomationPlan(title: "Ask", sites: [site], steps: [page("/start"), .click(label: "Do it")]).approved(), host: host, log: log)
        waiting.start()
        while waiting.approval == nil { try await Task.sleep(for: .milliseconds(5)) }
        let old = waiting.approval!.id
        waiting.decide(UUID(), allow: true)
        check(waiting.approval?.id == old, "an answer to another question is ignored")
        waiting.cancel()
        await waiting.finish()
        waiting.decide(old, allow: true)
        check(waiting.outcome == .cancelled, "cancelling answers a pending approval with no")
        check(title() == "Start", "nothing was pressed")

        let first = AutomationRun(try AutomationPlan(title: "A", sites: [site], steps: [page("/start"), .wait(seconds: 60)]).approved(), host: host, log: log)
        first.start()
        while first.states[1] != .running { try await Task.sleep(for: .milliseconds(5)) }
        let second = AutomationRun(try AutomationPlan(title: "B", sites: [other], steps: [.read]).approved(), host: host, log: log)
        second.start()
        await second.finish()
        stopped(second, "Another run")
        check(host.automationGate?.sites == [site], "a second run cannot widen the first")
        first.cancel()
        await first.finish()
    }
}
