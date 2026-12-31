import BloodletterWeb
import Foundation
import IchorCore
import Observation

/// One line of the activity record. It never holds typed values, page text or keys.
struct ActivityEntry: Sendable, Equatable, Identifiable, Codable {
    var id = UUID()
    let run: UUID
    let time: Date
    let step: String
    let target: String
    let outcome: String
}

@MainActor protocol ActivityLog: AnyObject {
    func record(_ entry: ActivityEntry)
    func recent(limit: Int) async -> [ActivityEntry]
}

/// Decides which main-frame addresses may load during a run.
@MainActor final class AutomationGate: NavigationGate {
    let sites: [SiteOrigin]
    private(set) var refused: URL?
    init(sites: [SiteOrigin]) { self.sites = sites }

    func allows(_ url: URL?) -> Bool {
        if url?.absoluteString == "about:blank" { return true }
        return SiteOrigin(url).map(sites.contains) ?? false
    }

    func refuse(_ url: URL?) { refused = url ?? URL(string: "about:invalid") }

    func permits(_ url: URL?) -> Bool {
        if allows(url) { return true }
        refuse(url)
        return false
    }
}

/// Native automation host backed by Bloodletter's extracted DOM/controls. Zero WebKit.
@MainActor protocol AutomationHost: AnyObject {
    var automationURL: URL? { get }
    var automationExtracted: ExtractedWebPage? { get }
    var automationGate: AutomationGate? { get set }
    var automationEnded: (() -> Void)? { get set }
    func automationOpen(_ url: URL) async throws
    func automationSettle() async throws
    func automationScroll(_ pages: Int) async throws
    func automationControlValue(_ id: Int) -> String
    func automationControlChecked(_ id: Int) -> Bool
    func automationControlSelectedIndex(_ id: Int) -> Int
    func automationFill(_ id: Int, value: String) throws
    func automationSelect(_ id: Int, optionIndex: Int) throws
    func automationClick(_ control: ExtractedWebPage.Control) async throws
    func automationSubmit(_ control: ExtractedWebPage.Control) async throws
    func automationDocument() async throws -> PageDocument
}

/// Runs an approved plan over Bloodletter controls. Page content supplies elements, never steps.
@MainActor @Observable final class AutomationRun: Identifiable {
    enum State: Equatable, Sendable {
        case waiting, running, needsApproval, done(String), failed(String), skipped
    }

    struct Approval: Identifiable, Equatable, Sendable {
        struct Fact: Equatable, Sendable { let name, value: String }
        let id = UUID()
        let step: Int
        let reason: String
        let facts: [Fact]
    }

    enum Result: Sendable, Equatable { case document(PageDocument), table(DataTable) }
    enum Outcome: Sendable, Equatable { case finished, cancelled, declined, stopped(String) }

    let id = UUID()
    let plan: AutomationPlan
    @ObservationIgnored var onChange: (() -> Void)?
    private(set) var states: [State] { didSet { onChange?() } }
    private(set) var approval: Approval? { didSet { onChange?() } }
    private(set) var results: [(step: Int, result: Result)] = []
    private(set) var outcome: Outcome? { didSet { onChange?() } }

    private let host: AutomationHost
    private let log: ActivityLog
    private let gate: AutomationGate
    private let limit: Duration
    private var answer: CheckedContinuation<Bool, Never>?
    private var work: Task<Void, Never>?
    private var cancelled = false

    init(_ approved: ApprovedPlan, host: AutomationHost, log: ActivityLog, stepLimit: Duration = .seconds(30)) {
        plan = approved.plan
        states = approved.plan.steps.map { _ in .waiting }
        gate = AutomationGate(sites: approved.plan.sites)
        self.host = host
        self.log = log
        limit = stepLimit
    }

    func start() {
        guard work == nil else { return }
        work = Task { await run() }
    }

    func finish() async { await work?.value }

    func cancel() {
        guard outcome == nil else { return }
        cancelled = true
        work?.cancel()
        reply(false)
    }

    func decide(_ id: Approval.ID, allow: Bool) {
        if approval?.id == id { reply(allow) }
    }

    private func reply(_ allow: Bool) {
        approval = nil
        answer?.resume(returning: allow)
        answer = nil
    }

    private struct Declined: Error {}

    private func run() async {
        guard host.automationGate == nil else {
            outcome = .stopped("Another run is using this page.")
            return
        }
        host.automationGate = gate
        host.automationEnded = { [weak self] in self?.cancel() }
        defer { host.automationGate = nil; host.automationEnded = nil }
        for (index, step) in plan.steps.enumerated() {
            if cancelled { return end(.cancelled, from: index) }
            states[index] = .running
            do {
                if step.kind != .open { try inside() }
                let result = try await perform(step, index)
                try inside()
                states[index] = .done(result)
                record(step, result)
            } catch is Declined {
                states[index] = .failed("Not approved")
                record(step, "Not approved")
                return end(cancelled ? .cancelled : .declined, from: index + 1)
            } catch {
                if cancelled || error is CancellationError {
                    states[index] = .failed("Cancelled")
                    record(step, "Cancelled")
                    return end(.cancelled, from: index + 1)
                }
                let reason = gate.refused.map(Self.left) ?? error.localizedDescription
                states[index] = .failed(reason)
                record(step, "Stopped. \(reason)")
                return end(.stopped(reason), from: index + 1)
            }
        }
        end(.finished, from: plan.steps.count)
    }

    private func end(_ outcome: Outcome, from index: Int) {
        for later in index..<states.count { states[later] = .skipped }
        self.outcome = outcome
    }

    private func record(_ step: AutomationStep, _ outcome: String) {
        log.record(ActivityEntry(run: id, time: .now, step: step.kind.rawValue, target: step.target, outcome: outcome))
    }

    private static func left(_ url: URL) -> String {
        "The page tried to go to \(SiteOrigin(url)?.description ?? "another kind of address"), or to save a file, which the plan does not include."
    }

    private func inside() throws {
        if let refused = gate.refused { throw Refusal(Self.left(refused)) }
        guard let url = host.automationURL, url.absoluteString != "about:blank" else { throw Refusal("No page is open.") }
        guard gate.allows(url) else { throw Refusal(Self.left(url)) }
        try Task.checkCancellation()
    }

    private func ask(_ index: Int, _ reason: String, _ facts: [Approval.Fact]) async throws {
        try Task.checkCancellation()
        states[index] = .needsApproval
        let allowed = await withCheckedContinuation { continuation in
            answer = continuation
            approval = Approval(step: index, reason: reason, facts: facts)
        }
        guard allowed else { throw Declined() }
        states[index] = .running
    }

    private func perform(_ step: AutomationStep, _ index: Int) async throws -> String {
        let host = host, actions = PageActions(host: host)
        switch step {
        case .open(let url):
            guard gate.allows(url) else { throw Refusal(Self.left(url)) }
            if let from = SiteOrigin(host.automationURL), let to = SiteOrigin(url), from != to {
                try await ask(index, "This moves to another site.", [.init(name: "From", value: from.description), .init(name: "To", value: url.absoluteString)])
            }
            try await timed { try await host.automationOpen(url) }
            return "Opened"
        case .wait(let seconds):
            try await Task.sleep(for: .seconds(seconds))
            return "Waited"
        case .scroll(let pages):
            try await timed { try await host.automationScroll(pages) }
            return "Scrolled"
        case .read:
            let document = try await timed { try await host.automationDocument() }
            results.append((index, .document(document)))
            return "Read \(document.passages.count) passages"
        case .table(let number):
            let document = try await timed { try await host.automationDocument() }
            let url = URL(string: document.source) ?? URL(string: "about:blank")!
            let tables = DataTable.tables(in: document, offer: ContextOffer(id: "run", title: document.title, url: url, profile: "", profileName: ""))
            guard tables.indices.contains(number - 1) else { throw Refusal("The page has \(tables.count) tables.") }
            results.append((index, .table(tables[number - 1])))
            return "Extracted \(tables[number - 1].rows.count) rows"
        case .click, .fill, .select, .submit:
            return try await act(step, index, actions)
        }
    }

    private func act(_ step: AutomationStep, _ index: Int, _ actions: PageActions) async throws -> String {
        let element = try actions.find(step)
        if let reason = element.refusal { throw Refusal(reason) }
        if let destination = element.destination, !gate.allows(destination) {
            throw Refusal("“\(element.label)” leads to \(SiteOrigin(destination)?.description ?? "another kind of address"), which the plan does not include.")
        }
        let reason = Self.consequence(step, element, page: host.automationURL)
        if let reason {
            try await ask(index, reason, Self.facts(step, element))
            try inside()
        }
        // Bloodletter follows links in place. Recheck the element after every
        // approval, including links that request a new window.
        try await timed { try await actions.act(step, on: element) }
        let done = switch step.kind { case .fill: "Typed"; case .select: "Chosen"; case .submit: "Submitted"; default: "Clicked" }
        return reason == nil ? done : "Approved. \(done)"
    }

    static func consequence(_ step: AutomationStep, _ element: PageActions.Element, page: URL?) -> String? {
        let words = /\b(buy|purchase|pay|order|checkout|check out|delete|remove|erase|send|submit|post|publish|share|confirm|transfer|donate|subscribe|unsubscribe|sign|log|book|reserve|apply|accept|agree|cancel|close account|install|download)\b/
        switch step.kind {
        case .fill: return "This types into the page."
        case .submit: return "This submits a form."
        case .click:
            if element.submits { return "This submits a form." }
            if element.label.lowercased().contains(words) { return "This control may have a lasting effect." }
            if let destination = element.destination { return SiteOrigin(destination) == SiteOrigin(page) ? nil : "This moves to another site." }
            return element.discloses ? nil : "Ichor can’t tell what this control does."
        default: return nil
        }
    }

    private static func facts(_ step: AutomationStep, _ element: PageActions.Element) -> [Approval.Fact] {
        var facts = [Approval.Fact(name: element.role.capitalized, value: element.label + (element.hiddenLabel ? " (label not shown on the page)" : ""))]
        facts.append(.init(name: "Page", value: element.page))
        if let destination = element.destination { facts.append(.init(name: "Goes to", value: destination.absoluteString)) }
        if let method = element.method { facts.append(.init(name: "Method", value: method)) }
        if case .fill(_, let value) = step {
            facts.append(.init(name: "Value", value: value))
            if !element.value.isEmpty { facts.append(.init(name: "Replaces", value: element.value)) }
        }
        facts += element.fields.map { .init(name: "“\($0.label)”", value: $0.value.isEmpty ? "(empty)" : $0.value) }
        if element.unlisted > 0 { facts.append(.init(name: "Not listed", value: "\(element.unlisted) more field\(element.unlisted == 1 ? "" : "s"). Look at the page before you allow this.")) }
        if element.concealed > 0 { facts.append(.init(name: "Also sent", value: "\(element.concealed) hidden field\(element.concealed == 1 ? "" : "s") set by the page")) }
        return facts
    }

    private func timed<T: Sendable>(_ work: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
        let limit = limit
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask { try await Task.sleep(for: limit); throw Refusal("The step took too long.") }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}

extension WebPage {
    var automationGate: AutomationGate? {
        get { navigationGate as? AutomationGate }
        set { navigationGate = newValue }
    }
}
