import Darwin
import Foundation

/// The extension publishes one immutable file per confirmed link. Atomic publication
/// and random names keep simultaneous shares independent across processes.
actor ShareInbox {
    struct Link: Identifiable, Equatable, Sendable {
        let id: UUID
        let url: URL
    }

    private struct Record: Codable {
        let date: Date
        let address: String
    }

    enum Failure: LocalizedError {
        case unsupported, unavailable

        var errorDescription: String? {
            switch self {
            case .unsupported: "Share one HTTP or HTTPS link without a username or password."
            case .unavailable: "This installation can’t access Ichor’s shared inbox."
            }
        }
    }

    static let shared = ShareInbox(folder: container())
    private let folder: URL?
    private static let addressLimit = 16 * 1024
    private static let recordLimit = addressLimit + 512  // Binary plist envelope and receipt date.

    init(folder: URL?) { self.folder = folder }

    static func group(for identifier: String, extensionBundle: Bool) -> String? {
        let suffix = ".share"
        if extensionBundle && !identifier.hasSuffix(suffix) { return nil }
        let application = extensionBundle ? String(identifier.dropLast(suffix.count)) : identifier
        return application.isEmpty ? nil : "group." + application
    }

    private static func container() -> URL? {
        let bundle = Bundle.main
        guard let id = bundle.bundleIdentifier,
              let group = group(for: id, extensionBundle: bundle.bundleURL.pathExtension == "appex") else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appending(path: "Links", directoryHint: .isDirectory)
    }

    /// Accept an explicit address only. The authority must match what the user
    /// will see, including its port. Foundation accepts empty and overflowing ports.
    static func validated(_ address: String) -> URL? {
        guard address.utf8.count <= addressLimit,
              let url = URL(string: address, encodingInvalidCharacters: false),
              let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()),
              address.hasPrefix(scheme + "://"), url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty,
              let decoded = address.removingPercentEncoding,
              decoded.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let authority = address.dropFirst(scheme.count + 3).prefix { !"/?#".contains($0) }
        let expected = (host.contains(":") ? "[\(host)]" : host) + (url.port.map { ":\($0)" } ?? "")
        guard authority.lowercased() == expected.lowercased(),
              url.port.map({ (1...65535).contains($0) }) ?? true else { return nil }

        if host.contains(":") {
            var ip = in6_addr()
            guard inet_pton(AF_INET6, host, &ip) == 1 else { return nil }
        } else if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            var ip = in_addr()
            guard inet_pton(AF_INET, host, &ip) == 1 else { return nil }
        } else {
            let name = host.hasSuffix(".") ? host.dropLast() : host[...]
            guard name.utf8.count <= 253, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }),
                  name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                      (1...63).contains($0.count) && $0.first != "-" && $0.last != "-"
                  }) else { return nil }
        }
        return url
    }

    private func directory(create: Bool = false) throws -> URL? {
        guard let folder else { return nil }
        if create {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } else if !FileManager.default.fileExists(atPath: folder.path) {
            return nil
        }
        let info = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else { throw Failure.unavailable }
        return folder
    }

    func enqueue(_ url: URL) throws {
        guard url.baseURL == nil, Self.validated(url.absoluteString) != nil else { throw Failure.unsupported }
        guard var folder = try directory(create: true) else { throw Failure.unavailable }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)

        let file = folder.appending(component: UUID().uuidString + ".link")
        let record = Record(date: .now, address: url.absoluteString)
        let data = try PropertyListEncoder().encode(record)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
    }

    func pending() throws -> [Link] {
        guard let folder = try directory() else { return [] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                               options: .skipsHiddenFiles)
        var queue: [(date: Date, link: Link)] = []
        for file in files {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  file.lastPathComponent == id.uuidString + ".link",
                  let info = try? file.resourceValues(forKeys: keys),
                  info.isRegularFile == true, info.isSymbolicLink == false,
                  let size = info.fileSize, size <= Self.recordLimit,
                  let data = try? Data(contentsOf: file),
                  let record = try? PropertyListDecoder().decode(Record.self, from: data),
                  record.date.timeIntervalSince1970.isFinite,
                  let url = Self.validated(record.address) else { continue }
            queue.append((record.date, Link(id: id, url: url)))
        }
        return queue.sorted { $0.date < $1.date }.map(\.link)
    }

    /// Only the receiving app acknowledges a link, after import or explicit discard.
    func remove(_ link: Link) throws {
        guard let folder = try directory() else { return }
        let file = folder.appending(component: link.id.uuidString + ".link")
        do { try FileManager.default.removeItem(at: file) }
        catch CocoaError.fileNoSuchFile { return }
    }
}
