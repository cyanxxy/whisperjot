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
import Synchronization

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
        let flacData = try AudioUpload.flac(from: audioURL)

        let policy = settings.formattingPolicy
        // Read once per dictation: a toggle flipped mid-flight must not change
        // the rules this transcript is being produced under.
        let vocabulary = Self.vocabularyPlan(screenTerms: context.screenTerms)
        let deadline = TimeoutPolicy.overallDeadline(audioDuration: durationSeconds)
        let languages = settings.spokenLanguages
        var mode = policy.mode
        let heard = try await Self.transcriptWithSecondChance(
            durationSeconds: durationSeconds,
            primary: {
                try await EngineHTTP.withTransientRetry(label: "transcribe") {
                    try await sendTranscribe(
                        flacData: flacData, config: config, mode: mode, languages: languages,
                        vocabulary: vocabulary, deadline: deadline
                    )
                }
            },
            // Asked again word for word when the languages are known: only that
            // mode can be told them, and smart mode has already had its turn.
            resend: {
                if !languages.codes.isEmpty { mode = .verbatim }
                return try await sendTranscribe(
                    flacData: flacData, config: config, mode: mode, languages: languages,
                    vocabulary: vocabulary, deadline: deadline
                )
            },
            isPlausible: context.accepts(from: settings)
        )

        return await TonePass.apply(
            raw: heard.text,
            isPartial: heard.isPartial,
            modelID: "\(config.transcribeModel)/\(mode.rawValue)",
            provider: .gemini,
            context: context,
            gemini: self,
            settings: settings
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
    ///
    /// Words the user cannot have said (`isPlausible`) are asked about again
    /// like no words at all, and never inserted: the recording is what is kept.
    static func transcriptWithSecondChance(
        durationSeconds: Double,
        primary: () async throws -> EngineTranscript,
        resend: (() async throws -> EngineTranscript)?,
        isPlausible: (String) -> Bool = { _ in true }
    ) async throws -> EngineTranscript {
        var heard = try await primary()
        var trimmed = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || !isPlausible(trimmed), durationSeconds >= 0.6, let resend {
            // An empty result on real audio is sometimes model nondeterminism —
            // one re-send before surfacing anything (audit L25).
            Log.transcription.info("\(trimmed.isEmpty ? "empty transcript" : "a transcript in no language the user speaks", privacy: .public) on \(String(format: "%.1f", durationSeconds))s audio — one re-send")
            heard = try await resend()
            trimmed = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty, isPlausible(trimmed) else {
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
    final class Suppression: Sendable {
        private let blocked = Mutex<[String]?>(nil)
        func isBlocked(_ vocabulary: [String]) -> Bool {
            guard !vocabulary.isEmpty else { return false }
            return blocked.withLock { $0 == vocabulary }
        }
        func block(_ vocabulary: [String]) {
            guard !vocabulary.isEmpty else { return }
            blocked.withLock { $0 = vocabulary }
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
        flacData: Data, config: GeminiConfig, mode: GeminiClient.TranscriptionMode, languages: SpokenLanguages,
        vocabulary: VocabularyPlan, deadline: TimeInterval
    ) async throws -> EngineTranscript {
        try await Self.sendWithVocabularyFallback(plan: vocabulary) { terms in
            try await SpokenLanguages.sending(mode == .verbatim ? languages.codes : [], none: []) { codes in
                try await client.transcribeInteraction(
                    audio: flacData, model: config.transcribeModel, endpoint: config.endpoint,
                    mode: mode, customVocabulary: terms, languageCodes: codes, deadline: deadline
                )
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
