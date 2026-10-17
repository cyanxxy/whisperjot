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

import XCTest
@testable import JotCore

/// The native smart transcription surface. Fixtures are real responses captured
/// from the live API on 2026-08-20, not hand-written guesses.
final class TranscriptionConfigTests: XCTestCase {

    /// THE test in this file.
    ///
    /// `{"mode":"smart","language_codes":["en-US"]}` returns VERBATIM output with
    /// HTTP 200 and no error — smart mode is silently disabled, and there is no
    /// runtime signal of any kind. The published example pairs them, so this is
    /// exactly how the regression would arrive: someone adds locale support, every
    /// dictation quietly stops being cleaned up, and nothing anywhere reports it.
    func testNeverSendsLanguageCodes() {
        for mode in GeminiClient.TranscriptionMode.allCases {
            for vocabulary in [[], ["Spanner"], ["Ammaar", "Kubernetes"]] {
                let config = GeminiClient.transcriptionConfig(mode: mode, customVocabulary: vocabulary)
                XCTAssertNil(config?["language_codes"],
                             "language_codes silently disables smart mode — \(mode), \(vocabulary)")
                XCTAssertNil(config?["languageCodes"], "camelCase spelling is the same landmine")
            }
        }
    }

    /// Verbatim is the server default: sending the field is byte-identical to
    /// omitting it, so we omit it and keep the request minimal.
    func testVerbatimOmitsConfigEntirely() {
        XCTAssertNil(GeminiClient.transcriptionConfig(mode: .verbatim, customVocabulary: []))
    }

    func testSmartCarriesModeAndVocabulary() {
        let config = GeminiClient.transcriptionConfig(mode: .smart, customVocabulary: ["Kubernetes"])
        XCTAssertEqual(config?["mode"] as? String, "smart")
        XCTAssertEqual(config?["custom_vocabulary"] as? [String], ["Kubernetes"])
    }

    /// Vocabulary must survive on the verbatim path too — it biases the
    /// recogniser, which is orthogonal to whether the model reformats.
    func testVerbatimStillCarriesVocabulary() {
        let config = GeminiClient.transcriptionConfig(mode: .verbatim, customVocabulary: ["Kubernetes"])
        XCTAssertEqual(config?["custom_vocabulary"] as? [String], ["Kubernetes"])
        XCTAssertNil(config?["mode"], "verbatim is the default; naming it buys nothing")
    }
}

final class InteractionsEnvelopeTests: XCTestCase {

    private func data(_ json: String) -> Data { json.data(using: .utf8)! }

    /// A real captured response, trimmed.
    func testParsesRealEnvelope() throws {
        let body = data("""
        {"id":"interaction-1","object":"interaction","model":"gemini-3.5-transcribe",
         "status":"completed","created":"2026-08-20T12:00:00Z",
         "steps":[{"type":"model_output","content":[{"type":"text","text":"Let's meet at 2pm."}]}],
         "usage":{"total_input_tokens":268,"total_output_tokens":0}}
        """)
        XCTAssertEqual(try GeminiClient.extractInteractionText(from: body), "Let's meet at 2pm.")
    }

    func testJoinsMultipleStepsAndTextItems() throws {
        let body = data("""
        {"status":"completed","steps":[
          {"type":"model_output","content":[{"type":"text","text":"one "},{"type":"text","text":"two "}]},
          {"type":"model_output","content":[{"type":"text","text":"three"}]}]}
        """)
        XCTAssertEqual(try GeminiClient.extractInteractionText(from: body), "one two three")
    }

    /// Non-model_output steps (tool calls, reasoning) must not leak into the
    /// text that gets typed at the user's cursor.
    func testIgnoresNonModelOutputSteps() throws {
        let body = data("""
        {"status":"completed","steps":[
          {"type":"tool_use","content":[{"type":"text","text":"SHOULD NOT APPEAR"}]},
          {"type":"model_output","content":[{"type":"text","text":"kept"}]}]}
        """)
        XCTAssertEqual(try GeminiClient.extractInteractionText(from: body), "kept")
    }

    /// Empty must come back as "" and NOT throw: the service owns the
    /// empty-transcript re-send and the coordinator classifies silence by audio
    /// energy. Throwing here would route a quiet dictation into the failure path
    /// and, for a short quiet hold, into discardSessionArtifacts().
    func testEmptyTextReturnsEmptyStringRatherThanThrowing() throws {
        let body = data("""
        {"status":"completed","steps":[{"type":"model_output","content":[]}]}
        """)
        XCTAssertEqual(try GeminiClient.extractInteractionText(from: body), "")
    }

    /// An unknown status is RETRYABLE on purpose. Under never-lose-words the safe
    /// direction on a string we have never seen is keeping the row queued, not
    /// marking the dictation permanently failed.
    func testUnknownStatusIsRetryable() {
        let body = data(#"{"status":"queued","steps":[]}"#)
        XCTAssertThrowsError(try GeminiClient.extractInteractionText(from: body)) { error in
            guard case TranscriptionError.network = error as? TranscriptionError ?? .timeout else {
                return XCTFail("unknown status must map to .network (retryable), got \(error)")
            }
        }
    }

    func testFailedWithSafetyDetailMapsToSafetyBlocked() {
        let error = GeminiClient.mapInteractionStatus(
            "failed", json: ["error": ["message": "Response blocked by safety filters"]]
        )
        XCTAssertEqual(error, .safetyBlocked)
    }

    func testFailedWithoutSafetyDetailIsRetryable() {
        let error = GeminiClient.mapInteractionStatus("failed", json: [:])
        guard case .network = error else {
            return XCTFail("a bare failure should stay retryable, got \(error)")
        }
    }

    /// The two endpoints do not share an error envelope: interactions
    /// array-wraps auth errors. Casting straight to [String: Any] yields nil and
    /// the user sees "http_400" instead of "API key not valid".
    func testErrorMessageParsesArrayWrappedEnvelope() {
        let wrapped = data(#"[{"error":{"code":400,"message":"API key not valid."}}]"#)
        XCTAssertEqual(GeminiClient.errorMessage(from: wrapped), "API key not valid.")

        let plain = data(#"{"error":{"code":400,"message":"API key not valid."}}"#)
        XCTAssertEqual(GeminiClient.errorMessage(from: plain), "API key not valid.")
    }

    /// interactions reports `code` as a String ("not_found") where
    /// generateContent reports an Int. We only read `message`, so this is a
    /// regression guard on that staying true.
    func testErrorMessageSurvivesStringCode() {
        let body = data(#"{"error":{"code":"not_found","message":"Model 'x' not found."}}"#)
        XCTAssertEqual(GeminiClient.errorMessage(from: body), "Model 'x' not found.")
    }
}

/// HTTP status + error body → TranscriptionError. The status alone is not
/// enough: a bad or expired key comes back as 400 API_KEY_INVALID (measured),
/// and mapping that to `.badRequest` marked every queued dictation permanently
/// failed while the pill said "Gemini rejected the request" instead of
/// pointing at the key.
final class GeminiErrorMappingTests: XCTestCase {

    private func data(_ json: String) -> Data { json.data(using: .utf8)! }

    private func map(_ status: Int, _ body: String, modelIsInPath: Bool = true) -> TranscriptionError {
        GeminiClient.httpError(status: status, data: data(body),
                               modelLabel: "gemini-3.5-transcribe", modelIsInPath: modelIsInPath)
    }

    /// The real generateContent body for a bad key.
    private let invalidKey = """
    {"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT",
     "details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID",
                 "domain":"googleapis.com","metadata":{"service":"generativelanguage.googleapis.com"}}]}}
    """

    func testInvalidKeyIsAuthOnBothEndpoints() {
        XCTAssertEqual(map(400, invalidKey), .auth)
        // interactions array-wraps the same envelope.
        XCTAssertEqual(map(400, "[\(invalidKey)]", modelIsInPath: false), .auth)
    }

    func testExpiredKeyIsAuth() {
        let body = """
        {"error":{"code":400,"message":"API key expired. Please renew the API key.","status":"INVALID_ARGUMENT",
         "details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID"}]}}
        """
        XCTAssertEqual(map(400, body), .auth)
    }

    /// interactions sometimes carries only a message — no details, String code.
    func testKeyMessageWithoutDetailsIsAuth() {
        XCTAssertEqual(map(400, #"[{"error":{"code":"invalid_argument","message":"API key not valid."}}]"#,
                           modelIsInPath: false), .auth)
    }

    func testBlockedKeyIs403AuthNotModel() {
        let body = """
        {"error":{"code":403,"message":"Requests to this API generativelanguage.googleapis.com method are blocked.",
         "status":"PERMISSION_DENIED",
         "details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_SERVICE_BLOCKED"}]}}
        """
        XCTAssertEqual(map(403, body), .auth)
        XCTAssertEqual(map(403, body, modelIsInPath: false), .auth)
    }

    func testSuspendedConsumerAndUnregisteredCallerAreAuth() {
        let suspended = """
        {"error":{"code":403,"message":"Permission denied: Consumer 'api_key:x' has been suspended.",
         "status":"PERMISSION_DENIED","details":[{"reason":"CONSUMER_SUSPENDED"}]}}
        """
        XCTAssertEqual(map(403, suspended), .auth)
        let noKey = """
        {"error":{"code":403,"message":"Method doesn't allow unregistered callers (callers without established identity). Please use API Key or other form of API consumer identity to call this API.","status":"PERMISSION_DENIED"}}
        """
        XCTAssertEqual(map(403, noKey), .auth)
    }

    /// A genuinely malformed request must stay terminal — retrying is pointless.
    func testMalformedRequestStaysBadRequest() {
        let body = #"{"error":{"code":400,"message":"Invalid value at 'contents[0]'","status":"INVALID_ARGUMENT"}}"#
        XCTAssertEqual(map(400, body), .badRequest("Invalid value at 'contents[0]'"))
        XCTAssertEqual(map(400, "not json"), .badRequest("http_400"))
    }

    /// A model the key can't reach is not a key problem — even on 403.
    func testGatedModelIsModelUnavailable() {
        let notFound = #"{"error":{"code":404,"message":"models/x is not found","status":"NOT_FOUND"}}"#
        XCTAssertEqual(map(404, notFound), .modelUnavailable(model: "gemini-3.5-transcribe", detail: "models/x is not found"))
        let denied = #"{"error":{"code":403,"message":"The caller does not have permission","status":"PERMISSION_DENIED"}}"#
        XCTAssertEqual(map(403, denied), .modelUnavailable(model: "gemini-3.5-transcribe", detail: "The caller does not have permission"))
    }

    /// A 403/404 on interactions is a configuration problem (bad model in the
    /// body, endpoint override, or the surface unavailable to this key), and
    /// it is permanent until the user changes something. Wrapping it as
    /// `.network` kept it spinning in the retry queue forever.
    func testInteractionsUnavailableIsPermanentNotNetwork() {
        let error = map(404, #"{"error":{"code":"not_found","message":"Not found."}}"#, modelIsInPath: false)
        guard case .modelUnavailable(_, let detail) = error else {
            return XCTFail("expected a configuration failure, got \(error)")
        }
        XCTAssertTrue(detail?.contains("Settings") == true, "the detail must point at the fix: \(detail ?? "nil")")
    }

    func testServerErrorsStayRetryable() {
        XCTAssertEqual(map(503, #"{"error":{"code":503,"message":"overloaded"}}"#), .network("http_503"))
    }

    func testDailyQuotaVersusThrottle() {
        let daily = #"{"error":{"code":429,"details":[{"violations":[{"quotaId":"GenerateRequestsPerDayPerProjectPerModel-FreeTier"}]}]}}"#
        XCTAssertEqual(map(429, daily), .rateLimitedDaily)
        let minute = #"{"error":{"code":429,"details":[{"violations":[{"quotaId":"GenerateRequestsPerMinutePerProjectPerModel"}]}]}}"#
        XCTAssertEqual(map(429, minute), .rateLimitedTransient)
    }

    /// An interaction that failed for a reason that will never change (bad
    /// audio, invalid argument) is terminal; a bare or server-side failure
    /// stays retryable.
    func testInteractionFailureClassification() {
        XCTAssertEqual(
            GeminiClient.mapInteractionStatus("failed", json: ["error": ["code": "invalid_argument", "message": "Audio could not be decoded."]]),
            .badRequest("Audio could not be decoded.")
        )
        XCTAssertEqual(
            GeminiClient.mapInteractionStatus("failed", json: ["error": ["message": "API key not valid."]]),
            .auth
        )
        XCTAssertEqual(
            GeminiClient.mapInteractionStatus("failed", json: ["error": ["message": "Internal error, please try again."]]),
            .network("interaction_failed")
        )
    }
}

/// Settings → Advanced commits an override only when it passes these. Saving
/// on every keystroke made "gemini" or "https://g" live config: queued
/// dictations failed permanently against the half-typed model, and the API
/// key went to the half-typed host.
final class GeminiOverrideValidationTests: XCTestCase {
    func testEndpointOverride() {
        XCTAssertNil(GeminiConfig.endpointOverrideProblem(""), "blank means default")
        XCTAssertNil(GeminiConfig.endpointOverrideProblem("https://generativelanguage.googleapis.com"))
        XCTAssertNil(GeminiConfig.endpointOverrideProblem("  https://proxy.example.com/gemini  "))
        XCTAssertNotNil(GeminiConfig.endpointOverrideProblem("https://"))
        XCTAssertNotNil(GeminiConfig.endpointOverrideProblem("https://g"), "a half-typed host is not a host")
        XCTAssertNotNil(GeminiConfig.endpointOverrideProblem("http://generativelanguage.googleapis.com"),
                        "the API key must never travel in clear text")
        XCTAssertNotNil(GeminiConfig.endpointOverrideProblem("generativelanguage.googleapis.com"))
    }

    func testModelOverride() {
        XCTAssertNil(GeminiConfig.modelOverrideProblem(""))
        XCTAssertNil(GeminiConfig.modelOverrideProblem("gemini-3.5-transcribe"))
        XCTAssertNotNil(GeminiConfig.modelOverrideProblem("gemini 3.5"))
        XCTAssertNotNil(GeminiConfig.modelOverrideProblem("models/gemini-3.5"))
        XCTAssertNotNil(GeminiConfig.modelOverrideProblem("gemini?x=1"))
    }
}
