import Foundation

/// Counts what passed and prints what did not.
final class Checks {
    private(set) var passed = 0
    private(set) var failures: [String] = []

    func that(_ condition: Bool, _ claim: String) {
        if condition { passed += 1 } else {
            failures.append(claim)
            print("FAILED \(claim)")
        }
    }

    func equal<T: Equatable>(_ found: T, _ expected: T, _ claim: String) {
        that(found == expected, "\(claim). Expected \(expected), found \(found)")
    }

    func throwing<E: Error>(_ type: E.Type, _ claim: String, _ body: () async throws -> Void, isolation: isolated (any Actor)? = #isolation) async {
        do {
            try await body()
            that(false, "\(claim). Nothing was thrown")
        } catch { that(error is E, "\(claim). Threw \(error)") }
    }
}
