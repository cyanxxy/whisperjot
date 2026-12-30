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

    public init(
        endpoint: URL = URL(string: "https://generativelanguage.googleapis.com")!,
        // PRODUCT DECISION, not a tunable default: Jot ships on
        // gemini-transcribe-1 (Stable, released 2026-12-10), Google's named
        // successor to gemini-3.5-transcribe with the same request schema.
        // Do not add automatic substitution — no other model is this product.
        // A user can still pin something else (3.5 included) in Settings → Advanced.
        transcribeModel: String = "gemini-transcribe-1"
    ) {
        self.endpoint = endpoint
        self.transcribeModel = transcribeModel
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

/// Gemini transcription client for POST /v1beta/interactions.
///
/// Checked against the docs on 2026-11-05 (the pages have moved host —
/// `ai.google.dev/gemini-api/docs/*` now redirects to `aistudio.google.com`):
///  - aistudio.google.com/api-reference/interactions-api — the `POST
///    /v1beta/interactions` surface: the seven-value `status` enum, the
///    `errors` array on the resource, and `continuation_token`.
///  - aistudio.google.com/docs/api-errors — the `snake_case` error-code
///    vocabulary and its per-code retry guidance, which `DocumentedCode`
///    mirrors.
///  - aistudio.google.com/docs/models + .../models/gemini-transcribe-1 (checked
///    2026-12-14) — the default transcription model is listed Stable.
///    .../docs/transcribe and the model page say Transcribe 1 takes the same
///    request schema as gemini-3.5-transcribe, so only the model id changed.
///  - aistudio.google.com/docs/audio — the 20 MB request ceiling enforced in
///    `AudioLimits`.
/// The Live/WebSocket dialect cites its own pages in `LiveDialect`.
public final class GeminiClient: Sendable {
    private let http: EngineHTTP
    private let apiKey: @Sendable () -> String?

    public convenience init(apiKey: @escaping @Sendable () -> String?) {
        self.init(apiKey: apiKey, protocolClasses: nil)
    }

    /// `protocolClasses` lets a test answer the requests itself.
    init(apiKey: @escaping @Sendable () -> String?, protocolClasses: [AnyClass]?) {
        self.apiKey = apiKey
        self.http = EngineHTTP(auth: { [:] }, protocolClasses: protocolClasses)
    }

    // MARK: - Calls

    // Google AI Studio API keys and ListModels, checked 2026-12-30.
    // Resolve the key once per dispatch. A key deleted while an upload was
    // waiting must stop that upload before even the audio leaves this Mac.
    private func headers() -> [String: String]? {
        guard let key = apiKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return ["x-goog-api-key": key]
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
        guard let headers = headers() else { return .rejected("Enter a Gemini API key.") }
        let url = endpoint.appendingPathComponent("v1beta/models")
            .appending(queryItems: [URLQueryItem(name: "pageSize", value: "1")])
        guard let (data, status) = await http.get(url, headers: headers) else { return .unreachable }
        switch status {
        case 200:
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  root["error"] == nil, let models = root["models"] as? [[String: Any]],
                  models.allSatisfy({ ($0["name"] as? String)?.hasPrefix("models/") == true })
            else { return .unreachable }
            return .valid
        case 401:
            return .rejected("Check your key. A new key may take a minute to activate.")
        case 408, 429, 500...599:
            return .unreachable
        default:
            return .rejected("The configured Gemini endpoint refused the key check (HTTP \(status)).")
        }
    }

    /// Only a definite refusal warrants an access warning. A timeout or
    /// throttle on models.get says nothing about inference access.
    public func modelAccessDenied(model: String, endpoint: URL) async -> Bool {
        guard let headers = headers(),
              let (_, status) = await http.get(endpoint.appendingPathComponent("v1beta/models/\(model)"),
                                               timeout: 8, headers: headers)
        else { return false }
        return status == 403 || status == 404
    }

    // MARK: - Core

    private func post(
        path: String,
        body: Data,
        endpoint: URL,
        deadline: TimeInterval,
        modelLabel: String,
        isAuthorized: @escaping @Sendable () -> Bool
    ) async throws -> Data {
        func classify(_ status: Int, _ data: Data) -> TranscriptionError {
            let info = Self.errorInfo(from: data)
            let error = Self.httpError(status: status, data: data, modelLabel: modelLabel, modelIsInPath: false, info: info)
            return Self.requestError(error, status: status, info: info)
        }
        return try await http.post(
            endpoint.appendingPathComponent(path),
            body: body, contentType: "application/json", deadline: deadline,
            label: "Gemini",
            authorization: { [self] in
                let headers = self.headers()
                guard isAuthorized() else { throw TranscriptionError.retryManually }
                guard let headers else { throw TranscriptionError.auth }
                return headers
            },
            waitsOnce: { status, data in status == 429 && classify(status, data) == .rateLimitedTransient },
            retryDelay: { response, data in Self.retryDelaySeconds(from: data, headers: response) },
            error: classify
        )
    }

    // Google AI Studio API errors, checked 2026-12-30. The shared wire
    // classification includes upstream prose. Only local guidance may
    // reach logs, History or the prompt to fix a failed Mac dictation.
    private static func requestError(_ error: TranscriptionError, status: Int, info: ErrorInfo) -> TranscriptionError {
        if error == .auth { return error }
        if status == 402 || info.requiresAccountAction { return .accountAction }
        // The shared wire classifier groups account walls with hard quota.
        // Only a daily quota may be retried automatically after midnight.
        if error == .rateLimitedDaily, DocumentedCode.matches(DocumentedCode.accountWall, info.code) {
            return .accountAction
        }
        if status == 413 || DocumentedCode.matches(["payload_too_large"], info.code) {
            return AudioLimits.unsupportedMedia("Gemini refused the size of this request.")
        }
        if status == 415 || DocumentedCode.matches(["unsupported_media_type"], info.code) {
            return AudioLimits.unsupportedMedia("Gemini does not support this recording format.")
        }
        if status == 501 || DocumentedCode.matches(["unimplemented"], info.code) {
            return AudioLimits.unsupportedMedia("This endpoint does not support the requested operation.")
        }
        switch error {
        case .badRequest:
            return .badRequest("Gemini could not process this request.")
        case .modelUnavailable(let model, _):
            return .modelUnavailable(model: model, detail: "Check the Gemini model and endpoint in Settings → Advanced.")
        case .network:
            return .network(status == 200 ? "interaction_response" : "http_\(status)")
        default:
            return error
        }
    }

    /// Shared wire classification. requestError applies the Mac retry policy
    /// and strips server details before they reach the app.
    ///
    /// The status alone lies about key problems: a bad or expired key is 400
    /// API_KEY_INVALID on this API (measured), and a blocked/suspended key is
    /// 403. Both must be `.auth` — RetryQueue keeps rows queued behind an auth
    /// wall and resumes on key change, but marks `.badRequest` rows permanently
    /// failed, and the pill only points at the key for `.auth`.
    static func httpError(status: Int, data: Data, modelLabel: String, modelIsInPath: Bool) -> TranscriptionError {
        httpError(status: status, data: data, modelLabel: modelLabel, modelIsInPath: modelIsInPath, info: errorInfo(from: data))
    }

    private static func httpError(
        status: Int, data: Data, modelLabel: String, modelIsInPath: Bool, info: ErrorInfo
    ) -> TranscriptionError {
        // A key problem outranks everything: it is the one failure whose copy
        // must point at the key, and it arrives on several statuses.
        if status == 401 || info.isKeyProblem { return .auth }
        if DocumentedCode.matches(DocumentedCode.quota, info.code) { return .rateLimitedDaily }
        if DocumentedCode.matches(DocumentedCode.throttle, info.code) { return .rateLimitedTransient }
        switch status {
        // Gemini API errors, checked 2026-12-25. Billing prerequisites
        // need account action. Unsupported operations never recover on retry.
        case 400 where DocumentedCode.matches(DocumentedCode.accountWall, info.code)
            || Self.needsAccountAction(info.message ?? "", reasons: info.reasons):
            return .rateLimitedDaily
        case 400, 501:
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
                // the copy points there, and a model/endpoint change re-drains
                // these rows. (It used to be `.network`, which
                // kept the row spinning in the retry queue forever.)
                let detail = info.message.map { "\($0) " } ?? ""
                return .modelUnavailable(
                    model: modelLabel,
                    detail: "\(detail)(HTTP \(status) from the transcription endpoint — check the model and endpoint in Settings → Advanced)"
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
            "invalid_request", "out_of_range",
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
        static let accountWall: Set<String> = ["payment_required", "permission_denied", "failed_precondition"]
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
        /// google.rpc.ErrorInfo `reason`s from `details`.
        var reasons: [String] = []
        /// The documented `snake_case` code (or the URI carrying it) when the
        /// body has one, falling back to the google.rpc status.
        var code: String = ""

        init(fault: [String: Any]?) {
            guard let fault else { return }
            self.message = fault["message"] as? String
            let details = fault["details"] as? [[String: Any]] ?? []
            self.reasons = details.compactMap { $0["reason"] as? String }
            self.code = (fault["code"] as? String) ?? (fault["status"] as? String) ?? ""
        }

        /// Reasons that mean "this key, as a key, is unusable". Matching the
        /// `API_KEY_` family covers INVALID (bad and expired), SERVICE_BLOCKED,
        /// and the HTTP_REFERRER/IP_ADDRESS/…_BLOCKED restrictions.
        static let keyReasons: Set<String> = ["CONSUMER_SUSPENDED", "SERVICE_DISABLED", "ACCESS_TOKEN_TYPE_UNSUPPORTED"]

        var rejectedCredential: Bool {
            if DocumentedCode.matches(DocumentedCode.auth, code) { return true }
            return reasons.contains { $0.hasPrefix("API_KEY_") || Self.keyReasons.contains($0) }
        }

        var isKeyProblem: Bool {
            if rejectedCredential { return true }
            // Some 400s have no Google RPC details. A reference to the key
            // in a quota, permission or model message alone is not a refusal.
            guard code.isEmpty || DocumentedCode.matches(["invalid_argument", "invalid_request", "permission_denied"], code)
            else { return false }
            let lowered = (message ?? "").lowercased().replacingOccurrences(of: "_", with: " ")
            return ["api key not valid", "invalid api key", "api key invalid", "api key is invalid",
                    "api key expired", "api key blocked", "api key is blocked", "unregistered callers"]
                .contains { lowered.contains($0) }
        }

        var requiresAccountAction: Bool {
            if DocumentedCode.matches(["payment_required", "failed_precondition", "free_tier_verification_required"], code) {
                return true
            }
            if GeminiClient.needsAccountAction("", reasons: reasons) { return true }
            guard code.isEmpty || DocumentedCode.matches(["permission_denied"], code) else { return false }
            return GeminiClient.needsAccountAction(message ?? "", reasons: [])
        }

        // A retryable or unfamiliar fault must not hide a later hard refusal.
        enum Priority: Int { case unknown, transient, permanent, limited, account, credential }

        var priority: Priority {
            if rejectedCredential { return .credential }
            if requiresAccountAction { return .account }
            if isKeyProblem || DocumentedCode.matches(DocumentedCode.quota, code) { return .limited }
            if DocumentedCode.matches(DocumentedCode.blocked, code)
                || DocumentedCode.matches(DocumentedCode.permanent, code)
                || DocumentedCode.matches(DocumentedCode.notFound, code) { return .permanent }
            if DocumentedCode.matches(DocumentedCode.throttle, code)
                || DocumentedCode.matches(DocumentedCode.retryable, code) { return .transient }
            return .unknown
        }
    }

    /// Tolerates both `{error:{...}}` (:generateContent) and `[{error:{...}}]` (interactions).
    static func errorInfo(from data: Data) -> ErrorInfo {
        let root = try? JSONSerialization.jsonObject(with: data)
        let object = (root as? [String: Any]) ?? (root as? [[String: Any]])?.first
        return interactionFault(in: object ?? [:])
    }

    /// Google AI Studio project troubleshooting, checked 2026-12-30. A
    /// restricted project needs account action. The docs list
    /// `FREE_TIER_VERIFICATION_REQUIRED` and billing-gated 403s among the
    /// reasons a key that authenticates still cannot run inference — which is
    /// also why a 200 from `models.list` is not proof the key works.
    static func needsAccountAction(_ message: String, reasons: [String]) -> Bool {
        if reasons.contains(where: { $0.contains("VERIFICATION") || $0.contains("BILLING") }) { return true }
        let lowered = message.lowercased()
        return lowered.contains("verification") || lowered.contains("verify")
            || lowered.contains("billing") || lowered.contains("free tier")
            || lowered.contains("credits") || lowered.contains("project has been denied access")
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
        languageCodes: [String] = [],
        deadline: TimeInterval,
        isAuthorized: @escaping @Sendable () -> Bool = { true }
    ) async throws -> EngineTranscript {
        // Refuse before the upload rather than after it: the audio is inlined
        // base64 in the request body, and the server's rejection costs the user
        // a full upload of a recording it was never going to accept.
        try AudioLimits.checkInlineRequest(audioBytes: audio.count, provider: .gemini)

        var body: [String: Any] = [
            // Interactions data storage guide, 2026-12-25. Every round
            // opts out of server-side interaction history.
            "store": false,
            "model": model,
            "input": [["type": "audio", "mime_type": mimeType, "data": audio.base64EncodedString()]],
        ]
        if let config = Self.transcriptionConfig(mode: mode, customVocabulary: customVocabulary, languageCodes: languageCodes) {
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
            let start = ContinuousClock.now
            if let token { body["continuation_token"] = token }
            let encoded = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
            try Self.checkRequestSize(encoded.count)
            let budget = remaining - (ContinuousClock.now - start) / .seconds(1)
            guard budget > 0 else { throw TranscriptionError.timeout }
            let data = try await post(
                path: "v1beta/interactions", body: encoded, endpoint: endpoint,
                deadline: budget, modelLabel: model, isAuthorized: isAuthorized
            )
            do {
                return try Self.parseInteraction(from: data, modelLabel: model)
            } catch let error as TranscriptionError {
                throw Self.requestError(error, status: 200, info: Self.errorInfo(from: data))
            }
        }
    }

    // Google AI Studio audio guide, checked 2026-12-30. Its 20 MB ceiling
    // includes the entire envelope, even an opaque continuation token.
    static func checkRequestSize(_ bytes: Int) throws {
        if let ceiling = AudioLimits.requestCeilingBytes(.gemini), bytes > ceiling {
            throw AudioLimits.unsupportedMedia("This Gemini request exceeds the 20 MB limit.")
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
        deadline: TimeInterval,
        maxRounds: Int = maxContinuations,
        clock: () -> ContinuousClock.Instant = { .now },
        send: (_ continuationToken: String?, _ remaining: TimeInterval) async throws -> InteractionResponse
    ) async throws -> EngineTranscript {
        let started = clock()
        var transcript = ""
        var token: String?
        func hasWords() -> Bool {
            !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        // Swift ContinuousClock and Task.checkCancellation (2026-12-28).
        // One budget across rounds, independent of wall-clock changes.
        for round in 0...maxRounds {
            try Task.checkCancellation()
            let remaining = deadline - (clock() - started) / .seconds(1)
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
                guard (clock() - started) / .seconds(1) < deadline else {
                    throw TranscriptionError.timeout
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                // A failure on a CONTINUATION must not cost the user the part
                // that already arrived.
                if hasWords() {
                    Log.transcription.error("interactions continuation failed — keeping \(transcript.count) chars")
                    return EngineTranscript(text: transcript, isPartial: true)
                }
                throw error
            }
            // A transport may return buffered data after Esc.
            try Task.checkCancellation()
            if let last = transcript.last, let first = response.text.first,
               last.isLetter, first.isLetter, last.isASCII, first.isASCII {
                transcript += " "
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
    /// NEVER send `language_codes` in smart mode. VERIFIED 2026-08-20 against the live API:
    /// sending {"mode":"smart","language_codes":["en-US"]} returns VERBATIM output
    /// with HTTP 200 and no error — smart mode is silently disabled and there is
    /// no runtime signal whatsoever. (The published example pairs them, which is
    /// how this would have shipped.) `custom_vocabulary` is safe to combine.
    /// TranscriptionConfigTests pins this; a comment alone cannot defend it.
    /// Word for word there is nothing to disable, and the field is a documented
    /// hint: an array of BCP-47 codes (docs/transcribe, read 2026-12-25).
    static func transcriptionConfig(
        mode: TranscriptionMode, customVocabulary: [String], languageCodes: [String] = []
    ) -> [String: Any]? {
        switch mode {
        case .verbatim:
            // Server default. Omitting the field is byte-identical to sending it.
            var config: [String: Any] = [:]
            if !customVocabulary.isEmpty { config["custom_vocabulary"] = customVocabulary }
            let locales = SpokenLanguages.geminiLocales(languageCodes)
            if !locales.isEmpty { config["language_codes"] = locales }
            return config.isEmpty ? nil : config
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
        let token = (json["continuation_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        switch InteractionStatus(rawValue: raw) {
        case .completed:
            return try InteractionResponse(text: interactionText(in: json), continuationToken: nil)

        case .incomplete:
            let text = try interactionText(in: json)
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
            let text = try interactionText(in: json)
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
    // Google AI Studio Interactions TextContent, 2026-12-30. Never turn
    // a malformed part into silence or deliver its prefix as complete.
    static func interactionText(in json: [String: Any]) throws -> String {
        guard let steps = json["steps"] as? [[String: Any]] else { throw TranscriptionError.network("no_steps") }
        let invalid = TranscriptionError.network("invalid_output")
        var text = ""
        for step in steps {
            guard let type = step["type"] as? String else { throw invalid }
            guard type == "model_output" else { continue }
            guard let parts = step["content"] as? [[String: Any]] else { throw invalid }
            for part in parts {
                guard let kind = part["type"] as? String else { throw invalid }
                guard kind == "text" else { continue }
                guard let value = part["text"] as? String else { throw invalid }
                text += value
            }
        }
        return text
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
        var faults = (json["errors"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        if let error = json["error"] as? [String: Any] { faults.append(error) }
        return faults.map { ErrorInfo(fault: $0) }
            .max { $0.priority.rawValue < $1.priority.rawValue } ?? ErrorInfo(fault: nil)
    }

    static func mapInteractionStatus(
        _ status: String, json: [String: Any], modelLabel: String = ""
    ) -> TranscriptionError {
        guard status == "failed" || status == "error" || status == "cancelled" else {
            Log.transcription.error("Gemini returned an unfamiliar interaction status")
            return .network("interaction_status_\(status)")
        }
        let info = interactionFault(in: json)
        let detail = info.message ?? ""

        // The documented code is the authority; the message substrings below
        // only cover bodies that arrive without one.
        if info.isKeyProblem { return .auth }
        if let documented = documentedError(info, modelLabel: modelLabel) { return documented }
        let lowered = detail.lowercased()
        if lowered.contains("safety") || lowered.contains("blocked") {
            return .safetyBlocked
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

    // MARK: - Response parsing (pure, tested)

    static func errorMessage(from data: Data) -> String? {
        errorInfo(from: data).message
    }
}
