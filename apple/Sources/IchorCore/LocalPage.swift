import Foundation

public struct LocalPage: Sendable {
    public let url: URL
    public let bytes: Data

    public static func isLocal(_ url: URL) -> Bool {
        url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost") && url.path.hasPrefix("/")
    }

    public static func read(_ url: URL) async throws -> LocalPage {
        guard isLocal(url) else {
            throw Message("Only local files can be opened.")
        }
        let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw Message("Choose a regular HTML file.") }
        guard let count = values.fileSize, count <= 65536 else { throw Message("Pages must be 64 KiB or smaller.") }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 65537) ?? Data()
        guard data.count <= 65536 else { throw Message("Pages must be 64 KiB or smaller.") }
        return LocalPage(url: url, bytes: data)
    }
}

public struct Message: LocalizedError {
    public let errorDescription: String?
    public init(_ text: String) { errorDescription = text }
}
