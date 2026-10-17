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
///
/// The two keychains protect the item differently, and that shapes this type:
///
/// - Data protection: access is decided by the app's keychain access group
///   (an entitlement). No dialogs, ever. Preferred, and anything found in the
///   login keychain is moved here as soon as a build can.
/// - Login (file-based): every item carries an ACL naming the apps allowed to
///   read its SECRET. An app outside that list gets the "wants to use your
///   confidential information" dialog on every SecItemCopyMatching that asks
///   for `kSecReturnData`; "Always Allow" adds the app by its code-signing
///   designated requirement. An ad-hoc Debug build has no stable requirement
///   (it is the cdhash), so every rebuild is a stranger to the item and the
///   dialog comes back. Only the secret is protected: the item's ATTRIBUTES
///   are readable by anyone, which is what `hasAPIKey` relies on.
///
/// So: the secret is read at most once per launch and held in memory, and
/// presence is answered without touching the secret. A declined dialog is
/// asked at most once per launch: after it, the key counts as missing, and
/// pasting it again replaces the item with one this build can read. The dialog
/// wants the login keychain's password, which can drift from the Mac's own
/// (a password reset); asking again and again could never succeed.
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

    /// Asks for the secret — the one query the login keychain's ACL guards.
    static func secretQuery(dataProtection: Bool) -> [String: Any] {
        var query = baseQuery(dataProtection: dataProtection)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    /// Asks only whether an item exists. No `kSecReturnData`, so the login
    /// keychain answers without consulting the ACL — and without a dialog.
    static func presenceQuery(dataProtection: Bool) -> [String: Any] {
        var query = baseQuery(dataProtection: dataProtection)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    // MARK: - In-memory state

    private static let lock = NSLock()
    private static var presence: Bool?
    /// The secret, once read. Every write goes through this type, so the copy
    /// stays true for the life of the process; an edit made behind Jot's back
    /// in Keychain Access takes effect at the next launch. Without this, a
    /// user who answered the ACL dialog with "Allow" (not "Always Allow") was
    /// asked again on every single dictation.
    private static var cachedKey: String?
    /// A stored item this build was refused. Never cleared by a probe — the
    /// item is still there — only by a save or a delete.
    private static var unreadable = false

    /// The Keychain holds a key this build may not read: it was saved by an
    /// earlier build and the access dialog was declined. Re-entering the key
    /// fixes it.
    public static var isSavedKeyUnreadable: Bool { lock.withLock { unreadable } }

    static func remember(key: String) {
        lock.withLock {
            cachedKey = key
            presence = true
            unreadable = false
        }
    }

    /// nil forgets, so the next `hasAPIKey` probes the Keychain again.
    static func recordPresence(_ present: Bool?) {
        lock.withLock {
            presence = present
            if present != true { cachedKey = nil }
        }
    }

    static func recordUnreadable() {
        lock.withLock {
            unreadable = true
            presence = false
            cachedKey = nil
        }
    }

    /// Test hook: back to a fresh launch.
    static func resetMemory() {
        lock.withLock {
            presence = nil
            cachedKey = nil
            unreadable = false
        }
    }

    // MARK: - Read

    public static func loadAPIKey() -> String? {
        if let key = lock.withLock({ cachedKey }) { return key }
        // Already refused this launch: another query would only raise the
        // same dialog again.
        if lock.withLock({ unreadable }) { return nil }
        var denied = false
        for dataProtection in [true, false] {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(secretQuery(dataProtection: dataProtection) as CFDictionary, &item)
            switch status {
            case errSecSuccess:
                guard let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
                    Log.permissions.error("KeychainStore: stored item is not UTF-8 text")
                    recordPresence(false)
                    return nil
                }
                remember(key: key)
                if !dataProtection { promoteToDataProtection(key) }
                return key
            case errSecItemNotFound, errSecMissingEntitlement:
                continue
            default:
                denied = denied || isAccessDenied(status)
                Log.permissions.error(
                    "KeychainStore: read failed (\(status)) in \(dataProtection ? "data-protection" : "login", privacy: .public) keychain"
                )
            }
        }
        if denied {
            // The item is there; this build may not read it. Treated as
            // missing for the rest of the launch, so the menu and Settings ask
            // for the key instead of every dictation raising the dialog anew.
            Log.permissions.info("KeychainStore: saved key not readable by this build — asking for it again")
            recordUnreadable()
        } else {
            recordPresence(false)
        }
        return nil
    }

    /// The dialog was declined, or could not be shown (no UI session, locked
    /// keychain). errSecUserCanceled -128, errSecAuthFailed -25293,
    /// errSecInteractionNotAllowed -25308.
    static func isAccessDenied(_ status: OSStatus) -> Bool {
        status == errSecUserCanceled || status == errSecAuthFailed || status == errSecInteractionNotAllowed
    }

    /// A build that can use the data-protection keychain moves a login-keychain
    /// item over the first time it reads it, so one "Always Allow" is the last
    /// dialog that key ever produces. A build that cannot (-34018) leaves it.
    private static func promoteToDataProtection(_ key: String) {
        let status = SecItemAdd(addAttributes(for: key, dataProtection: true) as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            SecItemDelete(baseQuery(dataProtection: false) as CFDictionary)
            Log.permissions.info("KeychainStore: key moved from login to data-protection keychain")
        case errSecMissingEntitlement:
            break
        default:
            Log.permissions.info("KeychainStore: data-protection promotion skipped (\(status))")
        }
    }

    // MARK: - Presence, without a Keychain round trip

    /// Whether a key is stored. Answered from memory after the first probe:
    /// the menu-bar status asks on every `.idle`, including the one a key press
    /// publishes on its way to `.warming`, and a Keychain query on the main
    /// actor there put hundreds of ms between the press and the mic. The probe
    /// itself asks for attributes only, so it never raises the ACL dialog.
    public static var hasAPIKey: Bool {
        if let known = lock.withLock({ unreadable ? false : presence }) { return known }
        let present = storedItemExists()
        recordPresence(present)
        return present
    }

    private static func storedItemExists() -> Bool {
        for dataProtection in [true, false] {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(presenceQuery(dataProtection: dataProtection) as CFDictionary, &item)
            if status == errSecSuccess { return true }
            if status != errSecItemNotFound && status != errSecMissingEntitlement {
                Log.permissions.error("KeychainStore: presence probe failed (\(status))")
            }
        }
        return false
    }

    // MARK: - Write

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
    ///
    /// One exception: a login-keychain item this build is not allowed to touch
    /// (the ACL dialog was declined, or the item belongs to an earlier ad-hoc
    /// build) is replaced by delete-then-add. Deleting needs no ACL, and the
    /// key being lost is one this build could not read anyway — while the
    /// user, who has just typed a new one, must not be told to uninstall.
    /// When the read was already refused, the update is not even tried: it
    /// would raise the same dialog a second time.
    @discardableResult
    public static func saveAPIKey(_ key: String) -> Bool {
        let refused = lock.withLock { unreadable }
        for dataProtection in [true, false] {
            let query = baseQuery(dataProtection: dataProtection)
            var status: OSStatus
            if !dataProtection, refused {
                SecItemDelete(query as CFDictionary)
                status = SecItemAdd(addAttributes(for: key, dataProtection: dataProtection) as CFDictionary, nil)
            } else {
                status = SecItemUpdate(
                    query as CFDictionary,
                    updateAttributes(for: key, dataProtection: dataProtection) as CFDictionary
                )
            }
            if status == errSecItemNotFound {
                status = SecItemAdd(addAttributes(for: key, dataProtection: dataProtection) as CFDictionary, nil)
            } else if !dataProtection, isAccessDenied(status) {
                Log.permissions.info("KeychainStore: login item not writable by this build (\(status)) — replacing it")
                SecItemDelete(query as CFDictionary)
                status = SecItemAdd(addAttributes(for: key, dataProtection: dataProtection) as CFDictionary, nil)
            }
            if status == errSecSuccess {
                // loadAPIKey reads data-protection first, so a leftover login
                // copy would only be shadowed — but a shadowed stale key is a
                // trap the day the build loses its entitlement.
                SecItemDelete(baseQuery(dataProtection: !dataProtection) as CFDictionary)
                // Before the notification: its observers ask `hasAPIKey`.
                remember(key: key)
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
        lock.withLock { unreadable = false }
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
