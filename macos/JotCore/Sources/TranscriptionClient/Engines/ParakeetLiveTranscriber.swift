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
import FluidAudio
import Foundation

/// Parakeet transcribing *while* the key is held, so the text is ready when it
/// comes up instead of starting then.
///
/// This is the local answer to the same question the cloud live path answers,
/// and it deliberately reuses that path's contract (`LiveTranscribing`)
/// unchanged — including the one rule that matters:
///
/// > **The clip on disk is the oracle.** The stream is speculative. If it
/// > cannot be shown to have seen every byte that reached the CAF, its text is
/// > thrown away and the whole clip is transcribed as it always was.
///
/// Hex arrives at the same rule from the other direction: its streams are
/// "speculative on every OS", the finish always carries the complete clip, and
/// "a failed, empty, overfed, late, or interrupted stream falls back". Our
/// `framesWritten * 2` reconciliation is that rule as arithmetic rather than
/// judgement, and it already existed here for sockets; a local model gets no
/// more trust than a remote one.
///
/// Nothing streamed ever reaches the cursor. Partials are display-only, by the
/// protocol's own contract.
public final class ParakeetLiveTranscriber: LiveTranscribing, @unchecked Sendable {

    private let variant: ParakeetVariant
    private let replacementRules: @Sendable () -> [ReplacementEngine.Rule]
    private let stats: LiveStats
    private let biasTerms: [String]

    private let pcm: AsyncStream<Data>
    private let pcmInput: AsyncStream<Data>.Continuation
    private let partialOut: AsyncStream<String>
    private let partialInput: AsyncStream<String>.Continuation

    /// Bytes the MODEL has been handed, not bytes we were given. Audio sitting
    /// in our own queue has not been transcribed, and counting it would make a
    /// stream that fell behind look complete — the exact failure the
    /// reconciliation exists to catch.
    private let delivered = ByteCount()
    private let lock = NSLock()
    private var pump: Task<Void, Never>?
    private var partialPump: Task<Void, Never>?
    private var recorded = false

    public init(
        variant: ParakeetVariant,
        biasTerms: [String],
        replacementRules: @escaping @Sendable () -> [ReplacementEngine.Rule],
        stats: LiveStats = LiveStats(provider: .parakeet)
    ) {
        self.variant = variant
        self.biasTerms = biasTerms
        self.replacementRules = replacementRules
        self.stats = stats
        (pcm, pcmInput) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        (partialOut, partialInput) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public var partials: AsyncStream<String> { partialOut }

    /// Bytes handed to the model so far. The reconciliation's own input,
    /// exposed so a test can tell "the stream was complete but silent" from
    /// "the stream fell behind" — two very different reasons to fall back
    /// that look identical from the outside.
    var deliveredBytes: Int { delivered.total }

    // MARK: - Lifecycle

    public func begin() async throws {
        do {
            let updates = try await ParakeetLive.shared.start(variant: variant, biasTerms: biasTerms)
            // The audio pump. One buffer at a time, converted here and handed
            // straight over: `AVAudioPCMBuffer` is not Sendable, so it is
            // created and sent inside the same iteration and never held.
            pump = Task { [pcm, delivered] in
                for await chunk in pcm {
                    guard !Task.isCancelled else { return }
                    guard let buffer = Self.buffer(from: chunk) else { continue }
                    await ParakeetLive.shared.stream(buffer)
                    delivered.add(chunk.count)
                }
            }
            partialPump = Task { [partialInput] in
                for await update in updates {
                    guard !Task.isCancelled else { return }
                    partialInput.yield(update.text)
                }
            }
        } catch {
            // Cold launch or post-idle unload (`notReady`) means the model
            // hasn't finished warming yet — not that live streaming is broken.
            // Counting it would trip the 30-minute breaker after 3 cold starts.
            if (error as? ParakeetLive.LiveError) != .notReady {
                record { $0.recordFallback(.neverOpened) }
            }
            throw error
        }
    }

    /// Runs on the audio write queue, so it may not block and may not await.
    /// A yield into an unbounded stream does neither.
    public nonisolated func enqueue(_ pcm: Data) {
        pcmInput.yield(pcm)
    }

    public func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
        let wallDeadline = Date().addingTimeInterval(deadline)
        // No more audio is coming; let the pump drain what it has.
        pcmInput.finish()
        let drained = await withTaskGroup(of: Bool.self) { [pump] group in
            group.addTask { await pump?.value; return true }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0, deadline) * 1_000_000_000))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        guard drained else {
            // The model never caught up with the microphone. Nothing is lost —
            // the CAF has every byte — but this stream cannot be trusted.
            Log.transcription.info("local stream did not drain within \(deadline, privacy: .public)s — transcribing the clip instead")
            record { $0.recordFallback(.truncated) }
            await ParakeetLive.shared.cancel()
            partialInput.finish()
            return nil
        }

        let remaining = max(0.2, wallDeadline.timeIntervalSinceNow)
        let finishOutcome = await Self.finishWithDeadline(seconds: remaining) {
            try await ParakeetLive.shared.finish()
        }
        partialPump?.cancel()
        partialInput.finish()

        let text: String
        switch finishOutcome {
        case .completed(let finished):
            text = finished
        case .timedOut:
            Log.transcription.info("local stream finish timed out after \(deadline, privacy: .public)s — transcribing the clip instead")
            record { $0.recordFallback(.noFinal) }
            await ParakeetLive.shared.cancel()
            return nil
        case .failed(let error):
            Log.transcription.info("local stream failed (\(error.localizedDescription, privacy: .public)) — transcribing the clip instead")
            record { $0.recordFallback(.truncated) }
            return nil
        }

        // The reconciliation: every byte the CAF got, the model got.
        let expected = framesWritten * 2
        let accepted = Int64(delivered.total)
        guard accepted == expected else {
            Log.transcription.info(
                "local stream byte mismatch: model took \(accepted) of \(expected) — treating as truncated, transcribing the clip instead"
            )
            record { $0.recordFallback(.truncated) }
            return nil
        }
        // Apply the same artifact stripping batch ParakeetEngine runs, so live
        // never inserts "[BLANK_AUDIO]" or similar model noise.
        let trimmed = LocalTranscriptHygiene.strip(text)
        guard !trimmed.isEmpty else {
            Log.transcription.info("local stream produced no text — transcribing the clip instead")
            record { $0.recordFallback(.noFinal) }
            return nil
        }

        record { $0.recordSuccess() }
        // Dictionary rules run once over the whole transcript, never per
        // window — the same reason the socket path gives: a multi-word rule
        // split across a window boundary would never fire.
        let corrected = ReplacementEngine.apply(replacementRules(), to: trimmed)
        return TranscriptionResult(
            rawTranscript: trimmed, cleanedTranscript: corrected,
            modelID: "\(variant.modelID)-live"
        )
    }

    enum FinishOutcome: Sendable {
        case completed(String)
        case timedOut
        case failed(Error)
    }

    /// Races a Core ML `finish()` against a wall-clock deadline without waiting
    /// on a stalled child task if the timeout fires first.
    static func finishWithDeadline(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> String
    ) async -> FinishOutcome {
        let gate = ParakeetFinishGate()
        let runner = Task {
            do {
                let text = try await operation()
                await gate.resolve(.completed(text))
            } catch {
                await gate.resolve(.failed(error))
            }
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            await gate.resolve(.timedOut)
        }
        let outcome = await gate.wait()
        timer.cancel()
        if case .timedOut = outcome { runner.cancel() }
        return outcome
    }

    public func abort() async {
        pcmInput.finish()
        partialInput.finish()
        pump?.cancel()
        partialPump?.cancel()
        await ParakeetLive.shared.cancel()
    }

    private func record(_ verdict: (LiveStats) -> Void) {
        lock.lock()
        let first = !recorded
        recorded = true
        lock.unlock()
        if first { verdict(stats) }
    }

    // MARK: - Conversion

    /// 16 kHz mono Int16 bytes — what `AudioCaptureEngine.pcmBytes` produces —
    /// as a PCM buffer. nil for a partial frame or an allocation failure.
    static func buffer(from data: Data) -> AVAudioPCMBuffer? {
        let frames = data.count / 2
        guard frames > 0,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.int16ChannelData
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            channel[0].update(from: raw.bindMemory(to: Int16.self).baseAddress!, count: frames)
        }
        return buffer
    }

    /// A counter the audio pump and `finish` both touch.
    final class ByteCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func add(_ bytes: Int) {
            lock.lock()
            value += bytes
            lock.unlock()
        }

        var total: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }
}

/// The streaming session of the dictation in progress: a
/// `SlidingWindowAsrManager` over the models `ParakeetRuntime` already
/// loaded.
///
/// A new one per dictation, because one takes audio once: its input stream is
/// made in `init` and ended by `finish()` and `cancel()`, and nothing reopens
/// it — `reset()` clears the transcript, not the stream (FluidAudio 0.17.7,
/// `SlidingWindowAsrManager.swift`). A kept one streamed the first held key
/// and nothing after it, so every later dictation fell back to the clip.
/// The Core ML bundles are shared, so a new session costs a decoder state
/// and, with boosting, the term tokenization.
actor ParakeetLive {
    static let shared = ParakeetLive()

    /// Set from `start` until `finish` or `cancel`.
    private var manager: SlidingWindowAsrManager?

    private init() {}

    /// Prepares the session and returns its update stream. Throws when the
    /// model is not loaded yet — the caller falls back to the batch path,
    /// which loads it.
    func start(
        variant: ParakeetVariant, biasTerms: [String]
    ) async throws -> AsyncStream<SlidingWindowTranscriptionUpdate> {
        guard let models = await ParakeetRuntime.shared.models(for: variant) else {
            throw LiveError.notReady
        }
        // A dictation that only ever streams runs nothing on the runtime, so
        // it has to say the model is in use — or the idle sweeper takes it
        // back between two presses of someone dictating all along.
        await ParakeetRuntime.shared.noteUse()
        // A dictation that was neither finished nor aborted left its session
        // waiting for audio, holding the models while it waits.
        await cancel()
        let manager = SlidingWindowAsrManager()
        // Kept before the first suspension below, so an abort that arrives
        // while the session is still being set up ends this one.
        self.manager = manager
        try await manager.loadModels(models)
        // Live and boosting compose: a held key gets the user's vocabulary
        // too, when they have switched it on.
        if ParakeetVocabulary.shouldBoost(keywords: biasTerms),
           let ctc = try? await ParakeetVocabulary.shared.ctcModelsIfInstalled() {
            let terms = ParakeetVocabulary.usableTerms(from: biasTerms)
            try await manager.configureVocabularyBoosting(
                vocabulary: CustomVocabularyContext(terms: terms.map { CustomVocabularyTerm(text: $0) }),
                ctcModels: ctc
            )
        }
        let updates = await manager.transcriptionUpdates
        try await manager.startStreaming()
        return updates
    }

    /// `sending`, because the buffer is handed on to another actor: the
    /// caller creates a fresh one per chunk and never touches it again, which
    /// is what lets a non-Sendable `AVAudioPCMBuffer` cross two isolation
    /// boundaries safely.
    func stream(_ buffer: sending AVAudioPCMBuffer) async {
        await manager?.streamAudio(buffer)
    }

    func finish() async throws -> String {
        guard let manager else { throw LiveError.notReady }
        self.manager = nil
        await ParakeetRuntime.shared.noteUse()
        return try await manager.finish()
    }

    func cancel() async {
        guard let manager else { return }
        self.manager = nil
        await manager.cancel()
    }

    enum LiveError: Error, Equatable {
        /// The model is not loaded, so there is nothing to stream into.
        case notReady
    }
}

private actor ParakeetFinishGate {
    private var continuation: CheckedContinuation<ParakeetLiveTranscriber.FinishOutcome, Never>?
    private var resolved: ParakeetLiveTranscriber.FinishOutcome?

    func wait() async -> ParakeetLiveTranscriber.FinishOutcome {
        if let resolved { return resolved }
        return await withCheckedContinuation { continuation = $0 }
    }

    func resolve(_ outcome: ParakeetLiveTranscriber.FinishOutcome) {
        guard resolved == nil else { return }
        resolved = outcome
        continuation?.resume(returning: outcome)
        continuation = nil
    }
}
