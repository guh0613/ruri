import Foundation
import LocalAuthentication
import Security

enum KeychainItemDeletion {
    // SecItemDelete can return errSecInvalidOwnerEdit for items created by the other executable.
    // Explicit deletion uses only file-keychain references and never reads the secret.
    static func remove(service: String, account: String, keychains: [SecKeychain]? = nil,
                       if shouldRemove: ((Data) throws -> Bool)? = nil) throws {
        if let keychains, keychains.isEmpty { throw CredentialStore.failure(errSecParam) }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        if let keychains { query[kSecMatchSearchList as String] = keychains }
        var result: CFTypeRef?
        let found = SecItemCopyMatching(query as CFDictionary, &result)
        if found == errSecItemNotFound { return }
        guard found == errSecSuccess else { throw CredentialStore.failure(found) }
        guard let items = result as? [SecKeychainItem],
              items.allSatisfy({ CFGetTypeID($0) == SecKeychainItemGetTypeID() }) else {
            throw CredentialStore.failure(errSecDecode)
        }

        // A locked or unreadable copy must not prevent cleanup of the others.
        var firstError: Error?
        for item in items {
            do {
                if let shouldRemove, try !shouldRemove(data(for: item, service: service, account: account)) { continue }
                let status = SecKeychainItemDelete(item)
                guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialStore.failure(status) }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    // Restrict the expiry check to the keychain that owns this particular copy.
    private static func data(for item: SecKeychainItem, service: String, account: String) throws -> Data {
        var keychain: SecKeychain?
        let found = SecKeychainItemCopyKeychain(item, &keychain)
        guard found == errSecSuccess else { throw CredentialStore.failure(found) }
        guard let keychain else { throw CredentialStore.failure(errSecDecode) }
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchSearchList as String: [keychain],
            kSecReturnData as String: true,
            kSecUseAuthenticationContext as String: context
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { throw CredentialStore.failure(status) }
        guard let data = result as? Data else { throw CredentialStore.failure(errSecDecode) }
        return data
    }
}
