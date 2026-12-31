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

/// The one place a service is turned into working parts, so the app wires
/// none of them by hand and a new service is one case here.
public enum ProviderServices {
    /// The model a service uses when nothing is pinned in Advanced.
    public static func defaultModel(for provider: SettingsStore.TranscriptionProvider) -> String {
        switch provider {
        case .gemini: return GeminiConfig().transcribeModel
        case .meta: return MetaConfig.defaultModel
        case .microsoft: return Microsoft.defaultModel
        case .elevenLabs: return ElevenLabs.defaultModel
        case .openAI: return OpenAI.defaultModel
        case .xai: return Grok.defaultModel
        case .openRouter: return OpenRouter.defaultModel
        case .parakeet: return ParakeetVariant.v3.modelID
        case .appleSpeech: return AppleSpeech.modelID
        case .gguf: return SettingsStore().ggufModel?.id ?? "gguf"
        case .tinyASR: return SettingsStore().tinyASRSelection?.modelID ?? "tinyasr"
        }
    }

    /// Every non-Gemini service, each reading its key from the Keychain at the
    /// moment it sends. A configurable destination can reject a replacement
    /// that no longer belongs to the in-flight selection.
    public static func transcriptionServices()
        -> [SettingsStore.TranscriptionProvider: any TranscriptionServicing] {
        let clean: @Sendable () -> Bool = { SettingsStore().smartTranscriptionEnabled }
        func service(_ engine: any TranscriptionEngine) -> any TranscriptionServicing {
            EngineTranscriptionService(engine: engine)
        }
        return [
            .meta: service(MetaEngine(client: MetaClient(apiKey: { KeychainStore.loadAPIKey(.meta) }))),
            .microsoft: service(MicrosoftEngine(
                apiKey: { KeychainStore.loadAPIKey(.microsoft) },
                resource: { SettingsStore().microsoftResource },
                clean: clean
            )),
            .elevenLabs: service(ElevenLabsEngine(apiKey: { KeychainStore.loadAPIKey(.elevenLabs) }, clean: clean)),
            .openAI: service(OpenAIEngine(apiKey: { KeychainStore.loadAPIKey(.openAI) })),
            .xai: service(GrokEngine(apiKey: { KeychainStore.loadAPIKey(.xai) }, clean: clean)),
            .openRouter: service(OpenRouterEngine(apiKey: { KeychainStore.loadAPIKey(.openRouter) })),
            .parakeet: service(ParakeetEngine()),
            .appleSpeech: service(AppleSpeechEngine()),
            .gguf: service(GGUFEngine()),
            .tinyASR: service(TinyASREngine(selection: nil)),
        ]
    }

    /// Checks a key the user typed, before it is saved. Gemini is checked by
    /// its own pane; a local model has no key.
    public static func validate(
        _ provider: SettingsStore.TranscriptionProvider, key: String, microsoftResource: String = ""
    ) async -> GeminiClient.KeyCheck {
        switch provider {
        case .gemini:
            return await GeminiClient(apiKey: { key }).validateKey(endpoint: SettingsStore().geminiConfig.endpoint)
        case .meta:
            return await MetaClient(apiKey: { key }).validateKey(config: MetaConfig())
        case .microsoft:
            return await MicrosoftEngine(apiKey: { key }, resource: { microsoftResource }, clean: { true }).validateKey()
        case .elevenLabs:
            return await ElevenLabsEngine(apiKey: { key }, clean: { true }).validateKey()
        case .openAI:
            return await OpenAIEngine(apiKey: { key }).validateKey()
        case .xai:
            return await GrokEngine(apiKey: { key }, clean: { true }).validateKey()
        case .openRouter:
            return await OpenRouterEngine(apiKey: { key }).validateKey()
        case .parakeet, .appleSpeech, .gguf, .tinyASR:
            return .valid
        }
    }

    /// Builds a live transcriber for the provider chosen at key-down, or nil
    /// when live mode is off, paused by the circuit breaker, or unavailable.
    @MainActor
    public static func makeLiveTranscriber(
        context: DictationContext,
        screenTerms: @escaping @Sendable () async -> [String]
    ) -> LiveTranscribing? {
        let settings = SettingsStore()
        guard let provider = context.provider, settings.liveTranscriptionActive(for: provider) else { return nil }
        let stats = LiveStats(provider: provider)
        if let until = stats.pausedUntil {
            Log.transcription.info(
                "live paused for \(provider.rawValue, privacy: .public) after \(stats.consecutiveFailures) consecutive failures until \(until, privacy: .public) — falling back to batch"
            )
            return nil
        }
        let dictionary = DictionaryStore()
        if provider == .parakeet {
            return ParakeetLiveTranscriber(
                variant: context.parakeetVariant ?? settings.parakeetVariant,
                biasTerms: dictionary.sanitizedVocabulary(),
                replacementRules: { DictionaryStore().replacementRules() },
                stats: stats
            )
        }
        let useScreen = settings.useScreenContext
        let vocabulary: @Sendable () async -> [String] = {
            let extra = useScreen ? await screenTerms() : []
            return provider == .gemini ? DictionaryStore().geminiVocabulary(adding: extra)
                : DictionaryStore().sanitizedVocabulary(adding: extra)
        }
        guard let live = liveSession(for: context, vocabulary: vocabulary) else { return nil }
        return LiveTranscriber(
            session: live.session, modelID: live.modelID,
            replacementRules: { DictionaryStore().replacementRules() },
            stats: stats
        )
    }

    /// The live session for the chosen service, or nil where it has none or
    /// its key is missing. The caller has already checked that Live is on.
    public static func liveSession(
        for context: DictationContext,
        vocabulary: @escaping @Sendable () async -> [String]
    ) -> (session: LiveTranscriptionSession, modelID: String)? {
        let settings = SettingsStore()
        guard let provider = context.provider, let model = context.liveModel, context.authorizationIsCurrent else { return nil }
        let authorized: @Sendable () -> Bool = { context.authorizationIsCurrent }
        switch provider {
        case .gemini:
            // Presence from memory; key read off-main on connect to avoid key-press latency.
            guard KeychainStore.hasAPIKey, let endpoint = context.geminiConfig?.endpoint else { return nil }
            let smart = settings.smartTranscriptionEnabled
            let languages = settings.spokenLanguages.codes
            let session = LiveTranscriptionSession(build: {
                let vocab = await vocabulary()
                let transport = WebSocketTransport(endpoint: endpoint, apiKey: {
                    guard authorized(), let key = KeychainStore.loadAPIKey(), authorized() else { return "" }
                    return key
                }, isAuthorized: authorized)
                let setup = LiveSetup(model: model, smart: smart, customVocabulary: vocab, languageCodes: languages)
                return (transport, GeminiLiveDialect(setup: setup))
            })
            return (session, model)
        case .microsoft:
            guard let resource = context.microsoftResource, Microsoft.resourceNameProblem(resource) == nil,
                  KeychainStore.hasKey(.microsoft) else { return nil }
            // Microsoft Learn's `/mai/v1/realtime?intent=transcription` docs
            // (checked 2026-12-31) do not document `phrase_list` inside
            // `session.audio.input.transcription`, so vocabulary is not sent here;
            // `ReplacementEngine` still applies Dictionary rules post-transcript.
            let transport = WebSocketTransport(request: {
                var request = URLRequest(url: MicrosoftLiveDialect.url(resource: resource))
                guard let key = APIKeyText.headerValue(KeychainStore.loadAPIKey(.microsoft)) else {
                    throw TranscriptionError.auth
                }
                request.setValue(key, forHTTPHeaderField: "api-key")
                return request
            }, isAuthorized: authorized)
            return (LiveTranscriptionSession(transport: transport, dialect: MicrosoftLiveDialect(deployment: model)),
                    "\(model)-live")
        case .xai:
            guard KeychainStore.hasKey(.xai) else { return nil }
            let clean = settings.smartTranscriptionEnabled
            let session = LiveTranscriptionSession(build: {
                let terms = await vocabulary()
                let url = GrokLiveDialect.url(keywords: terms, clean: clean, model: model)
                let transport = WebSocketTransport(request: {
                    var request = URLRequest(url: url)
                    guard let key = APIKeyText.headerValue(KeychainStore.loadAPIKey(.xai)) else {
                        throw TranscriptionError.auth
                    }
                    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    return request
                }, isAuthorized: authorized)
                return (transport, GrokLiveDialect())
            })
            return (session, "\(model)-live")
        case .meta, .elevenLabs, .openAI, .openRouter, .parakeet, .appleSpeech, .gguf, .tinyASR:
            return nil
        }
    }
}
