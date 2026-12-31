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

@preconcurrency import AVFoundation
import Synchronization
import XCTest
@testable import JotCore

/// Whole dictations: key down, speak, key up, text at the cursor, row in History.
///
/// Everything between the microphone hardware and the vendor's server is the
/// shipping code — the coordinator, `AudioCaptureEngine` and its restarts, the
/// CAF, the FLAC encoder, the HTTP client, the parser, the retry queue and the
/// store. Only the two ends are scripted: `ScriptedMicrophone` plays known
/// samples, and `ScriptedReplies` answers the requests and keeps what was sent.
/// So a test can ask the question no unit test can: is what the user said what
/// the service was given?
@MainActor
final class EndToEndDictationTests: XCTestCase {
    private var root: URL!
    private var store: HistoryStore!
    private var inserter: DictationCoordinatorTests.FakeInserter!
    private var coordinator: DictationCoordinator!
    private var service: GeminiTranscriptionService!
    private var heldFor: TimeInterval = 0
    private var wordsMissing: [DictationCoordinator.MissingWords] = []
    private let pressedAt = Date()
    private let savedDefaults = ["transcriptionProvider", "smartTranscription", "smartCleanupPass", "dictionaryEntries", "spokenLanguages",
                                 "ggufModel", "previousGGUFModel", "tinyASRSelection", "modelOverride.openRouter",
                                 "microsoftResource", "endpointOverride", "transcribeModelOverride"]
    private var defaultsBefore: [String: Any] = [:]

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-\(UUID().uuidString)", isDirectory: true)
        FileLayout.overrideRoot = root
        store = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
        for key in savedDefaults {
            defaultsBefore[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        ScriptedReplies.load([])
    }

    override func tearDown() async throws {
        coordinator = nil
        store = nil
        FileLayout.overrideRoot = nil
        for key in savedDefaults { UserDefaults.standard.set(defaultsBefore[key], forKey: key) }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - The words that were said are the words that are sent

    func testOversizedGeminiPartsPreserveEveryFrameAndConcurrentRetriesAreIndependent() async throws {
        let said = Speech.samples(seconds: 2) + [Int16(123)]
        answer(with: [Reply.transcript("Hello.")])
        try await dictate(on: [.speaking(said)])
        let caf = FileLayout.audioCAF(in: try folder())
        async let first = GeminiTranscriptionService.inlineParts(caf, ceiling: 65_536)
        async let retry = GeminiTranscriptionService.inlineParts(caf, ceiling: 65_536)
        let (parts, retried) = try await (first, retry)
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts, retried)
        let samples = try parts.flatMap { data -> [Int16] in
            let url = root.appendingPathComponent("part.flac")
            try data.write(to: url)
            return try Self.samples(of: url)
        }
        XCTAssertEqual(samples.count, said.count)
        XCTAssertTrue(samples == said)
    }

    func testLegacyTonePreferenceCannotSendASecondRequest() async throws {
        UserDefaults.standard.set(true, forKey: "smartCleanupPass")
        // ScriptedReplies only counts requests with a reply available.
        answer(with: [Reply.transcript("Hey, check this out!"), (400, [:], "{}")])
        try await dictate(on: [.speaking(Speech.samples(seconds: 2))])
        XCTAssertEqual(ScriptedReplies.served, 1)
        XCTAssertEqual(inserter.insertedText, "Hey, check this out!")
    }

    func testMalformedGeminiTailCannotInsertAPrefixOrDiscardTheAudio() async throws {
        let reply = #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"first"},{"type":"text","text":7}]}]}"#
        answer(with: Array(repeating: (200, [:], reply), count: 2))
        try await dictate(on: [.speaking(Speech.samples(seconds: 1))])
        XCTAssertNil(inserter.insertedText)
        XCTAssertEqual(try meta().status, .failed)
        XCTAssertTrue(FileLayout.hasAudio(in: try folder()))
        XCTAssertEqual(ScriptedReplies.served, 2)
    }

    #if JOT_TINYASR
    func testLocalTinyASRInstallThroughInsertionAndHistory() async throws {
        guard let directory = ProcessInfo.processInfo.environment["JOT_TINYASR_FIXTURES"] else {
            throw XCTSkip("Set JOT_TINYASR_FIXTURES to the pinned audio and compressed packs")
        }
        let source = URL(fileURLWithPath: directory)
        let selection = try XCTUnwrap(TinyASRSelection(packID: "en-ru-uk", language: "en"))
        let installer = TinyASRInstaller(
            transfer: ModelTransfer(fetch: { url, start, end in
                let file = source.appendingPathComponent(url.lastPathComponent)
                let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
                return .init(status: 206, body: bytes.subdata(in: Int(start)..<Int(end + 1)), finalURL: url, rangeStart: start)
            }, retryPause: .zero),
            validate: { try await TinyASRRuntime.shared.validate(model: $0, vad: $1, languages: $2) },
            unload: { await TinyASRRuntime.shared.unload() }
        )
        try await installer.install(selection.pack) { _ in }
        let settings = SettingsStore()
        settings.setTinyASRSelection(selection)
        settings.setTranscriptionProvider(.tinyASR)
        XCTAssertTrue(settings.hasTranscriptionKey)
        let audio = try Self.samples(of: source.appendingPathComponent("ten-minutes.caf"))
        let expected = "Please bring the green notebook to our meeting on Friday morning."
        let router = RoutingTranscriptionService(gemini: HearsNothing(), others: [
            .tinyASR: try XCTUnwrap(ProviderServices.transcriptionServices()[.tinyASR])
        ])
        try await dictate(on: [.speaking(Array(audio.prefix(64_000)))], heldFor: 4, through: router)
        XCTAssertEqual(inserter.insertedText, expected)
        XCTAssertEqual(try meta().requestedModel, selection.modelID)
        XCTAssertEqual(try meta().modelID, selection.modelID)
        XCTAssertEqual(try meta().provider, "tinyasr")
        XCTAssertEqual(store.records().first?.displayText, expected)
        XCTAssertEqual(ScriptedReplies.served, 0)

        // Interrupt a real ten-minute decode at admission. Use the same
        // runtime and the same two recordings after the foreground turn.
        let short = FileLayout.audioCAF(in: try folder())
        let long = source.appendingPathComponent("ten-minutes.caf")
        var context = DictationContext()
        context.select(.tinyASR)
        let (foreground, resumed) = try await exerciseLocalPriority(
            on: TinyASRRuntime.turn, context: context, saved: long, foreground: short
        ) { url, until in
            try await TinyASRRuntime.shared.transcribe(cafURL: url, selection: selection, until: until)
        }
        XCTAssertEqual(foreground, EngineTranscript(text: expected))
        XCTAssertEqual(resumed, EngineTranscript(text: Array(repeating: expected, count: 4).joined(separator: " ")))
        try await installer.remove(selection.pack)
        XCTAssertFalse(settings.hasTranscriptionKey)
    }
    #endif

    func testADictationSendsExactlyWhatWasSaidAndInsertsTheAnswer() async throws {
        let said = Speech.samples(seconds: 2)
        answer(with: [Reply.transcript("Let's meet on Monday.")])
        try await dictate(on: [.speaking(said)])

        XCTAssertEqual(coordinator.state, .done(.inserted))
        XCTAssertEqual(inserter.insertedText, "Let's meet on Monday.")
        XCTAssertEqual(try uploadedSamples(), said, "the upload is not what was said")
        let row = try XCTUnwrap(store.records().first)
        XCTAssertEqual(row.status, "inserted")
        XCTAssertEqual(row.displayText, "Let's meet on Monday.")
        XCTAssertEqual(try meta().gapMarkers, [])
        XCTAssertEqual(wordsMissing, [])
        XCTAssertEqual(inserter.allowedSubmit, true)
    }

    func testA48kStereoMicrophoneArrivesAtTheServiceAtTheRightSpeed() async throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        answer(with: [Reply.transcript("ok")])
        try await dictate(on: [.speaking(Speech.tone(hertz: 440, seconds: 2, rate: 48_000), format: format)])

        let sent = try uploadedSamples()
        XCTAssertEqual(Double(sent.count) / 16_000, 2, accuracy: 0.05)
        let crossings = zip(sent, sent.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        XCTAssertEqual(Double(crossings) / 2 / 2, 440, accuracy: 5, "wrong speed: the model hears another voice")
    }

    // MARK: - Microphones that misbehave

    /// The Bluetooth failure of 2026-12-25: buffers kept arriving, all the same.
    func testAMicrophoneReplayingOneBufferIsRestartedAndTheLoopIsNeverSent() async throws {
        let before = Speech.samples(seconds: 0.5, cutOff: true)
        let after = Speech.samples(seconds: 1, seed: 7)
        answer(with: [Reply.transcript("the rest")])
        let microphones = try await dictate(on: [.sticking(after: before), .speaking(after)])

        XCTAssertEqual(microphones.started, 2, "the stuck mic was never restarted")
        XCTAssertEqual(try uploadedSamples(), before + after)
        XCTAssertEqual(inserter.insertedText, "the rest")
        XCTAssertEqual(try meta().gapMarkers, [0.5], "the hole must be on record")
        XCTAssertEqual(wordsMissing, [.microphoneDroppedOut])
        XCTAssertEqual(inserter.allowedSubmit, false, "a message with a hole in it is not sent with Return")
    }

    /// The other way a route dies: the first buffers came, so nothing looked
    /// wrong, and then no more did.
    func testAMicrophoneThatGoesQuietMidSentenceIsRestartedAndTheUserIsTold() async throws {
        let before = Speech.samples(seconds: 0.5, cutOff: true)
        let after = Speech.samples(seconds: 1, seed: 7)
        answer(with: [Reply.transcript("the rest")])
        let microphones = try await dictate(on: [.speaking(before), .speaking(after)], stallAfter: 0.2)

        XCTAssertEqual(microphones.started, 2, "the dead mic was never restarted")
        XCTAssertEqual(try uploadedSamples(), before + after)
        XCTAssertEqual(wordsMissing, [.microphoneDroppedOut])
    }

    /// Steady noise with nobody talking over it, loud enough to pass for speech
    /// by level alone: every model writes something for it.
    func testSteadyRoomNoiseIsNotSentToBeTurnedIntoWords() async throws {
        try await dictate(on: [.speaking(Speech.hum(seconds: 2))])

        XCTAssertEqual(coordinator.state, .done(.silent))
        XCTAssertEqual(ScriptedReplies.served, 0)
    }

    func testAMicrophoneThatStaysStuckIsReportedAsTheMicrophoneAndNothingIsSent() async throws {
        let loop = ScriptedMicrophone.Script.sticking(after: Speech.samples(seconds: 0.1, cutOff: true))
        let microphones = try await dictate(on: [loop, loop, loop, loop], heldFor: 4)

        XCTAssertEqual(coordinator.state, .failed(.noAudio), "a dead mic is not a user who said nothing")
        XCTAssertEqual(ScriptedReplies.served, 0, "a loop was sent to be transcribed")
        XCTAssertNil(inserter.insertedText)
        XCTAssertEqual(microphones.started, 1 + StuckInputDetector.maxRestarts)
    }

    /// Digital silence repeats too, and is not a fault: a muted mic, or the
    /// zeros a headset sends before its first real sample.
    func testLeadingDigitalSilenceIsNotMistakenForAStuckMicrophone() async throws {
        let said = [Int16](repeating: 0, count: 16_000) + Speech.samples(seconds: 1)
        answer(with: [Reply.transcript("hello")])
        let microphones = try await dictate(on: [.speaking(said)])

        XCTAssertEqual(microphones.started, 1)
        XCTAssertEqual(try uploadedSamples(), said)
    }

    /// Every dictation on a headset: opening the mic changes the route, macOS
    /// stops the engine, and the recording has to carry on with a new one.
    func testARouteChangeAsTheMicrophoneOpensStillRecordsEverythingAfterIt() async throws {
        let said = Speech.samples(seconds: 1.5)
        answer(with: [Reply.transcript("after the switch")])
        let microphones = try await dictate(on: [.stoppedByRouteChange, .speaking(said)])

        XCTAssertEqual(microphones.started, 2)
        XCTAssertEqual(try uploadedSamples(), said)
        XCTAssertEqual(inserter.insertedText, "after the switch")
    }

    /// "Listening" is a promise that the mic hears you. A headset's first
    /// buffer came 0.7 s after the engine said it had started.
    func testTheListeningCueWaitsForTheFirstSoundNotForTheEngine() async throws {
        answer(with: [Reply.transcript("hello")])
        var heardWhenCued: [Int] = []
        try await dictate(on: [.stoppedByRouteChange, .speaking(Speech.samples(seconds: 1))]) { microphones in
            self.coordinator.onFirstAudio = { heardWhenCued.append(microphones.started) }
        }

        XCTAssertEqual(heardWhenCued, [2], "cued once, by the mic that worked")
    }

    // MARK: - Services that misbehave

    func testARejectedKeyKeepsTheRecordingAndANewKeyRecoversIt() async throws {
        let said = Speech.samples(seconds: 1)
        answer(with: [(403, [:], #"{"error":{"code":403,"message":"API key blocked","details":[{"reason":"API_KEY_SERVICE_BLOCKED"}]}}"#)])
        try await dictate(on: [.speaking(said)])
        XCTAssertEqual(coordinator.state, .failed(.auth))
        XCTAssertNil(inserter.insertedText)

        answer(with: [Reply.transcript("kept")])
        await retryQueue().drain(trigger: .apiKeyChanged)

        XCTAssertEqual(try uploadedSamples(), said, "the retry must send the original recording")
        let row = try XCTUnwrap(store.records().first)
        XCTAssertEqual(row.status, "recovered")
        XCTAssertEqual(row.displayText, "kept")
    }

    /// Gemini refused, so the user switched to Parakeet. The recording waits
    /// for Gemini: Parakeet knows fewer languages, and a switch the other way
    /// would upload audio that was meant to stay on this Mac.
    func testARecordingWaitsForTheServiceItWasMadeFor() async throws {
        let said = Speech.samples(seconds: 1)
        answer(with: [(403, [:], #"{"error":{"code":403,"message":"API key blocked","details":[{"reason":"API_KEY_SERVICE_BLOCKED"}]}}"#)])
        try await dictate(on: [.speaking(said)])
        let queue = RetryQueue(
            store: store,
            transcription: RoutingTranscriptionService(gemini: service, others: [.parakeet: HearsNothing()]),
            isOnline: { true }, audioRetentionDays: { 7 }
        )

        UserDefaults.standard.set("parakeet", forKey: "transcriptionProvider")
        await queue.drain(trigger: .apiKeyChanged)
        XCTAssertEqual(try meta().errorCode, "auth", "the row still waits for Gemini")
        XCTAssertNil(try meta().retryAttempts, "nobody else was asked")

        answer(with: [Reply.transcript("sent at last")])
        UserDefaults.standard.set("gemini", forKey: "transcriptionProvider")
        await queue.drain(trigger: .apiKeyChanged)
        XCTAssertEqual(try uploadedSamples(), said)
        XCTAssertEqual(try XCTUnwrap(store.records().first).displayText, "sent at last")
    }

    private struct HearsNothing: TranscriptionServicing {
        func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
            throw TranscriptionError.emptyTranscript
        }
    }

    func testADroppedConnectionIsSentAgainNotParkedAsOffline() async throws {
        answer(with: [(URLError.Code.networkConnectionLost.rawValue, [:], ""), Reply.transcript("got through")])
        try await dictate(on: [.speaking(Speech.samples(seconds: 1))])

        XCTAssertEqual(ScriptedReplies.served, 2)
        XCTAssertEqual(coordinator.state, .done(.inserted))
        XCTAssertEqual(inserter.insertedText, "got through")
    }

    func testAnEmptyAnswerIsAskedOnceMoreAndThatAnswerWins() async throws {
        answer(with: [Reply.transcript(""), Reply.transcript("second time lucky")])
        try await dictate(on: [.speaking(Speech.samples(seconds: 1))])

        XCTAssertEqual(ScriptedReplies.served, 2)
        XCTAssertEqual(inserter.insertedText, "second time lucky")
    }

    /// "No", said by someone who speaks English and Persian, was typed as the
    /// Bengali "না" on 2026-12-25.
    func testAWordHeardInALanguageTheUserDoesNotSpeakIsAskedForAgain() async throws {
        SettingsStore().setSpokenLanguages(SpokenLanguages(["en", "fa"]))
        answer(with: [Reply.transcript("না"), Reply.transcript("No.")])
        try await dictate(on: [.speaking(Speech.samples(seconds: 1))])

        XCTAssertEqual(inserter.insertedText, "No.")
        XCTAssertFalse(ScriptedReplies.bodies[0].contains("language_codes"), "it would switch smart mode off")
        XCTAssertTrue(ScriptedReplies.bodies[1].contains("language_codes"), "asked the same way, it answers the same")
        XCTAssertFalse(ScriptedReplies.bodies[1].contains("smart"))
    }

    func testAWordHeardWrongTwiceIsNeverTypedAndARetryStillShowsIt() async throws {
        SettingsStore().setSpokenLanguages(SpokenLanguages(["en", "fa"]))
        answer(with: [Reply.transcript("না"), Reply.transcript("না")])
        try await dictate(on: [.speaking(Speech.samples(seconds: 1))])
        XCTAssertNil(inserter.insertedText)
        XCTAssertEqual(coordinator.state, .failed(.validation))

        answer(with: [Reply.transcript("না")])
        let row = try XCTUnwrap(store.records().first)
        let outcome = await retryQueue().retrySingle(row)
        XCTAssertEqual(outcome, .recovered, "asked for by hand, the user is shown what came back")
    }

    func testLoudSpeechWithNoAnswerFailsVisiblyAndKeepsTheRecording() async throws {
        answer(with: [Reply.transcript(""), Reply.transcript("")])
        try await dictate(on: [.speaking(Speech.samples(seconds: 1))])

        XCTAssertEqual(coordinator.state, .failed(.validation))
        XCTAssertEqual(try meta().errorCode, "empty")
        XCTAssertTrue(FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: try folder()).path))
    }

    func testAzureSwitchBeforeLiveSetupOrFallbackCannotRetargetTheRecording() async throws {
        let settings = SettingsStore()
        settings.setTranscriptionProvider(.microsoft)
        let engine = MicrosoftEngine(apiKey: { "fixture" }, resource: { SettingsStore().microsoftResource },
                                     clean: { false }, protocolClasses: [ScriptedReplies.self])
        let server = EngineTranscriptionService(engine: engine)
        let history = try XCTUnwrap(store)
        let said = Speech.samples(seconds: 1)
        for timing in ["beforeSetup", "beforeFallback", "offline"] {
            settings.setMicrosoftResource("work-a")
            let microphones = ScriptedMicrophones([.speaking(said)])
            let cursor = DictationCoordinatorTests.FakeInserter()
            let live = LiveFallbackTests.ScriptedLive(outcome: nil)
            let queue = RetryQueue(store: history, transcription: server, isOnline: { timing != "offline" },
                                   audioRetentionDays: { 0 }, currentProvider: SettingsStore.chosenProvider)
            let c = DictationCoordinator(
                audioFactory: { AudioCaptureEngine(makeGraph: { microphones.next() }) },
                transcription: server, insertion: cursor,
                noiseHandlingEnabled: { false }, currentProvider: SettingsStore.chosenProvider,
                secureInputActive: { false }, makeLiveSession: { selection, _ in
                    XCTAssertEqual(selection.microsoftResource, "work-a")
                    return live
                }
            )
            c.retryQueue = queue
            c.onSessionUpdate = { history.upsert(meta: $0, folder: $1) }
            answer(with: [(200, [:], #"{"combinedPhrases":[{"text":"Words."}]}"#)])
            XCTAssertTrue(c.handle(.begin))
            let folder = try XCTUnwrap(c.activeSessionFolder)
            if timing == "beforeSetup" { settings.setMicrosoftResource("personal-b") }
            try await waitUntil("audio") { microphones.finished }
            if timing == "beforeFallback" { settings.setMicrosoftResource("personal-b") }
            c.handle(.finalize)
            try await waitUntil("answer") { c.state.isTerminal }
            XCTAssertEqual(live.finishedWithFrames != nil, timing == "beforeFallback")
            XCTAssertNil(cursor.insertedText)
            XCTAssertTrue(try Self.samples(of: FileLayout.audioCAF(in: folder)).elementsEqual(said))
            settings.setMicrosoftResource("personal-b")
            let reopened = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
            await RecoveryScanner(store: reopened, transcription: server).scanAndRecover()
            let drain = RetryQueue(store: reopened, transcription: server, isOnline: { true },
                                   audioRetentionDays: { 0 }, currentProvider: SettingsStore.chosenProvider)
            await drain.drain(trigger: .launch)
            XCTAssertEqual(ScriptedReplies.served, 0)
            settings.setMicrosoftResource("work-a")
            await drain.drain(trigger: .apiKeyChanged)
            if timing != "offline" {
                XCTAssertEqual(ScriptedReplies.served, 0)
                let retry = await drain.retrySingle(try XCTUnwrap(reopened.records().first))
                XCTAssertEqual(retry, .recovered)
            }
            XCTAssertEqual(ScriptedReplies.served, 1)
            XCTAssertEqual(ScriptedReplies.exchanges.first?.request.url?.host, "work-a.cognitiveservices.azure.com")
            XCTAssertEqual(SessionMeta.read(from: folder)?.cleanedTranscript, "Words.")
            XCTAssertTrue(reopened.deleteAll(removeFolders: true))
        }
    }

    func testLiveWordsDisputedByTheSpeechDetectorStayPlayableUntilExplicitRetry() async throws {
        let said = Speech.samples(seconds: 1)
        for days in [-1, 0] {
            let microphones = ScriptedMicrophones([.speaking(said)])
            let live = LiveFallbackTests.ScriptedLive(outcome: .init(
                rawTranscript: "disputed", cleanedTranscript: "Disputed.", modelID: "live"
            ))
            let endpoint = ScriptedTranscription()
            let cursor = DictationCoordinatorTests.FakeInserter()
            let c = DictationCoordinator(
                audioFactory: { AudioCaptureEngine(makeGraph: { microphones.next() }) },
                transcription: endpoint, insertion: cursor,
                noiseHandlingEnabled: { false }, currentProvider: { .gemini },
                couldHaveBeenSaid: { _ in true }, secureInputActive: { false },
                makeLiveSession: { _, _ in live }, shouldDiscardAsNoSpeech: { _ in true }
            )
            let history = try XCTUnwrap(store)
            c.onSessionUpdate = { meta, folder in
                history.upsert(meta: meta, folder: folder)
                RetentionPolicy.purgeAudioIfNeverKeep(meta: meta, folder: folder, audioRetentionDays: days)
            }
            c.onSessionDiscard = { _ = history.delete(id: $0.uuidString, removeFolder: false) }
            XCTAssertTrue(c.handle(.begin))
            let folder = try XCTUnwrap(c.activeSessionFolder)
            try await waitUntil("audio") { microphones.finished }
            c.handle(.finalize)
            try await waitUntil("speech verdict") { c.state.isTerminal }
            XCTAssertEqual(c.state, .done(.silent))
            XCTAssertNil(c.lastResult)
            XCTAssertNil(cursor.insertedText)
            XCTAssertEqual(live.enqueuedBytes, said.count * 2)
            let reopened = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
            reopened.reindex()
            let row = try XCTUnwrap(reopened.records().first)
            XCTAssertEqual(row.status, "failed")
            XCTAssertEqual(row.errorCode, "no_speech")
            XCTAssertNil(row.rawTranscript)
            XCTAssertNil(row.cleanedTranscript)
            let audio = FileLayout.audioCAF(in: folder)
            XCTAssertTrue(try Self.samples(of: audio).elementsEqual(said))
            let queue = RetryQueue(store: reopened, transcription: endpoint, isOnline: { true },
                                   audioRetentionDays: { days }, currentProvider: { .gemini })
            for trigger in RetryQueue.DrainTrigger.allCases { await queue.drain(trigger: trigger) }
            XCTAssertEqual(endpoint.callCount, 0)
            endpoint.answerAll { _ in throw TranscriptionError.offline }
            _ = await queue.retrySingle(row)
            reopened.reindex()
            await queue.drain(trigger: .launch)
            XCTAssertEqual(endpoint.callCount, 1)
            XCTAssertTrue(FileLayout.hasAudio(in: folder))
            endpoint.answerAll { _ in .init(rawTranscript: "retry", cleanedTranscript: "Retry.", modelID: "batch") }
            let result = await queue.retrySingle(row)
            XCTAssertEqual(result, .recovered)
            XCTAssertEqual(endpoint.callCount, 2)
            XCTAssertEqual(SessionMeta.read(from: folder)?.cleanedTranscript, "Retry.")
            XCTAssertEqual(FileLayout.hasAudio(in: folder), days == 0)
            XCTAssertTrue(reopened.deleteAll(removeFolders: true))
        }
    }

    // MARK: - Real models (opt-in)

    /// Spoken words in, the same words at the cursor, through a real model.
    ///
    ///     JOT_E2E=1 ./macos/scripts/test.sh --filter EndToEndDictationTests            # Parakeet, on this Mac
    ///     JOT_E2E=1 GEMINI_API_KEY=… ./macos/scripts/test.sh --filter EndToEndDictationTests
    func testSpokenEnglishComesBackAsTheSameWordsFromParakeet() async throws {
        try requireRealModels()
        try XCTSkipUnless(ParakeetModel.isInstalled(.v3), "Parakeet v3 is not downloaded")
        try await assertHeard(by: EngineTranscriptionService(engine: ParakeetEngine()))
    }

    func testSpokenEnglishComesBackAsTheSameWordsFromGemini() async throws {
        try requireRealModels()
        guard let key = ProcessInfo.processInfo.environment["GEMINI_API_KEY"] else { throw XCTSkip("GEMINI_API_KEY required") }
        try await assertHeard(by: GeminiTranscriptionService(client: GeminiClient(apiKey: { key })))
    }

    /// Replays a saved recording and prints what came back: the first question
    /// to ask of a dictation that went wrong. `JOT_E2E_CAF=/path/to/audio.caf`
    func testReplayASavedRecordingThroughParakeet() async throws {
        try requireRealModels()
        guard let path = ProcessInfo.processInfo.environment["JOT_E2E_CAF"] else { throw XCTSkip("JOT_E2E_CAF required") }
        let said = try Self.samples(of: URL(fileURLWithPath: path))
        try await dictate(on: [.speaking(said)], through: EngineTranscriptionService(engine: ParakeetEngine()))
        print("REPLAY → \(coordinator.state) \(inserter.insertedText ?? "nothing")")
    }

    private func requireRealModels() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_E2E"] == "1", "opt-in: set JOT_E2E=1")
    }

    private func assertHeard(by service: any TranscriptionServicing) async throws {
        for sentence in ["Please send the report before Friday afternoon.", "Yes."] {
            let audio = root.appendingPathComponent("said.wav")
            let say = Process()
            say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            say.arguments = ["-v", "Samantha", "-o", audio.path, "--data-format=LEI16@16000", sentence]
            try say.run()
            say.waitUntilExit()
            try await dictate(on: [.speaking(Self.samples(of: audio))], through: service)
            let words = { (text: String) in text.lowercased().filter { $0.isLetter || $0 == " " } }
            XCTAssertEqual(words(inserter.insertedText ?? "nothing (\(coordinator.state))"), words(sentence))
        }
    }

    // MARK: - Driving

    private enum Reply {
        static func transcript(_ text: String) -> ScriptedReplies.Reply {
            let json: [String: Any] = [
                "status": "completed",
                "steps": [["type": "model_output", "content": [["type": "text", "text": text]]]],
            ]
            let data = try? JSONSerialization.data(withJSONObject: json)
            return (200, [:], String(decoding: data ?? Data(), as: UTF8.self))
        }
    }

    private func answer(with replies: [ScriptedReplies.Reply]) { ScriptedReplies.load(replies) }

    /// One dictation, held until every scripted microphone has said its piece.
    @discardableResult
    private func dictate(
        on scripts: [ScriptedMicrophone.Script], heldFor seconds: TimeInterval = 2,
        through real: (any TranscriptionServicing)? = nil, stallAfter: TimeInterval = 2,
        prepare: (ScriptedMicrophones) -> Void = { _ in }
    ) async throws -> ScriptedMicrophones {
        let microphones = ScriptedMicrophones(scripts)
        heldFor = 0
        inserter = .init()
        service = GeminiTranscriptionService(
            client: GeminiClient(apiKey: { "test-key" }, protocolClasses: [ScriptedReplies.self])
        )
        coordinator = DictationCoordinator(
            audioFactory: { AudioCaptureEngine(makeGraph: { microphones.next() }, stallAfter: stallAfter) },
            transcription: real ?? RoutingTranscriptionService(gemini: service, others: [:]),
            insertion: inserter,
            now: { [unowned self] in self.pressedAt.addingTimeInterval(self.heldFor) },
            noiseHandlingEnabled: { true },
            secureInputActive: { false }
        )
        coordinator.onSessionUpdate = { [store] meta, folder in store?.upsert(meta: meta, folder: folder) }

        wordsMissing = []
        coordinator.onWordsMissing = { [unowned self] in self.wordsMissing.append($0) }
        prepare(microphones)
        XCTAssertTrue(coordinator.handle(.begin))
        heldFor = seconds
        try await waitUntil("the microphones have played") { microphones.finished || self.coordinator.state.isTerminal }
        coordinator.handle(.finalize)
        try await waitUntil("the dictation ends", timeout: real == nil ? 15 : 180) { self.coordinator.state.isTerminal }
        return microphones
    }

    private func retryQueue() -> RetryQueue {
        RetryQueue(store: store, transcription: service, isOnline: { true }, audioRetentionDays: { 7 })
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out waiting until \(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Looking

    private func folder() throws -> URL { try XCTUnwrap(FileLayout.sessionFolders().first) }
    private func meta() throws -> SessionMeta { try XCTUnwrap(SessionMeta.read(from: folder())) }

    /// The audio in the last request, decoded back to samples. FLAC is
    /// lossless, so it must equal what the microphone produced.
    private func uploadedSamples() throws -> [Int16] {
        let body = try XCTUnwrap(ScriptedReplies.bodies.last, "nothing was sent")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        let input = try XCTUnwrap((json["input"] as? [[String: Any]])?.first)
        XCTAssertEqual(input["mime_type"] as? String, "audio/flac")
        let audio = try XCTUnwrap((input["data"] as? String).flatMap { Data(base64Encoded: $0) })
        let url = root.appendingPathComponent("uploaded.flac")
        try audio.write(to: url)
        return try Self.samples(of: url)
    }

    private static func samples(of url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let samples = try XCTUnwrap(buffer.int16ChannelData)
        return Array(UnsafeBufferPointer(start: samples[0], count: Int(buffer.frameLength)))
    }
}

// MARK: - The scripted microphone

/// Sound with speech's level and none of its repetition: no two buffers match.
enum Speech {
    /// Every fourth 100 ms is a breath, so there is a room to rise above. The
    /// last is silent, as it is when someone finishes and then lets go of the
    /// key; `cutOff` ends mid-word instead.
    static func samples(seconds: Double, seed: UInt64 = 1, cutOff: Bool = false) -> [Int16] {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        let count = Int(seconds * 16_000)
        return (0..<count).map { index in
            guard cutOff || index < count - 1_600 else { return 0 }
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Int16(truncatingIfNeeded: state) / (index / 1_600 % 4 == 3 ? 512 : 8)
        }
    }

    /// An air conditioner: about -45 dBFS, every buffer different, all as loud.
    static func hum(seconds: Double) -> [Int16] {
        (0..<Int(seconds * 16_000)).map { _ in Int16.random(in: -315...315) }
    }

    static func tone(hertz: Double, seconds: Double, rate: Double) -> [Int16] {
        (0..<Int(seconds * rate)).map { Int16(8_000 * sin(2 * .pi * hertz * Double($0) / rate)) }
    }
}

/// Hands each rebuilt engine the next microphone; the last one is reused.
final class ScriptedMicrophones: Sendable {
    private struct State {
        var scripts: [ScriptedMicrophone.Script]
        var made: [ScriptedMicrophone] = []
    }
    private let state: Mutex<State>
    private let expected: Int

    init(_ scripts: [ScriptedMicrophone.Script]) {
        state = Mutex(State(scripts: scripts))
        expected = scripts.count
    }

    func next() -> ScriptedMicrophone {
        state.withLock {
            let microphone = ScriptedMicrophone($0.scripts.count > 1 ? $0.scripts.removeFirst() : $0.scripts[0])
            $0.made.append(microphone)
            return microphone
        }
    }

    var started: Int { state.withLock { $0.made.filter(\.didStart).count } }
    /// The last scripted microphone has nothing more to say.
    var finished: Bool { state.withLock { $0.made.count >= expected && $0.made.last?.finished == true } }
}

/// A `CaptureGraph` that plays a script in 100 ms buffers, faster than life.
final class ScriptedMicrophone: CaptureGraph {
    struct Script: Sendable {
        var samples: [Int16] = []
        var format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        /// Keep delivering the last buffer until stopped.
        var sticks = false
        /// Stop with a configuration change before the first buffer.
        var routeChanges = false

        static func speaking(_ samples: [Int16]) -> Script { Script(samples: samples) }
        static func speaking(_ samples: [Int16], format: AVAudioFormat) -> Script { Script(samples: samples, format: format) }
        static func sticking(after samples: [Int16]) -> Script { Script(samples: samples, sticks: true) }
        static let stoppedByRouteChange = Script(routeChanges: true)
    }

    private struct State {
        var running = false
        var didStart = false
        var finished = false
        var deliver: (@Sendable (AVAudioPCMBuffer) -> Void)?
    }
    private let script: Script
    private let state = Mutex(State())
    private let audioThread = DispatchQueue(label: "scripted-microphone")
    private let source = NSObject()

    init(_ script: Script) { self.script = script }

    var isRunning: Bool { state.withLock { $0.running } }
    var didStart: Bool { state.withLock { $0.didStart } }
    var finished: Bool { state.withLock { $0.finished } }
    var hardwareFormat: AVAudioFormat { script.format }
    var notificationSource: AnyObject { source }

    func installTap(format: AVAudioFormat, deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        state.withLock { $0.deliver = deliver }
    }
    func prepare() {}
    func start() throws {
        state.withLock { $0.running = true; $0.didStart = true }
        audioThread.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in self?.play() }
    }
    func stop() {
        state.withLock { $0.running = false; $0.deliver = nil }
    }

    private func play() {
        if script.routeChanges {
            state.withLock { $0.running = false }
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: source)
            return
        }
        let size = Int(script.format.sampleRate / 10)
        var last: ArraySlice<Int16> = []
        for start in stride(from: 0, to: script.samples.count, by: size) {
            last = script.samples[start..<min(start + size, script.samples.count)]
            guard hand(over: last) else { return }
        }
        while script.sticks, hand(over: last) {}
        state.withLock { $0.finished = true }
    }

    /// False once the engine has let go of the tap.
    private func hand(over samples: ArraySlice<Int16>) -> Bool {
        guard let deliver = state.withLock({ $0.deliver }), let buffer = buffer(samples) else { return false }
        deliver(buffer)
        Thread.sleep(forTimeInterval: 0.003)
        return true
    }

    private func buffer(_ samples: ArraySlice<Int16>) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: script.format, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for channel in 0..<Int(script.format.channelCount) {
            for (index, sample) in samples.enumerated() {
                buffer.int16ChannelData?[channel][index] = sample
                buffer.floatChannelData?[channel][index] = Float(sample) / 32_768
            }
        }
        return buffer
    }
}
