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

/// The user's Dictionary, biasing Parakeet's decoder instead of correcting its
/// output afterwards.
///
/// Until now the Dictionary could only rewrite finished text: if the model
/// heard "Mansoor" as "man sore", `ReplacementEngine` could fix that exact
/// spelling and nothing else. FluidAudio 0.17.7 ships the other half — a CTC
/// word-spotter and a BK-tree rescorer that run over the same audio and
/// replace a misrecognised word *where the acoustics support it*
/// (`CustomVocabularyContext`, `VocabularyBoostingSession`). This is the Swift
/// equivalent of the Parakeet vocabulary rescoring Hex patched into
/// transcribe.cpp.
///
/// Two costs, which is why it is off by default:
///
///  - **A second model.** The spotter needs Parakeet CTC 110M, its own
///    download, separate from the main model.
///  - **A different decoder path.** Boosting is only available on
///    `SlidingWindowAsrManager`, not on the `AsrManager` every dictation uses
///    today, so switching it on changes how the clip is decoded (overlapping
///    windows rather than one pass) — not only whether terms are boosted.
///    Keeping it opt-in means the default path stays exactly what shipped.
///
/// It reuses the already-loaded `AsrModels`, so turning it on costs the CTC
/// download and nothing more at load time.
public enum ParakeetVocabularySettings {
    /// Terms shorter than this are dropped by FluidAudio's rescorer
    /// (`CustomVocabularyContext.minTermLength`, default 3). Ours matches, so
    /// the count Settings shows is the count that will actually be used.
    public static let minimumTermLength = 3

    /// Most terms one dictation is biased towards, in Dictionary order. The
    /// spotter runs every term against the audio, so the cost grows with the
    /// list.
    ///
    /// 64 is Hex's number for the same list, which their comment attributes
    /// to transcribe.cpp's internal `k_vocab_max_terms`. That symbol is not
    /// in 0.4.1's public header and does not appear in its sources, so take
    /// the bound as ours rather than the library's: what the library itself
    /// documents (`docs/prompting.md`) is that terms past the prompt budget
    /// are dropped from the END of the list with a warning — which is why
    /// Dictionary order is preserved here, so the terms that survive are the
    /// ones the user put first.
    public static let maximumTerms = 64

    /// Longest term, in characters. Hex truncates at the same length. One
    /// absurd Dictionary entry must not spend the whole prompt budget and
    /// push every other term out of the list.
    public static let maximumTermLength = 64
}

public actor ParakeetVocabulary {
    public static let shared = ParakeetVocabulary()

    /// The hybrid 110M model. FluidAudio's own note calls its greedy decoding
    /// unusable, which does not matter here: it is only ever used as acoustic
    /// evidence for spotting a known term, never to produce a transcript.
    static let variant: CtcModelVariant = .ctc110m

    private var ctcModels: CtcModels?

    private init() {}

    // MARK: - Availability

    public static var directory: URL {
        CtcModels.defaultCacheDirectory(for: variant)
    }

    public static var isInstalled: Bool {
        CtcModels.modelsExist(at: directory)
    }

    /// Whether this dictation should take the boosted path at all.
    public static func shouldBoost(keywords: [String]) -> Bool {
        guard SettingsStore().parakeetVocabularyBoosting, isInstalled else { return false }
        return !usableTerms(from: keywords).isEmpty
    }

    /// The terms the rescorer will actually use: trimmed, truncated to a
    /// sane length, de-duplicated case-insensitively, and long enough to
    /// clear its minimum. A one- or two-letter term matches far too much
    /// audio for the rescorer to be safe; a model that takes the terms as text
    /// passes its own `minimumLength`.
    public static func usableTerms(
        from keywords: [String], minimumLength: Int = ParakeetVocabularySettings.minimumTermLength
    ) -> [String] {
        var seen = Set<String>()
        var terms: [String] = []
        for keyword in keywords {
            var trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= minimumLength else { continue }
            if trimmed.count > ParakeetVocabularySettings.maximumTermLength {
                trimmed = String(trimmed.prefix(ParakeetVocabularySettings.maximumTermLength))
            }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            terms.append(trimmed)
            if terms.count == ParakeetVocabularySettings.maximumTerms { break }
        }
        return terms
    }

    // MARK: - Installing

    public static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        // FluidAudio 0.18.5 reports download and compile progress from 0 to 1
        // (and skips the callback if the files are already on disk, so finish
        // at 1.0 either way).
        _ = try await CtcModels.download(
            variant: variant,
            progressHandler: { progress($0.fractionCompleted) }
        )
        progress(1.0)
        Log.transcription.info("Parakeet CTC model downloaded for vocabulary boosting")
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "parakeetVocabulary")
    }

    public static func remove() {
        try? FileManager.default.removeItem(at: directory)
        Task { await shared.forget() }
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "parakeetVocabulary")
    }

    func forget() {
        ctcModels = nil
    }

    // MARK: - Transcribing

    /// Transcribes a whole clip on `models`, with `keywords` biasing the decoder.
    ///
    /// Throws rather than falling back: `ParakeetRuntime.decode` owns the
    /// fallback, so that one place decides what happens when an optional
    /// accuracy feature fails.
    func transcribe(_ samples: [Float], models: AsrModels, keywords: [String]) async throws -> String {
        let manager = try await session(models: models, terms: Self.usableTerms(from: keywords))
        return try await ParakeetWindowedClip(manager).transcribe(samples)
    }

    /// A session for one clip, over the models already in memory.
    ///
    /// One per clip because a `SlidingWindowAsrManager` takes audio once: its
    /// input stream is made in `init` and ended by `finish()` and `cancel()`,
    /// and nothing reopens it — `reset()` clears the transcript, not the
    /// stream (FluidAudio 0.17.7, `SlidingWindowAsrManager.swift`). A kept
    /// one answered the first dictation and returned "" in 0 ms for every
    /// one after it. Building one is cheap: the Core ML bundles are shared,
    /// and what is rebuilt is the decoder state and the term tokenization.
    private func session(models: AsrModels, terms: [String]) async throws -> SlidingWindowAsrManager {
        let ctc = try await loadedCtcModels()
        let manager = SlidingWindowAsrManager()
        try await manager.loadModels(models)
        try await Self.configureBoosting(on: manager, terms: terms, ctcModels: ctc)
        return manager
    }

    /// Plain terms carry no CTC token IDs; the session tokenizes them with
    /// the CTC tokenizer at configure time (FluidAudio #851).
    static func configureBoosting(
        on manager: SlidingWindowAsrManager, terms: [String], ctcModels: CtcModels
    ) async throws {
        try await manager.configureVocabularyBoosting(
            vocabulary: CustomVocabularyContext(terms: terms.map { CustomVocabularyTerm(text: $0) }),
            ctcModels: ctcModels
        )
    }

    /// The loaded word-spotting models, or nil when they are not installed.
    /// For the streaming session, which composes with boosting but must never
    /// fail a dictation over it.
    func ctcModelsIfInstalled() async throws -> CtcModels? {
        guard Self.isInstalled else { return nil }
        return try await loadedCtcModels()
    }

    private func loadedCtcModels() async throws -> CtcModels {
        if let ctcModels { return ctcModels }
        let loaded = try await Self.loadInstalled(from: Self.directory)
        ctcModels = loaded
        return loaded
    }

    // FluidAudio 0.18.5 CtcModels.loadDirect, 2026-12-31. Only the
    // explicit Download action can replace a missing or damaged spotter.
    static func loadInstalled(from folder: URL) async throws -> CtcModels {
        try Task.checkCancellation()
        guard CtcModels.modelsExist(at: folder) else {
            throw TranscriptionError.localModel("The Parakeet word spotter is incomplete")
        }
        return try await CtcModels.loadDirect(from: folder, variant: variant)
    }
}
