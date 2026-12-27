import CoreGraphics
import Foundation

struct Renderer: Sendable {
    let executable: URL

    func render(_ source: Data, width: Int) async throws -> CGImage {
        let data = try await run(source, arguments: ["render", String(width)])
        let dimensions = data.dropFirst("P6\n\(width) ".utf8.count).prefix(5).prefix { $0 != 10 }
        let invalid = Message("Bloodletter returned an invalid image.")
        guard (1...4096).contains(width),
              let height = Int(String(decoding: dimensions, as: UTF8.self)),
              (1...8192).contains(height) else { throw invalid }
        let header = "P6\n\(width) \(height)\n255\n".utf8
        guard data.starts(with: header), data.count == header.count + width * height * 3,
              let pixels = CGDataProvider(data: data.dropFirst(header.count) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24,
                                  bytesPerRow: width * 3, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: [], provider: pixels, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent)
        else { throw invalid }
        return image
    }

    func ask(_ source: Data, width: Int, provider: String, question: String, send: Bool) async throws -> String {
        guard !question.utf8.contains(0), question.utf8.count <= 4096 else { throw Message("Invalid question.") }
        let (model, key): (String, String) = switch provider {
        case "chatgpt": ("OPENAI_MODEL", "OPENAI_API_KEY")
        case "claude": ("CLAUDE_MODEL", "ANTHROPIC_API_KEY")
        default: throw Message("Unknown provider.")
        }
        let variables = ["ICHOR_\(model)", "FLINT_\(model)"] + (send ? [key] : [])
        let data = try await run(source, arguments: [send ? "send" : "preview", String(width), provider, question],
                                 variables: variables)
        guard let text = String(data: data, encoding: .utf8) else { throw Message("Invalid provider response.") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func run(_ source: Data, arguments: [String], variables: [String] = []) async throws -> Data {
        guard source.count <= 65536 else { throw Message("Pages must be 64 KiB or smaller.") }
        let process = Process()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.filter { variables.contains($0.key) }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try Task.checkCancellation()
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        return try await withTaskCancellationHandler {
            // Drain both pipes while writing. Each payload can exceed the pipe buffer.
            async let written: Void = blocking {
                let writer = input.fileHandleForWriting
                defer { try? writer.close() }
                _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                try writer.write(contentsOf: source)
            }
            async let diagnostic = blocking { try errors.fileHandleForReading.readToEnd() ?? Data() }
            let bytes = try await blocking {
                let data = try output.fileHandleForReading.readToEnd() ?? Data()
                exited.wait()
                return data
            }
            try Task.checkCancellation()
            if process.terminationStatus != 0 {
                let reason = String(decoding: try await diagnostic, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw Message(reason.isEmpty ? "The renderer stopped unexpectedly." : reason)
            }
            try await written
            return bytes
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    private func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }
}
