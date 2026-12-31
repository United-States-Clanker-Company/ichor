import BloodletterWeb
import Foundation
import IchorCore

/// Why Ichor would not do something. The text is shown to the user.
struct Refusal: LocalizedError, Equatable, Sendable {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

/// A page the user could choose. It carries no page text.
struct ContextOffer: Sendable, Equatable, Identifiable {
    enum Kind: Sendable, Equatable { case tab, saved(Date) }
    /// The host's own name for this tab or saved version.
    let id: String
    let title: String
    let url: URL
    let profile: String
    let profileName: String
    var isPrivate = false
    var kind = Kind.tab
}

struct ContextPassage: Sendable, Equatable, Identifiable {
    let id: String
    let kind: String
    let text: String
    var note: String?

    init(_ passage: PageDocument.Passage, note: String? = nil) {
        id = passage.id
        kind = passage.kind.rawValue
        text = passage.text
        self.note = note
    }
}

/// One page and only the passages the user ticked. Unticked text never enters this type.
struct ContextSource: Sendable, Equatable, Identifiable {
    let id: String
    let offer: ContextOffer
    let title: String
    let revision: String
    let captured: Date
    let available: Int
    let passages: [ContextPassage]

    /// What a provider sees as the address. A query or fragment can hold a token or a private search.
    var address: String { offer.url.sharedAddress }
    var bytes: Int { passages.reduce(0) { $0 + $1.text.utf8.count } }

    fileprivate func keeping(_ kept: [ContextPassage]) -> ContextSource {
        ContextSource(id: id, offer: offer, title: title, revision: revision, captured: captured,
                      available: available, passages: kept)
    }
}

extension URL {
    /// What history would keep, without any query or fragment. A path can carry a token too, and `KeptAddress` drops those.
    var sharedAddress: String {
        guard ["http", "https"].contains(scheme?.lowercased()), let kept = KeptAddress(self),
              var parts = URLComponents(url: kept.url, resolvingAgainstBaseURL: true) else { return "Local file" }
        parts.query = nil
        parts.fragment = nil
        let address = parts.string ?? ""
        return address.utf8.count <= 2048 ? address : "\(parts.scheme ?? "https")://\(kept.host)"
    }
}

/// Something the user must agree to before a source may leave.
enum ContextConsent: Sendable, Hashable {
    case otherProfile, privateWindow
    /// The page changed after its passages were chosen. Agreement covers only this newer revision.
    case stale(current: String)
}

enum AITask: String, Sendable, CaseIterable { case question, compare, extract, changes, report, plan }

/// A sealed request. Nothing in it can change, so what was reviewed is what is sent.
struct ContextRequest: Sendable, Equatable {
    struct LeftOut: Sendable, Equatable { let source: String; let passages: [String] }

    let task: AITask
    let question: String
    let columns: [String]
    let sites: [SiteOrigin]
    let sources: [ContextSource]
    let leftOut: [LeftOut]
    let provider: AIProvider
    let model: String?

    /// The passage a citation names, if it was sent.
    func passage(_ source: String, _ passage: String) -> (ContextSource, ContextPassage)? {
        guard let source = sources.first(where: { $0.id == source }),
              let passage = source.passages.first(where: { $0.id == passage }) else { return nil }
        return (source, passage)
    }

    func payload() throws -> Data {
        struct Passage: Encodable { let id, kind, text: String; let note: String? }
        struct Source: Encodable { let id, title, address, captured: String; let omitted: Int; let passages: [Passage] }
        struct Payload: Encodable {
            let version = 1
            let task, question: String
            let model: String?
            let columns, origins: [String]?
            let sources: [Source]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Payload(
            task: task.rawValue, question: question, model: model, columns: columns.isEmpty ? nil : columns,
            origins: sites.isEmpty ? nil : sites.map(\.description),
            sources: sources.map { source in
                Source(id: source.id, title: source.title, address: source.address,
                       captured: source.captured.formatted(.iso8601),
                       omitted: leftOut.first { $0.source == source.id }?.passages.count ?? 0,
                       passages: source.passages.map { Passage(id: $0.id, kind: $0.kind, text: $0.text, note: $0.note) })
            }))
    }
}

/// The user's selection while they are still choosing.
struct ContextDraft: Sendable, Equatable {
    static let sourceLimit = 32, questionLimit = 8192

    /// The profile of the window the request is made in.
    let profile: String
    private(set) var sources: [ContextSource] = []
    private var consents: [String: Set<ContextConsent>] = [:]
    private var current: [String: String] = [:]
    private var next = 1

    init(profile: String) { self.profile = profile }

    @discardableResult
    mutating func add(_ offer: ContextOffer, _ document: PageDocument, passages chosen: Set<String>,
                      notes: [String: String] = [:]) throws -> String {
        guard !sources.contains(where: { $0.offer.id == offer.id }) else { throw Refusal("That page is already a source.") }
        guard sources.count < Self.sourceLimit else { throw Refusal("A request can hold \(Self.sourceLimit) sources.") }
        let id = "S\(next)"
        next += 1
        sources.append(Self.source(id, offer, document, chosen, notes))
        return id
    }

    /// Replaces the selection. The document is the one shown to the user, so this also refreshes a stale source.
    mutating func select(_ chosen: Set<String>, from document: PageDocument, in id: String) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index] = Self.source(id, sources[index].offer, document, chosen, [:])
        if current[id] == sources[index].revision { current[id] = nil }
    }

    mutating func remove(_ id: String) {
        sources.removeAll { $0.id == id }
        consents[id] = nil
        current[id] = nil
    }

    /// Records what the page holds now, so a selection made from older text is noticed.
    mutating func note(current revision: String, for id: String) { current[id] = revision }

    mutating func agree(_ consent: ContextConsent, for id: String) { consents[id, default: []].insert(consent) }
    mutating func withdraw(_ consent: ContextConsent, for id: String) { consents[id]?.remove(consent) }

    func needs(_ source: ContextSource) -> [ContextConsent] {
        var list: [ContextConsent] = []
        if source.offer.profile != profile { list.append(.otherProfile) }
        if source.offer.isPrivate { list.append(.privateWindow) }
        if let now = current[source.id], now != source.revision { list.append(.stale(current: now)) }
        return list
    }

    func open(_ source: ContextSource) -> [ContextConsent] {
        needs(source).filter { !(consents[source.id] ?? []).contains($0) }
    }

    func seal(task: AITask, question: String, columns: [String] = [], sites: [SiteOrigin] = [],
              provider: AIProvider, model: String? = nil, budget: ContextBudget = ContextBudget()) throws -> ContextRequest {
        let question = question.withoutControls.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw Refusal("Write a question first.") }
        guard question.utf8.count <= Self.questionLimit else { throw Refusal("Questions can be up to 8 KB.") }
        let chosen = sources.filter { !$0.passages.isEmpty }
        guard !chosen.isEmpty || task == .plan else { throw Refusal("Choose at least one passage.") }
        guard task != .compare || chosen.count > 1 else { throw Refusal("Choose at least two pages to compare.") }
        for source in chosen {
            switch open(source).first {
            case .otherProfile: throw Refusal("\(source.id) is from the profile \(source.offer.profileName). Confirm that you want to include it.")
            case .privateWindow: throw Refusal("\(source.id) is from a private window. Confirm that you want to share it.")
            case .stale: throw Refusal("\(source.id) changed after you chose its passages. Refresh it, or confirm the earlier text.")
            case nil: break
            }
        }
        let columns = columns.map { $0.withoutControls.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard task != .extract || (1...32).contains(columns.count) else { throw Refusal("Name 1 to 32 fields to extract.") }
        guard columns.allSatisfy({ $0.utf8.count <= 200 }) else { throw Refusal("Field names can be up to 200 bytes.") }
        guard task != .plan || (1...16).contains(sites.count) else { throw Refusal("Name 1 to 16 sites the plan may use.") }
        let (kept, left) = budget.fit(chosen)
        return ContextRequest(task: task, question: question, columns: task == .extract ? columns : [],
                              sites: task == .plan ? sites : [], sources: kept, leftOut: left, provider: provider, model: model)
    }

    private static func source(_ id: String, _ offer: ContextOffer, _ document: PageDocument, _ chosen: Set<String>,
                               _ notes: [String: String]) -> ContextSource {
        let all = document.passages
        // An untitled page can have its full address, including a token, as its fallback title.
        let title = PageDocument.keptTitle(document.title.replacingOccurrences(of: offer.url.absoluteString, with: offer.url.sharedAddress))
        return ContextSource(id: id, offer: offer, title: String(title.prefix(300)), revision: document.revision,
                             captured: Date(timeIntervalSince1970: document.captured), available: all.count,
                             passages: all.filter { chosen.contains($0.id) }.map { ContextPassage($0, note: notes[$0.id]) })
    }
}

/// Fits whole passages into a limit. The same selection always gives the same result, and
/// anything left out is named. A passage is never cut.
struct ContextBudget: Sendable, Equatable {
    var bytes = 400_000, passages = 4000

    /// Bytes this passage takes in the document handed to the helper.
    static func cost(_ passage: ContextPassage) -> Int {
        passage.text.utf8.reduce(96) { $0 + ([34, 92, 10, 9].contains($1) ? 2 : 1) }
    }

    func fit(_ sources: [ContextSource]) -> ([ContextSource], [ContextRequest.LeftOut]) {
        let costs = sources.map { $0.passages.map(Self.cost) }
        // Short pages keep everything. Long pages divide what remains equally.
        var shares = [Int](repeating: 0, count: sources.count), spare = bytes
        let order = sources.indices.sorted { (costs[$0].reduce(0, +), $0) < (costs[$1].reduce(0, +), $1) }
        for (done, index) in order.enumerated() {
            shares[index] = min(costs[index].reduce(0, +), spare / (order.count - done))
            spare -= shares[index]
        }
        var kept = sources.map { Set<String>(minimumCapacity: $0.passages.count) }
        var used = 0, count = 0
        func take(_ index: Int, _ limit: Int) {
            var room = limit
            for (passage, cost) in zip(sources[index].passages, costs[index])
            where cost <= room && count < passages && !kept[index].contains(passage.id) {
                kept[index].insert(passage.id)
                room -= cost
                used += cost
                count += 1
            }
        }
        for index in sources.indices { take(index, shares[index]) }
        for index in sources.indices { take(index, bytes - used) }
        var result: [ContextSource] = [], left: [ContextRequest.LeftOut] = []
        for (index, source) in sources.enumerated() {
            let inside = source.passages.filter { kept[index].contains($0.id) }
            if !inside.isEmpty { result.append(source.keeping(inside)) }
            let outside = source.passages.filter { !kept[index].contains($0.id) }.map(\.id)
            if !outside.isEmpty { left.append(.init(source: source.id, passages: outside)) }
        }
        return (result, left)
    }
}

extension ContextRequest.LeftOut {
    /// "p4–p9, p12"
    var ranges: String {
        var runs: [(Int, Int)] = []
        for number in passages.compactMap({ Int($0.dropFirst()) }).sorted() {
            if let last = runs.last, last.1 + 1 == number { runs[runs.count - 1].1 = number } else { runs.append((number, number)) }
        }
        return runs.map { $0 == $1 ? "p\($0)" : "p\($0)–p\($1)" }.joined(separator: ", ")
    }
}

extension String {
    var withoutControls: String {
        String(String.UnicodeScalarView(unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || $0.properties.generalCategory != .control
        }))
    }
}
