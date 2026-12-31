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
import Synchronization

/// API-key storage per TN3137, one item per transcription service (`Account`):
/// SecItem + data-protection keychain when the build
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
///
/// An ad-hoc build goes one step further and never raises the dialog at all.
/// It tags each login item it saves with its own cdhash (`buildStamp`, in the
/// item's generic attribute — readable without the secret), and a saved item
/// tagged by any other build is treated as refused before the read is tried:
/// the dialog could only fail, and `kSecUseAuthenticationUIFail` does not
/// suppress it on the login keychain (checked on macOS 27).
public enum KeychainStore {
    private static var service: String { AppIdentity.keychainService }

    /// One item per service whose key the user brings. The raw values are the
    /// Keychain account names and must never change: they are how an existing
    /// key is found.
    public enum Account: String, Sendable, CaseIterable {
        case gemini = "gemini-api-key"
        case meta = "meta-model-api-key"
        case microsoft = "azure-speech-key"
        case elevenLabs = "elevenlabs-api-key"
        case openAI = "openai-api-key"
        case xai = "xai-api-key"
        case openRouter = "openrouter-api-key"

        var label: String {
            switch self {
            case .gemini: return "Gemini API key"
            case .meta: return "Meta Model API key"
            case .microsoft: return "Azure Speech key"
            case .elevenLabs: return "ElevenLabs API key"
            case .openAI: return "OpenAI API key"
            case .xai: return "xAI API key"
            case .openRouter: return "OpenRouter API key"
            }
        }
    }

    /// Settings and setup can validate different keys for the same service
    /// concurrently. Only the newest request can commit, and removing even a
    /// previously empty account must invalidate an in-flight save.
    @MainActor
    public final class PendingSave {
        private static var current: [Account: PendingSave] = [:]
        private let account: Account

        public init(for account: Account) {
            self.account = account
            Self.current[account] = self
        }

        public var isCurrent: Bool { Self.current[account] === self }

        public func finish() {
            if isCurrent { Self.current[account] = nil }
        }

        static func invalidate(_ account: Account) { current[account] = nil }
    }

    private static func baseQuery(_ account: Account, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    // MARK: - Build stamp

    /// This build's cdhash when it is ad-hoc signed — the identity a login
    /// item's ACL records for it, which changes with every rebuild. nil for a
    /// properly signed build: its ACL entry follows the signing identity, so a
    /// newer build reads the item (and "Always Allow" sticks).
    static let buildStamp: Data? = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any] else { return nil }
        let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        guard flags & SecCodeSignatureFlags.adhoc.rawValue != 0 else { return nil }
        return info[kSecCodeInfoUnique as String] as? Data
    }()

    /// A login item this build cannot read without the access dialog: it was
    /// saved by another ad-hoc build (or before items were tagged).
    static func isForeign(_ attributes: [String: Any], stamp: Data?) -> Bool {
        guard let stamp else { return false }
        return attributes[kSecAttrGeneric as String] as? Data != stamp
    }

    private static func loginItemIsForeign(_ account: Account) -> Bool {
        guard let stamp = buildStamp else { return false }
        var item: CFTypeRef?
        guard SecItemCopyMatching(presenceQuery(account, dataProtection: false) as CFDictionary, &item) == errSecSuccess,
              let attributes = item as? [String: Any] else { return false }
        return isForeign(attributes, stamp: stamp)
    }

    /// Asks for the secret — the one query the login keychain's ACL guards.
    static func secretQuery(_ account: Account = .gemini, dataProtection: Bool) -> [String: Any] {
        var query = baseQuery(account, dataProtection: dataProtection)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    /// Asks only whether an item exists. No `kSecReturnData`, so the login
    /// keychain answers without consulting the ACL — and without a dialog.
    static func presenceQuery(_ account: Account = .gemini, dataProtection: Bool) -> [String: Any] {
        var query = baseQuery(account, dataProtection: dataProtection)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    // MARK: - In-memory state

    private struct Memory {
        var version = UUID()
        var presence: Bool?
        /// The secret, once read. Every write goes through this type, so the
        /// copy stays true for the life of the process; an edit made behind
        /// Jot's back in Keychain Access takes effect at the next launch.
        /// Without this, a user who answered the ACL dialog with "Allow" (not
        /// "Always Allow") was asked again on every single dictation.
        var cachedKey: String?
        /// A stored item this build was refused. Never cleared by a probe —
        /// the item is still there — only by a save or a delete.
        var unreadable = false
    }

    /// A `Mutex` rather than an `NSLock` beside a `static var`: it makes the
    /// lock and the storage one value, so there is no way to reach the
    /// dictionary without holding the lock, and no shared mutable global for
    /// Swift 6 to object to.
    private static let memory = Mutex<[Account: Memory]>([:])

    private static func withMemory<T>(_ account: Account, _ body: (inout Memory) -> T) -> T {
        memory.withLock { body(&$0[account, default: Memory()]) }
    }

    /// The Keychain holds a key this build may not read: it was saved by an
    /// earlier build and the access dialog was declined. Re-entering the key
    /// fixes it.
    public static var isSavedKeyUnreadable: Bool { isSavedKeyUnreadable(.gemini) }

    public static func isSavedKeyUnreadable(_ account: Account) -> Bool {
        withMemory(account) { $0.unreadable }
    }

    /// A generation token lets requests detect replacement without keeping
    /// the secret in a session. The initial Keychain read is not a change.
    public static func credentialVersion(for account: Account) -> UUID {
        withMemory(account) { $0.version }
    }

    static func remember(key: String, _ account: Account = .gemini) {
        withMemory(account) {
            $0.version = UUID()
            $0.cachedKey = key
            $0.presence = true
            $0.unreadable = false
        }
    }

    /// nil forgets, so the next `hasKey` probes the Keychain again.
    static func recordPresence(_ present: Bool?, _ account: Account = .gemini) {
        withMemory(account) {
            $0.presence = present
            if present != true { $0.cachedKey = nil }
        }
    }

    static func recordUnreadable(_ account: Account = .gemini) {
        withMemory(account) {
            $0.unreadable = true
            $0.presence = false
            $0.cachedKey = nil
        }
    }

    /// Test hook: back to a fresh launch.
    static func resetMemory() {
        memory.withLock { $0 = [:] }
    }

    // MARK: - Read

    public static func loadAPIKey(_ account: Account = .gemini) -> String? {
        let known = withMemory(account) { ($0.cachedKey, $0.unreadable, $0.version) }
        if let key = known.0 { return key }
        // Already refused this launch: another query would only raise the
        // same dialog again.
        if known.1 { return nil }
        var denied = false
        for dataProtection in [true, false] {
            if !dataProtection, loginItemIsForeign(account) {
                // Another build's item: the read could only raise the dialog.
                denied = true
                continue
            }
            var item: CFTypeRef?
            let status = SecItemCopyMatching(secretQuery(account, dataProtection: dataProtection) as CFDictionary, &item)
            switch status {
            case errSecSuccess:
                guard let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
                    Log.permissions.error("KeychainStore: stored \(account.rawValue, privacy: .public) is not UTF-8 text")
                    recordPresence(false, account)
                    return nil
                }
                let accepted = withMemory(account) { memory in
                    guard memory.version == known.2 else { return false }
                    memory.cachedKey = key
                    memory.presence = true
                    memory.unreadable = false
                    return true
                }
                guard accepted else { return nil }
                if !dataProtection { promoteToDataProtection(key, account) }
                return key
            case errSecItemNotFound, errSecMissingEntitlement:
                continue
            default:
                denied = denied || isAccessDenied(status)
                Log.permissions.error(
                    "KeychainStore: read of \(account.rawValue, privacy: .public) failed (\(status)) in \(dataProtection ? "data-protection" : "login", privacy: .public) keychain"
                )
            }
        }
        if denied {
            // The item is there; this build may not read it. Treated as
            // missing for the rest of the launch, so the menu and Settings ask
            // for the key instead of every dictation raising the dialog anew.
            Log.permissions.info("KeychainStore: saved \(account.rawValue, privacy: .public) not readable by this build — asking for it again")
            recordUnreadable(account)
        } else {
            recordPresence(false, account)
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
    private static func promoteToDataProtection(_ key: String, _ account: Account) {
        let status = SecItemAdd(addAttributes(for: key, account, dataProtection: true) as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            SecItemDelete(baseQuery(account, dataProtection: false) as CFDictionary)
            Log.permissions.info("KeychainStore: \(account.rawValue, privacy: .public) moved from login to data-protection keychain")
        case errSecMissingEntitlement:
            break
        default:
            Log.permissions.info("KeychainStore: data-protection promotion skipped (\(status))")
        }
    }

    // MARK: - Presence, without a Keychain round trip

    /// Whether a Gemini key is stored. Answered from memory after the first
    /// probe: the menu-bar status asks on every `.idle`, including the one a
    /// key press publishes on its way to `.warming`, and a Keychain query on
    /// the main actor there put hundreds of ms between the press and the mic.
    /// The probe itself asks for attributes only, so it never raises the ACL
    /// dialog.
    public static var hasAPIKey: Bool { hasKey(.gemini) }

    public static func hasKey(_ account: Account) -> Bool {
        let known = withMemory(account) { $0.unreadable ? false : $0.presence }
        if let known { return known }
        let present = storedItemExists(account)
        recordPresence(present, account)
        return present
    }

    private static func storedItemExists(_ account: Account) -> Bool {
        for dataProtection in [true, false] {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(presenceQuery(account, dataProtection: dataProtection) as CFDictionary, &item)
            if status == errSecSuccess {
                // Present but another build's: ask for the key now, rather
                // than show it as stored and fail on the first dictation.
                if !dataProtection, let attributes = item as? [String: Any], isForeign(attributes, stamp: buildStamp) {
                    recordUnreadable(account)
                    return false
                }
                return true
            }
            if status != errSecItemNotFound && status != errSecMissingEntitlement {
                Log.permissions.error("KeychainStore: presence probe failed (\(status))")
            }
        }
        return false
    }

    // MARK: - Write

    /// What SecItemUpdate changes on an existing item. Must NOT carry the
    /// class/service/account search keys — those belong to the query.
    static func updateAttributes(for key: String, _ account: Account = .gemini, dataProtection: Bool) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecAttrLabel as String: "\(AppIdentity.displayName) — \(account.label)",
            kSecValueData as String: Data(key.utf8),
        ]
        if dataProtection {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        } else if let buildStamp {
            attributes[kSecAttrGeneric as String] = buildStamp
        }
        return attributes
    }

    /// A complete new item for SecItemAdd: the search keys plus the payload.
    static func addAttributes(for key: String, _ account: Account = .gemini, dataProtection: Bool) -> [String: Any] {
        baseQuery(account, dataProtection: dataProtection)
            .merging(updateAttributes(for: key, account, dataProtection: dataProtection)) { _, new in new }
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
    ///
    /// `notify: false` is for `CredentialSave`, which may still have an Azure
    /// resource to store beside the key before anyone acts on either.
    @discardableResult
    public static func saveAPIKey(_ key: String, account: Account = .gemini, notify: Bool = true) -> Bool {
        let refused = isSavedKeyUnreadable(account) || loginItemIsForeign(account)
        for dataProtection in [true, false] {
            let query = baseQuery(account, dataProtection: dataProtection)
            func replace() -> OSStatus {
                SecItemDelete(query as CFDictionary)
                return SecItemAdd(addAttributes(for: key, account, dataProtection: dataProtection) as CFDictionary, nil)
            }
            var status: OSStatus
            if !dataProtection, refused {
                status = replace()
            } else {
                status = SecItemUpdate(
                    query as CFDictionary,
                    updateAttributes(for: key, account, dataProtection: dataProtection) as CFDictionary
                )
            }
            if status == errSecItemNotFound {
                status = SecItemAdd(addAttributes(for: key, account, dataProtection: dataProtection) as CFDictionary, nil)
            } else if !dataProtection, isAccessDenied(status) {
                Log.permissions.info("KeychainStore: login item not writable by this build (\(status)) — replacing it")
                status = replace()
            }
            if status == errSecSuccess {
                // loadAPIKey reads data-protection first, so a leftover login
                // copy would only be shadowed — but a shadowed stale key is a
                // trap the day the build loses its entitlement.
                SecItemDelete(baseQuery(account, dataProtection: !dataProtection) as CFDictionary)
                // Before the notification: its observers ask `hasKey`.
                remember(key: key, account)
                Log.permissions.info("KeychainStore: \(account.rawValue, privacy: .public) saved (\(dataProtection ? "data-protection" : "login", privacy: .public) keychain)")
                // One name for every service's key: its observers (the menu
                // bar, the retry queue) react the same way to either.
                if notify { announceKeyChange(account) }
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

    static func announceKeyChange(_ account: Account) {
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey", userInfo: ["account": account.rawValue])
    }

    /// SecItemDelete and errSecMissingEntitlement (Apple Security, 2026-12-30).
    /// A build without a data-protection group uses the login keychain.
    static func removalSucceeded(_ status: OSStatus, dataProtection: Bool) -> Bool {
        status == errSecSuccess || status == errSecItemNotFound
            || (dataProtection && status == errSecMissingEntitlement)
    }

    /// True if both stores available to this build are clear, including
    /// an already empty account. Never report a failed deletion as success.
    @MainActor
    public static func deleteAPIKey(account: Account = .gemini, notify: Bool = false) -> Bool {
        PendingSave.invalidate(account)
        var cleared = true
        var changed = false
        for dataProtection in [true, false] {
            let status = SecItemDelete(baseQuery(account, dataProtection: dataProtection) as CFDictionary)
            if status == errSecSuccess { changed = true }
            if !removalSucceeded(status, dataProtection: dataProtection) {
                Log.permissions.error("KeychainStore: deletion failed (\(status))")
                cleared = false
            }
        }
        withMemory(account) { $0 = Memory(presence: cleared ? false : nil) }
        if notify, changed || !cleared {
            announceKeyChange(account)
        }
        return cleared
    }
}
