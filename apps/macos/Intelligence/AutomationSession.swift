import BloodletterWeb
import Foundation
import IchorCore
import Observation

/// A step while the user is still typing it.
struct StepDraft: Identifiable, Equatable {
    let id = UUID()
    var kind: AutomationStep.Kind
    /// An address, a label or a number.
    var first = ""
    /// A value or an option.
    var second = ""

    init(_ kind: AutomationStep.Kind) {
        self.kind = kind
        if [.wait, .scroll, .table].contains(kind) { first = "1" }
    }

    init(_ step: AutomationStep) {
        kind = step.kind
        switch step {
        case .open(let url): first = url.absoluteString
        case .wait(let number), .scroll(let number), .table(let number): first = String(number)
        case .read: break
        case .click(let label), .submit(let label): first = label
        case .fill(let label, let value): (first, second) = (label, value)
        case .select(let label, let option): (first, second) = (label, option)
        }
    }

    func step() throws -> AutomationStep {
        func number() throws -> Int {
            guard let value = Int(first.trimmingCharacters(in: .whitespaces)) else { throw Refusal("“\(first)” is not a number.") }
            return value
        }
        switch kind {
        case .open:
            guard let url = URL(string: first.trimmingCharacters(in: .whitespaces)), url.scheme != nil else { throw Refusal("“\(first)” is not a full address.") }
            return .open(url)
        case .wait: return .wait(seconds: try number())
        case .scroll: return .scroll(pages: try number())
        case .read: return .read
        case .table: return .table(number: try number())
        case .click: return .click(label: first)
        case .fill: return .fill(label: first, value: second)
        case .select: return .select(label: first, option: second)
        case .submit: return .submit(label: first)
        }
    }
}

@MainActor @Observable final class AutomationSession {
    enum Phase { case editing, preparing, review(ReviewedRequest), sending(ReviewedRequest), plan(AutomationPlan), run(AutomationRun) }

    let host: () -> (any AutomationHost)?
    let log: any ActivityLog
    let helper: ProviderHelper

    var title = ""
    /// One site on each line.
    var sites = ""
    var steps: [StepDraft] = []
    var goal = ""
    var provider = AIProvider.claude
    private(set) var phase = Phase.editing { didSet { changed() } }
    private(set) var revision = UUID()
    @ObservationIgnored var onChange: (() -> Void)?
    private(set) var failure: String?
    private(set) var hasKey = true
    private(set) var history: [ActivityEntry] = []
    private var work: Task<Void, Never>?

    private func changed() {
        revision = UUID()
        onChange?()
    }

    init(host: @escaping () -> (any AutomationHost)?, log: any ActivityLog, helper: ProviderHelper) {
        self.host = host
        self.log = log
        self.helper = helper
    }

    private func named() throws -> [SiteOrigin] {
        try sites.split(whereSeparator: { $0.isNewline || $0 == "," }).map {
            guard let site = SiteOrigin(typed: String($0)) else { throw Refusal("“\($0)” is not a site address.") }
            return site
        }
    }

    func check() {
        failure = nil
        do {
            phase = .plan(try AutomationPlan(title: title, sites: named(), steps: steps.enumerated().map { index, step in
                do { return try step.step() } catch { throw Refusal("Step \(index + 1): \(error.localizedDescription)") }
            }))
        } catch { failure = error.localizedDescription }
    }

    /// Asks a provider for a plan. Its answer fills the editor. It never starts a run.
    func propose() {
        start(.preparing) {
            let request = try ContextDraft(profile: "").seal(task: .plan, question: self.goal, sites: try self.named(), provider: self.provider)
            let reviewed = try await self.helper.compose(request)
            try Task.checkCancellation()
            self.hasKey = self.helper.keys.place(of: self.provider) != nil
            self.phase = .review(reviewed)
        }
    }

    func send() {
        guard case .review(let reviewed) = phase else { return }
        start(.sending(reviewed)) {
            let reply = try await self.helper.deliver(reviewed)
            self.log.record(ActivityEntry(run: UUID(), time: .now, step: "request", target: "\(reviewed.request.provider.name), plan proposal, \(reviewed.body.count) bytes",
                                          outcome: "\(reply.outcome.rawValue.capitalized). \(reply.inputTokens) tokens in, \(reply.outputTokens) out"))
            guard reply.outcome == .complete else { throw Refusal("\(reviewed.request.provider.name) did not finish a plan.") }
            let plan = try AutomationPlan(proposal: reply.text, sites: reviewed.request.sites)
            self.title = plan.title
            self.steps = plan.steps.map(StepDraft.init)
            self.phase = .plan(plan)
        }
    }

    /// Call only from the button under the full plan.
    func approve() {
        guard case .plan(let plan) = phase else { return }
        guard let host = host() else { failure = "Open a tab first."; return }
        failure = nil
        let run = AutomationRun(plan.approved(), host: host, log: log)
        run.onChange = { [weak self] in self?.changed() }
        phase = .run(run)
        run.start()
    }

    func edit() {
        if case .run(let run) = phase { run.cancel() }
        failure = nil
        phase = .editing
    }

    func cancel() {
        work?.cancel()
        if case .run(let run) = phase { run.cancel() }
    }

    func saveKey(_ key: String) {
        do { try helper.keys.save(key, for: provider); failure = nil } catch { failure = error.localizedDescription }
        hasKey = helper.keys.place(of: provider) != nil
    }

    func loadHistory() async { history = await log.recent(limit: 200) }

    private func start(_ next: Phase, _ body: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        phase = next
        failure = nil
        work = Task {
            defer { work = nil }
            do { try await body() } catch {
                phase = .editing
                failure = error is CancellationError ? "Cancelled." : error.localizedDescription
            }
        }
    }

    func finish() async { await work?.value }
}
