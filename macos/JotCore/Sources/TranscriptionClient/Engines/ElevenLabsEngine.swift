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
    /// transcription. `language_code` is added from Settings when there is one
    /// language (`SpokenLanguages.hintFields`).
    static func formFields(keywords: [String], clean: Bool, model: String = ElevenLabs.model) -> [(name: String, value: String)] {
        [
            ("model_id", model),
            ("tag_audio_events", "false"),
            ("timestamps_granularity", "none"),
            ("no_verbatim", clean ? "true" : "false"),
        ] + keyterms(keywords).map { ("keyterms", $0) }
    }

    static func httpError(status: Int, data: Data) -> TranscriptionError {
        let message = Multipart.errorMessage(from: data) ?? validationMessage(from: data)
        if status == 402 { return .rateLimitedDaily }
        return EngineHTTP.standardError(status: status, message: message, model: model)
    }

    /// FastAPI's validation shape: `{"detail": [{"msg": …}]}`.
    static func validationMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let details = root["detail"] as? [[String: Any]] else { return nil }
        return details.compactMap { $0["msg"] as? String }.first
    }

    static func extractText(from data: Data) throws -> String {
        try EngineHTTP.extractString(from: data)
    }
}

public struct ElevenLabsEngine: TranscriptionEngine {
    private let http: EngineHTTP
    private let clean: @Sendable () -> Bool

    public init(apiKey: @escaping @Sendable () -> String?, clean: @escaping @Sendable () -> Bool,
                protocolClasses: [AnyClass]? = nil) {
        self.http = EngineHTTP(.elevenLabs, apiKey: apiKey, protocolClasses: protocolClasses)
        self.clean = clean
    }

    private var selectedModel: String?
    public var modelID: String { selectedModel ?? ElevenLabs.model }

    public func forRequest(context: DictationContext) -> Self {
        var request = self
        request.selectedModel = context.batchModel ?? modelID
        return request
    }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let flac = try AudioUpload.flac(from: cafURL)
        let hints = SettingsStore().spokenLanguages.hintFields(for: .elevenLabs)
        let data = try await SpokenLanguages.sending(hints, none: []) { hints in
            let form = Multipart(
                fields: ElevenLabs.formFields(keywords: keywords, clean: clean(), model: modelID) + hints,
                filename: "audio.flac", contentType: "audio/flac", data: flac
            )
            return try await http.post(
                ElevenLabs.host.appendingPathComponent("v1/speech-to-text"), multipart: form, deadline: deadline,
                label: modelID, error: ElevenLabs.httpError
            )
        }
        return try ElevenLabs.extractText(from: data)
    }

    /// `GET /v1/user`: 401 for a bad key (measured). A key restricted to
    /// speech-to-text may be refused this read with 403 while being right for dictation.
    public func validateKey() async -> GeminiClient.KeyCheck {
        await http.validateKey(ElevenLabs.host.appendingPathComponent("v1/user"), acceptedStatuses: [200, 403])
    }
}
