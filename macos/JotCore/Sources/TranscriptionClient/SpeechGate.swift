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

import FluidAudio
import Foundation

/// Asks of a finished capture: did anyone speak?
///
/// `nil` is not "no": it means the detector cannot say, and the caller must
/// keep whatever behaviour it had. Only `false` is a verdict, because a
/// discarded dictation costs the user their words and a wasted request costs
/// a fraction of a cent — the same asymmetry `DictationCoordinator`'s peak
/// gate is built around.
public protocol SpeechDetecting: Sendable {
    func containsSpeech(cafURL: URL) async -> Bool?
}

/// Silero VAD, as FluidAudio ships it for Core ML
/// (`silero-vad-unified-256ms-v6.2.1`, checked against FluidAudio 0.17.7's
/// `VadManager` on 2026-11-08).
///
/// Why a model rather than the level gate alone: every transcription model
/// invents text for audio without speech — a credit, a "Thank you.", a
/// repeated phrase — and no loudness threshold separates a quiet room from a
/// quiet voice. The level gate stays in front of this (it is free, and it
/// catches a muted microphone without loading anything); this decides the
/// cases it cannot.
///
/// The model is loaded lazily and never on the dictation path: the first
/// capture that wants it starts the load in the background and is gated by
/// nothing, exactly as if the detector did not exist. From the load on, every
/// capture is gated.
public actor SileroSpeechDetector: SpeechDetecting {
    /// Probability at or above which a 256 ms chunk counts as speech.
    ///
    /// FluidAudio's own default is 0.85, tuned for cutting an audiobook into
    /// tight segments. This is a different question — "did anyone speak at
    /// all?" — where a miss is expensive and a false positive is one wasted
    /// request, so it wants recall. 0.4 is Hex's measured choice on Silero
    /// v6.2 (`anomalyco/hex`, `transcription/speech_detector.rs`): Silero's
    /// own 0.5 missed a whisper at −43 dBFS, which is speech. Carried over on
    /// their evidence, not ours; `SpeechGateTests` pins the arithmetic, and
    /// the number wants a pass over our own corpus before it is trusted
    /// further.
    public static let speechProbability: Float = 0.4

    /// One chunk over the threshold is enough. Each is 256 ms
    /// (`VadManager.chunkSize` = 4096 at 16 kHz), already longer than the
    /// 160 ms of speech Hex requires before it believes a clip, so counting
    /// chunks would only make this stricter than the model's own resolution.
    public static let speechChunks = 1

    private var manager: VadManager?
    private var loading: Task<VadManager, Error>?
    private var unavailable = false

    public init() {}

    public func containsSpeech(cafURL: URL) async -> Bool? {
        guard let manager = ready() else { return nil }
        do {
            // `process(_: URL)` resamples to 16 kHz mono itself, so the capture
            // CAF goes in as it is.
            let results = try await manager.process(cafURL)
            guard !results.isEmpty else { return nil }
            let speaking = results.filter { $0.probability >= Self.speechProbability }.count
            let loudest = results.map(\.probability).max() ?? 0
            let verdict = speaking >= Self.speechChunks
            Log.transcription.info(
                "speech detector: \(speaking, privacy: .public)/\(results.count, privacy: .public) chunks over \(Self.speechProbability, format: .fixed(precision: 2), privacy: .public), peak \(loudest, format: .fixed(precision: 2), privacy: .public) — \(verdict ? "speech" : "no speech", privacy: .public)"
            )
            return verdict
        } catch {
            // A detector that failed decides nothing.
            Log.transcription.error("speech detector failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// The loaded model, or nil while it is not here yet — starting the load
    /// without waiting for it.
    private func ready() -> VadManager? {
        if let manager { return manager }
        guard !unavailable, loading == nil else { return nil }
        loading = Task { [config = Self.config] in
            let started = ContinuousClock.now
            let manager = try await VadManager(config: config)
            Log.transcription.info("speech detector loaded in \(Self.milliseconds(since: started), privacy: .public) ms")
            return manager
        }
        Task { await adopt() }
        return nil
    }

    private func adopt() async {
        guard let loading else { return }
        do {
            manager = try await loading.value
        } catch {
            // Includes the first-run download. One failure is not permanent —
            // but retrying it on every dictation is not free either, so the
            // detector stands down for this process and the level gate decides.
            unavailable = true
            Log.transcription.error(
                "speech detector unavailable — level gate only: \(error.localizedDescription, privacy: .public)"
            )
        }
        self.loading = nil
    }

    /// The Neural Engine runs this alongside Parakeet; Core ML falls back to
    /// the CPU by itself when it is busy.
    private static let config = VadConfig(
        defaultThreshold: speechProbability, computeUnits: .cpuAndNeuralEngine
    )

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}

/// Puts the speech detector in front of whichever service transcribes — the
/// local model and every cloud one alike, so a silent hold never becomes a
/// Gemini request, and a model never gets audio it would only hallucinate
/// over.
///
/// It throws `TranscriptionError.noSpeech`, which the coordinator treats as a
/// quiet discard: no error tone, no notice, nothing in History. That is the
/// existing `.silenceOnly` path (F9b), reached before the request instead of
/// after an empty answer.
public struct SpeechGatedTranscriptionService: TranscriptionServicing {
    private let wrapped: any TranscriptionServicing
    private let detector: any SpeechDetecting
    private let enabled: @Sendable () -> Bool

    public init(
        wrapping wrapped: any TranscriptionServicing,
        detector: any SpeechDetecting = SileroSpeechDetector(),
        enabled: @escaping @Sendable () -> Bool = { SettingsStore().speechGate }
    ) {
        self.wrapped = wrapped
        self.detector = detector
        self.enabled = enabled
    }

    public func transcribe(
        audioURL: URL, durationSeconds: Double, context: DictationContext
    ) async throws -> TranscriptionResult {
        if enabled(), await detector.containsSpeech(cafURL: audioURL) == false {
            throw TranscriptionError.noSpeech
        }
        return try await wrapped.transcribe(
            audioURL: audioURL, durationSeconds: durationSeconds, context: context
        )
    }
}
