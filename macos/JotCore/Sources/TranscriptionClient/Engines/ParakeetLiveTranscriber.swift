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
import Accelerate
import FluidAudio
import Foundation
import Synchronization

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
public final class ParakeetLiveTranscriber: LiveTranscribing {

    private let variant: ParakeetVariant
    private let replacementRules: @Sendable () -> [ReplacementEngine.Rule]
    private let outcome: LiveOutcomeRecorder
    private let biasTerms: [String]
    private let live: ParakeetLive

    private let pcm: AsyncStream<Data>
    private let pcmInput: AsyncStream<Data>.Continuation
    private let partialOut: AsyncStream<String>
    private let partialInput: AsyncStream<String>.Continuation

    /// Bytes the MODEL has been handed, not bytes we were given.
    private let delivered = ByteCount()
    /// This dictation's claim on `ParakeetLive`, which holds one at a time.
    private let id = UUID()
    private struct Pumps {
        var audio: Task<Void, Never>?
        var partials: Task<Void, Never>?
        /// The dictation is over, perhaps before `begin()` got anywhere.
        var ended = false
    }
    private let pumps = Mutex(Pumps())

    public convenience init(
        variant: ParakeetVariant,
        biasTerms: [String],
        replacementRules: @escaping @Sendable () -> [ReplacementEngine.Rule],
        stats: LiveStats = LiveStats(provider: .parakeet)
    ) {
        self.init(variant: variant, biasTerms: biasTerms, replacementRules: replacementRules, stats: stats, live: .shared)
    }

    init(
        variant: ParakeetVariant,
        biasTerms: [String],
        replacementRules: @escaping @Sendable () -> [ReplacementEngine.Rule],
        stats: LiveStats,
        live: ParakeetLive
    ) {
        self.live = live
        self.variant = variant
        self.biasTerms = biasTerms
        self.replacementRules = replacementRules
        self.outcome = LiveOutcomeRecorder(stats: stats)
        (pcm, pcmInput) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        (partialOut, partialInput) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public var partials: AsyncStream<String> { partialOut }
    public var usedWindowedDecoder: Bool { pumps.withLock { $0.audio != nil } }

    /// Bytes handed to the model so far. The reconciliation's own input,
    /// exposed so a test can tell "the stream was complete but silent" from
    /// "the stream fell behind" — two very different reasons to fall back
    /// that look identical from the outside.
    var deliveredBytes: Int { delivered.total }

    // MARK: - Lifecycle

    public func begin() async throws {
        do {
            let updates = try await live.start(id, variant: variant, biasTerms: biasTerms)
            // A chunk that cannot be handed over is not counted, so the byte
            // check sends the whole clip to the batch path.
            let audio = Task { [id, pcm, delivered, live] in
                for await chunk in pcm {
                    guard !Task.isCancelled else { return }
                    guard let samples = Self.samples(from: chunk) else {
                        await live.cancel(id)
                        return
                    }
                    do {
                        try await live.feed(samples, for: id)
                    } catch {
                        Log.transcription.info("local stream stopped taking audio (\(error.localizedDescription, privacy: .public))")
                        return
                    }
                    delivered.add(chunk.count)
                }
            }
            let partials = Task { [partialInput] in
                for await update in updates {
                    guard !Task.isCancelled else { return }
                    partialInput.yield(update.text)
                }
            }
            let ended = pumps.withLock { pumps in
                guard !pumps.ended else { return true }
                pumps.audio = audio
                pumps.partials = partials
                return false
            }
            if ended {
                audio.cancel()
                partials.cancel()
                await live.cancel(id)
                throw ParakeetLive.LiveError.ended
            }
        } catch {
            // Cold launch or post-idle unload (`notReady`) means the model
            // hasn't finished warming yet — not that live streaming is broken.
            // Counting it would trip the 30-minute breaker after 3 cold starts.
            // Nor is a key let go before the session was set up.
            if !(error is ParakeetLive.LiveError) {
                outcome.record { $0.recordFallback(.neverOpened) }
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
        let (pump, partialPump) = pumps.withLock { pumps in
            pumps.ended = true
            return (pumps.audio, pumps.partials)
        }
        defer {
            partialPump?.cancel()
            partialInput.finish()
        }
        guard let pump else {
            // Let go before the session was set up: `begin()` stands down.
            Log.transcription.info("local stream was still starting — transcribing the clip instead")
            await live.cancel(id)
            return nil
        }
        let text: String
        do {
            try await TimeoutPolicy.withDeadline(seconds: deadline) { await pump.value }
        } catch is CancellationError {
            abandon()
            return nil
        } catch {
            // The model never caught up with the microphone. Nothing is lost —
            // the CAF has every byte — but this stream cannot be trusted.
            Log.transcription.info("local stream did not drain within \(deadline, privacy: .public)s — transcribing the clip instead")
            outcome.record { $0.recordFallback(.truncated) }
            abandon()
            return nil
        }
        let remaining = max(0.2, wallDeadline.timeIntervalSinceNow)
        do {
            text = try await TimeoutPolicy.withDeadline(seconds: remaining) { [id, live] in
                try await live.finish(id)
            }
        } catch is CancellationError {
            abandon()
            return nil
        } catch is TimeoutPolicy.DeadlineExceeded {
            Log.transcription.info("local stream finish timed out after \(deadline, privacy: .public)s — transcribing the clip instead")
            outcome.record { $0.recordFallback(.noFinal) }
            abandon()
            return nil
        } catch {
            Log.transcription.info("local stream failed (\(error.localizedDescription, privacy: .public)) — transcribing the clip instead")
            outcome.record { $0.recordFallback(.truncated) }
            return nil
        }

        return outcome.finalize(
            text: text,
            acceptedBytes: Int64(delivered.total),
            framesWritten: framesWritten,
            modelID: "\(variant.modelID)-live",
            source: "local stream",
            stripArtifacts: true,
            replacementRules: replacementRules
        )
    }

    /// Gives the session back without waiting for it. Its cancellation waits for
    /// a prediction in flight, and the clip must not.
    private func abandon() {
        pumps.withLock { $0.audio?.cancel() }
        Task { [id, live] in await live.cancel(id) }
    }

    public func abort() async {
        pcmInput.finish()
        partialInput.finish()
        pumps.withLock { pumps in
            pumps.ended = true
            pumps.audio?.cancel()
            pumps.partials?.cancel()
        }
        await live.cancel(id)
    }

    // MARK: - Conversion

    /// The same samples as the Float32 the decoder takes without converting.
    static func samples(from data: Data) -> [Float]? {
        guard let buffer = buffer(from: data), let channel = buffer.int16ChannelData else { return nil }
        let integers = UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength))
        return vDSP.divide(vDSP.integerToFloatingPoint(integers, floatingPointType: Float.self), 32_768)
    }

    private static let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
    )

    /// 16 kHz mono Int16 bytes — what `AudioCaptureEngine.pcmBytes` produces —
    /// as a PCM buffer. nil for a partial frame or an allocation failure.
    static func buffer(from data: Data) -> AVAudioPCMBuffer? {
        let frames = data.count / 2
        guard frames > 0, data.count.isMultiple(of: 2), let count = AVAudioFrameCount(exactly: frames),
              let format = pcmFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let channel = buffer.int16ChannelData
        else { return nil }
        buffer.frameLength = count
        _ = data.copyBytes(to: UnsafeMutableBufferPointer(start: channel[0], count: frames))
        return buffer
    }

    /// A counter the audio pump and `finish` both touch.
    final class ByteCount: Sendable {
        private let value = Atomic<Int>(0)
        func add(_ bytes: Int) { value.wrappingAdd(bytes, ordering: .relaxed) }
        var total: Int { value.load(ordering: .relaxed) }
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
    static let shared = ParakeetLive(makeWindows: ParakeetLive.loadedWindows)

    /// Set from `start` until `finish` returns or `cancel`. Named by the
    /// dictation it belongs to: the last one is torn down without anyone waiting
    /// for it, and unnamed, its late `cancel` ended the stream of the next.
    /// `clip` is nil while the session is being set up.
    private var current: (id: UUID, clip: ParakeetWindowedClip?)?
    private let makeWindows: @Sendable (ParakeetVariant, [String]) async throws -> any ParakeetWindows

    init(makeWindows: @escaping @Sendable (ParakeetVariant, [String]) async throws -> any ParakeetWindows) {
        self.makeWindows = makeWindows
    }

    /// Throws when the model is not loaded yet — the caller falls back to the
    /// batch path, which loads it.
    private static func loadedWindows(_ variant: ParakeetVariant, biasTerms: [String]) async throws -> any ParakeetWindows {
        guard let models = await ParakeetRuntime.shared.models(for: variant) else {
            throw LiveError.notReady
        }
        // A dictation that only ever streams runs nothing on the runtime, so
        // it has to say the model is in use — or the idle sweeper takes it
        // back between two presses of someone dictating all along.
        await ParakeetRuntime.shared.noteUse()
        let manager = SlidingWindowAsrManager()
        try await manager.loadModels(models)
        // FluidAudio 0.18.5 VocabularyBoostingSession, 2026-12-31. The
        // separate tokenizer can fail after CTC loaded. The manager only
        // installs a completed boost session, so plain recognition is safe.
        if ParakeetVocabulary.shouldBoost(keywords: biasTerms) {
            do {
                if let ctc = try await ParakeetVocabulary.shared.ctcModelsIfInstalled() {
                    let terms = ParakeetVocabulary.usableTerms(from: biasTerms)
                    try await ParakeetVocabulary.configureBoosting(on: manager, terms: terms, ctcModels: ctc)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                Log.transcription.error("Parakeet vocabulary unavailable — streaming without boosting")
            }
        }
        return manager
    }

    /// Prepares the session and returns its update stream.
    func start(
        _ id: UUID, variant: ParakeetVariant, biasTerms: [String]
    ) async throws -> AsyncStream<SlidingWindowTranscriptionUpdate> {
        // A dictation that was neither finished nor aborted left its session
        // waiting for audio, holding the models while it waits.
        if let stale = current?.id { await cancel(stale) }
        // Claimed before the session exists, so an abort that arrives while it
        // is still being set up ends this one.
        current = (id, nil)
        do {
            let clip = ParakeetWindowedClip(try await makeWindows(variant, biasTerms))
            let updates = try await clip.open()
            guard current?.id == id else {
                await clip.cancel()
                throw LiveError.ended
            }
            current = (id, clip)
            return updates
        } catch {
            if current?.id == id { current = nil }
            throw error
        }
    }

    func feed(_ samples: [Float], for id: UUID) async throws {
        guard let current, current.id == id, let clip = current.clip else { throw LiveError.ended }
        try await clip.feed(samples)
    }

    /// The whole clip's text, or an error. The session stays claimed until this
    /// returns, so a deadline or Esc can still stop it.
    func finish(_ id: UUID) async throws -> String {
        guard let current, current.id == id, let clip = current.clip else { throw LiveError.ended }
        defer { if self.current?.id == id { self.current = nil } }
        await ParakeetRuntime.shared.noteUse()
        return try await clip.finish()
    }

    func cancel(_ id: UUID) async {
        guard let current, current.id == id else { return }
        self.current = nil
        await current.clip?.cancel()
    }

    enum LiveError: Error, Equatable {
        /// The model is not loaded, so there is nothing to stream into.
        case notReady
        /// The dictation was over before its session was.
        case ended
    }
}
