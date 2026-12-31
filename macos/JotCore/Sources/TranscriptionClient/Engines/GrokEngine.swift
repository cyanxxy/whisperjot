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

/// xAI's Grok Voice Transcribe 2.0: `POST https://api.x.ai/v1/stt` for a
/// recording, `wss://api.x.ai/v1/stt` for live. From the reference as of
/// 2026-10-18; error bodies were confirmed against the live API with a fake key.
public enum Grok {
    public static let host = URL(string: "https://api.x.ai")!
    public static let defaultModel = "grok-voice-transcribe-2.0"
    /// The default, or the model pinned in Settings → Advanced; read per request.
    public static var model: String { SettingsStore().modelOverride(for: .xai) ?? defaultModel }
    /// The documented keyterm caps: 100 terms of up to 50 characters.
    static let maxKeyterms = 100
    static let maxKeytermLength = 50

    static func keyterms(_ keywords: [String]) -> [String] {
        Array(keywords.filter { $0.count <= maxKeytermLength }.prefix(maxKeyterms))
    }

    /// Batch form fields, in order. `file` must be LAST — "fields sent after
    /// `file` may be ignored" — so it is appended by the caller after these.
    /// `filler_words` follows Smart transcription: off (the API's default)
    /// drops "uh"/"um". `language` is added from Settings when there is one
    /// language (`SpokenLanguages.hintFields`).
    static func formFields(keywords: [String], clean: Bool, model: String = Grok.model) -> [(name: String, value: String)] {
        [("model", model), ("filler_words", clean ? "false" : "true")] + keyterms(keywords).map { ("keyterm", $0) }
    }

    /// Non-200 → the failure matrix. An INVALID key is 400 on this API (with
    /// "Incorrect API key" in `error`), not 401 — measured — so a 400 is read
    /// before it is called a bad request.
    static func httpError(status: Int, data: Data) -> TranscriptionError {
        let message = Multipart.errorMessage(from: data)
        if status == 400, message.map(isKeyProblem) ?? false { return .auth }
        return EngineHTTP.standardError(status: status, message: message, model: model)
    }

    static func isKeyProblem(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("api key") || lowered.contains("credentials")
    }

    static func extractText(from data: Data) throws -> String {
        try EngineHTTP.extractString(from: data)
    }
}

/// Grok Voice Transcribe for a recording: the FLAC, as is.
public struct GrokEngine: TranscriptionEngine {
    private let http: EngineHTTP
    private let clean: @Sendable () -> Bool

    public init(apiKey: @escaping @Sendable () -> String?, clean: @escaping @Sendable () -> Bool,
                protocolClasses: [AnyClass]? = nil) {
        self.http = EngineHTTP(.bearer, apiKey: apiKey, protocolClasses: protocolClasses)
        self.clean = clean
    }

    private var selectedModel: String?
    public var modelID: String { selectedModel ?? Grok.model }

    public func forRequest(context: DictationContext) -> Self {
        var request = self
        request.selectedModel = context.batchModel ?? modelID
        return request
    }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let flac = try AudioUpload.flac(from: cafURL)
        let hints = SettingsStore().spokenLanguages.hintFields(for: .xai)
        let data = try await SpokenLanguages.sending(hints, none: []) { hints in
            let form = Multipart(
                fields: Grok.formFields(keywords: keywords, clean: clean(), model: modelID) + hints,
                filename: "audio.flac", contentType: "audio/flac", data: flac
            )
            return try await http.post(
                Grok.host.appendingPathComponent("v1/stt"), multipart: form, deadline: deadline,
                label: modelID, error: Grok.httpError
            )
        }
        return try Grok.extractText(from: data)
    }

    /// `GET /v1/api-key`: 200 with the key's state, 400 for an invalid key,
    /// 401 for none. A blocked or disabled key answers 200, so inspect its flags.
    public func validateKey() async -> GeminiClient.KeyCheck {
        await http.validateKey(Grok.host.appendingPathComponent("v1/api-key"), on200: { data in
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            for flag in ["api_key_blocked", "api_key_disabled", "team_blocked"] where json[flag] as? Bool == true {
                return .rejected("This key is \(flag.replacingOccurrences(of: "_", with: " "))")
            }
            return .valid
        })
    }
}

/// Grok's streaming STT. Configuration rides in the URL (there is no setup
/// message); `transcript.created` is the go-ahead, audio is raw binary PCM16
/// at 16 kHz, and `audio.done` makes the server flush and send
/// `transcript.done` before it closes.
///
/// Only `transcript.done` is taken as the final text. The per-chunk finals in
/// `transcript.partial` are shown in the pill but never joined: if `done`
/// carried the whole transcript as well, joining both would double the words,
/// and if it carried nothing the session ends empty — which falls back to the
/// upload, the one outcome that is always safe.
public struct GrokLiveDialect: LiveDialect {
    public init() {}

    public static func url(keywords: [String], clean: Bool, model: String = Grok.model) -> URL {
        var components = URLComponents(string: "wss://api.x.ai/v1/stt")!
        components.queryItems = [
            URLQueryItem(name: "model", value: model),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "encoding", value: "pcm"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "filler_words", value: clean ? "false" : "true"),
        ] + Grok.keyterms(keywords).map { URLQueryItem(name: "keyterm", value: $0) }
        return components.url!
    }

    public func audioFrame(_ pcm: Data) -> LiveFrame { .binary(pcm) }
    public func turnEndFrames() -> [LiveFrame] { [.json(["type": "audio.done"])] }

    public func decode(_ data: Data) -> [LiveEvent] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = json["type"] as? String else { return [] }
        switch type {
        case "transcript.created":
            return [.setupComplete]
        case "transcript.partial":
            guard let text = json["text"] as? String, !text.isEmpty else { return [] }
            return [.partial(text)]
        case "transcript.done":
            let text = (json["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (text.isEmpty ? [] : [.final(text)]) + [.turnComplete]
        case "error":
            return [.failed(json["message"] as? String ?? "grok live error")]
        default:
            return []
        }
    }
}
