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

/// One-shot move from the side-by-side "Jot2" build (bundle id
/// com.ammaar.jot2) to WhisperJot's own identity. History, recordings and
/// every setting — the Dictionary included — come along.
///
/// What cannot come along: API keys (the Keychain shows a password dialog to a
/// new app reading another's item, so they are asked for once in Settings,
/// see KeychainStore) and macOS permissions (keyed by bundle id; onboarding
/// asks again). The old defaults domain and Keychain items are left in place,
/// untouched, so nothing is destroyed by the move.
public enum WhisperJotMigration {
    private static let previousBundleID = "com.ammaar.jot2"
    private static let previousFolder = "Jot2"
    private static let migratedFlag = "didMigrateFromJot2"

    public static func runIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: migratedFlag) else { return }
        moveAppSupportFolder()
        copyDefaults()
        defaults.set(true, forKey: migratedFlag)
        Log.session.info("WhisperJotMigration: completed")
    }

    /// recordings/ + history.sqlite move wholesale; must run before anything
    /// opens the store.
    private static func moveAppSupportFolder() {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let old = base.appendingPathComponent(previousFolder, isDirectory: true)
        let new = FileLayout.appSupportRoot
        guard old != new, fm.fileExists(atPath: old.path) else { return }
        guard !fm.fileExists(atPath: new.path) else {
            // This build already has a data folder — usually because the OTHER
            // legacy migration got there first. Take the recordings across
            // rather than leaving a whole History orphaned with nothing logged;
            // reindex will rebuild their rows.
            Log.session.info("WhisperJotMigration: \(previousFolder, privacy: .public) found alongside an existing folder — adopting its recordings")
            LegacyFolderAdoption.adoptRecordings(from: old, into: new, label: "WhisperJotMigration")
            return
        }
        do {
            try fm.moveItem(at: old, to: new)
            Log.session.info("WhisperJotMigration: moved Application Support folder")
        } catch {
            Log.session.error("WhisperJotMigration: folder move failed: \(error)")
        }
    }

    /// Every key the old build stored, unless this build already has its own.
    private static func copyDefaults() {
        let defaults = UserDefaults.standard
        guard let old = defaults.persistentDomain(forName: previousBundleID) else { return }
        var copied = 0
        for (key, value) in old where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
            copied += 1
        }
        Log.session.info("WhisperJotMigration: copied \(copied) setting(s)")
    }
}
