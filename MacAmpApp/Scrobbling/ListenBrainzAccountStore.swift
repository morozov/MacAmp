import Foundation
import Security

/// Persists the ListenBrainz account between launches.
@MainActor
protocol ListenBrainzAccountStore: AnyObject {
    func load() -> ListenBrainzAccount?
    func save(_ account: ListenBrainzAccount)
    func clear()
}

/// Keeps the account as a generic password in the user's login keychain.
@MainActor
final class KeychainListenBrainzAccountStore: ListenBrainzAccountStore {
    private let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "MacAmp ListenBrainz",
        kSecAttrAccount as String: "account",
    ]

    func load() -> ListenBrainzAccount? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecItemNotFound {
                AppLog.error(.scrobbling, "Cannot read the ListenBrainz account from the keychain: \(status)")
            }
            return nil
        }
        return try? JSONDecoder().decode(ListenBrainzAccount.self, from: data)
    }

    func save(_ account: ListenBrainzAccount) {
        guard let data = try? JSONEncoder().encode(account) else { return }
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess {
            AppLog.error(.scrobbling, "Cannot save the ListenBrainz account to the keychain: \(status)")
        }
    }

    func clear() {
        SecItemDelete(query as CFDictionary)
    }
}

@MainActor
final class InMemoryListenBrainzAccountStore: ListenBrainzAccountStore {
    private var account: ListenBrainzAccount?

    init(account: ListenBrainzAccount? = nil) {
        self.account = account
    }

    func load() -> ListenBrainzAccount? { account }
    func save(_ account: ListenBrainzAccount) { self.account = account }
    func clear() { account = nil }
}
