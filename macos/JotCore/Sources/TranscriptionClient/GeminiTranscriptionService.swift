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

import Foundation

/// The transcription pipeline.
///
///   CAF → FLAC → interactions (mode: smart, custom_vocabulary)
///       → [optional] flash-lite cleanup for per-app tone → validation gate
///       → ReplacementEngine → inserted text.
///
/// The model now does filler removal, self-correction collapse and list
/// formatting itself, so the default path is ONE call. The cleanup pass survives
/// as an opt-in because it is the only thing that carries per-app tone.
///
/// Rules unchanged: one silent retry on transient transcribe failures; cleanup
/// has a hard deadline and NEVER blocks a good transcript; every failure is a
/// typed TranscriptionError mapping to the failure matrix.
public struct GeminiTranscriptionService: TranscriptionServicing {
    private let client: GeminiClient
    private let settings: SettingsStore
    /// Cleanup budget: probe median 0.3s; hard cap so raw fallback keeps us fast.
    static let cleanupDeadline: TimeInterval = 1.5

    public init(client: GeminiClient, settings: SettingsStore = SettingsStore()) {
        self.client = client
        self.settings = settings
    }

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let config = settings.geminiConfig
        let flacURL = audioURL.deletingLastPathComponent().appendingPathComponent("audio.flac")

        let encoded = try FLACEncoder.encode(cafURL: audioURL, flacURL: flacURL)
        Log.transcription.info("FLAC \(encoded.byteCount) bytes in \(Int(encoded.encodeSeconds * 1000))ms")
        let flacData = try Data(contentsOf: encoded.url)
        // The FLAC is derived data (re-encoded from the CAF on any retry) — once
        // it's in memory the file is pure duplication. Storage policy: the CAF is
        // the only audio artifact that persists.
        try? FileManager.default.removeItem(at: encoded.url)

        let policy = settings.formattingPolicy
        // Read once per dictation: a toggle flipped mid-flight must not change
        // the rules this transcript is being produced under.
        let vocabulary = Self.vocabularyPlan(screenTerms: context.screenTerms)
        let deadline = TimeoutPolicy.overallDeadline(audioDuration: durationSeconds)
        let heard = try await Self.transcriptWithSecondChance(
            durationSeconds: durationSeconds,
            primary: {
                try await transcribeWithRetry(
                    flacData: flacData, config: config, policy: policy,
                    vocabulary: vocabulary, deadline: deadline
                )
            },
            // NB: goes through the same policy-aware call as the primary path.
            // Sending this one down the old endpoint would leave a rare branch
            // silently on a different pipeline.
            resend: {
                try await sendTranscribe(
                    flacData: flacData, config: config, policy: policy,
                    vocabulary: vocabulary, deadline: deadline
                )
            }
        )
        let trimmedRaw = heard.text

        guard policy.cleanupPass else {
            // Dictionary rules are a HARD guarantee — they apply on every path
            // (audit L9). The gate is deliberately NOT run here: with no second
            // model there is no independent reference, and validate(raw:X, cleaned:X)
            // passes trivially, so running it would be theatre rather than safety.
            let rules = DictionaryStore().replacementRules()
            let text = ReplacementEngine.apply(rules, to: trimmedRaw)
            return TranscriptionResult(
                rawTranscript: trimmedRaw,
                cleanedTranscript: text,
                modelID: "\(config.transcribeModel)/\(policy.mode.rawValue)",
                isPartial: heard.isPartial
            )
        }

        let cleaned = await cleanupOrFallback(raw: trimmedRaw, context: context, config: config)
        return TranscriptionResult(
            rawTranscript: trimmedRaw,
            cleanedTranscript: cleaned,
            modelID: "\(config.transcribeModel)/\(policy.mode.rawValue)+\(config.cleanupModel)",
            isPartial: heard.isPartial
        )
    }

    // MARK: - Stages

    /// The primary request plus the F9a second chance, apart from the transport
    /// so its error contract is testable. Returns the trimmed transcript.
    ///
    /// ONLY a successful empty answer is `.emptyTranscript`. A re-send that throws
    /// (.offline, .timeout, .auth, a 429) is reported as exactly that: folding it
    /// into "empty" sent an offline dictation down the silence path — failed and
    /// not retryable, or discarded outright — instead of the retry queue.
    ///
    /// `resend` is nil for a model that would only repeat itself.
    static func transcriptWithSecondChance(
        durationSeconds: Double,
        primary: () async throws -> EngineTranscript,
        resend: (() async throws -> EngineTranscript)?
    ) async throws -> EngineTranscript {
        var heard = try await primary()
        var trimmed = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty, durationSeconds >= 0.6, let resend {
            // An empty result on real audio is sometimes model nondeterminism —
            // one re-send before surfacing anything (audit L25).
            Log.transcription.info("empty transcript on \(String(format: "%.1f", durationSeconds))s audio — one re-send")
            heard = try await resend()
            trimmed = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty else {
            // The coordinator classifies silence vs dropped-transcript by energy.
            throw TranscriptionError.emptyTranscript
        }
        return EngineTranscript(text: trimmed, isPartial: heard.isPartial)
    }

    /// Vocabulary is suppressed once it has PROVABLY broken a request.
    ///
    /// Keyed on the Dictionary's own vocabulary itself rather than a bare flag:
    /// editing the Dictionary changes the key and we try again, so one bad
    /// entry cannot disable the feature until relaunch with nothing telling
    /// the user why. Empty vocabulary is never suppressed.
    private static let vocabularySuppressed = Suppression()
    final class Suppression: @unchecked Sendable {
        private let lock = NSLock()
        private var blocked: [String]?
        func isBlocked(_ vocabulary: [String]) -> Bool {
            guard !vocabulary.isEmpty else { return false }
            lock.lock(); defer { lock.unlock() }
            return blocked == vocabulary
        }
        func block(_ vocabulary: [String]) {
            guard !vocabulary.isEmpty else { return }
            lock.lock(); blocked = vocabulary; lock.unlock()
        }
        func reset() {
            lock.lock(); blocked = nil; lock.unlock()
        }
    }

    /// What one dictation sends as `custom_vocabulary`, keeping the user's
    /// Dictionary distinct from per-window screen hints so a bad screen token
    /// can never blame or suppress the Dictionary.
    struct VocabularyPlan: Equatable {
        /// Sanitized terms from the Dictionary alone (empty when the Dictionary
        /// is empty or its current snapshot is suppressed).
        let dictionary: [String]
        /// Dictionary terms plus sanitized screen hints within the byte cap.
        let combined: [String]
    }

    /// Keyed on the Dictionary alone: screen hints change every dictation, so
    /// a key that included them would never match again.
    static func vocabularyPlan(
        dictionary: DictionaryStore = DictionaryStore(),
        screenTerms: [String],
        suppression: Suppression = vocabularySuppressed
    ) -> VocabularyPlan {
        let own = dictionary.sanitizedVocabulary()
        guard !suppression.isBlocked(own) else {
            return VocabularyPlan(dictionary: [], combined: [])
        }
        return VocabularyPlan(
            dictionary: own,
            combined: dictionary.sanitizedVocabulary(adding: screenTerms)
        )
    }

    /// Sends with `plan.combined`, failing open on `.badRequest`:
    /// 1. If screen hints rode along with Dictionary terms, try the Dictionary
    ///    alone first so a strange window token never drops or suppresses it.
    /// 2. If the Dictionary itself fails (or there were only screen hints),
    ///    retry without vocabulary.
    /// 3. Suppress the Dictionary snapshot ONLY when it was in the failing
    ///    request AND the vocabulary-free retry succeeded (so a bad API key's
    ///    400, or a bad screen hint with an empty Dictionary, never latches).
    static func sendWithVocabularyFallback<Heard>(
        plan: VocabularyPlan,
        suppression: Suppression = vocabularySuppressed,
        send: ([String]) async throws -> Heard
    ) async throws -> Heard {
        do {
            return try await send(plan.combined)
        } catch TranscriptionError.badRequest(let message) where !plan.combined.isEmpty && !AudioLimits.isLimitMessage(message) {
            if plan.combined != plan.dictionary, !plan.dictionary.isEmpty {
                Log.transcription.error("transcribe rejected with screen vocabulary (\(message, privacy: .private)) — retrying with dictionary only")
                do {
                    return try await send(plan.dictionary)
                } catch TranscriptionError.badRequest(let dictMessage) {
                    Log.transcription.error("transcribe rejected with dictionary vocabulary (\(dictMessage, privacy: .private)) — retrying without it")
                }
            } else {
                Log.transcription.error("transcribe rejected with vocabulary (\(message, privacy: .private)) — retrying without it")
            }
            let text = try await send([])
            if !plan.dictionary.isEmpty {
                suppression.block(plan.dictionary)
            }
            return text
        }
    }

    /// The ONE place a transcription request is sent. Every caller — primary,
    /// silent retry, and the empty-transcript second chance — goes through here.
    private func sendTranscribe(
        flacData: Data, config: GeminiConfig, policy: SettingsStore.FormattingPolicy,
        vocabulary: VocabularyPlan, deadline: TimeInterval
    ) async throws -> EngineTranscript {
        // The transport decision lives in ONE place so the fail-open retry below
        // cannot silently switch endpoints half way through a recovery.
        try await Self.sendWithVocabularyFallback(plan: vocabulary) { terms in
            if settings.usesLegacyTranscribeEndpoint {
                // Verbatim only — `mode` returns an empty transcript on this
                // endpoint. The tone pass, if enabled, still runs on top.
                return EngineTranscript(text: try await client.transcribe(
                    flacData: flacData, model: config.transcribeModel,
                    endpoint: config.endpoint, deadline: deadline, customVocabulary: terms
                ))
            }
            return try await client.transcribeInteraction(
                audio: flacData, model: config.transcribeModel, endpoint: config.endpoint,
                mode: policy.mode, customVocabulary: terms, deadline: deadline
            )
        }
    }

    private func transcribeWithRetry(
        flacData: Data, config: GeminiConfig, policy: SettingsStore.FormattingPolicy,
        vocabulary: VocabularyPlan, deadline: TimeInterval
    ) async throws -> EngineTranscript {
        do {
            return try await sendTranscribe(
                flacData: flacData, config: config, policy: policy,
                vocabulary: vocabulary, deadline: deadline
            )
        } catch let error as TranscriptionError {
            switch error {
            case .network, .timeout:
                // One silent retry for transient classes (audio is safe on disk).
                Log.transcription.info("transcribe retrying after \(String(describing: error), privacy: .public)")
                try await Task.sleep(nanoseconds: 500_000_000)
                return try await sendTranscribe(
                    flacData: flacData, config: config, policy: policy,
                    vocabulary: vocabulary, deadline: deadline
                )
            default:
                throw error
            }
        }
    }

    /// Also the tone pass for other transcription services: it is a Gemini
    /// call over text, whoever produced the transcript.
    func cleanupOrFallback(raw: String, context: DictationContext, config: GeminiConfig) async -> String {
        await TonePass(settings: settings).run(raw: raw, context: context) { instructions, request in
            try await client.cleanup(
                prompt: instructions + "\n\n" + request, model: config.cleanupModel,
                endpoint: config.endpoint, deadline: Self.cleanupDeadline
            )
        }
    }
}
