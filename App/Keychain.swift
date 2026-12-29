import Core
import Foundation
import Security

/// The API keys live in the Keychain, on this phone only, one per provider.
enum Keychain {
    private static func item(_ provider: Provider) -> [String: Any] {
        // Found by account alone, so a key saved under an earlier app name is still read.
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: provider.keyAccount]
    }

    static func read(_ provider: Provider) -> String {
        var query = item(provider)
        query[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func write(_ value: String, for provider: Provider) {
        SecItemDelete(item(provider) as CFDictionary)
        guard !value.isEmpty else { return }
        var query = item(provider)
        query[kSecAttrService as String] = "auto-chat"
        query[kSecValueData as String] = Data(value.utf8)
        // Readable after the first unlock, so the Siri shortcut works from the lock screen.
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }
}
