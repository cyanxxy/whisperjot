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

// Regression cases in docs/design/transcription. Google Interactions and Live
// Transcribe, OpenRouter GET /key and STT references checked 2026-12-30.
final class ProviderContractVerificationTests: XCTestCase {
    func testMissingTextIsNotSilence() throws {
        func parse(_ parts: String) throws -> GeminiClient.InteractionResponse {
            let body = #"{"status":"completed","steps":[{"type":"model_output","content":[\#(parts)]}]}"#
            return try GeminiClient.parseInteraction(from: Data(body.utf8))
        }
        XCTAssertEqual(try parse(#"{"type":"text","text":""}"#).text, "")
        XCTAssertThrowsError(try parse(#"{"type":"text"}"#)) { error in
            guard case TranscriptionError.network = error else { return XCTFail("G1: \(error)") }
        }
        XCTAssertThrowsError(try parse(#"{"type":"text","text":"first"},{"type":"text","text":42}"#)) { error in
            guard case TranscriptionError.network = error else { return XCTFail("G1: \(error)") }
        }
    }

    func testRateLimitCodeOutranksKeyWording() {
        for (code, expected) in [("quota_exceeded", TranscriptionError.rateLimitedDaily),
                                 ("rate_limit_exceeded", .rateLimitedTransient),
                                 ("too_many_requests", .rateLimitedTransient)] {
            let body = #"{"error":{"code":"\#(code)","message":"Limit for this API key"}}"#
            XCTAssertEqual(GeminiClient.httpError(status: 429, data: Data(body.utf8), modelLabel: "test",
                                                   modelIsInPath: false), expected, "G2: \(code)")
        }
    }

    func testMalformedLiveTextCannotClearSmartDictation() {
        let clear = #"{"serverContent":{"inputTranscription":{"text":""}}}"#
        XCTAssertEqual(LiveProtocol.decode(Data(clear.utf8), smart: true), [.final("")])
        let bad = #"{"serverContent":{"inputTranscription":{"text":7},"turnComplete":true}}"#
        XCTAssertFalse(LiveProtocol.decode(Data(bad.utf8), smart: true).contains(.final("")), "G3")
    }

    func testLiveTurnWithWorkPendingIsNotComplete() {
        let frame = #"{"serverContent":{"turnComplete":true,"interactionStatus":"IN_PROGRESS"}}"#
        XCTAssertFalse(LiveProtocol.decode(Data(frame.utf8)).contains(.turnComplete), "G3")
    }

    func testMissingGoogleKeyStopsBeforeUploading() async throws {
        let client = GeminiClient(apiKey: { nil }, protocolClasses: [ScriptedReplies.self])
        ScriptedReplies.load([(401, [:], "{}")])
        defer { ScriptedReplies.load([]) }
        do {
            _ = try await client.transcribeInteraction(audio: Data([1, 2]), model: "fixture",
                endpoint: GeminiConfig().endpoint, mode: .verbatim, customVocabulary: [], deadline: 30)
            XCTFail("G6: expected an authentication error")
        } catch TranscriptionError.auth {
            XCTAssertEqual(ScriptedReplies.served, 0, "G6: audio went to the transport without a key")
        }
    }

    func testGoogleKeyCheckNeedsAModelList() async {
        let client = GeminiClient(apiKey: { "fixture" }, protocolClasses: [ScriptedReplies.self])
        defer { ScriptedReplies.load([]) }
        for (body, expected) in [(#"{"models":[{"name":"models/example"}]}"#, GeminiClient.KeyCheck.valid),
                                 ("<html>", .unreachable)] {
            ScriptedReplies.load([(200, [:], body)])
            let result = await client.validateKey(endpoint: GeminiConfig().endpoint)
            XCTAssertEqual(ScriptedReplies.served, 1)
            XCTAssertEqual(result, expected, "G10: \(body)")
        }
    }

    func testOpenRouterRequestRetainsItsModelAfterAnEdit() {
        let settings = SettingsStore()
        let key = SettingsStore.modelOverrideKey(.openRouter)
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        settings.setModelOverride("openai/gpt-transcribe", for: .openRouter)
        let engine = OpenRouterEngine(apiKey: { "fixture" }, protocolClasses: [ScriptedReplies.self])
        let request = engine.forRequest()
        settings.setModelOverride("google/gemini-3.5-transcribe", for: .openRouter)
        XCTAssertEqual(request.modelID, "openai/gpt-transcribe", "O1")
        XCTAssertEqual(engine.forRequest().modelID, "google/gemini-3.5-transcribe")
    }

    func testOpenRouterKeyRole() async {
        let engine = OpenRouterEngine(apiKey: { "fixture" }, protocolClasses: [ScriptedReplies.self])
        defer { ScriptedReplies.load([]) }
        for (body, expected) in [
            (#"{"data":{"is_management_key":false}}"#, "valid"),
            (#"{"data":{"is_management_key":true}}"#, "rejected"),
            (#"{"data":{"is_provisioning_key":true}}"#, "rejected"),
            (#"{"error":{"code":401}}"#, "unverified"),
            ("<html>", "unverified"),
        ] {
            ScriptedReplies.load([(200, [:], body)])
            let actual = switch await engine.validateKey() {
            case .valid: "valid"
            case .rejected: "rejected"
            case .unreachable: "unverified"
            }
            XCTAssertEqual(ScriptedReplies.served, 1)
            XCTAssertEqual(actual, expected, "O2: \(body)")
        }
    }

    func testOneInvalidTermCannotDisableLaterHints() {
        XCTAssertTrue(OpenRouter.refusesKeyterms(.badRequest("The selected model does not support keyterms.")))
        XCTAssertFalse(OpenRouter.refusesKeyterms(.badRequest("keyterms[0] is too long")), "O5")
    }

    func testOpenRouterMediaRefusalStopsHintRetries() async throws {
        let audio = try AppleSpeechTests.writeSilentCAF()
        let settings = SettingsStore()
        let defaults = UserDefaults.standard
        let keys = ["spokenLanguages", "dictionaryEntries", SettingsStore.modelOverrideKey(.openRouter)]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) }
            ScriptedReplies.load([])
            XCTAssertNoThrow(try FileManager.default.removeItem(at: audio))
        }
        settings.setModelOverride("openai/gpt-transcribe", for: .openRouter)
        settings.setSpokenLanguages(SpokenLanguages(["en"]))
        defaults.removeObject(forKey: "dictionaryEntries")
        let engine = OpenRouterEngine(apiKey: { "fixture" }, protocolClasses: [ScriptedReplies.self])
        let service = EngineTranscriptionService(engine: engine)
        for status in [413, 415] {
            ScriptedReplies.load(Array(repeating: (status, [:], "{}"), count: 8))
            do {
                _ = try await service.transcribe(audioURL: audio, durationSeconds: 1,
                                                context: DictationContext(screenTerms: ["Kubernetes"]))
                XCTFail("O5: expected media refusal")
            } catch TranscriptionError.badRequest {
                let first = try XCTUnwrap(ScriptedReplies.bodies.first)
                XCTAssertTrue(first.contains("keyterms[]") && first.contains("name=\"language\""))
                XCTAssertEqual(ScriptedReplies.served, 1, "O5: HTTP \(status)")
            }
        }
    }

    func testApplyingABatchOnlyModelIsRejected() {
        let model = "mistralai/voxtral-mini-transcribe-3-1"
        XCTAssertNil(SettingsStore.modelOverrideProblem(model, for: .openRouter))
        XCTAssertNotNil(SettingsStore.modelOverrideProblem(model + ":batch", for: .openRouter), "O6")
    }

    func testPickerKeepsOneValidEntryPerModel() {
        let item = #"{"id":"openai/gpt-transcribe"}"#
        for list in ["\(item),null", "\(item),\(item)"] {
            let body = #"{"data":[\#(list)]}"#
            XCTAssertEqual(OpenRouter.catalog(from: Data(body.utf8)).map(\.id), ["openai/gpt-transcribe"], "O7")
        }
    }

    func testOpenRouterErrorCannotBecomeCompleteText() throws {
        XCTAssertEqual(try OpenRouter.extractText(from: Data(#"{"text":""}"#.utf8)), "")
        let body = #"{"text":"first","error":{"code":502,"message":"provider failed"}}"#
        XCTAssertThrowsError(try OpenRouter.extractText(from: Data(body.utf8)), "Contradictory OpenRouter reply") { error in
            guard case TranscriptionError.network = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }
}
