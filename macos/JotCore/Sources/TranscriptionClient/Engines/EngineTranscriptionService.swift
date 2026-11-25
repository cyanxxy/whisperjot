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

/// One speech-to-text model behind one request: everything that differs
/// between services. What does not differ — retries, the empty-answer re-send,
/// the Dictionary failing open, the tone pass — lives once, in
/// `EngineTranscriptionService`.
public protocol TranscriptionEngine: Sendable {
    /// Recorded in History as the model that produced the text.
    var modelID: String { get }

    /// Transcribes the capture CAF (16 kHz mono Int16), word for word.
    /// Throws `TranscriptionError` for anything the failure matrix knows.
    /// Each engine encodes the audio into the format its API takes; a
    /// retry re-encodes from the CAF, which costs milliseconds.
    func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String

    /// The same, saying whether the model reached the end of the audio. The
    /// service asks this one; an engine whose API always answers for the whole
    /// recording only writes `transcribe`.
    func transcript(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript

    /// Whether the same audio always comes back as the same text: true for a
    /// model run on this Mac. Asking such a model again about an empty answer
    /// is a second full inference to hear the same nothing.
    var answersTheSameTwice: Bool { get }
}

public extension TranscriptionEngine {
    var answersTheSameTwice: Bool { false }

    func transcript(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript {
        EngineTranscript(text: try await transcribe(cafURL: cafURL, keywords: keywords, deadline: deadline))
    }
}

/// What an engine heard.
public struct EngineTranscript: Equatable, Sendable {
    public var text: String
    /// Some of the audio was never decoded, so words may be missing.
    public var isPartial: Bool

    public init(text: String, isPartial: Bool = false) {
        self.text = text
        self.isPartial = isPartial
    }
}

/// The pipeline for every service that is not Gemini.
///
///   CAF → engine (its own encoding, keywords from the Dictionary)
///       → [optional] tone pass → validation gate
///       → ReplacementEngine → inserted text.
///
/// None of these models has Gemini's smart mode, so their text is word for
/// word. The tone pass runs only when it is switched on AND the model the
/// user chose for it can be used (`toneRoute`): choosing another service must
/// never fail a dictation over a key it does not need. Same rules as the
/// Gemini path otherwise — one silent retry on transient failures, one
/// re-send of an empty answer, the Dictionary failing open on a 400.
public struct EngineTranscriptionService: TranscriptionServicing {
    private let engine: any TranscriptionEngine
    /// Supplies the tone pass; never transcribes here.
    private let gemini: GeminiTranscriptionService
    private let onDevice: any OnDeviceRewriter
    private let settings: SettingsStore

    public init(
        engine: any TranscriptionEngine,
        gemini: GeminiTranscriptionService,
        onDevice: any OnDeviceRewriter = AppleIntelligenceRewriter(),
        settings: SettingsStore = SettingsStore()
    ) {
        self.engine = engine
        self.gemini = gemini
        self.onDevice = onDevice
        self.settings = settings
    }

    /// Which model runs the tone pass for one transcript.
    enum ToneRoute: Equatable {
        case none
        case gemini
        case onDevice
    }

    /// The model the user chose, or none. Never the other one: a transcript
    /// meant to stay on this Mac must not go to Gemini because Apple
    /// Intelligence was busy, and the reverse swaps the quality they picked.
    ///
    /// Each model is asked about only when it is the one chosen: with the
    /// pass off, or on this Mac, a dictation has no business in the Keychain.
    static func toneRoute(
        passOn: Bool,
        choice: SettingsStore.ToneModel,
        hasGeminiKey: @autoclosure () -> Bool,
        onDeviceTakesIt: @autoclosure () -> Bool
    ) -> ToneRoute {
        guard passOn else { return .none }
        switch choice {
        case .gemini: return hasGeminiKey() ? .gemini : .none
        case .onDevice: return onDeviceTakesIt() ? .onDevice : .none
        }
    }

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let keywords = DictionaryStore().sanitizedVocabulary(adding: context.screenTerms)
        let deadline = TimeoutPolicy.overallDeadline(audioDuration: durationSeconds)
        let tonePassOn = settings.formattingPolicy.cleanupPass
        let toneModel = settings.toneModel
        if tonePassOn, toneModel == .onDevice, onDevice.isAvailable {
            // The transcription ahead is the time there is to load the model.
            onDevice.prepare()
        }

        var isPartial = false
        let raw = try await GeminiTranscriptionService.transcriptWithSecondChance(
            durationSeconds: durationSeconds,
            primary: {
                let heard = try await sendWithRetry(audioURL, keywords: keywords, deadline: deadline)
                isPartial = heard.isPartial
                return heard.text
            },
            // The re-send exists for a cloud model's nondeterminism. A local
            // one would only make the user wait twice for "no speech".
            resend: engine.answersTheSameTwice
                ? nil
                : {
                    let heard = try await send(audioURL, keywords: keywords, deadline: deadline)
                    isPartial = heard.isPartial
                    return heard.text
                }
        )

        let route = Self.toneRoute(
            passOn: tonePassOn, choice: toneModel, hasGeminiKey: KeychainStore.hasAPIKey,
            onDeviceTakesIt: onDevice.isAvailable && onDevice.takes(raw)
        )
        switch route {
        case .none:
            // The Dictionary's hard guarantee holds on every path (audit L9).
            let text = ReplacementEngine.apply(DictionaryStore().replacementRules(), to: raw)
            return TranscriptionResult(rawTranscript: raw, cleanedTranscript: text, modelID: engine.modelID, isPartial: isPartial)
        case .gemini:
            let geminiConfig = settings.geminiConfig
            let cleaned = await gemini.cleanupOrFallback(raw: raw, context: context, config: geminiConfig)
            return TranscriptionResult(
                rawTranscript: raw, cleanedTranscript: cleaned,
                modelID: "\(engine.modelID)+\(geminiConfig.cleanupModel)",
                isPartial: isPartial
            )
        case .onDevice:
            let cleaned = await TonePass(settings: settings).run(raw: raw, context: context) { instructions, request in
                try await onDevice.rewrite(instructions: instructions, request: request)
            }
            return TranscriptionResult(
                rawTranscript: raw, cleanedTranscript: cleaned,
                modelID: "\(engine.modelID)+\(onDevice.modelID)",
                isPartial: isPartial
            )
        }
    }

    /// The one place an engine request is sent. A 400 with keywords attached
    /// is retried once without them: one odd Dictionary entry must never break
    /// a dictation. (Every engine maps a bad key to `.auth`, so this cannot
    /// mask one.)
    private func send(_ audioURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript {
        do {
            return try await engine.transcript(cafURL: audioURL, keywords: keywords, deadline: deadline)
        } catch TranscriptionError.badRequest(let message) where !keywords.isEmpty && !AudioLimits.isLimitMessage(message) {
            Log.transcription.error("\(engine.modelID, privacy: .public) rejected the request with keywords (\(message, privacy: .private)) — retrying without them")
            return try await engine.transcript(cafURL: audioURL, keywords: [], deadline: deadline)
        }
    }

    private func sendWithRetry(_ audioURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript {
        do {
            return try await send(audioURL, keywords: keywords, deadline: deadline)
        } catch let error as TranscriptionError {
            switch error {
            case .network, .timeout, .localModel:
                // One silent retry for transient classes (audio is safe on disk).
                Log.transcription.info("\(engine.modelID, privacy: .public) retrying after \(String(describing: error), privacy: .public)")
                try await Task.sleep(nanoseconds: 500_000_000)
                return try await send(audioURL, keywords: keywords, deadline: deadline)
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
    private let others: [SettingsStore.TranscriptionProvider: any TranscriptionServicing]
    private let settings: SettingsStore

    /// A provider missing from `others` falls back to Gemini rather than
    /// failing: the default is always there.
    public init(
        gemini: any TranscriptionServicing,
        others: [SettingsStore.TranscriptionProvider: any TranscriptionServicing],
        settings: SettingsStore = SettingsStore()
    ) {
        self.gemini = gemini
        self.others = others
        self.settings = settings
    }

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let service = others[settings.transcriptionProvider] ?? gemini
        return try await service.transcribe(audioURL: audioURL, durationSeconds: durationSeconds, context: context)
    }
}
