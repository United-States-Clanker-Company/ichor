import Foundation

public enum SearchEngine: String, CaseIterable, Codable, Sendable, Identifiable {
    case duckDuckGo, google, bing, brave, kagi, ecosia, startpage
    public var id: Self { self }

    public var title: String {
        switch self {
        case .duckDuckGo: "DuckDuckGo"
        case .google: "Google"
        case .bing: "Bing"
        case .brave: "Brave Search"
        case .kagi: "Kagi"
        case .ecosia: "Ecosia"
        case .startpage: "Startpage"
        }
    }

    private var base: String {
        switch self {
        case .duckDuckGo: "https://duckduckgo.com/"
        case .google: "https://www.google.com/search"
        case .bing: "https://www.bing.com/search"
        case .brave: "https://search.brave.com/search"
        case .kagi: "https://kagi.com/search"
        case .ecosia: "https://www.ecosia.org/search"
        case .startpage: "https://www.startpage.com/sp/search"
        }
    }

    public func url(for words: String) -> URL? {
        var parts = URLComponents(string: base)
        parts?.queryItems = [URLQueryItem(name: self == .startpage ? "query" : "q", value: words)]
        // URLComponents leaves "+" alone, and search engines read it as a space.
        let query = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = query
        return parts?.url
    }
}

public struct Shortcut: Codable, Hashable, Sendable {
    public struct Modifiers: OptionSet, Codable, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let control = Modifiers(rawValue: 1), option = Modifiers(rawValue: 2)
        public static let shift = Modifiers(rawValue: 4), command = Modifiers(rawValue: 8)
    }

    /// A lowercase character, or `tab`, `return`, `escape`, `space`, `left`, `right`, `up`, `down`, `delete`.
    public var key: String
    public var modifiers: Modifiers

    public init(_ key: String, _ modifiers: Modifiers = .command) {
        self.key = key
        self.modifiers = modifiers
    }

    /// Plain keys would swallow typing.
    public var isUsable: Bool { !key.isEmpty && !modifiers.isDisjoint(with: [.command, .control, .option]) }

    public var label: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        let names = ["tab": "⇥", "return": "↩", "escape": "⎋", "space": "Space", "left": "←", "right": "→", "up": "↑", "down": "↓", "delete": "⌫"]
        return text + (names[key] ?? key.uppercased())
    }
}

/// A missing key means its default, so older and newer versions can read each other's settings.
public struct Settings: Codable, Equatable, Sendable {
    /// `removed` clears a default shortcut. An absent command keeps its default.
    public enum ShortcutChoice: Codable, Equatable, Sendable { case removed, custom(Shortcut) }

    public var searchEngine = SearchEngine.duckDuckGo
    public var askWhereToSave = false
    public var downloadFolder: String?
    public var shortcuts: [String: ShortcutChoice] = [:]
    public var sidebarWidth = 232.0
    public var sidebarCollapsed = false
    public var suspendsIdleTabs = true
    public var reopensTabs = true
    public var animatesStartPage = true

    public init() {}

    public init(from decoder: Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ into: inout T) {
            if let value = try? saved.decodeIfPresent(T.self, forKey: key) { into = value }
        }
        read(.searchEngine, &searchEngine)
        read(.askWhereToSave, &askWhereToSave)
        downloadFolder = try? saved.decodeIfPresent(String.self, forKey: .downloadFolder)
        read(.shortcuts, &shortcuts)
        read(.sidebarWidth, &sidebarWidth)
        read(.sidebarCollapsed, &sidebarCollapsed)
        read(.suspendsIdleTabs, &suspendsIdleTabs)
        read(.reopensTabs, &reopensTabs)
        read(.animatesStartPage, &animatesStartPage)
    }
}
