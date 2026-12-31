import Foundation
import LocalAuthentication
import Security

/// Provider keys. The environment wins, then the Keychain. A key is never logged or passed as an argument.
struct KeyStore: Sendable {
    struct Key: Sendable {
        enum Place: Sendable { case environment, keychain }
        let value: String
        let place: Place
    }

    var service = (Bundle.main.bundleIdentifier ?? "org.ichor.browser") + ".provider-key"
    var environment = ProcessInfo.processInfo.environment
    /// Fail instead of asking the user to unlock or allow access.
    var quiet = false

    func key(for provider: AIProvider) throws -> Key? {
        if let value = environment[provider.keyVariable], !value.isEmpty { return Key(value: value, place: .environment) }
        for modern in [true, false] {
            var query = item(provider, modern)
            query[kSecReturnData] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            var found: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &found)
            if status == errSecSuccess, let data = found as? Data, let value = String(data: data, encoding: .utf8) {
                return Key(value: value, place: .keychain)
            }
            guard [errSecItemNotFound, errSecMissingEntitlement].contains(status) else { throw failure(status) }
        }
        return nil
    }

    /// Says whether a key exists without reading it, so it never asks for access.
    func place(of provider: AIProvider) -> Key.Place? {
        if environment[provider.keyVariable]?.isEmpty == false { return .environment }
        let stored = [true, false].contains { SecItemCopyMatching(item(provider, $0) as CFDictionary, nil) == errSecSuccess }
        return stored ? .keychain : nil
    }

    func save(_ value: String, for provider: AIProvider) throws {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (8...512).contains(value.utf8.count), value.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw Refusal("That doesn’t look like an API key.")
        }
        try delete(provider)
        // The data protection keychain needs a team signature. Without one macOS offers only the login keychain,
        // which ignores the accessibility class but never syncs items that do not ask to.
        for modern in [true, false] {
            var query = item(provider, modern)
            query[kSecValueData] = Data(value.utf8)
            query[kSecAttrLabel] = "Ichor \(provider.name) API key"
            query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            query[kSecAttrSynchronizable] = false
            let status = SecItemAdd(query as CFDictionary, nil)
            if status == errSecSuccess { return }
            guard modern, status == errSecMissingEntitlement else { throw failure(status) }
        }
    }

    func delete(_ provider: AIProvider) throws {
        for modern in [true, false] {
            let status = SecItemDelete(item(provider, modern) as CFDictionary)
            guard [errSecSuccess, errSecItemNotFound, errSecMissingEntitlement].contains(status) else { throw failure(status) }
        }
    }

    private func item(_ provider: AIProvider, _ modern: Bool) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                      kSecAttrAccount: provider.rawValue]
        if modern { query[kSecUseDataProtectionKeychain] = true }
        if quiet {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext] = context
        }
        return query
    }

    private func failure(_ status: OSStatus) -> Refusal {
        Refusal("The Keychain said: \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")")
    }
}
