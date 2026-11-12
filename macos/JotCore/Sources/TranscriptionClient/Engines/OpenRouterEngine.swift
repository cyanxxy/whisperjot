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

/// OpenRouter's speech-to-text: `POST https://openrouter.ai/api/v1/audio/transcriptions`,
/// one key for many vendors' transcription models. From the speech-to-text
/// guide (docs/guides/overview/multimodal/stt), the create-transcription API
/// reference and the errors page, as of 2026-11-12; the 401 and 404 bodies
/// were confirmed against the live API with a fake key.
///
/// OpenRouter forwards the audio to whichever vendor serves the chosen model.
/// No routing preferences are sent: the account's own privacy settings
/// (training, retention, ZDR) are merged into every request by OpenRouter, and
/// forcing `data_collection: deny` here could leave a model with no provider
/// at all, which the user could only learn by a failed dictation.
public enum OpenRouter {
    public static let host = URL(string: "https://openrouter.ai")!
    /// Google's own model, as the Gemini path ships, and the cheapest
    /// per-second rate in the catalog on 2026-11-12.
    public static let defaultModel = "google/gemini-3.5-transcribe"
    /// The default, or the model picked in Settings → Transcription (or typed
    /// in Advanced); read per request.
    public static var model: String { SettingsStore().modelOverride(for: .openRouter) ?? defaultModel }

    /// The reference allows 1,000 keyterms of at most 100 characters; the
    /// count is capped as every other engine's is, since the vendors behind
    /// some models bill or slow down per term.
    static let maxKeyterms = 100
    static let maxKeytermLength = 100

    static func keyterms(_ keywords: [String]) -> [String] {
        Array(
            keywords
                .filter { $0.count <= maxKeytermLength && $0.rangeOfCharacter(from: .newlines) == nil }
                .prefix(maxKeyterms)
        )
    }

    /// Multipart fields before the file. `json`, the format parsed here (the
    /// multipart form rejects `text`, `srt` and `vtt`). No `language`:
    /// automatic detection, as on every other path.
    static func formFields(model: String, keywords: [String]) -> [(name: String, value: String)] {
        [("model", model), ("response_format", "json")] + keyterms(keywords).map { ("keyterms[]", $0) }
    }

    /// Why a typed model can't be pinned, or nil if it can. OpenRouter names
    /// models `vendor/model` — "openai/whisper-1, not whisper-1" — with an
    /// optional `:variant`, so this is Gemini's rule plus exactly one slash.
    public static func modelProblem(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._:"))
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(allowed.contains) }) else {
            return "OpenRouter models are named vendor/model, like openai/whisper-1"
        }
        return nil
    }

    /// A model that cannot use keyterms rejects the whole request with a 400
    /// (create-transcription reference). The catalog has no field saying which
    /// models can, and the docs do not give the message text, so the only
    /// signal is the message naming the parameter.
    static func refusesKeyterms(_ error: TranscriptionError) -> Bool {
        guard case .badRequest(let message) = error else { return false }
        return message.localizedCaseInsensitiveContains("keyterm")
    }

    /// The 503 the errors page documents as "There is no available model
    /// provider that meets your routing requirements": the account's privacy
    /// settings exclude every provider of the model, which waiting cannot fix.
    /// Every other 503 is an overloaded or restarting service.
    static func excludedByRouting(_ message: String?) -> Bool {
        message?.localizedCaseInsensitiveContains("routing requirements") ?? false
    }

    static func httpError(status: Int, data: Data, model: String) -> TranscriptionError {
        // `{"error": {"code": <int>, "message"}}`, the shape every engine reads.
        let message = Multipart.errorMessage(from: data)
        switch status {
        case 401:
            return .auth
        case 400, 413, 415, 422:
            return .badRequest(message ?? "http_\(status)")
        case 402:
            // Out of credits: waiting a minute does not clear it.
            return .rateLimitedDaily
        case 403:
            // A guardrail, a moderation flag or a key/workspace budget: the
            // key is fine but this request is refused, and the message says
            // why. Not `.badRequest`, which the shared service answers with a
            // keyword-less re-upload that would be refused the same way.
            return .modelUnavailable(model: model, detail: message)
        case 404:
            return .modelUnavailable(model: model, detail: message)
        case 429:
            return .rateLimitedTransient
        case 503 where excludedByRouting(message):
            return .modelUnavailable(model: model, detail: message)
        case 408, 500...599:
            // 408, 502, 504, 524 and 529 are a slow or down provider upstream.
            return .network("http_\(status)")
        default:
            return .network(message ?? "http_\(status)")
        }
    }

    static func extractText(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw TranscriptionError.network("unparseable transcribe response")
        }
        return text
    }

    /// One entry of the transcription catalog, for the model picker.
    public struct CatalogModel: Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String
    }

    /// `GET /api/v1/models?output_modalities=transcription` → `{"data": [{"id", "name"}]}`.
    /// Entries that could not be pinned are skipped; the name falls back to
    /// the id. Sorted by name ignoring case, in code-point order, which the
    /// Windows port reproduces exactly (a locale-aware sort could not be
    /// pinned by a vector).
    static func catalog(from data: Data) -> [CatalogModel] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["data"] as? [[String: Any]] else { return [] }
        return entries.compactMap { entry in
            guard let id = entry["id"] as? String, modelProblem(id) == nil, !id.isEmpty else { return nil }
            return CatalogModel(id: id, name: (entry["name"] as? String) ?? id)
        }
        .sorted { sortKey($0).lexicographicallyPrecedes(sortKey($1)) }
    }

    /// The name folded to lower case, then the id, compared code point by
    /// code point — not Swift's `<` on String, which compares canonically
    /// equivalent forms and has no exact C# counterpart.
    private static func sortKey(_ model: CatalogModel) -> [UInt32] {
        model.name.lowercased().unicodeScalars.map(\.value) + [0] + model.id.unicodeScalars.map(\.value)
    }

    /// Every transcription model OpenRouter lists; empty when the catalog
    /// could not be read. Needs no key. A list read in the last hour is
    /// reused, so reopening Settings does not download it again.
    public static func transcriptionModels() async -> [CatalogModel] {
        await CatalogCache.shared.models()
    }
}

/// The last catalog read, kept for an hour: the list changes as vendors join,
/// not from one Settings visit to the next. A failed read is never kept, so
/// the next visit tries again.
actor CatalogCache {
    static let shared = CatalogCache()
    static let lifetime: TimeInterval = 3600

    private let http = EngineHTTP(auth: { [:] })
    private var cached: (models: [OpenRouter.CatalogModel], at: Date)?
    private var inFlight: Task<[OpenRouter.CatalogModel], Never>?

    func models() async -> [OpenRouter.CatalogModel] {
        if let cached, Date().timeIntervalSince(cached.at) < Self.lifetime { return cached.models }
        if let inFlight { return await inFlight.value }
        let task = Task { [http] in await Self.fetch(http) }
        inFlight = task
        let models = await task.value
        inFlight = nil
        if !models.isEmpty { cached = (models, Date()) }
        return models
    }

    private static func fetch(_ http: EngineHTTP) async -> [OpenRouter.CatalogModel] {
        var components = URLComponents(url: OpenRouter.host.appendingPathComponent("api/v1/models"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "output_modalities", value: "transcription")]
        guard let url = components?.url, let (data, status) = await http.get(url), status == 200 else { return [] }
        return OpenRouter.catalog(from: data)
    }
}

/// The models that refused keyterms this launch. The resend without them is
/// `EngineTranscriptionService`'s, as for every engine; this only spares the
/// next dictation on such a model the rejected upload.
actor KeytermRefusals {
    private var models: Set<String> = []

    func contains(_ model: String) -> Bool { models.contains(model) }
    func insert(_ model: String) { models.insert(model) }
}

public struct OpenRouterEngine: TranscriptionEngine {
    private let http: EngineHTTP
    private let refusals = KeytermRefusals()

    public init(apiKey: @escaping @Sendable () -> String?) {
        self.http = EngineHTTP(auth: { apiKey().map { ["Authorization": "Bearer \($0)"] } ?? [:] })
    }

    public var modelID: String { OpenRouter.model }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        // FLAC: listed by both the guide and the reference, and half the bytes
        // of WAV against the 25 MB multipart cap.
        let flac = try AudioUpload.flac(from: cafURL)
        try AudioLimits.checkUpload(audioBytes: flac.count, provider: .openRouter)
        let model = modelID
        let terms = await refusals.contains(model) ? [] : OpenRouter.keyterms(keywords)
        do {
            return try await send(flac, model: model, keywords: terms, deadline: deadline)
        } catch let error as TranscriptionError where !terms.isEmpty && OpenRouter.refusesKeyterms(error) {
            // The Dictionary still corrects spellings afterwards, so the
            // words are not lost — only the hint to the model is.
            Log.transcription.info("\(model, privacy: .public) refuses keyterms; leaving them off from now on")
            await refusals.insert(model)
            throw error
        }
    }

    private func send(_ flac: Data, model: String, keywords: [String], deadline: TimeInterval) async throws -> String {
        var form = Multipart()
        for field in OpenRouter.formFields(model: model, keywords: keywords) { form.field(field.name, field.value) }
        form.file("file", filename: "audio.flac", contentType: "audio/flac", data: flac)
        let data = try await http.post(
            OpenRouter.host.appendingPathComponent("api/v1/audio/transcriptions"), multipart: form, deadline: deadline,
            label: model, error: { OpenRouter.httpError(status: $0, data: $1, model: model) }
        )
        return try OpenRouter.extractText(from: data)
    }

    /// The key resource answers 401 for a bad key. Only the key is checked:
    /// a model is picked from the catalog, and one typed in Advanced that
    /// OpenRouter lacks fails its dictation as unavailable, with the audio
    /// kept — Settings would otherwise refuse a good key over a model name.
    public func validateKey() async -> GeminiClient.KeyCheck {
        guard let (data, status) = await http.get(OpenRouter.host.appendingPathComponent("api/v1/key")) else {
            return .unreachable
        }
        switch status {
        case 200: return .valid
        case 500...599: return .unreachable
        default: return .rejected(Multipart.errorMessage(from: data))
        }
    }
}
