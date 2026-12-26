import Foundation
#if canImport(Security)
import Security
#endif

/// the random value `DeviceIdentifier.rotate()`
/// mixes into the device hash. Nil until the user resets their identifier.
protocol IdentityNonceStoring: Sendable {
    /// Throws when a value may exist but cannot be read right now.
    func current() throws -> String?
    /// Returns false when the value was not stored.
    func replace(with value: String) -> Bool
}

/// Kept in the Keychain, not UserDefaults, so reinstalling the app cannot bring
/// the identifier from before the reset back.
struct KeychainIdentityNonce: IdentityNonceStoring {
    struct Unreadable: Error {}

    private var query: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "com.mrvltechnologies.attribr.identityNonce",
            kSecAttrAccount: "nonce",
        ]
    }

    func current() throws -> String? {
        var read = query
        read[kSecReturnData] = true
        read[kSecMatchLimit] = kSecMatchLimitOne
        var result: AnyObject?
        switch SecItemCopyMatching(read as CFDictionary, &result) {
        case errSecSuccess:
            return (result as? Data).flatMap { String(data: $0, encoding: .utf8) }
        case errSecItemNotFound, errSecMissingEntitlement:
            return nil
        default:
            throw Unreadable()   // e.g. before the first unlock
        }
    }

    func replace(with value: String) -> Bool {
        // Update in place: deleting first could lose the old value if the add
        // failed, which would bring the pre-reset identifier back.
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData: Data(value.utf8)] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var add = query
        add[kSecValueData] = Data(value.utf8)
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}
