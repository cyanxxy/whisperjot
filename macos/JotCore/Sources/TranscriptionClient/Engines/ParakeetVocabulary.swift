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
    private var manager: SlidingWindowAsrManager?
    /// The term list the manager is currently configured with. Reconfiguring
    /// builds a new boosting session (it tokenizes every term), so it is done
    /// only when the list actually changes — and it does change per dictation
    /// when screen terms are switched on.
    private var configuredTerms: [String]?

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
    /// audio to be safe.
    public static func usableTerms(from keywords: [String]) -> [String] {
        var seen = Set<String>()
        var terms: [String] = []
        for keyword in keywords {
            var trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= ParakeetVocabularySettings.minimumTermLength else { continue }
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
        // FluidAudio's CTC download reports no progress, so this moves to a
        // determinate-looking midpoint and then completes. Better than a bar
        // that never moves; honest, because it is not a measurement.
        progress(0.1)
        _ = try await CtcModels.download(variant: variant)
        progress(1.0)
        Log.transcription.info("Parakeet CTC model downloaded for vocabulary boosting")
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
    }

    public static func remove() {
        try? FileManager.default.removeItem(at: directory)
        Task { await shared.forget() }
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
    }

    func forget() {
        ctcModels = nil
        manager = nil
        configuredTerms = nil
    }

    // MARK: - Transcribing

    /// Transcribes `cafURL` on `models`, with `keywords` biasing the decoder.
    ///
    /// Throws rather than falling back: the caller
    /// (`ParakeetRuntime.transcribe`) owns the fallback, so that one place
    /// decides what happens when an optional accuracy feature fails.
    func transcribe(_ cafURL: URL, models: AsrModels, keywords: [String]) async throws -> String {
        let terms = Self.usableTerms(from: keywords)
        let manager = try await configured(models: models, terms: terms)
        do {
            try await manager.startStreaming()
            // The whole clip, in order, then finish. This is a batch use of a
            // pseudo-streaming API: `finish()` drains what is buffered and
            // returns the complete transcript.
            //
            // Each buffer is read and handed over inside the loop, never
            // collected into an array first: `AVAudioPCMBuffer` is not
            // Sendable, and a local array of them is one region the compiler
            // cannot let us send piecemeal. One buffer at a time is sent and
            // never touched again, which is exactly what region isolation
            // allows.
            let file = try AVAudioFile(forReading: cafURL)
            let format = file.processingFormat
            while file.framePosition < file.length {
                let remaining = AVAudioFrameCount(file.length - file.framePosition)
                guard let buffer = AVAudioPCMBuffer(
                    pcmFormat: format, frameCapacity: min(Self.framesPerBuffer, remaining)
                ) else { break }
                try file.read(into: buffer)
                guard buffer.frameLength > 0 else { break }
                await manager.streamAudio(buffer)
            }
            let text = try await manager.finish()
            // The session is stateful across clips (decoder state,
            // accumulated tokens), so it is reset rather than carrying this
            // dictation's tail into the next one.
            try await manager.reset()
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            // A failure anywhere above leaves the session in a state we
            // cannot describe — mid-stream, half-drained — and it is cached
            // across dictations. Dropping it costs a reload; keeping it could
            // put this clip's words into the next transcript.
            dropSession()
            throw error
        }
    }

    /// Lets go of the streaming session, keeping the loaded CTC models: the
    /// session is what carries state between clips, and reloading the models
    /// is the expensive half.
    private func dropSession() {
        manager = nil
        configuredTerms = nil
    }

    private func configured(models: AsrModels, terms: [String]) async throws -> SlidingWindowAsrManager {
        if let manager, configuredTerms == terms { return manager }
        let ctc = try await loadedCtcModels()
        let manager = self.manager ?? SlidingWindowAsrManager()
        if self.manager == nil {
            try await manager.loadModels(models)
        }
        let context = CustomVocabularyContext(
            terms: terms.map { CustomVocabularyTerm(text: $0) }
        )
        // Plain terms carry no CTC token IDs; the session tokenizes them with
        // the CTC tokenizer at configure time (FluidAudio #851), so building
        // the context in code is enough.
        try await manager.configureVocabularyBoosting(vocabulary: context, ctcModels: ctc)
        self.manager = manager
        configuredTerms = terms
        Log.transcription.info("vocabulary boosting configured with \(terms.count, privacy: .public) terms")
        return manager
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
        let loaded = try await CtcModels.load(from: Self.directory, variant: Self.variant)
        ctcModels = loaded
        return loaded
    }

    /// One second of audio per buffer. FluidAudio converts to 16 kHz mono
    /// itself, and our captures already are, so this only chunks.
    static let framesPerBuffer: AVAudioFrameCount = 16_000

    /// How many buffers a clip of `seconds` is fed as — the arithmetic the
    /// streaming loop relies on, pinned by a test without touching Core ML.
    static func bufferCount(forSeconds seconds: Double, sampleRate: Double = 16_000) -> Int {
        let frames = Int((seconds * sampleRate).rounded(.down))
        guard frames > 0 else { return 0 }
        return (frames + Int(framesPerBuffer) - 1) / Int(framesPerBuffer)
    }
}
