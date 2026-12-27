import SwiftUI

/// Write or request a plan, read all of it, approve it, then watch it run.
struct AutomationView: View {
    @State private var session: AutomationSession
    @State private var showsHistory = false
    @Environment(\.accessibilityReduceMotion) private var still

    init(session: AutomationSession) { _session = State(initialValue: session) }

    init(host: @escaping () -> (any AutomationHost)?, log: any ActivityLog, helper: ProviderHelper) {
        self.init(session: AutomationSession(host: host, log: log, helper: helper))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(showsHistory ? "Activity" : "Automation").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(showsHistory ? "Done" : "Activity") {
                    showsHistory.toggle()
                    if showsHistory { Task { await session.loadHistory() } }
                }
            }.padding(12)
            Divider()
            ScrollView {
                Group {
                    if showsHistory { history } else { content }
                }.padding(18).frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .font(.system(size: 13))
        .frame(minWidth: 400, minHeight: 440)
        .background(Color.chrome).tint(.garnet)
        .onDisappear { session.cancel() }
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch session.phase {
            case .editing: editor
            case .preparing: ProgressView("Preparing…").controlSize(.small)
            case .review(let reviewed): pane(reviewed, sending: false)
            case .sending(let reviewed): pane(reviewed, sending: true)
            case .plan(let plan): review(plan)
            case .run(let run): RunView(run: run, edit: session.edit).animation(still ? nil : .easeOut(duration: 0.15), value: run.states)
            }
            if let failure = session.failure { ProblemNotice(failure) }
        }
    }

    private func pane(_ reviewed: ReviewedRequest, sending: Bool) -> some View {
        ReviewPane(reviewed: reviewed, sending: sending, hasKey: session.hasKey, send: session.send, back: session.edit,
                   cancel: session.cancel, saveKey: session.saveKey)
    }

    // MARK: Writing

    private var editor: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Sites this plan may use").foregroundStyle(.secondary)
                TextField("example.com, one on each line", text: $session.sites, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...5).accessibilityLabel("Sites")
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Describe a goal to get a proposed plan, or add steps yourself.").foregroundStyle(.secondary)
                HStack(alignment: .top) {
                    TextField("Goal", text: $session.goal, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...4)
                    Picker("Provider", selection: $session.provider) {
                        ForEach(AIProvider.allCases) { Text($0.name).tag($0) }
                    }.labelsHidden().fixedSize()
                    Button("Review Request", action: session.propose)
                        .disabled(session.goal.trimmingCharacters(in: .whitespaces).isEmpty || session.sites.isEmpty)
                }
            }
            Divider()
            TextField("Plan title", text: $session.title).textFieldStyle(.roundedBorder)
            ForEach($session.steps) { $step in
                StepRow(step: $step, number: (session.steps.firstIndex { $0.id == step.id } ?? 0) + 1, move: { move(step.id, $0) }) {
                    session.steps.removeAll { $0.id == step.id }
                }
            }
            HStack {
                Menu("Add Step") {
                    ForEach(AutomationStep.Kind.allCases, id: \.self) { kind in
                        Button(kind.title) { session.steps.append(StepDraft(kind)) }
                    }
                }.fixedSize()
                Spacer()
                Button("Review Plan", action: session.check).buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction).disabled(session.steps.isEmpty)
            }
        }
    }

    private func move(_ id: UUID, _ by: Int) {
        guard let index = session.steps.firstIndex(where: { $0.id == id }), session.steps.indices.contains(index + by) else { return }
        session.steps.swapAt(index, index + by)
    }

    // MARK: Reading

    private func review(_ plan: AutomationPlan) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: plan.title).font(.system(size: 14, weight: .semibold))
            Text(verbatim: "Can \(plan.kinds.map { $0.title.lowercased() }.joined(separator: ", ")) on \(plan.sites.map(\.description).joined(separator: ", ")). Nothing else.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(Array(plan.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(index + 1)").foregroundStyle(.secondary).monospacedDigit().frame(width: 22, alignment: .trailing)
                    Text(verbatim: step.description).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Typing, submitting, moving to another site and pressing most buttons ask you again when they run. Pages can’t add steps.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Edit", action: session.edit).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Run This Plan", action: session.approve).buttonStyle(.borderedProminent)
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.history.isEmpty { Text("Runs and requests appear here.").foregroundStyle(.secondary) }
            ForEach(session.history) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(entry.time.formatted(date: .abbreviated, time: .standard)).foregroundStyle(.secondary).frame(width: 150, alignment: .leading)
                    Text(entry.step.capitalized).frame(width: 60, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.target)
                        Text(verbatim: entry.outcome).foregroundStyle(.secondary)
                    }.textSelection(.enabled)
                }.accessibilityElement(children: .combine)
            }
        }
    }
}

private struct StepRow: View {
    @Binding var step: StepDraft
    let number: Int
    let move: (Int) -> Void
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("\(number)").foregroundStyle(.secondary).monospacedDigit().frame(width: 22, alignment: .trailing)
            Text(step.kind.title).frame(width: 90, alignment: .leading)
            switch step.kind {
            case .open: field("https://example.com/page", $step.first)
            case .wait: field("Seconds", $step.first)
            case .scroll: field("Screens, negative for up", $step.first)
            case .table: field("Table number", $step.first)
            case .read: Spacer()
            case .click, .submit: field("Label on the control", $step.first)
            case .fill:
                field("Label of the field", $step.first)
                field("Text", $step.second)
            case .select:
                field("Label of the menu", $step.first)
                field("Option", $step.second)
            }
            button("arrow.up", "Move Step Up") { move(-1) }
            button("arrow.down", "Move Step Down") { move(1) }
            button("xmark", "Delete Step", action: delete)
        }
    }

    private func field(_ prompt: String, _ text: Binding<String>) -> some View {
        TextField(prompt, text: text).textFieldStyle(.roundedBorder)
    }

    private func button(_ icon: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 18, height: 20).contentShape(Rectangle()) }
            .buttonStyle(.plain).help(name).accessibilityLabel(name)
    }
}

private struct RunView: View {
    let run: AutomationRun
    let edit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: run.plan.title).font(.system(size: 14, weight: .semibold))
            ForEach(Array(run.plan.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    icon(run.states[index]).frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: step.description).fixedSize(horizontal: false, vertical: true)
                        if let detail = detail(run.states[index]) { Text(verbatim: detail).foregroundStyle(.secondary) }
                    }
                }.accessibilityElement(children: .combine)
                if let approval = run.approval, approval.step == index { ask(approval) }
            }
            ForEach(Array(run.results.enumerated()), id: \.offset) { _, item in
                if case .table(let table) = item.result { DataTableView(table: table) }
                if case .document(let document) = item.result {
                    HStack {
                        Text(verbatim: "\(document.title), \(document.passages.count) passages").lineLimit(1)
                        Spacer()
                        Button("Copy Text") { Sharing.copy(document.passages.map(\.text).joined(separator: "\n\n")) }
                    }
                }
            }
            HStack {
                if let outcome = run.outcome {
                    Text(verbatim: summary(outcome))
                    Spacer()
                    Button("Edit Plan", action: edit)
                } else {
                    Spacer()
                    Button("Stop", action: run.cancel).keyboardShortcut(".", modifiers: .command)
                }
            }
        }
    }

    /// Return does not allow. A person has to choose the button.
    private func ask(_ approval: AutomationRun.Approval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(approval.reason).fontWeight(.semibold)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(Array(approval.facts.enumerated()), id: \.offset) { _, fact in
                    GridRow {
                        Text(verbatim: fact.name).foregroundStyle(.secondary)
                        Text(verbatim: fact.value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Button("Don’t Allow") { run.decide(approval.id, allow: false) }.keyboardShortcut(.cancelAction)
                Button("Allow This Step") { run.decide(approval.id, allow: true) }
            }
        }
        .padding(.leading, 14).padding(.vertical, 4)
        .overlay(alignment: .leading) { Rectangle().fill(Color.garnet).frame(width: 2) }
        .padding(.leading, 28)
    }

    @ViewBuilder private func icon(_ state: AutomationRun.State) -> some View {
        switch state {
        case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary).accessibilityLabel("Waiting")
        case .running: ProgressView().controlSize(.mini).accessibilityLabel("Running")
        case .needsApproval: Image(systemName: "hand.raised").foregroundStyle(Color.garnet).accessibilityLabel("Needs approval")
        case .done: Image(systemName: "checkmark").foregroundStyle(.secondary).accessibilityLabel("Done")
        case .failed: Image(systemName: "xmark").foregroundStyle(Color.garnet).accessibilityLabel("Stopped")
        case .skipped: Image(systemName: "minus").foregroundStyle(.tertiary).accessibilityLabel("Not run")
        }
    }

    private func detail(_ state: AutomationRun.State) -> String? {
        switch state { case .done(let text), .failed(let text): text; default: nil }
    }

    private func summary(_ outcome: AutomationRun.Outcome) -> String {
        switch outcome {
        case .finished: "Finished."
        case .cancelled: "Stopped before the next step."
        case .declined: "Stopped because you didn’t allow a step."
        case .stopped: "Stopped. Later steps did not run."
        }
    }
}

extension AutomationStep.Kind {
    var title: String {
        switch self {
        case .open: "Open"
        case .wait: "Wait"
        case .scroll: "Scroll"
        case .read: "Read page"
        case .table: "Extract table"
        case .click: "Click"
        case .fill: "Type"
        case .select: "Choose"
        case .submit: "Submit"
        }
    }
}
