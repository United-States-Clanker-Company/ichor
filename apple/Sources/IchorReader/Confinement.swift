#if os(macOS)
import Foundation

public extension Process {
    /// The helper may start, read the loader's root listing and use its pipes. Files, sockets, services and other processes are denied.
    static let confinement = """
    (version 1)
    (deny default)
    (allow process-exec (literal (param "HELPER")))
    (allow file-read-data (literal "/"))
    """

    /// Prepares to run a helper that handles untrusted input. Returns false when the helper is missing.
    func confine(_ helper: URL, arguments: [String] = []) -> Bool {
        // The sandbox compares real paths. Foundation's resolution would shorten /private/tmp to /tmp.
        guard let resolved = realpath(helper.path, nil) else { return false }
        defer { free(resolved) }
        let path = String(cString: resolved)
        executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        self.arguments = ["-D", "HELPER=\(path)", "-p", Self.confinement, path] + arguments
        environment = [:]
        currentDirectoryURL = URL(fileURLWithPath: "/")
        return true
    }
}
#endif
