import Core
import Foundation
import Security

/// The API keys, the Mac's code and who is signed in live in the Keychain, on this phone only.
enum Keychain {
    static let macCode = "mac-code"
    /// The username that is signed in.
    static let user = "signed-in"

    private static func item(_ account: String) -> [String: Any] {
        // Found by account alone, so a key saved under an earlier app name is still read.
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account]
    }

    static func read(_ provider: Provider) -> String { read(account: provider.keyAccount) }
    static func write(_ value: String, for provider: Provider) { write(value, account: provider.keyAccount) }

    static func read(account: String) -> String {
        var query = item(account)
        query[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func write(_ value: String, account: String) {
        SecItemDelete(item(account) as CFDictionary)
        guard !value.isEmpty else { return }
        var query = item(account)
        query[kSecAttrService as String] = "auto-chat"
        query[kSecValueData as String] = Data(value.utf8)
        // Readable after the first unlock, so the Siri shortcut works from the lock screen.
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }
}
