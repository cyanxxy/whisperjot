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

import AVFoundation
import XCTest
@testable import JotCore

/// The other services' requests are built from each vendor's published
/// reference (2026-10-18), not from probes, so these pin each shape exactly as
/// documented — a drift fails here, not as a 400 on someone's dictation.
final class TranscriptionEngineTests: XCTestCase {

    override func tearDown() {
        for key in ["transcriptionProvider", "liveTranscription", "parakeetVariant",
                    "transcribeModelOverride", "ggufModel"]
            + SettingsStore.TranscriptionProvider.allCases.map(SettingsStore.modelOverrideKey) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func json(_ text: String) -> Data { Data(text.utf8) }

    // MARK: - Multipart

    func testMultipartKeepsFieldOrderAndCloses() {
        var form = Multipart()
        form.field("model", "m")
        form.field("keyterm", "Jot")
        form.file("file", filename: "a.flac", contentType: "audio/flac", data: Data("AUDIO".utf8))
        let text = String(decoding: form.finished(), as: UTF8.self)
        let model = text.range(of: "name=\"model\"")!.lowerBound
        let term = text.range(of: "name=\"keyterm\"")!.lowerBound
        let file = text.range(of: "name=\"file\"; filename=\"a.flac\"")!.lowerBound
        XCTAssertTrue(model < term && term < file, "xAI ignores fields after the file")
        XCTAssertTrue(text.contains("Content-Type: audio/flac\r\n\r\nAUDIO\r\n"))
        XCTAssertTrue(text.hasSuffix("--\(form.boundary)--\r\n"))
        XCTAssertEqual(form.contentType, "multipart/form-data; boundary=\(form.boundary)")
    }

    func testErrorMessagesAreFoundInEveryVendorsShape() {
        XCTAssertEqual(Multipart.errorMessage(from: json(#"{"error":{"message":"a"}}"#)), "a")
        XCTAssertEqual(Multipart.errorMessage(from: json(#"{"code":"x","error":"b"}"#)), "b")
        XCTAssertEqual(Multipart.errorMessage(from: json(#"{"detail":{"message":"c"}}"#)), "c")
        XCTAssertEqual(Multipart.errorMessage(from: json(#"{"message":"d"}"#)), "d")
        XCTAssertNil(Multipart.errorMessage(from: json("<html>")))
    }

    // MARK: - Grok

    func testGrokSendsModelFillersThenKeyterms() {
        let fields = Grok.formFields(keywords: ["Jot", String(repeating: "x", count: 51)], clean: true)
        XCTAssertEqual(fields.map(\.name), ["model", "filler_words", "keyterm"])
        XCTAssertEqual(fields[0].value, "grok-voice-transcribe-2.0")
        XCTAssertEqual(fields[1].value, "false", "Smart on drops the fillers")
        XCTAssertEqual(fields[2].value, "Jot", "a keyterm over 50 characters is left out")
        XCTAssertEqual(Grok.formFields(keywords: [], clean: false)[1].value, "true")
        XCTAssertEqual(Grok.keyterms(Array(repeating: "a", count: 150)).count, 100)
    }

    /// Measured: an invalid key is 400, not 401, on xAI.
    func testGrokReadsAnInvalidKeyOutOfA400() {
        let invalid = json(#"{"code":"Client specified an invalid argument","error":"Incorrect API key provided. You can obtain an API key from https://console.x.ai."}"#)
        XCTAssertEqual(Grok.httpError(status: 400, data: invalid), .auth)
        XCTAssertEqual(Grok.httpError(status: 401, data: Data()), .auth)
        XCTAssertEqual(Grok.httpError(status: 400, data: json(#"{"error":"unsupported format"}"#)), .badRequest("unsupported format"))
        XCTAssertEqual(Grok.httpError(status: 429, data: Data()), .rateLimitedTransient)
        XCTAssertEqual(Grok.httpError(status: 503, data: Data()), .network("http_503"))
        XCTAssertEqual(try Grok.extractText(from: json(#"{"text":"Hi.","language":"en","duration":1.2}"#)), "Hi.")
    }

    func testGrokLiveConfiguresInTheURLAndEndsWithAudioDone() {
        let url = GrokLiveDialect.url(keywords: ["Jot"], clean: true)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(url.host, "api.x.ai")
        XCTAssertEqual(items.first { $0.name == "sample_rate" }?.value, "16000")
        XCTAssertEqual(items.first { $0.name == "encoding" }?.value, "pcm")
        XCTAssertEqual(items.first { $0.name == "keyterm" }?.value, "Jot")
        let dialect = GrokLiveDialect()
        XCTAssertEqual(dialect.audioFrame(Data([1, 2])), .binary(Data([1, 2])), "raw PCM, not base64")
        XCTAssertEqual(dialect.turnEndFrames(), [.text(#"{"type":"audio.done"}"#)])
    }

    /// Only `transcript.done` is final: per-chunk finals are display, so the
    /// words can never be counted twice.
    func testGrokLiveTakesOnlyTheDoneTranscript() {
        let dialect = GrokLiveDialect()
        XCTAssertEqual(dialect.decode(json(#"{"type":"transcript.created"}"#)), [.setupComplete])
        XCTAssertEqual(dialect.decode(json(#"{"type":"transcript.partial","text":"ship it","is_final":true}"#)), [.partial("ship it")])
        XCTAssertEqual(dialect.decode(json(#"{"type":"transcript.done","text":" Ship it. ","duration":1}"#)),
                       [.final("Ship it."), .turnComplete])
        XCTAssertEqual(dialect.decode(json(#"{"type":"transcript.done","text":"","duration":1}"#)), [.turnComplete])
        XCTAssertEqual(dialect.decode(json(#"{"type":"error","message":"bad"}"#)), [.failed("bad")])
    }

    // MARK: - Microsoft

    func testMicrosoftResourceNamesAreHostLabelsOnly() {
        XCTAssertNil(Microsoft.resourceNameProblem("my-speech-1"))
        XCTAssertNotNil(Microsoft.resourceNameProblem(""))
        XCTAssertNotNil(Microsoft.resourceNameProblem("https://my.cognitiveservices.azure.com"))
        XCTAssertNotNil(Microsoft.resourceNameProblem("evil.com/x"))
        XCTAssertNotNil(Microsoft.resourceNameProblem("-x"))
        XCTAssertEqual(Microsoft.transcribeURL(resource: "r").absoluteString,
                       "https://r.cognitiveservices.azure.com/speechtotext/transcriptions:transcribe?api-version=2025-10-15")
    }

    func testMicrosoftDefinitionSelectsMAIUnmaskedAndClean() {
        let definition = Microsoft.definition(keywords: ["Jot"], clean: true)
        let enhanced = definition["enhancedMode"] as? [String: Any]
        XCTAssertEqual(enhanced?["enabled"] as? Bool, true)
        XCTAssertEqual(enhanced?["model"] as? String, "MAI-Transcribe-2.5")
        XCTAssertEqual((enhanced?["modelOptions"] as? [String: Any])?["transcribeStyle"] as? String, "clean")
        XCTAssertEqual(definition["profanityFilterMode"] as? String, "None", "the service masks by default")
        XCTAssertEqual((definition["phraseList"] as? [String: Any])?["phrases"] as? [String], ["Jot"])
        XCTAssertNil(definition["locales"], "automatic language detection")
        let verbatim = Microsoft.definition(keywords: [], clean: false)
        XCTAssertNil(verbatim["phraseList"])
        XCTAssertEqual(((verbatim["enhancedMode"] as? [String: Any])?["modelOptions"] as? [String: Any])?["transcribeStyle"] as? String, "verbatim")
    }

    func testMicrosoftResponseAndErrors() throws {
        XCTAssertEqual(try Microsoft.extractText(from: json(#"{"durationMilliseconds":2000,"combinedPhrases":[{"text":"Weather."}],"phrases":[]}"#)), "Weather.")
        XCTAssertEqual(try Microsoft.extractText(from: json(#"{"durationMilliseconds":900,"combinedPhrases":[],"phrases":[]}"#)), "")
        XCTAssertEqual(Microsoft.httpError(status: 401, data: Data()), .auth)
        XCTAssertEqual(Microsoft.httpError(status: 400, data: json(#"{"error":{"code":"InvalidRequest","message":"too long","innerError":{"code":"AudioLengthLimitExceeded"}}}"#)),
                       .badRequest("too long"))
        XCTAssertEqual(Microsoft.httpError(status: 400, data: json(#"{"code":"InvalidRequest","innerError":{"code":"EmptyAudioFile"}}"#)),
                       .badRequest("EmptyAudioFile"))
        XCTAssertEqual(Microsoft.httpError(status: 429, data: Data()), .rateLimitedTransient)
        guard case .modelUnavailable(let model, let detail) = Microsoft.httpError(status: 404, data: Data()) else {
            return XCTFail("404 names the model")
        }
        XCTAssertEqual(model, "MAI-Transcribe-2.5")
        XCTAssertTrue(detail?.contains("westus2") == true, "says which regions serve it")
    }

    /// The server speaks first; the session is configured in reply, with turn
    /// detection off — the hotkey decides turns.
    func testMicrosoftLiveConfiguresAfterSessionCreated() throws {
        let dialect = MicrosoftLiveDialect(deployment: "dep")
        XCTAssertEqual(dialect.openingFrames(), [])
        XCTAssertEqual(dialect.handshakeReply(to: json(#"{"type":"session.ready"}"#)), [])
        let reply = dialect.handshakeReply(to: json(#"{"type":"session.created"}"#))
        guard case .text(let text) = try XCTUnwrap(reply.first) else { return XCTFail("JSON goes as text") }
        let update = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(update["type"] as? String, "session.update")
        let input = ((update["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any]
        XCTAssertEqual((input?["format"] as? [String: Any])?["rate"] as? Int, 16_000)
        XCTAssertEqual((input?["transcription"] as? [String: Any])?["model"] as? String, "dep")
        XCTAssertTrue(input?["turn_detection"] is NSNull)
        XCTAssertEqual(dialect.decode(json(#"{"type":"session.updated"}"#)), [.setupComplete])
        XCTAssertEqual(MicrosoftLiveDialect.url(resource: "r").absoluteString,
                       "wss://r.services.ai.azure.com/mai/v1/realtime?intent=transcription")
    }

    func testMicrosoftLiveFinalIsTheCompletedTranscriptOnly() {
        let dialect = MicrosoftLiveDialect(deployment: "dep")
        XCTAssertEqual(dialect.decode(json(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"Ship"}"#)), [.partialDelta("Ship")])
        XCTAssertEqual(dialect.decode(json(#"{"type":"conversation.item.input_audio_transcription.intermediate","intermediate":" it"}"#)), [.partial(" it")])
        XCTAssertEqual(dialect.decode(json(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"Ship it."}"#)),
                       [.final("Ship it."), .turnComplete])
        XCTAssertEqual(dialect.decode(json(#"{"type":"error","error":{"message":"nope"}}"#)), [.failed("nope")])
        XCTAssertEqual(dialect.turnEndFrames(), [.text(#"{"type":"input_audio_buffer.commit"}"#)])
        XCTAssertEqual(dialect.audioFrame(Data([0, 1])), .text(#"{"audio":"AAE=","type":"input_audio_buffer.append"}"#))
    }

    func testMicrosoftLivePartialsAppendDeltasAndIntermediateTail() async throws {
        let transport = ScriptedTransport(
            script: [json(#"{"type":"session.created"}"#)],
            replies: [
                "session.update": [json(#"{"type":"session.updated"}"#)],
                "input_audio_buffer.append": [
                    json(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"Ship"}"#),
                    json(#"{"type":"conversation.item.input_audio_transcription.intermediate","intermediate":" i"}"#),
                    json(#"{"type":"conversation.item.input_audio_transcription.delta","delta":" it"}"#),
                    json(#"{"type":"conversation.item.input_audio_transcription.intermediate","intermediate":" now"}"#),
                ],
                "input_audio_buffer.commit": [
                    json(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"Ship it now."}"#),
                ],
            ]
        )
        let session = LiveTranscriptionSession(transport: transport, dialect: MicrosoftLiveDialect(deployment: "dep"))
        let partials = await session.partials
        let seen = Task { () -> [String] in
            var previews: [String] = []
            for await text in partials { previews.append(text) }
            return previews
        }
        try await session.start(setupTimeout: 2)
        session.enqueue(Data(repeating: 0, count: 640))
        // Let the scripted replies reach the receive loop before commit ends the stream.
        try await Task.sleep(nanoseconds: 50_000_000)
        let outcome = await session.finish(deadline: 2)
        let previews = await seen.value
        XCTAssertEqual(outcome, .completed("Ship it now."))
        XCTAssertEqual(previews.last, "Ship it now", "HUD preview must retain accumulated deltas plus intermediate tail")
    }

    /// A whole session through the real session actor: handshake reply,
    /// audio, commit, completed — and the byte count the caller reconciles.
    func testMicrosoftLiveSessionEndToEnd() async throws {
        let transport = ScriptedTransport(
            script: [json(#"{"type":"session.created"}"#)],
            replies: [
                "session.update": [json(#"{"type":"session.updated"}"#)],
                "input_audio_buffer.commit": [
                    json(#"{"type":"input_audio_buffer.committed"}"#),
                    json(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"Ship it."}"#),
                ],
            ]
        )
        let session = LiveTranscriptionSession(transport: transport, dialect: MicrosoftLiveDialect(deployment: "dep"))
        try await session.start(setupTimeout: 2)
        session.enqueue(Data(repeating: 0, count: 640))
        let outcome = await session.finish(deadline: 2)
        XCTAssertEqual(outcome, .completed("Ship it."))
        let accepted = await session.acceptedBytes
        XCTAssertEqual(accepted, 640)
        XCTAssertEqual(transport.sentTypes, ["session.update", "input_audio_buffer.append", "input_audio_buffer.commit"])
    }

    // MARK: - ElevenLabs

    func testElevenLabsFieldsAndKeytermRules() {
        let fields = ElevenLabs.formFields(keywords: ["Jot", "a b c d e f", "x<y>", "Kubernetes"], clean: true)
        XCTAssertEqual(fields.first?.value, "scribe_v3")
        XCTAssertEqual(fields.first { $0.name == "tag_audio_events" }?.value, "false")
        XCTAssertEqual(fields.first { $0.name == "no_verbatim" }?.value, "true")
        XCTAssertEqual(fields.filter { $0.name == "keyterms" }.map(\.value), ["Jot", "Kubernetes"],
                       "over five words and forbidden characters are left out")
        // Past 100 terms a request bills at least 20 seconds.
        XCTAssertEqual(ElevenLabs.keyterms(Array(repeating: "a", count: 500)).count, 100)
    }

    func testElevenLabsErrors() throws {
        let invalid = json(#"{"detail":{"type":"authentication_error","code":"unauthorized","message":"Invalid API key","status":"invalid_api_key"}}"#)
        XCTAssertEqual(ElevenLabs.httpError(status: 401, data: invalid), .auth)
        XCTAssertEqual(ElevenLabs.httpError(status: 402, data: Data()), .rateLimitedDaily, "out of credits does not clear by waiting")
        XCTAssertEqual(ElevenLabs.httpError(status: 422, data: json(#"{"detail":[{"loc":["body","file"],"msg":"field required","type":"missing"}]}"#)),
                       .badRequest("field required"))
        XCTAssertEqual(ElevenLabs.httpError(status: 429, data: Data()), .rateLimitedTransient)
        XCTAssertEqual(try ElevenLabs.extractText(from: json(#"{"language_code":"en","text":"Hello world!","words":[]}"#)), "Hello world!")
    }

    // MARK: - OpenAI

    func testOpenAIFieldsDropKeywordsThatWouldRejectTheRequest() {
        let fields = OpenAI.formFields(keywords: ["AC-42", "a<b", "two\nlines"])
        XCTAssertEqual(fields.first?.value, "gpt-transcribe")
        XCTAssertEqual(fields.first { $0.name == "response_format" }?.value, "json")
        XCTAssertEqual(fields.filter { $0.name == "keywords[]" }.map(\.value), ["AC-42"])
        XCTAssertNil(fields.first { $0.name == "temperature" })
        XCTAssertNil(fields.first { $0.name == "languages[]" })
    }

    /// Billing 429s are a wall; throttling 429s clear.
    func testOpenAITellsBillingFromThrottling() {
        XCTAssertEqual(OpenAI.httpError(status: 429, data: json(#"{"error":{"type":"insufficient_quota","code":"credit_balance_exhausted"}}"#)), .rateLimitedDaily)
        XCTAssertEqual(OpenAI.httpError(status: 429, data: json(#"{"error":{"type":"rate_limit_error","code":"slow_down"}}"#)), .rateLimitedTransient)
        XCTAssertEqual(OpenAI.httpError(status: 401, data: Data()), .auth)
        XCTAssertEqual(OpenAI.httpError(status: 400, data: json(#"{"error":{"message":"bad keyword"}}"#)), .badRequest("bad keyword"))
    }

    // MARK: - OpenRouter

    /// OpenRouter names every model `vendor/model`; the bare-name rule the
    /// other services share would refuse every one of them.
    func testOpenRouterModelsCarryTheirVendor() {
        let settings = SettingsStore()
        settings.setModelOverride(" openai/whisper-large-v3-turbo ", for: .openRouter)
        XCTAssertEqual(OpenRouter.model, "openai/whisper-large-v3-turbo")
        XCTAssertEqual(OpenRouterEngine(apiKey: { nil }).modelID, "openai/whisper-large-v3-turbo")

        for bad in ["whisper-1", "openai/", "/whisper-1", "a/b/c", "openai/whisper 1", "https://x/y"] {
            XCTAssertNotNil(OpenRouter.modelProblem(bad), bad)
            UserDefaults.standard.set(bad, forKey: SettingsStore.modelOverrideKey(.openRouter))
            XCTAssertEqual(OpenRouter.model, OpenRouter.defaultModel, "\(bad) must fall back, not break dictation")
        }
        XCTAssertNil(OpenRouter.modelProblem("qwen/qwen3-asr-1.7b:free"))
        // The vendor rule is OpenRouter's alone.
        XCTAssertNotNil(SettingsStore.modelOverrideProblem("openai/gpt-transcribe", for: .openAI))
    }

    /// OpenRouter's own refusal names keyterms, and the model gets none from
    /// then on. Any other 400 is passed up after the one upload and says
    /// nothing about the model: one term a vendor dislikes must not switch
    /// the Dictionary off until relaunch.
    func testOpenRouterRemembersOnlyARefusalThatNamesKeyterms() async throws {
        let settings = SettingsStore()
        defer { settings.setModelOverride("", for: .openRouter) }
        let caf = try capture()
        func keytermsSent(after refusal: String, model: String) async throws -> [Bool] {
            settings.setModelOverride(model, for: .openRouter)
            ScriptedReplies.load([
                (400, [:], #"{"error":{"message":"\#(refusal)","code":400}}"#), (200, [:], #"{"text":"Again."}"#),
            ])
            let engine = OpenRouterEngine(apiKey: { "k" }, protocolClasses: [ScriptedReplies.self])
            do {
                _ = try await engine.transcribe(cafURL: caf, keywords: ["Kubernetes"], deadline: 30)
                XCTFail("the refusal goes up: the resend is the shared service's")
            } catch let error as TranscriptionError {
                XCTAssertEqual(error, .badRequest(refusal))
            }
            _ = try await engine.transcribe(cafURL: caf, keywords: ["Kubernetes"], deadline: 30)
            return ScriptedReplies.bodies.map { $0.contains("keyterms[]") }
        }

        let named = try await keytermsSent(
            after: "The selected model does not support keyterms. Remove the field or choose a model whose provider supports it.",
            model: "openai/whisper-large-v3"
        )
        let unnamed = try await keytermsSent(after: "HTTP 400: Invalid request.", model: "openai/whisper-1")

        XCTAssertEqual(named, [true, false])
        XCTAssertEqual(unnamed, [true, true])
    }

    /// A 0.2 s capture, in the format the app records.
    private func capture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("audio.caf")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3_200))
        buffer.frameLength = 3_200
        try file.write(from: buffer)
        return url
    }

    /// A 502 says the vendor failed, not why. The same audio goes once more
    /// without the terms, and the next dictation sends them again: one bad
    /// moment upstream must not switch the Dictionary off until relaunch.
    func testOpenRouterResendsWithoutKeytermsWhenTheVendorFails() async throws {
        let settings = SettingsStore()
        settings.setModelOverride("microsoft/mai-transcribe-2.5", for: .openRouter)
        defer { settings.setModelOverride("", for: .openRouter) }
        ScriptedReplies.load([
            (502, [:], #"{"error":{"message":"Provider returned error","code":502}}"#),
            (200, [:], #"{"text":"Heard."}"#),
            (200, [:], #"{"text":"Again."}"#),
        ])
        let engine = OpenRouterEngine(apiKey: { "k" }, protocolClasses: [ScriptedReplies.self])
        let caf = try capture()

        let heard = try await engine.transcribe(cafURL: caf, keywords: ["Kubernetes"], deadline: 30)
        let again = try await engine.transcribe(cafURL: caf, keywords: ["Kubernetes"], deadline: 30)

        XCTAssertEqual([heard, again], ["Heard.", "Again."])
        XCTAssertEqual(ScriptedReplies.bodies.map { $0.contains("keyterms[]") }, [true, false, true])
        XCTAssertTrue(ScriptedReplies.bodies.allSatisfy { $0.contains("audio.wav") })
    }

    /// OpenRouter answers a model it does not have with a 400. Read as a bad
    /// request, the recording was uploaded again without the Dictionary and
    /// then failed for good; it waits for Settings instead.
    func testOpenRouterTreatsAMissingModelAsUnavailableNotAsABadRequest() async throws {
        let settings = SettingsStore()
        settings.setModelOverride("microsoft/mai-transcribe-9", for: .openRouter)
        defer { settings.setModelOverride("", for: .openRouter) }
        ScriptedReplies.load([(400, [:], #"{"error":{"message":"Model microsoft/mai-transcribe-9 does not exist","code":400}}"#)])
        XCTAssertEqual(
            OpenRouter.httpError(status: 400, data: json(#"{"error":{"message":"Language xx does not exist"}}"#), model: "m"),
            .badRequest("Language xx does not exist"), "only the model's own slug makes it a missing model"
        )
        let engine = OpenRouterEngine(apiKey: { "k" }, protocolClasses: [ScriptedReplies.self])

        do {
            _ = try await engine.transcribe(cafURL: try capture(), keywords: ["Kubernetes"], deadline: 30)
            XCTFail("a missing model cannot transcribe")
        } catch let error as TranscriptionError {
            XCTAssertEqual(error, .modelUnavailable(
                model: "microsoft/mai-transcribe-9", detail: "Model microsoft/mai-transcribe-9 does not exist"
            ))
        }
        XCTAssertEqual(ScriptedReplies.bodies.count, 1)
    }

    /// Only seconds are waited for: an HTTP-date or junk header must fail
    /// into History rather than stall a dictation on a guess.
    func testEngineHTTPReadsRetryAfterSecondsOnly() {
        func response(_ header: String?) -> HTTPURLResponse {
            HTTPURLResponse(url: OpenRouter.host, statusCode: 402, httpVersion: nil,
                            headerFields: header.map { ["Retry-After": $0] } ?? [:])!
        }
        XCTAssertEqual(EngineHTTP.retryAfter(response("2")), 2)
        XCTAssertEqual(EngineHTTP.retryAfter(response(" 3 ")), 3)
        // Not delay-seconds, and not what Windows waits for either.
        XCTAssertNil(EngineHTTP.retryAfter(response("1.5")))
        XCTAssertNil(EngineHTTP.retryAfter(response("+5")))
        XCTAssertNil(EngineHTTP.retryAfter(response("Wed, 21 Oct 2026 07:28:00 GMT")))
        XCTAssertNil(EngineHTTP.retryAfter(response("-1")))
        XCTAssertNil(EngineHTTP.retryAfter(response(nil)))
    }

    /// The wait and the resend share one deadline with the first request: a
    /// slow upload that is told to wait must not get a second full deadline.
    func testEngineHTTPWaitsOnlyWithinWhatIsLeftOfTheDeadline() {
        XCTAssertEqual(EngineHTTP.inlineWait(retryAfter: 2, elapsed: 1, deadline: 60), 2)
        XCTAssertEqual(EngineHTTP.inlineWait(retryAfter: 3, elapsed: 55, deadline: 60), 3)
        XCTAssertNil(EngineHTTP.inlineWait(retryAfter: 3, elapsed: 58, deadline: 60))
        XCTAssertNil(EngineHTTP.inlineWait(retryAfter: 9, elapsed: 0, deadline: 60))
        XCTAssertNil(EngineHTTP.inlineWait(retryAfter: nil, elapsed: 0, deadline: 60))
    }

    /// The in-flight budget fills for a few seconds after each dictation on a
    /// small balance; waiting it out once must land the words, not report
    /// "out of credit".
    func testEngineHTTPWaitsOutTheInFlightBudgetOnceAndResends() async throws {
        ScriptedReplies.load([
            (402, ["Retry-After": "0"], SharedVectorTranscriptionTests.openRouterInFlight),
            (200, [:], #"{"text":"Settled."}"#),
        ])
        let http = EngineHTTP(auth: { [:] }, protocolClasses: [ScriptedReplies.self])
        let data = try await http.post(
            OpenRouter.host, body: Data(), contentType: "audio/flac", deadline: 30, label: "test",
            waitsOnce: OpenRouter.waitsForRetryAfter(status:data:),
            error: { OpenRouter.httpError(status: $0, data: $1, model: "m") }
        )
        XCTAssertEqual(try OpenRouter.extractText(from: data), "Settled.")
        XCTAssertEqual(ScriptedReplies.served, 2)
    }

    /// Waited once only: a second hold is reported, not waited out again.
    func testEngineHTTPReportsASecondHoldInsteadOfWaitingAgain() async {
        let hold = (402, ["Retry-After": "0"], SharedVectorTranscriptionTests.openRouterInFlight)
        ScriptedReplies.load([hold, hold, (200, [:], #"{"text":"never"}"#)])
        let http = EngineHTTP(auth: { [:] }, protocolClasses: [ScriptedReplies.self])
        do {
            _ = try await http.post(
                OpenRouter.host, body: Data(), contentType: "audio/flac", deadline: 30, label: "test",
                waitsOnce: OpenRouter.waitsForRetryAfter(status:data:),
                error: { OpenRouter.httpError(status: $0, data: $1, model: "m") }
            )
            XCTFail("a second hold must fail")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .rateLimitedTransient)
        }
        XCTAssertEqual(ScriptedReplies.served, 2)
    }

    /// Only the documented routing 503 waits for a settings change; any other
    /// 503 is an outage the retry queue should ride out on its own.
    func testOpenRouterOnlyTheRoutingRefusalBlocks() {
        let routing = json(#"{"error":{"message":"There is no available model provider that meets your routing requirements","code":503}}"#)
        let overload = json(#"{"error":{"message":"Service temporarily unavailable","code":503}}"#)
        XCTAssertEqual(OpenRouter.httpError(status: 503, data: routing, model: "m"),
                       .modelUnavailable(model: "m", detail: "There is no available model provider that meets your routing requirements"))
        XCTAssertEqual(OpenRouter.httpError(status: 503, data: overload, model: "m"), .network("http_503"))
        // A refused 403 must not look like a bad Dictionary entry, which the
        // shared service would answer with a second upload.
        XCTAssertEqual(OpenRouter.httpError(status: 403, data: json(#"{"error":{"message":"Key limit exceeded"}}"#), model: "m"),
                       .modelUnavailable(model: "m", detail: "Key limit exceeded"))
    }

    /// The catalog feeds the model picker, which offers the supported models
    /// and not everything OpenRouter lists.
    func testOpenRouterCatalogOffersOnlyTheSupportedModels() {
        let body = json(#"{"data":[{"id":"openai/whisper-1","name":"OpenAI: Whisper"},{"id":"google/gemini-3.5-transcribe"},"#
            + #"{"id":"microsoft/mai-transcribe-2.5","name":"Microsoft AI: MAI-Transcribe 2.5"},{"id":"bare"},{"name":"no id"}]}"#)
        XCTAssertEqual(OpenRouter.catalog(from: body), [
            .init(id: "google/gemini-3.5-transcribe", name: "google/gemini-3.5-transcribe"),
            .init(id: "microsoft/mai-transcribe-2.5", name: "Microsoft AI: MAI-Transcribe 2.5"),
        ])
        XCTAssertTrue(OpenRouter.offeredModels.contains(OpenRouter.defaultModel), "the default is always in the picker")
        XCTAssertEqual(OpenRouter.catalog(from: json("garbage")), [])
    }

    // MARK: - Settings

    func testWhatEachServiceSupports() {
        typealias P = SettingsStore.TranscriptionProvider
        // Parakeet streams locally (`ParakeetLiveTranscriber`); the other
        // three stream over a socket.
        XCTAssertEqual(P.allCases.filter(\.supportsLive), [.gemini, .microsoft, .xai, .parakeet])
        XCTAssertEqual(P.allCases.filter(\.supportsSmart), [.gemini, .microsoft, .elevenLabs, .xai])
        // The on-device models need no key; everything else does.
        XCTAssertEqual(P.allCases.filter { $0.keychainAccount == nil }, [.parakeet, .appleSpeech, .gguf])
        let keyed = P.allCases.compactMap(\.keychainAccount)
        XCTAssertEqual(Set(keyed).count, keyed.count, "one Keychain item each, never shared")
    }

    /// Every picker must show the service that is actually selected, even one
    /// this build cannot run: hiding it left the grid with nothing selected
    /// and no way to tell what to change away from.
    func testTheOfferedServicesAlwaysIncludeTheSelectedOne() {
        typealias P = SettingsStore.TranscriptionProvider
        let settings = SettingsStore()
        settings.setTranscriptionProvider(.gemini)
        XCTAssertEqual(P.offered.contains(.gguf), TranscribeNative.isAvailable,
                       "without the runtime the GGUF card is a dead end")
        settings.setTranscriptionProvider(.gguf)
        XCTAssertTrue(P.offered.contains(.gguf))
        // Appending the selection instead of filtering would put it last,
        // moving a card the user is looking at.
        XCTAssertEqual(P.offered, P.allCases.filter(P.offered.contains), "the grid keeps allCases order")
    }

    func testLiveFollowsTheServicesStreamingSupport() {
        let settings = SettingsStore()
        settings.setLiveTranscription(true)
        XCTAssertTrue(settings.liveTranscriptionActive(for: .microsoft))
        XCTAssertTrue(settings.liveTranscriptionActive(for: .gemini))
        XCTAssertFalse(settings.liveTranscriptionActive(for: .openAI))
    }

    func testSkippingServiceSelectionDoesNotAskForAGeminiKey() {
        UserDefaults.standard.removeObject(forKey: "transcriptionProvider")
        KeychainStore.resetMemory()
        defer { KeychainStore.resetMemory() }
        KeychainStore.recordPresence(false)
        XCTAssertEqual(SetupGap.apiKey.message, "Choose a service in Settings → Transcription")
        XCTAssertEqual(SetupGap.apiKey.fixTitle, "Choose a Service…")

        SettingsStore().setTranscriptionProvider(.gemini)
        XCTAssertEqual(SetupGap.apiKey.fixTitle, "Add API Key…")
    }

    /// Each on-device service asks for what it is actually missing. None of
    /// them has a key to add, and GGUF's display name is already "Local
    /// model", so the old "the \(name) model" read "the Local model model".
    func testEachLocalServiceAsksForWhatItIsMissingNotAKey() {
        let settings = SettingsStore()
        settings.setTranscriptionProvider(.parakeet)
        XCTAssertEqual(SetupGap.apiKey.message, "Download the Parakeet model in Settings → Transcription")
        XCTAssertEqual(SetupGap.apiKey.fixTitle, "Download Model…")

        settings.setTranscriptionProvider(.appleSpeech)
        XCTAssertEqual(SetupGap.apiKey.message, "Choose a language for Apple Speech in Settings → Transcription")
        XCTAssertEqual(SetupGap.apiKey.fixTitle, "Choose a Language…")

        settings.setTranscriptionProvider(.gguf)
        XCTAssertEqual(SetupGap.apiKey.message, "Choose a model in Settings → Transcription")

        settings.setTranscriptionProvider(.openAI)
        XCTAssertEqual(SetupGap.apiKey.message, "Add your OpenAI API key in Settings → Transcription")
        XCTAssertEqual(SetupGap.apiKey.fixTitle, "Add API Key…")
    }

    /// "Is it set up?" has to ask about the service that is selected. It
    /// answered with Parakeet's download for every service that has no key,
    /// so choosing Apple Speech or a GGUF model left a permanent setup nudge
    /// in the menu bar — and, on the "I'll add it later" path, a dictation key
    /// that was never activated.
    func testReadinessAsksAboutTheSelectedServiceAlone() {
        let settings = SettingsStore()
        let parakeetInstalled = ParakeetModel.isInstalled

        settings.setGGUFModel(nil)
        settings.setTranscriptionProvider(.gguf)
        XCTAssertFalse(settings.hasTranscriptionKey, "no model chosen is not ready, whatever Parakeet has")

        settings.setTranscriptionProvider(.appleSpeech)
        XCTAssertEqual(settings.hasTranscriptionKey, AppleSpeech.isAvailable,
                       "Apple Speech is ready when this Mac has the framework, not when Parakeet is downloaded")

        settings.setTranscriptionProvider(.parakeet)
        XCTAssertEqual(settings.hasTranscriptionKey, parakeetInstalled)
    }

    /// A model pinned in Advanced reaches the request; blank or malformed
    /// falls back to the default instead of breaking every dictation.
    func testModelOverridesReachEachService() {
        let settings = SettingsStore()
        XCTAssertEqual(Grok.model, Grok.defaultModel)
        settings.setModelOverride(" grok-voice-transcribe-3.0 ", for: .xai)
        XCTAssertEqual(Grok.model, "grok-voice-transcribe-3.0")
        XCTAssertEqual(Grok.formFields(keywords: [], clean: true).first?.value, "grok-voice-transcribe-3.0")
        settings.setModelOverride("", for: .xai)
        XCTAssertEqual(Grok.model, Grok.defaultModel)

        UserDefaults.standard.set("bad model/name", forKey: SettingsStore.modelOverrideKey(.openAI))
        XCTAssertNil(settings.modelOverride(for: .openAI))
        XCTAssertEqual(OpenAI.model, OpenAI.defaultModel)

        settings.setModelOverride("muse-voice-transcribe-2.0", for: .meta)
        XCTAssertEqual(MetaConfig().transcribeModel, "muse-voice-transcribe-2.0")
        XCTAssertEqual(MetaEngine(client: MetaClient(apiKey: { nil })).modelID, "muse-voice-transcribe-2.0")

        settings.setModelOverride("gemini-4-transcribe", for: .gemini)
        XCTAssertEqual(settings.transcribeModelOverride, "gemini-4-transcribe", "Gemini keeps its own key")
        // An on-device model is a file on this Mac, not a name in a request,
        // so an override here would be a value no engine ever reads — and
        // Advanced hides the field for exactly these.
        for local in SettingsStore.TranscriptionProvider.allCases.filter(\.isOnDevice) {
            settings.setModelOverride("anything", for: local)
            XCTAssertNil(settings.modelOverride(for: local), "\(local) is picked in Transcription")
            XCTAssertNil(
                UserDefaults.standard.string(forKey: SettingsStore.modelOverrideKey(local)),
                "\(local) must not even store an override"
            )
        }
    }

    /// A variant stored by another build — a newer choice, or the Phonon-2 one
    /// that was removed — must read back as v3 rather than leave Parakeet unusable.
    func testAnUnknownParakeetVariantReadsAsV3() {
        let settings = SettingsStore()
        XCTAssertEqual(settings.parakeetVariant, .v3)
        settings.setParakeetVariant(.ultra)
        XCTAssertEqual(ParakeetEngine().modelID, "parakeet-ultra", "the engine reports what was picked")

        UserDefaults.standard.set("parakeet-9", forKey: "parakeetVariant")
        XCTAssertEqual(settings.parakeetVariant, .v3)
        UserDefaults.standard.set("phonon2", forKey: "parakeetVariant")
        XCTAssertEqual(settings.parakeetVariant, .v3)
    }
}

/// A socket that answers what is sent to it, keyed by the JSON `type`.
private final class ScriptedTransport: LiveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var inbox: [Data]
    private var replies: [String: [Data]]
    private var sent: [String] = []
    private var closed = false

    init(script: [Data], replies: [String: [Data]]) {
        self.inbox = script
        self.replies = replies
    }

    var sentTypes: [String] { lock.withLock { sent } }

    func connect() async throws {}

    func send(_ data: Data) async throws {
        let type = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["type"] as? String ?? "binary"
        lock.withLock {
            sent.append(type)
            inbox.append(contentsOf: replies.removeValue(forKey: type) ?? [])
        }
    }

    func receive() async throws -> Data {
        let limit = Date().addingTimeInterval(5)
        while Date() < limit {
            let (next, isClosed) = lock.withLock { (inbox.isEmpty ? nil : inbox.removeFirst(), closed) }
            if let next { return next }
            if isClosed { throw URLError(.cancelled) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw URLError(.timedOut)
    }

    func close() { lock.withLock { closed = true } }
}

/// Answers each request with the next scripted reply, in order. One test at a
/// time loads it; XCTest runs a class's tests serially.
final class ScriptedReplies: URLProtocol {
    /// A negative status is a `URLError` code: no answer came back at all.
    typealias Reply = (status: Int, headers: [String: String], body: String)
    nonisolated(unsafe) private static var replies: [Reply] = []
    nonisolated(unsafe) private(set) static var served = 0
    /// Each request's body, as Latin-1: multipart headers around binary audio.
    nonisolated(unsafe) private(set) static var bodies: [String] = []

    static func load(_ scripted: [Reply]) {
        replies = scripted
        served = 0
        bodies = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard Self.served < Self.replies.count, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let reply = Self.replies[Self.served]
        Self.served += 1
        Self.bodies.append(Self.body(of: request))
        guard reply.status >= 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(URLError.Code(rawValue: reply.status)))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession hands a protocol the body as a stream.
    private static func body(of request: URLRequest) -> String {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var chunk = [UInt8](repeating: 0, count: 4_096)
            while case let read = stream.read(&chunk, maxLength: chunk.count), read > 0 { data.append(contentsOf: chunk[..<read]) }
        }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }
}
