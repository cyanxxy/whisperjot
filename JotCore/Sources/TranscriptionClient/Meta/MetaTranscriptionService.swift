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

/// The pipeline when Meta transcribes.
///
///   CAF → WAV → Muse Voice Transcribe (PUSH_TO_TALK, keywords)
///       → [optional] Gemini tone pass → validation gate
///       → ReplacementEngine → inserted text.
///
/// Muse has no smart mode, so its text is word for word. The tone pass is
/// Gemini's, and runs only when it is switched on AND a Gemini key is stored:
/// choosing Meta must never fail a dictation over a key it does not need.
/// Same rules as the Gemini path otherwise — one silent retry on transient
/// failures, one re-send of an empty answer, the Dictionary failing open.
public struct MetaTranscriptionService: TranscriptionServicing {
    private let client: MetaClient
    /// Supplies the tone pass; never transcribes here.
    private let gemini: GeminiTranscriptionService
    private let settings: SettingsStore
    private let config: MetaConfig

    public init(
        client: MetaClient, gemini: GeminiTranscriptionService,
        settings: SettingsStore = SettingsStore(), config: MetaConfig = MetaConfig()
    ) {
        self.client = client
        self.gemini = gemini
        self.settings = settings
        self.config = config
    }

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let wav = try WAVEncoder.encode(cafURL: audioURL)
        Log.transcription.info("WAV \(wav.count) bytes for Meta")
        let keywords = DictionaryStore().sanitizedVocabulary()
        let deadline = TimeoutPolicy.overallDeadline(audioDuration: durationSeconds)

        let raw = try await GeminiTranscriptionService.transcriptWithSecondChance(
            durationSeconds: durationSeconds,
            primary: { try await sendWithRetry(wav: wav, keywords: keywords, deadline: deadline) },
            resend: { try await send(wav: wav, keywords: keywords, deadline: deadline) }
        )

        let geminiConfig = settings.geminiConfig
        guard settings.formattingPolicy.cleanupPass, KeychainStore.hasAPIKey else {
            // The Dictionary's hard guarantee holds on every path (audit L9).
            let text = ReplacementEngine.apply(DictionaryStore().replacementRules(), to: raw)
            return TranscriptionResult(rawTranscript: raw, cleanedTranscript: text, modelID: config.transcribeModel)
        }
        let cleaned = await gemini.cleanupOrFallback(raw: raw, context: context, config: geminiConfig)
        return TranscriptionResult(
            rawTranscript: raw, cleanedTranscript: cleaned,
            modelID: "\(config.transcribeModel)+\(geminiConfig.cleanupModel)"
        )
    }

    /// The one place a Meta request is sent. A 400 with keywords attached is
    /// retried once without them: one odd Dictionary entry must never break a
    /// dictation. (A bad key is 401 on this API, so this cannot mask one.)
    private func send(wav: Data, keywords: [String], deadline: TimeInterval) async throws -> String {
        do {
            return try await client.transcribe(wav: wav, config: config, keywords: keywords, deadline: deadline)
        } catch TranscriptionError.badRequest(let message) where !keywords.isEmpty {
            Log.transcription.error("Meta rejected the request with keywords (\(message, privacy: .private)) — retrying without them")
            return try await client.transcribe(wav: wav, config: config, keywords: [], deadline: deadline)
        }
    }

    private func sendWithRetry(wav: Data, keywords: [String], deadline: TimeInterval) async throws -> String {
        do {
            return try await send(wav: wav, keywords: keywords, deadline: deadline)
        } catch let error as TranscriptionError {
            switch error {
            case .network, .timeout:
                // One silent retry for transient classes (audio is safe on disk).
                Log.transcription.info("Meta transcribe retrying after \(String(describing: error), privacy: .public)")
                try await Task.sleep(nanoseconds: 500_000_000)
                return try await send(wav: wav, keywords: keywords, deadline: deadline)
            default:
                throw error
            }
        }
    }
}

/// What the app hands the coordinator, the retry queue and crash recovery:
/// the service is chosen per dictation, so a queued recording retries on
/// whichever service the user has picked by then.
public struct RoutingTranscriptionService: TranscriptionServicing {
    private let gemini: any TranscriptionServicing
    private let meta: any TranscriptionServicing
    private let settings: SettingsStore

    public init(gemini: any TranscriptionServicing, meta: any TranscriptionServicing, settings: SettingsStore = SettingsStore()) {
        self.gemini = gemini
        self.meta = meta
        self.settings = settings
    }

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        switch settings.transcriptionProvider {
        case .gemini:
            return try await gemini.transcribe(audioURL: audioURL, durationSeconds: durationSeconds, context: context)
        case .meta:
            return try await meta.transcribe(audioURL: audioURL, durationSeconds: durationSeconds, context: context)
        }
    }
}
