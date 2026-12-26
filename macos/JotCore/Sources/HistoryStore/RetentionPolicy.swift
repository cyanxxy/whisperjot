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

/// Audio retention (the setting Superwhisper lacks): purge audio files after N
/// days while KEEPING transcripts + meta forever (until the user deletes them).
/// Audio is never deleted before a transcript exists — that would break Retry.
public struct RetentionPolicy: Sendable {
    public var audioRetentionDays: Int

    private let followsSettings: Bool

    public init(audioRetentionDays: Int? = nil) {
        followsSettings = audioRetentionDays == nil
        self.audioRetentionDays = audioRetentionDays ?? SettingsStore().audioRetentionDays
    }

    /// "Never keep audio" for ONE session, the moment its transcript exists.
    /// Every path that finishes a session calls this — the live coordinator,
    /// the retry drain, crash recovery — or rows finished in the background
    /// keep their audio until the next 6-hourly sweep, which is not "never".
    /// Same eligibility rule as the sweep: never before a transcript exists.
    public static func purgeAudioIfNeverKeep(
        meta: SessionMeta, folder: URL,
        audioRetentionDays: Int = SettingsStore().audioRetentionDays
    ) {
        // The meta on disk must hold the words too, not only the one in memory:
        // if its write was refused (a full disk), the recording is the only
        // copy of them that survives a relaunch.
        guard audioRetentionDays < 0, isPurgeEligible(meta, audioRetentionDays: audioRetentionDays),
              let onDisk = SessionMeta.read(from: folder),
              onDisk.id == meta.id, onDisk.rawTranscript == meta.rawTranscript,
              onDisk.cleanedTranscript == meta.cleanedTranscript,
              isPurgeEligible(onDisk, audioRetentionDays: audioRetentionDays) else { return }
        _ = removeAudio(in: folder)
    }

    private static func removeAudio(in folder: URL) -> Int {
        var removed = 0
        for audio in [FileLayout.audioCAF(in: folder), FileLayout.audioFLAC(in: folder)]
        where FileManager.default.fileExists(atPath: audio.path) {
            try? FileManager.default.removeItem(at: audio)
            removed += 1
        }
        return removed
    }

    /// A partial transcript is not yet the transcript "never keep" waits for:
    /// the recording holds the only copy of the words it is missing, so it
    /// stays until a Retry hears the rest or the user deletes the row. A
    /// setting in days already gives the user that long, and expires it.
    private static func isPurgeEligible(_ meta: SessionMeta, audioRetentionDays: Int) -> Bool {
        if audioRetentionDays < 0, meta.isPartial { return false }
        return meta.rawTranscript != nil || meta.status == .silent
    }

    public func purgeExpiredAudio(recordingsRoot: URL = FileLayout.recordingsRoot, now: Date = Date()) {
        // 0 = keep forever; -1 = "Never keep audio": purge immediately once a
        // transcript exists (audit #2 — this option previously did NOTHING).
        guard audioRetentionDays != 0 else { return }
        let cutoff = audioRetentionDays < 0
            ? now.addingTimeInterval(60) // everything eligible, incl. just-finished
            : now.addingTimeInterval(-Double(audioRetentionDays) * 86_400)
        var purged = 0
        for folder in FileLayout.sessionFolders(in: recordingsRoot) {
            // Transcript-less cancelled rows are retention-IMMUNE: their audio is
            // the only artifact (the >=10s keep rule preserved it precisely so
            // Retry works), and History advertises "audio kept". Purging it made
            // that row a lie with a dead-end Retry (production pass 2).
            guard let meta = SessionMeta.read(from: folder),
                  meta.startedAt < cutoff,
                  Self.isPurgeEligible(meta, audioRetentionDays: audioRetentionDays)
            else { continue }
            // Settings can change while a background sweep walks the folders.
            if followsSettings && SettingsStore().audioRetentionDays != audioRetentionDays { return }
            purged += Self.removeAudio(in: folder)
        }
        if purged > 0 {
            Log.history.info("RetentionPolicy: purged \(purged) audio file(s) older than \(self.audioRetentionDays)d")
        }
    }
}

extension HistoryStore {
    /// Persists `meta` and immediately purges audio under the "never keep" policy.
    /// A failed write leaves the audio available for another attempt.
    @discardableResult
    func persistAndPurge(meta: SessionMeta, folder: URL, audioRetentionDays: Int) -> Bool {
        guard persist(meta: meta, folder: folder) else { return false }
        RetentionPolicy.purgeAudioIfNeverKeep(meta: meta, folder: folder, audioRetentionDays: audioRetentionDays)
        return true
    }
}
