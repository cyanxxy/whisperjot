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
    private let currentProvider: () -> SettingsStore.TranscriptionProvider?
    public var onRecovered: ((String) -> Void)?
    /// Recovery can discover a refusal before the launch drain starts.
    public var onServiceReply: ((ServiceRequest, ServiceReply) -> Void)?
    /// The launch scan can yield while the Mac goes to sleep. The normal
    /// launch drain will pick up the eligible row when the owner resumes.
    public var canStartRequest: () -> Bool = { true }
    /// Skip a redundant launch drain only on the already stalled runtime.
    public private(set) var deferredProvider: SettingsStore.TranscriptionProvider?

    private static func recoveredMessage(for meta: SessionMeta) -> String {
        meta.isPartial
            ? "Recovered your last dictation, but some words may be missing — it's in History"
            : "Recovered your last dictation — it's in History"
    }

    public init(
        store: HistoryStore,
        transcription: TranscriptionServicing,
        audioRetentionDays: @escaping () -> Int = { SettingsStore().audioRetentionDays },
        currentProvider: @escaping () -> SettingsStore.TranscriptionProvider? = { SettingsStore().selectedProvider }
    ) {
        self.store = store
        self.transcription = transcription
        self.audioRetentionDays = audioRetentionDays
        self.currentProvider = currentProvider
    }

    public func scanAndRecover() async {
        deferredProvider = nil
        // The reindex walks every recording folder and decodes every meta.json —
        // unbounded as history grows, and the hotkey is already armed by now, so
        // a key press would queue behind it on the main actor.
        let store = self.store
        let repaired = await Task.detached(priority: .utility) { store.reindexForRecovery() }.value
        // A completed receipt bypasses interruptedRecords. Use the current
        // preference only after the repaired words have reached the file.
        for folder in repaired {
            if let meta = SessionMeta.read(from: folder), meta.supportsUpdates {
                RetentionPolicy.purgeAudioIfNeverKeep(meta: meta, folder: folder,
                                                      audioRetentionDays: audioRetentionDays())
            }
        }
        let interrupted = store.interruptedRecords()
        guard !interrupted.isEmpty else { return }
        Log.history.info("RecoveryScanner: \(interrupted.count) interrupted session(s) found")

        var mostRecent = true
        for record in interrupted {
            let folder = record.folderURL
            guard var meta = SessionMeta.read(from: folder) else {
                // The reindex above salvages a folder whose meta cannot be
                // read, so reaching here means the repair write ALSO failed —
                // worth a line, because this row is now visible in History but
                // not recoverable from here.
                Log.history.error("RecoveryScanner: \(folder.lastPathComponent, privacy: .public) is indexed but its meta will not read — left for manual Retry")
                continue
            }

            // The hotkey is armed before the scan. Live rows must neither
            // consume the one recovery slot nor be sent, even after a clock change.
            guard meta.id.uuidString == record.id, meta.supportsUpdates,
                  meta.runID != SessionMeta.currentRunID, meta.isInFlight else { continue }
            let isMostRecent = mostRecent
            mostRecent = false
            // SQLite may hold the only answer while the file remains
            // read-only. This interruption still consumed the recovery slot.
            guard meta.containsWords || !record.containsWords else { continue }

            // The decision itself is pure and pinned by
            // shared/vectors/recovery.json — including the ordering, which is
            // the part that matters: see RecoveryTriage.decide.
            let cafURL = FileLayout.audioCAF(in: folder)
            var context = meta.dictationContext
            if let provider = currentProvider() { context.select(provider) }
            let matches = meta.mayGo(to: context)
            let waitingForPack = matches && context.provider == .tinyASR && !SettingsStore().isProviderReady(.tinyASR)
            let waitingForSelection = !matches && context.provider != nil
                && context.provider?.rawValue == meta.provider
                && (meta.endpointID != nil || meta.requestedModel != nil || meta.requestedRevision != nil)
            let disposition = RecoveryTriage.decide(
                hasTranscript: meta.containsWords,
                hasAudio: FileManager.default.fileExists(atPath: cafURL.path),
                isMostRecent: isMostRecent && matches && !waitingForPack
            )

            guard store.currentMeta(for: record) == meta else { continue }
            switch disposition {
            case .surfaceStoredTranscript:
                meta.status = .recovered
                guard store.persistAndPurge(meta: meta, folder: folder, audioRetentionDays: audioRetentionDays()) else { continue }
                if isMostRecent {
                    onRecovered?(Self.recoveredMessage(for: meta))
                }

            case .failNoAudio:
                meta.status = .failed
                meta.errorCode = RecoveryTriage.noAudioCode
                store.persist(meta: meta, folder: folder)

            case .autoTranscribe:
                guard canStartRequest() else {
                    meta.status = .queuedForRetry
                    meta.errorCode = "sleep"
                    store.persist(meta: meta, folder: folder)
                    continue
                }
                do {
                    let result = try await transcription.transcribeSaved(meta, cafURL: cafURL, context: context)
                    guard store.currentMeta(for: record) == meta else { continue }
                    if let request = context.serviceRequest { onServiceReply?(request, .words) }
                    meta.applyRecovered(result)
                    // Deleted while the upload ran (Delete All at launch): stay deleted.
                    guard store.persistAndPurge(meta: meta, folder: folder, audioRetentionDays: audioRetentionDays()) else { continue }
                    onRecovered?(Self.recoveredMessage(for: meta))
                    Log.history.info("RecoveryScanner: recovered \(record.id, privacy: .public)")
                } catch {
                    if error is LocalTurn.AdmissionExpired { deferredProvider = context.provider }
                    guard store.currentMeta(for: record) == meta else { continue }
                    if error is LocalTurn.AdmissionExpired {
                        meta.status = .queuedForRetry
                        meta.errorCode = "local_busy"
                        store.persist(meta: meta, folder: folder)
                        continue
                    }
                    if !context.authorizationIsCurrent,
                       error as? TranscriptionError == .retryManually {
                        meta.status = .queuedForRetry
                        meta.errorCode = "waiting_model"
                        store.persist(meta: meta, folder: folder)
                        continue
                    }
                    if let request = context.serviceRequest, let reply = ServiceReply(rejection: error) {
                        onServiceReply?(request, reply)
                    }
                    classifyFailure(error, meta: meta, folder: folder)
                }

            case .manualRetry:
                if isMostRecent && (waitingForPack || waitingForSelection) {
                    meta.status = .queuedForRetry
                    meta.errorCode = "waiting_model"
                    store.persist(meta: meta, folder: folder)
                    continue
                }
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
            case .throttled: (.queuedForRetry, "rate_limit", (error as? TranscriptionError)?.errorDetail)
            case .accountWall(let wall, let code): (.failed, code, wall.errorDetail)
            case .configWall(let message): (.failed, "model", message)
            case .permanent(let code, let message): (.failed, code, message)
            }
        meta.retryNotBefore = (error as? TranscriptionError)?.retryDate
        if (error as? TranscriptionError) == .rateLimitedDaily { meta.lastRetryAt = Date() }
        meta.status = status
        meta.errorCode = meta.retryNotBefore == nil ? code : "retry_after"
        if let message { meta.errorMessage = message }
        store.persist(meta: meta, folder: folder)
        Log.history.warning("RecoveryScanner: recovery transcription failed — \(meta.status.rawValue, privacy: .public)/\(meta.errorCode ?? "-", privacy: .public) (\(error))")
    }
}
