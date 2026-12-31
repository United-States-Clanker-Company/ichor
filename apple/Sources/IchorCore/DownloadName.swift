import Foundation

/// The live engine writes incoming bytes here. Only a successful transfer
/// moves a file into the profile's user-visible Downloads folder.
public struct DownloadStaging: Sendable {
    private let folder: URL

    public init?(in profile: URL?) {
        guard let profile else { return nil }
        folder = profile.appending(component: "IncomingDownloads", directoryHint: .isDirectory)
    }

    /// Only at cold launch, before creating any pages. A new page or
    /// context is not evidence that an older transfer has stopped.
    public func discardInterrupted() {
        try? FileManager.default.removeItem(at: folder)
    }

    public func prepare() throws -> URL {
        var root = folder
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else {
            throw Message("The download folder isn’t available.")
        }
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try root.setResourceValues(flags)
        return root
    }
}

/// Filename rules shared by native HTTP downloads and downloads handed off by a live page.
public enum DownloadName {
    public static func filename(from response: HTTPURLResponse, fallback: String) -> String {
        if let disposition = response.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.range(of: "filename*=", options: .caseInsensitive) == nil,
           let range = disposition.range(of: "filename=", options: .caseInsensitive) {
            var raw = String(disposition[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if let quote = raw.first, quote == "\"" || quote == "'" {
                raw = String(raw.dropFirst().prefix { $0 != quote })
            } else if let semi = raw.firstIndex(of: ";") {
                raw = String(raw[..<semi])
            }
            // Some servers send UTF-8 bytes in a legacy ISO-8859-1 header.
            if !raw.isEmpty {
                if let latin = raw.data(using: .isoLatin1), let utf8 = String(data: latin, encoding: .utf8) {
                    return utf8
                }
                return raw
            }
        }
        return response.suggestedFilename ?? fallback
    }

    /// Keep a single visible path component with room for a collision number and temporary extension.
    public static func safe(_ suggested: String) -> String {
        // A combining mark after a slash can make it part of a larger Character.
        let last = suggested.unicodeScalars.split(whereSeparator: { $0 == "/" || $0 == "\\" || $0 == ":" }).last
        guard let last else { return "Download" }
        let visible = last.filter { ![.control, .format].contains($0.properties.generalCategory) }
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        let name = String(String.UnicodeScalarView(visible)).trimmingCharacters(in: trim)
        guard !name.isEmpty else { return "Download" }
        guard name.utf8.count > 200 else { return name }

        let ext = (name as NSString).pathExtension
        let suffix = !ext.isEmpty && ext.utf8.count <= 64 ? "." + ext : ""
        var budget = 200 - suffix.utf8.count
        let prefix = name.prefix { character in
            budget -= character.utf8.count
            return budget >= 0
        }
        let stem = prefix.trimmingCharacters(in: trim)
        return (stem.isEmpty ? "Download" : stem) + suffix
    }

    /// Choose a name without replacing an existing file or another download's partial file.
    public static func unused(_ file: URL) -> URL {
        let base = file.deletingPathExtension().lastPathComponent, suffix = file.pathExtension
        var candidate = file, number = 2
        while FileManager.default.fileExists(atPath: candidate.path) || FileManager.default.fileExists(atPath: candidate.path + ".ichordownload") {
            candidate = file.deletingLastPathComponent().appending(path: "\(base) \(number)" + (suffix.isEmpty ? "" : "." + suffix))
            number += 1
        }
        return candidate
    }
}
