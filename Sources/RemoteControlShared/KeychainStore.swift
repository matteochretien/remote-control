import Foundation
import Security

/// Stores per-connection secrets (passwords / key passphrases) as generic
/// password items in the login Keychain.
///
/// Phase 1 uses the default (per-app) keychain with no access group, so no
/// entitlement or developer identity is required. Phase 2 will add a shared
/// access group so the helper daemon and File Provider extension can read the
/// same secrets.
public enum KeychainStore {
    /// Service string namespacing our items in the Keychain.
    public static let service = "com.remotecontrol.app.secret"

    /// Store (or update) the secret for `account`. Passing an empty string removes it.
    public static func set(_ secret: String, account: String) {
        guard !secret.isEmpty else { remove(account: account); return }
        let data = Data(secret.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    /// Retrieve the secret for `account`, if present.
    public static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Delete the secret for `account`.
    public static func remove(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
