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
import Synchronization

/// The coordinator's view of a live session.
///
/// A separate seam from `TranscriptionServicing` on purpose. That protocol's
/// other callers — `RetryQueue` and `RecoveryScanner` — read a CAF off disk long
/// after the session ended, and they are the never-lose-words safety net.
/// Widening it with streaming concepts would drag a socket into the two places
/// whose entire job is to work when everything else has already failed.
///
/// `finish` returns an optional, and that shape is the whole contract: the
/// coordinator does not inspect, score, or repair a live result. It either gets
/// a transcript it may use, or it gets nil and uploads the file exactly as it
/// always has.
public protocol LiveTranscribing: AnyObject, Sendable {
    /// Opens the socket and handshakes. Throwing is normal and cheap — the
    /// caller falls back to batch and the user never learns a socket existed.
    func begin() async throws

    /// Called from the audio write queue for every converted buffer.
    /// **Must not block and must not await** — that queue owns the CAF file
    /// handle and the waiter `stop()` parks on.
    nonisolated func enqueue(_ pcm: Data)

    /// Ends the turn and returns a usable transcript, or nil for upload.
    /// An empty result represents an explicit SMART clear, never silence.
    ///
    /// `framesWritten` is the count the audio engine actually wrote to disk, and
    /// it is the reconciliation input: a stream may only be trusted when the
    /// bytes the socket accepted equal `framesWritten * 2`. Text alone cannot
    /// reveal truncation — a transcript missing its opening seconds reads
    /// perfectly — so the check is arithmetic, not judgement.
    func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult?

    /// A failed windowed decoder must not get a second pass over the
    /// same clip through vocabulary boosting. Setup alone uses no audio.
    var usedWindowedDecoder: Bool { get }

    /// Tear down without waiting. Idempotent; called from every path that
    /// abandons a session, including several that run before `begin` finished.
    func abort() async

    /// Speculative text, for display only. Each value replaces the last.
    /// Nothing that arrives here may reach the cursor, History, or `rawTranscript`
    /// — it is a guess the model is still revising.
    var partials: AsyncStream<String> { get }
}

public extension LiveTranscribing {
    var usedWindowedDecoder: Bool { false }
}

/// One-shot stats verdict and byte-reconciliation helper shared by remote
/// (`LiveTranscriber`) and local (`ParakeetLiveTranscriber`) streaming paths.
final class LiveOutcomeRecorder: Sendable {
    private let stats: LiveStats
    private let recorded = Atomic<Bool>(false)

    init(stats: LiveStats) {
        self.stats = stats
    }

    /// Records at most one verdict per dictation, whichever path reaches it first.
    func record(_ verdict: (LiveStats) -> Void) {
        if !recorded.exchange(true, ordering: .relaxed) {
            verdict(stats)
        }
    }

    /// Reconciles bytes processed against `framesWritten * 2`, records success,
    /// and applies Dictionary replacement rules once over the finished transcript.
    func finalize(
        text: String,
        acceptedBytes: Int64,
        framesWritten: Int64,
        modelID: String,
        source: String,
        stripArtifacts: Bool = false,
        replacementRules: () -> [ReplacementEngine.Rule]
    ) -> TranscriptionResult? {
        let expected = framesWritten * 2
        guard acceptedBytes == expected else {
            Log.transcription.info(
                "\(source, privacy: .public) byte mismatch: took \(acceptedBytes) of \(expected) — treating as truncated, falling back to batch"
            )
            record { $0.recordFallback(.truncated) }
            return nil
        }
        let cleanedRaw = stripArtifacts ? LocalTranscriptHygiene.strip(text) : text
        guard !cleanedRaw.isEmpty else {
            Log.transcription.info("\(source, privacy: .public) produced no text — falling back to batch")
            record { $0.recordFallback(.noFinal) }
            return nil
        }
        record { $0.recordSuccess() }
        let corrected = ReplacementEngine.apply(replacementRules(), to: cleanedRaw)
        return TranscriptionResult(rawTranscript: cleanedRaw, cleanedTranscript: corrected, modelID: modelID)
    }
}

/// Wraps a `LiveTranscriptionSession` and turns a clean stream into the same
/// `TranscriptionResult` the batch path produces.
public final class LiveTranscriber: LiveTranscribing {

    private let session: LiveTranscriptionSession
    private let replacementRules: @Sendable () -> [ReplacementEngine.Rule]
    private let modelID: String
    private let outcome: LiveOutcomeRecorder

    public init(session: LiveTranscriptionSession,
                modelID: String,
                replacementRules: @escaping @Sendable () -> [ReplacementEngine.Rule],
                stats: LiveStats = LiveStats()) {
        self.session = session
        self.modelID = modelID
        self.replacementRules = replacementRules
        self.outcome = LiveOutcomeRecorder(stats: stats)
    }

    /// Partials for the HUD. Nothing here may become the transcript.
    public var partials: AsyncStream<String> { session.partials }

    public func begin() async throws {
        do {
            try await session.start()
        } catch {
            if (error as? LiveError) != .abandoned {
                outcome.record { $0.recordFallback(.neverOpened) }
            }
            throw error
        }
    }

    public nonisolated func enqueue(_ pcm: Data) {
        session.enqueue(pcm)
    }

    public func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
        let text: String
        // Gemini live-transcribe, 2026-12-25. The ten-minute limit
        // includes finalization. Keep recording to disk through the cap,
        // but don't wait for an impossible reply or penalize the connection.
        let gemini = await session.isGemini
        let remaining = 600 - Double(framesWritten) * 2 / Double(PCMRing.bytesPerSecond)
        if gemini, remaining <= 0 {
            await session.abort()
            return nil
        }
        switch await session.finish(deadline: gemini ? min(remaining, deadline) : deadline) {
        case .cleared:
            guard await session.acceptedBytes == framesWritten * 2 else {
                outcome.record { $0.recordFallback(.truncated) }
                return nil
            }
            outcome.record { $0.recordSuccess() }
            return TranscriptionResult(rawTranscript: "", cleanedTranscript: "", modelID: modelID)
        case .completed(let finished):
            text = finished
        case .cancelled:
            Log.transcription.info("live session ended by the user — not counted against live mode")
            return nil
        case .unusable(let why):
            Log.transcription.info("live session unusable, falling back to upload: \(why, privacy: .private)")
            if gemini, remaining <= deadline { return nil }
            let setupCompleted = await session.setupCompleted
            outcome.record { $0.recordFallback(LiveStats.classify(why, setupCompleted: setupCompleted)) }
            return nil
        }

        return outcome.finalize(
            text: text,
            acceptedBytes: await session.acceptedBytes,
            framesWritten: framesWritten,
            modelID: modelID,
            source: "live",
            replacementRules: replacementRules
        )
    }

    public func abort() async {
        await session.abort()
    }
}
