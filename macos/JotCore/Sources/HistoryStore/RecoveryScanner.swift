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
    private let currentProvider: () -> SettingsStore.TranscriptionProvider
    /// Sessions started after this belong to THIS process. The hotkey is armed
    /// before the scan runs, so a dictation begun in the first second after
    /// launch is "recording" in the index too — it is live, not interrupted.
    private let launchedAt: Date

    public var onRecovered: ((String) -> Void)?

    private static func recoveredMessage(for meta: SessionMeta) -> String {
        meta.isPartial
            ? "Recovered your last dictation, but some words may be missing — it's in History"
            : "Recovered your last dictation — it's in History"
    }

    public init(
        store: HistoryStore,
        transcription: TranscriptionServicing,
        launchedAt: Date = Date(),
        audioRetentionDays: @escaping () -> Int = { SettingsStore().audioRetentionDays },
        currentProvider: @escaping () -> SettingsStore.TranscriptionProvider = { SettingsStore().transcriptionProvider }
    ) {
        self.store = store
        self.transcription = transcription
        self.launchedAt = launchedAt
        self.audioRetentionDays = audioRetentionDays
        self.currentProvider = currentProvider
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
            guard var meta = SessionMeta.read(from: folder) else {
                // The reindex above salvages a folder whose meta cannot be
                // read, so reaching here means the repair write ALSO failed —
                // worth a line, because this row is now visible in History but
                // not recoverable from here.
                Log.history.error("RecoveryScanner: \(folder.lastPathComponent, privacy: .public) is indexed but its meta will not read — left for manual Retry")
                continue
            }

            // The decision itself is pure and pinned by
            // shared/vectors/recovery.json — including the ordering, which is
            // the part that matters: see RecoveryTriage.decide.
            let cafURL = FileLayout.audioCAF(in: folder)
            let provider = currentProvider()
            let disposition = RecoveryTriage.decide(
                hasTranscript: meta.rawTranscript != nil,
                hasAudio: FileManager.default.fileExists(atPath: cafURL.path),
                isMostRecent: index == 0 && meta.mayGo(to: provider)
            )

            switch disposition {
            case .surfaceStoredTranscript:
                meta.status = .recovered
                guard store.persistAndPurge(meta: meta, folder: folder, audioRetentionDays: audioRetentionDays()) else { continue }
                if index == 0 {
                    onRecovered?(Self.recoveredMessage(for: meta))
                }

            case .failNoAudio:
                meta.status = .failed
                meta.errorCode = RecoveryTriage.noAudioCode
                store.persist(meta: meta, folder: folder)

            case .autoTranscribe:
                do {
                    let result = try await transcription.transcribeSaved(meta, cafURL: cafURL, provider: provider)
                    meta.applyRecovered(result)
                    // Deleted while the upload ran (Delete All at launch): stay deleted.
                    guard store.persistAndPurge(meta: meta, folder: folder, audioRetentionDays: audioRetentionDays()) else { continue }
                    onRecovered?(Self.recoveredMessage(for: meta))
                    Log.history.info("RecoveryScanner: recovered \(record.id, privacy: .public)")
                } catch {
                    classifyFailure(error, meta: meta, folder: folder)
                }

            case .manualRetry:
                // Keep the audio, make the row visible, and never upload it
                // unasked. The labels are pure too, for the same reason.
                let labels = RecoveryTriage.manualRetryLabels(
                    previousCode: meta.errorCode, existingMessage: meta.errorMessage
                )
                meta.status = .queuedForRetry
                meta.errorCode = labels.code
                meta.errorMessage = labels.message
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
        let (status, code, message): (SessionMeta.Status, String, String?) =
            switch RetryDisposition.classify(error, online: true) {
            case .offline: (.queuedForRetry, "offline", nil)
            case .transient(let code): (.queuedForRetry, code, nil)
            case .throttled: (.queuedForRetry, "rate_limit", nil)
            case .accountWall(_, let code): (.failed, code, nil)
            case .configWall(let message): (.failed, "model", message)
            case .permanent(let code, let message): (.failed, code, message)
            }
        meta.status = status
        meta.errorCode = code
        if let message { meta.errorMessage = message }
        store.persist(meta: meta, folder: folder)
        Log.history.warning("RecoveryScanner: recovery transcription failed — \(meta.status.rawValue, privacy: .public)/\(meta.errorCode ?? "-", privacy: .public) (\(error))")
    }
}
