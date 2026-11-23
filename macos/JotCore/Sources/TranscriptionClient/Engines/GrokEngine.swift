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
    /// drops "uh"/"um". `language` is omitted for automatic detection, as on
    /// every other path.
    static func formFields(keywords: [String], clean: Bool) -> [(name: String, value: String)] {
        [("model", model), ("filler_words", clean ? "false" : "true")] + keyterms(keywords).map { ("keyterm", $0) }
    }

    /// Non-200 → the failure matrix. An INVALID key is 400 on this API (with
    /// "Incorrect API key" in `error`), not 401 — measured — so a 400 is read
    /// before it is called a bad request.
    static func httpError(status: Int, data: Data) -> TranscriptionError {
        let message = Multipart.errorMessage(from: data)
        switch status {
        case 401, 403:
            return .auth
        case 400 where message.map(isKeyProblem) ?? false:
            return .auth
        case 400, 413, 415, 422:
            return .badRequest(message ?? "http_\(status)")
        case 404:
            return .modelUnavailable(model: model, detail: message)
        case 429:
            return .rateLimitedTransient
        case 500...599:
            return .network("http_\(status)")
        default:
            return .network(message ?? "http_\(status)")
        }
    }

    static func isKeyProblem(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("api key") || lowered.contains("credentials")
    }

    static func extractText(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw TranscriptionError.network("unparseable transcribe response")
        }
        return text
    }
}

/// Grok Voice Transcribe for a recording: the FLAC, as is.
public struct GrokEngine: TranscriptionEngine {
    private let http: EngineHTTP
    private let clean: @Sendable () -> Bool

    public init(apiKey: @escaping @Sendable () -> String?, clean: @escaping @Sendable () -> Bool) {
        self.http = EngineHTTP(auth: { apiKey().map { ["Authorization": "Bearer \($0)"] } ?? [:] })
        self.clean = clean
    }

    public var modelID: String { Grok.model }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let flac = try AudioUpload.flac(from: cafURL)
        var form = Multipart()
        for field in Grok.formFields(keywords: keywords, clean: clean()) { form.field(field.name, field.value) }
        form.file("file", filename: "audio.flac", contentType: "audio/flac", data: flac)
        let data = try await http.post(
            Grok.host.appendingPathComponent("v1/stt"), multipart: form, deadline: deadline,
            label: modelID, error: Grok.httpError
        )
        return try Grok.extractText(from: data)
    }

    /// `GET /v1/api-key`: 200 with the key's state, 400 for an invalid key,
    /// 401 for none. A key that is blocked or disabled answers 200 — and is
    /// still no good, so its flags are read.
    public func validateKey() async -> GeminiClient.KeyCheck {
        guard let (data, status) = await http.get(Grok.host.appendingPathComponent("v1/api-key")) else {
            return .unreachable
        }
        switch status {
        case 200:
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            for flag in ["api_key_blocked", "api_key_disabled", "team_blocked"] where json[flag] as? Bool == true {
                return .rejected("This key is \(flag.replacingOccurrences(of: "_", with: " "))")
            }
            return .valid
        case 408, 429, 500...599:
            return .unreachable
        default:
            return .rejected(Multipart.errorMessage(from: data))
        }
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

    public static func url(keywords: [String], clean: Bool) -> URL {
        var components = URLComponents(string: "wss://api.x.ai/v1/stt")!
        components.queryItems = [
            URLQueryItem(name: "model", value: Grok.model),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "encoding", value: "pcm"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "filler_words", value: clean ? "false" : "true"),
        ] + Grok.keyterms(keywords).map { URLQueryItem(name: "keyterm", value: $0) }
        return components.url!
    }

    public func openingFrames() -> [LiveFrame] { [] }
    public var waitsForSetupAck: Bool { true }
    public func turnStartFrames() -> [LiveFrame] { [] }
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
