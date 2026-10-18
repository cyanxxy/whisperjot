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

/// The app's on-disk and Keychain identity, read from Info.plist so a side-by-side
/// build (e.g. "Jot2") gets its own History folder and API-key item instead of
/// sharing — and recovering, and draining — the installed Jot's sessions.
/// project.yml is the single place that sets these; the defaults are Jot's own.
public enum AppIdentity {
    /// Display name for in-app chrome (sidebar title, About, menu tooltip).
    public static var displayName: String {
        info("CFBundleDisplayName") ?? "Jot"
    }

    /// Folder under ~/Library/Application Support.
    public static var storageFolderName: String {
        info("JotStorageFolder") ?? "Jot"
    }

    /// Keychain service the Gemini key is stored under.
    public static var keychainService: String {
        info("JotKeychainService") ?? "com.ammaar.jot"
    }

    /// Who the About page credits, when a build is someone else's take on Jot
    /// (`JotCreator` in project.yml). nil = Jot itself, credited to its author.
    public static var creator: String? {
        info("JotCreator")
    }

    private static func info(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty else { return nil }
        return value
    }
}
