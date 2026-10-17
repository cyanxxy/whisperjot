// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation
import Security

/// API-key storage per TN3137: SecItem + data-protection keychain when the build
/// carries the keychain-access-groups entitlement (provisioned/notarized builds),
/// with a graceful fallback to the login keychain for dev and fork builds that
/// lack it (errSecMissingEntitlement, -34018). Never UserDefaults/JSON
/// (Superwhisper's documented failure).
public enum KeychainStore {
    private static var service: String { AppIdentity.keychainService }
    private static let account = "gemini-api-key"

    private static func baseQuery(dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    public static func loadAPIKey() -> String? {
        for dataProtection in [true, false] {
            var query = baseQuery(dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecSuccess, let data = item as? Data {
                let key = String(data: data, encoding: .utf8)
                recordPresence(key != nil)
                return key
            }
        }
        recordPresence(false)
        return nil
    }

    // MARK: - Presence, without a Keychain round trip

    private static let presenceLock = NSLock()
    private static var presence: Bool?

    /// Whether a key is stored. Answered from memory after the first read:
    /// the menu-bar status asks on every `.idle`, including the one a key press
    /// publishes on its way to `.warming`, and SecItemCopyMatching (up to two
    /// queries) on the main actor there put hundreds of ms between the press
    /// and the mic. Every write goes through this type, so the cache is kept
    /// true by `saveAPIKey` / `deleteAPIKey`; an edit made behind Jot's back in
    /// Keychain Access is only seen at the next real read — which costs at
    /// most a stale menu line, since the request itself reads the real key.
    public static var hasAPIKey: Bool {
        if let known = presenceLock.withLock({ presence }) { return known }
        return loadAPIKey() != nil
    }

    /// nil forgets, so the next `hasAPIKey` reads the Keychain again.
    static func recordPresence(_ present: Bool?) {
        presenceLock.withLock { presence = present }
    }

    /// What SecItemUpdate changes on an existing item. Must NOT carry the
    /// class/service/account search keys — those belong to the query.
    static func updateAttributes(for key: String, dataProtection: Bool) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecAttrLabel as String: "\(AppIdentity.displayName) — Gemini API key",
            kSecValueData as String: Data(key.utf8),
        ]
        if dataProtection {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        return attributes
    }

    /// A complete new item for SecItemAdd: the search keys plus the payload.
    static func addAttributes(for key: String, dataProtection: Bool) -> [String: Any] {
        baseQuery(dataProtection: dataProtection)
            .merging(updateAttributes(for: key, dataProtection: dataProtection)) { _, new in new }
    }

    /// Replaces the stored key in place, never passing through "no key".
    /// The old delete-then-add lost a WORKING key whenever the add failed
    /// (locked keychain, a denied ACL prompt): the user was left with nothing.
    /// Update-or-add replaces the item atomically or not at all, and a stale
    /// copy in the other keychain is only removed once the new key is stored.
    @discardableResult
    public static func saveAPIKey(_ key: String) -> Bool {
        for dataProtection in [true, false] {
            let query = baseQuery(dataProtection: dataProtection)
            var status = SecItemUpdate(
                query as CFDictionary,
                updateAttributes(for: key, dataProtection: dataProtection) as CFDictionary
            )
            if status == errSecItemNotFound {
                status = SecItemAdd(addAttributes(for: key, dataProtection: dataProtection) as CFDictionary, nil)
            }
            if status == errSecSuccess {
                // loadAPIKey reads data-protection first, so a leftover login
                // copy would only be shadowed — but a shadowed stale key is a
                // trap the day the build loses its entitlement.
                SecItemDelete(baseQuery(dataProtection: !dataProtection) as CFDictionary)
                // Before the notification: its observers ask `hasAPIKey`.
                recordPresence(true)
                Log.permissions.info("KeychainStore: key saved (\(dataProtection ? "data-protection" : "login", privacy: .public) keychain)")
                NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
                return true
            }
            if status != errSecMissingEntitlement {
                // Nothing was deleted: whatever key worked before still does.
                Log.permissions.error("KeychainStore: save failed (\(status)) — previous key left intact")
                return false
            }
            // -34018: unprovisioned build — fall through to the login keychain.
        }
        return false
    }

    @discardableResult
    public static func deleteAPIKey(notify: Bool = false) -> Bool {
        var deleted = false
        for dataProtection in [true, false] {
            let status = SecItemDelete(baseQuery(dataProtection: dataProtection) as CFDictionary)
            deleted = deleted || status == errSecSuccess
        }
        // Both copies are gone either way — nothing was there, or now isn't.
        recordPresence(false)
        // Only user-initiated removal announces "key removed".
        if deleted, notify {
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
        }
        return deleted
    }

    /// Dev bootstrap until onboarding (M7): if ~/.config/jot/apikey.dev
    /// exists, migrate its contents into the Keychain and DELETE the file. Lets
    /// contributors seed a key without any UI, without leaving plaintext behind.
    public static func migrateDevKeyFileIfPresent() {
        let fileURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/jot/apikey.dev")
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        if saveAPIKey(key) {
            try? FileManager.default.removeItem(at: fileURL)
            Log.permissions.info("KeychainStore: migrated dev key file into Keychain (file deleted)")
        }
    }
}
