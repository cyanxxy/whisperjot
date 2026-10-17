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
public actor GeminiClient {
    private let session: URLSession
    private let apiKey: @Sendable () -> String?

    public init(apiKey: @escaping @Sendable () -> String?) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false // fail fast into the retry/queue path
        config.timeoutIntervalForResource = 600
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
        let body: [String: Any] = [
            "contents": [[
                "role": "user",
                "parts": [["text": prompt]],
            ]],
            "generationConfig": [
                "temperature": 0,
                "thinkingConfig": thinkingConfig,
            ],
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
        case 500...599:
            return .unreachable
        default:
            return .rejected(Self.errorMessage(from: data))
        }
    }

    /// First model in `candidates` this key can actually reach, or nil if none.
    /// Onboarding runs this so "your key works" means the whole pipeline works,
    /// not just that the key authenticates.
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
           let delay = Self.retryDelaySeconds(from: data, headers: http), delay <= 8 {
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
        switch status {
        case 401:
            return .auth
        case 400 where info.isKeyProblem, 403 where info.isKeyProblem:
            return .auth
        case 400:
            // Permanent: malformed request — retrying is pointless.
            return .badRequest(info.message ?? "http_\(status)")
        case 403, 404:
            // Key authenticated but this model is not available to it — gated,
            // renamed, or unknown. "Fix your key" would misdirect — name the
            // model instead.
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
            if let body = String(data: data, encoding: .utf8),
               let range = body.range(of: #""quotaId"\s*:\s*"[^"]*PerDay[^"]*""#, options: .regularExpression),
               !range.isEmpty {
                return .rateLimitedDaily
            }
            return .rateLimitedTransient
        case 500...599:
            return .network("http_\(status)")
        default:
            return .network(info.message ?? "http_\(status)")
        }
    }

    /// The parts of a google.rpc error body we classify on.
    struct ErrorInfo: Equatable {
        var message: String?
        var status: String?
        /// google.rpc.ErrorInfo `reason`s from `details`.
        var reasons: [String]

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
            reasons: details.compactMap { $0["reason"] as? String }
        )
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
    ) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "input": [["type": "audio", "mime_type": mimeType, "data": audio.base64EncodedString()]],
        ]
        if let config = Self.transcriptionConfig(mode: mode, customVocabulary: customVocabulary) {
            body["generation_config"] = ["transcription_config": config]
        }
        let data = try await post(
            path: "v1beta/interactions",
            body: try JSONSerialization.data(withJSONObject: body),
            endpoint: endpoint, deadline: deadline, modelLabel: model, modelIsInPath: false
        )
        return try Self.extractInteractionText(from: data)
    }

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
    static func extractInteractionText(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranscriptionError.network("unparseable_response")
        }
        let status = json["status"] as? String ?? "missing"
        guard status == "completed" else { throw mapInteractionStatus(status, json: json) }
        guard let steps = json["steps"] as? [[String: Any]] else {
            throw TranscriptionError.network("no_steps")
        }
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
    static func mapInteractionStatus(_ status: String, json: [String: Any]) -> TranscriptionError {
        let error = json["error"] as? [String: Any]
        let detail = error?["message"] as? String ?? ""
        if status == "failed" || status == "error" {
            let lowered = detail.lowercased()
            if lowered.contains("safety") || lowered.contains("blocked") {
                return .safetyBlocked
            }
            Log.transcription.error("interactions failed: \(detail, privacy: .private)")
            if ErrorInfo(message: detail, status: nil, reasons: []).isKeyProblem {
                return .auth
            }
            let code = error?["code"].map { "\($0)".lowercased() } ?? ""
            let permanentCodes: Set<String> = ["400", "invalid_argument", "failed_precondition", "unimplemented"]
            let permanentWords = ["invalid", "unsupported", "could not decode", "cannot decode",
                                  "malformed", "too long", "exceeds"]
            if permanentCodes.contains(code) || permanentWords.contains(where: lowered.contains) {
                return .badRequest(detail.isEmpty ? "interaction_failed_\(code)" : detail)
            }
            return .network("interaction_failed")
        }
        Log.transcription.error("interactions unexpected status \(status, privacy: .public)")
        return .network("interaction_status_\(status)")
    }

    /// Extracts a short retry hint from a 429: Retry-After header or the
    /// google.rpc.RetryInfo "retryDelay": "2s" detail in the error body.
    static func retryDelaySeconds(from data: Data, headers: HTTPURLResponse) -> Double? {
        if let header = headers.value(forHTTPHeaderField: "Retry-After"), let seconds = Double(header) {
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
