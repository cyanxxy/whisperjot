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

/// OpenAI's GPT-Transcribe: `POST https://api.openai.com/v1/audio/transcriptions`,
/// from the speech-to-text guide and the Whisper migration cookbook as of
/// 2026-10-18.
public enum OpenAI {
    public static let host = URL(string: "https://api.openai.com")!
    public static let defaultModel = "gpt-transcribe"
    /// The default, or the model pinned in Settings → Advanced; read per request.
    public static var model: String { SettingsStore().modelOverride(for: .openAI) ?? defaultModel }

    /// Defensive cap, matching every other engine. The endpoint documents no
    /// keyword limit, but it does reject the WHOLE request over one bad
    /// keyword, and an unbounded Dictionary is one upload spent to learn that.
    static let maxKeywords = 100

    /// A keyword that is not single-line, or holds `<` or `>`, rejects the
    /// WHOLE request — so those never go out.
    static func keywords(_ keywords: [String]) -> [String] {
        Array(
            keywords
                .filter { $0.rangeOfCharacter(from: CharacterSet(charactersIn: "<>\r\n")) == nil }
                .prefix(maxKeywords)
        )
    }

    /// `json`, because it is the format this engine parses — not because it is
    /// the only one offered: the json-only restriction documented for
    /// `gpt-4o-transcribe`/`-mini` does not apply to `gpt-transcribe`, which
    /// also supports `stream=true` (api/reference .../transcriptions/create,
    /// read 2026-11-05). `temperature` is undocumented for it and left out.
    /// No `languages`: automatic detection, as on every other path.
    static func formFields(keywords: [String]) -> [(name: String, value: String)] {
        [("model", model), ("response_format", "json")] + Self.keywords(keywords).map { ("keywords[]", $0) }
    }

    /// The billing 429s do not clear by waiting; the rest do.
    static let billingCodes: Set<String> = [
        "insufficient_quota", "credit_balance_exhausted", "organization_spend_limit_exceeded",
        "project_spend_limit_exceeded", "organization_usage_limit_exceeded",
    ]

    static func errorInfo(from data: Data) -> (message: String?, type: String?, code: String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return (nil, nil, nil) }
        return (error["message"] as? String, error["type"] as? String, error["code"] as? String)
    }

    static func httpError(status: Int, data: Data) -> TranscriptionError {
        let info = errorInfo(from: data)
        switch status {
        case 401, 403:
            return .auth
        case 400, 413, 415, 422:
            return .badRequest(info.message ?? "http_\(status)")
        case 404:
            return .modelUnavailable(model: model, detail: info.message)
        case 429:
            if billingCodes.contains(info.code ?? "") || info.type == "insufficient_quota" {
                return .rateLimitedDaily
            }
            return .rateLimitedTransient
        case 500...599:
            return .network("http_\(status)")
        default:
            return .network(info.message ?? "http_\(status)")
        }
    }

    static func extractText(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw TranscriptionError.network("unparseable transcribe response")
        }
        return text
    }
}

public struct OpenAIEngine: TranscriptionEngine {
    private let http: EngineHTTP

    public init(apiKey: @escaping @Sendable () -> String?) {
        self.http = EngineHTTP(auth: { apiKey().map { ["Authorization": "Bearer \($0)"] } ?? [:] })
    }

    public var modelID: String { OpenAI.model }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        // FLAC, not WAV. The speech-to-text GUIDE omits flac from its format
        // list, which is why this sent WAV; the authoritative endpoint
        // reference lists `flac` first (api/reference .../transcriptions/create,
        // read 2026-11-05). It matters because the 25 MB cap is spent on raw
        // bytes: a 10-minute capped recording is 19 MB as WAV — inside the cap
        // but with almost nothing to spare — and roughly half that as FLAC.
        let flac = try AudioUpload.flac(from: cafURL)
        try AudioLimits.checkUpload(audioBytes: flac.count, provider: .openAI)
        var form = Multipart()
        for field in OpenAI.formFields(keywords: keywords) { form.field(field.name, field.value) }
        form.file("file", filename: "audio.flac", contentType: "audio/flac", data: flac)
        let data = try await http.post(
            OpenAI.host.appendingPathComponent("v1/audio/transcriptions"), multipart: form, deadline: deadline,
            label: modelID, error: OpenAI.httpError
        )
        return try OpenAI.extractText(from: data)
    }

    /// The model resource: 200 means the key works AND can use the model.
    public func validateKey() async -> GeminiClient.KeyCheck {
        guard let (data, status) = await http.get(OpenAI.host.appendingPathComponent("v1/models/\(OpenAI.model)")) else {
            return .unreachable
        }
        switch status {
        case 200: return .valid
        case 408, 429, 500...599: return .unreachable
        case 404: return .rejected("This key can't use \(OpenAI.model)")
        default: return .rejected(OpenAI.errorInfo(from: data).message)
        }
    }
}
