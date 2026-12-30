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

@MainActor
final class TranscriptionTargetTests: RetryFixture {
    private let keys = ["transcriptionProvider", "ggufModel", "previousGGUFModel", "tinyASRSelection",
                        "endpointOverride", "modelOverride.openRouter", "spokenLanguages"]
    private var saved: [Any?] = []
    private let settings = SettingsStore()

    override func setUp() async throws {
        try await super.setUp()
        saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    override func tearDown() async throws {
        for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) }
        try await super.tearDown()
    }

    private func bind(_ folder: URL) throws {
        var row = meta(folder)
        row.bind(to: try XCTUnwrap(DictationContext.manualRetrySelection()))
        XCTAssertTrue(store.persist(meta: row, folder: folder))
    }

    func testUnknownServiceBlocksAllDispatchEvenWithACachedKey() async throws {
        let queued = try makeRow(.queuedForRetry, code: "offline")
        let crash = try makeRow(.recorded)
        KeychainStore.remember(key: "fake")
        defer { KeychainStore.resetMemory() }
        UserDefaults.standard.set("future", forKey: "transcriptionProvider")
        XCTAssertNil(settings.selectedProvider)
        XCTAssertNil(settings.onboardingProvider)
        XCTAssertFalse(settings.hasTranscriptionKey)
        XCTAssertNil(DictationContext.manualRetrySelection())
        await RecoveryScanner(store: store, transcription: stub).scanAndRecover()
        let queue = makeQueue()
        await queue.drain(trigger: .launch)
        let retry = await queue.retrySingle(record(queued))
        XCTAssertEqual(retry, .failed)
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertTrue(FileLayout.hasAudio(in: crash))
        settings.setTranscriptionProvider(.gemini)
        await queue.drain()
        XCTAssertEqual(stub.callCount, 1)
    }

    func testTinySelectionSurvivesOlderLocalReaderWithoutSendingAudio() throws {
        XCTAssertNil(TinyASRSelection(packID: "ku", language: "ku"))
        XCTAssertNil(TinyASRSelection(packID: "en-ru-uk", language: "en,ru"))
        XCTAssertNil(TinyASRSelection(packID: "en-ru-uk", language: "fa"))
        let choice = try XCTUnwrap(TinyASRSelection(packID: "fa", language: "fa"))
        let defaults = UserDefaults.standard
        settings.setGGUFModel("previous")
        settings.setTinyASRSelection(choice)
        settings.setTranscriptionProvider(.tinyASR)
        XCTAssertEqual(defaults.string(forKey: "transcriptionProvider"), "gguf")
        XCTAssertNil(GGUFCatalog.artifact(id: try XCTUnwrap(defaults.string(forKey: "ggufModel"))))
        XCTAssertEqual(settings.onboardingProvider, .tinyASR)
        XCTAssertNil(settings.transcriptionProvider.keychainAccount)
        XCTAssertFalse(settings.hasTranscriptionKey)
        XCTAssertTrue(SettingsStore.TranscriptionProvider.offered.contains(.tinyASR))
        settings.setSpokenLanguages(SpokenLanguages(["en"]))
        let target = try XCTUnwrap(DictationContext.manualRetrySelection())
        XCTAssertTrue(target.accepts(from: settings)("سلام"))
        XCTAssertFalse(target.accepts(from: settings)("你好"))
        settings.setTinyASRSelection(TinyASRSelection(packID: "en-fa", language: "fa"))
        XCTAssertEqual(target.tinyASRSelection, choice)
        var row = SessionMeta(id: UUID(), startedAt: clock, status: .recording)
        row.bind(to: target)
        XCTAssertEqual(row.provider, "tinyasr")
        XCTAssertEqual(row.requestedModel, "tinyasr/fa/fa")
        XCTAssertEqual(row.requestedRevision, TinyASRCatalog.revision)
        XCTAssertFalse(row.matchesSelection(.tinyASR))
        settings.setTranscriptionProvider(.gguf)
        XCTAssertEqual(defaults.string(forKey: "ggufModel"), "previous")
        XCTAssertNil(defaults.object(forKey: "previousGGUFModel"))
        settings.setTranscriptionProvider(.gemini)
        defaults.set("tinyasr", forKey: "ggufModel") // interrupted switch
        XCTAssertNil(settings.selectedProvider)
        XCTAssertNil(settings.onboardingProvider)
    }

    func testQueuedAndInterruptedRowsWaitForTheOriginalModel() async throws {
        settings.setTranscriptionProvider(.openRouter)
        settings.setModelOverride("openai/gpt-transcribe", for: .openRouter)
        let queued = try makeRow(.queuedForRetry, code: "offline")
        let crash = try makeRow(.transcribing)
        try bind(queued)
        try bind(crash)
        settings.setModelOverride("x-ai/grok-stt-2.0", for: .openRouter)
        await RecoveryScanner(store: store, transcription: stub).scanAndRecover()
        let queue = makeQueue()
        await queue.drain(trigger: .launch)
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(crash).errorCode, "waiting_model")
        settings.setModelOverride("openai/gpt-transcribe", for: .openRouter)
        await queue.drain(trigger: .transcriptionConfigChanged)
        XCTAssertEqual(stub.callCount, 2)
        XCTAssertEqual(meta(queued).status, .recovered)
        XCTAssertEqual(meta(crash).status, .recovered)
    }

    func testFailedManualRetryDoesNotAuthorizeTheNewModel() async throws {
        settings.setTranscriptionProvider(.openRouter)
        settings.setModelOverride("openai/gpt-transcribe", for: .openRouter)
        let row = try makeRow(.queuedForRetry, code: "offline")
        try bind(row)
        settings.setModelOverride("x-ai/grok-stt-2.0", for: .openRouter)
        let choice = try XCTUnwrap(DictationContext.manualRetrySelection())
        settings.setModelOverride("microsoft/mai-transcribe-2.5", for: .openRouter)
        stub.answerAll { _ in throw TranscriptionError.offline }
        let queue = makeQueue()
        let outcome = await queue.retrySingle(record(row), selection: choice)
        XCTAssertEqual(outcome, .waitingForOriginalService)
        XCTAssertEqual(meta(row).requestedModel, "openai/gpt-transcribe")
        await queue.drain()
        XCTAssertEqual(stub.callCount, 1)
        stub.answerAll { _ in .init(rawTranscript: "ok", cleanedTranscript: "ok", modelID: "fixture") }
        let success = await queue.retrySingle(record(row), selection: choice)
        XCTAssertEqual(success, .recovered)
        XCTAssertEqual(meta(row).requestedModel, "x-ai/grok-stt-2.0")
    }

    func testFailedRetryOnAnotherModelPreservesManualOnlyDecision() async throws {
        settings.setTranscriptionProvider(.openRouter)
        settings.setModelOverride("openai/gpt-transcribe", for: .openRouter)
        let row = try makeRow(.failed, code: "manual_retry")
        try bind(row)
        let original = meta(row)
        let queue = makeQueue()
        settings.setModelOverride("x-ai/grok-stt-2.0", for: .openRouter)
        for error in [TranscriptionError.offline, .timeout, .badRequest("fixture")] {
            stub.answerAll { _ in throw error }
            let outcome = await queue.retrySingle(record(row))
            XCTAssertEqual(outcome, error == .offline ? .waitingForOriginalService : .failed)
            XCTAssertEqual(meta(row), original)
        }
        settings.setModelOverride("openai/gpt-transcribe", for: .openRouter)
        await queue.drain(trigger: .networkRestored)
        XCTAssertEqual(stub.callCount, 3)
    }

    func testDailyQuotaPausesPreviouslyOfflineRowsUntilPacificMidnight() async throws {
        settings.setTranscriptionProvider(.gemini)
        let midnight = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-31T08:00:00Z"))
        clock = midnight.addingTimeInterval(-60)
        let queue = makeQueue()
        for manual in [false, true] {
            let row = try makeRow(.queuedForRetry, code: "offline")
            try bind(row)
            stub.answer(row) { _ in throw TranscriptionError.rateLimitedDaily }
            if manual {
                let outcome = await queue.retrySingle(record(row))
                XCTAssertEqual(outcome, .blocked)
            } else {
                await queue.drain()
            }
            XCTAssertEqual(meta(row).errorCode, "quota")
            XCTAssertTrue(FileLayout.hasAudio(in: row))
        }
        clock = midnight.addingTimeInterval(-1)
        await queue.drain()
        await makeQueue().drain(trigger: .launch)
        XCTAssertEqual(stub.callCount, 2)
        stub.answerAll { _ in .init(rawTranscript: "ok", cleanedTranscript: "ok", modelID: "fixture") }
        clock = midnight
        await queue.drain()
        XCTAssertEqual(stub.callCount, 4)
    }

    func testChangedGatewayBlocksAutomaticRetryAndNeverWritesItsURL() async throws {
        let row = try makeRow(.queuedForRetry, code: "offline")
        settings.setEndpointOverride("https://gateway.example/private-path?q=PRIVATE_FIXTURE")
        try bind(row)
        let raw = try String(contentsOf: FileLayout.metaJSON(in: row), encoding: .utf8)
        XCTAssertFalse(raw.contains("PRIVATE_FIXTURE"))
        XCTAssertFalse(raw.contains("gateway.example"))
        settings.setEndpointOverride(nil)
        await makeQueue().drain(trigger: .transcriptionConfigChanged)
        XCTAssertEqual(stub.callCount, 0)
    }

    func testStoredBatchPinCannotSilentlyBecomeGoogle() {
        let pin = "mistralai/voxtral-mini-transcribe-3-1:batch"
        settings.setModelOverride(pin, for: .openRouter)
        XCTAssertEqual(OpenRouter.model, pin)
        XCTAssertNotNil(SettingsStore.modelOverrideProblem(pin, for: .openRouter))
    }

    func testServerDeadlineSurvivesRelaunchWithSubsecondPrecision() async throws {
        settings.setTranscriptionProvider(.openRouter)
        let row = try makeRow(.queuedForRetry, code: "offline")
        let deadline = Date(timeIntervalSince1970: 1_798_900_000.625)
        clock = deadline.addingTimeInterval(-100)
        stub.answerAll { _ in throw TranscriptionError.retryAfter(deadline) }
        await makeQueue().drain()
        XCTAssertEqual(meta(row).retryNotBefore, deadline)
        XCTAssertEqual(meta(row).errorCode, "retry_after")
        clock = deadline.addingTimeInterval(-0.001)
        await makeQueue().drain(trigger: .launch)
        await makeQueue().drain(trigger: .transcriptionConfigChanged)
        XCTAssertEqual(stub.callCount, 1)
        clock = deadline
        stub.answerAll { _ in .init(rawTranscript: "yes", cleanedTranscript: "yes", modelID: "fixture") }
        await makeQueue().drain()
        XCTAssertEqual(stub.callCount, 2)
        XCTAssertEqual(meta(row).status, .recovered)
        XCTAssertNil(meta(row).retryNotBefore)
    }

    func testAWeekOfServerBackoffDoesNotConsumeTheTransportWindow() async throws {
        clock = Date(timeIntervalSinceReferenceDate: 820_000_000.00000036)
        let row = try makeRow(.queuedForRetry, code: "offline")
        let queue = makeQueue()
        stub.answerAll { _ in throw TranscriptionError.timeout }
        await queue.drain()
        XCTAssertEqual(meta(row).retryAttempts, 1)
        let reset = clock.addingTimeInterval(7 * 86_400)
        stub.answerAll { _ in throw TranscriptionError.retryAfter(reset) }
        await queue.drain()
        XCTAssertEqual(meta(row).retryNotBefore, reset)
        clock = reset
        stub.answerAll { _ in .init(rawTranscript: "ok", cleanedTranscript: "ok", modelID: "fixture") }
        await queue.drain()
        XCTAssertEqual(meta(row).status, .recovered)
        XCTAssertEqual(stub.callCount, 3)
    }

    func testOpenRouterBudgetPersistsTheReasonButPresentsLocalGuidance() async throws {
        settings.setTranscriptionProvider(.openRouter)
        for budget in OpenRouter.Budget.allCases {
            for reset in [nil, clock.addingTimeInterval(3600)] {
                let row = try makeRow(.queuedForRetry, code: "offline")
                try bind(row)
                stub.answer(row) { _ in throw TranscriptionError.openRouterLimit(budget, reset: reset) }
                await makeQueue().drain()
                let saved = meta(row)
                XCTAssertEqual(saved.errorMessage, budget.rawValue)
                XCTAssertEqual(saved.errorCode, reset == nil ? "account_action" : "retry_after")
                XCTAssertEqual(saved.retryNotBefore, reset)
                XCTAssertEqual(try store.record(id: saved.id.uuidString)?.errorMessage, budget.guidance)
                XCTAssertTrue(FileLayout.hasAudio(in: row))
                XCTAssertTrue(store.delete(id: saved.id.uuidString, removeFolder: true))
            }
        }
    }

    func testAccountActionAndManualOnlyRowsDoNotRetryAtMidnight() async throws {
        let action = try makeRow(.queuedForRetry, code: "offline")
        let manual = try makeRow(.queuedForRetry, code: "offline", age: 900)
        stub.answer(manual) { _ in throw TranscriptionError.retryManually }
        stub.answer(action) { _ in throw TranscriptionError.accountAction }
        await makeQueue().drain()
        XCTAssertEqual(meta(action).errorCode, "account_action")
        XCTAssertEqual(meta(manual).errorCode, "manual_retry")
        clock = clock.addingTimeInterval(86_400)
        for trigger in [RetryQueue.DrainTrigger.launch, .networkRestored, .transcriptionConfigChanged] {
            await makeQueue().drain(trigger: trigger)
        }
        XCTAssertEqual(stub.callCount, 2)
        await makeQueue().drain(trigger: .apiKeyChanged)
        XCTAssertEqual(stub.callCount, 3)
        XCTAssertEqual(stub.calls.last, action.lastPathComponent)
    }
}
