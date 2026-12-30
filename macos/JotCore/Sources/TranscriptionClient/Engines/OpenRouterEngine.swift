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
/// reference and the errors page, checked 2026-12-30. The 401 and 404 bodies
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
    /// Google's own model. It stays on 3.5 while the Gemini path ships
    /// `gemini-transcribe-1` because OpenRouter does not list Transcribe 1
    /// (public STT catalog checked 2026-12-30).
    /// It is billed per token, not per second, which is what OpenRouter's
    /// in-flight budget holds against a small balance (see `httpError`).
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
    /// multipart form rejects `text`, `srt` and `vtt`). `language` is added from
    /// Settings when there is one (`SpokenLanguages.hintFields`).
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

    /// Keep a stored :batch slug readable. Dropping it would silently send
    /// the recording to the default model instead (Models API, 2026-12-30).
    public static func isBatchOnly(_ model: String) -> Bool {
        model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix(":batch")
    }

    /// Only a model-wide refusal is evidence about the next request.
    /// A per-term length or validation error names the same parameter.
    static func refusesKeyterms(_ error: TranscriptionError) -> Bool {
        guard case .badRequest(let message) = error else { return false }
        let sentence = message.lowercased().prefix { $0 != "." }.trimmingCharacters(in: .whitespacesAndNewlines)
        return sentence.hasSuffix("model does not support keyterms") || sentence.hasSuffix("model cannot use keyterms")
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
        var reset: Date?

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
        let reset = (metadata["resets_at"] as? String).flatMap(budgetReset)
        return Limit(source: metadata["limit_source"] as? String, reason: metadata["reason"] as? String, reset: reset)
    }

    /// OpenRouter limits and Foundation ISO8601FormatStyle, 2026-12-30.
    /// parse() accepts trailing garbage and rolls February 31 into March.
    /// Neither is permission to send another recording automatically.
    private static func budgetReset(_ raw: String) -> Date? {
        guard raw.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|\+00:00)/) != nil,
              let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: raw.contains(".")).parse(raw),
              date.formatted(.iso8601).prefix(19) == raw.prefix(19) else { return nil }
        return date
    }

    /// The limit sources of a spent budget: a guardrail's, the workspace's
    /// or the key's own credit limit. They reset on their own schedule.
    public enum Budget: String, Sendable, CaseIterable {
        case credits = "openrouter_credits"
        case guardrail = "openrouter_guardrail_budget"
        case workspace = "openrouter_workspace_budget"
        case key = "openrouter_key_limit"

        public var guidance: String {
            switch self {
            case .credits: "Add OpenRouter credits"
            case .guardrail: "Ask your administrator to check the OpenRouter guardrail"
            case .workspace: "Check the OpenRouter workspace budget"
            case .key: "Check the spending limit on your OpenRouter key"
            }
        }
    }

    static let budgetSources = Set(Budget.allCases.filter { $0 != .credits }.map(\.rawValue))

    /// Shared rate and credit limits. The Mac also honors overload hints
    /// on a 503 once routing refusals have been ruled out.
    static func waitsForRetryAfter(status: Int, data: Data) -> Bool {
        status == 429 || (status == 402 && limit(from: data).isInFlightHold)
    }

    static func httpError(status: Int, data: Data, model: String) -> TranscriptionError {
        let message = Multipart.errorMessage(from: data)
        switch status {
        case 400 where namesMissingModel(message, model: model):
            return .modelUnavailable(model: model, detail: message)
        case 402:
            let limit = limit(from: data)
            if limit.exceedsWholeBudget { return .modelUnavailable(model: model, detail: message) }
            if limit.isInFlightHold { return .rateLimitedTransient }
            return .rateLimitedDaily
        case 403:
            if let source = limit(from: data).source, budgetSources.contains(source) {
                return .rateLimitedDaily
            }
            return .modelUnavailable(model: model, detail: message)
        case 503 where excludedByRouting(message):
            return .modelUnavailable(model: model, detail: message)
        case 408:
            return .network("http_408")
        default:
            return EngineHTTP.standardError(status: status, message: message, model: model)
        }
    }

    /// OpenRouter errors and capacity limits, 2026-12-30. Keep a server
    /// backoff through the outer retry and any later queue drain.
    static func responseError(_ response: HTTPURLResponse, data: Data, model: String, now: Date) -> TranscriptionError {
        let status = response.statusCode
        let error = httpError(status: status, data: data, model: model)
        if error == .rateLimitedDaily {
            let metadata = limit(from: data)
            let budget = metadata.source.flatMap(Budget.init(rawValue:)) ?? .credits
            let reset = metadata.reset.flatMap { $0 > now ? $0 : nil }
            return .openRouterLimit(budget, reset: reset)
        }
        if status == 429, response.value(forHTTPHeaderField: "X-Should-Retry")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "false" { return .retryManually }
        if (status == 503 && error == .network("http_503")) || waitsForRetryAfter(status: status, data: data) {
            if let seconds = EngineHTTP.retryAfter(response) {
                let retry = now.addingTimeInterval(seconds)
                return retry <= Date.distantFuture ? .retryAfter(retry) : .retryManually
            }
            if status == 429, let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset"),
               let milliseconds = Int64(reset) {
                let retry = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
                if retry > now, retry <= Date.distantFuture { return .retryAfter(retry) }
            }
        }
        // The original 400 message is used only to choose the next field
        // set. No provider text is allowed into a persisted error.
        switch error {
        case .modelUnavailable where status == 402:
            return .modelUnavailable(model: model, detail: "Choose a cheaper model or add OpenRouter credits.")
        case .modelUnavailable where status == 503:
            return .modelUnavailable(model: model, detail: "No provider meets your OpenRouter routing requirements.")
        case .modelUnavailable where status == 400:
            return .modelUnavailable(model: model, detail: "Model \(model) does not exist")
        case .modelUnavailable:
            return .modelUnavailable(model: model, detail: nil)
        case .badRequest where status == 413:
            return AudioLimits.unsupportedMedia("This recording is too large for OpenRouter.")
        case .badRequest where status == 415:
            return AudioLimits.unsupportedMedia("OpenRouter cannot read this audio format.")
        case .badRequest where status != 400:
            return .badRequest("OpenRouter rejected this request (HTTP \(status)).")
        case .network:
            return .network("http_\(status)")
        default: return error
        }
    }

    static func extractText(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["error"] == nil || json["error"] is NSNull,
              let text = json["text"] as? String else {
            throw TranscriptionError.network("unparseable transcribe response")
        }
        return text
    }

    /// GET /api/v1/key returns a management key's own metadata too.
    /// Check both current and legacy role names (key reference, 2026-12-30).
    static func keyCheck(_ data: Data) -> GeminiClient.KeyCheck {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["error"] == nil || json["error"] is NSNull,
              let key = json["data"] as? [String: Any] else { return .unreachable }
        let roles = ["is_management_key", "is_provisioning_key"].compactMap { key[$0] }
        // NSNumber bridges 0 and 1 to Bool. Only JSON booleans assert a role.
        let flags = roles.compactMap { value -> Bool? in
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        if flags.contains(true) { return .rejected("Use a standard OpenRouter API key.") }
        return !flags.isEmpty && flags.count == roles.count ? .valid : .unreachable
    }

    /// One entry of the transcription catalog, for the model picker.
    public struct CatalogModel: Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String
    }

    /// Each picker model was tested with Dictionary terms on 2026-12-04.
    /// The public catalog now includes Scribe v3 too (2026-12-30), but
    /// listing alone does not verify its uploads. Advanced accepts other pins.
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
        parseCatalog(data) ?? []
    }

    /// Keep a valid empty catalog distinct from an invalid reply so a
    /// captive portal cannot poison the cache for an hour.
    static func parseCatalog(_ data: Data) -> [CatalogModel]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["error"] == nil || root["error"] is NSNull,
              let entries = root["data"] as? [Any] else { return nil }
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard let entry = entry as? [String: Any], let id = entry["id"] as? String,
                  offeredModels.contains(id), seen.insert(id).inserted else { return nil }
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
        guard let url = components?.url, let (data, status) = await http.get(url), status == 200 else { return nil }
        return OpenRouter.parseCatalog(data)
    }
}

/// Share refusals across requests, never across credential replacements.
private actor KeytermRefusals {
    private var models: [String: UUID] = [:]

    func contains(_ model: String, version: UUID) -> Bool { models[model] == version }
    func insert(_ model: String, version: UUID) { models[model] = version }
}

/// Keep the encoded bytes and the model that selected their format together.
struct OpenRouterUpload {
    static let url = OpenRouter.host.appendingPathComponent("api/v1/audio/transcriptions")

    let model: String
    private let audio: Data
    private let format: String

    init(cafURL: URL, model: String) throws {
        guard !OpenRouter.isBatchOnly(model) else {
            throw TranscriptionError.modelUnavailable(model: model, detail: "Choose a non-batch OpenRouter model in Settings.")
        }
        self.model = model
        if OpenRouter.sendsWAV(model: model) {
            format = "wav"
            audio = try WAVEncoder.encode(cafURL: cafURL)
        } else {
            format = "flac"
            audio = try AudioUpload.flac(from: cafURL)
        }
        try AudioLimits.checkUpload(audioBytes: audio.count, provider: .openRouter)
    }

    func form(keywords: [String], languages: SpokenLanguages) -> Multipart {
        Multipart(
            fields: OpenRouter.formFields(model: model, keywords: keywords) + languages.hintFields(for: .openRouter),
            filename: "audio.\(format)", contentType: "audio/\(format)", data: audio
        )
    }
}

/// A generic 400 can be caused by either optional field. Each subset
/// gets at most one try, except for a single transport retry across all
/// subsets. Never reintroduce a field the provider explicitly rejected.
private struct OpenRouterHints {
    struct Fields: OptionSet {
        let rawValue: Int
        static let terms = Fields(rawValue: 1)
        static let language = Fields(rawValue: 2)
    }

    private(set) var current: Fields = []
    private var remaining: [Fields] = []
    private(set) var refusedTerms = false

    init(terms: [String], languages: SpokenLanguages) {
        if !terms.isEmpty { current.insert(.terms) }
        if !languages.hintFields(for: .openRouter).isEmpty { current.insert(.language) }
        if current == [.terms, .language] { remaining = [.terms, .language] }
        if !current.isEmpty { remaining.append([]) }
    }

    mutating func dropTerms() {
        current.remove(.terms)
        remaining.removeAll { $0.contains(.terms) || $0 == current }
    }

    mutating func advance(after message: String) -> Bool {
        guard !remaining.isEmpty else { return false }
        if current.contains(.terms), message.localizedCaseInsensitiveContains("keyterm") {
            refusedTerms = OpenRouter.refusesKeyterms(.badRequest(message))
            dropTerms()
        } else if current.contains(.language), message.localizedCaseInsensitiveContains("language") {
            current.remove(.language)
            remaining.removeAll { $0.contains(.language) || $0 == current }
        } else {
            current = remaining.removeFirst()
        }
        return true
    }
}

public struct OpenRouterEngine: TranscriptionEngine {
    private let http: EngineHTTP
    private let apiKey: @Sendable () -> String?
    private let refusals = KeytermRefusals()
    private var boundModel: String?
    private var credentialVersion: UUID?
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(apiKey: @escaping @Sendable () -> String?) {
        self.init(apiKey: apiKey, protocolClasses: nil)
    }

    init(
        apiKey: @escaping @Sendable () -> String?, protocolClasses: [AnyClass]?,
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        now: @escaping @Sendable () -> Date = { .now },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.apiKey = apiKey
        self.clock = clock
        self.now = now
        self.sleep = sleep
        self.http = EngineHTTP(auth: { [:] }, protocolClasses: protocolClasses)
    }

    public var modelID: String { boundModel ?? OpenRouter.model }

    public func forRequest() -> Self {
        forRequest(model: modelID, credentialVersion: credentialVersion)
    }

    func forRequest(model: String, credentialVersion: UUID?) -> Self {
        var request = self
        request.boundModel = model
        request.credentialVersion = credentialVersion ?? KeychainStore.credentialVersion(for: .openRouter)
        return request
    }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let start = clock()
        let model = modelID
        let version = credentialVersion ?? KeychainStore.credentialVersion(for: .openRouter)
        let languages = SettingsStore().spokenLanguages
        let upload = try OpenRouterUpload(cafURL: cafURL, model: model)
        let terms = await refusals.contains(model, version: version) ? [] : OpenRouter.keyterms(keywords)
        var hints = OpenRouterHints(terms: terms, languages: languages)
        var retried = false
        func remaining() -> TimeInterval { deadline - (clock() - start) / .seconds(1) }

        while true {
            try Task.checkCancellation()
            let form = upload.form(
                keywords: hints.current.contains(.terms) ? terms : [],
                languages: hints.current.contains(.language) ? languages : .automatic
            )
            let body = form.finished()
            let budget = remaining()
            guard budget > 0 else { throw TranscriptionError.timeout }
            do {
                let (data, response) = try await http.send(
                    OpenRouterUpload.url, body: body, contentType: form.contentType, deadline: budget,
                    authorization: {
                        guard let key = apiKey(), !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw TranscriptionError.auth
                        }
                        guard KeychainStore.credentialVersion(for: .openRouter) == version else {
                            throw TranscriptionError.retryManually
                        }
                        return ["Authorization": "Bearer \(key)"]
                    }
                )
                try Task.checkCancellation()
                guard remaining() > 0 else { throw TranscriptionError.timeout }
                if response.statusCode == 200 {
                    let text = try OpenRouter.extractText(from: data)
                    if hints.refusedTerms { await refusals.insert(model, version: version) }
                    return text
                }
                let received = now()
                let error = OpenRouter.responseError(response, data: data, model: model, now: received)
                switch error {
                case .badRequest(let message) where response.statusCode == 400:
                    guard hints.advance(after: message) else {
                        throw TranscriptionError.badRequest("OpenRouter rejected this request (HTTP 400).")
                    }
                case .retryAfter(let date) where !retried && (
                    response.statusCode == 503 || OpenRouter.waitsForRetryAfter(status: response.statusCode, data: data)
                ):
                    let delay = date.timeIntervalSince(received)
                    guard EngineHTTP.inlineWait(retryAfter: delay, elapsed: 0, deadline: remaining()) != nil else {
                        throw error
                    }
                    retried = true
                    try await sleep(delay)
                    try Task.checkCancellation()
                    guard remaining() > 0 else { throw error }
                default: throw error
                }
            } catch let error as TranscriptionError {
                guard !retried else { throw error }
                switch error {
                case .network, .timeout:
                    guard remaining() > 0.5 else { throw error }
                    if OpenRouter.maySurfaceKeyterms(error) { hints.dropTerms() }
                    retried = true
                    try await sleep(0.5)
                default: throw error
                }
            }
        }
    }

    public func validateKey() async -> GeminiClient.KeyCheck {
        guard let key = apiKey(), !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .rejected("Enter an OpenRouter API key.")
        }
        return await http.validateKey(
            OpenRouter.host.appendingPathComponent("api/v1/key"),
            headers: ["Authorization": "Bearer \(key)"],
            on200: OpenRouter.keyCheck, errorMessage: { _ in nil }
        )
    }
}
