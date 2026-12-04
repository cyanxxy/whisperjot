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

/// ElevenLabs Scribe v3: `POST https://api.elevenlabs.io/v1/speech-to-text`,
/// from the API reference as of 2026-12-04 (`scribe_v3` superseded `scribe_v2`
/// on 2026-11-10 with the same request fields; the 401 body was confirmed
/// against the live API with a fake key).
public enum ElevenLabs {
    public static let host = URL(string: "https://api.elevenlabs.io")!
    public static let defaultModel = "scribe_v3"
    /// The default, or the model pinned in Settings → Advanced; read per request.
    public static var model: String { SettingsStore().modelOverride(for: .elevenLabs) ?? defaultModel }
    /// Past 100 keyterms a request bills at least 20 seconds, which for a
    /// three-second dictation is a sevenfold price. The documented hard caps
    /// are 1,000 terms, at most 50 characters, at most five words.
    static let maxKeyterms = 100
    static let maxKeytermLength = 50
    static let forbidden = CharacterSet(charactersIn: "<>{}[]\\")

    static func keyterms(_ keywords: [String]) -> [String] {
        // "At most 50 characters" is inclusive, so a 50-character keyterm is
        // legal — `< 50` dropped it. GrokEngine already used `<= 50` for the
        // same documented rule.
        Array(keywords.filter {
            $0.count <= maxKeytermLength && $0.split(separator: " ").count <= 5
                && $0.rangeOfCharacter(from: forbidden) == nil
        }.prefix(maxKeyterms))
    }

    /// Form fields before the file. Audio-event tags ("(laughter)") and
    /// timestamps are switched off: a dictation is the words alone.
    /// `no_verbatim` — no fillers, no false starts — follows Smart
    /// transcription. `language_code` is omitted for automatic detection.
    static func formFields(keywords: [String], clean: Bool) -> [(name: String, value: String)] {
        [
            ("model_id", model),
            ("tag_audio_events", "false"),
            ("timestamps_granularity", "none"),
            ("no_verbatim", clean ? "true" : "false"),
        ] + keyterms(keywords).map { ("keyterms", $0) }
    }

    static func httpError(status: Int, data: Data) -> TranscriptionError {
        let message = Multipart.errorMessage(from: data) ?? validationMessage(from: data)
        switch status {
        case 401:
            return .auth
        case 400, 413, 415, 422:
            return .badRequest(message ?? "http_\(status)")
        case 402:
            // insufficient_credits: does not clear by waiting a minute.
            return .rateLimitedDaily
        case 403:
            // A key that lacks the speech-to-text permission.
            return .auth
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

    /// FastAPI's validation shape: `{"detail": [{"msg": …}]}`.
    static func validationMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let details = root["detail"] as? [[String: Any]] else { return nil }
        return details.compactMap { $0["msg"] as? String }.first
    }

    static func extractText(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw TranscriptionError.network("unparseable transcribe response")
        }
        return text
    }
}

public struct ElevenLabsEngine: TranscriptionEngine {
    private let http: EngineHTTP
    private let clean: @Sendable () -> Bool

    public init(apiKey: @escaping @Sendable () -> String?, clean: @escaping @Sendable () -> Bool) {
        self.http = EngineHTTP(auth: { apiKey().map { ["xi-api-key": $0] } ?? [:] })
        self.clean = clean
    }

    public var modelID: String { ElevenLabs.model }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let flac = try AudioUpload.flac(from: cafURL)
        var form = Multipart()
        for field in ElevenLabs.formFields(keywords: keywords, clean: clean()) { form.field(field.name, field.value) }
        form.file("file", filename: "audio.flac", contentType: "audio/flac", data: flac)
        let data = try await http.post(
            ElevenLabs.host.appendingPathComponent("v1/speech-to-text"), multipart: form, deadline: deadline,
            label: modelID, error: ElevenLabs.httpError
        )
        return try ElevenLabs.extractText(from: data)
    }

    /// `GET /v1/user`: 401 for a bad key (measured). A key restricted to
    /// speech-to-text may be refused this read with 403 while being exactly
    /// right for dictation, so 403 is accepted.
    public func validateKey() async -> GeminiClient.KeyCheck {
        guard let (data, status) = await http.get(ElevenLabs.host.appendingPathComponent("v1/user")) else {
            return .unreachable
        }
        switch status {
        case 200, 403: return .valid
        case 408, 429, 500...599: return .unreachable
        default: return .rejected(Multipart.errorMessage(from: data))
        }
    }
}
