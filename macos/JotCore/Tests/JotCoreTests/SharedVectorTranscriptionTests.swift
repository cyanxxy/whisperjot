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
        UserDefaults.standard.removeObject(forKey: SettingsStore.modelOverrideKey(.openAI))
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
            case .timeout: kind = "timeout"
            case .emptyTranscript: kind = "emptyTranscript"
            case .safetyBlocked: kind = "safetyBlocked"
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
        .timeout, .emptyTranscript, .safetyBlocked,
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
        var httpErrors: [HTTPCase]
        var interactionStatuses: [StatusCase]
        var extractText: [ParseVector]
        var extractInteractionText: [ParseVector]
        var errorMessage: [MessageCase]
        var retryDelay: [DelayCase]
    }

    static let invalidKey = """
    {"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID","domain":"googleapis.com"}]}}
    """

    static let httpInputs: [(Int, String, Bool)] = [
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
        #"{"id":"interaction-1","model":"gemini-3.5-transcribe","status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"Let's meet at 2pm."}]}],"usage":{"total_input_tokens":268}}"#,
        #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"one "},{"type":"text","text":"two "}]},{"type":"model_output","content":[{"type":"text","text":"three"}]}]}"#,
        #"{"status":"completed","steps":[{"type":"tool_use","content":[{"type":"text","text":"SHOULD NOT APPEAR"}]},{"type":"model_output","content":[{"type":"text","text":"kept"}]}]}"#,
        #"{"status":"completed","steps":[{"type":"model_output","content":[]}]}"#,
        #"{"status":"queued","steps":[]}"#,
        #"{"status":"completed"}"#,
        #"{"status":"failed","error":{"message":"Response blocked by safety filters"}}"#,
        "{}", "garbage",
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
                return .init(status: status, body: body, error: ErrorVector(GeminiClient.mapInteractionStatus(status, json: json)))
            },
            extractText: Self.textBodies.map { ParseVector(body: $0, GeminiClient.extractText(from:)) },
            extractInteractionText: Self.interactionBodies.map { ParseVector(body: $0, GeminiClient.extractInteractionText(from:)) },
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
        }
        struct Case: Codable, Equatable { var mode: String; var vocabulary: [String]; var config: Config? }
        var cases: [Case]
    }

    func testTranscriptionConfigVectorMatchesSwift() throws {
        var cases: [TranscriptionConfigVector.Case] = []
        for mode in GeminiClient.TranscriptionMode.allCases {
            for vocabulary in [[], ["Spanner"], ["Ammaar", "Kubernetes"]] {
                let config = GeminiClient.transcriptionConfig(mode: mode, customVocabulary: vocabulary)
                // The landmine: language_codes silently disables smart mode.
                XCTAssertEqual(Set(config?.keys.map { $0 } ?? []).subtracting(["mode", "custom_vocabulary"]), [])
                cases.append(.init(
                    mode: mode.rawValue, vocabulary: vocabulary,
                    config: config.map { .init(mode: $0["mode"] as? String, custom_vocabulary: $0["custom_vocabulary"] as? [String]) }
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
            formFields: Self.openAIKeywords.map { keywords in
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
}
