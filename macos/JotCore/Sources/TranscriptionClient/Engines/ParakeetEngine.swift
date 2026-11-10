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
        /// Given back after sitting unused (`unloadLocalModelWhenIdle`). Not
        /// an error: the next dictation reloads it.
        case idle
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
        // A fresh download is recorded only once it has loaded and run — see
        // `prewarmIfSelected`. Any receipt from an earlier copy is wrong now.
        LocalModelReceipt.forget(variant: variant.rawValue)
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
        prewarmIfSelected()
    }

    public static func remove(_ variant: ParakeetVariant = selected) {
        try? FileManager.default.removeItem(at: directory(variant))
        LocalModelReceipt.forget(variant: variant.rawValue)
        Task {
            await ParakeetRuntime.shared.unload(variant)
            await releaseSessionsIfUnloaded()
        }
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
    }

    /// Watches for a model nobody is using and gives it back, when the user
    /// asked for that (`unloadLocalModelWhenIdle`, off by default). The other
    /// half of `prewarmIfSelected`: that one keeps a model loaded, this one
    /// hands it back.
    ///
    /// One sweeper for the process, checking once a minute — far coarser than
    /// the idle window itself, because being a few minutes late to free
    /// memory costs nothing and a tight timer wakes the CPU for nothing. It
    /// never runs during a dictation: `unloadIfIdle` only fires when no
    /// inference has run inside the window, and the actor serializes it
    /// against any that starts.
    ///
    /// On the main actor because the task handle is process-wide mutable
    /// state and this is called from the app's own setup; it makes the
    /// idempotence real rather than assumed.
    @MainActor
    public static func startIdleSweeper() {
        guard sweeper == nil else { return }
        sweeper = Task.detached(priority: .background) {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                let settings = SettingsStore()
                guard settings.unloadLocalModelWhenIdle else { continue }
                let idle = Duration.seconds(settings.localModelIdleMinutes * 60)
                if await ParakeetRuntime.shared.unloadIfIdle(after: idle) {
                    announce(.idle)
                }
                // Every tick, not only the one that unloads: a session that
                // was mid-stream then is let go on the next one.
                await releaseSessionsIfUnloaded()
                // "Local model" is the setting's word, and a GGUF model is
                // one: hundreds of megabytes of Metal buffers, held the same way.
                await GGUFRuntime.shared.unloadIfIdle(after: idle)
            }
        }
    }

    /// Lets go of the boosting and streaming sessions once the model itself
    /// is unloaded.
    ///
    /// Both hold the same compiled bundles `ParakeetRuntime` does, and the
    /// boosting one a second model besides, so dropping the runtime's
    /// reference alone gave back nothing for anyone who had used either:
    /// the memory stayed resident behind a status that said "idle".
    static func releaseSessionsIfUnloaded() async {
        guard await !ParakeetRuntime.shared.holdsModel else { return }
        await ParakeetVocabulary.shared.forget()
        await ParakeetLive.shared.releaseUnlessStreaming()
    }

    @MainActor
    public static func stopIdleSweeper() {
        sweeper?.cancel()
        sweeper = nil
    }

    @MainActor
    private static var sweeper: Task<Void, Never>?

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
            Task.detached(priority: .utility) {
                await ParakeetRuntime.shared.unload(nil)
                await releaseSessionsIfUnloaded()
            }
            return
        }
        let variant = settings.parakeetVariant
        guard isInstalled(variant) else { return }
        Task.detached(priority: .utility) {
            // Check the model on disk before loading it. A changed tree is
            // reported and the load goes ahead anyway: the receipt is
            // evidence, not a gate, and refusing to dictate over it would be
            // a worse failure than the one it warns about.
            switch LocalModelReceipt.verify(variant: variant.rawValue, modelDirectory: directory(variant)) {
            case .ok, .unrecorded, .absent:
                break
            case .changed(let paths):
                Log.transcription.error(
                    "Parakeet \(variant.rawValue, privacy: .public) has changed on disk since it last worked (\(paths.count, privacy: .public) files, first: \(paths.first ?? "?", privacy: .public)) — re-download it if transcription fails"
                )
            }
            do {
                try await ParakeetRuntime.shared.prewarm(variant)
                // It loaded and ran: this tree is known good, so record it if
                // it has not been recorded yet.
                if case .unrecorded = LocalModelReceipt.verify(
                    variant: variant.rawValue, modelDirectory: directory(variant)
                ) {
                    LocalModelReceipt.record(variant: variant.rawValue, modelDirectory: directory(variant))
                }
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
    /// The compiled bundles behind `manager`, kept so the vocabulary-boosting
    /// path can be handed the same models instead of loading a second copy of
    /// a 600 MB model (`SlidingWindowAsrManager.loadModels(_:)`).
    private var loadedModels: AsrModels?
    /// A load in flight, so a dictation arriving mid-prewarm waits for it
    /// instead of starting a second one.
    private var loading: Task<AsrManager, Error>?
    private var loadingVariant: ParakeetVariant?
    /// When this model last ran any inference, silent pass included. A loaded
    /// model is not necessarily a warm one: Core ML and the Neural Engine
    /// give a model's buffers back under memory pressure, and the run that
    /// brings them back pays for it. Tracked so an idle model can be warmed
    /// again before the words arrive instead of during them.
    private var lastRunAt: ContinuousClock.Instant?

    /// How long a model stays warm enough to skip a refresher. Not measured
    /// for Core ML — Hex measures ggml's Metal residency at three minutes and
    /// patches a keep-alive onto it, but the Neural Engine publishes nothing
    /// comparable. One minute is chosen so the silent pass runs at most once
    /// a minute, which is cheap, rather than from an observed eviction time.
    static let warmWindow: Duration = .seconds(60)

    var isLoading: Bool { loading != nil }

    /// Whether the compiled bundles are resident, or about to be.
    var holdsModel: Bool { manager != nil || loading != nil }

    /// Whether an inference ran recently enough that a refresher would be
    /// wasted work.
    func ranRecently() -> Bool {
        guard let lastRunAt else { return false }
        return ContinuousClock.now - lastRunAt < Self.warmWindow
    }

    /// The model was used without an inference running here: the streaming
    /// session decodes on its own manager over these same bundles.
    func noteUse() {
        guard manager != nil else { return }
        lastRunAt = ContinuousClock.now
    }

    func isReady(_ variant: ParakeetVariant) -> Bool {
        manager != nil && loadedVariant == variant
    }

    fileprivate func adopt(models: AsrModels) {
        loadedModels = models
    }

    /// The loaded bundles, for a second consumer that must not load its own
    /// copy (the streaming session). nil when nothing is loaded yet or a
    /// different variant is — the caller then falls back to the batch path,
    /// which is what loads it.
    func models(for variant: ParakeetVariant) -> AsrModels? {
        guard loadedVariant == variant else { return nil }
        return loadedModels
    }

    /// Transcribes with the user's vocabulary biasing the decoder, when that
    /// is switched on, its CTC model is installed, and there is anything to
    /// bias towards. Falls back to the plain path for every other case, and
    /// for any failure inside the boosted one — a dictation must never be
    /// lost to an optional accuracy feature.
    func transcribe(
        _ cafURL: URL, variant: ParakeetVariant, keywords: [String]
    ) async throws -> String {
        guard ParakeetVocabulary.shouldBoost(keywords: keywords) else {
            return try await transcribe(cafURL, variant: variant)
        }
        // Loading the plain manager first is deliberate: it is what warms the
        // model and fills `loadedModels`, and it is the fallback.
        _ = try await loaded(variant)
        guard let models = loadedModels else {
            return try await transcribe(cafURL, variant: variant)
        }
        do {
            let started = ContinuousClock.now
            let text = try await ParakeetVocabulary.shared.transcribe(
                cafURL, models: models, keywords: keywords
            )
            lastRunAt = ContinuousClock.now
            Log.transcription.info(
                "Parakeet \(variant.rawValue, privacy: .public) with \(keywords.count, privacy: .public) biased terms in \(Self.milliseconds(since: started), privacy: .public) ms"
            )
            return text
        } catch {
            Log.transcription.error(
                "vocabulary boosting failed (\(error.localizedDescription, privacy: .public)) — transcribing without it"
            )
            return try await transcribe(cafURL, variant: variant)
        }
    }

    func transcribe(_ cafURL: URL, variant: ParakeetVariant) async throws -> String {
        let manager = try await loaded(variant)
        // A fresh decoder state per clip: state carried over would continue
        // the previous dictation's sentence.
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let started = ContinuousClock.now
        let result = try await manager.transcribe(cafURL, decoderState: &state)
        lastRunAt = ContinuousClock.now
        Log.transcription.info(
            "Parakeet \(variant.rawValue, privacy: .public): \(result.duration, format: .fixed(precision: 1))s of audio in \(Self.milliseconds(since: started)) ms"
        )
        return result.text
    }

    /// Load if needed, then decode one second of silence: the first inference
    /// on a freshly loaded Neural Engine graph is the slow one, and it should
    /// not be the user's.
    ///
    /// Safe to call on every hotkey press. A model that ran inside
    /// `warmWindow` returns at once; an idle one pays for its own refresher
    /// while the user is still speaking, which is the whole point of calling
    /// it at key-down rather than at transcription time.
    func prewarm(_ variant: ParakeetVariant) async throws {
        if loadedVariant == variant, manager != nil, ranRecently() { return }
        let manager = try await loaded(variant)
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let started = ContinuousClock.now
        _ = try await manager.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state)
        lastRunAt = ContinuousClock.now
        Log.transcription.info("Parakeet \(variant.rawValue, privacy: .public) warm-up pass in \(Self.milliseconds(since: started)) ms")
    }

    /// Drops the model if nothing has run for `after`. Called from an idle
    /// timer, never from the dictation path: the next press reloads it, which
    /// costs seconds, so this is only worth it to give back the hundreds of
    /// megabytes a loaded model holds.
    func unloadIfIdle(after idle: Duration) -> Bool {
        guard manager != nil, let lastRunAt else { return false }
        guard ContinuousClock.now - lastRunAt >= idle else { return false }
        let variant = loadedVariant
        manager = nil
        loadedVariant = nil
        loadedModels = nil
        self.lastRunAt = nil
        Log.transcription.info(
            "unloaded Parakeet \(variant?.rawValue ?? "model", privacy: .public) after \(idle.components.seconds, privacy: .public)s idle"
        )
        return true
    }

    private func loaded(_ variant: ParakeetVariant) async throws -> AsrManager {
        if let manager, loadedVariant == variant { return manager }
        if let loading, loadingVariant == variant { return try await loading.value }
        let task = Task<AsrManager, Error>(executorPreference: Self.loadExecutor) { [weak self] in
            let started = ContinuousClock.now
            // Neural Engine only. The GPU encoder option was removed: its
            // Core ML compile wrote a 1.1 GB cache over ~7 minutes at full CPU
            // for an ~8% speedup.
            let models = try await AsrModels.load(from: ParakeetModel.directory(variant), version: variant.version)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            await self?.adopt(models: models)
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
        loadedModels = nil
        lastRunAt = nil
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
/// is the model's own rate).
///
/// The Dictionary reaches the model only when vocabulary boosting is switched
/// on: FluidAudio's rescorer needs a second model (Parakeet CTC 110M) and a
/// different decoder path, so it is opt-in — see `ParakeetVocabulary`. Either
/// way the Dictionary's replacement rules still run on the text afterwards,
/// as on every path.
public struct ParakeetEngine: TranscriptionEngine {
    public init() {}

    public var modelID: String { ParakeetModel.modelID }

    /// The plain decoder starts from a fresh state every clip, so it repeats
    /// itself. The boosted one runs through a session that is kept between
    /// dictations; an empty answer from it gets the second look a cloud
    /// model's would.
    public var answersTheSameTwice: Bool {
        !ParakeetVocabulary.shouldBoost(keywords: Self.biasTerms)
    }

    /// The terms worth biasing the decoder towards: the user's own Dictionary,
    /// without the screen terms `keywords` also carries.
    ///
    /// `keywords` arrives as the Dictionary plus whatever terms were on screen
    /// (`EngineTranscriptionService` builds it with
    /// `sanitizedVocabulary(adding: context.screenTerms)`), and the screen
    /// half is dropped here. Reconfiguring the rescorer re-tokenizes the
    /// whole list through the CTC tokenizer, so a list that changes with the
    /// frontmost window pays that on every single dictation — for hints that
    /// are speculative by nature. The Dictionary is the list the user
    /// deliberately wrote and it is stable, so one configured session serves
    /// dictation after dictation.
    ///
    /// An empty Dictionary therefore means no biasing at all, not "bias
    /// towards the screen": `ParakeetVocabulary.shouldBoost` sees no usable
    /// terms and the plain decoder path runs. The other engines are handed
    /// `keywords` whole, screen terms included, because their biasing is a
    /// per-run parameter with no session to rebuild.
    static var biasTerms: [String] {
        DictionaryStore().sanitizedVocabulary()
    }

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
            // The deadline is the caller's. A local model cannot hit a rate
            // limit or a dead socket, but it can wedge on a Core ML load or a
            // Neural Engine that never answers, and that has to surface as a
            // timeout the user can retry rather than a pill that spins.
            let raw = try await GeminiClient.withDeadline(seconds: deadline) {
                try await ParakeetRuntime.shared.transcribe(
                    cafURL, variant: variant, keywords: Self.biasTerms
                )
            }
            // Nothing stands between this model and the user's cursor, so the
            // artifacts a subtitle-trained model emits over near-silence are
            // stripped here. An all-artifact answer reads as silence (F9b).
            let text = LocalTranscriptHygiene.strip(raw)
            if text.isEmpty, !raw.isEmpty {
                Log.transcription.info("Parakeet produced only a model artifact — reading it as silence")
                throw TranscriptionError.emptyTranscript
            }
            return text
        } catch let error as TranscriptionError {
            throw error
        } catch is GeminiClient.DeadlineExceeded {
            throw TranscriptionError.localModel("parakeet: no answer within the deadline")
        } catch {
            // Retryable once, then queued: a local failure says nothing
            // permanent about this audio.
            throw TranscriptionError.localModel("parakeet: \(error.localizedDescription)")
        }
    }
}
