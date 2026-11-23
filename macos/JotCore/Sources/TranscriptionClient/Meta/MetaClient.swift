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
public actor MetaClient {
    private let session: URLSession
    private let apiKey: @Sendable () -> String?

    public init(apiKey: @escaping @Sendable () -> String?) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false // fail fast into the retry/queue path
        config.timeoutIntervalForResource = 600
        self.session = URLSession(configuration: config)
        self.apiKey = apiKey
    }

    deinit {
        session.invalidateAndCancel()
    }

    // MARK: - Calls

    public func transcribe(
        wav: Data, config: MetaConfig, keywords: [String], deadline: TimeInterval
    ) async throws -> String {
        // Meta's limits are 10 minutes and 32 MB, and 10 minutes is exactly
        // F20's recording cap — the trailing-speech capture can tip a capped
        // recording just past it. Checked before the upload: the whole WAV
        // used to go out, be refused, and then (because the Dictionary fails
        // open on a 400) go out a second time keyword-free before failing.
        try AudioLimits.checkDuration(AudioLimits.pcm16Duration(bytes: wav.count), provider: .meta)
        try AudioLimits.checkUpload(audioBytes: wav.count, provider: .meta)

        let boundary = "jot-\(UUID().uuidString)"
        var request = URLRequest(url: config.endpoint.appendingPathComponent("v1/asr/transcribe"))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // Selects the buffered JSON body over the SSE stream and plain text.
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = deadline
        applyAuth(&request)
        request.httpBody = try Self.multipartBody(
            settings: Self.requestSettings(model: config.transcribeModel, keywords: keywords),
            wav: wav, boundary: boundary
        )

        let data: Data
        let response: URLResponse
        do {
            // URLRequest.timeoutInterval is an IDLE timer; the true overall
            // deadline is enforced the same way GeminiClient does it.
            (data, response) = try await GeminiClient.withDeadline(seconds: deadline) { [session, request] in
                try await session.data(for: request)
            }
        } catch is GeminiClient.DeadlineExceeded {
            throw TranscriptionError.timeout
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                throw TranscriptionError.offline
            case .timedOut:
                throw TranscriptionError.timeout
            default:
                throw TranscriptionError.network(error.code.rawValue.description)
            }
        }

        guard let http = response as? HTTPURLResponse else {
            throw TranscriptionError.network("non-http")
        }
        guard http.statusCode == 200 else {
            let error = Self.httpError(status: http.statusCode, data: data, model: config.transcribeModel)
            Log.transcription.error("MetaClient: \(http.statusCode) on v1/asr/transcribe → \(String(describing: error), privacy: .private)")
            throw error
        }
        return try Self.extractTranscript(from: data)
    }

    /// Key check for Settings: the model resource, which needs the key but
    /// costs nothing. Same three answers as GeminiClient, for the same reason —
    /// a check we could not perform must never read as a rejected key.
    public func validateKey(config: MetaConfig) async -> GeminiClient.KeyCheck {
        var request = URLRequest(url: config.endpoint.appendingPathComponent("v1/models/\(config.transcribeModel)"))
        request.timeoutInterval = 10
        applyAuth(&request)
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return .unreachable
        }
        switch http.statusCode {
        case 200:
            return .valid
        case 408, 429, 500...599:
            return .unreachable
        case 404:
            return .rejected("This key can't use \(config.transcribeModel)" + (Self.errorMessage(from: data).map { " — \($0)" } ?? ""))
        default:
            return .rejected(Self.errorMessage(from: data))
        }
    }

    private func applyAuth(_ request: inout URLRequest) {
        if let key = apiKey() {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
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

    static func multipartBody(settings: [String: Any], wav: Data, boundary: String) throws -> Data {
        var body = Data()
        func line(_ text: String) { body.append(Data((text + "\r\n").utf8)) }
        line("--\(boundary)")
        line("Content-Disposition: form-data; name=\"request\"")
        line("Content-Type: application/json")
        line("")
        body.append(try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys]))
        line("")
        line("--\(boundary)")
        line("Content-Disposition: form-data; name=\"audio\"; filename=\"audio.wav\"")
        line("Content-Type: audio/wav")
        line("")
        body.append(wav)
        line("")
        line("--\(boundary)--")
        return body
    }

    // MARK: - Response parsing (pure, tested)

    /// `TranscribeResponse`: {sessionId, transcript, audioDurationMs, turns}.
    /// `transcript` is required by the schema; an empty one is a real answer
    /// (silence) and goes to the empty-transcript path, not an error.
    static func extractTranscript(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let transcript = json["transcript"] as? String else {
            throw TranscriptionError.network("unparseable transcribe response")
        }
        return transcript
    }

    /// Non-200 → the error the rest of the app branches on, on Meta's
    /// documented statuses: 400 bad audio, 402 billing, 406, 413 too large,
    /// 429 concurrency or hourly session limit, 500 transcription or budget
    /// failure (speech-to-text and error-handling guides as of 2026-10-21).
    static func httpError(status: Int, data: Data, model: String) -> TranscriptionError {
        let message = errorMessage(from: data)
        switch status {
        case 401, 403:
            return .auth
        case 402:
            // Insufficient balance or no billing set up: does not clear by waiting.
            return .rateLimitedDaily
        case 400 where message.map(isKeyProblem) ?? false:
            return .auth
        case 400, 406, 413:
            // Permanent for this audio: retrying the same bytes cannot help.
            return .badRequest(message ?? "http_\(status)")
        case 404:
            return .modelUnavailable(model: model, detail: message)
        case 429:
            // Meta's 429s are concurrency and per-hour session caps, both of
            // which clear on their own. Retryable, never a daily wall.
            return .rateLimitedTransient
        case 500...599:
            return .network("http_\(status)")
        default:
            return .network(message ?? "http_\(status)")
        }
    }

    static func isKeyProblem(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("api key") || lowered.contains("access token") || lowered.contains("authorization")
    }

    /// Error bodies carry a client-safe message with a `type`, plus `code` and
    /// `param` when there are any. Accepts the message at the top level or
    /// under `error`, since the reference shows the fields but not the nesting.
    static func errorMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = root["error"] as? [String: Any], let message = error["message"] as? String {
            return message
        }
        return root["message"] as? String ?? root["error"] as? String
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

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let wav = try WAVEncoder.encode(cafURL: cafURL)
        return try await client.transcribe(wav: wav, config: config(), keywords: keywords, deadline: deadline)
    }
}
