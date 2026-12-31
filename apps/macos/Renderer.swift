import CoreGraphics
import Foundation
import IchorCore
import IchorReader

struct Renderer: Sendable {
    let executable: URL

    func scene(_ source: Data, width: Int) async throws -> BloodletterScene {
        let data = try await run(source, arguments: ["scene", String(width)])
        do {
            return try BloodletterScene.decode(data)
        } catch {
            throw Message("Bloodletter returned an invalid GPU scene.")
        }
    }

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

    private func run(_ source: Data, arguments: [String]) async throws -> Data {
        guard source.count <= 65536 else { throw Message("Pages must be 64 KiB or smaller.") }
        let process = Process()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        guard process.confine(executable, arguments: arguments) else { throw Message("The renderer is missing from the app.") }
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
