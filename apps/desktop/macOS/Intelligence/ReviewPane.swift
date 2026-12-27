import AppKit
import SwiftUI

/// Everything that is about to leave: where it goes, each page and passage, and the exact bytes.
struct ReviewPane: View {
    let reviewed: ReviewedRequest
    let sending: Bool
    let hasKey: Bool
    let send: () -> Void
    let back: () -> Void
    let cancel: () -> Void
    let saveKey: (String) -> Void

    @State private var showsBody = false
    @State private var key = ""

    private var request: ContextRequest { reviewed.request }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review request").font(.system(size: 15, weight: .semibold))
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
                row("Goes to", "\(request.provider.name) at \(request.provider.destination)")
                row("Model", reviewed.model)
                row("Size", "\(reviewed.body.count.formatted()) bytes")
                row("Question", request.question)
                if !request.columns.isEmpty { row("Fields", request.columns.joined(separator: ", ")) }
                if !request.sites.isEmpty { row("Sites", request.sites.map(\.description).joined(separator: ", ")) }
            }
            ForEach(request.leftOut, id: \.source) { left in
                ProblemNotice("\(left.source) is too long to send in full. These passages are left out: \(left.ranges).")
            }
            if !request.sources.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(request.sources) { SentSource(source: $0) }
                }
            }
            DisclosureGroup("Exact request, byte for byte", isExpanded: $showsBody) {
                TextPane(text: reviewed.text).frame(height: 260).padding(.top, 6)
            }.font(.system(size: 13))
            if !hasKey {
                HStack {
                    SecureField("\(request.provider.name) API key", text: $key).textFieldStyle(.roundedBorder).onSubmit(store)
                    Button("Save to Keychain", action: store).disabled(key.isEmpty)
                }
            }
            HStack {
                if sending {
                    ProgressView().controlSize(.small)
                    Text("Waiting for \(request.provider.name)…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop", action: cancel).keyboardShortcut(.cancelAction)
                } else {
                    Button("Back", action: back).keyboardShortcut(.cancelAction)
                    Spacer()
                    Text("API charges may apply.").foregroundStyle(.secondary)
                    Button("Send to \(request.provider.name)", action: send).buttonStyle(.borderedProminent).disabled(!hasKey)
                }
            }
        }
        .font(.system(size: 13))
    }

    private func store() {
        saveKey(key)
        key = ""
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(verbatim: value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SentSource: View {
    let source: ContextSource
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(source.passages) { passage in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(passage.id).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .leading)
                        Text(verbatim: passage.text).lineLimit(6).textSelection(.enabled)
                    }
                }
            }.padding(.vertical, 8)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(source.id)  \(source.title)").lineLimit(1)
                Text(verbatim: "\(source.address)  ·  \(source.passages.count) of \(source.available) passages, \(source.bytes.formatted(.byteCount(style: .file)))")
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.padding(.vertical, 6)
        }
        Divider()
    }
}

struct ProblemNotice: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Label { Text(verbatim: text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.garnet)
        }.font(.system(size: 13)).accessibilityElement(children: .combine)
    }
}

/// Selectable text of any length. SwiftUI's own text slows down past a few hundred kilobytes.
struct TextPane: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(Color.ink)
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isRichText = false
        view.drawsBackground = false
        view.usesFindBar = true
        // Addresses in the request are data. They stay plain text.
        view.isAutomaticLinkDetectionEnabled = false
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.layoutManager?.allowsNonContiguousLayout = true
        view.setAccessibilityLabel("Exact request")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }
}

@MainActor enum Sharing {
    /// Saves where the user chooses.
    static func save(_ data: Data, as name: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url, options: .atomic) } catch { NSAlert(error: error).runModal() }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
