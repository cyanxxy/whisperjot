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

import Security
import XCTest
@testable import JotCore

/// Query construction only — the suite never touches the real Keychain.
final class KeychainStoreTests: XCTestCase {

    @MainActor
    func testRemovingOrReplacingAKeySupersedesOutstandingChecksForOnlyThatAccount() {
        let first = KeychainStore.PendingSave(for: .gemini)
        let other = KeychainStore.PendingSave(for: .openAI)
        defer { other.finish() }
        let replacement = KeychainStore.PendingSave(for: .gemini)
        XCTAssertFalse(first.isCurrent)
        first.finish()
        XCTAssertTrue(replacement.isCurrent)
        KeychainStore.PendingSave.invalidate(.gemini)
        XCTAssertFalse(replacement.isCurrent)
        XCTAssertTrue(other.isCurrent)
        let later = KeychainStore.PendingSave(for: .gemini)
        XCTAssertTrue(later.isCurrent)
        later.finish()
        XCTAssertFalse(later.isCurrent)
    }

    func testKeyRemovalReportsPermissionAndStorageFailures() {
        for protected in [true, false] {
            for status in [errSecSuccess, errSecItemNotFound] {
                XCTAssertTrue(KeychainStore.removalSucceeded(status, dataProtection: protected))
            }
            for status in [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecNotAvailable] {
                XCTAssertFalse(KeychainStore.removalSucceeded(status, dataProtection: protected))
            }
            XCTAssertEqual(KeychainStore.removalSucceeded(errSecMissingEntitlement, dataProtection: protected), protected)
        }
    }

    /// SecItemUpdate rejects an attributes dictionary that carries the search
    /// keys (errSecParam). Had this regressed, every save would fail — and
    /// since the save no longer deletes first, it would fail SAFELY, but the
    /// user could never replace a key again.
    func testUpdateAttributesCarryOnlyThePayload() {
        for dataProtection in [true, false] {
            let attributes = KeychainStore.updateAttributes(for: "k", dataProtection: dataProtection)
            XCTAssertNil(attributes[kSecClass as String])
            XCTAssertNil(attributes[kSecAttrService as String])
            XCTAssertNil(attributes[kSecAttrAccount as String])
            XCTAssertNil(attributes[kSecUseDataProtectionKeychain as String])
            XCTAssertEqual(attributes[kSecValueData as String] as? Data, Data("k".utf8))
        }
    }

    func testAddAttributesAreACompleteItem() {
        let attributes = KeychainStore.addAttributes(for: "k", dataProtection: true)
        XCTAssertEqual(attributes[kSecClass as String] as! CFString, kSecClassGenericPassword)
        XCTAssertNotNil(attributes[kSecAttrService as String])
        XCTAssertNotNil(attributes[kSecAttrAccount as String])
        XCTAssertEqual(attributes[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as! CFString, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        XCTAssertEqual(attributes[kSecValueData as String] as? Data, Data("k".utf8))

        let login = KeychainStore.addAttributes(for: "k", dataProtection: false)
        XCTAssertNil(login[kSecUseDataProtectionKeychain as String])
        XCTAssertNil(login[kSecAttrAccessible as String])
    }

    /// An ad-hoc build reads only the login items it tagged itself; any other
    /// item would raise the access dialog, so it is treated as refused unread.
    func testOnlyThisBuildsLoginItemsCountAsReadable() {
        let mine = Data([1, 2, 3])
        XCTAssertFalse(KeychainStore.isForeign([kSecAttrGeneric as String: mine], stamp: mine))
        XCTAssertTrue(KeychainStore.isForeign([kSecAttrGeneric as String: Data([9])], stamp: mine))
        XCTAssertTrue(KeychainStore.isForeign([:], stamp: mine), "untagged = saved by an older build")
        // A signed build has no stamp: its ACL follows the signing identity.
        XCTAssertFalse(KeychainStore.isForeign([:], stamp: nil))
    }

    func testLoginItemsAreTaggedWithTheBuildStamp() {
        let login = KeychainStore.updateAttributes(for: "k", dataProtection: false)
        XCTAssertEqual(login[kSecAttrGeneric as String] as? Data, KeychainStore.buildStamp)
        XCTAssertNil(KeychainStore.updateAttributes(for: "k", dataProtection: true)[kSecAttrGeneric as String])
    }

    /// The key-press path asks this on every `.idle`; it must be memory, not
    /// SecItemCopyMatching. Recorded either way round, so the assertion holds
    /// whether or not the machine running the suite has a real key stored.
    func testPresenceIsAnsweredFromMemoryOnceKnown() {
        defer { KeychainStore.recordPresence(nil) }
        KeychainStore.recordPresence(true)
        XCTAssertTrue(KeychainStore.hasAPIKey)
        KeychainStore.recordPresence(false)
        XCTAssertFalse(KeychainStore.hasAPIKey)
    }

    /// The login keychain's ACL guards the SECRET only. A presence probe that
    /// asked for data would raise the "wants to use your confidential
    /// information" dialog on every menu-bar refresh of an ad-hoc build.
    func testPresenceProbeNeverAsksForTheSecret() {
        for dataProtection in [true, false] {
            let query = KeychainStore.presenceQuery(dataProtection: dataProtection)
            XCTAssertNil(query[kSecReturnData as String])
            XCTAssertEqual(query[kSecReturnAttributes as String] as? Bool, true)
            XCTAssertEqual(query[kSecAttrService as String] as? String, AppIdentity.keychainService)
        }
        let secret = KeychainStore.secretQuery(dataProtection: false)
        XCTAssertEqual(secret[kSecReturnData as String] as? Bool, true)
    }

    /// Once read (or saved), the secret is served from memory: a user who
    /// answered the dialog with "Allow" rather than "Always Allow" was asked
    /// again on every dictation.
    func testSecretIsServedFromMemoryOnceKnown() {
        defer { KeychainStore.recordPresence(nil) }
        KeychainStore.remember(key: "k-123")
        XCTAssertEqual(KeychainStore.loadAPIKey(), "k-123")
        XCTAssertTrue(KeychainStore.hasAPIKey)
        // Forgetting presence drops the secret with it — a stale copy must
        // not outlive a delete.
        KeychainStore.recordPresence(false)
        XCTAssertFalse(KeychainStore.hasAPIKey)
    }

    /// A refused read is asked once per launch. The dialog wants the login
    /// keychain's password; when that has drifted from the Mac's own, every
    /// further dictation raised it again with no way through.
    func testRefusedKeyIsAskedForOnceThenTreatedAsMissing() {
        defer { KeychainStore.resetMemory() }
        KeychainStore.recordUnreadable()
        XCTAssertTrue(KeychainStore.isSavedKeyUnreadable)
        XCTAssertNil(KeychainStore.loadAPIKey())
        XCTAssertFalse(KeychainStore.hasAPIKey)
        // A re-entered key is this build's own, and readable again.
        KeychainStore.remember(key: "k-456")
        XCTAssertFalse(KeychainStore.isSavedKeyUnreadable)
        XCTAssertEqual(KeychainStore.loadAPIKey(), "k-456")
        XCTAssertTrue(KeychainStore.hasAPIKey)
    }

    /// Only real refusals count: "not found" and the missing-entitlement
    /// fallback are ordinary answers, not a dialog that was declined.
    func testDeniedStatusesAreNotMistakenForAbsence() {
        XCTAssertTrue(KeychainStore.isAccessDenied(errSecUserCanceled))
        XCTAssertTrue(KeychainStore.isAccessDenied(errSecAuthFailed))
        XCTAssertTrue(KeychainStore.isAccessDenied(errSecInteractionNotAllowed))
        XCTAssertFalse(KeychainStore.isAccessDenied(errSecItemNotFound))
        XCTAssertFalse(KeychainStore.isAccessDenied(errSecMissingEntitlement))
        XCTAssertFalse(KeychainStore.isAccessDenied(errSecSuccess))
    }
}
