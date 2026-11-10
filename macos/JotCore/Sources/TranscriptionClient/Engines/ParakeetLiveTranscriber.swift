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
        stats: LiveStats = LiveStats()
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
            record { $0.recordFallback(.neverOpened) }
            throw error
        }
    }

    /// Runs on the audio write queue, so it may not block and may not await.
    /// A yield into an unbounded stream does neither.
    public nonisolated func enqueue(_ pcm: Data) {
        pcmInput.yield(pcm)
    }

    public func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
        // No more audio is coming; let the pump drain what it has.
        pcmInput.finish()
        let drained = await withTaskGroup(of: Bool.self) { [pump] group in
            group.addTask { await pump?.value; return true }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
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

        let text: String
        do {
            text = try await ParakeetLive.shared.finish()
        } catch {
            Log.transcription.info("local stream failed (\(error.localizedDescription, privacy: .public)) — transcribing the clip instead")
            record { $0.recordFallback(.truncated) }
            partialInput.finish()
            return nil
        }
        partialPump?.cancel()
        partialInput.finish()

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
        // An empty stream is not a silent dictation — the gate and the peak
        // checks decide that. Here it only means the stream produced nothing
        // usable, so the clip gets its turn.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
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

/// The one streaming session, so a dictation does not build a decoder per
/// press. It holds a `SlidingWindowAsrManager` over the models
/// `ParakeetRuntime` already loaded.
actor ParakeetLive {
    static let shared = ParakeetLive()

    private var manager: SlidingWindowAsrManager?
    private var configuredTerms: [String]?
    /// Between `start` and `finish`/`cancel`: audio is being fed in.
    private var streaming = false

    private init() {}

    /// Drops the session and with it this actor's hold on the model, unless a
    /// dictation is streaming into it — that one finishes first, and the next
    /// idle check lets go.
    func releaseUnlessStreaming() {
        guard !streaming else { return }
        manager = nil
        configuredTerms = nil
    }

    /// Prepares the session and returns its update stream. Throws when the
    /// model is not loaded yet — the caller falls back to the batch path,
    /// which loads it.
    func start(
        variant: ParakeetVariant, biasTerms: [String]
    ) async throws -> AsyncStream<SlidingWindowTranscriptionUpdate> {
        guard let models = await ParakeetRuntime.shared.models(for: variant) else {
            throw LiveError.notReady
        }
        // Claimed before the first suspension below, not once streaming has
        // begun: a release that slipped in between would nil the manager this
        // call is about to stream into, and every buffer would be dropped.
        streaming = true
        do {
            return try await begin(models: models, biasTerms: biasTerms)
        } catch {
            streaming = false
            throw error
        }
    }

    private func begin(
        models: AsrModels, biasTerms: [String]
    ) async throws -> AsyncStream<SlidingWindowTranscriptionUpdate> {
        // A dictation that only ever streams runs nothing on the runtime, so
        // it has to say the model is in use — or the idle sweeper takes it
        // back between two presses of someone dictating all along.
        await ParakeetRuntime.shared.noteUse()
        // Live and boosting compose: a held key gets the user's vocabulary
        // too, when they have switched it on.
        let terms = ParakeetVocabulary.shouldBoost(keywords: biasTerms)
            ? ParakeetVocabulary.usableTerms(from: biasTerms) : []
        // A session that was configured with terms cannot be told to forget
        // them, so switching boosting off rebuilds it. Reusing it would keep
        // biasing every held-key dictation after the setting said not to.
        if terms.isEmpty, configuredTerms?.isEmpty == false {
            manager = nil
            configuredTerms = nil
        }
        let manager: SlidingWindowAsrManager
        if let existing = self.manager {
            manager = existing
            try await manager.reset()
        } else {
            manager = SlidingWindowAsrManager()
            try await manager.loadModels(models)
            self.manager = manager
        }
        if configuredTerms != terms, !terms.isEmpty,
           let ctc = try? await ParakeetVocabulary.shared.ctcModelsIfInstalled() {
            try await manager.configureVocabularyBoosting(
                vocabulary: CustomVocabularyContext(terms: terms.map { CustomVocabularyTerm(text: $0) }),
                ctcModels: ctc
            )
            configuredTerms = terms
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
        defer { streaming = false }
        await ParakeetRuntime.shared.noteUse()
        return try await manager.finish()
    }

    func cancel() async {
        await manager?.cancel()
        streaming = false
    }

    enum LiveError: Error {
        /// The model is not loaded, so there is nothing to stream into.
        case notReady
    }
}
