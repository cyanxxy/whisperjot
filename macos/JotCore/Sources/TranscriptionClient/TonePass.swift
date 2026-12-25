// Copyright 2026 Google LLC
// Copyright 2026 Mansour Damanpak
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

/// The tone pass around whichever model does the rewriting: the prompt going
/// in, and on the way out the validation gate, the Dictionary's guarantee and
/// the raw transcript whenever there is any doubt. One copy, so a second
/// model cannot end up with a weaker gate than the first.
public struct TonePass: Sendable {
    let settings: SettingsStore

    public init(settings: SettingsStore = SettingsStore()) {
        self.settings = settings
    }

    /// Applies the user's configured tone pass (Gemini or on-device Apple
    /// Intelligence) to a finished live transcript, matching the batch paths.
    public static func applyToLive(
        _ result: TranscriptionResult,
        context: DictationContext,
        gemini: GeminiTranscriptionService,
        onDevice: any OnDeviceRewriter = AppleIntelligenceRewriter(),
        settings: SettingsStore = SettingsStore()
    ) async -> TranscriptionResult {
        await apply(
            raw: result.rawTranscript,
            existingCleaned: result.cleanedTranscript,
            isPartial: result.isPartial,
            modelID: result.modelID,
            provider: context.provider ?? settings.transcriptionProvider,
            context: context,
            gemini: gemini,
            onDevice: onDevice,
            settings: settings
        )
    }

    /// Unified tone-pass routing shared by `GeminiTranscriptionService`,
    /// `EngineTranscriptionService`, and `applyToLive`. When `existingCleaned`
    /// is nil (batch paths), `.none` applies Dictionary replacement rules; live
    /// callers pass their already-replaced transcript.
    static func apply(
        raw: String,
        existingCleaned: String? = nil,
        isPartial: Bool = false,
        modelID: String,
        provider: SettingsStore.TranscriptionProvider,
        context: DictationContext,
        gemini: GeminiTranscriptionService,
        onDevice: any OnDeviceRewriter = AppleIntelligenceRewriter(),
        settings: SettingsStore = SettingsStore()
    ) async -> TranscriptionResult {
        let passOn = settings.formattingPolicy.cleanupPass
        let route: EngineTranscriptionService.ToneRoute
        if provider == .gemini {
            route = passOn ? .gemini : .none
        } else {
            route = EngineTranscriptionService.toneRoute(
                passOn: passOn,
                choice: settings.toneModel,
                hasGeminiKey: KeychainStore.hasAPIKey,
                onDeviceTakesIt: onDevice.isAvailable && onDevice.takes(raw)
            )
        }
        switch route {
        case .none:
            let text = existingCleaned ?? ReplacementEngine.apply(DictionaryStore().replacementRules(), to: raw)
            return TranscriptionResult(rawTranscript: raw, cleanedTranscript: text, modelID: modelID, isPartial: isPartial)
        case .gemini:
            let config = settings.geminiConfig
            let cleaned = await gemini.cleanupOrFallback(raw: raw, context: context, config: config)
            return TranscriptionResult(
                rawTranscript: raw, cleanedTranscript: cleaned,
                modelID: "\(modelID)+\(config.cleanupModel)", isPartial: isPartial
            )
        case .onDevice:
            let cleaned = await TonePass(settings: settings).run(raw: raw, context: context) { instructions, request in
                try await onDevice.rewrite(instructions: instructions, request: request)
            }
            return TranscriptionResult(
                rawTranscript: raw, cleanedTranscript: cleaned,
                modelID: "\(modelID)+\(onDevice.modelID)", isPartial: isPartial
            )
        }
    }

    /// `rewrite` gets the prompt in its two halves (`PromptV1`) and returns
    /// the model's answer. Whatever it throws costs the pass, never the
    /// dictation.
    func run(
        raw: String,
        context: DictationContext,
        rewrite: (_ instructions: String, _ request: String) async throws -> String
    ) async -> String {
        let tone = PromptV1.toneCategory(forBundleID: context.targetAppBundleID)
        let dictionary = DictionaryStore()
        let instructions = PromptV1.cleanupInstructions(
            tone: tone,
            vocabulary: dictionary.sanitizedVocabulary(adding: context.screenTerms),
            spellings: dictionary.spellings()
        )
        do {
            let response = try await rewrite(instructions, PromptV1.cleanupRequest(raw: raw))
            let cleaned = ValidationGate.stripArtifacts(response)
            let verdict = ValidationGate.validate(raw: raw, cleaned: cleaned)
            guard verdict.accepted else {
                let trips = settings.recordGateTrip()
                Log.transcription.warning("cleanup gate REJECTED (\(verdict.reason ?? "?", privacy: .public), trip #\(trips) in 24h) — inserting raw")
                autoDegradeIfNeeded(trips: trips)
                return ReplacementEngine.apply(dictionary.replacementRules(), to: raw)
            }
            // The dictionary's hard guarantee: explicit wrong→right rules always win.
            return ReplacementEngine.apply(dictionary.replacementRules(), to: cleaned)
        } catch {
            // Deadline miss / network hiccup on cleanup never costs the dictation —
            // and the dictionary guarantee still holds (audit L9).
            Log.transcription.info("cleanup unavailable (\(String(describing: error), privacy: .public)) — inserting raw")
            return ReplacementEngine.apply(dictionary.replacementRules(), to: raw)
        }
    }

    /// F11 auto-degrade (audit L10): three gate trips in 24h means cleanup can't
    /// be trusted right now — switch to exact transcription until re-enabled.
    private func autoDegradeIfNeeded(trips: Int) {
        guard trips >= 3, settings.smartCleanupPassEnabled else { return }
        settings.setSmartCleanupPass(false)
        NotificationCenter.default.post(name: .gtSmartFormattingAutoDegraded, object: nil)
        Log.transcription.warning("cleanup unreliable (3 gate trips in 24h) — tone pass auto-disabled; smart transcription unaffected")
    }
}
