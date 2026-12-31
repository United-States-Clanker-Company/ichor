import AppKit
import IchorMetal
import IchorUI

@MainActor final class AutomationDrawer {
    let text = ReviewText("auto")
    private weak var owner: AutomationSession?
    private var step = 0
    private var proposing = false
    private var fields: [MetalTextField] = []

    func field(_ id: String?) -> MetalTextField? { fields.first { $0.id == id } }

    func focus(after id: String?, reverse: Bool) -> String? {
        guard !fields.isEmpty else { return nil }
        let index = fields.firstIndex { $0.id == id } ?? -1
        return fields[(index + (reverse ? fields.count - 1 : 1)) % fields.count].id
    }

    func press(_ id: String, session: AutomationSession) {
        guard owner === session else { return }
        if text.press(id, key: session.revision) { return }
        if id == "auto.cancel" { session.cancel(); return }
        switch session.phase {
        case .editing:
            switch id {
            case "auto.provider": session.provider = session.provider == .claude ? .chatgpt : .claude
            case "auto.propose": session.propose()
            case "auto.manual", "auto.ask": proposing.toggle(); session.edit()
            case "auto.check": session.check()
            case "auto.prevStep": step = max(0, step - 1)
            case "auto.nextStep": step = min(step + 1, session.steps.count - 1)
            case "auto.add" where session.steps.count < AutomationPlan.stepLimit:
                step = min(step + 1, session.steps.count)
                session.steps.insert(StepDraft(.open), at: step)
            case "auto.remove" where session.steps.indices.contains(step):
                session.steps.remove(at: step)
                step = max(0, step - 1)
            default:
                guard let kind = AutomationStep.Kind.allCases.first(where: { id == "auto.kind." + $0.rawValue }) else { return }
                if session.steps.isEmpty { session.steps.append(StepDraft(kind)) }
                else if session.steps[step].kind != kind { session.steps[step] = StepDraft(kind) }
            }
        case .preparing, .sending: break
        case .review(let review):
            if id == "auto.back" { text.reset(); session.edit() }
            if id == "auto.send." + review.digest && session.hasKey { session.send() }
        case .plan:
            if id == "auto.edit" { proposing = false; step = 0; session.edit() }
            if id == "auto.approve." + session.revision.uuidString { session.approve() }
        case .run(let run):
            if run.outcome != nil, id == "auto.edit" { proposing = false; step = 0; session.edit() }
            if let question = run.approval {
                if id == "auto.allow." + question.id.uuidString { run.decide(question.id, allow: true) }
                if id == "auto.deny." + question.id.uuidString { run.decide(question.id, allow: false) }
            }
        }
    }

    func draw(in frame: CGRect, controls: ReviewControls, session: AutomationSession) {
        if session !== owner {
            owner = session
            step = 0
            proposing = false
            text.reset()
            fields = []
        }
        let rect = frame.insetBy(dx: 16, dy: 14)
        controls.layer.fillRect(frame, color: .chrome)
        controls.layer.hitTargets.append(HitTarget(frame: frame, kind: .scrollArea(id: "auto.drawer")))
        controls.layer.fillRect(CGRect(x: frame.minX, y: frame.minY, width: 1, height: frame.height), color: .divider)
        let title: String = switch session.phase {
        case .editing: proposing ? "Ask for a plan" : "Automation"
        case .review: "Review proposal request"
        case .plan: "Review plan"
        case .run(let run): run.approval == nil ? "Automation" : "Permission needed"
        default: "Automation"
        }
        controls.label("auto.title", title, CGRect(x: rect.minX, y: rect.minY, width: rect.width - 80, height: 28), color: .white, size: 17)
        controls.button("auto.close", "Close", CGRect(x: rect.maxX - 66, y: rect.minY, width: 66, height: 28))
        let body = CGRect(x: rect.minX, y: rect.minY + 39, width: rect.width, height: rect.height - 39)
        let left = CGRect(x: body.minX, y: body.maxY - 32, width: 135, height: 32)
        let right = CGRect(x: body.maxX - 140, y: body.maxY - 32, width: 140, height: 32)
        let details = CGRect(x: body.minX, y: body.minY, width: body.width, height: body.height - 40)
        if case .editing = session.phase {
            editor(body, controls: controls, session: session)
            return
        }
        fields = []
        switch session.phase {
        case .editing: break
        case .preparing, .sending:
            let status: String = if case .preparing = session.phase { "Preparing locally…" } else { "Sending to \(session.provider.name)…" }
            controls.label("auto.status", status, CGRect(x: body.minX, y: body.minY, width: body.width, height: 25))
            controls.button("auto.cancel", "Stop", left)
        case .review(let review):
            text.review(review, hasKey: session.hasKey, rect: body, controls: controls, key: session.revision)
        case .plan(let plan):
            text.draw(details, controls, key: session.revision) {
                if let failure = session.failure { text.add(failure, .reviewLink) }
                text.add(plan.title, .white)
                text.add("Allowed sites", .secondary)
                for site in plan.sites { text.add(site.description) }
                text.add("Steps in the selected live page or a new tab", .secondary)
                for (index, action) in plan.steps.enumerated() { text.add("\(index + 1).  \(action.description)") }
                text.add("Typing and submitting need your permission again.", .secondary)
            }
            controls.button("auto.edit", "Edit plan", left)
            controls.button("auto.approve." + session.revision.uuidString, "Approve and run", right, accent: true)
        case .run(let run):
            text.draw(details, controls, key: session.revision) { describe(run) }
            if let ask = run.approval {
                controls.button("auto.deny." + ask.id.uuidString, "Decline", left)
                controls.button("auto.allow." + ask.id.uuidString, "Allow once", right, accent: true)
            } else if run.outcome == nil {
                controls.button("auto.cancel", "Stop", left)
            } else {
                controls.button("auto.edit", "Edit plan", left)
            }
        }
    }

    private func editor(_ rect: CGRect, controls: ReviewControls, session: AutomationSession) {
        let x = rect.minX, width = rect.width
        var y = rect.minY
        let previous = fields
        fields = []
        func input(_ name: String, _ hint: String, _ value: String, update: @escaping (String) -> Void) {
            let id = "auto." + name
            let field = previous.first { $0.id == id } ?? MetalTextField(id: id, size: 13)
            field.placeholder = hint
            if field.text != value { field.setText(value) }
            field.onChange = update
            fields.append(field)
            controls.field(field, CGRect(x: x, y: y, width: width, height: 31))
            y += 38
        }
        input("sites", "Allowed sites, separated by commas", session.sites) { [weak session] in session?.sites = $0 }
        let left = CGRect(x: x, y: rect.maxY - 32, width: 144, height: 32)
        let right = CGRect(x: rect.maxX - 148, y: rect.maxY - 32, width: 148, height: 32)
        if proposing {
            input("goal", "What should the plan do?", session.goal) { [weak session] in session?.goal = $0 }
            controls.button("auto.provider", "Provider  ·  \(session.provider.name)", CGRect(x: x, y: y, width: 157, height: 30))
            y += 42
            controls.label("auto.scope", "Only the goal and named sites go into this request.", CGRect(x: x, y: y, width: width, height: 25))
            y += 30
            controls.button("auto.manual", "Write my own", left)
            controls.button("auto.propose", "Review Request", right, accent: true)
        } else {
            input("name", "Plan name", session.title) { [weak session] in session?.title = $0 }
            let count = session.steps.count
            step = min(max(0, count - 1), max(0, step))
            let caption = count == 0 ? "Choose a step" : "Step \(step + 1) of \(count)"
            controls.label("auto.current", caption, CGRect(x: x, y: y, width: 117, height: 28), color: .white)
            let choices = [("prevStep", "Previous", step > 0), ("nextStep", "Next", step + 1 < count),
                           ("add", "Add", count < AutomationPlan.stepLimit), ("remove", "Remove", count > 0)]
            var pos = rect.maxX
            for (key, label, enabled) in choices.reversed() {
                let w: CGFloat = label.count > 5 ? 74 : 53
                pos -= w
                controls.button("auto." + key, label, CGRect(x: pos, y: y, width: w, height: 28), enabled: enabled)
                pos -= 5
            }
            y += 38
            let selected = count > 0 ? session.steps[step] : nil
            let stride = (width + 5) / 5
            for (i, kind) in AutomationStep.Kind.allCases.enumerated() {
                let frame = CGRect(x: x + CGFloat(i % 5) * stride, y: y + CGFloat(i / 5) * 33, width: stride - 5, height: 28)
                controls.button("auto.kind." + kind.rawValue, kind.rawValue.capitalized, frame,
                                accent: selected?.kind == kind, selected: selected?.kind == kind)
            }
            y += 71
            if let draft = selected, draft.kind != .read {
                let hint = switch draft.kind {
                case .open: "Full page address"
                case .wait: "Seconds (1–60)"
                case .scroll: "Screens (1–20, negative for up)"
                case .table: "Table number"
                default: "Visible label of the control"
                }
                input("first", hint, draft.first) { [weak session, step] in
                    guard let session, session.steps.indices.contains(step), session.steps[step].id == draft.id else { return }
                    session.steps[step].first = $0
                }
                if draft.kind == .fill || draft.kind == .select {
                    input("second", draft.kind == .fill ? "Text to enter" : "Option to choose", draft.second) { [weak session, step] in
                        guard let session, session.steps.indices.contains(step), session.steps[step].id == draft.id else { return }
                        session.steps[step].second = $0
                    }
                }
            }
            controls.button("auto.ask", "Ask for a plan", left)
            controls.button("auto.check", "Review plan", right, accent: true)
        }
        if let message = session.failure {
            let rows = max(1, Int((left.minY - y - 5) / 20))
            let lines = DesktopLayer.wrappedLines(message, width: width, size: 13, limit: rows)
            for (index, line) in lines.enumerated() {
                controls.label("auto.failure.\(index)", line, CGRect(x: x, y: y, width: width, height: 20), color: .reviewLink)
                y += 20
            }
        }
    }

    private func describe(_ run: AutomationRun) {
        if let ask = run.approval {
            text.add("Step \(ask.step + 1)  ·  \(ask.reason)", .white)
            for fact in ask.facts {
                text.add(fact.name, .secondary)
                text.add(fact.value)
            }
            return
        }
        switch run.outcome {
        case .finished: text.add("Finished", .white)
        case .stopped(let reason): text.add("Stopped. \(reason)", .reviewLink)
        case .declined: text.add("Declined", .reviewLink)
        case .cancelled: text.add("Cancelled", .secondary)
        case nil: text.add("Running…", .white)
        }
        for (index, state) in run.states.enumerated() {
            let status: String = switch state {
            case .waiting: "Waiting"
            case .running: "Running"
            case .needsApproval: "Waiting for approval"
            case .done(let result), .failed(let result): result
            case .skipped: "Skipped"
            }
            text.add("\(index + 1).  \(run.plan.steps[index].description)  ·  \(status)")
        }
        guard run.outcome != nil else { return }
        for entry in run.results {
            text.add("Step \(entry.step + 1)", .secondary)
            switch entry.result {
            case .document(let page):
                text.add(page.title, .white)
                for passage in page.passages { text.add(passage.text) }
            case .table(let table): text.table(table, citations: false)
            }
        }
    }
}
