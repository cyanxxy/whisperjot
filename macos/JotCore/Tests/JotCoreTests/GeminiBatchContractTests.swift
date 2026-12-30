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

/// Gemini Interactions, ListModels and API errors, checked 2026-12-30.
/// All requests stop at the test URL protocol.
final class GeminiBatchContractTests: XCTestCase {
    private let config = GeminiConfig()
    private let client = GeminiClient(apiKey: { "fixture" }, protocolClasses: [ScriptedReplies.self])

    override func tearDown() {
        ScriptedReplies.load([])
        super.tearDown()
    }

    private func send(
        _ replies: [ScriptedReplies.Reply], keyClient: GeminiClient? = nil,
        isAuthorized: @escaping @Sendable () -> Bool = { true }
    ) async throws -> EngineTranscript {
        ScriptedReplies.load(replies)
        return try await (keyClient ?? client).transcribeInteraction(
            audio: Data([1]), model: config.transcribeModel, endpoint: config.endpoint, mode: .verbatim,
            customVocabulary: [], deadline: 32, isAuthorized: isAuthorized
        )
    }

    private func text(_ text: String, more: Bool = false) -> ScriptedReplies.Reply {
        let status = more ? "requires_continuation" : "completed"
        return (200, [:], #"{"status":"\#(status)","continuation_token":"t","steps":[{"type":"model_output","content":[{"type":"text","text":"\#(text)"}]}]}"#)
    }

    func testMalformedRoundsCannotCommitAnyOfTheirText() async throws {
        for bad in ["null", "42", "{}", #"{"type":"text"}"#, #"{"type":"text","text":null}"#] {
            let body = #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"bad"},\#(bad)]}]}"#
            XCTAssertThrowsError(try GeminiClient.parseInteraction(from: Data(body.utf8))) { error in
                guard case TranscriptionError.network = error else { return XCTFail("\(error)") }
            }
            let heard = try await send([text("first", more: true), (200, [:], body)])
            XCTAssertEqual(heard, EngineTranscript(text: "first", isPartial: true))
            XCTAssertEqual(ScriptedReplies.served, 2)
        }
    }

    func testMissingKeysAndRevokedAuthorizationStopDispatch() async throws {
        for key in [nil, "", "  "] as [String?] {
            let missing = GeminiClient(apiKey: { key }, protocolClasses: [ScriptedReplies.self])
            ScriptedReplies.load([(200, [:], "{}")])
            guard case .rejected = await missing.validateKey(endpoint: config.endpoint) else {
                return XCTFail("An empty key must be rejected locally")
            }
            let denied = await missing.modelAccessDenied(model: "fixture", endpoint: config.endpoint)
            XCTAssertFalse(denied)
            XCTAssertEqual(ScriptedReplies.served, 0)
            do {
                _ = try await send([text("bad")], keyClient: missing)
                XCTFail("An empty key must stop the upload")
            } catch TranscriptionError.auth {
                XCTAssertEqual(ScriptedReplies.served, 0)
            }
        }

        // Revoke between the first reply and either kind of resend.
        let current: @Sendable () -> Bool = { ScriptedReplies.served == 0 }
        let heard = try await send([text("first", more: true), text("bad")], isAuthorized: current)
        XCTAssertEqual(heard, EngineTranscript(text: "first", isPartial: true))
        XCTAssertEqual(ScriptedReplies.served, 1)
        do {
            _ = try await send([(429, ["Retry-After": "0"], "{}"), text("bad")], isAuthorized: current)
            XCTFail("A rate-limit retry used revoked credentials")
        } catch TranscriptionError.retryManually {
            XCTAssertEqual(ScriptedReplies.served, 1)
        }
    }

    func testKeyChecksDoNotTrustOrDisplayArbitraryResponses() async {
        for body in ["<html>", "{}", #"{"models":false}"#, #"{"models":[null]}"#,
                     #"{"models":[{"name":"wrong"}]}"#, #"{"models":[],"error":{}}"#] {
            ScriptedReplies.load([(200, [:], body)])
            let result = await client.validateKey(endpoint: config.endpoint)
            XCTAssertEqual(result, .unreachable)
        }
        for status in [400, 401, 403] {
            ScriptedReplies.load([(status, [:], #"{"error":{"message":"PRIVATE_FIXTURE"}}"#)])
            guard case .rejected(let message) = await client.validateKey(endpoint: config.endpoint) else {
                return XCTFail("A refusal validated the key")
            }
            XCTAssertFalse(message?.contains("PRIVATE_FIXTURE") ?? false)
        }
    }

    func testBatchFallbackCannotUseChangedCredentialsOrDestination() async throws {
        let service = GeminiTranscriptionService(client: client)
        let settings = SettingsStore()
        let endpoint = settings.endpointOverride
        defer { settings.setEndpointOverride(endpoint) }
        settings.setEndpointOverride("https://first.example.test")
        var context = DictationContext()
        context.select(.gemini)
        settings.setEndpointOverride("https://second.example.test")
        for change in ["endpoint", "credential"] {
            if change == "credential" {
                context.select(.gemini)
                context.credentialVersion = UUID()
            }
            ScriptedReplies.load([text("bad")])
            do {
                _ = try await service.transcribe(parts: [Data([1])], durationSeconds: 1, context: context)
                XCTFail("Stale \(change) allowed an upload")
            } catch TranscriptionError.retryManually {
                XCTAssertEqual(ScriptedReplies.served, 0)
            }
        }
    }

    func testAccountActionDiffersFromQuotaEvenAfterAnUnknownFault() async throws {
        let cases: [(Int, String, TranscriptionError)] = [
            (402, "{}", .accountAction),
            (400, #"{"error":{"code":"failed_precondition","message":"API key needs billing"}}"#, .accountAction),
            (403, #"{"error":{"details":[{"reason":"FREE_TIER_VERIFICATION_REQUIRED"}]}}"#, .accountAction),
            (403, #"{"error":{"status":"PERMISSION_DENIED","message":"Your project has been denied access"}}"#, .accountAction),
            (403, #"{"error":{"code":"permission_denied","details":[{"reason":"API_KEY_SERVICE_BLOCKED"}]}}"#, .auth),
            (429, #"{"error":{"code":"quota_exceeded","message":"API key quota"}}"#, .rateLimitedDaily),
            (429, #"{"error":{"code":"rate_limit_exceeded","message":"API key rate"}}"#, .rateLimitedTransient),
            (200, #"{"status":"failed","errors":[{"code":"unknown"},{"code":"https://example.test/payment_required"}]}"#, .accountAction),
            (200, #"{"status":"failed","errors":[null,{"code":"unknown"},{"code":"authentication"}]}"#, .auth),
        ]
        for (status, body, expected) in cases {
            do {
                _ = try await send([(status, [:], body)])
                XCTFail("Expected failure for \(body)")
            } catch let error as TranscriptionError {
                XCTAssertEqual(error, expected, body)
                XCTAssertEqual(ScriptedReplies.served, 1)
            }
        }
    }

    func testProviderEchoesStayOutOfReturnedErrors() async throws {
        for status in [200, 400, 404, 418] {
            let body = #"{"status":"failed","error":{"code":"invalid_request","message":"PRIVATE_FIXTURE"}}"#
            do {
                _ = try await send([(status, [:], body)])
                XCTFail("Expected a failure")
            } catch let error as TranscriptionError {
                XCTAssertFalse(String(describing: error).contains("PRIVATE_FIXTURE"))
            }
        }
    }

    func testSerializedRequestLimitIsInclusive() throws {
        try GeminiClient.checkRequestSize(20_000_000)
        XCTAssertThrowsError(try GeminiClient.checkRequestSize(20_000_001)) { error in
            guard case TranscriptionError.badRequest(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(AudioLimits.isLimitMessage(detail))
        }
    }

    func testMediaAndUnsupportedOperationsCannotStartHintRetries() async throws {
        let service = GeminiTranscriptionService(client: client)
        let context = DictationContext(screenTerms: ["Kubernetes"])
        for code in [413, 415, 501] {
            ScriptedReplies.load([(code, [:], "{}"), text("bad")])
            do {
                _ = try await service.transcribe(parts: [Data([1])], durationSeconds: 1, context: context)
                XCTFail("Expected media or operation refusal")
            } catch TranscriptionError.badRequest(let detail) {
                XCTAssertTrue(AudioLimits.isLimitMessage(detail))
                XCTAssertEqual(ScriptedReplies.served, 1)
            }
        }
    }

    func testSplitRecordingKeepsEarlierWordsOnSecondPartFailure() async throws {
        let service = GeminiTranscriptionService(client: client)
        let failures: [[ScriptedReplies.Reply]] = [
            [text(""), text("")],
            [(URLError.notConnectedToInternet.rawValue, [:], "")],
            [(401, [:], "{}")],
        ]
        for failure in failures {
            ScriptedReplies.load([text("first")] + failure)
            let heard = try await service.transcribe(parts: [Data([1]), Data([2])], durationSeconds: 2, context: DictationContext())
            XCTAssertEqual(heard.rawTranscript, "first")
            XCTAssertTrue(heard.isPartial)
            XCTAssertEqual(ScriptedReplies.served, 1 + failure.count)
        }
    }

    func testFirstPartSecondChanceDoesNotDowngradeFollowingParts() async throws {
        let defaults = UserDefaults.standard
        let keys = ["smartTranscription", "spokenLanguages"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) }
        }
        SettingsStore().setSmartTranscription(true)
        SettingsStore().setSpokenLanguages(SpokenLanguages(["en"]))
        ScriptedReplies.load([text(""), text("first"), text("second")])
        let service = GeminiTranscriptionService(client: client)
        let heard = try await service.transcribe(parts: [Data([1]), Data([2])], durationSeconds: 2, context: DictationContext())
        XCTAssertEqual(heard.rawTranscript, "first second")
        XCTAssertTrue(heard.modelID.hasSuffix("/mixed"))
        XCTAssertFalse(heard.isPartial)
        XCTAssertEqual(ScriptedReplies.bodies.map { $0.contains(#""mode":"smart""#) }, [true, false, true])
    }
}
