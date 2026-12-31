import AppKit
import IchorCore
import IchorMetal
import IchorUI

/// Only the choice of expanded source and the scroll position belong to the
/// panel. The session owns the selection, agreements and immutable review.
@MainActor final class ResearchPanel {
    let text = ReviewText("research")
    private var expanded: String?

    func reset() { expanded = nil; text.reset() }

    func press(_ id: String, session: ResearchSession) async {
        if id == "research.stop" { session.cancel(); return }
        guard !session.busy else { return }
        if text.press(id, key: session.revision, open: session.host.open) { return }
        if case .review(let request) = session.phase {
            if id == "research.back" { text.reset(); session.back() }
            if id == "research.send." + request.digest && session.hasKey { session.send() }
            return
        }
        guard session.loading.isEmpty else { return }
        let sources = session.draft.sources
        if id == "research.edit" { text.reset(); session.dismissAnswer(); return }
        if id == "research.provider" { session.provider = session.provider == .claude ? .chatgpt : .claude; return }
        if id == "research.review" {
            switch session.job {
            case .tables: session.findTables()
            case .changes where session.answer == nil:
                session.earlier = sources.first?.offer.id
                session.later = sources.count == 2 ? sources.last?.offer.id : nil
                session.compareVersions()
            default: session.review()
            }
            return
        }
        if let job = ResearchSession.Job.allCases.first(where: { id == "research.job." + $0.rawValue }) {
            expanded = nil
            session.job = job
            return
        }
        for source in sources {
            if id == "research.expand." + source.id {
                expanded = expanded == source.id ? nil : source.id
                text.reset()
                return
            }
            if id == "research.refresh." + source.id {
                await session.refresh(source)
                return
            }
            for (index, consent) in session.draft.needs(source).enumerated() where id == "research.consent.\(source.id).\(index).\(session.revision)" {
                session.agree(consent, source, session.draft.open(source).contains(consent))
                return
            }
            guard expanded == source.id, let document = session.documents[source.offer.id] else { continue }
            var chosen = Set(source.passages.map(\.id))
            if id == "research.all." + source.id {
                chosen = chosen.count == source.available ? [] : Set(document.passages.map(\.id))
            } else if let passage = document.passages.first(where: { id == "research.choose.\(source.id).\($0.id)" }) {
                if !chosen.insert(passage.id).inserted { chosen.remove(passage.id) }
            } else { continue }
            session.choose(chosen, in: source)
            text.keepPosition()
            return
        }
    }

    func draw(_ rect: CGRect, controls: ReviewControls, session: ResearchSession, question: MetalTextField, fields: MetalTextField) {
        let x = rect.minX, width = rect.width, bottom = rect.maxY - 32
        func row(_ y: CGFloat, _ height: CGFloat = 32) -> CGRect {
            CGRect(x: x, y: y, width: width, height: height)
        }
        switch session.phase {
        case .review(let review):
            text.review(review, hasKey: session.hasKey, rect: rect, controls: controls, key: session.revision)
            return
        case .preparing, .sending:
            let progress = session.phase == .preparing ? "Preparing locally…" : "Sending to \(session.provider.name)…"
            controls.label("research.status", progress, row(rect.minY))
            controls.button("research.stop", "Stop", CGRect(x: x, y: bottom, width: 86, height: 32))
            return
        case .editing: break
        }
        var y = rect.minY
        if session.answer == nil {
            let jobs = ResearchSession.Job.allCases
            let stride = (width + 4) / CGFloat(jobs.count)
            for (index, job) in jobs.enumerated() {
                controls.button("research.job." + job.rawValue, job.rawValue,
                                CGRect(x: x + CGFloat(index) * stride, y: y, width: stride - 4, height: 29), accent: job == session.job,
                                selected: job == session.job)
            }
            y += 38
            if session.needsProvider {
                controls.field(question, row(y, 38))
                y += 46
            }
            if session.job == .extract {
                controls.field(fields, row(y))
                y += 40
            }
        } else {
            controls.button("research.edit", "Edit selection", CGRect(x: x, y: y, width: 120, height: 30))
            y += 38
        }
        let changes: Bool = if case .changes = session.answer { true } else { false }
        let showActions = session.answer == nil || changes
        let contentBottom = showActions ? bottom - 10 : rect.maxY
        text.draw(row(y, contentBottom - y), controls, key: session.revision) {
            if let failure = session.failure { text.add(failure, .reviewLink) }
            if let answer = session.answer {
                if changes { choices(in: session, consentOnly: true) }
                show(answer)
            } else {
                choices(in: session, consentOnly: false)
            }
        }
        guard showActions else { return }
        if session.needsProvider {
            controls.button("research.provider", "Provider  ·  \(session.provider.name)", CGRect(x: x, y: bottom, width: 155, height: 32))
        }
        let label = session.needsProvider ? "Review Request" : session.job == .tables ? "Show Tables" : "Compare Versions"
        controls.button("research.review", session.loading.isEmpty ? label : "Reading…",
                        CGRect(x: rect.maxX - 154, y: bottom, width: 154, height: 32), accent: true, enabled: session.loading.isEmpty)
    }

    private func choices(in session: ResearchSession, consentOnly: Bool) {
        if !consentOnly {
            switch session.job {
            case .changes: text.add("Choose the earlier page first, then the later version. Comparison stays on this Mac.", .secondary)
            case .tables: text.add("Choose pages to inspect their tables on this Mac.", .secondary)
            default: text.add("Choose pages, then select the passages to include. Review before sending.", .secondary)
            }
        }
        for source in session.draft.sources {
            let id = source.id
            if !consentOnly {
                let counts = "\(source.passages.count) of \(source.available) passages"
                let label = "\(id)  ·  \(source.title)  ·  \(counts)"
                text.add(label, .white)
                text.add(source.address, .secondary)
            }
            if session.needsProvider {
                for (index, consent) in session.draft.needs(source).enumerated() {
                    let label = switch consent {
                    case .otherProfile: "Share \(id) from profile \(source.offer.profileName)"
                    case .privateWindow: "Share \(id) from this private window"
                    case .stale(let current): "Use the earlier text of \(id) (\(current == "unavailable" ? "page unavailable" : "page changed"))"
                    }
                    text.add(label, .reviewLink, id: "research.consent.\(id).\(index).\(session.revision)",
                             checked: !session.draft.open(source).contains(consent))
                    if case .stale = consent, !consentOnly { text.add("Refresh \(id)", .reviewLink, id: "research.refresh." + id) }
                }
            }
            guard !consentOnly, session.job != .changes, let page = session.documents[source.offer.id] else { continue }
            let visible = expanded == id
            text.add(visible ? "Hide passages" : "Choose passages", .reviewLink, id: "research.expand." + id)
            if visible {
                let chosen = Set(source.passages.map(\.id))
                text.add("All passages", id: "research.all." + id, checked: chosen.count == source.available)
                for passage in page.passages {
                    text.add(passage.text, id: "research.choose.\(id).\(passage.id)", checked: chosen.contains(passage.id))
                }
            }
        }
    }

    private func show(_ answer: ResearchSession.Answer) {
        func usage(_ reply: ProviderReply, _ request: ContextRequest) {
            text.add("\(request.provider.name)  ·  \(reply.model)  ·  \(reply.inputTokens) tokens in, \(reply.outputTokens) out", .secondary)
            if reply.outcome == .truncated { text.add("The answer was cut off at the length limit.", .reviewLink) }
        }
        switch answer {
        case .reply(let reply, let info, let request):
            usage(info, request)
            for claim in reply.claims {
                text.add(claim.text)
                if let issue = claim.finding.problem { text.add(issue, .reviewLink) }
                for target in claim.targets { text.cite(target) }
            }
        case .rows(let table, let info, let request):
            usage(info, request)
            text.table(table, citations: true)
        case .tables(let tables):
            if tables.isEmpty { text.add("No tables in the selected passages.") }
            for table in tables { text.table(table, citations: true) }
        case .changes(let changes):
            if changes.isEmpty { text.add("The two versions are identical.") }
            if let titles = changes.titles { text.add("\(titles.before) → \(titles.after)", .white) }
            for change in changes.changes {
                text.add(change.kind.rawValue.capitalized, .reviewLink)
                if let before = change.before { text.add("Before   \(before.text)", .secondary) }
                if let after = change.after { text.add("After   \(after.text)") }
            }
        }
    }
}
