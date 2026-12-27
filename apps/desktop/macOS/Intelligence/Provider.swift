import CryptoKit
import Foundation

enum AIProvider: String, Sendable, CaseIterable, Identifiable {
    case chatgpt, claude
    var id: String { rawValue }
    var name: String { self == .chatgpt ? "ChatGPT" : "Claude" }
    var destination: String { self == .chatgpt ? "api.openai.com" : "api.anthropic.com" }
    var keyVariable: String { self == .chatgpt ? "OPENAI_API_KEY" : "ANTHROPIC_API_KEY" }
    fileprivate var modelVariables: [String] {
        let name = self == .chatgpt ? "OPENAI_MODEL" : "CLAUDE_MODEL"
        return ["ICHOR_" + name, "FLINT_" + name]
    }
}

/// The exact bytes the user can inspect, bound to the request they came from and to one provider.
struct ReviewedRequest: Sendable, Equatable {
    let request: ContextRequest
    let body: Data
    let digest: String
    let model: String
    var text: String { String(decoding: body, as: UTF8.self) }

    fileprivate init(_ request: ContextRequest, _ body: Data) throws {
        guard let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let model = fields["model"] as? String else { throw Refusal("The request could not be prepared.") }
        self.request = request
        self.body = body
        self.model = model
        digest = SHA256.hash(data: Data("ichor-request-1\n\(request.provider.rawValue)\n".utf8) + body)
            .map { String(format: "%02x", $0) }.joined()
    }
}

struct ProviderReply: Sendable, Equatable, Decodable {
    enum Outcome: String, Sendable, Decodable { case complete, truncated, declined }
    let outcome: Outcome
    let text: String
    let model: String
    let inputTokens, outputTokens, cachedTokens: Int
}

/// Runs the helper that owns provider formats and the network. Composing gets no key.
struct ProviderHelper: Sendable {
    let executable: URL
    var keys = KeyStore()

    func compose(_ request: ContextRequest) async throws -> ReviewedRequest {
        let environment = ProcessInfo.processInfo.environment.filter { request.provider.modelVariables.contains($0.key) }
        let body = try await run(["compose", request.provider.rawValue], environment, request.payload())
        return try ReviewedRequest(request, body)
    }

    func deliver(_ reviewed: ReviewedRequest) async throws -> ProviderReply {
        let provider = reviewed.request.provider
        guard let key = try keys.key(for: provider) else { throw Refusal("Add a \(provider.name) API key first.") }
        let data = try await run(["deliver", provider.rawValue, reviewed.digest], [provider.keyVariable: key.value], reviewed.body)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let reply = try? decoder.decode(ProviderReply.self, from: data) else {
            throw Refusal("\(provider.name) returned a reply Ichor could not read.")
        }
        return reply
    }

    private func run(_ arguments: [String], _ environment: [String: String], _ source: Data) async throws -> Data {
        let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try Task.checkCancellation()
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { throw Refusal("Ichor’s request helper could not start.") }
        let helper = process.processIdentifier
        return try await withTaskCancellationHandler {
            async let written: Void = blocking {
                let writer = input.fileHandleForWriting
                defer { try? writer.close() }
                _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                // The helper can refuse before it reads everything. Its own message says why.
                try? writer.write(contentsOf: source)
            }
            async let diagnostic = blocking { try errors.fileHandleForReading.readToEnd() ?? Data() }
            let bytes = try await blocking {
                let data = try output.fileHandleForReading.readToEnd() ?? Data()
                exited.wait()
                return data
            }
            try await written
            let reason = String(decoding: try await diagnostic, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            try Task.checkCancellation()
            guard process.terminationStatus == 0 else {
                throw Refusal(reason.isEmpty ? "The request helper stopped unexpectedly." : reason.prefix(1).uppercased() + reason.dropFirst() + ".")
            }
            return bytes
        } onCancel: {
            // The transfer is a child in a group of its own. Hold the helper still so it cannot start one meanwhile.
            guard process.isRunning, kill(helper, SIGSTOP) == 0 else { return }
            var children = [pid_t](repeating: 0, count: 16)
            let count = proc_listchildpids(helper, &children, Int32(children.count * MemoryLayout<pid_t>.size))
            for child in children.prefix(max(0, Int(count))) where child > 0 { kill(child, SIGKILL) }
            kill(helper, SIGKILL)
        }
    }

    private func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try work() }) }
        }
    }
}
