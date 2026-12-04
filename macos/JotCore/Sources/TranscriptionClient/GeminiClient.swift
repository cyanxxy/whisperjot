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

/// Endpoint + model configuration, overridable in Settings (preview models get
/// renamed; never hard-fail on a model name).
public struct GeminiConfig: Sendable, Equatable {
    public var endpoint: URL
    public var transcribeModel: String
    public var cleanupModel: String

    public init(
        endpoint: URL = URL(string: "https://generativelanguage.googleapis.com")!,
        // PRODUCT DECISION, not a tunable default: Jot ships on
        // gemini-3.5-transcribe. Do not swap it, and do not add automatic
        // substitution — no other model is this product. (The name that 404'd
        // on 2026-08-18 was the -preview suffix; the graduated name is this
        // one.) A user can still pin something else in Settings → Advanced.
        transcribeModel: String = "gemini-3.5-transcribe",
        cleanupModel: String = "gemini-3.5-flash-lite"
    ) {
        self.endpoint = endpoint
        self.transcribeModel = transcribeModel
        self.cleanupModel = cleanupModel
    }

    /// Why a typed endpoint override can't be committed, or nil if it can
    /// (blank = use the default). Stricter than "parses as a URL" on purpose:
    /// the override receives the API key, so a half-typed host ("https://g")
    /// or a clear-text scheme must never become live config.
    public static func endpointOverrideProblem(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else {
            return "Not a URL — start it with https://"
        }
        guard scheme == "https" else { return "Must start with https:// — your API key travels with every request" }
        // A real host has a dot (or is localhost); "https://g" is a keystroke,
        // not a destination.
        guard let host = url.host, host.contains(".") || host == "localhost" else {
            return "That URL has no usable host"
        }
        return nil
    }

    /// Why a typed model override can't be committed, or nil if it can.
    /// The name is spliced into the request path on the legacy endpoint, so
    /// whitespace and URL syntax are never part of a real model id.
    public static func modelOverrideProblem(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
        guard trimmed.unicodeScalars.allSatisfy(allowed.contains) else {
            return "Model names are letters, digits, dots and dashes — no spaces or slashes"
        }
        return nil
    }
}

public extension GeminiClient {
    /// How the transcription model formats its output.
    ///
    /// VERIFIED 2026-08-20 against the live API: `verbatim` produces output
    /// byte-identical to sending no transcription_config at all, so it is the
    /// server default and we omit the field entirely for it.
    enum TranscriptionMode: String, Sendable, CaseIterable {
        /// Exactly what was said, punctuated.
        case verbatim
        /// The model removes fillers, collapses self-corrections ("at 1pm —
        /// actually, no, 2pm"), formats spoken lists and adds paragraph breaks.
        case smart
    }
}

/// Low-level Gemini API client. Uses non-streaming `generateContent`: the probe
/// showed the transcribe model delivers its entire result in one SSE lump anyway,
/// so streaming buys nothing but parsing complexity today. The bidi live model is the future streaming path.
///
/// Checked against the docs on 2026-11-05 (the pages have moved host —
/// `ai.google.dev/gemini-api/docs/*` now redirects to `aistudio.google.com`):
///  - aistudio.google.com/api-reference/interactions-api — the `POST
///    /v1beta/interactions` surface: the seven-value `status` enum, the
///    `errors` array on the resource, and `continuation_token`.
///  - aistudio.google.com/docs/api-errors — the `snake_case` error-code
///    vocabulary and its per-code retry guidance, which `DocumentedCode`
///    mirrors.
///  - aistudio.google.com/docs/models + .../models/gemini-3.5-transcribe —
///    both model ids this client ships with are listed Stable.
///  - aistudio.google.com/docs/audio — the 20 MB request ceiling enforced in
///    `AudioLimits`.
/// The Live/WebSocket dialect cites its own pages in `LiveDialect`.
public actor GeminiClient {
    private let session: URLSession
    private let apiKey: @Sendable () -> String?

    public init(apiKey: @escaping @Sendable () -> String?) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false // fail fast into the retry/queue path
        config.timeoutIntervalForResource = TimeoutPolicy.resourceCeiling
        self.session = URLSession(configuration: config)
        self.apiKey = apiKey
    }

    // MARK: - Calls

    /// Audio-only request. The transcribe models ignore prompts, and
    /// audioTranscriptionConfig.wordTimestamp MUST be true or the transcript
    /// comes back empty.
    public func transcribe(
        flacData: Data, model: String, endpoint: URL, deadline: TimeInterval,
        customVocabulary: [String] = []
    ) async throws -> String {
        // Same inline-payload ceiling as the interactions path: the audio is
        // base64 in the body either way.
        try AudioLimits.checkInlineRequest(audioBytes: flacData.count, provider: .gemini)
        let parts: [[String: Any]] = [
            ["inline_data": ["mime_type": "audio/flac", "data": flacData.base64EncodedString()]],
        ]
        // NB: `mode` is NOT available here — it parses but returns an empty text
        // part on this endpoint. wordTimestamp remains mandatory, and the two are
        // mutually exclusive (400 together). customVocabulary does work, so the
        // Dictionary keeps biasing the recogniser even on the legacy transport.
        var audioConfig: [String: Any] = ["wordTimestamp": true, "diarization": false]
        if !customVocabulary.isEmpty { audioConfig["customVocabulary"] = customVocabulary }
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": [
                "temperature": 0,
                "audioTranscriptionConfig": audioConfig,
            ],
        ]
        return try await generateContent(body: body, model: model, endpoint: endpoint, deadline: deadline)
    }

    /// Text-only cleanup call (flash-lite class, thinking minimized).
    /// The thinking knob differs by model generation (probed live):
    ///  - gemini-2.x: `thinkingConfig.thinkingBudget: 0`
    ///  - gemini-3.x+: `thinkingConfig.thinkingLevel: "low"` (thinkingBudget → 400;
    ///    bare/top-level thinkingLevel → 400; "low" measured faster and more
    ///    consistent than "minimal" on our eval set)
    public func cleanup(prompt: String, model: String, endpoint: URL, deadline: TimeInterval) async throws -> String {
        let thinkingConfig: [String: Any] = model.hasPrefix("gemini-2")
            ? ["thinkingBudget": 0]
            : ["thinkingLevel": "low"]
        do {
            return try await sendCleanup(
                prompt: prompt, model: model, endpoint: endpoint, deadline: deadline,
                thinkingConfig: thinkingConfig
            )
        } catch let error as TranscriptionError {
            // The knob is named by model GENERATION, and a deprecated 2.x name
            // auto-routes to 3.x server-side from 2026-12-01 — where
            // `thinkingBudget` is a 400. Rather than guess which generation a
            // pinned override will actually be served by, fail open: retry once
            // with no thinking config at all. A slightly slower tone pass beats
            // losing it, and the alternative is a dictation that fails on a
            // field the user never chose.
            guard case .badRequest(let message) = error, Self.mentionsThinking(message) else { throw error }
            Log.transcription.error("cleanup rejected the thinking config (\(message, privacy: .public)) — retrying without it")
            return try await sendCleanup(
                prompt: prompt, model: model, endpoint: endpoint, deadline: deadline,
                thinkingConfig: nil
            )
        }
    }

    static func mentionsThinking(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("thinking") || lowered.contains("thinkinglevel")
            || lowered.contains("thinkingbudget") || lowered.contains("thinking_level")
            || lowered.contains("thinking_budget")
    }

    private func sendCleanup(
        prompt: String, model: String, endpoint: URL, deadline: TimeInterval,
        thinkingConfig: [String: Any]?
    ) async throws -> String {
        var generationConfig: [String: Any] = ["temperature": 0]
        if let thinkingConfig { generationConfig["thinkingConfig"] = thinkingConfig }
        let body: [String: Any] = [
            "contents": [[
                "role": "user",
                "parts": [["text": prompt]],
            ]],
            "generationConfig": generationConfig,
        ]
        return try await generateContent(body: body, model: model, endpoint: endpoint, deadline: deadline)
    }

    /// Cheap key validation for onboarding/Settings.
    /// Why a key check failed, because "false" is not enough to act on.
    ///
    /// Onboarding must let someone past a check it could not perform (a captive
    /// portal, a VPN coming up) while HARD-BLOCKING a key the server actively
    /// rejected. Collapsing both into `false` is what let a bad key through: the
    /// caller fell back to a 1-second reachability probe that false-negatives on
    /// a cold NWPathMonitor, then saved the key anyway.
    public enum KeyCheck: Equatable, Sendable {
        case valid
        /// The server answered, and the answer was no. Never advance on this.
        case rejected(String?)
        /// We never got an answer. Not the key's fault — let them continue.
        case unreachable
    }

    public func validateKey(endpoint: URL) async -> KeyCheck {
        var request = URLRequest(url: endpoint.appendingPathComponent("v1beta/models").appending(queryItems: [URLQueryItem(name: "pageSize", value: "1")]))
        request.timeoutInterval = 10
        applyAuth(&request)
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return .unreachable
        }
        switch http.statusCode {
        case 200:
            return .valid
        case 400, 401, 403:
            // A bad key returns 400 with API_KEY_INVALID on this API, not 401 —
            // measured. Treating only 401 as rejection would call it unreachable.
            return .rejected(Self.errorMessage(from: data))
        case 408, 429, 500...599:
            // "Too many requests" is not an answer about the key.
            return .unreachable
        default:
            return .rejected(Self.errorMessage(from: data))
        }
    }

    /// First model in `candidates` this key can actually reach, or nil if none.
    /// Onboarding runs this so "your key works" means more than "the key
    /// authenticates" — though not everything: the docs are explicit that a
    /// 200 from the model metadata read "doesn't guarantee that inference
    /// calls" succeed, because verification and billing gates answer only on
    /// the inference path. That is why `httpError` keeps a distinct
    /// account-action message for those 403s instead of blaming the model.
    public func resolveAvailableModel(from candidates: [String], endpoint: URL) async -> String? {
        for model in candidates {
            var request = URLRequest(url: endpoint.appendingPathComponent("v1beta/models/\(model)"))
            request.timeoutInterval = 8
            applyAuth(&request)
            guard let (_, response) = try? await session.data(for: request) else { continue }
            if (response as? HTTPURLResponse)?.statusCode == 200 { return model }
        }
        return nil
    }

    // MARK: - Core

    /// Thin parser over `post` — the classic `candidates/content/parts` envelope.
    private func generateContent(body: [String: Any], model: String, endpoint: URL, deadline: TimeInterval) async throws -> String {
        let data = try await post(
            path: "v1beta/models/\(model):generateContent",
            body: try JSONSerialization.data(withJSONObject: body),
            endpoint: endpoint, deadline: deadline, modelLabel: model
        )
        return try Self.extractText(from: data)
    }

    /// Shared transport for EVERY Gemini call: auth, the true wall-clock deadline,
    /// and the HTTP status → TranscriptionError mapping. That mapping must never
    /// fork per-endpoint — RetryQueue branches on `.rateLimitedDaily` vs
    /// `.rateLimitedTransient` to decide between "keep this row queued forever"
    /// and "mark it failed", so two copies would drift into a data-loss bug.
    private func post(
        path: String,
        body: Data,
        endpoint: URL,
        deadline: TimeInterval,
        modelLabel: String,
        /// False when the model is named in the BODY rather than the URL path
        /// (interactions). A 403/404 there may be about the ENDPOINT, not the
        /// model, so the error detail names both rather than "your key can't
        /// use this model" alone — onboarding's preflight GETs the model
        /// resource and passes for exactly that user.
        modelIsInPath: Bool = true,
        isRetryAfter429: Bool = false
    ) async throws -> Data {
        let url = endpoint.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = deadline
        applyAuth(&request)
        request.httpBody = body

        let data: Data
        let response: URLResponse
        do {
            // URLRequest.timeoutInterval is an IDLE timer; enforce the true
            // overall deadline ourselves (audit L5).
            (data, response) = try await Self.withDeadline(seconds: deadline) { [session, request] in
                try await session.data(for: request)
            }
        } catch is DeadlineExceeded {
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
        if http.statusCode == 200 { return data }
        // F5: per-minute throttles carry a short retryDelay — honor it once.
        if http.statusCode == 429, !isRetryAfter429,
           let delay = Self.retryDelaySeconds(from: data, headers: http), delay <= EngineHTTP.maxInlineWait {
            Log.transcription.info("GeminiClient: 429 with retryDelay \(delay, format: .fixed(precision: 1))s — waiting once")
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            return try await post(path: path, body: body, endpoint: endpoint, deadline: deadline,
                                  modelLabel: modelLabel, modelIsInPath: modelIsInPath, isRetryAfter429: true)
        }
        let error = Self.httpError(status: http.statusCode, data: data,
                                   modelLabel: modelLabel, modelIsInPath: modelIsInPath)
        Log.transcription.error("GeminiClient: \(http.statusCode) on \(path, privacy: .public) (\(modelLabel, privacy: .public)) → \(String(describing: error), privacy: .private)")
        throw error
    }

    /// Non-200 status + body → the error the rest of the app branches on. Pure,
    /// so the mapping is pinned by canned bodies (GeminiErrorMappingTests).
    ///
    /// The status alone lies about key problems: a bad or expired key is 400
    /// API_KEY_INVALID on this API (measured), and a blocked/suspended key is
    /// 403. Both must be `.auth` — RetryQueue keeps rows queued behind an auth
    /// wall and resumes on key change, but marks `.badRequest` rows permanently
    /// failed, and the pill only points at the key for `.auth`.
    static func httpError(status: Int, data: Data, modelLabel: String, modelIsInPath: Bool) -> TranscriptionError {
        let info = errorInfo(from: data)
        // A key problem outranks everything: it is the one failure whose copy
        // must point at the key, and it arrives on several statuses.
        if status == 401 || info.isKeyProblem { return .auth }
        switch status {
        case 400:
            // Permanent: malformed request — retrying is pointless.
            return .badRequest(info.message ?? "http_\(status)")
        case 402:
            // "Don't retry: the request won't succeed until credits are added"
            // (docs/api-errors, read 2026-11-05). This used to fall into the
            // `default` arm below and be classified RETRYABLE, so an account
            // out of credits re-uploaded every dictation on every drain
            // forever. Every sibling engine already treated 402/413 as
            // non-retryable; Gemini was the only one that did not.
            return .rateLimitedDaily
        case 413, 415, 416, 422:
            // Payload too large / unsupported media / unprocessable: the same
            // bytes will be refused every time. Matches the `case 400, 413,
            // 415, 422:` arm in OpenAIEngine, ElevenLabsEngine, GrokEngine
            // and MicrosoftEngine.
            return .badRequest(info.message ?? "http_\(status)")
        case 403, 404:
            // Key authenticated but this model is not available to it — gated,
            // renamed, or unknown. "Fix your key" would misdirect — name the
            // model instead.
            //
            // Account verification and billing come back here too, and for
            // those the model and endpoint are both fine: pointing the user at
            // Settings → Advanced sends them to change config that is already
            // correct. Say what actually unblocks it.
            if let message = info.message, Self.needsAccountAction(message, reasons: info.reasons) {
                return .modelUnavailable(
                    model: modelLabel,
                    detail: "\(message) (this is an account problem, not a key or model one — verify the account or enable billing where the key was issued)"
                )
            }
            guard modelIsInPath else {
                // interactions names the model in the BODY, so this is a bad
                // model name, an endpoint override that doesn't serve this
                // surface, or the surface itself being unavailable to the key.
                // All permanent until the user changes something in Advanced —
                // the copy points at that escape hatch, and a model/endpoint
                // change re-drains these rows. (It used to be `.network`, which
                // kept the row spinning in the retry queue forever.)
                let detail = info.message.map { "\($0) " } ?? ""
                return .modelUnavailable(
                    model: modelLabel,
                    detail: "\(detail)(HTTP \(status) from the transcription endpoint — check the model and endpoint in Settings → Advanced, or turn on “Use the previous transcription endpoint”)"
                )
            }
            return .modelUnavailable(model: modelLabel, detail: info.message)
        case 429:
            // Only a real daily/hard quota is terminal; a per-minute throttle
            // (or an unparseable body) clears on its own and stays retryable.
            // RetryQueue branches on exactly this distinction to choose between
            // "keep the row queued" and "mark it failed", so getting it wrong
            // either re-sends against a spent quota until reset or fails a row
            // a minute's wait would have fixed.
            //
            // The documented split is `quota_exceeded` versus
            // `rate_limit_exceeded`/`too_many_requests`, so the code decides
            // whenever the body carries one.
            if DocumentedCode.matches(DocumentedCode.quota, info.code) { return .rateLimitedDaily }
            if DocumentedCode.matches(DocumentedCode.throttle, info.code) { return .rateLimitedTransient }
            // `quotaId` is NOT in the documented Interactions error schema
            // (which is `code` + `message` only), so the legacy regex survives
            // only as a fallback for the generateContent surface, where it was
            // measured.
            if let body = String(data: data, encoding: .utf8),
               let range = body.range(of: #""quotaId"\s*:\s*"[^"]*PerDay[^"]*""#, options: .regularExpression),
               !range.isEmpty {
                return .rateLimitedDaily
            }
            // A daily quota also names itself in the message on this surface;
            // "per day"/"daily" there is a stronger signal than the absent
            // quotaId, and misreading it as transient is the costlier mistake.
            let lowered = (info.message ?? "").lowercased()
            if lowered.contains("per day") || lowered.contains("daily limit") || lowered.contains("quota exceeded") {
                return .rateLimitedDaily
            }
            return .rateLimitedTransient
        case 500...599:
            return .network("http_\(status)")
        default:
            // An unlisted status: the docs say such codes default to the HTTP
            // status rendered in snake_case, so the body's own code is the only
            // thing that can classify it. Everything the status arms above
            // handle keeps its own (better) copy.
            if let documented = documentedError(info, modelLabel: modelLabel) { return documented }
            return .network(info.message ?? "http_\(status)")
        }
    }

    /// The documented error-code vocabulary of this API, from
    /// https://aistudio.google.com/docs/api-errors (read 2026-11-05).
    ///
    /// These are `snake_case` STRINGS, not google.rpc SCREAMING_CASE statuses
    /// and not numeric HTTP codes — and on an Interaction resource `code` is a
    /// URI that identifies the error type, so everything here is matched
    /// against the URI's last component as well as the whole string. The page
    /// also states that unlisted codes default to the HTTP status rendered in
    /// snake_case, which is why the numeric fallbacks below still exist.
    enum DocumentedCode {
        /// "Don't retry" in the docs' own words: no re-send can succeed until
        /// the user changes something about the request or the account.
        /// `deadline_exceeded` is deliberately absent — for us that is a
        /// timeout, which is retryable and already classified as one.
        static let permanent: Set<String> = [
            "invalid_request", "failed_precondition", "out_of_range",
            "parameter_unknown", "already_exists", "unimplemented",
            "payload_too_large", "unsupported_media_type",
            // The google.rpc spellings of the same verdicts. The documented
            // code on this API is `invalid_request`, but the generateContent
            // surface answers with google.rpc statuses and a body may carry
            // either; both mean "no re-send will fix this".
            "invalid_argument",
        ]
        /// The key itself is unusable.
        static let auth: Set<String> = ["authentication"]
        /// Account-level walls: the request is well-formed but the account
        /// cannot serve it until the user acts (credits, verification, access).
        /// `payment_required` is the docs' 402, "the request won't succeed
        /// until credits are added".
        static let accountWall: Set<String> = ["payment_required", "permission_denied"]
        /// A hard quota, as opposed to a per-minute throttle.
        static let quota: Set<String> = ["quota_exceeded"]
        static let throttle: Set<String> = ["rate_limit_exceeded", "too_many_requests"]
        /// Model or resource is gone/renamed — "fix your key" is wrong advice.
        static let notFound: Set<String> = ["not_found", "model_not_found"]
        /// Generation blocked. NB "blocklist" does not contain "blocked" and
        /// none of these contain "safety", so substring matching on the
        /// message — which is all this client used to do — missed every one
        /// of them and left blocked content retrying forever.
        static let blocked: Set<String> = [
            "safety", "recitation", "language", "prohibited_content", "spii",
            "blocklist", "image_safety", "image_prohibited_content",
            "image_recitation", "image_other", "content_blocked",
        ]
        /// Retry with backoff, per the docs.
        static let retryable: Set<String> = [
            "aborted", "api_error", "service_unavailable", "deadline_exceeded", "cancelled",
        ]

        /// A documented code can arrive as a bare string or as a URI that ends
        /// in one, so both the whole value and its last component are offered
        /// to the sets above.
        static func candidates(_ raw: String) -> [String] {
            let lowered = raw.lowercased()
            guard !lowered.isEmpty else { return [] }
            let tail = lowered.split(whereSeparator: { $0 == "/" || $0 == "#" || $0 == ":" }).last
            return tail.map { [lowered, String($0)] } ?? [lowered]
        }

        static func matches(_ set: Set<String>, _ raw: String) -> Bool {
            candidates(raw).contains(where: set.contains)
        }
    }

    /// The parts of a google.rpc error body we classify on.
    struct ErrorInfo: Equatable {
        var message: String?
        var status: String?
        /// google.rpc.ErrorInfo `reason`s from `details`.
        var reasons: [String]
        /// The documented `snake_case` code (or the URI carrying it) when the
        /// body has one. Empty for the numeric `code: 400` form.
        var code: String = ""

        /// Reasons that mean "this key, as a key, is unusable". Matching the
        /// `API_KEY_` family covers INVALID (bad and expired), SERVICE_BLOCKED,
        /// and the HTTP_REFERRER/IP_ADDRESS/…_BLOCKED restrictions.
        static let keyReasons: Set<String> = ["CONSUMER_SUSPENDED", "SERVICE_DISABLED", "ACCESS_TOKEN_TYPE_UNSUPPORTED"]

        var isKeyProblem: Bool {
            if reasons.contains(where: { $0.hasPrefix("API_KEY_") || Self.keyReasons.contains($0) }) {
                return true
            }
            // interactions sometimes sends only a message — no details, String
            // code. Every observed key failure names the key in the message.
            let lowered = message?.lowercased() ?? ""
            return lowered.contains("api key") || lowered.contains("api_key")
                || lowered.contains("unregistered callers")
        }
    }

    /// Tolerates both envelopes (see `errorMessage(from:)`).
    static func errorInfo(from data: Data) -> ErrorInfo {
        let root = try? JSONSerialization.jsonObject(with: data)
        let object = (root as? [String: Any]) ?? (root as? [[String: Any]])?.first
        guard let error = object?["error"] as? [String: Any] else {
            return ErrorInfo(message: nil, status: nil, reasons: [])
        }
        let details = error["details"] as? [[String: Any]] ?? []
        return ErrorInfo(
            message: error["message"] as? String,
            status: error["status"] as? String,
            reasons: details.compactMap { $0["reason"] as? String },
            code: (error["code"] as? String) ?? ""
        )
    }

    /// A 403 the user fixes on their ACCOUNT, not in this app. The docs list
    /// `FREE_TIER_VERIFICATION_REQUIRED` and billing-gated 403s among the
    /// reasons a key that authenticates still cannot run inference — which is
    /// also why a 200 from `models.list` is not proof the key works.
    static func needsAccountAction(_ message: String, reasons: [String]) -> Bool {
        if reasons.contains(where: { $0.contains("VERIFICATION") || $0.contains("BILLING") }) { return true }
        let lowered = message.lowercased()
        return lowered.contains("verification") || lowered.contains("verify")
            || lowered.contains("billing") || lowered.contains("free tier")
            || lowered.contains("credits")
    }

    /// The error the documented code alone justifies, or nil when the body
    /// carries no code we recognise and the HTTP status must decide.
    ///
    /// Ordered so the account- and content-level verdicts win over the generic
    /// "permanent request problem" bucket: those are the ones whose copy tells
    /// the user what to actually do.
    static func documentedError(_ info: ErrorInfo, modelLabel: String) -> TranscriptionError? {
        let code = info.code
        guard !code.isEmpty else { return nil }
        if DocumentedCode.matches(DocumentedCode.blocked, code) { return .safetyBlocked }
        if DocumentedCode.matches(DocumentedCode.auth, code) { return .auth }
        if DocumentedCode.matches(DocumentedCode.quota, code) { return .rateLimitedDaily }
        if DocumentedCode.matches(DocumentedCode.accountWall, code) {
            // Treated as a hard quota, not a bad request: RetryQueue keeps an
            // account wall queued and re-drains it when the user changes the
            // key or the plan, which is exactly the recovery "add credits" needs.
            return .rateLimitedDaily
        }
        if DocumentedCode.matches(DocumentedCode.throttle, code) { return .rateLimitedTransient }
        if DocumentedCode.matches(DocumentedCode.notFound, code) {
            return .modelUnavailable(model: modelLabel, detail: info.message)
        }
        if DocumentedCode.matches(DocumentedCode.permanent, code) {
            return .badRequest(info.message ?? "interaction_failed_\(code)")
        }
        if DocumentedCode.matches(DocumentedCode.retryable, code) { return .network("http_\(code)") }
        return nil
    }

    // MARK: - Interactions (native smart transcription)

    /// Audio transcription via `POST {endpoint}/v1beta/interactions`.
    ///
    /// This is a DIFFERENT surface from `:generateContent`, with a different
    /// response envelope (`steps/content/text`, not `candidates/content/parts`)
    /// and the model named in the BODY rather than the URL path. It is the only
    /// place `mode: "smart"` works — on `:generateContent` the same field parses
    /// but returns an empty text part with finishReason STOP (probed on the
    /// transcribe models).
    public func transcribeInteraction(
        audio: Data,
        mimeType: String = "audio/flac",
        model: String,
        endpoint: URL,
        mode: TranscriptionMode,
        customVocabulary: [String],
        deadline: TimeInterval
    ) async throws -> EngineTranscript {
        // Refuse before the upload rather than after it: the audio is inlined
        // base64 in the request body, and the server's rejection costs the user
        // a full upload of a recording it was never going to accept.
        try AudioLimits.checkInlineRequest(audioBytes: audio.count, provider: .gemini)

        var body: [String: Any] = [
            "model": model,
            "input": [["type": "audio", "mime_type": mimeType, "data": audio.base64EncodedString()]],
        ]
        if let config = Self.transcriptionConfig(mode: mode, customVocabulary: customVocabulary) {
            body["generation_config"] = ["transcription_config": config]
        }

        // A long decode can come back `requires_continuation` (or `incomplete`
        // with a token): the server has given us the first part of the
        // transcript and is waiting to be asked for the rest. The old code
        // re-sent the identical request instead, which the server answered
        // identically — so the tail was unreachable. `continuation_token` is a
        // top-level request field, "passed back unchanged in CreateInteraction"
        // (api-reference/interactions-api, read 2026-11-05). The input is sent
        // again with it, since the token resumes a decode OF that audio; this
        // is the one part of the shape that docs do not state outright and it
        // has not been probed live.
        return try await Self.continuedInteraction(deadline: deadline) { token, remaining in
            if let token { body["continuation_token"] = token }
            let data = try await post(
                path: "v1beta/interactions",
                body: try JSONSerialization.data(withJSONObject: body),
                endpoint: endpoint, deadline: remaining, modelLabel: model, modelIsInPath: false
            )
            return try Self.parseInteraction(from: data, modelLabel: model)
        }
    }

    /// Runs an interaction and its continuation rounds, apart from the
    /// transport so the never-discard rules are testable.
    ///
    /// Once any words have arrived, nothing after them can cost the user
    /// those words: a failed round (HTTP, timeout, or parse), a deadline that
    /// runs out, or a server still asking to continue after the last round all
    /// return what is in hand, marked partial so History says words may be
    /// missing. With nothing in hand, the error is thrown as usual.
    static func continuedInteraction(
        isolation: isolated (any Actor)? = #isolation,
        deadline: TimeInterval,
        maxRounds: Int = maxContinuations,
        clock: () -> Date = Date.init,
        send: (_ continuationToken: String?, _ remaining: TimeInterval) async throws -> InteractionResponse
    ) async throws -> EngineTranscript {
        let started = clock()
        var transcript = ""
        var token: String?
        func hasWords() -> Bool {
            !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        for round in 0...maxRounds {
            let remaining = deadline - clock().timeIntervalSince(started)
            guard remaining > 2 else {
                // Out of time with words in hand: they are the answer. Throwing
                // here would discard a transcript we already hold.
                Log.transcription.info("interactions continuation ran out of deadline after \(round) round(s)")
                guard hasWords() else { throw TranscriptionError.timeout }
                return EngineTranscript(text: transcript, isPartial: true)
            }
            let response: InteractionResponse
            do {
                response = try await send(token, remaining)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A failure on a CONTINUATION must not cost the user the part
                // that already arrived.
                if hasWords() {
                    Log.transcription.error("interactions continuation failed — keeping \(transcript.count) chars")
                    return EngineTranscript(text: transcript, isPartial: true)
                }
                throw error
            }
            transcript += response.text
            guard let next = response.continuationToken else {
                return EngineTranscript(text: transcript, isPartial: response.cutShort)
            }
            token = next
            Log.transcription.info("interactions continuing (round \(round + 1))")
        }
        // Still asked to continue after the last round: the tail is missing.
        guard hasWords() else { throw TranscriptionError.network("interaction_continuation_exhausted") }
        return EngineTranscript(text: transcript, isPartial: true)
    }

    /// How many times a single dictation may be continued. A dictation is
    /// minutes of speech, not a research task: a handful of rounds covers a
    /// genuine long decode, and the cap stops a server that always answers
    /// `requires_continuation` from looping until the deadline.
    static let maxContinuations = 4

    /// The ONLY place a transcription_config is constructed.
    ///
    /// NEVER add `language_codes` here. VERIFIED 2026-08-20 against the live API:
    /// sending {"mode":"smart","language_codes":["en-US"]} returns VERBATIM output
    /// with HTTP 200 and no error — smart mode is silently disabled and there is
    /// no runtime signal whatsoever. (The published example pairs them, which is
    /// how this would have shipped.) `custom_vocabulary` is safe to combine.
    /// TranscriptionConfigTests pins this; a comment alone cannot defend it.
    static func transcriptionConfig(mode: TranscriptionMode, customVocabulary: [String]) -> [String: Any]? {
        switch mode {
        case .verbatim:
            // Server default. Omitting the field is byte-identical to sending it.
            return customVocabulary.isEmpty ? nil : ["custom_vocabulary": customVocabulary]
        case .smart:
            var config: [String: Any] = ["mode": "smart"]
            if !customVocabulary.isEmpty { config["custom_vocabulary"] = customVocabulary }
            return config
        }
    }

    /// interactions envelope: {"id","status","steps":[{"type","content":[{"type","text"}]}],"usage"}
    ///
    /// Empty text is returned as "" rather than thrown, exactly as `extractText`
    /// does — GeminiTranscriptionService owns the empty-transcript retry and the
    /// coordinator classifies silence by audio energy. Throwing here would route
    /// a quiet dictation into the failure path instead.
    /// The documented `status` values of an interaction
    /// (api-reference/interactions-api, read 2026-11-05). There are SEVEN, and
    /// this client used to recognise one of them: everything else — including
    /// two statuses that arrive WITH usable transcript text — was thrown away
    /// as an unknown-status failure.
    enum InteractionStatus: String {
        case inProgress = "in_progress"
        case requiresAction = "requires_action"
        case completed
        case failed
        case cancelled
        /// "Completed, but contains incomplete results (e.g. hitting
        /// max_tokens)" — the words are REAL and present.
        case incomplete
        /// Needs another request to finish decoding; `continuation_token`
        /// carries where to resume from.
        case requiresContinuation = "requires_continuation"
    }

    /// One interaction response: the text it carried, and whether the server
    /// is waiting to be asked for the rest.
    struct InteractionResponse: Equatable {
        var text: String
        /// Non-nil when another request should be sent with this token.
        var continuationToken: String?
        /// The server stopped before the end of the audio and offered no way
        /// to resume, so words may be missing.
        var cutShort = false
    }

    /// Text-only entry point, kept for the callers and vectors that only ever
    /// cared about a finished interaction.
    static func extractInteractionText(from data: Data, modelLabel: String = "") throws -> String {
        try parseInteraction(from: data, modelLabel: modelLabel).text
    }

    /// Parses an interaction, keeping any transcript it carries.
    ///
    /// The rule throughout: text the server actually produced is never
    /// discarded because of the status beside it. A partial transcript is worth
    /// more to the user than a retry of a request that will be cut off at the
    /// same place.
    static func parseInteraction(from data: Data, modelLabel: String = "") throws -> InteractionResponse {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranscriptionError.network("unparseable_response")
        }
        let raw = json["status"] as? String ?? "missing"
        let text = interactionText(in: json)
        let token = (json["continuation_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        switch InteractionStatus(rawValue: raw) {
        case .completed:
            // A completed interaction with no `steps` key at all is a shape we
            // do not understand, not an empty transcript — keep it retryable.
            guard json["steps"] is [[String: Any]] else {
                throw TranscriptionError.network("no_steps")
            }
            return InteractionResponse(text: text, continuationToken: nil)

        case .incomplete:
            // Hit a ceiling mid-decode. The docs' SSE variant says the
            // continuation token is set on THIS status, so offer it on; if
            // there is none, the partial text is the whole answer and still
            // beats a re-send into the same ceiling.
            if !text.isEmpty || token != nil {
                Log.transcription.info("interactions incomplete — keeping \(text.count) chars, continuation \(token != nil, privacy: .public)")
                return InteractionResponse(text: text, continuationToken: token, cutShort: token == nil)
            }
            throw TranscriptionError.network("interaction_incomplete_empty")

        case .requiresContinuation:
            guard let token else {
                // Resumable with nothing to resume from: salvage what came
                // back, and keep the row retryable only if nothing did.
                if !text.isEmpty { return InteractionResponse(text: text, continuationToken: nil, cutShort: true) }
                throw TranscriptionError.network("interaction_continuation_missing_token")
            }
            return InteractionResponse(text: text, continuationToken: token)

        case .inProgress, .requiresAction:
            // Only reachable with `background`/`stream` requests, which this
            // client never sends — retryable rather than terminal.
            throw TranscriptionError.network("interaction_status_\(raw)")

        case .failed, .cancelled, .none:
            throw mapInteractionStatus(raw, json: json, modelLabel: modelLabel)
        }
    }

    /// `steps[].content[].text` over `model_output` steps only, so tool calls
    /// and reasoning never reach the cursor.
    static func interactionText(in json: [String: Any]) -> String {
        let steps = json["steps"] as? [[String: Any]] ?? []
        return steps
            .filter { ($0["type"] as? String) == "model_output" }
            .flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
            .compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }
            .joined()
    }

    /// HTTP 200 with a non-"completed" status. Unknown statuses map to `.network`
    /// (RETRYABLE) rather than `.badRequest` (terminal) on purpose: under
    /// never-lose-words the safe direction on an unrecognised string is keeping
    /// the row queued and recoverable, not marking it permanently failed.
    ///
    /// A failure whose reason can never change on a re-send (the key, or the
    /// request itself) is classified as such: retrying those burned quota on
    /// every drain and, before the queue stopped pausing on transient errors,
    /// blocked every newer row behind them.
    /// The fault recorded on a FAILED interaction resource.
    ///
    /// The resource records faults in `errors` — a plural ARRAY of
    /// `{code, message}` where `code` is a URI identifying the error type
    /// (api-reference/interactions-api, read 2026-11-05). The singular `error`
    /// object belongs to the streaming `ErrorEvent`, and to the non-200 HTTP
    /// envelopes handled by `errorInfo(from:)`.
    ///
    /// Reading only the singular form here meant `detail` was ALWAYS empty on a
    /// real failed interaction, so the key check, the safety check and the
    /// permanent-code check below could never fire and every failure — a dead
    /// key, blocked content, a malformed request — came out as a retryable
    /// network error that re-uploaded on every drain forever. Both shapes are
    /// read now because reading both costs nothing and only one of them can be
    /// wrong.
    static func interactionFault(in json: [String: Any]) -> ErrorInfo {
        let fault: [String: Any]?
        if let errors = json["errors"] as? [[String: Any]], let first = errors.first {
            fault = first
        } else {
            fault = json["error"] as? [String: Any]
        }
        guard let fault else { return ErrorInfo(message: nil, status: nil, reasons: []) }
        let details = fault["details"] as? [[String: Any]] ?? []
        return ErrorInfo(
            message: fault["message"] as? String,
            status: fault["status"] as? String,
            reasons: details.compactMap { $0["reason"] as? String },
            // A numeric `code: 400` stringifies to "400", which matches no
            // documented code and must not be mistaken for one.
            code: (fault["code"] as? String) ?? ""
        )
    }

    static func mapInteractionStatus(
        _ status: String, json: [String: Any], modelLabel: String = ""
    ) -> TranscriptionError {
        guard status == "failed" || status == "error" || status == "cancelled" else {
            Log.transcription.error("interactions unexpected status \(status, privacy: .public)")
            return .network("interaction_status_\(status)")
        }
        let info = interactionFault(in: json)
        let detail = info.message ?? ""
        Log.transcription.error("interactions \(status, privacy: .public) [\(info.code, privacy: .public)]: \(detail, privacy: .private)")

        // The documented code is the authority; the message substrings below
        // only cover bodies that arrive without one.
        if let documented = documentedError(info, modelLabel: modelLabel) { return documented }
        let lowered = detail.lowercased()
        if lowered.contains("safety") || lowered.contains("blocked") {
            return .safetyBlocked
        }
        if info.isKeyProblem {
            return .auth
        }
        // "decode" rather than "could not decode": the server says "could not
        // BE decoded", which the literal phrases missed, and a message about
        // decoding is a permanent audio problem however it is worded.
        let permanentWords = ["invalid", "unsupported", "decode", "decoding",
                              "malformed", "too long", "exceeds", "too large"]
        if permanentWords.contains(where: lowered.contains) {
            return .badRequest(detail.isEmpty ? "interaction_failed_\(info.code)" : detail)
        }
        // Unknown and undescribed: retryable on purpose. Under never-lose-words
        // the safe direction on a string we do not recognise is keeping the row
        // queued and recoverable, not marking it permanently failed.
        return .network("interaction_failed")
    }

    /// Extracts a short retry hint from a 429: Retry-After header or the
    /// google.rpc.RetryInfo "retryDelay": "2s" detail in the error body.
    static func retryDelaySeconds(from data: Data, headers: HTTPURLResponse) -> Double? {
        if let seconds = EngineHTTP.retryAfter(headers) {
            return seconds
        }
        guard let body = String(data: data, encoding: .utf8) else { return nil }
        if let range = body.range(of: #""retryDelay"\s*:\s*"([0-9.]+)s""#, options: .regularExpression) {
            let match = String(body[range])
            let digits = match.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber || $0 == "." })
            return Double(digits)
        }
        return nil
    }

    struct DeadlineExceeded: Error {}

    /// Races an operation against a hard wall-clock deadline.
    static func withDeadline<T: Sendable>(seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw DeadlineExceeded()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    deinit {
        session.invalidateAndCancel() // transient clients (key validation) must not leak (audit L33)
    }

    private func applyAuth(_ request: inout URLRequest) {
        // Header, never ?key= — query strings leak into logs and proxies.
        if let key = apiKey() {
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        }
    }

    // MARK: - Response parsing (pure, tested)

    static func extractText(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranscriptionError.network("unparseable_response")
        }
        if let feedback = json["promptFeedback"] as? [String: Any],
           feedback["blockReason"] != nil {
            throw TranscriptionError.safetyBlocked
        }
        guard let candidates = json["candidates"] as? [[String: Any]], let first = candidates.first else {
            throw TranscriptionError.network("no_candidates")
        }
        if let finish = first["finishReason"] as? String, finish == "SAFETY" {
            throw TranscriptionError.safetyBlocked
        }
        let parts = (first["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        let text = parts.compactMap { $0["text"] as? String }.joined()
        return text
    }

    /// The two endpoints do NOT share an error envelope, measured 2026-08-20:
    ///   :generateContent  bad key  -> {"error":{...}}
    ///   /v1beta/interactions        -> [{"error":{...}}]   (array-wrapped)
    ///   :generateContent  bad model -> {"code":404,"status":"NOT_FOUND"}
    ///   /v1beta/interactions        -> {"code":"not_found"} (String code, no status)
    /// Casting straight to [String: Any] loses the message on the array form and
    /// the user gets a bare "http_400" instead of "API key not valid".
    static func errorMessage(from data: Data) -> String? {
        let root = try? JSONSerialization.jsonObject(with: data)
        let object: [String: Any]?
        if let dict = root as? [String: Any] {
            object = dict
        } else if let array = root as? [[String: Any]] {
            object = array.first
        } else {
            object = nil
        }
        guard let error = object?["error"] as? [String: Any] else { return nil }
        return error["message"] as? String
    }
}
