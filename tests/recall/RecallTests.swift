import Foundation

/// usage: recall-tests behaviour|quality|scale <work folder> [<corpus folder> <tables folder>] [--verbose]
@main struct RecallTests {
    static func main() async throws {
        let arguments = CommandLine.arguments
        setvbuf(stdout, nil, _IOLBF, 0)
        // The crash test starts this program again and kills it.
        if arguments[1] == "ingest" { return try await BehaviourTests.ingestForever(URL(fileURLWithPath: arguments[2])) }
        let check = Checks(), folder = URL(fileURLWithPath: arguments[2]).appendingPathComponent(arguments[1])
        try? FileManager.default.removeItem(at: folder)
        switch arguments[1] {
        case "behaviour":
            try DateTests.run(check)
            try await BehaviourTests.run(check, folder: folder, program: Bundle.main.executablePath!)
        case "quality":
            let corpus = try Corpus(folder: URL(fileURLWithPath: arguments[3]), tables: URL(fileURLWithPath: arguments[4]))
            try await QualityTests.run(check, corpus, folder: folder, verbose: arguments.contains("--verbose"))
        case "scale": try await ScaleTests.run(check, folder: folder, pages: 10_000, paragraphs: arguments.dropFirst(3).first.flatMap { Int($0) } ?? 20)
        default: fatalError("unknown suite \(arguments[1])")
        }
        try? FileManager.default.removeItem(at: folder)
        print("\(arguments[1]): \(check.passed) passed, \(check.failures.count) failed")
        exit(check.failures.isEmpty ? 0 : 1)
    }
}
