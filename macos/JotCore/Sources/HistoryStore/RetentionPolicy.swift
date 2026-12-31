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

import AVFoundation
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
    @discardableResult
    public static func purgeAudioIfNeverKeep(
        meta: SessionMeta, folder: URL,
        audioRetentionDays: Int = SettingsStore().audioRetentionDays
    ) -> Int {
        // The meta on disk must hold the words too, not only the one in memory:
        // if its write was refused (a full disk), the recording is the only
        // copy of them that survives a relaunch.
        guard audioRetentionDays < 0, isPurgeEligible(meta, audioRetentionDays: audioRetentionDays),
              let onDisk = SessionMeta.read(from: folder), onDisk.supportsUpdates,
              onDisk.id == meta.id, onDisk.rawTranscript == meta.rawTranscript,
              onDisk.cleanedTranscript == meta.cleanedTranscript,
              isPurgeEligible(onDisk, audioRetentionDays: audioRetentionDays) else { return 0 }
        return removeAudio(in: folder, includeMaster: true)
    }

    /// The run ID distinguishes a file still being encoded from a previous
    /// process's leftovers without relying on a timeout or filesystem clock.
    static func uploadURL(in folder: URL) -> URL {
        folder.appendingPathComponent("audio.\(SessionMeta.currentRunID.uuidString).\(UUID().uuidString).flac")
    }

    private static func abandonedUpload(_ name: String) -> Bool {
        if name == "audio.flac" { return true }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard (parts.count == 3 || parts.count == 4), parts.first == "audio", parts.last == "flac",
              parts[1].count == 36, let id = UUID(uuidString: String(parts[1])) else { return false }
        if parts.count == 3 { return true } // Pre-0.4 encodes had no run ID.
        return id != SessionMeta.currentRunID && parts[2].count == 36 && UUID(uuidString: String(parts[2])) != nil
    }

    // Foundation URLResourceValues and FileManager.removeItem(at:), 2026-12-31.
    // Removing a directory is recursive. Never apply that to a name alone.
    @discardableResult
    static func removeAudioFile(_ url: URL) -> Bool {
        do {
            let item = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard item.isRegularFile == true, item.isSymbolicLink == false else { return false }
            try FileManager.default.removeItem(at: url)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return false
        } catch {
            Log.history.error("RetentionPolicy: an audio file could not be removed (\((error as NSError).code))")
            return false
        }
    }

    // A nonempty CAF can be header-only or truncated. Read the master only
    // when an orphan might hold the last usable audio. AVAudioFile.length
    // and read(into:frameCount:), Apple reference checked 2026-12-31.
    private static func usableMaster(in folder: URL) throws -> Bool {
        let url = FileLayout.audioCAF(in: folder)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isReadable == true, values.isSymbolicLink == false else { return false }
        let file = try AVAudioFile(forReading: url)
        var left = file.length
        guard left > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else {
            return false
        }
        while left > 0 {
            let count = AVAudioFrameCount(min(left, Int64(buffer.frameCapacity)))
            try file.read(into: buffer, frameCount: count)
            guard buffer.frameLength > 0 else { return false }
            left -= Int64(buffer.frameLength)
        }
        return true
    }

    private static func removeAudio(in folder: URL, includeMaster: Bool) -> Int {
        do {
            guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { return 0 }
            let items = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            if !includeMaster {
                // A failed recording might have no other surviving copy.
                guard items.contains(where: { abandonedUpload($0.lastPathComponent) }),
                      try usableMaster(in: folder) else { return 0 }
            }
            var removed = 0
            for item in items where (includeMaster && item.lastPathComponent == "audio.caf") ||
                abandonedUpload(item.lastPathComponent) {
                if removeAudioFile(item) { removed += 1 }
            }
            return removed
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return 0
        } catch {
            Log.history.error("RetentionPolicy: could not inspect a recording (\((error as NSError).code))")
            return 0
        }
    }

    /// A partial transcript is not yet the transcript "never keep" waits for:
    /// the recording holds the only copy of the words it is missing, so it
    /// stays until a Retry hears the rest or the user deletes the row. A
    /// setting in days already gives the user that long, and expires it.
    private static func isPurgeEligible(_ meta: SessionMeta, audioRetentionDays: Int) -> Bool {
        if audioRetentionDays < 0, meta.isPartial { return false }
        return meta.rawTranscript != nil || meta.status == .silent
    }

    @discardableResult
    public func purgeExpiredAudio(
        recordingsRoot: URL = FileLayout.recordingsRoot, now: Date = Date(), cleanOrphans: Bool = false
    ) -> Int {
        // 0 = keep forever; -1 = "Never keep audio": purge immediately once a
        // transcript exists (audit #2 — this option previously did NOTHING).
        guard audioRetentionDays != 0 || cleanOrphans else { return 0 }
        let cutoff = audioRetentionDays < 0
            ? now.addingTimeInterval(60) // everything eligible, incl. just-finished
            : now.addingTimeInterval(-Double(audioRetentionDays) * 86_400)
        var purged = 0
        for folder in FileLayout.sessionFolders(in: recordingsRoot) {
            // Transcript-less cancelled rows are retention-IMMUNE: their audio is
            // the only artifact (the >=10s keep rule preserved it precisely so
            // Retry works), and History advertises "audio kept". Purging it made
            // that row a lie with a dead-end Retry (production pass 2).
            if audioRetentionDays != 0, let meta = SessionMeta.read(from: folder),
               meta.supportsUpdates, meta.startedAt < cutoff,
               Self.isPurgeEligible(meta, audioRetentionDays: audioRetentionDays) {
                // Settings can change while a background sweep walks the folders.
                if followsSettings && SettingsStore().audioRetentionDays != audioRetentionDays { return purged }
                purged += Self.removeAudio(in: folder, includeMaster: true)
            } else if cleanOrphans {
                purged += Self.removeAudio(in: folder, includeMaster: false)
            }
        }
        if purged > 0 { Log.history.info("RetentionPolicy: removed \(purged) audio file(s)") }
        return purged
    }
}

extension HistoryStore {
    /// Retention still applies when SQLite is unavailable. A missing folder
    /// belongs to a deleted recording and must not be republished.
    public static func indexAndPurge(
        meta: SessionMeta, folder: URL, store: HistoryStore?,
        audioRetentionDays: Int = SettingsStore().audioRetentionDays
    ) {
        store?.upsert(meta: meta, folder: folder, checkFolder: true)
        RetentionPolicy.purgeAudioIfNeverKeep(meta: meta, folder: folder, audioRetentionDays: audioRetentionDays)
    }

    /// Persists `meta` and immediately purges audio under the "never keep" policy.
    /// A failed write leaves the audio available for another attempt.
    @discardableResult
    func persistAndPurge(meta: SessionMeta, folder: URL, audioRetentionDays: Int) -> Bool {
        guard persist(meta: meta, folder: folder) else { return false }
        RetentionPolicy.purgeAudioIfNeverKeep(meta: meta, folder: folder, audioRetentionDays: audioRetentionDays)
        return true
    }
}
