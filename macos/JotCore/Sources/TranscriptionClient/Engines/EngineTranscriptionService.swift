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
/// the Dictionary failing open — lives once, in
/// `EngineTranscriptionService`.
public protocol TranscriptionEngine: Sendable {
    /// Bind a mutable selection once for decoding, retries and History.
    func forRequest() -> Self
    func forRequest(context: DictationContext) -> Self

    /// A cold on-device model can need time to compile before inference.
    func requestDeadline(audioDuration: TimeInterval) async -> TimeInterval

    /// A protocol-aware retry plan must not be repeated by the generic service.
    var handlesRequestRetries: Bool { get }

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
    func forRequest() -> Self { self }
    func forRequest(context: DictationContext) -> Self { forRequest() }
    func requestDeadline(audioDuration: TimeInterval) async -> TimeInterval {
        TimeoutPolicy.overallDeadline(audioDuration: audioDuration)
    }
    var handlesRequestRetries: Bool { false }
    var answersTheSameTwice: Bool { false }

    func transcript(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript {
        EngineTranscript(text: try await transcribe(cafURL: cafURL, keywords: keywords, deadline: deadline))
    }
}

extension OpenRouterEngine {
    public func forRequest(context: DictationContext) -> Self {
        guard let model = context.openRouterModel else { return forRequest() }
        return forRequest(model: model, credentialVersion: context.credentialVersion)
    }
    public var handlesRequestRetries: Bool { true }
}

extension TinyASREngine {
    public func forRequest(context: DictationContext) -> Self {
        guard context.provider == .tinyASR else { return self }
        var bound = Self(selection: context.tinyASRSelection)
        bound.context = context
        return bound
    }
    public var handlesRequestRetries: Bool { true }
}

extension GGUFEngine {
    public func forRequest(context: DictationContext) -> Self {
        var bound = forRequest()
        bound.context = context
        return bound
    }
    /// One run per request. After a run that never answered, a second would
    /// only queue behind it. A failed GPU already falls back to the CPU inside
    /// the first.
    public var handlesRequestRetries: Bool { true }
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

    func result(modelID: String) -> TranscriptionResult {
        TranscriptionResult(
            rawTranscript: text,
            cleanedTranscript: ReplacementEngine.apply(DictionaryStore().replacementRules(), to: text),
            modelID: modelID,
            isPartial: isPartial
        )
    }
}

/// The batch pipeline for every service other than Gemini.
public struct EngineTranscriptionService: TranscriptionServicing {
    private let engine: any TranscriptionEngine
    private let settings: SettingsStore

    public init(engine: any TranscriptionEngine, settings: SettingsStore = SettingsStore()) {
        self.engine = engine
        self.settings = settings
    }

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let engine = self.engine.forRequest(context: context)
        let keywords = DictionaryStore().sanitizedVocabulary(adding: context.screenTerms)
        let deadline = await engine.requestDeadline(audioDuration: durationSeconds)

        let heard = try await GeminiTranscriptionService.transcriptWithSecondChance(
            durationSeconds: durationSeconds,
            primary: {
                if engine.handlesRequestRetries {
                    return try await engine.transcript(cafURL: audioURL, keywords: keywords, deadline: deadline)
                }
                return try await EngineHTTP.withTransientRetry(label: engine.modelID, retryLocalModel: true) {
                    try await send(engine, audioURL, keywords: keywords, deadline: deadline)
                }
            },
            // The re-send exists for a cloud model's nondeterminism. A local
            // one would only make the user wait twice for "no speech".
            resend: engine.answersTheSameTwice
                ? nil
                : { try await send(engine, audioURL, keywords: keywords, deadline: deadline) },
            isPlausible: context.accepts(from: settings)
        )

        return heard.result(modelID: engine.modelID)
    }

    /// The one place an engine request is sent. A 400 with keywords attached
    /// is retried once without them: one odd Dictionary entry must never break
    /// a dictation. (Every engine maps a bad key to `.auth`, so this cannot
    /// mask one.)
    private func send(
        _ engine: any TranscriptionEngine, _ audioURL: URL, keywords: [String], deadline: TimeInterval
    ) async throws -> EngineTranscript {
        do {
            return try await engine.transcript(cafURL: audioURL, keywords: keywords, deadline: deadline)
        } catch TranscriptionError.badRequest(let message) where !engine.handlesRequestRetries && !keywords.isEmpty && !AudioLimits.isLimitMessage(message) {
            Log.transcription.error("\(engine.modelID, privacy: .public) rejected the request with keywords (\(message, privacy: .private)) — retrying without them")
            return try await engine.transcript(cafURL: audioURL, keywords: [], deadline: deadline)
        }
    }
}

/// Shared execution wrapper for on-device engines (`ParakeetEngine`,
/// `AppleSpeechEngine`, `GGUFEngine`): enforces the caller's deadline, strips
/// subtitle/model artifacts, and maps timeouts/failures consistently.
enum LocalEngine {
    static func run(
        errorPrefix: String,
        artifactLabel: String,
        deadline: TimeInterval,
        work: @escaping @Sendable () async throws -> EngineTranscript
    ) async throws -> EngineTranscript {
        do {
            let raw = try await TimeoutPolicy.withDeadline(seconds: deadline, work)
            let text = LocalTranscriptHygiene.strip(raw.text)
            if text.isEmpty, !raw.text.isEmpty {
                Log.transcription.info("\(artifactLabel, privacy: .public) produced only a model artifact — reading it as silence")
                throw TranscriptionError.emptyTranscript
            }
            return EngineTranscript(text: text, isPartial: raw.isPartial)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TranscriptionError {
            throw error
        } catch is TimeoutPolicy.DeadlineExceeded {
            throw TranscriptionError.localModel("\(errorPrefix): no answer within the deadline")
        } catch {
            throw TranscriptionError.localModel("\(errorPrefix): \(error.localizedDescription)")
        }
    }
}

/// What the app hands the coordinator, the retry queue and crash recovery:
/// the service is chosen per dictation. A queued recording is only handed over
/// while the service it was made for is chosen, or when the user presses Retry
/// (`SessionMeta.mayGo`).
public struct RoutingTranscriptionService: TranscriptionServicing {
    private let gemini: any TranscriptionServicing
    private let others: [SettingsStore.TranscriptionProvider: any TranscriptionServicing]

    public init(
        gemini: any TranscriptionServicing,
        others: [SettingsStore.TranscriptionProvider: any TranscriptionServicing]
    ) {
        self.gemini = gemini
        self.others = others
    }

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        guard let provider = context.provider,
              let service = provider == .gemini ? gemini : others[provider] else {
            throw TranscriptionError.modelUnavailable(model: context.provider?.rawValue ?? "", detail: "Service unavailable")
        }
        return try await service.transcribe(audioURL: audioURL, durationSeconds: durationSeconds, context: context)
    }
}
