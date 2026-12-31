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

/// Where Muse Voice Transcribe lives. Not overridable: unlike Gemini's preview
/// names, there is one model and one host, and the host receives the key.
public struct MetaConfig: Sendable, Equatable {
    public var endpoint: URL
    public var transcribeModel: String

    public static let defaultModel = "muse-voice-transcribe-1.0"

    public init(
        endpoint: URL = URL(string: "https://api.meta.ai")!,
        transcribeModel: String = SettingsStore().modelOverride(for: .meta) ?? MetaConfig.defaultModel
    ) {
        self.endpoint = endpoint
        self.transcribeModel = transcribeModel
    }
}

/// Meta Model API client for Muse Voice Transcribe's file endpoint,
/// `POST /v1/asr/transcribe` (documented 2026-09; not yet probed live).
///
/// The request is multipart: a `request` part carrying the settings as JSON and
/// an `audio` part carrying a WAV. Buffered JSON comes back with the whole
/// transcript. `PUSH_TO_TALK` is the mode that matches a dictation: one turn,
/// delimited by the end of the audio, so the server never splits a pause.
public final class MetaClient: Sendable {
    private let http: EngineHTTP

    public init(apiKey: @escaping @Sendable () -> String?, protocolClasses: [AnyClass]? = nil) {
        self.http = EngineHTTP(.bearer, apiKey: apiKey, protocolClasses: protocolClasses)
    }

    // MARK: - Calls

    public func transcribe(
        wav: Data, config: MetaConfig, keywords: [String], deadline: TimeInterval
    ) async throws -> String {
        // Meta's limits are 10 minutes and 32 MB; check before upload so a
        // capped clip isn't uploaded twice (keyword-retry) before failing.
        try AudioLimits.checkDuration(AudioLimits.pcm16Duration(wav: wav), provider: .meta)
        try AudioLimits.checkUpload(audioBytes: wav.count, provider: .meta)

        let form = try Self.multipart(
            settings: Self.requestSettings(model: config.transcribeModel, keywords: keywords),
            wav: wav
        )
        let data = try await http.post(
            config.endpoint.appendingPathComponent("v1/asr/transcribe"),
            multipart: form, deadline: deadline, label: config.transcribeModel,
            error: { Self.httpError(status: $0, data: $1, model: config.transcribeModel) }
        )
        return try Self.extractTranscript(from: data)
    }

    /// Key check for Settings: the model resource, which needs the key but
    /// costs nothing.
    public func validateKey(config: MetaConfig) async -> GeminiClient.KeyCheck {
        await http.validateKey(
            config.endpoint.appendingPathComponent("v1/models/\(config.transcribeModel)"),
            on404: "This key can't use \(config.transcribeModel)"
        )
    }

    // MARK: - Request construction (pure, tested)

    /// The `request` part. Fields Meta defaults sensibly are left out:
    /// `languageBias` omitted is automatic detection with code-switching —
    /// the same choice Jot makes on Gemini.
    static func requestSettings(model: String, keywords: [String]) -> [String: Any] {
        var settings: [String: Any] = [
            "model": model,
            "audioEncoding": "WAV",
            "mode": "PUSH_TO_TALK",
        ]
        if !keywords.isEmpty { settings["keywords"] = keywords }
        return settings
    }

    private static func multipart(settings: [String: Any], wav: Data, boundary: String = "jot-\(UUID().uuidString)") throws -> Multipart {
        let json = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        var form = Multipart(boundary: boundary)
        form.field("request", String(decoding: json, as: UTF8.self), contentType: "application/json")
        form.file("audio", filename: "audio.wav", contentType: "audio/wav", data: wav)
        return form
    }

    static func multipartBody(settings: [String: Any], wav: Data, boundary: String) throws -> Data {
        try multipart(settings: settings, wav: wav, boundary: boundary).finished()
    }

    // MARK: - Response parsing (pure, tested)

    /// `TranscribeResponse`: {sessionId, transcript, audioDurationMs, turns}.
    /// `transcript` is required by the schema; an empty one is a real answer
    /// (silence) and goes to the empty-transcript path, not an error.
    static func extractTranscript(from data: Data) throws -> String {
        try EngineHTTP.extractString(from: data, key: "transcript")
    }

    /// Non-200 → the error the rest of the app branches on, on Meta's
    /// documented statuses (speech-to-text and error-handling guides as of 2026-10-21).
    static func httpError(status: Int, data: Data, model: String) -> TranscriptionError {
        let message = errorMessage(from: data)
        switch status {
        case 402: return .rateLimitedDaily
        case 400 where message.map(isKeyProblem) ?? false: return .auth
        case 406: return .badRequest(message ?? "http_406")
        default: return EngineHTTP.standardError(status: status, message: message, model: model)
        }
    }

    static func isKeyProblem(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("api key") || lowered.contains("access token") || lowered.contains("authorization")
    }

    static func errorMessage(from data: Data) -> String? {
        Multipart.errorMessage(from: data)
    }
}

/// Muse Voice Transcribe as an engine: the capture CAF re-wrapped as WAV.
public struct MetaEngine: TranscriptionEngine {
    private let client: MetaClient
    /// Read per request, so a model pinned in Advanced applies at once.
    private let config: @Sendable () -> MetaConfig

    public init(client: MetaClient, config: @autoclosure @escaping @Sendable () -> MetaConfig = MetaConfig()) {
        self.client = client
        self.config = config
    }

    public var modelID: String { config().transcribeModel }

    public func forRequest(context: DictationContext) -> Self {
        let current = config()
        let selected = MetaConfig(endpoint: current.endpoint, transcribeModel: context.batchModel ?? current.transcribeModel)
        return Self(client: client, config: selected)
    }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let wav = try WAVEncoder.encode(cafURL: cafURL)
        return try await client.transcribe(wav: wav, config: config(), keywords: keywords, deadline: deadline)
    }
}
