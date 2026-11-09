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

/// The other services' requests are built from each vendor's published
/// reference (2026-10-18), not from probes, so these pin each shape exactly as
/// documented — a drift fails here, not as a 400 on someone's dictation.
final class TranscriptionEngineTests: XCTestCase {

    override func tearDown() {
        for key in ["transcriptionProvider", "liveTranscription", "legacyTranscribeEndpoint", "parakeetVariant",
                    "transcribeModelOverride"]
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
        XCTAssertEqual(enhanced?["model"] as? String, "MAI-Transcribe-2")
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
        XCTAssertEqual(model, "MAI-Transcribe-2")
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
        XCTAssertEqual(dialect.decode(json(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"Ship"}"#)), [.partial("Ship")])
        XCTAssertEqual(dialect.decode(json(#"{"type":"conversation.item.input_audio_transcription.intermediate","intermediate":"Ship it"}"#)), [.partial("Ship it")])
        XCTAssertEqual(dialect.decode(json(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"Ship it."}"#)),
                       [.final("Ship it."), .turnComplete])
        XCTAssertEqual(dialect.decode(json(#"{"type":"error","error":{"message":"nope"}}"#)), [.failed("nope")])
        XCTAssertEqual(dialect.turnEndFrames(), [.text(#"{"type":"input_audio_buffer.commit"}"#)])
        XCTAssertEqual(dialect.audioFrame(Data([0, 1])), .text(#"{"audio":"AAE=","type":"input_audio_buffer.append"}"#))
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
        XCTAssertEqual(fields.first?.value, "scribe_v2")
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

    func testLiveFollowsTheServicesStreamingSupport() {
        let settings = SettingsStore()
        settings.setLiveTranscription(true)
        settings.setTranscriptionProvider(.microsoft)
        XCTAssertTrue(settings.liveTranscriptionActive)
        // The legacy hatch is a Gemini transport; it does not stop others.
        settings.setLegacyTranscribeEndpoint(true)
        XCTAssertTrue(settings.liveTranscriptionActive)
        settings.setTranscriptionProvider(.gemini)
        XCTAssertFalse(settings.liveTranscriptionActive)
        settings.setTranscriptionProvider(.openAI)
        XCTAssertFalse(settings.liveTranscriptionActive)
    }

    func testTheLocalModelAsksForADownloadNotAKey() {
        SettingsStore().setTranscriptionProvider(.parakeet)
        XCTAssertEqual(SetupGap.apiKey.message, "Download the Parakeet model in Settings → Transcription")
        XCTAssertEqual(SetupGap.apiKey.fixTitle, "Download Model…")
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
        settings.setModelOverride("anything", for: .parakeet)
        XCTAssertNil(settings.modelOverride(for: .parakeet), "Parakeet's model is picked in Transcription")
    }

    /// The stored raw values are how an existing choice is found again; the
    /// model ids are what History records.
    func testParakeetVariantsAreStableAndDefaultToV3() {
        XCTAssertEqual(ParakeetVariant.allCases.map(\.rawValue), ["v3", "ultra"])
        XCTAssertEqual(ParakeetVariant.v3.modelID, "parakeet-tdt-0.6b-v3", "History rows from before variants")
        XCTAssertEqual(Set(ParakeetVariant.allCases.map(\.modelID)).count, ParakeetVariant.allCases.count)

        let settings = SettingsStore()
        XCTAssertEqual(settings.parakeetVariant, .v3)
        settings.setParakeetVariant(.ultra)
        XCTAssertEqual(settings.parakeetVariant, .ultra)
        XCTAssertEqual(ParakeetEngine().modelID, "parakeet-ultra")
        UserDefaults.standard.set("parakeet-9", forKey: "parakeetVariant")
        XCTAssertEqual(settings.parakeetVariant, .v3, "a newer build's variant reads as v3")
        UserDefaults.standard.set("phonon2", forKey: "parakeetVariant")
        XCTAssertEqual(settings.parakeetVariant, .v3, "the removed Phonon-2 choice reads as v3")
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
