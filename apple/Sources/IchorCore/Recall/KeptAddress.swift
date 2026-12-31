import Foundation

/// The form in which an address is remembered.
///
/// It drops everything that signs someone in: user names and passwords, parameters and
/// fragments that carry secrets, and path parts that are tokens. What is left still opens the
/// page. Tracking parameters and in-page anchors go too, so one page has one address.
public struct KeptAddress: Sendable, Hashable {
    public let url: URL
    public var text: String { url.absoluteString }
    /// Lowercase, without a port. "file" for local files.
    public let host: String

    /// Nil when the address is not a web or file address and so must not be remembered.
    public init?(_ original: URL) {
        guard var parts = URLComponents(url: original.absoluteURL, resolvingAgainstBaseURL: true),
              let scheme = parts.scheme?.lowercased(), ["http", "https", "file"].contains(scheme) else { return nil }
        parts.scheme = scheme
        parts.user = nil
        parts.password = nil
        if scheme == "file" {
            parts.host = ""
            host = "file"
        } else {
            guard let name = parts.host.flatMap(Self.normalizedHost) else { return nil }
            parts.host = name
            host = name
            if parts.port == (scheme == "http" ? 80 : 443) { parts.port = nil }
            if parts.path.isEmpty { parts.path = "/" }
            var kept: [Substring] = [], signsIn = false
            for piece in parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false) {
                // Long random names are normal in paths, as in shared documents, unless the path is about signing in.
                let name = Self.decoded(piece)
                if Self.isIssuedToken(name) || signsIn && Self.looksRandom(name) { kept.append(""); break }
                signsIn = signsIn || Self.signInWords.contains { name.lowercased().contains($0) }
                kept.append(piece.split(separator: ";", omittingEmptySubsequences: false).first ?? "")
            }
            parts.percentEncodedPath = kept.joined(separator: "/")
        }
        parts.percentEncodedQuery = parts.percentEncodedQuery.flatMap(Self.keptParameters)
        parts.percentEncodedFragment = parts.percentEncodedFragment.flatMap(Self.keptFragment)
        guard let url = parts.url else { return nil }
        self.url = url
    }

    static func normalizedHost(_ host: String) -> String? {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return name.isEmpty ? nil : name
    }

    private static func decoded(_ text: some StringProtocol) -> String { String(text).removingPercentEncoding ?? String(text) }

    private static func keptParameters(_ query: String) -> String? {
        let kept = query.split(separator: "&").filter { parameter in
            let pair = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return !isSecret(name: decoded(pair[0]), value: pair.count > 1 ? decoded(pair[1]) : "")
        }
        return kept.isEmpty ? nil : kept.joined(separator: "&")
    }

    /// Only fragments that name a page inside an app are kept: "#/inbox/3", "#!/inbox/3".
    private static func keptFragment(_ fragment: String) -> String? {
        guard fragment.hasPrefix("/") || fragment.hasPrefix("!") else { return nil }
        let pieces = fragment.split(separator: "?", maxSplits: 1)
        guard let path = pieces.first, !path.split(whereSeparator: { "/;&=".contains($0) }).contains(where: { isIssuedToken(decoded($0)) || looksRandom(decoded($0)) }),
              !decoded(path).contains("=") else { return nil }
        let query = pieces.count > 1 ? keptParameters(String(pieces[1])) : nil
        return path + (query.map { "?" + $0 } ?? "")
    }

    private static let secretNames: Set<String> = [
        "auth", "authorization", "key", "sig", "signature", "sid", "pwd", "pass", "pin", "otp", "jwt", "nonce", "ticket", "assertion",
        "samlresponse", "samlrequest", "relaystate", "awsaccesskeyid", "googleaccessid", "xamzcredential", "bearer", "hmac", "oobcode",
        "invite", "magic", "codeverifier", "codechallenge", "sharekey", "sas", "authuser", "loginhint", "verificationcode", "resetcode",
    ]
    private static let secretEndings = ["token", "secret", "password", "passwd", "passphrase", "apikey", "accesskey", "sessionid", "sessid", "session",
                                        "signature", "credential", "credentials", "privatekey"]
    private static let trackers: Set<String> = ["fbclid", "gclid", "dclid", "msclkid", "mceid", "igshid", "yclid", "wbraid", "gbraid", "hsenc", "hsmi"]

    private static func isSecret(name: String, value: String) -> Bool {
        let plain = String(name.lowercased().filter { $0.isLetter || $0.isNumber })
        if secretNames.contains(plain) || secretEndings.contains(where: plain.hasSuffix) { return true }
        if trackers.contains(plain) || name.lowercased().hasPrefix("utm_") { return true }
        // Sign-in codes and states are long. A product code or a US state is not.
        if ["code", "state"].contains(plain), value.count >= 12 { return true }
        // An address inside an address can carry its own secrets, as a sign-in page's "next" does.
        if value.contains("://"), let inner = URL(string: value), let kept = KeptAddress(inner) { return kept.text.count < inner.absoluteString.count }
        return isIssuedToken(value) || !plain.hasSuffix("id") && looksRandom(value)
    }

    private static let signInWords = ["reset", "verify", "confirm", "activat", "invit", "magic", "token", "login", "signin", "sign-in", "auth", "unsubscribe"]

    private static let tokenPrefixes = ["ghp_", "gho_", "ghs_", "ghu_", "github_pat_", "glpat-", "sk-", "sk_live_", "sk_test_", "rk_live_", "xoxb-", "xoxp-",
                                        "xoxa-", "AKIA", "ASIA", "AIza", "ya29.", "EAAC"]

    /// Tokens with a published prefix, and signed ones.
    static func isIssuedToken(_ value: String) -> Bool {
        value.utf8.count >= 16 && (value.hasPrefix("eyJ") || tokenPrefixes.contains(where: value.hasPrefix))
    }

    /// Long mixtures of capitals, small letters and digits that change kind too often to be words.
    static func looksRandom(_ value: String) -> Bool {
        guard value.utf8.count >= 32, value.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return false }
        let kinds = value.utf8.map { $0 &- 48 < 10 ? 0 : $0 &- 65 < 26 ? 1 : $0 &- 97 < 26 ? 2 : 3 }
        return Set(kinds).isSuperset(of: [0, 1, 2]) && zip(kinds, kinds.dropFirst()).filter { $0 != $1 }.count * 4 > kinds.count
    }

    /// A destination in a document needs its ordinary in-page anchor.
    /// Never put back a rejected app route, token or encoded key/value pair.
    fileprivate static func destination(_ text: String) -> String? {
        guard let url = URL(string: text) else { return nil }
        if url.scheme?.lowercased() == "mailto" {
            // A prefilled message can itself contain signed links. Keep the
            // recipient only, and reject encoded headers in the address.
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.host == nil, parts.path.contains("@"),
                  !parts.path.contains(where: { $0.isWhitespace || "?&#:/".contains($0) }),
                  parts.path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return "mailto:" + parts.percentEncodedPath
        }
        guard let kept = KeptAddress(url) else { return nil }
        guard kept.url.fragment == nil, let anchor = url.fragment(percentEncoded: false),
              !anchor.hasPrefix("/"), !anchor.hasPrefix("!"), !anchor.contains("="), !anchor.contains("://"),
              !isIssuedToken(anchor), !looksRandom(anchor) else { return kept.text }
        return kept.text + "#" + (url.fragment(percentEncoded: true) ?? anchor)
    }
}

extension PageDocument {
    /// The document with every address in it reduced to what may be remembered.
    public func keepingNoSecrets(at address: KeptAddress) -> PageDocument {
        func clean(_ spans: [Span]) -> [Span] {
            spans.map { span in
                guard let link = span.h else { return span }
                var span = span
                span.h = KeptAddress.destination(link)
                return span
            }
        }
        func clean(_ blocks: [Block]) -> [Block] {
            blocks.map { block in
                var block = block
                block.spans = block.spans.map(clean)
                block.rows = block.rows?.map { $0.map { var cell = $0; cell.spans = clean($0.spans); return cell } }
                block.blocks = block.blocks.map(clean)
                return block
            }
        }
        var document = self
        document.source = address.text
        document.title = Self.keptTitle(title)
        document.blocks = clean(blocks)
        return document
    }

    /// Generated titles may quote one or more addresses among ordinary words.
    /// Limit replacements to recognizable URLs, leaving surrounding prose alone.
    public static func keptTitle(_ title: String) -> String {
        guard title.contains("://") || title.contains("?") || title.contains("#") else { return title }
        let addresses = #/
            (?i)\b(?:
                (?:https?|file):// | mailto: |
                (?:[\w.+-]+:[^\s@/]+@)? (?:localhost|(?:[\w-]+\.)+[\w-]+) (?::[0-9]+)? [/?\#]
            )
            [^\s<>"“”‘’|]*
        /#
        return title.replacing(addresses) { match in
            var address = match.output
            while let last = address.last, ".,;:!?)]}…'".contains(last) { address = address.dropLast() }
            let suffix = match.output[address.endIndex...]
            let scheme = address.prefix(while: { $0 != ":" }).lowercased()
            let bare = !["https", "http", "file", "mailto"].contains(scheme)
            if bare && !address.contains("?") && !address.contains("#") && !address.contains("@") { return String(match.output) }
            let raw = (bare ? "https://" : "") + address
            guard let kept = KeptAddress.destination(raw) else { return String(suffix) }
            return String(bare ? kept.dropFirst("https://".count) : kept[...]) + suffix
        }
    }
}
