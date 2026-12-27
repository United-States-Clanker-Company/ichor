import Foundation

/// A question a page or its server asked. It waits in its own tab, so a hidden page can never interrupt another.
@MainActor final class PagePrompt: Identifiable {
    enum Kind {
        case alert(String)
        case confirm(String)
        case text(String, initial: String)
        case permission([SitePermission])
        case signIn(realm: String, failed: Bool)
        case externalApp(name: String, url: URL)
    }

    enum Answer {
        case cancel, accept, text(String), credentials(user: String, password: String)
        case remember(SiteAnswer)
    }

    let id = UUID()
    let origin: String
    let kind: Kind
    private var respond: ((Answer) -> Void)?

    init(_ kind: Kind, origin: String, respond: @escaping (Answer) -> Void) {
        self.kind = kind
        self.origin = origin
        self.respond = respond
    }

    /// WebKit requires exactly one reply. Later calls do nothing.
    func answer(_ answer: Answer) {
        respond?(answer)
        respond = nil
    }
}
