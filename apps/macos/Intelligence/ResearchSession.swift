import BloodletterWeb
import Foundation
import IchorCore
import Observation

/// What the browser supplies to `ResearchView`. No closure is called until the user asks for something.
@MainActor struct ResearchHost {
    /// The profile of the window the view is in.
    var profile: String
    /// Open pages and saved versions, without their text.
    var offers: () -> [ContextOffer]
    /// The document as it is now. Called when a page is ticked and again before anything is sent.
    var document: (ContextOffer) async throws -> PageDocument
    /// Shows the original passage.
    var open: (CitationTarget) -> Void
    var log: any ActivityLog
}

@MainActor @Observable final class ResearchSession {
    enum Job: String, CaseIterable, Identifiable {
        case question = "Ask", compare = "Compare", report = "Report", extract = "Extract", tables = "Tables", changes = "Changes"
        var id: Self { self }
        var task: AITask? {
            switch self {
            case .question: .question
            case .compare: .compare
            case .report: .report
            case .extract: .extract
            case .tables: nil
            case .changes: .changes
            }
        }
    }

    enum Phase: Equatable {
        case editing, preparing, review(ReviewedRequest), sending(ReviewedRequest)
    }

    enum Answer: Equatable {
        case reply(CitedReply, ProviderReply, ContextRequest)
        case rows(DataTable, ProviderReply, ContextRequest)
        case tables([DataTable])
        case changes(PageChanges)
    }

    let host: ResearchHost
    let helper: ProviderHelper

    var job = Job.question {
        didSet {
            guard job != oldValue else { return }
            // Version comparison picks its own sources. They do not carry over to another task, or back.
            if job == .changes || oldValue == .changes { draft = ContextDraft(profile: host.profile); documents = [:] }
            answer = nil
            edited()
        }
    }
    var question = "" { didSet { if question != oldValue { edited() } } }
    /// One field name on each line.
    var fields = "" { didSet { if fields != oldValue { edited() } } }
    var provider = AIProvider.claude { didSet { if provider != oldValue { model = ""; edited() } } }
    /// Empty means the provider's default.
    var model = "" { didSet { if model != oldValue { edited() } } }
    var earlier: ContextOffer.ID? { didSet { if earlier != oldValue { edited(); answer = nil } } }
    var later: ContextOffer.ID? { didSet { if later != oldValue { edited(); answer = nil } } }

    private(set) var draft: ContextDraft { didSet { if draft != oldValue { revision = UUID(); edited() } } }
    private(set) var documents: [ContextOffer.ID: PageDocument] = [:]
    private(set) var loading: Set<ContextOffer.ID> = []
    private(set) var revision = UUID()
    private(set) var phase = Phase.editing { didSet { revision = UUID() } }
    private(set) var answer: Answer? { didSet { revision = UUID() } }
    private(set) var failure: String? { didSet { if failure != oldValue { revision = UUID() } } }
    private(set) var hasKey = true
    private var work: Task<Void, Never>?

    init(host: ResearchHost, helper: ProviderHelper) {
        self.host = host
        self.helper = helper
        draft = ContextDraft(profile: host.profile)
    }

    var busy: Bool {
        switch phase { case .preparing, .sending: true; default: false }
    }

    var needsProvider: Bool {
        switch job {
        case .tables: false
        case .changes: if case .changes = answer { true } else { false }
        default: true
        }
    }

    /// Any edit withdraws the reviewed request. The user must look again before sending.
    private func edited() {
        guard !busy else { return }
        if case .review = phase { phase = .editing }
        failure = nil
    }

    // MARK: Choosing

    func source(for offer: ContextOffer) -> ContextSource? { draft.sources.first { $0.offer.id == offer.id } }

    func toggle(_ offer: ContextOffer) async {
        guard !busy else { return }
        answer = nil
        if let source = source(for: offer) {
            draft.remove(source.id)
            documents[offer.id] = nil
            return
        }
        let requestedJob = job
        guard let document = await load(offer), !busy, job == requestedJob, source(for: offer) == nil else { return }
        attempt { _ = try draft.add(offer, document, passages: Set(document.passages.map(\.id))) }
    }

    func choose(_ passages: Set<String>, in source: ContextSource) {
        guard let document = documents[source.offer.id] else { return }
        draft.select(passages, from: document, in: source.id)
    }

    func agree(_ consent: ContextConsent, _ source: ContextSource, _ yes: Bool) {
        if yes { draft.agree(consent, for: source.id) } else { draft.withdraw(consent, for: source.id) }
    }

    /// Reads the page again and keeps the passages whose text is still there.
    func refresh(_ source: ContextSource) async {
        guard let document = await load(source.offer) else { return }
        let kept = Set(source.passages.map { [$0.kind, $0.text] })
        let chosen = document.passages.filter { kept.contains([$0.kind.rawValue, $0.text]) }.map(\.id)
        draft.select(Set(chosen), from: document, in: source.id)
        if chosen.count < source.passages.count {
            failure = "\(source.passages.count - chosen.count) of the passages you chose in \(source.id) are gone or reworded. Check the selection."
        }
    }

    private func load(_ offer: ContextOffer) async -> PageDocument? {
        guard loading.insert(offer.id).inserted else { return nil }
        defer { loading.remove(offer.id) }
        do {
            let document = try await host.document(offer)
            documents[offer.id] = document
            return document
        } catch {
            failure = "Ichor could not read “\(offer.title)”. \(error.localizedDescription)"
            return nil
        }
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work() } catch { failure = error.localizedDescription }
    }

    // MARK: Without a provider

    func findTables() {
        let tables = draft.sources.flatMap { source in documents[source.offer.id].map { DataTable.tables(in: source, of: $0) } ?? [] }
        answer = .tables(tables)
        failure = nil
    }

    func compareVersions() {
        let offers = host.offers()
        guard let before = offers.first(where: { $0.id == earlier }), let after = offers.first(where: { $0.id == later }),
              before.id != after.id else { failure = "Choose two different versions."; return }
        start {
            let old = try await self.host.document(before), new = try await self.host.document(after)
            try Task.checkCancellation()
            let changes = PageChanges(from: old, to: new)
            var changed = ContextDraft(profile: self.host.profile)
            try changes.add(to: &changed, before: (before, old), after: (after, new))
            self.documents = [before.id: old, after.id: new]
            self.draft = changed
            self.answer = .changes(changes)
            self.phase = .editing
        }
    }

    // MARK: With a provider

    private func seal() throws -> ContextRequest {
        guard let task = job.task else { throw Refusal("This task does not use a provider.") }
        let name = model.trimmingCharacters(in: .whitespaces)
        // The comparison has no question field. Never reuse hidden input from another task.
        return try draft.seal(task: task, question: task == .changes ? "What changed?" : question,
                              columns: fields.components(separatedBy: .newlines), provider: provider, model: name.isEmpty ? nil : name)
    }

    func review() {
        guard needsProvider, loading.isEmpty else { return }
        start {
            try await self.checkForChanges()
            let reviewed = try await self.helper.compose(try self.seal())
            try Task.checkCancellation()
            self.hasKey = self.helper.keys.place(of: self.provider) != nil
            self.phase = .review(reviewed)
        }
    }

    func send() {
        guard case .review(let reviewed) = phase else { return }
        phase = .sending(reviewed)
        start(keeping: true) {
            let run = UUID(), request = reviewed.request
            let target = "\(request.provider.name), \(request.sources.count) sources, \(reviewed.body.count) bytes"
            @MainActor func record(_ outcome: String) {
                self.host.log.record(ActivityEntry(run: run, time: .now, step: "request", target: target, outcome: outcome))
            }
            try await self.checkForChanges()
            guard try self.seal() == request else { throw Refusal("The request changed after you reviewed it. Review it again.") }
            let reply: ProviderReply
            do {
                reply = try await self.helper.deliver(reviewed)
            } catch {
                record(error is CancellationError ? "Cancelled after sending began" : "Failed. \(error.localizedDescription)")
                throw error
            }
            record("\(reply.outcome.rawValue.capitalized). \(reply.inputTokens) tokens in, \(reply.outputTokens) out")
            guard reply.outcome != .declined else {
                throw Refusal("\(request.provider.name) declined this request. It used \(reply.inputTokens) tokens in and \(reply.outputTokens) out.")
            }
            if request.task == .extract {
                guard reply.outcome == .complete else {
                    throw Refusal("The table was cut off at the length limit. Choose fewer passages. It used \(reply.outputTokens) tokens out.")
                }
                self.answer = .rows(try DataTable(reply: reply.text, request: request), reply, request)
            } else {
                self.answer = .reply(try CitedReply(reply.text, request: request), reply, request)
            }
            self.phase = .editing
        }
    }

    /// Stops the transfer. Whatever had already left cannot be recalled.
    func cancel() { work?.cancel() }

    func back() { if case .review = phase { phase = .editing } }

    func dismissAnswer() {
        answer = nil
        failure = nil
    }

    func saveKey(_ key: String) {
        attempt { try helper.keys.save(key, for: provider); failure = nil }
        hasKey = helper.keys.place(of: provider) != nil
    }

    func removeKey() {
        attempt { try helper.keys.delete(provider) }
        hasKey = helper.keys.place(of: provider) != nil
    }

    private func checkForChanges() async throws {
        for source in draft.sources where !source.passages.isEmpty {
            let now = (try? await host.document(source.offer))?.revision ?? "unavailable"
            try Task.checkCancellation()
            draft.note(current: now, for: source.id)
        }
        // Seal reports the first source that needs the user's attention.
        _ = try seal()
    }

    private func start(keeping: Bool = false, _ body: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        if !keeping { phase = .preparing }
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
