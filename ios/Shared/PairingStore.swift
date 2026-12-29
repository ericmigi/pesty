import Foundation
import Security

/// The pairing link, which holds the key, in the keychain the app and its
/// share extension have in common. It stays on this device.
enum PairingStore {
    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: "pesty-sync", kSecAttrAccount: "pairing",
    ]

    static func load() -> SyncPairing? {
        var result: CFTypeRef?
        let read = query.merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(read as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let link = URL(string: String(decoding: data, as: UTF8.self)) else { return nil }
        return SyncPairing(link: link)
    }

    static func save(_ pairing: SyncPairing?) -> Bool {
        SecItemDelete(query as CFDictionary)
        guard let pairing else { return true }
        let item = query.merging([
            kSecValueData: Data(pairing.link.absoluteString.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 }
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
