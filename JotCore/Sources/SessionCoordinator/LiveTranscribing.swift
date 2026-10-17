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

    /// Ends the turn and returns a usable transcript, or nil.
    ///
    /// `framesWritten` is the count the audio engine actually wrote to disk, and
    /// it is the reconciliation input: a stream may only be trusted when the
    /// bytes the socket accepted equal `framesWritten * 2`. Text alone cannot
    /// reveal truncation — a transcript missing its opening seconds reads
    /// perfectly — so the check is arithmetic, not judgement.
    func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult?

    /// Tear down without waiting. Idempotent; called from every path that
    /// abandons a session, including several that run before `begin` finished.
    func abort() async

    /// Speculative text, for display only. Each value replaces the last.
    /// Nothing that arrives here may reach the cursor, History, or `rawTranscript`
    /// — it is a guess the model is still revising.
    var partials: AsyncStream<String> { get }
}

/// Wraps a `LiveTranscriptionSession` and turns a clean stream into the same
/// `TranscriptionResult` the batch path produces.
public final class LiveTranscriber: LiveTranscribing, @unchecked Sendable {

    private let session: LiveTranscriptionSession
    private let replacementRules: @Sendable () -> [ReplacementEngine.Rule]
    private let modelID: String
    private let stats: LiveStats
    private let recordLock = NSLock()
    private var recorded = false

    public init(session: LiveTranscriptionSession,
                modelID: String,
                replacementRules: @escaping @Sendable () -> [ReplacementEngine.Rule],
                stats: LiveStats = LiveStats()) {
        self.session = session
        self.modelID = modelID
        self.replacementRules = replacementRules
        self.stats = stats
    }

    /// Partials for the HUD. Nothing here may become the transcript.
    public var partials: AsyncStream<String> { session.partials }

    public func begin() async throws {
        do {
            try await session.start()
        } catch {
            // Counted here rather than at finish(), because a session that never
            // opened never reaches finish() with a reason — and "could not
            // connect" is exactly the failure a user most needs named. But not
            // when we closed it ourselves: a tap too short to keep, Esc, or a
            // silence discard aborts the handshake, and counting those would let
            // three quick taps switch live mode off.
            if (error as? LiveError) != .abandoned {
                record { $0.recordFallback(.neverOpened) }
            }
            throw error
        }
    }

    public nonisolated func enqueue(_ pcm: Data) {
        session.enqueue(pcm)
    }

    public func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
        let outcome = await session.finish(deadline: deadline)
        let text: String
        switch outcome {
        case .completed(let finished):
            text = finished
        case .cancelled:
            Log.transcription.info("live session ended by the user — not counted against live mode")
            return nil
        case .unusable(let why):
            Log.transcription.info("live session unusable, falling back to upload: \(why, privacy: .public)")
            let setupCompleted = await session.setupCompleted
            record { $0.recordFallback(LiveStats.classify(why, setupCompleted: setupCompleted)) }
            return nil
        }

        // The reconciliation. Everything else about a live session can look
        // healthy while audio went missing — this is the only check that sees it.
        let expected = framesWritten * 2
        let accepted = await session.acceptedBytes
        guard accepted == expected else {
            Log.transcription.info(
                "live byte mismatch: socket took \(accepted) of \(expected) — treating as truncated, uploading instead"
            )
            record { $0.recordFallback(.truncated) }
            return nil
        }

        // Dictionary corrections run once over the whole transcript, never per
        // chunk: rules are sorted longest-wrong-form-first with word-boundary
        // lookarounds, so a multi-word rule split across a chunk boundary would
        // never fire and the trailing lookahead would misfire at a chunk edge.
        record { $0.recordSuccess() }
        let corrected = ReplacementEngine.apply(replacementRules(), to: text)
        return TranscriptionResult(rawTranscript: text, cleanedTranscript: corrected, modelID: modelID)
    }

    public func abort() async {
        await session.abort()
    }

    /// One verdict per dictation, whichever path reaches it first. A handshake
    /// that fails and a finish that then finds no setup describe the same
    /// failure, and counting it twice would trip the breaker on half the
    /// evidence.
    private func record(_ verdict: (LiveStats) -> Void) {
        recordLock.lock()
        let first = !recorded
        recorded = true
        recordLock.unlock()
        if first { verdict(stats) }
    }
}
