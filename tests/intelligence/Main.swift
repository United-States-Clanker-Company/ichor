import AppKit
import SwiftUI

// The app defines these beside its windows. The views need nothing else from it.
extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
    static let ink = Color(hex: 0x06090C), chrome = Color(hex: 0x111519), garnet = Color(hex: 0xFF354C)
}

struct Services: Sendable {
    let helper: URL
    let provider, site, other: String
}

@MainActor final class Checks {
    private(set) var count = 0, failures = 0
    func callAsFunction(_ condition: Bool, _ name: @autoclosure () -> String, line: Int = #line) {
        count += 1
        if !condition { failures += 1; print("FAILED line \(line): \(name())") }
    }

    func refuses(_ name: String, saying part: String = "", line: Int = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            self(false, "\(name) was allowed", line: line)
        } catch {
            self(error.localizedDescription.localizedCaseInsensitiveContains(part), "\(name) said: \(error.localizedDescription)", line: line)
        }
    }
}

@MainActor final class Log: ActivityLog {
    var entries: [ActivityEntry] = []
    func record(_ entry: ActivityEntry) { entries.append(entry) }
    func recent(limit: Int) async -> [ActivityEntry] { Array(entries.reversed().prefix(limit)) }
}

@main struct Main {
    @MainActor static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        var arguments = Array(CommandLine.arguments.dropFirst())
        let part = arguments.removeFirst()
        let folder = part == "pictures" ? arguments.removeFirst() : ""
        let services = Services(helper: URL(filePath: arguments[0]), provider: arguments[1], site: arguments[2], other: arguments[3])
        let check = Checks()
        NSApplication.shared.setActivationPolicy(.prohibited)
        switch part {
        case "context": try await ContextTests(check: check, services: services).run()
        case "automation": try await AutomationTests(check: check, services: services).run()
        default: try await Pictures(folder: URL(filePath: folder), services: services).run()
        }
        print("\(part): \(check.count - check.failures) of \(check.count) checks passed")
        exit(check.failures == 0 ? 0 : 1)
    }
}
