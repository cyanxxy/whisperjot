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

import CoreML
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
/// (`silero-vad-unified-256ms-v6.2.1`, checked against FluidAudio 0.18.5's
/// `VadManager` and `ModelNames.VAD` on 2026-12-04).
///
/// Why a model rather than the level gate alone: every transcription model
/// invents text for audio without speech — a credit, a "Thank you.", a
/// repeated phrase — and no loudness threshold separates a quiet room from a
/// quiet voice. The level gate stays in front of this (it is free, and it
/// catches a muted microphone without loading anything); this decides the
/// cases it cannot.
///
/// Never downloads from the dictation path: `AGENTS.md` and `docs/PRIVACY.md`
/// forbid unsolicited contact with `huggingface.co`. When the model is not yet
/// on disk, `containsSpeech` returns `nil` immediately; only the user-started
/// `download(progress:)` in Settings fetches it. Once on disk, `ready()`
/// loads the compiled Core ML bundle straight from the filesystem and passes
/// it to `VadManager(config:vadModel:)`, so the dictation path can never touch
/// the network.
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

    /// FluidAudio's default cache root for models
    /// (`~/Library/Application Support/FluidAudio/Models`).
    public static var modelsRoot: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        return appSupport
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    /// Directory holding the cached Silero VAD repository.
    public static var directory: URL {
        modelsRoot.appendingPathComponent(Repo.vad.folderName, isDirectory: true)
    }

    /// Path to the compiled Core ML bundle inside `directory`.
    public static var modelURL: URL {
        directory.appendingPathComponent(ModelNames.VAD.sileroVadFile, isDirectory: true)
    }

    /// Whether the Silero VAD bundle is completely present on disk.
    public static var isInstalled: Bool {
        isInstalled(at: directory)
    }

    /// Load-ready check matching FluidAudio's `ModelCache.isCacheComplete`:
    /// requires the compiled bundle's `coremldata.bin` and rejects a folder
    /// with leftover `*.partial` files from an interrupted download.
    static func isInstalled(at directory: URL) -> Bool {
        let fm = FileManager.default
        let bundle = directory.appendingPathComponent(ModelNames.VAD.sileroVadFile, isDirectory: true)
        guard fm.fileExists(atPath: bundle.appendingPathComponent("coremldata.bin").path) else {
            return false
        }
        if let enumerator = fm.enumerator(at: bundle, includingPropertiesForKeys: nil) {
            for case let file as URL in enumerator where file.pathExtension == "partial" {
                return false
            }
        }
        return true
    }

    /// User-started download from Settings → Dictation. Fetches Silero VAD
    /// (~1.2 MB) from Hugging Face into FluidAudio's cache and notifies UI.
    public static func download(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        let handler: ProgressHandler?
        if let progress {
            handler = { update in progress(update.fractionCompleted) }
        } else {
            handler = nil
        }
        try await ModelHub.download(.vad, to: modelsRoot, progressHandler: handler)
        progress?(1.0)
        Log.transcription.info("Silero VAD speech detector downloaded")
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "speechGateModel")
    }

    /// Removes the cached Silero VAD model from disk.
    public static func remove() {
        try? FileManager.default.removeItem(at: directory)
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "speechGateModel")
    }

    private let modelDirectory: URL
    private var manager: VadManager?
    private var loading: Task<VadManager, Error>?
    private var unavailable = false

    public init() {
        self.modelDirectory = Self.directory
    }

    /// Test seam: point at a temporary directory so tests can verify offline
    /// behaviour without touching `~/Library/Application Support`.
    init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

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

    /// The loaded model, or nil while it is not here yet — starting the local
    /// disk load without waiting for it, and never initiating a download.
    private func ready() -> VadManager? {
        if let manager { return manager }
        guard Self.isInstalled(at: modelDirectory) else { return nil }
        guard !unavailable, loading == nil else { return nil }
        let bundleURL = modelDirectory.appendingPathComponent(ModelNames.VAD.sileroVadFile, isDirectory: true)
        loading = Task { [config = Self.config] in
            let started = ContinuousClock.now
            let mlConfig = MLModelConfiguration()
            mlConfig.computeUnits = config.computeUnits
            let model = try await MLModel.load(contentsOf: bundleURL, configuration: mlConfig)
            let manager = VadManager(config: config, vadModel: model)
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
            // A corrupt bundle on disk must not retry on every dictation;
            // stand down for this process and let the level gate decide.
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
