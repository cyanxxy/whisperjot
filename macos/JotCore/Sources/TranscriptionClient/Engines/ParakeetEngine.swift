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
        case .v3: return "25 European languages · the original NVIDIA model"
        case .ultra: return "25 European languages · most accurate"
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

/// Downloads and presence, per variant, against FluidAudio 0.18.5.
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

    static func announce(_ readiness: Readiness) {
        NotificationCenter.default.post(name: .parakeetReadinessDidChange, object: readiness)
    }

    /// The variant chosen in Settings.
    public static var selected: ParakeetVariant { SettingsStore().parakeetVariant }

    public static var modelID: String { selected.modelID }

    static func directory(_ variant: ParakeetVariant) -> URL {
        AsrModels.defaultCacheDirectory(for: variant.version)
    }

    /// Whether the chosen variant is on disk.
    public static var isInstalled: Bool { isInstalled(selected) }

    public static func isInstalled(_ variant: ParakeetVariant) -> Bool {
        AsrModels.modelsExist(at: directory(variant), version: variant.version)
    }

    // FluidAudio 0.18.5 AsrModels.loadLocal and ModelCache, 2026-12-31.
    // load(from:) can delete and re-download a damaged cache. Recheck
    // layout here because Core ML can crash on a missing program or weight.
    static func loadInstalled(_ variant: ParakeetVariant, from folder: URL) throws -> AsrModels {
        try Task.checkCancellation()
        let repair = TranscriptionError.modelUnavailable(
            model: variant.modelID,
            detail: "In Settings → Transcription, remove \(variant.displayName) if installed, then download it again."
        )
        // modelsExist resolves the variant's folder relative to its parent.
        // loadLocal also opens a stray CTC head, which the required-file
        // check excludes. Neither supported variant ships that component.
        guard folder.lastPathComponent == directory(variant).lastPathComponent,
              !FileManager.default.fileExists(atPath: folder.appendingPathComponent(ModelNames.ASR.ctcHeadFile).path),
              AsrModels.modelsExist(at: folder, version: variant.version) else { throw repair }
        do {
            return try AsrModels.loadLocal(from: folder, version: variant.version)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw repair
        }
    }

    /// Downloads (and compiles) a variant. `progress` gets 0…1 on an
    /// unspecified queue. The menu bar and the retry queue react to the model
    /// arriving only when Parakeet is the chosen service.
    public static func download(
        _ variant: ParakeetVariant = selected, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await AsrModels.download(version: variant.version, progressHandler: { progress($0.fractionCompleted) })
        Log.transcription.info("Parakeet \(variant.rawValue, privacy: .public) downloaded")
        // A fresh download is recorded only once it has loaded and run — see
        // `prewarmIfSelected`. Any receipt from an earlier copy is wrong now.
        LocalModelReceipt.forget(variant: variant.rawValue)
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "parakeetModel")
        prewarmIfSelected()
    }

    public static func remove(_ variant: ParakeetVariant = selected) {
        try? FileManager.default.removeItem(at: directory(variant))
        LocalModelReceipt.forget(variant: variant.rawValue)
        Task {
            await ParakeetRuntime.shared.unload(variant)
            await releaseSessionsIfUnloaded()
        }
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "parakeetModel")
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
                await releaseSessionsIfUnloaded()
                // "Local model" is the setting's word, and a GGUF model is
                // one: hundreds of megabytes of Metal buffers, held the same way.
                await GGUFRuntime.shared.unloadIfIdle(after: idle)
                await TinyASRRuntime.shared.unloadIfIdle(after: idle)
            }
        }
    }

    /// Lets go of the word-spotting model once the model itself is unloaded.
    ///
    /// Boosting holds that second model for as long as it is asked to, so
    /// dropping the runtime's reference alone left it resident behind a
    /// status that said "idle". (The boosting and streaming sessions are
    /// built per dictation and hold nothing between two.)
    static func releaseSessionsIfUnloaded() async {
        guard await !ParakeetRuntime.shared.holdsModel else { return }
        await ParakeetVocabulary.shared.forget()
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
            let dir = directory(variant)
            let verdict = LocalModelReceipt.verify(variant: variant.rawValue, modelDirectory: dir)
            if case .changed(let paths) = verdict {
                Log.transcription.error(
                    "Parakeet \(variant.rawValue, privacy: .public) has changed on disk since it last worked (\(paths.count, privacy: .public) files, first: \(paths.first ?? "?", privacy: .public)) — re-download it if transcription fails"
                )
            }
            do {
                try await ParakeetRuntime.shared.prewarm(variant)
                // It loaded and ran: this tree is known good, so record it if
                // it has not been recorded yet.
                if case .unrecorded = verdict {
                    LocalModelReceipt.record(variant: variant.rawValue, modelDirectory: dir)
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

    // FluidAudio 0.18.5 (AsrManager/AsrModels, checked 2026-12-30):
    // the actor and its Sendable bundles can travel together. A concurrent
    // warm-up must never substitute another variant's bundles after an await.
    private struct Loaded: Sendable {
        let variant: ParakeetVariant
        let manager: AsrManager
        let models: AsrModels
    }
    private var resident: Loaded?
    /// A load in flight, so a dictation arriving mid-prewarm waits for it
    /// instead of starting a second one.
    private var loading: Task<Loaded, Error>?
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
    var holdsModel: Bool { resident != nil || loading != nil }

    /// Whether an inference ran recently enough that a refresher would be
    /// wasted work.
    func ranRecently() -> Bool {
        guard let lastRunAt else { return false }
        return ContinuousClock.now - lastRunAt < Self.warmWindow
    }

    /// The model was used without an inference running here: the streaming
    /// session decodes on its own manager over these same bundles.
    func noteUse() {
        guard resident != nil else { return }
        lastRunAt = ContinuousClock.now
    }

    func isReady(_ variant: ParakeetVariant) -> Bool {
        resident?.variant == variant
    }

    /// The loaded bundles, for a second consumer that must not load its own
    /// copy (the streaming session). nil when nothing is loaded yet or a
    /// different variant is — the caller then falls back to the batch path,
    /// which is what loads it.
    func models(for variant: ParakeetVariant) -> AsrModels? {
        guard resident?.variant == variant else { return nil }
        return resident?.models
    }

    /// Transcribes with the user's vocabulary biasing the decoder, when that
    /// is switched on, its CTC model is installed, and there is anything to
    /// bias towards. Falls back to the plain path for every other case, and
    /// for any failure inside the boosted one — a dictation must never be
    /// lost to an optional accuracy feature.
    func transcribe(
        _ cafURL: URL, variant: ParakeetVariant, keywords: [String], bypass: Bool = false
    ) async throws -> String {
        guard ParakeetVocabulary.shouldBoost(keywords: keywords) else {
            return try await transcribe(cafURL, variant: variant)
        }
        let models = try await loaded(variant).models
        return try await Self.decode(cafURL, bypass: bypass) { samples in
            let started = ContinuousClock.now
            let text = try await ParakeetVocabulary.shared.transcribe(samples, models: models, keywords: keywords)
            lastRunAt = ContinuousClock.now
            Log.transcription.info(
                "Parakeet \(variant.rawValue, privacy: .public) with \(keywords.count, privacy: .public) biased terms in \(started.elapsedMilliseconds, privacy: .public) ms"
            )
            return text
        } plain: {
            try await transcribe(cafURL, variant: variant)
        }
    }

    /// A failed Live attempt goes straight to the plain decoder. Never
    /// assign its failure to another recording with the same duration.
    static func decode(
        _ cafURL: URL, bypass: Bool = false, isolation: isolated (any Actor)? = #isolation,
        boosted: ([Float]) async throws -> String, plain: () async throws -> String
    ) async throws -> String {
        try Task.checkCancellation()
        if bypass { return try await plain() }
        do {
            var samples: [Float] = []
            try CaptureSamples.read(cafURL) { samples.append(contentsOf: $0) }
            let text = try await boosted(samples)
            // The boosted path decodes in sliding windows, a different
            // decoder from the one every other dictation gets. Nothing from
            // it is not yet "no speech": the plain decoder has the last word.
            if !text.isEmpty { return text }
            Log.transcription.info("vocabulary boosting heard nothing — transcribing without it")
        } catch {
            // Cancelled, or past its deadline: nobody is waiting for the words.
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            Log.transcription.error(
                "vocabulary boosting failed (\(error.localizedDescription, privacy: .public)) — transcribing without it"
            )
        }
        try Task.checkCancellation()
        return try await plain()
    }

    func transcribe(_ cafURL: URL, variant: ParakeetVariant) async throws -> String {
        let manager = try await loaded(variant).manager
        // A fresh decoder state per clip: state carried over would continue
        // the previous dictation's sentence.
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let started = ContinuousClock.now
        let result = try await manager.transcribe(cafURL, decoderState: &state)
        lastRunAt = ContinuousClock.now
        Log.transcription.info(
            "Parakeet \(variant.rawValue, privacy: .public): \(result.duration, format: .fixed(precision: 1))s of audio in \(started.elapsedMilliseconds) ms"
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
        if isReady(variant), ranRecently() { return }
        let manager = try await loaded(variant).manager
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let started = ContinuousClock.now
        _ = try await manager.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state)
        lastRunAt = ContinuousClock.now
        Log.transcription.info("Parakeet \(variant.rawValue, privacy: .public) warm-up pass in \(started.elapsedMilliseconds) ms")
    }

    /// Drops the model if nothing has run for `after`. Called from an idle
    /// timer, never from the dictation path: the next press reloads it, which
    /// costs seconds, so this is only worth it to give back the hundreds of
    /// megabytes a loaded model holds.
    func unloadIfIdle(after idle: Duration) -> Bool {
        guard let variant = resident?.variant, let lastRunAt else { return false }
        guard ContinuousClock.now - lastRunAt >= idle else { return false }
        resident = nil
        self.lastRunAt = nil
        Log.transcription.info(
            "unloaded Parakeet \(variant.rawValue, privacy: .public) after \(idle.components.seconds, privacy: .public)s idle"
        )
        return true
    }

    private func loaded(_ variant: ParakeetVariant) async throws -> Loaded {
        if let resident, resident.variant == variant { return resident }
        if let loading, loadingVariant == variant { return try await loading.value }
        let task = Task<Loaded, Error>(executorPreference: Self.loadExecutor) {
            let started = ContinuousClock.now
            // Neural Engine only. The GPU encoder option was removed: its
            // Core ML compile wrote a 1.1 GB cache over ~7 minutes at full CPU
            // for an ~8% speedup.
            let models = try ParakeetModel.loadInstalled(variant, from: ParakeetModel.directory(variant))
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            Log.transcription.info(
                "Parakeet \(variant.rawValue, privacy: .public) loaded in \(started.elapsedMilliseconds) ms"
            )
            return Loaded(variant: variant, manager: manager, models: models)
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
            let loaded = try await task.value
            resident = loaded
            ParakeetModel.announce(.ready)
            return loaded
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
        guard variant == nil || variant == resident?.variant else { return }
        resident = nil
        lastRunAt = nil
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
    private let pinnedVariant: ParakeetVariant?
    private var variant: ParakeetVariant { pinnedVariant ?? ParakeetModel.selected }

    public init() { pinnedVariant = nil }
    private init(variant: ParakeetVariant) { pinnedVariant = variant }

    private var skipBoosting = false

    public func forRequest() -> Self { Self(variant: variant) }
    public func forRequest(context: DictationContext) -> Self {
        var request = Self(variant: context.parakeetVariant ?? variant)
        request.skipBoosting = context.skipParakeetBoost
        return request
    }
    public var modelID: String { variant.modelID }

    public func requestDeadline(audioDuration: TimeInterval) async -> TimeInterval {
        let ready = await ParakeetRuntime.shared.isReady(variant)
        return TimeoutPolicy.parakeetDeadline(audioDuration: audioDuration, isReady: ready)
    }

    /// Every clip starts from a fresh decoder state, boosted or not, so it
    /// repeats itself.
    public var answersTheSameTwice: Bool { true }

    /// The terms worth biasing the decoder towards: the user's own Dictionary,
    /// without the screen terms `keywords` also carries.
    ///
    /// `keywords` arrives as the Dictionary plus whatever terms were on screen
    /// (`EngineTranscriptionService` builds it with
    /// `sanitizedVocabulary(adding: context.screenTerms)`), and the screen
    /// half is dropped here. Every term is tokenized and spotted against the
    /// audio on every dictation, so the cost grows with the list, and screen
    /// terms would spend it on hints that are speculative by nature. The
    /// Dictionary is the list the user deliberately wrote.
    ///
    /// An empty Dictionary therefore means no biasing at all, not "bias
    /// towards the screen": `ParakeetVocabulary.shouldBoost` sees no usable
    /// terms and the plain decoder path runs. The other engines are handed
    /// `keywords` whole, screen terms included, because their biasing is a
    /// request parameter that costs them nothing.
    static var biasTerms: [String] {
        DictionaryStore().sanitizedVocabulary()
    }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let variant = self.variant
        guard ParakeetModel.isInstalled(variant) else {
            // Kept, not failed: the recording waits for the download.
            throw TranscriptionError.modelUnavailable(
                model: variant.modelID, detail: "Download the Parakeet model in Settings → Transcription"
            )
        }
        // Waiting on a load (the first one on a Mac can take minutes): say so,
        // so the app can tell the user instead of looking stuck.
        if !(await ParakeetRuntime.shared.isReady(variant)) {
            ParakeetModel.announce(.preparing)
        }
        return try await LocalEngine.run(
            errorPrefix: "parakeet", artifactLabel: "Parakeet", deadline: deadline
        ) {
            EngineTranscript(text: try await ParakeetRuntime.shared.transcribe(
                cafURL, variant: variant, keywords: Self.biasTerms, bypass: skipBoosting
            ))
        }.text
    }
}
