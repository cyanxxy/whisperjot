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

/// Launch-time crash recovery (F14, critic reconciliation #8):
/// the MOST RECENT interrupted session is auto-transcribed (that's the one the
/// user actually lost mid-flow); older interrupted folders become manual
/// "Recovered — Retry" rows. Never auto-insert — the focus context is gone.
@MainActor
public final class RecoveryScanner {
    private let store: HistoryStore
    private let transcription: TranscriptionServicing
    private let audioRetentionDays: () -> Int
    /// Sessions started after this belong to THIS process. The hotkey is armed
    /// before the scan runs, so a dictation begun in the first second after
    /// launch is "recording" in the index too — it is live, not interrupted.
    private let launchedAt: Date

    public var onRecovered: ((String) -> Void)?

    public init(
        store: HistoryStore,
        transcription: TranscriptionServicing,
        launchedAt: Date = Date(),
        audioRetentionDays: @escaping () -> Int = { SettingsStore().audioRetentionDays }
    ) {
        self.store = store
        self.transcription = transcription
        self.launchedAt = launchedAt
        self.audioRetentionDays = audioRetentionDays
    }

    public func scanAndRecover() async {
        // The reindex walks every recording folder and decodes every meta.json —
        // unbounded as history grows, and the hotkey is already armed by now, so
        // a key press would queue behind it on the main actor.
        let store = self.store
        await Task.detached(priority: .utility) { store.reindex() }.value
        let interrupted = store.interruptedRecords().filter { $0.startedAt < launchedAt }
        guard !interrupted.isEmpty else { return }
        Log.history.info("RecoveryScanner: \(interrupted.count) interrupted session(s) found")

        for (index, record) in interrupted.enumerated() {
            let folder = record.folderURL
            guard var meta = SessionMeta.read(from: folder) else { continue }

            // Crashed AFTER the transcript was stored (mid-insertion): the text
            // exists — surface it without re-uploading anything (audit L18).
            // MUST come before the audio check: under "Never keep audio" the CAF
            // is already purged, and the old order buried the recovered WORDS
            // as a dead-end "no_audio_file" failure (production pass 2, P0).
            if meta.rawTranscript != nil {
                meta.status = .recovered
                guard store.persist(meta: meta, folder: folder) else { continue }
                RetentionPolicy.purgeAudioIfNeverKeep(meta: meta, folder: folder, audioRetentionDays: audioRetentionDays())
                if index == 0 {
                    onRecovered?("Recovered your last dictation — it's in History")
                }
                continue
            }

            let cafURL = FileLayout.audioCAF(in: folder)
            guard FileManager.default.fileExists(atPath: cafURL.path) else {
                meta.status = .failed
                meta.errorCode = "no_audio_file"
                store.persist(meta: meta, folder: folder)
                continue
            }

            if index == 0 {
                // Auto-transcribe only the most recent (quota-respectful).
                do {
                    // Crashed sessions never wrote a duration — estimate from the
                    // CAF so the network deadline scales properly (audit #7).
                    let duration = meta.audioDurationSeconds
                        ?? FileLayout.estimatedDuration(ofCAF: cafURL)
                        ?? 60
                    let context = DictationContext(
                        targetAppBundleID: meta.targetAppBundleID,
                        targetAppName: meta.targetAppName
                    )
                    let result = try await transcription.transcribe(
                        audioURL: cafURL, durationSeconds: duration, context: context
                    )
                    meta.rawTranscript = result.rawTranscript
                    meta.cleanedTranscript = result.cleanedTranscript
                    meta.modelID = result.modelID
                    meta.status = .recovered // text ready, user decides in History — never on the clipboard
                    // Deleted while the upload ran (Delete All at launch): stay deleted.
                    guard store.persist(meta: meta, folder: folder) else { continue }
                    RetentionPolicy.purgeAudioIfNeverKeep(meta: meta, folder: folder, audioRetentionDays: audioRetentionDays())
                    onRecovered?("Recovered your last dictation — it's in History")
                    Log.history.info("RecoveryScanner: recovered \(record.id, privacy: .public)")
                } catch {
                    classifyFailure(error, meta: meta, folder: folder)
                }
            } else {
                // Older interruptions: keep audio, mark for manual retry. The
                // "recovered" code keeps them out of automatic drains — always
                // set, or an interruption that already carried a code (e.g.
                // engine_died) would upload on its own at the next drain.
                if let previous = meta.errorCode, previous != "recovered", meta.errorMessage == nil {
                    meta.errorMessage = previous
                }
                meta.status = .queuedForRetry
                meta.errorCode = "recovered"
                store.persist(meta: meta, folder: folder)
            }
        }
    }

    /// Same classification as the retry drain. "Waiting for network" is only
    /// true for failures the network can fix: a rejected key, a spent quota,
    /// a bad model or an unreadable CAF must say so, or the row promises a
    /// retry that can never succeed.
    private func classifyFailure(_ error: Error, meta original: SessionMeta, folder: URL) {
        var meta = original
        // Path state is unknown this early; it doesn't matter — offline and
        // transient both land in the queue, which tells them apart later.
        switch RetryDisposition.classify(error, online: true) {
        case .offline:
            meta.status = .queuedForRetry
            meta.errorCode = "offline"
        case .transient(let code):
            meta.status = .queuedForRetry
            meta.errorCode = code
        case .throttled:
            meta.status = .queuedForRetry
            meta.errorCode = "rate_limit"
        case .accountWall(_, let code):
            // failed + "auth"/"quota": re-sent on the next launch, key change
            // or (quota) new quota day — exactly when they can succeed.
            meta.status = .failed
            meta.errorCode = code
        case .configWall(let message):
            meta.status = .failed
            meta.errorCode = "model"
            meta.errorMessage = message
        case .permanent(let code, let message):
            meta.status = .failed
            meta.errorCode = code
            meta.errorMessage = message
        }
        store.persist(meta: meta, folder: folder)
        Log.history.warning("RecoveryScanner: recovery transcription failed — \(meta.status.rawValue, privacy: .public)/\(meta.errorCode ?? "-", privacy: .public) (\(error))")
    }
}
