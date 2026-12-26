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

    func testOnboardingOnlyWarnsAboutDefiniteModelRefusals() async {
        let client = GeminiClient(apiKey: { "test" }, protocolClasses: [ScriptedReplies.self])
        for status in [200, 403, 404, 408, 429, 503, URLError.timedOut.rawValue] {
            ScriptedReplies.load([(status, [:], "{}")])
            let denied = await client.modelAccessDenied(model: "m", endpoint: GeminiConfig().endpoint)
            XCTAssertEqual(denied, status == 403 || status == 404)
        }
    }

    func testEveryRoundIsStatelessAndCarriesVerbatimLocales() async throws {
        let client = GeminiClient(apiKey: { "test" }, protocolClasses: [ScriptedReplies.self])
        ScriptedReplies.load([
            (200, [:], #"{"status":"requires_continuation","continuation_token":"opaque","steps":[{"type":"model_output","content":[{"type":"text","text":"hello"}]}]}"#),
            (200, [:], #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"world"}]}]}"#),
        ])
        let result = try await client.transcribeInteraction(
            audio: Data([255]), model: "m", endpoint: GeminiConfig().endpoint, mode: .verbatim,
            customVocabulary: [], languageCodes: ["en", "fa", "no", "tl", "zh", "cy"], deadline: 30
        )
        XCTAssertEqual(result, EngineTranscript(text: "hello world"))
        XCTAssertEqual(ScriptedReplies.served, 2)
        for (index, body) in ScriptedReplies.bodies.enumerated() {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
            XCTAssertEqual(json["store"] as? Bool, false)
            XCTAssertEqual(json["continuation_token"] as? String, index == 0 ? nil : "opaque")
            let generation = try XCTUnwrap(json["generation_config"] as? [String: [String: Any]])
            XCTAssertEqual(generation["transcription_config"]?["language_codes"] as? [String],
                           ["en-US", "fa-IR", "nb-NO", "fil-PH", "cmn-Hans-CN"])
        }
    }

    /// An earlier live probe silently reverted Smart to verbatim when hints were present.
    func testSmartModeNeverSendsLanguageCodes() {
        for mode in [GeminiClient.TranscriptionMode.smart] {
            for vocabulary in [[], ["Spanner"], ["Ammaar", "Kubernetes"]] {
                let config = GeminiClient.transcriptionConfig(mode: mode, customVocabulary: vocabulary, languageCodes: ["en"])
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

    func testVerbatimCarriesTheLanguagesTheUserSpeaks() {
        let config = GeminiClient.transcriptionConfig(mode: .verbatim, customVocabulary: [], languageCodes: ["en", "fa"])
        XCTAssertEqual(config?["language_codes"] as? [String], ["en-US", "fa-IR"])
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
        {"id":"interaction-1","object":"interaction","model":"gemini-transcribe-1",
         "status":"completed","created":"2026-08-20T12:00:00Z",
         "steps":[{"type":"model_output","content":[{"type":"text","text":"Let's meet at 2pm."}]}],
         "usage":{"total_input_tokens":268,"total_output_tokens":0}}
        """)
        XCTAssertEqual(try GeminiClient.parseInteraction(from: body).text, "Let's meet at 2pm.")
    }

    func testJoinsMultipleStepsAndTextItems() throws {
        let body = data("""
        {"status":"completed","steps":[
          {"type":"model_output","content":[{"type":"text","text":"one "},{"type":"text","text":"two "}]},
          {"type":"model_output","content":[{"type":"text","text":"three"}]}]}
        """)
        XCTAssertEqual(try GeminiClient.parseInteraction(from: body).text, "one two three")
    }

    /// Non-model_output steps (tool calls, reasoning) must not leak into the
    /// text that gets typed at the user's cursor.
    func testIgnoresNonModelOutputSteps() throws {
        let body = data("""
        {"status":"completed","steps":[
          {"type":"tool_use","content":[{"type":"text","text":"SHOULD NOT APPEAR"}]},
          {"type":"model_output","content":[{"type":"text","text":"kept"}]}]}
        """)
        XCTAssertEqual(try GeminiClient.parseInteraction(from: body).text, "kept")
    }

    /// Empty must come back as "" and NOT throw: the service owns the
    /// empty-transcript re-send and the coordinator classifies silence by audio
    /// energy. Throwing here would route a quiet dictation into the failure path
    /// and, for a short quiet hold, into discardSessionArtifacts().
    func testEmptyTextReturnsEmptyStringRatherThanThrowing() throws {
        let body = data("""
        {"status":"completed","steps":[{"type":"model_output","content":[]}]}
        """)
        XCTAssertEqual(try GeminiClient.parseInteraction(from: body).text, "")
    }

    /// An unknown status is RETRYABLE on purpose. Under never-lose-words the safe
    /// direction on a string we have never seen is keeping the row queued, not
    /// marking the dictation permanently failed.
    func testUnknownStatusIsRetryable() {
        let body = data(#"{"status":"queued","steps":[]}"#)
        XCTAssertThrowsError(try GeminiClient.parseInteraction(from: body)) { error in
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
                               modelLabel: "gemini-transcribe-1", modelIsInPath: modelIsInPath)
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
        XCTAssertEqual(map(404, notFound), .modelUnavailable(model: "gemini-transcribe-1", detail: "models/x is not found"))
        let denied = #"{"error":{"code":403,"message":"The caller does not have permission","status":"PERMISSION_DENIED"}}"#
        XCTAssertEqual(map(403, denied), .modelUnavailable(model: "gemini-transcribe-1", detail: "The caller does not have permission"))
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
            .badRequest("Audio could not be decoded."),
            "the google.rpc spelling still has to be terminal"
        )
        XCTAssertEqual(
            GeminiClient.mapInteractionStatus("failed", json: ["error": ["code": "invalid_request", "message": "Audio could not be decoded."]]),
            .badRequest("Audio could not be decoded."),
            "and so does the code this API actually documents"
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

    /// The Interaction RESOURCE records faults in `errors` — plural, an array,
    /// `code` a URI. Reading only the singular `error` (which belongs to the
    /// SSE ErrorEvent) left `detail` empty on every real failed interaction, so
    /// the auth, safety and permanent-code checks could never fire and EVERY
    /// failure came back retryable and re-uploaded on every drain.
    func testPluralErrorsArrayIsClassified() throws {
        let body = #"{"status":"failed","errors":[{"code":"https://ai.google.dev/errors/invalid_request","message":"Audio could not be decoded."}]}"#
        XCTAssertEqual(
            try? GeminiClient.parseInteraction(from: Data(body.utf8)).text,
            nil,
            "a failed interaction still throws"
        )
        XCTAssertThrowsError(try GeminiClient.parseInteraction(from: Data(body.utf8))) { error in
            XCTAssertEqual(error as? TranscriptionError, .badRequest("Audio could not be decoded."))
        }
        let dead = #"{"errors":[{"code":"authentication","message":"API key not valid."}]}"#
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(dead.utf8)) as? [String: Any])
        XCTAssertEqual(GeminiClient.mapInteractionStatus("failed", json: json), .auth)
    }

    /// Documented blocked codes contain neither "safety" nor "blocked", so the
    /// old message-substring match missed all of them.
    func testDocumentedBlockedCodesAreTerminal() throws {
        for code in ["prohibited_content", "blocklist", "recitation", "spii"] {
            let json: [String: Any] = ["errors": [["code": code, "message": "Generation stopped."]]]
            XCTAssertEqual(
                GeminiClient.mapInteractionStatus("failed", json: json), .safetyBlocked,
                "\(code) must not sit in the retry queue forever"
            )
        }
    }

    /// `incomplete` means "completed, but contains incomplete results (e.g.
    /// hitting max_tokens)": the words are real and must survive.
    func testIncompleteKeepsTheTranscript() throws {
        let body = #"{"status":"incomplete","steps":[{"type":"model_output","content":[{"type":"text","text":"the first half"}]}]}"#
        let parsed = try GeminiClient.parseInteraction(from: Data(body.utf8))
        XCTAssertEqual(parsed.text, "the first half")
        XCTAssertNil(parsed.continuationToken)
    }

    /// A resumable decode hands back the text so far AND the token to ask for
    /// the rest; re-sending the identical request (what the old code did) gets
    /// the identical answer, so the tail was unreachable.
    func testRequiresContinuationCarriesTokenAndText() throws {
        let body = #"{"status":"requires_continuation","continuation_token":"tok-1","steps":[{"type":"model_output","content":[{"type":"text","text":"part one "}]}]}"#
        let parsed = try GeminiClient.parseInteraction(from: Data(body.utf8))
        XCTAssertEqual(parsed.text, "part one ")
        XCTAssertEqual(parsed.continuationToken, "tok-1")
    }

    /// Resumable with nothing to resume from: salvage the words rather than
    /// throwing them away.
    func testContinuationWithoutTokenKeepsWhatArrived() throws {
        let body = #"{"status":"requires_continuation","steps":[{"type":"model_output","content":[{"type":"text","text":"only this"}]}]}"#
        XCTAssertEqual(try GeminiClient.parseInteraction(from: Data(body.utf8)).text, "only this")

        let empty = #"{"status":"requires_continuation","steps":[]}"#
        XCTAssertThrowsError(try GeminiClient.parseInteraction(from: Data(empty.utf8))) { error in
            XCTAssertEqual(error as? TranscriptionError, .network("interaction_continuation_missing_token"))
        }
    }

    /// 402 and 413 used to fall into the retryable `default` arm, so an account
    /// out of credits re-uploaded every dictation on every drain forever.
    func testPaymentAndSizeFailuresAreNotRetryable() {
        XCTAssertEqual(
            map(402, #"{"error":{"code":"payment_required","message":"You've run out of credits."}}"#),
            .rateLimitedDaily,
            "an account wall, so the row stays queued and re-drains on a key change"
        )
        XCTAssertEqual(map(402, ""), .rateLimitedDaily)
        XCTAssertEqual(
            map(413, #"{"error":{"code":"payload_too_large","message":"Too big."}}"#),
            .badRequest("Too big.")
        )
    }

    /// The documented 429 split does not depend on `quotaId`, which is not in
    /// the Interactions error schema at all.
    func testDocumentedQuotaCodesSplit429() {
        XCTAssertEqual(
            map(429, #"{"error":{"code":"quota_exceeded","message":"Spent."}}"#), .rateLimitedDaily)
        XCTAssertEqual(
            map(429, #"{"error":{"code":"rate_limit_exceeded","message":"Slow down."}}"#), .rateLimitedTransient)
        XCTAssertEqual(
            map(429, #"{"error":{"code":429,"message":"Requests per day limit reached."}}"#),
            .rateLimitedDaily,
            "a daily quota names itself in the message when no code is sent"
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
        XCTAssertNil(GeminiConfig.modelOverrideProblem("gemini-transcribe-1"))
        XCTAssertNotNil(GeminiConfig.modelOverrideProblem("gemini 3.5"))
        XCTAssertNotNil(GeminiConfig.modelOverrideProblem("models/gemini-transcribe-1"))
        XCTAssertNotNil(GeminiConfig.modelOverrideProblem("gemini?x=1"))
    }
}

/// The continuation rounds of one interaction. Words that arrived are never
/// lost to anything that happens after them, and words that may be missing
/// are reported as partial.
final class InteractionContinuationTests: XCTestCase {
    typealias Response = GeminiClient.InteractionResponse

    final class Script: @unchecked Sendable {
        var steps: [Result<Response, TranscriptionError>]
        var tokensSeen: [String?] = []
        init(_ steps: [Result<Response, TranscriptionError>]) { self.steps = steps }
        func next(_ token: String?) throws -> Response {
            tokensSeen.append(token)
            return try steps.removeFirst().get()
        }
    }

    private func run(_ script: Script, maxRounds: Int = 4) async throws -> EngineTranscript {
        try await GeminiClient.continuedInteraction(deadline: 60, maxRounds: maxRounds) { token, _ in
            try script.next(token)
        }
    }

    func testFollowsTokensAndJoinsTheRounds() async throws {
        let script = Script([
            .success(Response(text: "one ", continuationToken: "t1")),
            .success(Response(text: "two", continuationToken: nil)),
        ])
        let heard = try await run(script)
        XCTAssertEqual(heard, EngineTranscript(text: "one two", isPartial: false))
        XCTAssertEqual(script.tokensSeen, [nil, "t1"])
    }

    /// The bug: a timeout, offline or 5xx on round two threw away round one.
    func testAFailedContinuationKeepsTheWordsAsPartial() async throws {
        for failure in [TranscriptionError.timeout, .offline, .network("http_503"), .rateLimitedTransient] {
            let script = Script([
                .success(Response(text: "first half", continuationToken: "t1")),
                .failure(failure),
            ])
            let heard = try await run(script)
            XCTAssertEqual(heard, EngineTranscript(text: "first half", isPartial: true), "\(failure)")
        }
    }

    func testAFailedFirstRoundStillThrows() async {
        do {
            _ = try await run(Script([.failure(.offline)]))
            XCTFail("expected .offline")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .offline)
        }
    }

    func testStillContinuingAfterTheLastRoundIsPartial() async throws {
        let script = Script([
            .success(Response(text: "a ", continuationToken: "t1")),
            .success(Response(text: "b", continuationToken: "t2")),
        ])
        let heard = try await run(script, maxRounds: 1)
        XCTAssertEqual(heard, EngineTranscript(text: "a b", isPartial: true))
    }

    func testCutShortWithNoTokenIsPartial() async throws {
        let heard = try await run(Script([.success(Response(text: "the first half", continuationToken: nil, cutShort: true))]))
        XCTAssertEqual(heard, EngineTranscript(text: "the first half", isPartial: true))
    }

    func testIncompleteWithoutATokenParsesAsCutShort() throws {
        let body = #"{"status":"incomplete","steps":[{"type":"model_output","content":[{"type":"text","text":"half"}]}]}"#
        XCTAssertTrue(try GeminiClient.parseInteraction(from: Data(body.utf8)).cutShort)
        let resumable = #"{"status":"incomplete","continuation_token":"t","steps":[{"type":"model_output","content":[{"type":"text","text":"half"}]}]}"#
        XCTAssertFalse(try GeminiClient.parseInteraction(from: Data(resumable.utf8)).cutShort)
    }

    func testOutOfTimeWithWordsInHandIsPartial() async throws {
        let start = Date()
        final class Clock: @unchecked Sendable { var now: Date; init(_ d: Date) { now = d } }
        let clock = Clock(start)
        let heard = try await GeminiClient.continuedInteraction(deadline: 30, clock: { clock.now }) { _, _ in
            clock.now = start.addingTimeInterval(29)
            return Response(text: "said so far", continuationToken: "t1")
        }
        XCTAssertEqual(heard, EngineTranscript(text: "said so far", isPartial: true))
    }

    func testCancellationOnContinuationRethrowsRatherThanReturningPartial() async {
        var round = 0
        do {
            _ = try await GeminiClient.continuedInteraction(deadline: 60) { _, _ in
                round += 1
                if round == 1 { return Response(text: "first half", continuationToken: "t1") }
                throw CancellationError()
            }
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected: user cancellation must not run downstream cleanup on partial words.
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    func testWhitespaceOnlyFirstRoundDoesNotMaskContinuationFailure() async {
        let script = Script([
            .success(Response(text: "   \n", continuationToken: "t1")),
            .failure(.offline),
        ])
        do {
            _ = try await run(script)
            XCTFail("expected .offline")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .offline)
        }
    }

    func testExhaustedContinuationsWithNoWordsThrows() async {
        let script = Script([
            .success(Response(text: "", continuationToken: "t1")),
            .success(Response(text: "  ", continuationToken: "t2")),
        ])
        do {
            _ = try await run(script, maxRounds: 1)
            XCTFail("expected exhausted error")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .network("interaction_continuation_exhausted"))
        }
    }
}
