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
                        "endpointOverride", "modelOverride.openRouter", "spokenLanguages", "microsoftResource",
                        "appleSpeechLocale", "microsoftStreamingDeployment", "dictionaryEntries"]
        + [.meta, .openAI, .elevenLabs, .microsoft, .xai].map(SettingsStore.modelOverrideKey)
    private var saved: [Any?] = []
    private let settings = SettingsStore()

    override func setUp() async throws {
        try await super.setUp()
        saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    override func tearDown() async throws {
        ScriptedReplies.load([])
        for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) }
        try await super.tearDown()
    }

    private typealias Provider = SettingsStore.TranscriptionProvider

    private func uploads(key: @escaping @Sendable () -> String?) -> [(Provider, any TranscriptionEngine)] {
        let replies = [ScriptedReplies.self]
        return [
            (.meta, MetaEngine(client: MetaClient(apiKey: key, protocolClasses: replies))),
            (.openAI, OpenAIEngine(apiKey: key, protocolClasses: replies)),
            (.elevenLabs, ElevenLabsEngine(apiKey: key, clean: { true }, protocolClasses: replies)),
            (.xai, GrokEngine(apiKey: key, clean: { true }, protocolClasses: replies)),
            (.microsoft, MicrosoftEngine(apiKey: key, resource: { SettingsStore().microsoftResource },
                                         clean: { true }, protocolClasses: replies)),
        ]
    }

    func testHeadersAndReceiptsUseTheOriginalSelection() async throws {
        let audio = try AppleSpeechTests.writeSilentCAF()
        defer { try? FileManager.default.removeItem(at: audio) }
        settings.setMicrosoftResource("work-a")
        for (provider, engine) in uploads(key: { " fixture-key " }) {
            settings.setModelOverride("selection-model", for: provider)
            var selection = DictationContext(screenTerms: ["FixtureTerm"])
            selection.select(provider)
            settings.setModelOverride("next-model", for: provider)
            let body = #"{"text":"Words","transcript":"Words","combinedPhrases":[{"text":"Words"}]}"#
            ScriptedReplies.load([(400, [:], "{}"), (200, [:], body)])
            let result = try await EngineTranscriptionService(engine: engine).transcribe(
                audioURL: audio, durationSeconds: 1, context: selection
            )
            XCTAssertEqual(result.rawTranscript, "Words")
            XCTAssertEqual(result.modelID, "selection-model")
            XCTAssertEqual(ScriptedReplies.exchanges.count, 2)
            for (request, multipart) in ScriptedReplies.exchanges {
                let expected = switch provider {
                case .microsoft: ("Ocp-Apim-Subscription-Key", "fixture-key")
                case .elevenLabs: ("xi-api-key", "fixture-key")
                default: ("Authorization", "Bearer fixture-key")
                }
                XCTAssertEqual(request.value(forHTTPHeaderField: expected.0), expected.1)
                XCTAssertTrue(multipart.contains("selection-model"), provider.rawValue)
                XCTAssertFalse(multipart.contains("next-model"))
                if provider == .microsoft {
                    XCTAssertEqual(request.url?.host, "work-a.cognitiveservices.azure.com")
                }
            }
        }
    }

    func testMalformedOrMissingKeyCannotSendRecordingOrValidation() async throws {
        let audio = try AppleSpeechTests.writeSilentCAF()
        defer { try? FileManager.default.removeItem(at: audio) }
        settings.setMicrosoftResource("work-a")
        for key in [nil, "", "   ", "a\nb", "a\rb", "a b", "a\u{0}b", "a\u{7f}b", "α"] as [String?] {
            ScriptedReplies.load(Array(repeating: (401, [:], "{}"), count: 16))
            for (provider, engine) in uploads(key: { key }) {
                var selection = DictationContext()
                selection.select(provider)
                do {
                    _ = try await engine.forRequest(context: selection)
                        .transcribe(cafURL: audio, keywords: [], deadline: 3)
                    XCTFail("An invalid key succeeded")
                } catch { XCTAssertEqual(error as? TranscriptionError, .auth, provider.rawValue) }
            }
            let client = GeminiClient(apiKey: { key }, protocolClasses: [ScriptedReplies.self])
            let router = OpenRouterEngine(apiKey: { key }, protocolClasses: [ScriptedReplies.self])
            let azure = MicrosoftEngine(apiKey: { key }, resource: { "work-a" }, clean: { true },
                                        protocolClasses: [ScriptedReplies.self])
            for result in [await client.validateKey(endpoint: GeminiConfig().endpoint),
                           await router.validateKey(), await azure.validateKey()] {
                guard case .rejected = result else { return XCTFail("Malformed key check was not rejected") }
            }
            XCTAssertEqual(ScriptedReplies.served, 0)
        }
    }

    func testActualUploadsStopAtMediaRefusalEvenWithBothHints() async throws {
        let audio = try AppleSpeechTests.writeSilentCAF()
        defer { try? FileManager.default.removeItem(at: audio) }
        settings.setMicrosoftResource("work-a")
        for (provider, engine) in uploads(key: { "fixture" }) {
            for code in [413, 415] {
                for hints in 0..<4 {
                    settings.setSpokenLanguages(hints & 1 == 0 ? .automatic : SpokenLanguages(["en"]))
                    var selection = DictationContext(screenTerms: hints & 2 == 0 ? [] : ["FixtureScreenHint"])
                    selection.select(provider)
                    ScriptedReplies.load(Array(repeating: (code, [:], #"{"message":"FixtureScreenHint"}"#), count: 5))
                    do {
                        _ = try await EngineTranscriptionService(engine: engine).transcribe(
                            audioURL: audio, durationSeconds: 1, context: selection
                        )
                        XCTFail("Expected a media refusal")
                    } catch let error as TranscriptionError {
                        guard case .badRequest(let detail) = error else { return XCTFail("Wrong classification") }
                        XCTAssertTrue(AudioLimits.isLimitMessage(detail))
                        XCTAssertFalse(detail.contains("FixtureScreenHint"))
                        XCTAssertEqual(ScriptedReplies.served, 1, "\(provider) \(hints) \(code)")
                    }
                }
            }
        }
    }

    func testRevocationAcrossKeyLookupRefusesAzureBeforePosting() async throws {
        let audio = try AppleSpeechTests.writeSilentCAF()
        defer {
            try? FileManager.default.removeItem(at: audio)
            KeychainStore.resetMemory()
        }
        for replaceKey in [false, true] {
            settings.setMicrosoftResource("work-a")
            var selection = DictationContext()
            selection.select(.microsoft)
            let engine = MicrosoftEngine(apiKey: {
                if replaceKey { KeychainStore.remember(key: "replacement", .microsoft) }
                else { SettingsStore().setMicrosoftResource("personal-b") }
                return "fixture"
            }, resource: { SettingsStore().microsoftResource }, clean: { false },
            protocolClasses: [ScriptedReplies.self])
            ScriptedReplies.load([(200, [:], #"{"combinedPhrases":[{"text":"unwanted"}]}"#)])
            do {
                _ = try await engine.forRequest(context: selection).transcribe(cafURL: audio, keywords: [], deadline: 3)
                XCTFail("Dispatched after revocation")
            } catch { XCTAssertEqual(error as? TranscriptionError, .retryManually) }
            XCTAssertEqual(ScriptedReplies.served, 0)
            XCTAssertFalse(selection.authorizationIsCurrent)
        }
    }

    func testRemovedKeyIsAnActionableFailureBeforeDispatch() async throws {
        let audio = try AppleSpeechTests.writeSilentCAF()
        defer { try? FileManager.default.removeItem(at: audio); KeychainStore.resetMemory() }
        settings.setMicrosoftResource("work-a")
        for provider in [Provider.gemini, .microsoft, .openRouter] {
            let account = try XCTUnwrap(provider.keychainAccount)
            KeychainStore.remember(key: "first", account)
            var selection = DictationContext()
            selection.select(provider)
            // A deletion changes the version and leaves no usable key.
            KeychainStore.resetMemory()
            KeychainStore.recordPresence(false, account)
            ScriptedReplies.load([(401, [:], "{}")])
            let service: any TranscriptionServicing
            switch provider {
            case .gemini:
                service = GeminiTranscriptionService(client: GeminiClient(
                    apiKey: { nil }, protocolClasses: [ScriptedReplies.self]))
            case .openRouter:
                service = EngineTranscriptionService(engine: OpenRouterEngine(
                    apiKey: { nil }, protocolClasses: [ScriptedReplies.self]))
            default:
                service = EngineTranscriptionService(engine: MicrosoftEngine(
                    apiKey: { nil }, resource: { "work-a" }, clean: { true },
                    protocolClasses: [ScriptedReplies.self]))
            }
            do {
                _ = try await service.transcribe(audioURL: audio, durationSeconds: 1, context: selection)
                XCTFail("Missing credential accepted")
            } catch { XCTAssertEqual(error as? TranscriptionError, .auth, provider.rawValue) }
            XCTAssertEqual(ScriptedReplies.served, 0)
        }
    }

    func testInterruptedGatewayOrBrokerAuthorizationKeepsTheOriginalRetry() async throws {
        defer { KeychainStore.resetMemory() }
        for provider in [Provider.gemini, .openRouter] {
            settings.setTranscriptionProvider(provider)
            let account = try XCTUnwrap(provider.keychainAccount)
            for recover in [true, false] {
                let folder = try makeRow(recover ? .recorded : .queuedForRetry, code: recover ? nil : "offline")
                try bind(folder)
                stub.answerAll { _ in
                    KeychainStore.remember(key: "replacement", account)
                    throw TranscriptionError.retryManually
                }
                let queue = makeQueue()
                if recover { await RecoveryScanner(store: store, transcription: stub).scanAndRecover() }
                else { await queue.drain() }
                XCTAssertEqual(meta(folder).status, .queuedForRetry)
                stub.answerAll { _ in .init(rawTranscript: "test", cleanedTranscript: "test", modelID: "test") }
                await queue.drain(trigger: .apiKeyChanged)
                XCTAssertEqual(meta(folder).status, .recovered)
            }
        }
    }

    func testRevokedAttemptCanResumeAtOriginalResourceButRedirectRequiresRetry() async throws {
        settings.setTranscriptionProvider(.microsoft)
        for recovery in [true, false] {
            settings.setMicrosoftResource("work-a")
            let folder = try makeRow(recovery ? .recorded : .queuedForRetry, code: recovery ? nil : "offline")
            try bind(folder)
            stub.answerAll { _ in
                SettingsStore().setMicrosoftResource("personal-b")
                throw TranscriptionError.retryManually
            }
            let queue = makeQueue()
            if recovery { await RecoveryScanner(store: store, transcription: stub).scanAndRecover() }
            else { await queue.drain() }
            XCTAssertEqual(meta(folder).status, .queuedForRetry)
            XCTAssertNil(meta(folder).retryAttempts)
            settings.setMicrosoftResource("work-a")
            stub.answerAll { _ in .init(rawTranscript: "ok", cleanedTranscript: "ok", modelID: "test") }
            await queue.drain(trigger: .apiKeyChanged)
            XCTAssertEqual(meta(folder).status, .recovered)
        }
        let refused = try makeRow(.queuedForRetry, code: "offline")
        try bind(refused)
        stub.answerAll { _ in throw TranscriptionError.retryManually }
        await makeQueue().drain()
        XCTAssertEqual(meta(refused).errorCode, "manual_retry")
    }

    func testLateLiveSetupUsesTheOriginalBindingAndStopsWhenRevoked() async throws {
        defer { KeychainStore.resetMemory() }
        for provider in [Provider.microsoft, .xai] {
            let account = try XCTUnwrap(provider.keychainAccount)
            KeychainStore.remember(key: "fixture", account)
            settings.setMicrosoftResource("work-a")
            settings.setMicrosoftStreamingDeployment("first")
            settings.setModelOverride("first", for: .xai)
            var selection = DictationContext()
            selection.select(provider)
            settings.setMicrosoftStreamingDeployment("second")
            settings.setModelOverride("second", for: .xai)
            let live = try XCTUnwrap(ProviderServices.liveSession(for: selection, vocabulary: { [] }))
            XCTAssertEqual(live.modelID, "first-live")
            if provider == .xai {
                let url = GrokLiveDialect.url(keywords: [], clean: false, model: try XCTUnwrap(selection.liveModel))
                XCTAssertTrue(url.absoluteString.contains("model=first"))
            }
            await live.session.abort()
            KeychainStore.remember(key: "replacement", account)
            XCTAssertNil(ProviderServices.liveSession(for: selection, vocabulary: { [] }))
            selection.select(provider)
            settings.setMicrosoftResource("personal-b")
            XCTAssertEqual(selection.authorizationIsCurrent, provider == .xai)
        }
        settings.setAppleSpeechLocale(Locale(identifier: "nl-NL"))
        var selection = DictationContext()
        selection.select(.appleSpeech)
        settings.setAppleSpeechLocale(Locale(identifier: "de-DE"))
        let apple = AppleSpeechEngine(locale: { XCTFail("Selection was already made"); return nil })
        let bound = apple.forRequest(context: selection)
        XCTAssertEqual(bound.requestedLocale.identifier(.bcp47), "nl-NL")
    }

    private func bind(_ folder: URL) throws {
        var row = meta(folder)
        row.bind(to: try XCTUnwrap(DictationContext.manualRetrySelection()))
        XCTAssertTrue(store.persist(meta: row, folder: folder))
    }

    func testAzureResourceIsPartOfQueuedAndInterruptedDestination() async throws {
        settings.setTranscriptionProvider(.microsoft)
        settings.setMicrosoftResource("Work-A")
        let queued = try makeRow(.queuedForRetry, code: "offline")
        let crash = try makeRow(.recorded)
        try bind(queued)
        try bind(crash)
        let digest = meta(queued).endpointID
        XCTAssertNotNil(digest)
        let encoded = try String(contentsOf: FileLayout.metaJSON(in: queued), encoding: .utf8)
        XCTAssertFalse(encoded.localizedCaseInsensitiveContains("work-a"))
        settings.setMicrosoftResource("personal-b")
        let db = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
        await RecoveryScanner(store: db, transcription: stub).scanAndRecover()
        let queue = RetryQueue(store: db, transcription: stub, isOnline: { true })
        for trigger in RetryQueue.DrainTrigger.allCases { await queue.drain(trigger: trigger) }
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(crash).errorCode, "waiting_model")
        XCTAssertNil(meta(queued).retryAttempts)
        stub.answerAll { _ in throw TranscriptionError.offline }
        let failed = await queue.retrySingle(record(queued))
        XCTAssertEqual(failed, .waitingForOriginalService)
        XCTAssertEqual(meta(queued).endpointID, digest)
        await queue.drain()
        XCTAssertEqual(stub.callCount, 1)
        settings.setMicrosoftResource("  WORK-a  ")
        stub.answerAll { _ in .init(rawTranscript: "words", cleanedTranscript: "Words", modelID: "test") }
        await queue.drain(trigger: .apiKeyChanged)
        XCTAssertEqual(stub.callCount, 3)
        XCTAssertEqual(meta(queued).status, .recovered)
        XCTAssertEqual(meta(crash).status, .recovered)
        settings.setMicrosoftResource("personal-b")
        let result = await queue.retrySingle(record(queued))
        XCTAssertEqual(result, .recovered)
        XCTAssertNotEqual(meta(queued).endpointID, digest)
        XCTAssertTrue(meta(queued).matchesSelection(.microsoft))
    }

    func testGatewayRestoreReleasesOnlyTheNewestInterruptedRow() async throws {
        settings.setTranscriptionProvider(.gemini)
        let older = try makeRow(.recorded, age: 3600)
        let newest = try makeRow(.recorded, age: 90)
        try bind(older)
        try bind(newest)
        settings.setEndpointOverride("https://gateway.example")
        await RecoveryScanner(store: store, transcription: stub).scanAndRecover()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(newest).errorCode, "waiting_model")
        XCTAssertEqual(meta(older).errorCode, "recovered")
        settings.setEndpointOverride(nil)
        await makeQueue().drain(trigger: .transcriptionConfigChanged)
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertEqual(meta(newest).status, .recovered)
        XCTAssertEqual(meta(older).errorCode, "recovered")
    }

    func testFixedHostRequestsRememberTheModelFromSelectionThroughTheReceipt() throws {
        let client = MetaClient(apiKey: { nil })
        let engines: [(SettingsStore.TranscriptionProvider, any TranscriptionEngine)] = [
            (.meta, MetaEngine(client: client)), (.openAI, OpenAIEngine(apiKey: { nil })),
            (.elevenLabs, ElevenLabsEngine(apiKey: { nil }, clean: { true })),
            (.xai, GrokEngine(apiKey: { nil }, clean: { true })),
            (.microsoft, MicrosoftEngine(apiKey: { nil }, resource: { "work" }, clean: { true })),
        ]
        for (provider, engine) in engines {
            settings.setModelOverride("selection-model", for: provider)
            var selection = DictationContext()
            selection.select(provider)
            settings.setModelOverride("later-model", for: provider)
            let first = engine.forRequest(context: selection)
            XCTAssertEqual(first.modelID, "selection-model", provider.rawValue)
            selection.select(provider)
            let second = engine.forRequest(context: selection)
            settings.setModelOverride(nil, for: provider)
            XCTAssertEqual(first.modelID, "selection-model", provider.rawValue)
            XCTAssertEqual(second.modelID, "later-model", provider.rawValue)
        }
    }

    func testMultipartErrorsDoNotEchoHintsOrRetryTheSameMedia() async throws {
        let http = EngineHTTP(auth: { ["Authorization": "Bearer example"] }, protocolClasses: [ScriptedReplies.self])
        defer { ScriptedReplies.load([]) }
        for status in [400, 404, 413, 415, 422] {
            ScriptedReplies.load(Array(repeating: (status, [:], #"{"message":"FixtureScreenHint"}"#), count: 4))
            do {
                _ = try await SpokenLanguages.sending(["en"], none: []) { @Sendable _ in
                    try await http.post(OpenAI.host, multipart: Multipart(), deadline: 4,
                                        label: OpenAI.model, error: OpenAI.httpError)
                }
                XCTFail("Expected HTTP \(status)")
            } catch let error as TranscriptionError {
                XCTAssertFalse(String(describing: error).contains("FixtureScreenHint"))
                XCTAssertEqual(ScriptedReplies.served, [400, 422].contains(status) ? 2 : 1)
            }
        }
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
            XCTAssertEqual(outcome, .manualRetryRequired)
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
