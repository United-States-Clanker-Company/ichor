import SwiftUI

struct Assistant: View {
    let frame: Frame
    let renderer: Renderer

    private enum Reply {
        case preview(String), answer(String), failed(String)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var provider = "chatgpt"
    @State private var question = ""
    @State private var reply: Reply?
    @State private var request: Task<Void, Never>?

    private var name: String { provider == "chatgpt" ? "ChatGPT" : "Claude" }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Ask about this page", systemImage: "sparkles").font(.title2.bold())
                Spacer()
                Text(frame.page.url.lastPathComponent).foregroundStyle(.secondary).lineLimit(1)
            }
            Group {
                Picker("Provider", selection: $provider) {
                    Text("ChatGPT").tag("chatgpt")
                    Text("Claude").tag("claude")
                }.pickerStyle(.segmented).labelsHidden()
                TextField("Ask a question…", text: $question, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...5)
            }
            .disabled(request != nil)
            .onChange(of: question) { reply = nil }
            .onChange(of: provider) { reply = nil }
            Text("Preview stays on this Mac. Sending shares your question and text from the full rendered page with \(name), including content below the fold. API charges may apply.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let reply {
                switch reply {
                case .preview(let body): result("Request preview", body, code: true)
                case .answer(let answer): result("Response from \(name)", answer, code: false)
                case .failed(let reason): result("Request failed", reason, code: false)
                }
            }
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if request != nil {
                    ProgressView().controlSize(.small)
                } else if case .preview = reply {
                    Button("Send to \(name)") { submit(send: true) }.buttonStyle(.borderedProminent)
                } else {
                    Button("Preview Request") { submit(send: false) }.keyboardShortcut(.defaultAction)
                        .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(24).frame(width: 500)
        .onDisappear { request?.cancel() }
    }

    private func result(_ title: String, _ text: String, code: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            ScrollView {
                Text(verbatim: text).textSelection(.enabled).font(code ? .system(.caption, design: .monospaced) : .body)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .frame(height: 170)
            .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func submit(send: Bool) {
        request = Task {
            defer { request = nil }
            do {
                let text = try await renderer.ask(frame.page.bytes, width: frame.image.width, provider: provider,
                                                  question: question, send: send)
                reply = send ? .answer(text) : .preview(text)
            } catch { reply = .failed(error.localizedDescription) }
        }
    }
}
