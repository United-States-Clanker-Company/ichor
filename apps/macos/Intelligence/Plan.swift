import BloodletterWeb
import Foundation
import IchorCore

/// A scheme, host and port. Automation permission is granted to these and nothing wider.
struct SiteOrigin: Sendable, Hashable, CustomStringConvertible {
    let scheme, host: String
    let port: Int?

    init?(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty else { return nil }
        self.scheme = scheme
        self.host = host.hasSuffix(".") ? String(host.dropLast()) : host
        port = url.port == (scheme == "https" ? 443 : 80) ? nil : url.port
    }

    /// Reads what a person types: a bare host means HTTPS. Anything beyond an origin is refused.
    init?(typed text: String) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: text.contains("://") ? text : "https://" + text), url.user == nil, url.query == nil,
              url.fragment == nil, ["", "/"].contains(url.path) else { return nil }
        self.init(url)
    }

    var description: String { "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "") }
}

enum AutomationStep: Sendable, Equatable {
    enum Kind: String, Sendable, CaseIterable { case open, wait, scroll, read, table, click, fill, select, submit }

    case open(URL)
    case wait(seconds: Int)
    case scroll(pages: Int)
    case read
    case table(number: Int)
    case click(label: String)
    case fill(label: String, value: String)
    case select(label: String, option: String)
    case submit(label: String)

    var kind: Kind {
        switch self {
        case .open: .open
        case .wait: .wait
        case .scroll: .scroll
        case .read: .read
        case .table: .table
        case .click: .click
        case .fill: .fill
        case .select: .select
        case .submit: .submit
        }
    }

    /// The whole step in words. Nothing the step will do is left out.
    var description: String {
        switch self {
        case .open(let url): "Open \(url.absoluteString)"
        case .wait(let seconds): "Wait \(seconds) second\(seconds == 1 ? "" : "s")"
        case .scroll(let pages): "Scroll \(pages < 0 ? "up" : "down") \(abs(pages)) screen\(abs(pages) == 1 ? "" : "s")"
        case .read: "Read the page"
        case .table(let number): "Extract table \(number)"
        case .click(let label): "Click “\(label)”"
        case .fill(let label, let value): "Type “\(value)” into “\(label)”"
        case .select(let label, let option): "Choose “\(option)” in “\(label)”"
        case .submit(let label): "Submit with “\(label)”"
        }
    }

    /// What the activity record keeps. Typed values and address queries stay out of it.
    var target: String {
        switch self {
        case .open(let url): url.sharedAddress
        case .wait(let seconds): "\(seconds) s"
        case .scroll(let pages): "\(pages) screens"
        case .read: "Page"
        case .table(let number): "Table \(number)"
        case .click(let label), .submit(let label): label
        case .fill(let label, let value): "\(label), \(value.count) characters"
        case .select(let label, let option): "\(label), \(option)"
        }
    }
}

/// Every step a run may take. The runner has no way to add one.
struct AutomationPlan: Sendable, Equatable {
    static let stepLimit = 40

    let title: String
    let sites: [SiteOrigin]
    let steps: [AutomationStep]
    var kinds: [AutomationStep.Kind] { AutomationStep.Kind.allCases.filter { kind in steps.contains { $0.kind == kind } } }

    init(title: String, sites: [SiteOrigin], steps: [AutomationStep]) throws {
        let title = CitedReply.safe(title).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...200).contains(title.count) else { throw Refusal("A plan needs a title of up to 200 characters.") }
        guard (1...16).contains(sites.count) else { throw Refusal("A plan needs 1 to 16 sites.") }
        guard (1...Self.stepLimit).contains(steps.count) else { throw Refusal("A plan needs 1 to \(Self.stepLimit) steps.") }
        for (index, step) in steps.enumerated() {
            if let problem = Self.problem(step, sites) { throw Refusal("Step \(index + 1): \(problem)") }
        }
        self.title = title
        self.sites = sites
        self.steps = steps
    }

    /// Reads a plan the user wrote.
    init(json: Data) throws {
        let root = try Self.object(json)
        guard Set(root.keys) == ["title", "sites", "steps"], let names = root["sites"] as? [String] else {
            throw Refusal("A plan has a title, sites and steps, and nothing else.")
        }
        try self.init(root, sites: names.map {
            guard let site = SiteOrigin(typed: $0) else { throw Refusal("“\($0.prefix(80))” is not a site address.") }
            return site
        })
    }

    /// Reads a plan a provider proposed. The provider cannot name sites. It gets the ones the user gave.
    init(proposal: String, sites: [SiteOrigin]) throws {
        let root = try Self.object(Data(proposal.utf8))
        guard Set(root.keys) == ["title", "steps"] else { throw Refusal("The proposal was not the plan Ichor asked for.") }
        try self.init(root, sites: sites)
    }

    private init(_ root: [String: Any], sites: [SiteOrigin]) throws {
        guard let title = root["title"] as? String, let list = root["steps"] as? [Any] else {
            throw Refusal("A plan needs a title and a list of steps.")
        }
        guard list.count <= Self.stepLimit else { throw Refusal("A plan can have \(Self.stepLimit) steps.") }
        try self.init(title: title, sites: sites, steps: list.enumerated().map { index, item in
            guard let fields = item as? [String: Any], let step = Self.step(fields) else {
                throw Refusal("Step \(index + 1) is not one of the steps Ichor knows.")
            }
            return step
        })
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard data.count <= 262_144, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Refusal("The plan is not valid JSON.")
        }
        return root
    }

    private static func step(_ fields: [String: Any]) -> AutomationStep? {
        guard let name = fields["kind"] as? String, let kind = AutomationStep.Kind(rawValue: name) else { return nil }
        func has(_ keys: Set<String>) -> Bool { Set(fields.keys) == keys.union(["kind"]) }
        func text(_ key: String) -> String? { fields[key] as? String }
        func number(_ key: String) -> Int? {
            guard let value = fields[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            return Int(exactly: value.doubleValue)
        }
        switch kind {
        case .open:
            guard has(["url"]), let url = text("url").flatMap({ URL(string: $0) }) else { return nil }
            return .open(url)
        case .wait: return has(["seconds"]) ? number("seconds").map { .wait(seconds: $0) } : nil
        case .scroll: return has(["pages"]) ? number("pages").map { .scroll(pages: $0) } : nil
        case .read: return has([]) ? .read : nil
        case .table: return has(["number"]) ? number("number").map { .table(number: $0) } : nil
        case .click: return has(["label"]) ? text("label").map { .click(label: $0) } : nil
        case .submit: return has(["label"]) ? text("label").map { .submit(label: $0) } : nil
        case .fill:
            guard has(["label", "value"]), let label = text("label"), let value = text("value") else { return nil }
            return .fill(label: label, value: value)
        case .select:
            guard has(["label", "option"]), let label = text("label"), let option = text("option") else { return nil }
            return .select(label: label, option: option)
        }
    }

    private static func problem(_ step: AutomationStep, _ sites: [SiteOrigin]) -> String? {
        func label(_ text: String) -> String? {
            // A character that cannot be seen could make the reviewed text differ from what runs.
            guard CitedReply.safe(text) == text else { return "Labels and values can’t contain hidden characters." }
            return (1...200).contains(text.trimmingCharacters(in: .whitespaces).count) ? nil : "A label needs 1 to 200 characters."
        }
        switch step {
        case .open(let url):
            guard let origin = SiteOrigin(url), url.user == nil, url.password == nil else { return "Only web addresses can be opened." }
            guard url.absoluteString.utf8.count <= 2048 else { return "That address is too long." }
            return sites.contains(origin) ? nil : "\(origin) is not one of the plan’s sites."
        case .wait(let seconds): return (1...60).contains(seconds) ? nil : "A wait lasts 1 to 60 seconds."
        case .scroll(let pages): return pages != 0 && (-20...20).contains(pages) ? nil : "A scroll covers 1 to 20 screens."
        case .table(let number): return (1...200).contains(number) ? nil : "Tables are numbered from 1."
        case .read: return nil
        case .click(let text), .submit(let text): return label(text)
        case .select(let text, let option): return label(text) ?? label(option)
        case .fill(let text, let value):
            if let problem = label(text) { return problem }
            guard CitedReply.safe(value) == value else { return "Labels and values can’t contain hidden characters." }
            guard value.utf8.count <= 4000 else { return "A value can be up to 4,000 bytes." }
            return SensitiveValue.reason(value)
        }
    }

    func json() -> Data {
        let steps: [[String: Any]] = steps.map { step in
            var fields: [String: Any] = ["kind": step.kind.rawValue]
            switch step {
            case .open(let url): fields["url"] = url.absoluteString
            case .wait(let seconds): fields["seconds"] = seconds
            case .scroll(let pages): fields["pages"] = pages
            case .read: break
            case .table(let number): fields["number"] = number
            case .click(let label), .submit(let label): fields["label"] = label
            case .fill(let label, let value): (fields["label"], fields["value"]) = (label, value)
            case .select(let label, let option): (fields["label"], fields["option"]) = (label, option)
            }
            return fields
        }
        let root: [String: Any] = ["title": title, "sites": sites.map(\.description), "steps": steps]
        return try! JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Call only from the button under the full plan.
    func approved() -> ApprovedPlan { ApprovedPlan(plan: self) }
}

/// A plan the user read and accepted. The runner takes nothing else.
struct ApprovedPlan: Sendable, Equatable {
    let plan: AutomationPlan
    fileprivate init(plan: AutomationPlan) { self.plan = plan }
}

enum SensitiveValue {
    /// Refuses a payment card number whatever field it is meant for.
    static func reason(_ value: String) -> String? {
        for match in value.matches(of: /\d(?:[ -]?\d){12,18}/) {
            let digits = match.output.compactMap(\.wholeNumberValue)
            let sum = digits.reversed().enumerated().reduce(0) { sum, item in
                let double = item.element * (item.offset % 2 == 1 ? 2 : 1)
                return sum + (double > 9 ? double - 9 : double)
            }
            if sum % 10 == 0 { return "That value looks like a payment card number. Ichor won’t type one." }
        }
        return nil
    }
}
