import Foundation

/// What typed text means. The address bar and the command palette share this.
enum Address: Equatable {
    case start, open(URL), search(String), invalid

    // Endings that name files far more often than sites. `node.js` should search, `ichor.dev` should open.
    private static let fileEndings: Set<String> = ["js", "ts", "jsx", "tsx", "mjs", "cjs", "json", "css", "scss", "html", "htm", "cpp", "hpp", "cc", "txt", "yml",
        "yaml", "toml", "lock", "swift", "blood", "java", "kt", "rb", "php", "exe", "dll", "png", "jpg", "jpeg", "gif", "svg", "pdf", "csv", "sql", "xml", "ini", "conf", "log", "new", "py"]

    init(_ typed: String) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { self = .invalid; return }
        if text == "ichor://start" { self = .start; return }
        if text.hasPrefix("/") || text.hasPrefix("~/") {
            self = .open(URL(fileURLWithPath: (text as NSString).expandingTildeInPath))
            return
        }
        if text.contains("://") || text.lowercased().hasPrefix("file:") {
            guard !text.contains(where: \.isWhitespace) else { self = .search(text); return }
            guard let url = URL(string: text), url.isWebAddress || LocalPage.isLocal(url) else { self = .invalid; return }
            self = .open(url)
            return
        }
        if text.contains(where: \.isWhitespace) { self = .search(text); return }

        let host = text.prefix { !"/?#".contains($0) }
        let bare = host.hasPrefix("[") ? host.prefix { $0 != "]" } + "]" : String(host.prefix { $0 != ":" })
        let local = Self.isLocalNetwork(bare)
        guard bare.contains(".") || local || host.contains(":") else {
            // One plain word is a search. Something with a path but no site is a mistake worth pointing out.
            self = text.contains("/") ? .invalid : .search(text)
            return
        }
        if !local, host.count == text.count, !host.contains(":"), let ending = bare.split(separator: ".").last, Self.fileEndings.contains(ending.lowercased()) {
            self = .search(text)
            return
        }
        // Development servers rarely have certificates.
        guard let url = URL(string: (local ? "http://" : "https://") + text), url.isWebAddress else { self = .invalid; return }
        self = .open(url)
    }

    private static func isLocalNetwork(_ host: String) -> Bool {
        let name = host.lowercased()
        if name == "localhost" || name.hasSuffix(".localhost") || name == "[::1]" { return true }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard parts.count == 4, name.filter({ $0 == "." }).count == 3 else { return false }
        return parts[0] == 127 || parts[0] == 10 || parts[0] == 192 && parts[1] == 168 || parts[0] == 172 && (16...31).contains(parts[1]) || parts == [0, 0, 0, 0]
    }
}
