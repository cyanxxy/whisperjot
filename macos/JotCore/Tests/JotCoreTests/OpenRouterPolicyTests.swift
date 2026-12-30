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

/// OpenRouter errors, limits and STT references checked 2026-12-30.
/// All responses come from ScriptedReplies, with no real wait or network.
final class OpenRouterPolicyTests: XCTestCase {
    private static let ok: ScriptedReplies.Reply = (200, [:], #"{"text":"Heard."}"#)
    private static let noTerms: ScriptedReplies.Reply =
        (400, [:], #"{"error":{"message":"The selected model does not support keyterms."}}"#)
    private static let epoch = Date(timeIntervalSince1970: 1_798_675_200)
    private let settings = SettingsStore()
    private let model = "openai/gpt-transcribe"

    override func setUp() {
        let keys = ["spokenLanguages", "dictionaryEntries", SettingsStore.modelOverrideKey(.openRouter)]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        addTeardownBlock {
            for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) }
            ScriptedReplies.load([])
        }
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
        settings.setSpokenLanguages(SpokenLanguages(["en"]))
        settings.setModelOverride(model, for: .openRouter)
    }

    private func engine(sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in
        XCTFail("unexpected retry wait")
    }) -> OpenRouterEngine {
        let start = ContinuousClock.now
        return OpenRouterEngine(apiKey: { "fixture" }, protocolClasses: [ScriptedReplies.self],
                                clock: { start }, now: { Self.epoch }, sleep: sleep)
    }

    private func dictate(_ engine: OpenRouterEngine, terms: [String] = ["Spanner"], deadline: Double = 32) async throws -> String {
        let file = try AppleSpeechTests.writeSilentCAF()
        defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: file)) }
        return try await engine.transcribe(cafURL: file, keywords: terms, deadline: deadline)
    }

    private func failure(_ engine: OpenRouterEngine, deadline: Double = 32) async throws -> TranscriptionError? {
        do {
            _ = try await dictate(engine, deadline: deadline)
            XCTFail("unexpected success")
            return nil
        } catch let error as TranscriptionError {
            return error
        }
    }

    private var fields: [String] {
        ScriptedReplies.bodies.map { body in
            (body.contains("keyterms[]") ? "terms" : "") + (body.contains("name=\"language\"") ? "+lang" : "")
        }
    }

    func testHintFallbacksPreserveUnrelatedFieldsAndStopAtFour() async throws {
        for (message, expected) in [
            ("keyterms[0] is too long", ["terms+lang", "+lang"]),
            ("Unsupported language", ["terms+lang", "terms"]),
            ("Invalid request", ["terms+lang", "terms", "+lang", ""]),
        ] {
            let rejection: ScriptedReplies.Reply = (400, [:], #"{"error":{"message":"\#(message)"}}"#)
            ScriptedReplies.load(Array(repeating: rejection, count: expected.count - 1) + [Self.ok])
            let heard = try await dictate(engine())
            XCTAssertEqual(heard, "Heard.")
            XCTAssertEqual(fields, expected)
        }
        ScriptedReplies.load(Array(repeating: (400, [:], "{}"), count: 8))
        let error = try await failure(engine())
        guard case .badRequest = error else { return XCTFail("missing refusal") }
        XCTAssertEqual(fields, ["terms+lang", "terms", "+lang", ""])
    }

    func testOnlySuccessfulFallbackSuppressesTermsForThatModelAndCredential() async throws {
        defer { KeychainStore.resetMemory() }
        let client = engine()
        ScriptedReplies.load([Self.noTerms, (401, [:], "{}"), Self.noTerms, Self.ok, Self.ok, Self.ok, Self.ok])
        let error = try await failure(client)
        XCTAssertEqual(error, .auth)
        _ = try await dictate(client)
        _ = try await dictate(client)
        _ = try await dictate(client.forRequest(model: "x-ai/grok-stt-2.0", credentialVersion: nil))
        KeychainStore.remember(key: "another-fixture", .openRouter)
        _ = try await dictate(client)
        XCTAssertEqual(fields, ["terms+lang", "+lang", "terms+lang", "+lang", "+lang", "terms+lang", "terms+lang"])
    }

    func testSelectedSlugSurvivesEncodingFallbackAndSettingsEdit() async throws {
        let file = try AppleSpeechTests.writeSilentCAF()
        defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: file)) }
        let models = [OpenRouter.defaultModel, model, "x-ai/grok-stt-2.0"]
        for before in models {
            for after in models {
                settings.setModelOverride(before, for: .openRouter)
                var context = DictationContext(screenTerms: ["Spanner"])
                context.select(.openRouter)
                settings.setModelOverride(after, for: .openRouter)
                ScriptedReplies.load([Self.noTerms, Self.ok])
                let service = EngineTranscriptionService(engine: engine())
                let result = try await service.transcribe(audioURL: file, durationSeconds: 1, context: context)
                XCTAssertEqual(result.modelID, before)
                XCTAssertEqual(fields, ["terms+lang", "+lang"])
                for body in ScriptedReplies.bodies {
                    XCTAssertTrue(body.contains("\r\n\r\n\(before)\r\n"))
                    let wav = before != OpenRouter.defaultModel
                    XCTAssertTrue(body.contains(wav ? "audio.wav" : "audio.flac"))
                    XCTAssertTrue(body.contains(wav ? "audio/wav\r\n\r\nRIFF" : "audio/flac\r\n\r\nfLaC"))
                }
            }
        }
    }

    func testBatchOnlyPinAndChangedKeyNeverSend() async throws {
        ScriptedReplies.load([Self.ok])
        for suffix in [":batch", ":BATCH"] {
            settings.setModelOverride("mistralai/voxtral-mini-transcribe-3-1" + suffix, for: .openRouter)
            let error = try await failure(engine())
            guard case .modelUnavailable(let name, _) = error else { return XCTFail("expected invalid model") }
            XCTAssertTrue(name.hasSuffix(suffix))
        }
        let staleKey = try await failure(engine().forRequest(model: model, credentialVersion: UUID()))
        XCTAssertEqual(staleKey, .retryManually)
        XCTAssertEqual(ScriptedReplies.served, 0)
    }

    func testRoleFlagsMustBeBooleansAndManagementWins() {
        for role in ["null", "0", "1", #""false""#] {
            let body = #"{"data":{"is_management_key":\#(role),"is_provisioning_key":false}}"#
            XCTAssertEqual(OpenRouter.keyCheck(Data(body.utf8)), .unreachable)
        }
        let legacy = #"{"data":{"is_provisioning_key":false}}"#
        XCTAssertEqual(OpenRouter.keyCheck(Data(legacy.utf8)), .valid)
        let conflicting = #"{"data":{"is_management_key":false,"is_provisioning_key":true}}"#
        XCTAssertEqual(OpenRouter.keyCheck(Data(conflicting.utf8)), .rejected("Use a standard OpenRouter API key."))
    }

    func testInlineDelayHasPriorityAndIsSharedAcrossTheService() async throws {
        for (status, headers, delay) in [
            (503, ["Retry-After": "4"], 4.0),
            (429, ["X-RateLimit-Reset": "1798675202000"], 2.0),
            (429, ["Retry-After": "3", "X-RateLimit-Reset": "1798675202000"], 3.0),
            (503, [:], 0.5),
        ] {
            let client = engine { seconds in
                XCTAssertEqual(seconds, delay)
                XCTAssertEqual(ScriptedReplies.served, 1)
            }
            ScriptedReplies.load([(status, headers, "{}"), Self.ok])
            let heard = try await dictate(client)
            XCTAssertEqual(heard, "Heard.")
            XCTAssertEqual(ScriptedReplies.served, 2)
        }
        let file = try AppleSpeechTests.writeSilentCAF()
        defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: file)) }
        ScriptedReplies.load([(502, [:], "{}"), (502, [:], "{}"), Self.ok])
        let client = engine { XCTAssertEqual($0, 0.5) }
        do {
            _ = try await EngineTranscriptionService(engine: client).transcribe(
                audioURL: file, durationSeconds: 1, context: DictationContext(screenTerms: ["Spanner"]))
            XCTFail("unexpected third upload")
        } catch let error as TranscriptionError {
            XCTAssertEqual(error, .network("http_502"))
        }
        XCTAssertEqual(fields, ["terms+lang", "+lang"])
    }

    func testNoEarlyRetryOrAutomaticRetryAfterRefusal() async throws {
        let delay: ScriptedReplies.Reply = (503, ["Retry-After": "4"], "{}")
        let long: ScriptedReplies.Reply = (503, ["Retry-After": "9"], "{}")
        let denied: ScriptedReplies.Reply = (429, ["Retry-After": "1", "X-Should-Retry": "false"], "{}")
        for (reply, budget, expected) in [
            (delay, 4.0, TranscriptionError.retryAfter(Self.epoch.addingTimeInterval(4))),
            (long, 12, .retryAfter(Self.epoch.addingTimeInterval(9))),
            (denied, 12, .retryManually),
        ] {
            ScriptedReplies.load([reply, Self.ok])
            let error = try await failure(engine(), deadline: budget)
            XCTAssertEqual(error, expected)
            XCTAssertEqual(ScriptedReplies.served, 1)
        }
        ScriptedReplies.load([delay, delay, Self.ok])
        let error = try await failure(engine { XCTAssertEqual($0, 4) })
        XCTAssertEqual(error, .retryAfter(Self.epoch.addingTimeInterval(4)))
        XCTAssertEqual(ScriptedReplies.served, 2)
    }

    func testBudgetsUseOnlyDocumentedUTCResets() async throws {
        for source in OpenRouter.budgetSources {
            let budget = try XCTUnwrap(OpenRouter.Budget(rawValue: source))
            let manual = TranscriptionError.openRouterLimit(budget, reset: nil)
            let reset = TranscriptionError.openRouterLimit(budget, reset: Date(timeIntervalSince1970: 1799020800))
            for (instant, expected) in [
                ("null", manual), (#""invalid""#, manual),
                (#""2027-01-04T00:00:00ZjunkZ""#, manual), (#""2027-02-31T00:00:00Z""#, manual),
                (#""2027-01-04T00:00:00.000Z""#, reset), (#""2027-01-04T00:00:00Z""#, reset),
            ] {
                let body = #"{"error":{"metadata":{"limit_source":"\#(source)","resets_at":\#(instant)}}}"#
                ScriptedReplies.load([(403, ["Retry-After": "1"], body), Self.ok])
                let error = try await failure(engine())
                XCTAssertEqual(error, expected)
                XCTAssertEqual(ScriptedReplies.served, 1)
            }
        }
        ScriptedReplies.load([(402, ["Retry-After": "1"], "{}"), Self.ok])
        let error = try await failure(engine())
        XCTAssertEqual(error, .openRouterLimit(.credits, reset: nil))
        XCTAssertEqual(ScriptedReplies.served, 1)
    }

    func testCancelledWaitCannotSendAgain() async throws {
        ScriptedReplies.load([(503, ["Retry-After": "4"], "{}"), Self.ok])
        do {
            _ = try await dictate(engine { _ in throw CancellationError() })
            XCTFail("completed after cancellation")
        } catch is CancellationError {
            XCTAssertEqual(ScriptedReplies.served, 1)
        }
    }

    func testRedirectsCannotAuthorizeOrResend() async throws {
        let redirect = RefuseUploadRedirects()
        let session = URLSession(configuration: .ephemeral, delegate: redirect, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: OpenRouterUpload.url)
        let differentHost = try XCTUnwrap(URL(string: "https://other.invalid/new"))
        for status in [302, 307, 308] {
            let headers = ["Location": differentHost.absoluteString]
            let response = try XCTUnwrap(HTTPURLResponse(
                url: OpenRouterUpload.url, statusCode: status, httpVersion: nil, headerFields: headers))
            let target = await withCheckedContinuation { continuation in
                redirect.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                    newRequest: URLRequest(url: differentHost)) { request in
                    continuation.resume(returning: request)
                }
            }
            XCTAssertNil(target)
            ScriptedReplies.load([(status, headers, "{}"), Self.ok])
            let error = try await failure(engine())
            XCTAssertEqual(error, .retryManually)
            XCTAssertEqual(ScriptedReplies.served, 1)
        }
    }

    func testRejectedProviderTextIsNeverPersisted() async throws {
        let body = #"{"error":{"message":"PRIVATE_FIXTURE"}}"#
        for status in [400, 403, 404, 413, 415, 418] {
            ScriptedReplies.load(Array(repeating: (status, [:], body), count: 6))
            let error = try await failure(engine { _ in })
            XCTAssertFalse(String(describing: error).contains("PRIVATE_FIXTURE"))
        }
    }
}
