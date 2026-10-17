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
}
