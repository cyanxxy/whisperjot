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

    /// FluidAudio's default cache root for models
    /// (`~/Library/Application Support/FluidAudio/Models`).
    static var modelsRoot: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        return appSupport
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    /// Directory holding the cached Silero VAD repository.
    static var directory: URL {
        modelsRoot.appendingPathComponent(Repo.vad.folderName, isDirectory: true)
    }

    /// Whether the Silero VAD bundle is completely present on disk.
    public static var isInstalled: Bool {
        isInstalled(at: directory)
    }

    // FluidInference/silero-vad-coreml v6.2.1 model.mil and FluidAudio
    // 0.18.5 ModelCache.missingProgramFile, checked 2026-12-31. The
    // library's layout check is internal. Core ML can crash on a missing
    // program or weight before the detector has a chance to fail open.
    static func isInstalled(at directory: URL) -> Bool {
        let bundle = directory.appendingPathComponent(ModelNames.VAD.sileroVadFile, isDirectory: true)
        func nonempty(_ path: String) -> Bool {
            let file = bundle.appendingPathComponent(path).resolvingSymlinksInPath()
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            return values?.isRegularFile == true && (values?.fileSize ?? 0) > 0
        }
        guard nonempty("coremldata.bin"), nonempty("model.mil"),
              let program = try? String(contentsOf: bundle.appendingPathComponent("model.mil"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
              program.hasPrefix("program("), program.last == "}",
              let files = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: nil)
        else { return false }
        for case let file as URL in files where file.pathExtension == "partial" { return false }
        var weights = Set<String>()
        var rest = program[...]
        while let marker = rest.range(of: "@model_path/") {
            guard rest[..<marker.lowerBound].last == "\"",
                  let end = rest[marker.upperBound...].firstIndex(of: "\"") else { return false }
            let path = rest[marker.upperBound..<end]
            guard !path.isEmpty, path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
            weights.insert(String(path))
            rest = rest[end...]
        }
        return !weights.isEmpty && weights.allSatisfy(nonempty)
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

    typealias Reader = @Sendable (URL, (UnsafeBufferPointer<Float>) throws -> Void) throws -> Void
    typealias Analyze = @Sendable ([Float]) async throws -> Scan
    typealias Load = Task<Analyze?, Never>

    private let modelDirectory: URL
    private let read: Reader
    private let load: @Sendable (URL) async throws -> Analyze
    private let wait: @Sendable (Load) async -> Analyze?
    private var analyze: Analyze?
    private var loading: Load?
    private var unavailable = false

    public init() {
        self.init(modelDirectory: Self.directory)
    }

    init(
        modelDirectory: URL, read: @escaping Reader = CaptureSamples.read,
        load: @escaping @Sendable (URL) async throws -> Analyze = SileroSpeechDetector.loadSilero,
        wait: @escaping @Sendable (Load) async -> Analyze? = { await SileroSpeechDetector.waitForLoad($0) }
    ) {
        self.modelDirectory = modelDirectory
        self.read = read
        self.load = load
        self.wait = wait
    }

    public func containsSpeech(cafURL: URL) async -> Bool? {
        guard !Task.isCancelled, let analyze = await ready(), !Task.isCancelled else { return nil }
        do {
            // FluidAudio 0.18.5 AudioConverter tolerates a failed final read
            // for compressed audio. A quiet PCM prefix cannot justify deleting
            // the entire recording. Use the strict CAF reader (2026-12-31).
            var samples: [Float] = []
            try read(cafURL) { samples.append(contentsOf: $0) }
            guard !samples.isEmpty else { return nil }
            let started = ContinuousClock.now
            let scan = try await analyze(samples)
            guard !Task.isCancelled, let verdict = scan.foundSpeech else { return nil }
            Log.transcription.info(
                "speech detector: \(verdict ? "speech" : "no speech", privacy: .public) after \(scan.chunksRead, privacy: .public) chunks in \(started.elapsedMilliseconds, privacy: .public) ms, peak \(scan.loudest, format: .fixed(precision: 2), privacy: .public)"
            )
            return verdict
        } catch is CancellationError {
            return nil
        } catch {
            Log.transcription.error("speech detector failed: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    struct Scan: Equatable, Sendable {
        var foundSpeech: Bool?
        var chunksRead = 0
        var loudest: Float = 0
    }

    /// A valid hit suffices. Silence requires a valid score for every chunk.
    static func scan(
        _ samples: [Float], probability: ([Float]) async throws -> Float
    ) async rethrows -> Scan {
        var scan = Scan()
        for start in stride(from: 0, to: samples.count, by: VadManager.chunkSize) {
            guard !Task.isCancelled else { return scan }
            let chunk = Array(samples[start..<min(start + VadManager.chunkSize, samples.count)])
            let heard = try await probability(chunk)
            scan.chunksRead += 1
            guard !Task.isCancelled, heard.isFinite, (0...1).contains(heard) else { return scan }
            scan.loudest = max(scan.loudest, heard)
            if heard >= speechProbability {
                scan.foundSpeech = true
                return scan
            }
        }
        if scan.chunksRead > 0 { scan.foundSpeech = false }
        return scan
    }

    // The waiter can time out or be cancelled while the unstructured load
    // continues for other dictations (Swift Task reference, 2026-12-31).
    static func waitForLoad(_ load: Load, seconds: TimeInterval = 1.5) async -> Analyze? {
        guard !Task.isCancelled else { return nil }
        return try? await TimeoutPolicy.withDeadline(seconds: seconds) { await load.value }
    }

    /// Loads the model ahead of the first dictation. Never downloads one.
    public func prepare() {
        startLoading()
    }

    private func ready() async -> Analyze? {
        if let analyze { return analyze }
        startLoading()
        guard let loading else { return nil }
        return await wait(loading)
    }

    private func startLoading() {
        guard analyze == nil, !unavailable, loading == nil else { return }
        let bundleURL = modelDirectory.appendingPathComponent(ModelNames.VAD.sileroVadFile, isDirectory: true)
        guard FileManager.default.fileExists(atPath: bundleURL.path) else { return }
        loading = Task {
            defer { loading = nil }
            guard Self.isInstalled(at: modelDirectory) else { return nil }
            do {
                let result = try await load(bundleURL)
                analyze = result
                return result
            } catch {
                // A failed load, unlike a timed-out waiter, stands down for
                // this process instead of retrying a corrupt bundle each time.
                unavailable = true
                Log.transcription.error("speech detector unavailable: \(error.localizedDescription, privacy: .private)")
                return nil
            }
        }
    }

    private static func loadSilero(_ url: URL) async throws -> Analyze {
        let started = ContinuousClock.now
        let mlConfig = MLModelConfiguration()
        mlConfig.computeUnits = config.computeUnits
        let model = try await MLModel.load(contentsOf: url, configuration: mlConfig)
        let manager = VadManager(config: config, vadModel: model)
        Log.transcription.info("speech detector loaded in \(started.elapsedMilliseconds, privacy: .public) ms")
        return { samples in
            var state = await manager.makeStreamState()
            return try await Self.scan(samples) { chunk in
                let result = try await manager.processStreamingChunk(chunk, state: state)
                state = result.state
                return result.probability
            }
        }
    }

    /// The Neural Engine runs this alongside Parakeet; Core ML falls back to
    /// the CPU by itself when it is busy.
    private static let config = VadConfig(
        defaultThreshold: speechProbability, computeUnits: .cpuAndNeuralEngine
    )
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
        try Task.checkCancellation()
        let verdict = enabled() && !context.wasAskedForAgain
            ? await detector.containsSpeech(cafURL: audioURL) : nil
        try Task.checkCancellation()
        if verdict == false { throw TranscriptionError.noSpeech }
        do {
            return try await wrapped.transcribe(
                audioURL: audioURL, durationSeconds: durationSeconds, context: context
            )
        } catch TranscriptionError.emptyTranscript where verdict == true {
            throw TranscriptionError.untranscribedSpeech
        }
    }
}
