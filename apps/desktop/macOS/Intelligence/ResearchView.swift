import SwiftUI

/// Ask, compare, report or extract from the pages the user ticks.
struct ResearchView: View {
    @State private var session: ResearchSession
    @State private var offers: [ContextOffer] = []
    @State private var expanded: Set<ContextOffer.ID> = []
    /// Reads saved versions before the list is shown.
    var refresh: () async -> Void = {}

    init(host: ResearchHost, helper: ProviderHelper) {
        _session = State(initialValue: ResearchSession(host: host, helper: helper))
    }

    /// For a host that keeps the session while the view is hidden.
    init(session: ResearchSession, refresh: @escaping () async -> Void = {}) {
        _session = State(initialValue: session)
        self.refresh = refresh
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Task", selection: $session.job) {
                ForEach(ResearchSession.Job.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().disabled(session.busy).padding(12)
            Divider()
            HStack(spacing: 0) {
                pages.frame(width: 290)
                Divider()
                ScrollView { main.padding(18).frame(maxWidth: .infinity, alignment: .topLeading) }
            }
        }
        .font(.system(size: 13))
        .frame(minWidth: 720, minHeight: 480)
        .background(Color.chrome).tint(.garnet)
        .task { offers = session.host.offers(); await refresh(); offers = session.host.offers() }
        .onDisappear { session.cancel() }
    }

    // MARK: Pages

    private var pages: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(session.job == .changes ? "Versions" : "Pages").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button { offers = session.host.offers() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).help("Refresh List").accessibilityLabel("Refresh List")
            }.padding(12)
            if offers.isEmpty {
                Text("Open a web page to use it here.").foregroundStyle(.secondary).padding(.horizontal, 12)
                Spacer()
            } else if session.job == .changes {
                versions
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        group("This profile", offers.filter { $0.profile == session.host.profile && !$0.isPrivate })
                        group("Private windows", offers.filter(\.isPrivate))
                        group("Other profiles", offers.filter { $0.profile != session.host.profile && !$0.isPrivate })
                    }
                }.disabled(session.busy)
            }
        }
    }

    @ViewBuilder private func group(_ name: String, _ list: [ContextOffer]) -> some View {
        if !list.isEmpty {
            Text(name).font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 6)
            ForEach(list) { page($0) }
        }
    }

    @ViewBuilder private func page(_ offer: ContextOffer) -> some View {
        let source = session.source(for: offer)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Toggle(isOn: Binding(get: { source != nil }, set: { _ in Task { await session.toggle(offer) } })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: offer.title).lineLimit(1)
                        Text(verbatim: detail(offer, source)).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                    }
                }.toggleStyle(.checkbox)
                Spacer(minLength: 0)
                if session.loading.contains(offer.id) {
                    ProgressView().controlSize(.small)
                } else if source != nil {
                    Button { expanded.formSymmetricDifference([offer.id]) } label: {
                        Image(systemName: expanded.contains(offer.id) ? "chevron.up" : "chevron.down").frame(width: 20, height: 20).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Choose Passages").accessibilityLabel("Choose passages from \(offer.title)")
                }
            }
            if let source {
                ForEach(session.draft.needs(source), id: \.self) { consent($0, source) }
                if expanded.contains(offer.id) { passages(source) }
            }
        }.padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func detail(_ offer: ContextOffer, _ source: ContextSource?) -> String {
        var parts = [offer.url.host() ?? "Local file"]
        if offer.profile != session.host.profile { parts.append(offer.profileName) }
        if case .saved(let date) = offer.kind { parts.append("saved \(date.formatted(date: .abbreviated, time: .shortened))") }
        if let source {
            parts.append("\(source.id), \(source.passages.count) of \(source.available) passages")
            parts.append(source.bytes.formatted(.byteCount(style: .file)))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func consent(_ consent: ContextConsent, _ source: ContextSource) -> some View {
        let agreed = Binding(get: { !session.draft.open(source).contains(consent) }, set: { session.agree(consent, source, $0) })
        switch consent {
        case .otherProfile: Toggle("Include this page from \(source.offer.profileName)", isOn: agreed)
        case .privateWindow: Toggle("Share this page from a private window", isOn: agreed)
        case .stale(let current):
            VStack(alignment: .leading, spacing: 4) {
                ProblemNotice(current == "unavailable" ? "Ichor can’t check whether this page changed." : "This page changed after you chose it.")
                HStack {
                    Button("Refresh") { Task { await session.refresh(source) } }
                    Toggle("Use the earlier text", isOn: agreed)
                }
            }
        }
    }

    private func passages(_ source: ContextSource) -> some View {
        let all = session.documents[source.offer.id]?.passages ?? []
        let chosen = Set(source.passages.map(\.id))
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("All") { session.choose(Set(all.map(\.id)), in: source) }
                Button("None") { session.choose([], in: source) }
            }.controlSize(.small)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(all) { passage in
                        Toggle(isOn: Binding(get: { chosen.contains(passage.id) }, set: {
                            session.choose($0 ? chosen.union([passage.id]) : chosen.subtracting([passage.id]), in: source)
                        })) {
                            Text(verbatim: passage.text).font(.system(size: 12)).lineLimit(2)
                        }.toggleStyle(.checkbox).help(passage.text.prefix(600))
                    }
                }
            }.frame(maxHeight: 260)
        }.padding(.leading, 20)
    }

    private var versions: some View {
        VStack(alignment: .leading, spacing: 12) {
            picker("Earlier", $session.earlier)
            picker("Later", $session.later)
            Text("The comparison is made on this Mac. Nothing is sent.").foregroundStyle(.secondary)
            ForEach(session.draft.sources) { source in
                ForEach(session.draft.needs(source), id: \.self) { consent($0, source) }
            }
            Spacer()
        }.padding(.horizontal, 12).disabled(session.busy)
    }

    private func picker(_ name: String, _ choice: Binding<ContextOffer.ID?>) -> some View {
        Picker(name, selection: choice) {
            Text("Choose…").tag(ContextOffer.ID?.none)
            ForEach(offers) { Text(verbatim: "\($0.title), \(detail($0, nil))").tag(Optional($0.id)) }
        }
    }

    // MARK: Request and answer

    @ViewBuilder private var main: some View {
        switch session.phase {
        case .review(let reviewed): review(reviewed, sending: false)
        case .sending(let reviewed): review(reviewed, sending: true)
        case .editing, .preparing:
            VStack(alignment: .leading, spacing: 16) {
                request
                if let failure = session.failure { ProblemNotice(failure) }
                if let answer = session.answer {
                    Divider()
                    result(answer)
                }
            }
        }
    }

    private func review(_ reviewed: ReviewedRequest, sending: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ReviewPane(reviewed: reviewed, sending: sending, hasKey: session.hasKey, send: session.send, back: session.back,
                       cancel: session.cancel, saveKey: session.saveKey)
            if let failure = session.failure { ProblemNotice(failure) }
        }
    }

    private var request: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if session.needsProvider {
                    TextField(prompt, text: $session.question, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(2...6)
                        .accessibilityLabel("Question")
                    if session.job == .extract {
                        TextField("One field on each line, such as Name or Price", text: $session.fields, axis: .vertical)
                            .textFieldStyle(.roundedBorder).lineLimit(3...10).accessibilityLabel("Fields")
                    }
                    HStack(spacing: 12) {
                        Picker("Provider", selection: $session.provider) {
                            ForEach(AIProvider.allCases) { Text($0.name).tag($0) }
                        }.fixedSize()
                        TextField("Default model", text: $session.model).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                            .accessibilityLabel("Model")
                    }
                }
            }.disabled(session.busy)
            HStack {
                if session.phase == .preparing {
                    ProgressView().controlSize(.small)
                    Button("Stop", action: session.cancel).keyboardShortcut(.cancelAction)
                } else if session.job == .tables {
                    Button("Find Tables", action: session.findTables).buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction).disabled(session.draft.sources.isEmpty)
                } else if session.job == .changes && !session.needsProvider {
                    Button("Compare Versions", action: session.compareVersions).buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction).disabled(session.earlier == nil || session.later == nil)
                } else {
                    Button("Review Request", action: session.review).buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction).disabled(!ready)
                    Text("Nothing is sent until you review it.").foregroundStyle(.secondary)
                }
            }
            if session.answer == nil, session.failure == nil, session.phase == .editing { Text(hint).foregroundStyle(.secondary) }
        }
    }

    private var ready: Bool {
        if session.job == .changes, case .changes(let changes) = session.answer { return !changes.changes.isEmpty }
        return !session.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !session.draft.sources.isEmpty
    }

    private var prompt: String {
        switch session.job {
        case .question: "Ask about the pages you ticked"
        case .compare: "What should be compared?"
        case .report: "What should the report answer?"
        case .extract: "Which rows should be found?"
        case .changes: "What changed? (optional)"
        case .tables: ""
        }
    }

    private var hint: String {
        switch session.job {
        case .tables: "Tick pages to pull out their tables. This happens on this Mac. Nothing is sent."
        case .changes: "Choose two versions of a page to see what differs."
        case .compare: "Tick two or more pages."
        default: "Tick the pages to include. Open a page’s list to choose single passages."
        }
    }

    @ViewBuilder private func result(_ answer: ResearchSession.Answer) -> some View {
        switch answer {
        case .reply(let reply, let raw, let request):
            VStack(alignment: .leading, spacing: 12) {
                if raw.outcome == .truncated { ProblemNotice("The reply was cut off at the length limit.") }
                ReplyView(reply: reply, open: session.host.open)
                usage(raw)
                HStack {
                    Button("Copy") { Sharing.copy(reply.markdown(title: request.question, request: request, reply: raw)) }
                    Button("Export…") { Sharing.save(Data(reply.markdown(title: request.question, request: request, reply: raw).utf8), as: "Report.md") }
                }
            }
        case .rows(let table, let raw, _):
            VStack(alignment: .leading, spacing: 12) {
                DataTableView(table: table, open: session.host.open)
                usage(raw)
            }
        case .tables(let tables):
            VStack(alignment: .leading, spacing: 24) {
                if tables.isEmpty { Text("The passages you ticked hold no tables.").foregroundStyle(.secondary) }
                ForEach(Array(tables.enumerated()), id: \.offset) { DataTableView(table: $0.element, open: session.host.open) }
            }
        case .changes(let changes): ChangesView(changes: changes)
        }
    }

    private func usage(_ reply: ProviderReply) -> some View {
        Text("\(reply.model) used \(reply.inputTokens.formatted()) tokens in\(reply.cachedTokens > 0 ? " (\(reply.cachedTokens.formatted()) cached)" : "") and \(reply.outputTokens.formatted()) out. See your provider’s price list for the cost.")
            .font(.system(size: 12)).foregroundStyle(.secondary)
    }
}
