// Copyright 2026 Google LLC
// Copyright 2026 Mansour Damanpak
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

/// One-shot upgrades from the app's pre-rename identities (`Jot2` and
/// `Google Transcribe`) so History, recordings, settings, and Dictionary
/// survive seamlessly. Must run before anything opens History or Keychain.
public enum IdentityMigration {
    private struct LegacyIdentity {
        let label: String
        let bundleID: String
        let folder: String
        let migratedFlag: String
        let defaultKeys: [String]? // nil = copy all keys in persistent domain
        let dropOldDomain: Bool
        let legacyKeychainService: String?
    }

    private static let identities: [LegacyIdentity] = [
        // Side-by-side "Jot2" build: leave old defaults & Keychain untouched
        // (reading another bundle's Keychain item raises an ACL dialog).
        LegacyIdentity(
            label: "WhisperJotMigration",
            bundleID: "com.ammaar.jot2",
            folder: "Jot2",
            migratedFlag: "didMigrateFromJot2",
            defaultKeys: nil,
            dropOldDomain: false,
            legacyKeychainService: nil
        ),
        // Original "Google Transcribe" identity.
        LegacyIdentity(
            label: "LegacyMigration",
            bundleID: "com.google.transcribe",
            folder: "Google Transcribe",
            migratedFlag: "didMigrateFromGoogleTranscribe",
            defaultKeys: [
                "smartFormatting", "doubleTapLock", "showIdleIndicator", "soundsEnabled",
                "hotkeyKey", "endpointOverride", "transcribeModelOverride",
                "audioRetentionDays", "gateTrips", "dictionaryEntries", "hasCompletedOnboarding",
                "experimentalNoiseHandling", "smartTranscription",
                "shouldAnnounceSmartRestored",
            ],
            dropOldDomain: true,
            legacyKeychainService: "com.google.transcribe"
        ),
    ]

    public static func runIfNeeded() {
        let defaults = UserDefaults.standard
        for identity in identities {
            // Previous builds set the defaults flag even after a failed move.
            // Reconcile folders once independently and retry only failed moves.
            let folderFlag = identity.migratedFlag + "Recordings"
            if !defaults.bool(forKey: folderFlag), migrateFolder(for: identity) {
                defaults.set(true, forKey: folderFlag)
            }
            guard !defaults.bool(forKey: identity.migratedFlag) else { continue }
            migrateDefaults(for: identity, into: defaults)
            if let service = identity.legacyKeychainService {
                migrateKeychainKey(service: service)
            }
            defaults.set(true, forKey: identity.migratedFlag)
            Log.session.info("\(identity.label, privacy: .public): completed")
        }
    }

    private static func migrateFolder(for identity: LegacyIdentity) -> Bool {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return false }
        let old = base.appendingPathComponent(identity.folder, isDirectory: true)
        let new = FileLayout.appSupportRoot
        guard old != new, fm.fileExists(atPath: old.path) else { return true }
        guard !fm.fileExists(atPath: new.path) else {
            // Another migration or existing install already owns the folder:
            // adopt session folders individually so HistoryStore.reindex picks them up.
            return adoptRecordings(from: old, into: new, label: identity.label)
        }
        do {
            try fm.moveItem(at: old, to: new)
            Log.session.info("\(identity.label, privacy: .public): moved Application Support folder")
            return true
        } catch {
            Log.session.error("\(identity.label, privacy: .public): folder move failed: \(error)")
            return false
        }
    }

    private static func adoptRecordings(from oldRoot: URL, into newRoot: URL, label: String) -> Bool {
        let fm = FileManager.default
        let oldRecordings = oldRoot.appendingPathComponent("recordings", isDirectory: true)
        guard fm.fileExists(atPath: oldRecordings.path) else { return true }
        let newRecordings = newRoot.appendingPathComponent("recordings", isDirectory: true)
        do {
            try fm.createDirectory(at: newRecordings, withIntermediateDirectories: true)
        } catch {
            Log.session.error("\(label, privacy: .public): cannot create recordings/ to adopt into: \(error)")
            return false
        }
        var complete = true
        var adopted = 0
        for folder in FileLayout.sessionFolders(in: oldRecordings) {
            let destination = newRecordings.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
            guard !fm.fileExists(atPath: destination.path) else { continue }
            do {
                try fm.moveItem(at: folder, to: destination)
                adopted += 1
            } catch {
                complete = false
                Log.session.error("\(label, privacy: .public): could not adopt \(folder.lastPathComponent, privacy: .public): \(error)")
            }
        }
        if adopted > 0 {
            Log.session.info("\(label, privacy: .public): adopted \(adopted) recording(s) from legacy folder")
        }
        return complete
    }

    private static func migrateDefaults(for identity: LegacyIdentity, into defaults: UserDefaults) {
        var moved = 0
        if let keys = identity.defaultKeys {
            guard let old = UserDefaults(suiteName: identity.bundleID) else { return }
            for key in keys where defaults.object(forKey: key) == nil {
                if let value = old.object(forKey: key) {
                    defaults.set(value, forKey: key)
                    moved += 1
                }
            }
        } else if let old = defaults.persistentDomain(forName: identity.bundleID) {
            for (key, value) in old where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
                moved += 1
            }
        }
        if identity.dropOldDomain {
            defaults.removePersistentDomain(forName: identity.bundleID)
        }
        if moved > 0 {
            Log.session.info("\(identity.label, privacy: .public): copied \(moved) defaults key(s)")
        }
    }

    private static func migrateKeychainKey(service: String) {
        guard !KeychainStore.hasAPIKey else { return }
        var found: String?
        for dataProtection in [true, false] {
            var query = legacyKeychainQuery(service: service, dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
               let data = item as? Data, let key = String(data: data, encoding: .utf8) {
                found = key
                break
            }
        }
        guard let found, KeychainStore.saveAPIKey(found) else { return }
        for dataProtection in [true, false] {
            SecItemDelete(legacyKeychainQuery(service: service, dataProtection: dataProtection) as CFDictionary)
        }
        Log.permissions.info("LegacyMigration: API key re-homed to the new Keychain service")
    }

    private static func legacyKeychainQuery(service: String, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "gemini-api-key",
        ]
        if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }
}
