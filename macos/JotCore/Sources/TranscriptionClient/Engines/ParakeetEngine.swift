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

/// The Parakeet builds a user can pick. Both are NVIDIA Parakeet TDT
/// 0.6B v3 underneath, converted to Core ML by FluidInference and run on the
/// Neural Engine — the fastest place for this model on a Mac (MLX on the GPU
/// measured ~2.6× slower on short clips). CC-BY-4.0 weights, both.
public enum ParakeetVariant: String, CaseIterable, Sendable {
    /// nvidia/parakeet-tdt-0.6b-v3 itself.
    case v3
    /// moondream's post-training of v3: same 25 languages and speed, fewer
    /// errors (FLEURS 11.7% vs 14.8% WER, LibriSpeech other 3.8% vs 4.1%).
    /// FluidAudio's recommendation for new work.
    case ultra
    // Phonon-2 (FluidAudio `.phonon2`) was offered and removed: its first
    // Neural Engine load compiles three encoder functions at ~55 s each (model
    // card), minutes of a dictation looking stuck. A stored "phonon2" choice
    // reads as v3.

    public var displayName: String {
        switch self {
        case .v3: return "Parakeet v3"
        case .ultra: return "Parakeet Ultra"
        }
    }

    public var summary: String {
        switch self {
        case .v3: return "25 languages · the original NVIDIA model"
        case .ultra: return "25 languages · most accurate"
        }
    }

    public var downloadSize: String {
        switch self {
        case .v3: return "about 480 MB"
        case .ultra: return "about 630 MB"
        }
    }

    /// What History records as the model.
    public var modelID: String {
        switch self {
        case .v3: return "parakeet-tdt-0.6b-v3"
        case .ultra: return "parakeet-ultra"
        }
    }

    var version: AsrModelVersion {
        switch self {
        case .v3: return .v3
        case .ultra: return .ultra
        }
    }
}

public extension Notification.Name {
    /// Parakeet started or finished getting a model ready (object: a
    /// `ParakeetModel.Readiness`). Posted from any thread.
    static let parakeetReadinessDidChange = Notification.Name("whisperjot.parakeet-readiness")
}

/// Downloads and presence, per variant, against FluidAudio v0.17.7's source
/// (not its README, whose samples no longer match the API).
///
/// The one network use is the download (Hugging Face, FluidInference's
/// Core ML repos), started by the user in Settings. After that, transcription
/// never leaves the Mac: models are only ever loaded when they are already on
/// disk, and loading from disk does not touch the network.
public enum ParakeetModel {
    /// Where the chosen model stands in memory. `preparing` can last minutes
    /// the first time a model is loaded on a Mac — Core ML compiles it for the
    /// Neural Engine once (seconds to minutes, by model), then loads it from cache
    /// in well under a second.
    public enum Readiness: Sendable, Equatable {
        case preparing, ready, failed
    }

    /// Whether a load is under way right now.
    public static func isPreparing() async -> Bool { await ParakeetRuntime.shared.isLoading }

    /// Whether the chosen variant is loaded and warm.
    public static func isReady() async -> Bool { await ParakeetRuntime.shared.isReady(selected) }

    static func announce(_ readiness: Readiness) {
        NotificationCenter.default.post(name: .parakeetReadinessDidChange, object: readiness)
    }

    /// The variant chosen in Settings.
    public static var selected: ParakeetVariant { SettingsStore().parakeetVariant }

    public static var modelID: String { selected.modelID }
    public static var downloadSize: String { selected.downloadSize }

    static func directory(_ variant: ParakeetVariant) -> URL {
        AsrModels.defaultCacheDirectory(for: variant.version)
    }

    /// Whether the chosen variant is on disk.
    public static var isInstalled: Bool { isInstalled(selected) }

    public static func isInstalled(_ variant: ParakeetVariant) -> Bool {
        AsrModels.modelsExist(at: directory(variant), version: variant.version)
    }

    /// Downloads (and compiles) a variant. `progress` gets 0…1 on an
    /// unspecified queue. Posts the same notification as a saved key, so the
    /// menu bar and the retry queue react to the model arriving like one.
    public static func download(
        _ variant: ParakeetVariant = selected, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await AsrModels.download(version: variant.version, progressHandler: { progress($0.fractionCompleted) })
        Log.transcription.info("Parakeet \(variant.rawValue, privacy: .public) downloaded")
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
        prewarmIfSelected()
    }

    public static func remove(_ variant: ParakeetVariant = selected) {
        try? FileManager.default.removeItem(at: directory(variant))
        Task { await ParakeetRuntime.shared.unload(variant) }
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
    }

    /// Loads the chosen variant and runs one silent pass through it, off the
    /// main actor, when Parakeet is the transcription service — so the first
    /// dictation does not pay the Core ML load (seconds; minutes on the very
    /// first Neural Engine compile). When another service is chosen, the
    /// loaded model is released instead: it is hundreds of MB of memory.
    ///
    /// Called when the user picks Parakeet, a variant, or finishes a download —
    /// never at launch. Core ML only keeps a compile that runs to the end, so a
    /// launch-time compile cut short by a quit or rebuild started over at full
    /// CPU on every launch (minutes each, gigabytes of half-written cache).
    /// After launch the first dictation loads it, from cache once compiled.
    public static func prewarmIfSelected() {
        let settings = SettingsStore()
        guard settings.transcriptionProvider == .parakeet else {
            Task.detached(priority: .utility) { await ParakeetRuntime.shared.unload(nil) }
            return
        }
        let variant = settings.parakeetVariant
        guard isInstalled(variant) else { return }
        Task.detached(priority: .utility) {
            do {
                try await ParakeetRuntime.shared.prewarm(variant)
            } catch {
                Log.transcription.error("Parakeet prewarm failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// The loaded model, kept for the life of the process: loading compiles the
/// Core ML bundles, which is seconds the first time and must not be paid per
/// dictation. One manager, because `AsrManager` serializes its calls anyway;
/// switching variant swaps it.
actor ParakeetRuntime {
    static let shared = ParakeetRuntime()

    private var manager: AsrManager?
    private var loadedVariant: ParakeetVariant?
    /// A load in flight, so a dictation arriving mid-prewarm waits for it
    /// instead of starting a second one.
    private var loading: Task<AsrManager, Error>?
    private var loadingVariant: ParakeetVariant?

    var isLoading: Bool { loading != nil }

    func isReady(_ variant: ParakeetVariant) -> Bool {
        manager != nil && loadedVariant == variant
    }

    func transcribe(_ cafURL: URL, variant: ParakeetVariant) async throws -> String {
        let manager = try await loaded(variant)
        // A fresh decoder state per clip: state carried over would continue
        // the previous dictation's sentence.
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let started = ContinuousClock.now
        let result = try await manager.transcribe(cafURL, decoderState: &state)
        Log.transcription.info(
            "Parakeet \(variant.rawValue, privacy: .public): \(result.duration, format: .fixed(precision: 1))s of audio in \(Self.milliseconds(since: started)) ms"
        )
        return result.text
    }

    /// Load, then decode one second of silence: the first inference on a
    /// freshly loaded Neural Engine graph is the slow one, and it should not be
    /// the user's.
    func prewarm(_ variant: ParakeetVariant) async throws {
        if loadedVariant == variant, manager != nil { return }
        let manager = try await loaded(variant)
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let started = ContinuousClock.now
        _ = try await manager.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state)
        Log.transcription.info("Parakeet \(variant.rawValue, privacy: .public) warm-up pass in \(Self.milliseconds(since: started)) ms")
    }

    private func loaded(_ variant: ParakeetVariant) async throws -> AsrManager {
        if let manager, loadedVariant == variant { return manager }
        if let loading, loadingVariant == variant { return try await loading.value }
        let task = Task<AsrManager, Error>(executorPreference: Self.loadExecutor) {
            let started = ContinuousClock.now
            // Neural Engine only. The GPU encoder option was removed: its
            // Core ML compile wrote a 1.1 GB cache over ~7 minutes at full CPU
            // for an ~8% speedup.
            let models = try await AsrModels.load(from: ParakeetModel.directory(variant), version: variant.version)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            Log.transcription.info(
                "Parakeet \(variant.rawValue, privacy: .public) loaded in \(Self.milliseconds(since: started)) ms"
            )
            return manager
        }
        loading = task
        loadingVariant = variant
        ParakeetModel.announce(.preparing)
        defer {
            if loadingVariant == variant {
                loading = nil
                loadingVariant = nil
            }
        }
        do {
            let manager = try await task.value
            self.manager = manager
            loadedVariant = variant
            ParakeetModel.announce(.ready)
            return manager
        } catch {
            ParakeetModel.announce(.failed)
            throw error
        }
    }

    /// FluidAudio 0.17.7 builds each model with the blocking
    /// `MLModel(contentsOf:configuration:)`, not the async `MLModel.load`, and a
    /// first compile holds that call for minutes. Swift's shared pool has one
    /// thread per core and its tasks must not block, so the load prefers a
    /// queue of its own (TaskExecutor reference, checked 2026-10-18: nonisolated
    /// async code — FluidAudio's loaders — runs on the preferred executor).
    private static let loadExecutor = QueueTaskExecutor(label: "whisperjot.parakeet.load")

    /// nil = whatever is loaded.
    func unload(_ variant: ParakeetVariant?) {
        guard variant == nil || variant == loadedVariant else { return }
        manager = nil
        loadedVariant = nil
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}

/// Runs a task's nonisolated work on its own dispatch queue instead of
/// Swift's shared concurrency pool, for work that blocks a thread.
final class QueueTaskExecutor: TaskExecutor {
    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        queue.async { job.runSynchronously(on: executor) }
    }
}

/// Parakeet as an engine. It reads the capture CAF itself (16 kHz mono, which
/// is the model's own rate). The Dictionary is not applied by the model —
/// FluidAudio's vocabulary boosting needs a second, separate model — but the
/// Dictionary's replacement rules still run on the text, as on every path.
public struct ParakeetEngine: TranscriptionEngine {
    public init() {}

    public var modelID: String { ParakeetModel.modelID }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let variant = ParakeetModel.selected
        guard ParakeetModel.isInstalled(variant) else {
            // Kept, not failed: the recording waits for the download.
            throw TranscriptionError.modelUnavailable(
                model: modelID, detail: "Download the Parakeet model in Settings → Transcription"
            )
        }
        // Waiting on a load (the first one on a Mac can take minutes): say so,
        // so the app can tell the user instead of looking stuck.
        if !(await ParakeetRuntime.shared.isReady(variant)) {
            ParakeetModel.announce(.preparing)
        }
        do {
            return try await ParakeetRuntime.shared.transcribe(cafURL, variant: variant)
        } catch let error as TranscriptionError {
            throw error
        } catch {
            // Retryable once, then queued: a local failure says nothing
            // permanent about this audio.
            throw TranscriptionError.network("parakeet: \(error.localizedDescription)")
        }
    }
}
