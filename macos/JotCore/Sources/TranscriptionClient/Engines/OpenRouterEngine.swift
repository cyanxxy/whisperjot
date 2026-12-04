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
/// were confirmed against the live API with a fake key. The keyterm refusal
/// and the missing-model reply were read off the live API with a real key on
/// 2026-12-04: both are checked before the balance, so neither costs credit.
///
/// OpenRouter forwards the audio to whichever vendor serves the chosen model.
/// No routing preferences are sent: the account's own privacy settings
/// (training, retention, ZDR) are merged into every request by OpenRouter, and
/// forcing `data_collection: deny` here could leave a model with no provider
/// at all, which the user could only learn by a failed dictation.
public enum OpenRouter {
    public static let host = URL(string: "https://openrouter.ai")!
    /// Google's own model, as the Gemini path ships. It is billed per token,
    /// not per second, which is what OpenRouter's in-flight budget holds
    /// against a small balance (see `httpError`).
    public static let defaultModel = "google/gemini-3.5-transcribe"
    /// The default, or the model picked in Settings → Transcription (or typed
    /// in Advanced); read per request.
    public static var model: String { SettingsStore().modelOverride(for: .openRouter) ?? defaultModel }

    /// The reference allows 1,000 keyterms of at most 100 characters; the
    /// count is capped as every other engine's is, since the vendors behind
    /// some models bill or slow down per term.
    static let maxKeyterms = 100
    /// Counted in UTF-16 units, the longest of the ways a server can count
    /// (a JSON Schema `maxLength` counts code points, a JavaScript validator
    /// UTF-16 units). Counting what the user sees let an emoji or accented
    /// term through that the server rejects, and that 400 names keyterms, so
    /// the model was then taken for one that refuses them all.
    static let maxKeytermLength = 100

    static func keyterms(_ keywords: [String]) -> [String] {
        Array(
            keywords
                .filter { $0.utf16.count <= maxKeytermLength && $0.rangeOfCharacter(from: .newlines) == nil }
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
    /// (create-transcription reference): "The selected model does not support
    /// keyterms." OpenRouter refuses it itself, before any vendor is asked,
    /// and the status is shared with every other bad request, so the signal
    /// is the message naming the parameter. A vendor's own 400 does not name
    /// it (OpenAI's Whisper answers "HTTP 400: Invalid request.") and may be
    /// about one term rather than all of them, so it is not remembered: the
    /// shared service's resend without the Dictionary covers it.
    static func refusesKeyterms(_ error: TranscriptionError) -> Bool {
        guard case .badRequest(let message) = error else { return false }
        return message.localizedCaseInsensitiveContains("keyterm")
    }

    /// A 502 is "Provider returned error": the vendor failed, for a reason
    /// OpenRouter does not pass on. The same audio is sent once more without
    /// the terms, in case one of them was the reason. It is not an answer
    /// about the model, so the next dictation sends them again.
    static func maySurfaceKeyterms(_ error: TranscriptionError) -> Bool {
        if case .network("http_502") = error { return true }
        return false
    }

    /// A model OpenRouter does not have, or one that does not transcribe, is
    /// a 400 "Model <slug> does not exist" — not the 404 its model pages give
    /// for an unknown model. The slug is matched too: a vendor's 400 about
    /// something else that does not exist is still a bad request.
    static func namesMissingModel(_ message: String?, model: String) -> Bool {
        message?.localizedCaseInsensitiveContains("Model \(model) does not exist") ?? false
    }

    /// WAV, the one format every vendor behind the catalog takes: "Supported
    /// audio formats vary by provider" (the speech-to-text guide), Meta
    /// documents WAV alone, DeepInfra — which may serve Whisper, Qwen3-ASR,
    /// Nemotron and Voxtral — only `mp3` and `wav`, and OpenRouter picks the
    /// provider per request. Google's models keep FLAC, which Google documents
    /// and which keeps ten minutes inside Gemini's 20 MB inline request. (All
    /// read 2026-11-23.)
    static func sendsWAV(model: String) -> Bool {
        !model.hasPrefix("google/")
    }

    /// The 503 the errors page documents as "There is no available model
    /// provider that meets your routing requirements": the account's privacy
    /// settings exclude every provider of the model, which waiting cannot fix.
    /// Every other 503 is an overloaded or restarting service.
    static func excludedByRouting(_ message: String?) -> Bool {
        message?.localizedCaseInsensitiveContains("routing requirements") ?? false
    }

    /// `error.metadata.limit_source` and `reason`, which say what a 402 or a
    /// budget 403 is about (limits page, "Handling 402 errors", as of
    /// 2026-11-20). The page says to branch on these, not on the message.
    struct Limit: Equatable {
        var source: String?
        var reason: String?

        /// One request's up-front estimate is larger than the whole in-flight
        /// budget. The page pairs it with `openrouter_credits`; it is checked
        /// on its own, ahead of the source, because no wait ever fits it.
        var exceedsWholeBudget: Bool { reason == "weight_exceeds_budget" }

        /// The in-flight budget, full for now: it clears in seconds.
        var isInFlightHold: Bool { source == "openrouter_in_flight_budget" && !exceedsWholeBudget }
    }

    static func limit(from data: Data) -> Limit {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = root["error"] as? [String: Any],
              let metadata = error["metadata"] as? [String: Any] else { return Limit() }
        return Limit(source: metadata["limit_source"] as? String, reason: metadata["reason"] as? String)
    }

    /// The limit sources of a spent budget: a guardrail's, the workspace's
    /// or the key's own credit limit. They reset on their own schedule.
    static let budgetSources: Set<String> = [
        "openrouter_guardrail_budget", "openrouter_workspace_budget", "openrouter_key_limit",
    ]

    /// The replies worth waiting out once, inside the dictation, for as long
    /// as their `Retry-After` header says: a rate limit, and the in-flight
    /// budget, which a balance below OpenRouter's threshold fills for a few
    /// seconds after every dictation while its cost settles.
    static func waitsForRetryAfter(status: Int, data: Data) -> Bool {
        status == 429 || (status == 402 && limit(from: data).isInFlightHold)
    }

    static func httpError(status: Int, data: Data, model: String) -> TranscriptionError {
        // `{"error": {"code": <int>, "message", "metadata"}}`, the shape every engine reads.
        let message = Multipart.errorMessage(from: data)
        switch status {
        case 401:
            return .auth
        case 400 where namesMissingModel(message, model: model):
            // Settings can fix it and a resend cannot: not `.badRequest`,
            // which uploads again without the Dictionary and then fails the
            // recording for good.
            return .modelUnavailable(model: model, detail: message)
        case 400, 413, 415, 422:
            return .badRequest(message ?? "http_\(status)")
        case 402:
            let limit = limit(from: data)
            if limit.exceedsWholeBudget {
                // Retrying never fits, but a model billed per second (no token
                // estimate) does, and so does more credit; the message says
                // so, and the failed row stays retryable by hand.
                return .modelUnavailable(model: model, detail: message)
            }
            if limit.isInFlightHold {
                // Recent dictations' costs still settling, with credit left:
                // it clears in seconds. Not "out of credit", which tells the
                // user to top up and makes History wait for the next day.
                return .rateLimitedTransient
            }
            // Out of credits, or the key's limit: waiting a minute does not clear it.
            return .rateLimitedDaily
        case 403:
            if let source = limit(from: data).source, budgetSources.contains(source) {
                // A spent budget: the account's quota, not this model's.
                return .rateLimitedDaily
            }
            // A guardrail or a moderation flag: the key is fine but this
            // request is refused, and the message says why. Not
            // `.badRequest`, which the shared service answers with a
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

    /// The models the picker offers: OpenRouter's listing of each model the
    /// app also reaches with the vendor's own key (Settings → Transcription),
    /// not the thirty-odd in its catalog. Each was sent a recording in this
    /// engine's request, Dictionary terms attached, on 2026-12-04. ElevenLabs is
    /// absent because OpenRouter lists Scribe v2, not the v3 the app uses.
    /// A model typed in Advanced is still sent.
    static let offeredModels: Set<String> = [
        "google/gemini-3.5-transcribe", "meta/muse-voice-transcribe-1.0", "microsoft/mai-transcribe-2.5",
        "openai/gpt-transcribe", "x-ai/grok-stt-2.0",
    ]

    /// `GET /api/v1/models?output_modalities=transcription` → `{"data": [{"id", "name"}]}`.
    /// Only the offered models are kept, so one OpenRouter has dropped is not
    /// shown; the name falls back to the id. Sorted by name ignoring case, in code-point order, which the
    /// Windows port reproduces exactly (a locale-aware sort could not be
    /// pinned by a vector).
    static func catalog(from data: Data) -> [CatalogModel] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["data"] as? [[String: Any]] else { return [] }
        return entries.compactMap { entry in
            guard let id = entry["id"] as? String, offeredModels.contains(id) else { return nil }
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

    /// The offered models OpenRouter lists; empty when the catalog could not
    /// be read. Needs no key. A list read in the last hour is
    /// reused, so reopening Settings does not download it again.
    public static func transcriptionModels() async -> [CatalogModel] {
        await CatalogCache.shared.models()
    }
}

/// The last catalog read, kept for an hour: the list changes as vendors join,
/// not from one Settings visit to the next. A failed read is never kept, so
/// the next visit tries again; a catalog that lists none of the offered
/// models was read all the same, and is kept.
actor CatalogCache {
    static let shared = CatalogCache()
    static let lifetime: TimeInterval = 3600

    private let http = EngineHTTP(auth: { [:] })
    private var cached: (models: [OpenRouter.CatalogModel], at: Date)?
    private var inFlight: Task<[OpenRouter.CatalogModel]?, Never>?

    func models() async -> [OpenRouter.CatalogModel] {
        if let cached, Date().timeIntervalSince(cached.at) < Self.lifetime { return cached.models }
        if let inFlight { return await inFlight.value ?? [] }
        let task = Task { [http] in await Self.fetch(http) }
        inFlight = task
        let models = await task.value
        inFlight = nil
        if let models { cached = (models, Date()) }
        return models ?? []
    }

    /// Nil when no catalog came back: no answer, an error, or a body that is
    /// not one (a captive portal answers 200 too).
    private static func fetch(_ http: EngineHTTP) async -> [OpenRouter.CatalogModel]? {
        var components = URLComponents(url: OpenRouter.host.appendingPathComponent("api/v1/models"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "output_modalities", value: "transcription")]
        guard let url = components?.url, let (data, status) = await http.get(url), status == 200,
              (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] is [[String: Any]] else { return nil }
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
        self.init(apiKey: apiKey, protocolClasses: nil)
    }

    /// `protocolClasses` lets a test answer the requests itself.
    init(apiKey: @escaping @Sendable () -> String?, protocolClasses: [AnyClass]?) {
        self.http = EngineHTTP(
            auth: { apiKey().map { ["Authorization": "Bearer \($0)"] } ?? [:] }, protocolClasses: protocolClasses
        )
    }

    public var modelID: String { OpenRouter.model }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        // The longest recording is 19.2 MB as WAV: inside the 25 MB multipart
        // cap, and Prime Intellect's 23 MiB (its API reference, 2026-11-23).
        let model = modelID
        let audio = OpenRouter.sendsWAV(model: model)
            ? EncodedAudio(data: try WAVEncoder.encode(cafURL: cafURL), filename: "audio.wav", contentType: "audio/wav")
            : EncodedAudio(data: try AudioUpload.flac(from: cafURL), filename: "audio.flac", contentType: "audio/flac")
        try AudioLimits.checkUpload(audioBytes: audio.data.count, provider: .openRouter)
        let terms = await refusals.contains(model) ? [] : OpenRouter.keyterms(keywords)
        do {
            return try await send(audio, model: model, keywords: terms, deadline: deadline)
        } catch let error as TranscriptionError where !terms.isEmpty && OpenRouter.refusesKeyterms(error) {
            Log.transcription.info("\(model, privacy: .public) refuses keyterms; leaving them off from now on")
            await refusals.insert(model)
            throw error
        } catch let error as TranscriptionError where !terms.isEmpty && OpenRouter.maySurfaceKeyterms(error) {
            Log.transcription.info("\(model, privacy: .public) failed upstream; sending once more without keyterms")
            return try await send(audio, model: model, keywords: [], deadline: deadline)
        }
    }

    private struct EncodedAudio {
        var data: Data
        var filename: String
        var contentType: String
    }

    private func send(_ audio: EncodedAudio, model: String, keywords: [String], deadline: TimeInterval) async throws -> String {
        var form = Multipart()
        for field in OpenRouter.formFields(model: model, keywords: keywords) { form.field(field.name, field.value) }
        form.file("file", filename: audio.filename, contentType: audio.contentType, data: audio.data)
        let data = try await http.post(
            OpenRouter.host.appendingPathComponent("api/v1/audio/transcriptions"), multipart: form, deadline: deadline,
            label: model, waitsOnce: OpenRouter.waitsForRetryAfter(status:data:),
            error: { OpenRouter.httpError(status: $0, data: $1, model: model) }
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
        case 408, 429, 500...599: return .unreachable
        default: return .rejected(Multipart.errorMessage(from: data))
        }
    }
}
