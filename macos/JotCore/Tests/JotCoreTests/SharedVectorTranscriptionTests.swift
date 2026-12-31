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

import XCTest
@testable import JotCore

/// The transcription client's pure parts, and the coordinator's failure
/// mapping, as shared vectors.
final class SharedVectorTranscriptionTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // A model pinned on the developer's machine must not leak into the vectors.
        for provider in SettingsStore.TranscriptionProvider.allCases {
            UserDefaults.standard.removeObject(forKey: SettingsStore.modelOverrideKey(provider))
        }
    }

    /// A `TranscriptionError` as data: `kind` is the case name.
    struct ErrorVector: Codable, Equatable {
        var kind: String
        var detail: String?
        var model: String?

        init(_ error: TranscriptionError) {
            switch error {
            case .offline: kind = "offline"
            case .network(let d): kind = "network"; detail = d
            case .badRequest(let d): kind = "badRequest"; detail = d
            case .auth: kind = "auth"
            case .modelUnavailable(let m, let d): kind = "modelUnavailable"; model = m; detail = d
            case .rateLimitedDaily: kind = "rateLimitedDaily"
            case .rateLimitedTransient: kind = "rateLimitedTransient"
            case .accountAction: kind = "accountAction"
            case .openRouterLimit: kind = "openRouterLimit"
            case .retryAfter: kind = "retryAfter"
            case .retryManually: kind = "retryManually"
            case .timeout: kind = "timeout"
            case .localModel(let d): kind = "localModel"; detail = d
            case .emptyTranscript, .untranscribedSpeech: kind = "emptyTranscript"
            case .safetyBlocked: kind = "safetyBlocked"
            // The speech detector's verdict, never a response's: no parser
            // can produce it, so it appears in no parser's vector.
            case .noSpeech: kind = "noSpeech"
            }
        }
    }

    /// The text a parser returned, or the error it threw.
    struct ParseVector: Codable, Equatable {
        var body: String
        var text: String?
        var error: ErrorVector?

        init(body: String, _ parse: (Data) throws -> String) {
            self.body = body
            do {
                text = try parse(Data(body.utf8))
            } catch {
                self.error = ErrorVector(error as? TranscriptionError ?? .network("not a TranscriptionError"))
            }
        }
    }

    // MARK: - The GGUF model catalog

    /// Every pinned model, as data. Both apps download from these exact
    /// files, so a pin that drifts between them means one platform fetching
    /// a model the other has never run — and a digest mismatch on a user's
    /// machine after a gigabyte.
    struct CatalogVector: Codable, Equatable {
        struct Entry: Codable, Equatable {
            var id: String
            var repository: String
            var revision: String
            var filename: String
            var bytes: Int64
            var sha256: String
            var architecture: String
            var languages: [String]
            var licence: String
        }

        var models: [Entry]
    }

    func testGGUFCatalogVectorMatchesSwift() throws {
        let vector = CatalogVector(
            models: GGUFCatalog.all.map {
                .init(
                    id: $0.id, repository: $0.repository, revision: $0.revision,
                    filename: $0.filename, bytes: $0.bytes, sha256: $0.sha256,
                    architecture: $0.architecture, languages: $0.languages, licence: $0.licence
                )
            }
        )
        try SharedVectors.check("gguf-catalog.json", generated: vector)
    }

    // MARK: - Timeout policy

    struct TimeoutVector: Codable, Equatable {
        struct Deadline: Codable, Equatable { var audioSeconds: Double; var deadlineSeconds: Double }
        var liveFinal: Double
        var connect: Double
        var timeToFirstByte: Double
        var interChunkStall: Double
        var slowStateUI: Double
        var overallDeadline: [Deadline]
    }

    func testTimeoutPolicyVectorMatchesSwift() throws {
        let vector = TimeoutVector(
            liveFinal: TimeoutPolicy.liveFinal, connect: TimeoutPolicy.connect,
            timeToFirstByte: TimeoutPolicy.timeToFirstByte, interChunkStall: TimeoutPolicy.interChunkStall,
            slowStateUI: TimeoutPolicy.slowStateUI,
            overallDeadline: [0, 0.5, 5, 30, 60, 420, 600].map {
                .init(audioSeconds: $0, deadlineSeconds: TimeoutPolicy.overallDeadline(audioDuration: $0))
            }
        )
        try SharedVectors.check("timeout-policy.json", generated: vector)
    }

    // MARK: - Failure mapping (through the real coordinator)

    struct FailureVector: Codable, Equatable {
        struct Case: Codable, Equatable {
            var error: ErrorVector
            var state: String
            var errorCode: String?
            var errorMessage: String?
        }
        var cases: [Case]
    }

    static let failureErrors: [TranscriptionError] = [
        .offline, .network("connection reset"), .badRequest("malformed request"), .auth,
        .modelUnavailable(model: "gemini-x", detail: "models/gemini-x is not found"),
        .modelUnavailable(model: "gemini-x", detail: nil), .rateLimitedDaily, .rateLimitedTransient,
        .accountAction, .retryManually, .timeout, .localModel("model failed to load"), .emptyTranscript, .safetyBlocked, .noSpeech,
    ]

    /// Drives each error through `DictationCoordinator.failTranscription`, so the
    /// vector is what macOS actually writes to meta.json, not a copy of the switch.
    @MainActor
    func testFailureMappingVectorMatchesSwift() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("shared-vectors-\(UUID().uuidString)", isDirectory: true)
        FileLayout.overrideRoot = sandbox
        defer {
            FileLayout.overrideRoot = nil
            try? FileManager.default.removeItem(at: sandbox)
        }

        var cases: [FailureVector.Case] = []
        for error in Self.failureErrors {
            var transcription = DictationCoordinatorTests.FakeTranscription()
            transcription.result = .failure(error)
            let capture = DictationCoordinatorTests.FakeCapture()
            let coordinator = DictationCoordinator(
                audioFactory: { capture },
                transcription: transcription,
                insertion: DictationCoordinatorTests.FakeInserter(),
                noiseHandlingEnabled: { false },
                secureInputActive: { false }
            )
            var last: SessionMeta?
            coordinator.onSessionUpdate = { meta, _ in last = meta }
            coordinator.handle(.begin)
            for _ in 0..<8 { await Task.yield() }
            coordinator.handle(.finalize)
            for _ in 0..<500 where !coordinator.state.isTerminal {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertTrue(coordinator.state.isTerminal, "\(error) never settled")
            cases.append(.init(
                error: ErrorVector(error),
                state: SharedVectorSessionTests.name(of: coordinator.state),
                errorCode: last?.errorCode,
                errorMessage: last?.errorMessage
            ))
        }
        try SharedVectors.check("failure-mapping.json", generated: FailureVector(cases: cases))
    }

    // MARK: - Gemini: responses and errors

    struct GeminiErrorsVector: Codable, Equatable {
        struct HTTPCase: Codable, Equatable {
            var status: Int
            var body: String
            var modelIsInPath: Bool
            var modelLabel: String
            var error: ErrorVector
        }
        struct StatusCase: Codable, Equatable { var status: String; var body: String; var error: ErrorVector }
        struct MessageCase: Codable, Equatable { var body: String; var message: String? }
        struct DelayCase: Codable, Equatable { var body: String; var retryAfter: String?; var seconds: Double? }
        /// Text AND continuation token, so the two statuses that carry usable
        /// words — `incomplete` and `requires_continuation` — are pinned on
        /// both platforms rather than being re-derived by hand.
        struct ResponseCase: Codable, Equatable {
            var body: String
            var text: String?
            var continuationToken: String?
            var error: ErrorVector?

            init(body: String, modelLabel: String) {
                self.body = body
                do {
                    let parsed = try GeminiClient.parseInteraction(from: Data(body.utf8), modelLabel: modelLabel)
                    text = parsed.text
                    continuationToken = parsed.continuationToken
                } catch {
                    self.error = ErrorVector(error as? TranscriptionError ?? .network("not a TranscriptionError"))
                }
            }
        }
        var httpErrors: [HTTPCase]
        var interactionStatuses: [StatusCase]
        var extractText: [ParseVector]
        var extractInteractionText: [ParseVector]
        var interactionResponses: [ResponseCase]
        var errorMessage: [MessageCase]
        var retryDelay: [DelayCase]
    }

    static let invalidKey = """
    {"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID","domain":"googleapis.com"}]}}
    """

    static let httpInputs: [(Int, String, Bool)] = [
        (429, #"{"error":{"code":"rate_limit_exceeded","message":"Too many requests for this API key"}}"#, false),
        (429, #"{"error":{"code":"quota_exceeded","message":"Limit for this API key"}}"#, false),
        (400, #"{"error":{"code":"failed_precondition"}}"#, false),
        (400, #"{"error":{"code":"failed_precondition","message":"Enable billing"}}"#, false),
        (403, #"{"error":{"code":"authentication","message":"Invalid credentials"}}"#, false),
        (501, #"{"error":{"code":"unimplemented"}}"#, false),
        (400, #"{"error":{"code":400,"status":"FAILED_PRECONDITION"}}"#, false),
        (400, invalidKey, true),
        (400, "[\(invalidKey)]", false),
        (400, #"{"error":{"code":400,"message":"API key expired. Please renew the API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#, true),
        (400, #"[{"error":{"code":"invalid_argument","message":"API key not valid."}}]"#, false),
        (403, #"{"error":{"code":403,"message":"Requests to this API are blocked.","status":"PERMISSION_DENIED","details":[{"reason":"API_KEY_SERVICE_BLOCKED"}]}}"#, true),
        (403, #"{"error":{"code":403,"message":"Requests to this API are blocked.","status":"PERMISSION_DENIED","details":[{"reason":"API_KEY_SERVICE_BLOCKED"}]}}"#, false),
        (403, #"{"error":{"code":403,"message":"Permission denied: Consumer 'api_key:x' has been suspended.","details":[{"reason":"CONSUMER_SUSPENDED"}]}}"#, true),
        (403, #"{"error":{"code":403,"message":"Method doesn't allow unregistered callers (callers without established identity). Please use API Key or other form of API consumer identity to call this API.","status":"PERMISSION_DENIED"}}"#, true),
        (400, #"{"error":{"code":400,"message":"Invalid value at 'contents[0]'","status":"INVALID_ARGUMENT"}}"#, true),
        (400, "not json", true),
        (404, #"{"error":{"code":404,"message":"models/x is not found","status":"NOT_FOUND"}}"#, true),
        (403, #"{"error":{"code":403,"message":"The caller does not have permission","status":"PERMISSION_DENIED"}}"#, true),
        (404, #"{"error":{"code":"not_found","message":"Not found."}}"#, false),
        (404, #"{"code":404,"status":"NOT_FOUND"}"#, false),
        (401, "", true),
        (503, #"{"error":{"code":503,"message":"overloaded"}}"#, true),
        (500, "", false),
        (429, #"{"error":{"code":429,"details":[{"violations":[{"quotaId":"GenerateRequestsPerDayPerProjectPerModel-FreeTier"}]}]}}"#, true),
        (429, #"{"error":{"code":429,"details":[{"violations":[{"quotaId":"GenerateRequestsPerMinutePerProjectPerModel"}]}]}}"#, true),
        (429, "", true),
        (418, #"{"error":{"message":"I'm a teapot"}}"#, true),
        (418, "", true),
        // Out of credits: "Don't retry: the request won't succeed until credits
        // are added" (docs/api-errors). This used to land in the retryable
        // default arm and re-upload on every drain.
        (402, #"{"error":{"code":"payment_required","message":"You've run out of credits."}}"#, false),
        (402, "", false),
        // Too large / unsupported: the same bytes fail every time.
        (413, #"{"error":{"code":"payload_too_large","message":"Request payload size exceeds the limit."}}"#, false),
        (415, #"{"error":{"code":"unsupported_media_type","message":"Unsupported audio format."}}"#, false),
        (422, #"{"error":{"message":"Unprocessable."}}"#, false),
        (416, #"{"error":{"code":"out_of_range","message":"Value out of range."}}"#, false),
        // The documented 429 split, which does not depend on quotaId.
        (429, #"{"error":{"code":"quota_exceeded","message":"Quota exceeded for the day."}}"#, false),
        (429, #"{"error":{"code":"rate_limit_exceeded","message":"Too many requests."}}"#, false),
        (429, #"{"error":{"code":429,"message":"Requests per day limit reached."}}"#, false),
        // An unlisted status classified by the body's own documented code.
        (451, #"{"error":{"code":"service_unavailable","message":"Try later."}}"#, false),
        (451, #"{"error":{"code":"invalid_request","message":"Bad field."}}"#, false),
    ]

    static let statusInputs: [(String, String)] = [
        ("failed", #"{"error":{"message":"Response blocked by safety filters"}}"#),
        ("failed", "{}"),
        ("failed", #"{"error":{"code":"invalid_argument","message":"Audio could not be decoded."}}"#),
        ("failed", #"{"error":{"message":"API key not valid."}}"#),
        ("failed", #"{"error":{"message":"Internal error, please try again."}}"#),
        ("error", #"{"error":{"code":400}}"#),
        ("error", #"{"error":{"code":503,"message":"Backend unavailable"}}"#),
        ("failed", #"{"error":{"message":"Audio is too long for this model."}}"#),
        ("queued", "{}"),
        ("cancelled", #"{"error":{"message":"invalid"}}"#),
        // The Interaction RESOURCE records faults in `errors` (plural array,
        // `code` a URI). Reading only the singular `error` left every one of
        // these detail-less, and therefore retryable forever.
        ("failed", #"{"errors":[{"code":"https://ai.google.dev/errors/invalid_request","message":"Audio could not be decoded."}]}"#),
        ("failed", #"{"errors":[{"code":"authentication","message":"API key not valid."}]}"#),
        ("failed", #"{"errors":[{"code":"payment_required","message":"Out of credits."}]}"#),
        ("failed", #"{"errors":[{"code":"prohibited_content","message":"Generation stopped."}]}"#),
        // "blocklist" contains neither "safety" nor "blocked" — the old
        // substring match missed every documented blocked code.
        ("failed", #"{"errors":[{"code":"blocklist","message":"Generation stopped."}]}"#),
        ("failed", #"{"errors":[{"code":"quota_exceeded","message":"Daily quota spent."}]}"#),
        ("failed", #"{"errors":[{"code":"model_not_found","message":"No such model."}]}"#),
        ("failed", #"{"errors":[{"code":"api_error","message":"Internal."}]}"#),
        // Several faults: the first is the one classified.
        ("failed", #"{"errors":[{"code":"invalid_request","message":"Bad input."},{"code":"api_error","message":"later"}]}"#),
        ("failed", #"{"errors":[]}"#),
        // Documented statuses that are not failures and must stay retryable.
        ("in_progress", "{}"),
        ("requires_action", "{}"),
    ]

    static let textBodies = [
        #"{"candidates":[{"content":{"parts":[{"text":"Hello "},{"text":"there."}]},"finishReason":"STOP"}]}"#,
        #"{"promptFeedback":{"blockReason":"SAFETY"}}"#,
        #"{"candidates":[{"content":{"parts":[{"text":"x"}]},"finishReason":"SAFETY"}]}"#,
        #"{"candidates":[]}"#, "{}", "garbage", "[1,2]",
        #"{"candidates":[{"content":{"parts":[]},"finishReason":"STOP"}]}"#,
        #"{"candidates":[{"finishReason":"STOP"}]}"#,
    ]

    static let interactionBodies = [
        #"{"id":"interaction-1","model":"gemini-transcribe-1","status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"Let's meet at 2pm."}]}],"usage":{"total_input_tokens":268}}"#,
        #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"one "},{"type":"text","text":"two "}]},{"type":"model_output","content":[{"type":"text","text":"three"}]}]}"#,
        #"{"status":"completed","steps":[{"type":"tool_use","content":[{"type":"text","text":"SHOULD NOT APPEAR"}]},{"type":"model_output","content":[{"type":"text","text":"kept"}]}]}"#,
        #"{"status":"completed","steps":[{"type":"model_output","content":[]}]}"#,
        #"{"status":"queued","steps":[]}"#,
        #"{"status":"completed"}"#,
        #"{"status":"failed","error":{"message":"Response blocked by safety filters"}}"#,
        "{}", "garbage",
        // `incomplete` is "completed, but contains incomplete results (e.g.
        // hitting max_tokens)" — the words are real. Discarding them lost a
        // transcript the server had already produced.
        #"{"status":"incomplete","steps":[{"type":"model_output","content":[{"type":"text","text":"the first half"}]}]}"#,
        #"{"status":"incomplete","steps":[]}"#,
        // Resumable: text so far plus the token to ask for the rest.
        #"{"status":"requires_continuation","continuation_token":"tok-1","steps":[{"type":"model_output","content":[{"type":"text","text":"part one "}]}]}"#,
        // Resumable with nothing to resume from: salvage the text.
        #"{"status":"requires_continuation","steps":[{"type":"model_output","content":[{"type":"text","text":"only this"}]}]}"#,
        #"{"status":"requires_continuation","steps":[]}"#,
        #"{"status":"in_progress","steps":[]}"#,
        #"{"status":"failed","errors":[{"code":"invalid_request","message":"Audio could not be decoded."}]}"#,
    ]

    static let messageBodies = [
        #"[{"error":{"code":400,"message":"API key not valid."}}]"#,
        #"{"error":{"code":400,"message":"API key not valid."}}"#,
        #"{"error":{"code":"not_found","message":"Model 'x' not found."}}"#,
        #"{"code":404,"status":"NOT_FOUND"}"#, "", "[]",
    ]

    static let delayInputs: [(String, String?)] = [
        (#"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"2s"}]}}"#, nil),
        (#"{"error":{"details":[{"retryDelay": "1.5s"}]}}"#, nil),
        ("", "3"),
        (#"{"error":{"details":[{"retryDelay":"9s"}]}}"#, "4"),
        ("{}", nil),
        // Only whole delay-seconds are a header both apps read; .NET parses
        // nothing else there, so a fraction or a date falls to the body.
        (#"{"error":{"details":[{"retryDelay":"2s"}]}}"#, "1.5"),
        ("{}", "Wed, 21 Oct 2026 07:28:00 GMT"),
    ]

    func testGeminiErrorsVectorMatchesSwift() throws {
        let label = GeminiConfig().transcribeModel
        let vector = GeminiErrorsVector(
            httpErrors: Self.httpInputs.map { status, body, inPath in
                .init(status: status, body: body, modelIsInPath: inPath, modelLabel: label,
                      error: ErrorVector(GeminiClient.httpError(status: status, data: Data(body.utf8), modelLabel: label, modelIsInPath: inPath)))
            },
            interactionStatuses: Self.statusInputs.map { status, body in
                let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:]
                return .init(status: status, body: body,
                             error: ErrorVector(GeminiClient.mapInteractionStatus(status, json: json, modelLabel: label)))
            },
            extractText: Self.textBodies.map { ParseVector(body: $0, GeminiClient.extractText(from:)) },
            extractInteractionText: Self.interactionBodies.map { body in
                ParseVector(body: body) { try GeminiClient.parseInteraction(from: $0).text }
            },
            interactionResponses: Self.interactionBodies.map { .init(body: $0, modelLabel: label) },
            errorMessage: Self.messageBodies.map { .init(body: $0, message: GeminiClient.errorMessage(from: Data($0.utf8))) },
            retryDelay: try Self.delayInputs.map { body, header in
                let url = try XCTUnwrap(URL(string: "https://example.com"))
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: url, statusCode: 429, httpVersion: nil,
                    headerFields: header.map { ["Retry-After": $0] } ?? [:]
                ))
                return .init(body: body, retryAfter: header,
                             seconds: GeminiClient.retryDelaySeconds(from: Data(body.utf8), headers: response))
            }
        )
        try SharedVectors.check("gemini-errors.json", generated: vector)
    }

    // MARK: - Gemini: the transcription config

    struct TranscriptionConfigVector: Codable, Equatable {
        struct Config: Codable, Equatable {
            var mode: String?
            var custom_vocabulary: [String]?
            var language_codes: [String]?
        }
        struct Case: Codable, Equatable { var mode: String; var vocabulary: [String]; var languages: [String]; var config: Config? }
        var cases: [Case]
    }

    func testTranscriptionConfigVectorMatchesSwift() throws {
        var cases: [TranscriptionConfigVector.Case] = []
        for mode in GeminiClient.TranscriptionMode.allCases {
            for (vocabulary, languages) in [([], []), (["Spanner"], []), (["Ammaar", "Kubernetes"], ["en", "fa"]), ([], ["en"]), ([], ["zh", "tl", "no", "cy", "si", "ta", "ur"])] {
                let config = GeminiClient.transcriptionConfig(mode: mode, customVocabulary: vocabulary, languageCodes: languages)
                // The landmine: language_codes silently disables smart mode.
                if mode == .smart { XCTAssertNil(config?["language_codes"]) }
                cases.append(.init(
                    mode: mode.rawValue, vocabulary: vocabulary, languages: languages,
                    config: config.map {
                        .init(mode: $0["mode"] as? String, custom_vocabulary: $0["custom_vocabulary"] as? [String],
                              language_codes: $0["language_codes"] as? [String])
                    }
                ))
            }
        }
        try SharedVectors.check("gemini-transcription-config.json", generated: TranscriptionConfigVector(cases: cases))
    }

    // MARK: - OpenAI

    struct OpenAIVector: Codable, Equatable {
        struct Field: Codable, Equatable { var name: String; var value: String }
        struct FieldsCase: Codable, Equatable { var keywords: [String]; var fields: [Field] }
        struct HTTPCase: Codable, Equatable { var status: Int; var body: String; var error: ErrorVector }
        var defaultModel: String
        var maxKeywords: Int
        var formFields: [FieldsCase]
        var httpErrors: [HTTPCase]
        var extractText: [ParseVector]
    }

    static let openAIKeywords: [[String]] = [[], ["AC-42", "a<b", "two\nlines"], ["x>y", "carriage\rreturn", "Kubernetes", "gRPC"]]

    static let openAIErrors: [(Int, String)] = [
        (429, #"{"error":{"type":"insufficient_quota","code":"credit_balance_exhausted"}}"#),
        (429, #"{"error":{"type":"insufficient_quota","code":null}}"#),
        (429, #"{"error":{"type":"rate_limit_error","code":"project_spend_limit_exceeded"}}"#),
        (429, #"{"error":{"type":"rate_limit_error","code":"slow_down"}}"#),
        (401, ""), (403, ""),
        (400, #"{"error":{"message":"bad keyword"}}"#), (400, ""), (413, ""), (415, #"{"error":{"message":"unsupported"}}"#), (422, ""),
        (404, #"{"error":{"message":"The model does not exist"}}"#), (404, ""),
        (500, ""), (502, #"{"error":{"message":"bad gateway"}}"#), (418, #"{"error":{"message":"teapot"}}"#), (418, "x"),
    ]

    func testOpenAIVectorMatchesSwift() throws {
        let vector = OpenAIVector(
            defaultModel: OpenAI.defaultModel,
            maxKeywords: OpenAI.maxKeywords,
            // The last case is past the cap, as Grok's is: an uncapped port
            // sends every Dictionary term, and one bad term costs two uploads.
            formFields: (Self.openAIKeywords + [Array(repeating: "a", count: 150)]).map { keywords in
                .init(keywords: keywords, fields: OpenAI.formFields(keywords: keywords).map { .init(name: $0.name, value: $0.value) })
            },
            httpErrors: Self.openAIErrors.map { status, body in
                .init(status: status, body: body, error: ErrorVector(OpenAI.httpError(status: status, data: Data(body.utf8))))
            },
            extractText: [#"{"text":"Hi there."}"#, #"{"text":""}"#, #"{"nottext":1}"#, "garbage"].map {
                ParseVector(body: $0, OpenAI.extractText(from:))
            }
        )
        try SharedVectors.check("openai.json", generated: vector)
    }

    // MARK: - OpenRouter

    struct OpenRouterVector: Codable, Equatable {
        struct Field: Codable, Equatable { var name: String; var value: String }
        struct FieldsCase: Codable, Equatable { var keywords: [String]; var fields: [Field] }
        struct ModelCase: Codable, Equatable { var name: String; var problem: String? }
        struct HTTPCase: Codable, Equatable { var status: Int; var body: String; var error: ErrorVector }
        struct RefusalCase: Codable, Equatable { var error: ErrorVector; var refusesKeyterms: Bool; var maySurfaceKeyterms: Bool }
        struct FormatCase: Codable, Equatable { var model: String; var wav: Bool }
        struct CatalogEntry: Codable, Equatable { var id: String; var name: String }
        struct CatalogCase: Codable, Equatable { var body: String; var models: [CatalogEntry] }
        struct WaitCase: Codable, Equatable { var status: Int; var body: String; var waits: Bool }
        var defaultModel: String
        var maxKeyterms: Int
        var formFields: [FieldsCase]
        var modelNames: [ModelCase]
        var httpErrors: [HTTPCase]
        var retryAfterWaits: [WaitCase]
        var keytermRefusals: [RefusalCase]
        var formats: [FormatCase]
        var catalog: [CatalogCase]
        var extractText: [ParseVector]
    }

    /// The 402 the limits page shows for the in-flight budget (as of 2026-11-16).
    static let openRouterInFlight = #"{"error":{"code":402,"message":"This request would exceed your available credits given your current in-flight requests.","metadata":{"reason":"in_flight_budget_exhausted","limit_source":"openrouter_in_flight_budget"}}}"#

    func testOpenRouterVectorMatchesSwift() throws {
        let model = OpenRouter.defaultModel
        let vector = OpenRouterVector(
            defaultModel: model,
            maxKeyterms: OpenRouter.maxKeyterms,
            formFields: ([[], ["Jot", "AC-42", "two\nlines", "carriage\rreturn", "café", "👩‍👩‍👧‍👦 family"],
                          [String(repeating: "x", count: 100), String(repeating: "x", count: 101),
                           String(repeating: "é", count: 100), String(repeating: "👍", count: 101),
                           // Under 100 as the user sees them, over 100 UTF-16 units.
                           String(repeating: "👍", count: 50), String(repeating: "👍", count: 51),
                           String(repeating: "e\u{301}", count: 50), String(repeating: "e\u{301}", count: 51)],
                          Array(repeating: "a", count: 150)]).map { keywords in
                .init(keywords: keywords, fields: OpenRouter.formFields(model: model, keywords: keywords)
                    .map { .init(name: $0.name, value: $0.value) })
            },
            modelNames: ["openai/whisper-1", "qwen/qwen3-asr-1.7b:free", " google/chirp-3 ", "", "whisper-1", "openai/",
                         "/whisper-1", "a/b/c", "openai/whisper 1", "openai/whisper?x", "vendor/Résumé"]
                .map { .init(name: $0, problem: OpenRouter.modelProblem($0)) },
            httpErrors: [
                (401, #"{"error":{"message":"User not found.","code":401}}"#), (402, #"{"error":{"message":"Insufficient credits","code":402}}"#),
                (402, Self.openRouterInFlight),
                (402, #"{"error":{"code":402,"message":"This request costs more than your in-flight budget.","metadata":{"reason":"weight_exceeds_budget","limit_source":"openrouter_credits"}}}"#),
                // The reason decides, whatever source it comes tagged with: no wait fits it.
                (402, #"{"error":{"code":402,"message":"This request costs more than your in-flight budget.","metadata":{"reason":"weight_exceeds_budget","limit_source":"openrouter_in_flight_budget"}}}"#),
                (402, #"{"error":{"code":402,"message":"Key limit reached","metadata":{"limit_source":"openrouter_key_limit"}}}"#),
                (403, #"{"error":{"code":403,"message":"Budget limit exceeded (weekly limit).","metadata":{"limit_source":"openrouter_guardrail_budget"}}}"#),
                (403, #"{"error":{"code":403,"message":"Workspace budget exceeded","metadata":{"limit_source":"openrouter_workspace_budget"}}}"#),
                (403, #"{"error":{"code":403,"message":"Key limit exceeded","metadata":{"limit_source":"openrouter_key_limit"}}}"#),
                (403, #"{"error":{"code":403,"message":"Request blocked: prompt injection patterns detected","metadata":{"patterns":["x"]}}}"#),
                (403, #"{"error":{"message":"Key limit exceeded","code":403}}"#), (403, ""),
                (400, #"{"error":{"message":"cannot use keyterms","code":400}}"#), (400, ""), (413, ""), (422, ""),
                // Both as the live API words them (2026-12-04).
                (400, #"{"error":{"message":"The selected model does not support keyterms. Remove the field or choose a model whose provider supports it.","code":400},"user_id":"user_x"}"#),
                (400, #"{"error":{"message":"Model \#(model) does not exist","code":400}}"#),
                // Another slug, or something else that does not exist, is not this model missing.
                (400, #"{"error":{"message":"Model nobody/nothing does not exist","code":400}}"#),
                (404, #"{"error":{"message":"Not Found","code":404}}"#), (404, ""), (408, ""), (429, ""),
                (503, #"{"error":{"message":"There is no available model provider that meets your routing requirements","code":503}}"#),
                (503, #"{"error":{"message":"Service temporarily unavailable","code":503}}"#),
                (503, ""), (502, #"{"error":{"message":"bad gateway","code":502}}"#), (524, ""), (529, ""),
                (418, #"{"error":{"message":"teapot","code":418}}"#), (418, "x"),
            ].map { status, body in
                .init(status: status, body: body, error: ErrorVector(OpenRouter.httpError(status: status, data: Data(body.utf8), model: model)))
            },
            retryAfterWaits: [
                (402, Self.openRouterInFlight), (402, #"{"error":{"message":"Insufficient credits","code":402}}"#),
                (402, ""), (429, ""), (429, #"{"error":{"message":"Rate limit exceeded","code":429}}"#),
                (403, #"{"error":{"metadata":{"limit_source":"openrouter_in_flight_budget"}}}"#), (503, ""),
                (402, #"{"error":{"code":402,"message":"This request costs more than your in-flight budget.","metadata":{"reason":"weight_exceeds_budget","limit_source":"openrouter_in_flight_budget"}}}"#),
            ].map { status, body in
                .init(status: status, body: body, waits: OpenRouter.waitsForRetryAfter(status: status, data: Data(body.utf8)))
            },
            keytermRefusals: [
                TranscriptionError.badRequest("Model cannot use Keyterms"), .badRequest("unsupported format"),
                .badRequest("The selected model does not support keyterms. Remove the field or choose a model whose provider supports it."),
                .badRequest("HTTP 400: Invalid request."),
                .modelUnavailable(model: "keyterms/x", detail: "keyterms"), .network("keyterms"),
                .network("http_502"), .network("http_503"), .badRequest("http_502"),
            ].map {
                .init(
                    error: ErrorVector($0), refusesKeyterms: OpenRouter.refusesKeyterms($0),
                    maySurfaceKeyterms: OpenRouter.maySurfaceKeyterms($0)
                )
            },
            formats: ["microsoft/mai-transcribe-2.5", "microsoft/mai-transcribe-2", model, "openai/whisper-1",
                      "meta/muse-voice-transcribe-1.0", "qwen/qwen3-asr-0.6b", "google/chirp-3", "googleish/x"]
                .map { .init(model: $0, wav: OpenRouter.sendsWAV(model: $0)) },
            // The order is pinned too: both pickers list the same models in the same order.
            catalog: [
                // The names are made up to pin the order; the ids are the offered ones among others.
                #"{"data":[{"id":"openai/whisper-1","name":"OpenAI: Whisper"},{"id":"google/gemini-3.5-transcribe"},{"id":"bare"},{"name":"no id"},"#
                    + #"{"id":"openai/gpt-transcribe","name":"Whisper 10"},{"id":"meta/muse-voice-transcribe-1.0","name":"Whisper 9"},"#
                    + #"{"id":"x-ai/grok-stt-2.0","name":"whisper"},{"id":"microsoft/mai-transcribe-2.5","name":"Ünicode"}]}"#,
                // As OpenRouter lists Microsoft's models: only 2.5 is offered.
                #"{"data":[{"id":"microsoft/mai-transcribe-2","name":"Microsoft AI: MAI-Transcribe 2"},"#
                    + #"{"id":"microsoft/mai-transcribe-2.5","name":"Microsoft AI: MAI-Transcribe 2.5"},"#
                    + #"{"id":"microsoft/mai-transcribe-1.5","name":"Microsoft AI: MAI-Transcribe 1.5"},"#
                    + #"{"id":"microsoft/azure-llm-speech","name":"Microsoft: Azure LLM Speech"}]}"#,
                #"{"data":[]}"#, #"{"data":{}}"#, "garbage",
            ].map { body in
                .init(body: body, models: OpenRouter.catalog(from: Data(body.utf8)).map { .init(id: $0.id, name: $0.name) })
            },
            extractText: [#"{"text":"Hi there.","usage":{"seconds":2}}"#, #"{"text":""}"#, #"{"nottext":1}"#, "garbage"].map {
                ParseVector(body: $0, OpenRouter.extractText(from:))
            }
        )
        try SharedVectors.check("openrouter.json", generated: vector)
    }

    // MARK: - Keys

    struct KeyTextVector: Codable, Equatable {
        struct Case: Codable, Equatable { var pasted: String; var key: String; var problem: String? }
        var cases: [Case]
    }

    func testAPIKeyTextVectorMatchesSwift() throws {
        let vector = KeyTextVector(cases: [
            "sk-or-v1-abc", "  sk-or-v1-abc\r\n", "sk-or-\nv1-abc", "\"sk-or-v1-abc\"", "\u{201C}sk-or-v1-abc\u{201D}",
            "Bearer sk-or-v1-abc", "bearer  sk-or-v1-abc", "\u{200B}sk-or-v1\u{A0}-abc\u{FEFF}", "\u{200B}\"sk-or-v1-abc\"",
            "\u{202A}Bearer sk-or-v1-abc\u{202C}", "", "   ", "sk\u{2013}or\u{2013}v1", "klé-123",
        ].map { pasted in
            let key = APIKeyText.clean(pasted)
            return .init(pasted: pasted, key: key, problem: APIKeyText.problem(key))
        })
        try SharedVectors.check("api-key-text.json", generated: vector)
    }

    // MARK: - The other engines

    struct HTTPCase: Codable, Equatable { var status: Int; var body: String; var error: ErrorVector }
    struct Field: Codable, Equatable { var name: String; var value: String }

    /// Form fields for a keyword list, with Smart transcription on or off.
    struct FieldsCase: Codable, Equatable { var keywords: [String]; var clean: Bool; var fields: [Field] }

    static func httpCases(_ inputs: [(Int, String)], _ map: (Int, Data) -> TranscriptionError) -> [HTTPCase] {
        inputs.map { .init(status: $0.0, body: $0.1, error: ErrorVector(map($0.0, Data($0.1.utf8)))) }
    }

    /// Dictionary terms each API filters differently: graphemes vs code
    /// units, word counts, characters some APIs reject.
    static let engineKeywords: [[String]] = [
        [],
        ["Jot", "AC-42", "Kubernetes"],
        ["a b c d e f", "x<y>", "{json}", "back\\slash", "[tag]", "two  spaces here", "café", "👩‍👩‍👧‍👦 family"],
        [String(repeating: "x", count: 49), String(repeating: "x", count: 50), String(repeating: "x", count: 51),
         String(repeating: "é", count: 50), String(repeating: "👍", count: 50) + "!"],
    ]

    // MARK: Microsoft

    struct MicrosoftVector: Codable, Equatable {
        struct ResourceCase: Codable, Equatable { var name: String; var problem: String? }
        /// `definition` is the multipart part as sent: JSON with sorted keys.
        struct DefinitionCase: Codable, Equatable { var keywords: [String]; var clean: Bool; var definition: String }
        var defaultModel: String
        var apiVersion: String
        var batchRegions: [String]
        var resourceNames: [ResourceCase]
        var transcribeURL: String
        var localesURL: String
        var definitions: [DefinitionCase]
        var httpErrors: [HTTPCase]
        var extractText: [ParseVector]
    }

    private struct ResourceDestination: Codable, Equatable {
        let original: String
        let selected: String
        let endpointID: String
        let matches: Bool
        let legacyMatches: Bool
        let valid: Bool
    }

    func testMicrosoftDestinationMatchesSwift() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "microsoftResource")
        defer { defaults.set(previous, forKey: "microsoftResource") }
        func select(_ resource: String) -> DictationContext {
            defaults.set(resource, forKey: "microsoftResource")
            var context = DictationContext()
            context.select(.microsoft)
            return context
        }
        let pairs = [("work-a", "work-a"), ("work-a", " WORK-A\n"), (" Work-A ", "personal-b"),
                     ("work-a", ""), ("", ""), ("bad/name", "bad/name"), ("x-", "-x"),
                     ("ß", "SS"), (" aß ", "ASS"), ("é", "É"), ("AÉ", "AÉ")]
        let cases = try pairs.map { original, selected in
            var row = SessionMeta(id: UUID(), startedAt: .distantPast, status: .recording)
            row.bind(to: select(original))
            let current = select(selected)
            let digest = try XCTUnwrap(row.endpointID)
            let matches = row.mayGo(to: current)
            if original.contains("ß") { XCTAssertFalse(matches, "Malformed resource expanded into a valid host") }
            row.endpointID = nil
            return ResourceDestination(original: original, selected: selected, endpointID: digest,
                                       matches: matches, legacyMatches: row.mayGo(to: current),
                                       valid: Microsoft.resourceNameProblem(selected) == nil)
        }
        try SharedVectors.check("microsoft-destinations.json", generated: cases)
    }

    func testMicrosoftVectorMatchesSwift() throws {
        let vector = MicrosoftVector(
            defaultModel: Microsoft.defaultModel,
            apiVersion: Microsoft.apiVersion,
            batchRegions: Microsoft.batchRegions,
            resourceNames: ["my-speech-1", "", "   ", "https://my.cognitiveservices.azure.com", "evil.com/x", "-x", "x-",
                            "Résumé", "a_b", "MySpeech"].map { .init(name: $0, problem: Microsoft.resourceNameProblem($0)) },
            transcribeURL: Microsoft.transcribeURL(resource: "my-speech").absoluteString,
            localesURL: Microsoft.localesURL(resource: "my-speech").absoluteString,
            definitions: try Self.engineKeywords.prefix(3).flatMap { keywords in
                try [true, false].map { clean in
                    let data = try JSONSerialization.data(
                        withJSONObject: Microsoft.definition(keywords: keywords, clean: clean), options: [.sortedKeys]
                    )
                    return .init(keywords: keywords, clean: clean, definition: String(decoding: data, as: UTF8.self))
                }
            },
            httpErrors: Self.httpCases([
                (401, ""), (403, #"{"error":{"code":"Forbidden","message":"Access denied"}}"#),
                (400, #"{"error":{"code":"InvalidRequest","message":"too long","innerError":{"code":"AudioLengthLimitExceeded"}}}"#),
                (400, #"{"code":"InvalidRequest","innerError":{"code":"EmptyAudioFile"}}"#),
                (400, #"{"code":"InvalidRequest","innererror":{"code":"InvalidAudioFormat"}}"#),
                (400, ""), (413, ""), (415, #"{"error":{"message":"unsupported media"}}"#), (422, ""),
                (404, ""), (404, #"{"error":{"code":"NotFound","message":"Resource not found"}}"#),
                (429, #"{"error":{"code":"TooManyRequests"}}"#),
                (500, ""), (503, #"{"error":{"message":"busy"}}"#), (418, #"{"message":"teapot"}"#), (418, "x"),
            ], Microsoft.httpError),
            extractText: [
                #"{"durationMilliseconds":2000,"combinedPhrases":[{"text":"Weather."}],"phrases":[]}"#,
                #"{"durationMilliseconds":900,"combinedPhrases":[],"phrases":[]}"#,
                #"{"combinedPhrases":[{"channel":0,"text":"Left."},{"channel":1,"text":"Right."}]}"#,
                #"{"combinedPhrases":[{"channel":0},{"text":"Kept."}]}"#,
                #"{"phrases":[]}"#, "garbage",
            ].map { ParseVector(body: $0, Microsoft.extractText(from:)) }
        )
        try SharedVectors.check("microsoft.json", generated: vector)
    }

    // MARK: ElevenLabs

    struct ElevenLabsVector: Codable, Equatable {
        var defaultModel: String
        var maxKeyterms: Int
        var formFields: [FieldsCase]
        var httpErrors: [HTTPCase]
        var extractText: [ParseVector]
    }

    func testElevenLabsVectorMatchesSwift() throws {
        let vector = ElevenLabsVector(
            defaultModel: ElevenLabs.defaultModel,
            maxKeyterms: ElevenLabs.maxKeyterms,
            formFields: Self.engineKeywords.flatMap { keywords in
                [true, false].map { clean in
                    .init(keywords: keywords, clean: clean,
                          fields: ElevenLabs.formFields(keywords: keywords, clean: clean).map { .init(name: $0.name, value: $0.value) })
                }
            },
            httpErrors: Self.httpCases([
                (401, #"{"detail":{"type":"authentication_error","code":"invalid_api_key","message":"Invalid API key","status":"invalid_api_key"}}"#),
                (402, #"{"detail":{"type":"payment_required","code":"insufficient_credits","message":"Not enough credits"}}"#),
                (403, #"{"detail":{"type":"authorization_error","code":"missing_permissions","message":"Missing speech_to_text permission"}}"#),
                (400, #"{"detail":{"type":"validation_error","code":"invalid_parameters","message":"bad keyterm","param":"keyterms"}}"#),
                (422, #"{"detail":[{"loc":["body","file"],"msg":"field required","type":"missing"}]}"#),
                (400, ""), (413, ""), (415, #"{"detail":"unsupported"}"#),
                (404, #"{"detail":{"message":"model not found"}}"#), (404, ""),
                (429, #"{"detail":{"type":"rate_limit_error","code":"concurrent_limit_exceeded","message":"busy"}}"#),
                (500, ""), (503, #"{"detail":{"message":"system busy"}}"#), (418, #"{"message":"teapot"}"#), (418, "x"),
            ], ElevenLabs.httpError),
            extractText: [
                #"{"language_code":"en","language_probability":0.98,"text":"Hello world!","words":[]}"#,
                #"{"language_code":"en","text":"","words":[]}"#,
                #"{"transcripts":[{"text":"multichannel"}]}"#, "garbage",
            ].map { ParseVector(body: $0, ElevenLabs.extractText(from:)) }
        )
        try SharedVectors.check("elevenlabs.json", generated: vector)
    }

    // MARK: xAI Grok

    struct GrokVector: Codable, Equatable {
        var defaultModel: String
        var maxKeyterms: Int
        var formFields: [FieldsCase]
        var httpErrors: [HTTPCase]
        var extractText: [ParseVector]
    }

    func testGrokVectorMatchesSwift() throws {
        let vector = GrokVector(
            defaultModel: Grok.defaultModel,
            maxKeyterms: Grok.maxKeyterms,
            formFields: (Self.engineKeywords + [Array(repeating: "a", count: 150)]).flatMap { keywords in
                [true, false].map { clean in
                    .init(keywords: keywords, clean: clean,
                          fields: Grok.formFields(keywords: keywords, clean: clean).map { .init(name: $0.name, value: $0.value) })
                }
            },
            httpErrors: Self.httpCases([
                (400, #"{"code":"Client specified an invalid argument","error":"Incorrect API key provided. You can obtain an API key from https://console.x.ai."}"#),
                (400, #"{"error":"Could not validate credentials"}"#),
                (400, #"{"error":"unsupported format"}"#), (400, ""),
                (401, ""), (403, #"{"error":"team blocked"}"#),
                (413, ""), (415, ""), (422, #"{"error":{"message":"bad field"}}"#),
                (404, #"{"error":"model not found"}"#), (429, ""),
                (500, ""), (502, ""), (503, #"{"error":"unavailable"}"#), (418, #"{"message":"teapot"}"#), (418, "x"),
            ], Grok.httpError),
            extractText: [
                #"{"text":"The balance is $167,983.15.","language":"en","duration":3.45,"words":[]}"#,
                #"{"text":""}"#, #"{"words":[]}"#, "garbage",
            ].map { ParseVector(body: $0, Grok.extractText(from:)) }
        )
        try SharedVectors.check("xai.json", generated: vector)
    }

    // MARK: Meta Muse

    struct MetaVector: Codable, Equatable {
        /// `request` is the multipart part as sent: JSON with sorted keys.
        struct RequestCase: Codable, Equatable { var model: String; var keywords: [String]; var request: String }
        var defaultModel: String
        var requests: [RequestCase]
        var httpErrors: [HTTPCase]
        var extractTranscript: [ParseVector]
    }

    func testMetaVectorMatchesSwift() throws {
        let model = MetaConfig.defaultModel
        let vector = MetaVector(
            defaultModel: model,
            requests: try Self.engineKeywords.prefix(3).map { keywords in
                let data = try JSONSerialization.data(
                    withJSONObject: MetaClient.requestSettings(model: model, keywords: keywords), options: [.sortedKeys]
                )
                return .init(model: model, keywords: keywords, request: String(decoding: data, as: UTF8.self))
            },
            httpErrors: Self.httpCases([
                (401, #"{"error":{"message":"Unauthorized","type":"authentication_error","code":"invalid_api_key"}}"#),
                (403, ""), (402, #"{"error":{"message":"Insufficient balance","type":"billing_error"}}"#),
                (400, #"{"error":{"message":"Invalid API key","type":"auth"}}"#),
                (400, #"{"message":"Missing access token"}"#),
                (400, #"{"error":"Authorization header is malformed"}"#),
                (400, #"{"error":{"message":"audio exceeds 10 minutes","type":"invalid_request_error"}}"#),
                (400, ""), (406, ""), (413, ""), (415, ""), (422, ""),
                (404, #"{"message":"unknown model"}"#), (404, ""),
                (429, #"{"error":{"message":"rate limited","type":"rate_limit_error"}}"#),
                (500, ""), (503, ""), (504, ""), (418, #"{"error":{"message":"teapot"}}"#), (418, "x"),
            ]) { MetaClient.httpError(status: $0, data: $1, model: model) },
            extractTranscript: [
                #"{"sessionId":"s","transcript":"hello there","audioDurationMs":1200,"turns":[]}"#,
                #"{"sessionId":"s","transcript":"","audioDurationMs":900,"turns":[]}"#,
                #"{"sessionId":"s","turns":[]}"#, "<html>",
            ].map { ParseVector(body: $0, MetaClient.extractTranscript(from:)) }
        )
        try SharedVectors.check("meta-muse.json", generated: vector)
    }
}

// Windows still consumes the generateContent response vectors.
private extension GeminiClient {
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
        return parts.compactMap { $0["text"] as? String }.joined()
    }
}
