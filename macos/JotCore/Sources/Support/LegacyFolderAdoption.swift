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

/// Adopting a previous identity's data folder when this build already has one.
///
/// The app has been renamed twice, so a long-standing user can have TWO old
/// folders ("Jot2" and "Google Transcribe"). Both migrations move their folder
/// wholesale, and both guard on "the new folder does not exist yet" — so
/// whichever ran second found the folder already there and returned, silently
/// orphaning a whole History, with nothing logged.
///
/// Nothing here deletes or overwrites: recordings move across one session
/// folder at a time (their names are timestamp + id, so collisions mean the
/// same session), and the old index is left where it is. Moving the folders is
/// enough on its own, because `HistoryStore.reindex` rebuilds rows from each
/// `meta.json` — including salvaging any whose meta no longer reads.
enum LegacyFolderAdoption {
    /// Moves session folders from a previous identity's `recordings/` into this
    /// one, returning how many were adopted.
    @discardableResult
    static func adoptRecordings(from oldRoot: URL, into newRoot: URL, label: String) -> Int {
        let fm = FileManager.default
        let oldRecordings = oldRoot.appendingPathComponent("recordings", isDirectory: true)
        guard fm.fileExists(atPath: oldRecordings.path) else { return 0 }

        let newRecordings = newRoot.appendingPathComponent("recordings", isDirectory: true)
        do {
            try fm.createDirectory(at: newRecordings, withIntermediateDirectories: true)
        } catch {
            Log.session.error("\(label, privacy: .public): cannot create recordings/ to adopt into: \(error)")
            return 0
        }

        let folders = (try? fm.contentsOfDirectory(at: oldRecordings, includingPropertiesForKeys: nil)) ?? []
        var adopted = 0
        for folder in folders where folder.hasDirectoryPath {
            let destination = newRecordings.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
            // Same name means the same session — keep what is already here.
            guard !fm.fileExists(atPath: destination.path) else { continue }
            do {
                try fm.moveItem(at: folder, to: destination)
                adopted += 1
            } catch {
                Log.session.error("\(label, privacy: .public): could not adopt \(folder.lastPathComponent, privacy: .public): \(error)")
            }
        }
        if adopted > 0 {
            Log.session.info("\(label, privacy: .public): adopted \(adopted) recording(s) from a second legacy folder")
        }
        return adopted
    }
}
