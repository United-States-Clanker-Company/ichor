import IchorCore
import Foundation

/// A question a page or its server asked. It waits in its own tab, so a hidden page can never interrupt another.
@MainActor public final class PagePrompt: Identifiable {
    public enum Kind {
        case alert(String)
        case confirm(String)
        case text(String, initial: String)
        case permission([SitePermission])
        case signIn(realm: String, failed: Bool)
        case externalApp(name: String, url: URL)
    }

    public enum Answer: Sendable {
        case cancel, accept, text(String), credentials(user: String, password: String)
        case remember(SiteAnswer)
    }

    public let id = UUID()
    public let origin: String
    public let kind: Kind
    private var respond: ((Answer) -> Void)?

    public init(_ kind: Kind, origin: String, respond: @escaping (Answer) -> Void) {
        self.kind = kind
        self.origin = origin
        self.respond = respond
    }

    /// Each request requires exactly one reply. Later calls do nothing.
    public func answer(_ answer: Answer) {
        let reply = respond
        respond = nil
        reply?(answer)
    }
}
