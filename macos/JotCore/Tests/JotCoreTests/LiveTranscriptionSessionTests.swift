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

import Synchronization
import XCTest
@testable import JotCore

/// Every way a live session can end, driven against a scripted socket so the
/// failure modes that matter are exercised on every build rather than only when
/// someone's wifi drops mid-sentence.
final class LiveTranscriptionSessionTests: XCTestCase {

    /// A socket that says what the test tells it to say.
    ///
    /// State lives in a `Mutex` because every method here is `async` and
    /// `NSLock.lock()` is unavailable from an async context — rightly, since
    /// holding a lock across a suspension point is a deadlock waiting to
    /// happen. None of these critical sections suspends, and now none can.
    final class FakeTransport: LiveTransport {
        private struct State {
            var inbox: [Data]
            /// What the server says once activityEnd reaches it — the real
            /// order, since a server cannot end a turn it has not been told is
            /// over.
            var afterEnd: [Data]
            var sent: [Data] = []
            var connectError: Error?
            var sendErrorAfter: Int?
            var receiveHangs = false
            /// Models `URLSessionWebSocketTask.receive()`: it does not observe
            /// Task cancellation, and only returns once the socket is closed.
            var receiveIgnoresCancellation = false
            var closeCount = 0
        }

        private let state: Mutex<State>
        private let receiveError: LiveError?

        init(script: [Data], afterEnd: [Data] = [], receiveError: LiveError? = nil) {
            state = Mutex(State(inbox: script, afterEnd: afterEnd))
            self.receiveError = receiveError
        }

        var sent: [Data] { state.withLock { $0.sent } }
        var closeCount: Int { state.withLock { $0.closeCount } }
        var connectError: Error? {
            get { state.withLock { $0.connectError } }
            set { state.withLock { $0.connectError = newValue } }
        }
        var sendErrorAfter: Int? {
            get { state.withLock { $0.sendErrorAfter } }
            set { state.withLock { $0.sendErrorAfter = newValue } }
        }
        var receiveHangs: Bool {
            get { state.withLock { $0.receiveHangs } }
            set { state.withLock { $0.receiveHangs = newValue } }
        }
        var receiveIgnoresCancellation: Bool {
            get { state.withLock { $0.receiveIgnoresCancellation } }
            set { state.withLock { $0.receiveIgnoresCancellation = newValue } }
        }

        private var isClosed: Bool { state.withLock { $0.closeCount > 0 } }

        func connect() async throws {
            if let error = connectError { throw error }
        }

        func send(_ data: Data) async throws {
            let (count, limit) = state.withLock { ($0.sent.count, $0.sendErrorAfter) }
            if let limit, count >= limit {
                throw URLError(.networkConnectionLost)
            }
            state.withLock {
                $0.sent.append(data)
                if Self.kind(of: data) == "activityEnd" {
                    $0.inbox.append(contentsOf: $0.afterEnd)
                    $0.afterEnd = []
                }
            }
        }

        func receive() async throws -> Data {
            if let receiveError { throw receiveError }
            if receiveIgnoresCancellation {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().async {
                        let limit = Date().addingTimeInterval(5)
                        while !self.isClosed, Date() < limit { usleep(5_000) }
                        done.resume()
                    }
                }
                throw URLError(.cancelled)
            }
            if receiveHangs {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                throw URLError(.timedOut)
            }
            // Nothing to say yet: wait like a real socket on a quiet server,
            // but notice frames that activityEnd releases, and a close.
            let limit = Date().addingTimeInterval(30)
            while Date() < limit {
                let (next, closed) = state.withLock {
                    ($0.inbox.isEmpty ? nil : $0.inbox.removeFirst(), $0.closeCount > 0)
                }
                if let next { return next }
                if closed { throw URLError(.cancelled) }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            throw URLError(.timedOut)
        }

        func close() { state.withLock { $0.closeCount += 1 } }

        static func kind(of data: Data) -> String? {
            guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            if root["setup"] != nil { return "setup" }
            guard let realtime = root["realtimeInput"] as? [String: Any] else { return nil }
            if realtime["activityStart"] != nil { return "activityStart" }
            if realtime["activityEnd"] != nil { return "activityEnd" }
            if realtime["audio"] != nil { return "audio" }
            return nil
        }

        /// What was actually put on the wire, in order, as decoded JSON keys.
        var sentKinds: [String] { sent.compactMap(Self.kind(of:)) }
    }

    private func frame(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func setupCompleteFrame() -> Data { frame(["setupComplete": [:] as [String: Any]]) }
    private func finalFrame(_ text: String) -> Data {
        frame(["serverContent": ["inputTranscription": ["text": text]]])
    }
    private func partialFrame(_ text: String) -> Data {
        frame(["serverContent": ["interimInputTranscription": ["text": text]]])
    }
    static func turnCompleteFrame() -> Data {
        try! JSONSerialization.data(withJSONObject: ["serverContent": ["turnComplete": true]])
    }
    private func turnCompleteFrame() -> Data { Self.turnCompleteFrame() }

    private func makeSession(_ transport: FakeTransport, ring: PCMRing = PCMRing()) -> LiveTranscriptionSession {
        LiveTranscriptionSession(transport: transport, setup: LiveSetup(), ring: ring)
    }

    // MARK: - The happy path

    func testGeminiGatewayAndVerbatimTextFrames() throws {
        let base = try XCTUnwrap(URL(string: "https://gateway.example:8443/prefix/"))
        let url = try XCTUnwrap(WebSocketTransport.liveURL(endpoint: base))
        XCTAssertEqual(url.absoluteString, "wss://gateway.example:8443/prefix/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        XCTAssertNil(WebSocketTransport.liveURL(endpoint: try XCTUnwrap(URL(string: "http://localhost"))))
        for smart in [true, false] {
            let dialect = GeminiLiveDialect(setup: LiveSetup(model: "custom", smart: smart, languageCodes: ["fa", "tl"]))
            let frames = dialect.openingFrames() + dialect.turnStartFrames() + [dialect.audioFrame(Data())] + dialect.turnEndFrames()
            for frame in frames {
                guard case .text(let json) = frame else { return XCTFail("Expected JSON text") }
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
                if let setup = object["setup"] as? [String: Any] {
                    XCTAssertEqual(setup["model"] as? String, "models/custom")
                    let transcription = try XCTUnwrap(setup["inputAudioTranscription"] as? [String: Any])
                    XCTAssertEqual(transcription["languageCodes"] as? [String], smart ? nil : ["fa-IR", "fil-PH"])
                }
            }
        }
    }

    func testGoAwayDuringFinalizationStillAcceptsTheCompletedTurn() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame()], afterEnd: [
            frame(["goAway": ["timeLeft": "2s"]]), finalFrame("Done."), turnCompleteFrame(),
        ])
        let session = makeSession(transport)
        try await session.start()
        let outcome = await session.finish(deadline: 1)
        XCTAssertEqual(outcome, .completed("Done."))
    }

    private func retryingSession(first: FakeTransport, second: FakeTransport, setup: LiveSetup) -> LiveTranscriptionSession {
        let connections = AsyncStream.makeStream(of: FakeTransport.self)
        connections.continuation.yield(first)
        connections.continuation.yield(second)
        connections.continuation.finish()
        return LiveTranscriptionSession(build: {
            var iterator = connections.stream.makeAsyncIterator()
            let transport = await iterator.next() ?? first
            return (transport, GeminiLiveDialect(setup: setup))
        })
    }

    private func sentSetup(_ socket: FakeTransport) throws -> [String: Any] {
        let bytes = try XCTUnwrap(socket.sent.first)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        return try XCTUnwrap(root["setup"] as? [String: Any])
    }

    func testInvalidSetupRetriesWithoutVocabularyBeforeSendingAudio() async throws {
        let first = FakeTransport(script: [], receiveError: .socketClosed(1007))
        let second = FakeTransport(script: [setupCompleteFrame()], afterEnd: [finalFrame("Done."), turnCompleteFrame()])
        let session = retryingSession(first: first, second: second, setup: LiveSetup(customVocabulary: ["term"]))
        session.enqueue(Data([1, 2]))
        try await session.start()
        let outcome = await session.finish(deadline: 1)
        XCTAssertEqual(outcome, .completed("Done."))
        XCTAssertEqual(first.sentKinds, ["setup"])
        let setup = try sentSetup(second)
        XCTAssertEqual(setup["inputAudioTranscription"] as? [String: String], ["mode": "SMART"])
        let bytes = await session.acceptedBytes
        XCTAssertEqual(bytes, 2)
    }

    func testInvalidSetupRetriesOnlyIfTheLanguageHintWasSent() async throws {
        let unsupported = ["cy", "si", "ta", "ur"]
        for mask in 1..<16 {
            let codes = unsupported.enumerated().compactMap { mask & (1 << $0.offset) == 0 ? nil : $0.element }
            try await checkLanguageRetry(codes, smart: false, shouldRetry: false)
        }
        try await checkLanguageRetry(["en", "fa"], smart: true, shouldRetry: false)
        try await checkLanguageRetry(["cy", "en", "fa"], smart: false, shouldRetry: true)
    }

    private func checkLanguageRetry(_ codes: [String], smart: Bool, shouldRetry: Bool) async throws {
        let first = FakeTransport(script: [], receiveError: .socketClosed(1007))
        let second = FakeTransport(script: [setupCompleteFrame()])
        let session = retryingSession(first: first, second: second,
            setup: LiveSetup(model: "pin", smart: smart, languageCodes: codes))
        do {
            try await session.start()
            await session.abort()
            XCTAssertTrue(shouldRetry, "\(codes)")
            let setup = try sentSetup(second)
            XCTAssertEqual(setup["model"] as? String, "models/pin")
            XCTAssertEqual(setup["inputAudioTranscription"] as? [String: String], ["mode": "VERBATIM"])
        } catch LiveError.socketClosed(1007) {
            XCTAssertFalse(shouldRetry, "\(codes)")
            XCTAssertTrue(second.sent.isEmpty)
        }
        let original = try XCTUnwrap(sentSetup(first)["inputAudioTranscription"] as? [String: Any])
        XCTAssertEqual(original["languageCodes"] as? [String], shouldRetry ? ["en-US", "fa-IR"] : nil)
    }

    func testCleanSessionCompletesWithFinalText() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame()],
                                      afterEnd: [finalFrame("Ship it on Friday."), turnCompleteFrame()])
        let session = makeSession(transport)
        try await session.start()
        session.enqueue(Data(repeating: 0x01, count: 3_328))
        try await Task.sleep(nanoseconds: 120_000_000)
        let outcome = await session.finish(deadline: 2.0)
        XCTAssertEqual(outcome, .completed("Ship it on Friday."))
    }

    // MARK: - The whole turn, not its first sentence

    /// A turn can carry several finals. Returning at the first one put the
    /// opening clause on the cursor and dropped the rest — a fluent prefix that
    /// no check downstream can tell from a whole sentence. (SMART, the
    /// default: each final is the whole transcript so far.)
    func testFinishWaitsForTurnCompleteNotTheFirstFinal() async throws {
        let transport = FakeTransport(
            script: [setupCompleteFrame(), finalFrame("Ship it")],
            afterEnd: [finalFrame("Ship it on Friday."), turnCompleteFrame()]
        )
        let session = makeSession(transport)
        try await session.start()
        session.enqueue(Data(repeating: 0x01, count: 3_328))
        try await Task.sleep(nanoseconds: 120_000_000)
        let outcome = await session.finish(deadline: 2.0)
        XCTAssertEqual(outcome, .completed("Ship it on Friday."),
                       "every final up to the end of the turn belongs in the transcript")
    }

    func testInputGraceCannotExtendTheFinishBudget() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame()],
                                      afterEnd: [finalFrame("prefix"), turnCompleteFrame()])
        let session = makeSession(transport)
        try await session.start()
        let outcome = await session.finish(deadline: 0.1)
        guard case .unusable = outcome else { return XCTFail("Accepted an unsettled turn") }
        XCTAssertEqual(transport.closeCount, 1)
    }

    /// Finals without an end-of-turn are a transcript that may be missing its
    /// tail. The upload decides, never the prefix.
    func testFinalsWithoutTurnCompleteAreUnusable() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame()], afterEnd: [finalFrame("Ship it")])
        let session = makeSession(transport)
        try await session.start()
        let outcome = await session.finish(deadline: 0.4)
        guard case .unusable = outcome else {
            return XCTFail("finals with no end-of-turn must fall back, got \(outcome)")
        }
    }

    /// An end-of-turn from before our activityEnd ends some other turn; taking it
    /// would accept the finals before the user stopped talking.
    func testTurnCompleteBeforeActivityEndDoesNotCount() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("Ship it"), turnCompleteFrame()])
        let session = makeSession(transport)
        try await session.start()
        try await Task.sleep(nanoseconds: 120_000_000)
        let outcome = await session.finish(deadline: 0.4)
        guard case .unusable = outcome else {
            return XCTFail("a premature end-of-turn must not complete the session, got \(outcome)")
        }
    }

    /// One frame carrying the final, the next interim, and the end of the turn.
    /// Returning the first field found used to hand the interim to the HUD and
    /// lose the final altogether.
    func testFrameWithFinalInterimAndTurnCompleteDeliversAllOfThem() async throws {
        let combined = frame(["serverContent": [
            "interimInputTranscription": ["text": "ship it on fri"],
            "inputTranscription": ["text": "Ship it on Friday."],
            "turnComplete": true,
        ]])
        let transport = FakeTransport(script: [setupCompleteFrame()], afterEnd: [combined])
        let session = makeSession(transport)
        try await session.start()
        let outcome = await session.finish(deadline: 1.0)
        XCTAssertEqual(outcome, .completed("Ship it on Friday."))
    }

    /// Once the turn is complete the words are all in hand; the server closing
    /// the socket afterwards must not throw them away.
    func testDisconnectAfterTurnCompleteStillCompletes() async throws {
        let transport = FakeTransport(
            script: [setupCompleteFrame()],
            afterEnd: [finalFrame("Done."), turnCompleteFrame(), frame(["goAway": [:] as [String: Any]])]
        )
        let session = makeSession(transport)
        try await session.start()
        let outcome = await session.finish(deadline: 1.0)
        XCTAssertEqual(outcome, .completed("Done."))
    }

    // MARK: - Decoding

    func testDecodeReturnsEveryEventInActionOrder() {
        let data = frame(["serverContent": [
            "interimInputTranscription": ["text": "b"],
            "inputTranscription": ["text": "A."],
            "turnComplete": true,
        ]])
        XCTAssertEqual(LiveProtocol.decode(data), [.final("A."), .partial("b"), .turnComplete],
                       "the final must be recorded before the turn is declared over")
    }

    func testDecodeAcceptsSnakeCaseAndGenerationComplete() {
        let snake = frame(["server_content": ["input_transcription": ["text": "A."], "turn_complete": true]])
        XCTAssertEqual(LiveProtocol.decode(snake), [.final("A."), .turnComplete])
        let generation = frame(["serverContent": ["generationComplete": true]])
        XCTAssertEqual(LiveProtocol.decode(generation), [.turnComplete])
        let snakeGeneration = frame(["server_content": ["generation_complete": true]])
        XCTAssertEqual(LiveProtocol.decode(snakeGeneration), [.turnComplete])
    }

    func testMalformedFinalNeverClearsOrCompletesEitherMode() {
        for (root, field, end) in [("serverContent", "inputTranscription", "turnComplete"),
                                   ("server_content", "input_transcription", "turn_complete")] {
            for smart in [false, true] {
                let invalid: [Any] = [NSNull(), 7, "words", ["text": NSNull()], ["text": 7],
                                      ["text": ["value": "words"]], ["text": ["words"]]]
                for input in invalid {
                    let data = frame([root: [field: input, end: true]])
                    let events = LiveProtocol.decode(data, smart: smart)
                    guard events.count == 1, case .failed = events[0] else {
                        return XCTFail("Accepted \(input) as \(events)")
                    }
                }
            }
        }
    }

    func testDecodeIgnoresFalseFlagsAndUnknownFrames() {
        XCTAssertEqual(LiveProtocol.decode(frame(["serverContent": ["turnComplete": false]])), [])
        XCTAssertEqual(LiveProtocol.decode(frame(["usageMetadata": ["totalTokenCount": 3]])), [])
        XCTAssertEqual(LiveProtocol.decode(Data("not json".utf8)), [])
    }

    func testDecodeKeepsTheFinalWhenGoAwayShareTheFrame() {
        let data = frame(["serverContent": ["inputTranscription": ["text": "A."]], "goAway": [:] as [String: Any]])
        XCTAssertEqual(LiveProtocol.decode(data), [.final("A."), .goAway])
    }

    /// Whole segments and self-spacing fragments must both come out as prose.
    func testJoinFinalsHandlesSegmentsAndFragments() {
        XCTAssertEqual(LiveProtocol.joinFinals(["Ship it.", "Then go."]), "Ship it. Then go.")
        XCTAssertEqual(LiveProtocol.joinFinals([" Ship", " it", " on Friday."]), "Ship it on Friday.")
        XCTAssertEqual(LiveProtocol.joinFinals(["Ship it ", "on Friday"]), "Ship it on Friday")
        XCTAssertEqual(LiveProtocol.joinFinals(["Ship it on Friday", "."]), "Ship it on Friday.")
        XCTAssertEqual(LiveProtocol.joinFinals(["Dear Sam,\n", "thanks."]), "Dear Sam,\nthanks.",
                       "the model's own line breaks are not ours to touch")
        XCTAssertEqual(LiveProtocol.joinFinals([]), "")
    }

    /// SMART finals are cumulative: each is the whole transcript so far, so
    /// joining them would insert the earlier words twice.
    func testSmartFinalsReplaceRatherThanAppend() {
        let smart = GeminiLiveDialect(setup: LiveSetup(smart: true))
        XCTAssertEqual(smart.joinFinals(["Ship it.", "Ship it. Then go."]), "Ship it. Then go.")
        let verbatim = GeminiLiveDialect(setup: LiveSetup(smart: false))
        XCTAssertEqual(verbatim.joinFinals(["Ship it.", "Then go."]), "Ship it. Then go.")
    }

    /// "Delete everything" in SMART mode arrives as a final with `text` unset;
    /// dropping it would leave the cleared words to be inserted.
    func testSmartFinalWithUnsetTextClearsTheTranscript() {
        let cleared = frame(["serverContent": ["inputTranscription": [:] as [String: Any], "turnComplete": true]])
        let smart = GeminiLiveDialect(setup: LiveSetup(smart: true))
        XCTAssertEqual(smart.decode(cleared), [.final(""), .turnComplete])
        XCTAssertEqual(smart.joinFinals(["Ship it.", ""]), "")
        let verbatim = GeminiLiveDialect(setup: LiveSetup(smart: false))
        XCTAssertEqual(verbatim.decode(cleared), [.turnComplete])
    }

    /// The ordering guarantee that stops the user's last words being cut off:
    /// activityEnd must reach the wire AFTER every audio chunk queued before it.
    func testActivityEndNeverOvertakesQueuedAudio() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame()], afterEnd: [finalFrame("done"), turnCompleteFrame()])
        let session = makeSession(transport)
        try await session.start()
        for _ in 0..<12 { session.enqueue(Data(repeating: 0x02, count: 3_328)) }
        _ = await session.finish(deadline: 2.0)

        let kinds = transport.sentKinds
        let endIndex = try XCTUnwrap(kinds.firstIndex(of: "activityEnd"))
        let audioIndices = kinds.enumerated().filter { $0.element == "audio" }.map(\.offset)
        XCTAssertFalse(audioIndices.isEmpty, "audio must actually have been sent")
        XCTAssertTrue(audioIndices.allSatisfy { $0 < endIndex },
                      "every audio chunk must precede activityEnd — the server finalizes on what it has")
    }

    func testSetupIsSentBeforeActivityStart() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("x")])
        let session = makeSession(transport)
        try await session.start()
        _ = await session.finish(deadline: 1.0)
        let kinds = transport.sentKinds
        XCTAssertEqual(kinds.first, "setup")
        XCTAssertEqual(kinds.dropFirst().first, "activityStart")
    }

    // MARK: - Everything that must fall back

    /// The failure the whole design is arranged around: dropped audio yields a
    /// fluent-but-truncated transcript. It must NEVER be promoted.
    func testDroppedAudioDisqualifiesTheSession() async throws {
        // A ring so small that streaming more than a second guarantees eviction.
        let ring = PCMRing(seconds: 1.0)
        let transport = FakeTransport(script: [setupCompleteFrame()],
                                      afterEnd: [finalFrame("…by Friday."), turnCompleteFrame()])
        let session = LiveTranscriptionSession(transport: transport, setup: LiveSetup(), ring: ring)
        // Fill before start so nothing can drain it: the socket is not pumping yet.
        for _ in 0..<40 { ring.append(Data(repeating: 0x03, count: 3_328)) }
        XCTAssertTrue(ring.didDrop, "precondition: the ring must have evicted")

        try await session.start()
        let outcome = await session.finish(deadline: 1.0)
        guard case .unusable(let why) = outcome else {
            return XCTFail("a truncated stream must be unusable, got \(outcome)")
        }
        XCTAssertTrue(why.contains("truncated"), "the reason should name truncation, got: \(why)")
    }

    func testSetupTimeoutIsThrownNotSwallowed() async {
        let transport = FakeTransport(script: [])
        transport.receiveHangs = true
        let session = makeSession(transport)
        do {
            try await session.start(setupTimeout: 0.2)
            XCTFail("start must throw when setup never completes")
        } catch {
            // Any throw is correct — the caller falls back to batch either way.
        }
    }

    func testConnectFailureThrows() async {
        let transport = FakeTransport(script: [])
        transport.connectError = URLError(.notConnectedToInternet)
        let session = makeSession(transport)
        do {
            try await session.start(setupTimeout: 0.5)
            XCTFail("start must throw when the socket cannot connect")
        } catch {}
    }

    func testServerErrorEnvelopeIsRefusedWithoutEchoingProviderDetails() async {
        let marker = "sensitive-live-echo"
        let response = frame(["error": ["message": marker, "code": marker, "status": marker]])
        let transport = FakeTransport(script: [response])
        let session = makeSession(transport)
        do {
            try await session.start(setupTimeout: 1.0)
            XCTFail("an error envelope during setup must throw")
        } catch {
            guard case LiveError.refused(let detail) = error else { return XCTFail("Expected a live refusal") }
            XCTAssertFalse(detail.contains(marker))
        }
    }

    func testServerErrorDuringGraceDisqualifiesThePrefixWithoutEchoingDetails() async throws {
        let marker = "sensitive-live-echo"
        let transport = FakeTransport(script: [setupCompleteFrame()], afterEnd: [
            finalFrame("prefix"), turnCompleteFrame(), frame(["error": ["message": marker]]),
        ])
        let session = makeSession(transport)
        try await session.start()
        guard case .unusable(let reason) = await session.finish(deadline: 1) else {
            return XCTFail("Accepted the prefix")
        }
        XCTAssertFalse(reason.contains(marker))
    }

    func testNoFinalBeforeDeadlineIsUnusable() async throws {
        // Setup succeeds, then the server says nothing more.
        let transport = FakeTransport(script: [setupCompleteFrame()])
        let session = makeSession(transport)
        try await session.start()
        session.enqueue(Data(repeating: 0x04, count: 1_024))
        let outcome = await session.finish(deadline: 0.4)
        guard case .unusable = outcome else {
            return XCTFail("no final transcript must be unusable, got \(outcome)")
        }
    }

    func testGoAwayMakesTheSessionUnusable() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), frame(["goAway": [:] as [String: Any]])])
        let session = makeSession(transport)
        try await session.start()
        try await Task.sleep(nanoseconds: 120_000_000)
        let outcome = await session.finish(deadline: 0.5)
        guard case .unusable = outcome else {
            return XCTFail("goAway must be unusable, got \(outcome)")
        }
    }

    func testSendFailureMidStreamIsUnusable() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("partial words")])
        let session = makeSession(transport)
        try await session.start()
        // setup + activityStart already sent; fail on the next write.
        transport.sendErrorAfter = 2
        for _ in 0..<4 { session.enqueue(Data(repeating: 0x05, count: 3_328)) }
        try await Task.sleep(nanoseconds: 150_000_000)
        let outcome = await session.finish(deadline: 0.5)
        guard case .unusable = outcome else {
            return XCTFail("a mid-stream send failure must be unusable, got \(outcome)")
        }
    }

    // MARK: - Partials must never become the transcript

    func testPartialsAreNeverPromotedToTheOutcome() async throws {
        let transport = FakeTransport(script: [
            setupCompleteFrame(),
            partialFrame("ship it on fry"),
            partialFrame("ship it on friday"),
        ], afterEnd: [finalFrame("Ship it on Friday."), turnCompleteFrame()])
        let session = makeSession(transport)
        try await session.start()
        try await Task.sleep(nanoseconds: 200_000_000)
        let outcome = await session.finish(deadline: 1.5)
        XCTAssertEqual(outcome, .completed("Ship it on Friday."),
                       "the outcome must be the FINAL text, never the last interim")
    }

    func testPartialOnlySessionIsUnusable() async throws {
        // Even with the turn declared complete: an interim is never a transcript.
        let transport = FakeTransport(script: [setupCompleteFrame(), partialFrame("half a thought")],
                                      afterEnd: [turnCompleteFrame()])
        let session = makeSession(transport)
        try await session.start()
        try await Task.sleep(nanoseconds: 120_000_000)
        let outcome = await session.finish(deadline: 0.4)
        guard case .unusable = outcome else {
            return XCTFail("interim text alone must never be usable, got \(outcome)")
        }
    }

    // MARK: - Lifecycle

    func testAbortIsIdempotent() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("x")])
        let session = makeSession(transport)
        try await session.start()
        await session.abort()
        await session.abort()
        await session.abort()
        XCTAssertEqual(transport.closeCount, 1, "close must happen exactly once however many aborts arrive")
    }

    /// Key-up before the handshake lands. Leaving the socket open meant setup
    /// completed later and the whole recording streamed — and billed — beside
    /// the upload, its partials painting over the processing pill.
    func testFinishBeforeSetupClosesTheSocketAndStopsTheHandshake() async throws {
        let transport = FakeTransport(script: [])   // the server never answers setup
        let session = makeSession(transport)
        let started = Task { try await session.start(setupTimeout: 5.0) }
        try await Task.sleep(nanoseconds: 50_000_000)

        let outcome = await session.finish(deadline: 1.0)
        guard case .cancelled = outcome else { return XCTFail("expected cancelled, got \(outcome)") }
        XCTAssertGreaterThanOrEqual(transport.closeCount, 1, "every early return must close the socket")

        let began = Date()
        do {
            try await started.value
            XCTFail("the handshake must not go on to complete")
        } catch {
            XCTAssertEqual(error as? LiveError, .abandoned, "our own close is not a live failure")
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.0, "the handshake must stop when the socket closes")
        XCTAssertFalse(transport.sentKinds.contains("activityStart"), "nothing may stream after finish gave up")
        for await _ in await session.partials {}   // the HUD stream is finished, not left dangling
    }

    /// Esc mid-finish cancels the task. Task.sleep then returns at once, so the
    /// old loops spun flat out until their deadlines and then blamed live mode.
    func testCancellingFinishReturnsPromptlyAsCancelled() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame()])   // no end of turn, ever
        let session = makeSession(transport)
        try await session.start()
        let finishing = Task { await session.finish(deadline: 6.0) }
        try await Task.sleep(nanoseconds: 100_000_000)
        let began = Date()
        finishing.cancel()
        let outcome = await finishing.value
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5)
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertGreaterThanOrEqual(transport.closeCount, 1)
    }

    func testAbortDuringFinishReturnsPromptlyAsCancelled() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame()])
        let session = makeSession(transport)
        try await session.start()
        let finishing = Task { await session.finish(deadline: 6.0) }
        try await Task.sleep(nanoseconds: 100_000_000)
        let began = Date()
        await session.abort()
        let outcome = await finishing.value
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5)
        XCTAssertEqual(outcome, .cancelled)
    }

    /// A blip, Esc, or silence discard aborts mid-handshake. That throw must say
    /// so, or it is counted as the connection failing.
    func testAbortDuringSetupThrowsAbandoned() async throws {
        let transport = FakeTransport(script: [])
        let session = makeSession(transport)
        let started = Task { try await session.start(setupTimeout: 5.0) }
        try await Task.sleep(nanoseconds: 50_000_000)
        await session.abort()
        do {
            try await started.value
            XCTFail("start must throw once aborted")
        } catch {
            XCTAssertEqual(error as? LiveError, .abandoned)
        }
    }

    func testStartAfterAbortNeverConnects() async {
        let transport = FakeTransport(script: [setupCompleteFrame()])
        let session = makeSession(transport)
        await session.abort()
        do {
            try await session.start()
            XCTFail("an abandoned session must not open a socket")
        } catch {
            XCTAssertEqual(error as? LiveError, .abandoned)
        }
        XCTAssertTrue(transport.sentKinds.isEmpty)
    }

    /// The real socket's receive ignores Task cancellation, and a task group
    /// cannot return until every child has — so the timeout must close the
    /// socket, or it bounds nothing.
    func testSetupTimeoutHoldsWhenReceiveIgnoresCancellation() async {
        let transport = FakeTransport(script: [])
        transport.receiveIgnoresCancellation = true
        let session = makeSession(transport)
        let began = Date()
        do {
            try await session.start(setupTimeout: 0.2)
            XCTFail("start must throw when setup never completes")
        } catch {
            XCTAssertEqual(error as? LiveError, .setupTimedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.5,
                          "the setup bound must hold against a receive that only a close can end")
    }

    /// The real transport, with no network: once closed (and its URLSession
    /// invalidated), connect must refuse rather than open a socket nobody owns —
    /// or raise for creating a task on an invalidated session.
    func testWebSocketTransportRefusesToConnectAfterClose() async {
        let transport = WebSocketTransport(apiKey: { "unused" })
        transport.close()
        transport.close()   // idempotent: a second invalidate must not happen
        do {
            try await transport.connect()
            XCTFail("a closed transport must not connect")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
        }
    }

    func testGeminiRejectsMissingOrRevokedCredentialsBeforeOpeningASocket() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://gateway.invalid"))
        for (key, authorized) in [("", true), (" \t\n", true), ("fixture", false)] {
            let socket = WebSocketTransport(endpoint: endpoint, apiKey: { key }, isAuthorized: { authorized })
            defer { socket.close() }
            do {
                try await socket.connect()
                XCTFail("Dispatched an unauthorized handshake")
            } catch {
                XCTAssertEqual(error as? TranscriptionError, .auth)
            }
        }
    }

    func testGeminiRevocationRejectsEveryFrameWithoutReadingTheKey() async {
        let socket = WebSocketTransport(apiKey: {
            XCTFail("A frame must not read the key")
            return "fixture"
        }, isAuthorized: { false })
        defer { socket.close() }
        for frame in [LiveFrame.text("setup"), .binary(Data([1, 2]))] {
            do {
                try await socket.send(frame)
                XCTFail("Accepted an unauthorized frame")
            } catch {
                XCTAssertEqual(error as? TranscriptionError, .auth)
            }
        }
    }

    func testGeminiHandshakeRedirectsRequireTheOriginalSecureOriginAndCurrentAuthorization() async throws {
        let source = try XCTUnwrap(URL(string: "wss://gateway.example:8443/prefix/ws"))
        var original = URLRequest(url: source)
        original.setValue("fixture", forHTTPHeaderField: "x-goog-api-key")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        // Supply redirect decisions to a suspended task. Nothing hits the network.
        let task = session.webSocketTask(with: original)
        for status in [302, 307, 308] {
            for (target, authorized, allowed) in [
                ("wss://other.example:8443/ws", true, false),
                ("wss://gateway.example/ws", true, false),
                ("ws://gateway.example:8443/ws", true, false),
                ("wss://gateway.example:8443/ws", false, false),
                ("wss://gateway.example:8443/ws", true, true),
            ] {
                let delegate = GeminiLiveRedirects(isAuthorized: { authorized })
                let redirect = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: status,
                    httpVersion: nil, headerFields: ["Location": target]))
                let url = try XCTUnwrap(URL(string: target))
                let next = await delegate.urlSession(session, task: task, willPerformHTTPRedirection: redirect,
                                                     newRequest: URLRequest(url: url))
                XCTAssertEqual(next?.url, allowed ? url : nil, "HTTP \(status) to \(target)")
                XCTAssertEqual(next?.value(forHTTPHeaderField: "x-goog-api-key"), allowed ? "fixture" : nil)
            }
        }
    }

    func testFinishBeforeStartFallsBackAndDoesNotCrash() async {
        let transport = FakeTransport(script: [])
        let session = makeSession(transport)
        let outcome = await session.finish(deadline: 0.2)
        guard case .cancelled = outcome else {
            return XCTFail("nothing was started, so nothing failed: got \(outcome)")
        }
    }

    func testEmptyFinalIsUnusable() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame()],
                                      afterEnd: [finalFrame("   "), turnCompleteFrame()])
        let session = makeSession(transport)
        try await session.start()
        try await Task.sleep(nanoseconds: 120_000_000)
        let outcome = await session.finish(deadline: 0.5)
        guard case .unusable = outcome else {
            return XCTFail("whitespace-only text must not be inserted, got \(outcome)")
        }
    }
}
