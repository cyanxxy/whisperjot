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

@MainActor
final class DictationCoordinatorTests: XCTestCase {

    // MARK: Fakes

    /// `AudioCapturing` is `Sendable`, so every field lives behind one lock
    /// rather than as mutable stored state. The properties keep the shape tests
    /// already use; only the storage moved.
    final class FakeCapture: AudioCapturing {
        private struct State {
            var onLevel: (@Sendable (Float) -> Void)?
            var onDeviceChange: (@Sendable (String) -> Void)?
            var onWriteFailure: (@Sendable () -> Void)?
            var onEngineDied: (@Sendable (String) -> Void)?
            var startError: Error?
            var result = AudioCaptureResult(framesWritten: 16_000, durationSeconds: 1.0)
            var stopDelayNanos: UInt64 = 0
            var started = false
            var stopCount = 0
            var trailingLevelSubscriptions = 0
            var pcmSink: (@Sendable (Data) -> Void)?
        }

        private let state = Mutex(State())

        var onLevel: (@Sendable (Float) -> Void)? {
            get { state.withLock { $0.onLevel } }
            set {
                state.withLock {
                    if $0.started, newValue != nil { $0.trailingLevelSubscriptions += 1 }
                    $0.onLevel = newValue
                }
            }
        }
        var trailingLevelSubscriptions: Int { state.withLock { $0.trailingLevelSubscriptions } }
        var onDeviceChange: (@Sendable (String) -> Void)? {
            get { state.withLock { $0.onDeviceChange } }
            set { state.withLock { $0.onDeviceChange = newValue } }
        }
        var onWriteFailure: (@Sendable () -> Void)? {
            get { state.withLock { $0.onWriteFailure } }
            set { state.withLock { $0.onWriteFailure = newValue } }
        }
        var onEngineDied: (@Sendable (String) -> Void)? {
            get { state.withLock { $0.onEngineDied } }
            set { state.withLock { $0.onEngineDied = newValue } }
        }
        var startError: Error? {
            get { state.withLock { $0.startError } }
            set { state.withLock { $0.startError = newValue } }
        }
        var result: AudioCaptureResult {
            get { state.withLock { $0.result } }
            set { state.withLock { $0.result = newValue } }
        }
        /// Simulates the HAL drain + graph teardown so tests can act while a
        /// stop is still in flight (Esc during finalizing, a fast re-press).
        var stopDelayNanos: UInt64 {
            get { state.withLock { $0.stopDelayNanos } }
            set { state.withLock { $0.stopDelayNanos = newValue } }
        }
        var started: Bool { state.withLock { $0.started } }
        var stopCount: Int { state.withLock { $0.stopCount } }

        /// Held so tests can assert the coordinator wires (or deliberately does
        /// not wire) a live sink, and can feed synthetic PCM through it.
        var pcmSink: (@Sendable (Data) -> Void)? { state.withLock { $0.pcmSink } }

        func start(writingTo url: URL, pcmSink: (@Sendable (Data) -> Void)?) throws {
            try state.withLock {
                if let error = $0.startError { throw error }
                $0.pcmSink = pcmSink
                $0.started = true
                $0.trailingLevelSubscriptions = 0
            }
        }
        func stop() async -> AudioCaptureResult {
            let delay = state.withLock {
                $0.stopCount += 1
                return $0.stopDelayNanos
            }
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            // Read AFTER the drain, not before: the whole point of
            // `stopDelayNanos` is that a test can act while the stop is in
            // flight, and a result set during that window is the one it means.
            return state.withLock { $0.result }
        }
    }

    struct FakeTranscription: TranscriptionServicing {
        var result: Result<TranscriptionResult, TranscriptionError> =
            .success(TranscriptionResult(rawTranscript: "raw", cleanedTranscript: "clean", modelID: "test"))
        /// Simulates a slow round-trip so tests can act mid-flight.
        var delayNanos: UInt64 = 0
        /// What the request was sent with.
        var seenContext: ContextBox?
        func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
            seenContext?.set(context)
            if delayNanos > 0 {
                try? await Task.sleep(nanoseconds: delayNanos)
            }
            switch result {
            case .success(let r): return r
            case .failure(let e): throw e
            }
        }
    }

    /// A fixed yield count can run entirely before the audio worker
    /// stops. Wait for the same held reply the restart proofs use.
    private func checkInFlight(_ c: DictationCoordinator, _ service: PendingReplies) async throws {
        do {
            try await eventually("the service received the recording") { service.started > 0 }
        } catch {
            await service.gates[0].resolve(.complete)
            throw error
        }
        XCTAssertEqual(c.state, .transcribing)
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertEqual(service.started, 1)
        XCTAssertTrue(service.returned.isEmpty)
        XCTAssertNil(inserter.insertedText)
    }

    private func answer(_ service: PendingReplies) async throws {
        await service.gates[0].resolve(.complete)
        try await eventually("the service answered") { service.returned.contains(0) }
        XCTAssertEqual(service.started, 1)
        XCTAssertEqual(capture.stopCount, 1)
    }

    private func checkDelivery(_ c: DictationCoordinator, _ service: PendingReplies) async throws {
        try await answer(service)
        try await eventually("the held answer reached the cursor") { c.state.isTerminal }
        XCTAssertEqual(c.state, .done(.inserted))
        XCTAssertEqual(inserter.insertedText, "clean 0")
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertEqual(service.started, 1)
    }

    private func startAndReport(_ level: Float, to c: DictationCoordinator) async throws {
        XCTAssertTrue(c.handle(.begin))
        try await eventually("the microphone started") { capture.started && c.state == .recording(locked: false) }
        capture.onLevel?(level)
        try await eventually("the coordinator read the level") { c.micLevel == AudioLevelCurve.meter(level) }
    }

    final class ContextBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: DictationContext?
        var value: DictationContext? { lock.withLock { _value } }
        func set(_ context: DictationContext) { lock.withLock { _value = context } }
    }

    final class FakeInserter: TextInserting {
        var outcome: InsertionOutcome = .inserted
        private(set) var insertedText: String?
        var during: (@MainActor () -> Void)?
        private(set) var allowedSubmit: Bool?
        func insert(_ text: String, context: DictationContext, allowSubmit: Bool) async -> InsertionOutcome {
            insertedText = text
            allowedSubmit = allowSubmit
            during?()
            return outcome
        }
    }

    private var capture: FakeCapture!
    private var inserter: FakeInserter!
    private var fakeNow = Date()
    private var sandbox: URL!

    // The async overrides, not the ObjC `setUp()`: this class is `@MainActor`,
    // so its properties are too, and only the async form inherits that
    // isolation instead of running nonisolated.
    override func setUp() async throws {
        try await super.setUp()
        // Never touch the user's real recordings from tests.
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-tests-\(UUID().uuidString)", isDirectory: true)
        FileLayout.overrideRoot = sandbox
    }

    override func tearDown() async throws {
        FileLayout.overrideRoot = nil
        if let sandbox {
            try? FileManager.default.removeItem(at: sandbox)
        }
        try await super.tearDown()
    }

    private func makeCoordinator(
        transcription: any TranscriptionServicing = FakeTranscription(),
        currentProvider: @escaping @MainActor () -> SettingsStore.TranscriptionProvider = { .gemini },
        noiseHandling: Bool = false,
        secureInput: Bool = false,
        makeLiveSession: @escaping @MainActor (SettingsStore.TranscriptionProvider) -> LiveTranscribing? = { _ in nil },
        screenTerms: @escaping @Sendable (DictationContext) async -> [String] = { _ in [] }
    ) -> DictationCoordinator {
        capture = FakeCapture()
        inserter = FakeInserter()
        fakeNow = Date()
        let coordinator = DictationCoordinator(
            // Read at each key-down, so a test can hand the next session a
            // fresh engine while the previous one is still stopping.
            audioFactory: { [unowned self] in self.capture },
            transcription: transcription,
            insertion: inserter,
            now: { [weak self] in self?.fakeNow ?? Date() },
            // Explicit, never read from UserDefaults: a developer with the
            // experiment switched on must not get different test results.
            noiseHandlingEnabled: { noiseHandling },
            currentProvider: currentProvider,
            // Never read the host's real secure-input state: it is system-wide,
            // and a stuck loginwindow or Terminal's Secure Keyboard Entry would
            // fail every begin-a-session test for reasons unrelated to the code.
            secureInputActive: { secureInput },
            makeLiveSession: { context, _ in context.provider.flatMap(makeLiveSession) },
            screenTerms: screenTerms
        )
        lastCoordinator = coordinator
        return coordinator
    }

    private var lastCoordinator: DictationCoordinator?
    private var chosen = SettingsStore.TranscriptionProvider.gemini
    private var online = false

    /// Drain the deferred engine start (begin queues it one main-actor tick out
    /// so the pill can paint before the engine blocks — the latency fix).
    private func pump() async {
        for _ in 0..<8 { await Task.yield() }
    }

    /// Poll for an async side effect (a teardown that outlives the state change).
    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func settle() async {
        // Drain the finalize Task chain — poll for a terminal state rather than a
        // fixed yield count (which flaked under cold-start scheduling variance).
        for _ in 0..<200 {
            if lastCoordinator?.state.isTerminal ?? true { return }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    // MARK: Tests

    /// A handshake that fails only after a beat — a socket to a slow host.
    final class SlowFailingLive: LiveTranscribing, @unchecked Sendable {
        let delayNanos: UInt64
        init(delayNanos: UInt64) { self.delayNanos = delayNanos }
        func begin() async throws {
            try? await Task.sleep(nanoseconds: delayNanos)
            throw URLError(.cannotConnectToHost)
        }
        nonisolated func enqueue(_ pcm: Data) {}
        func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? { nil }
        func abort() async {}
        var partials: AsyncStream<String> { AsyncStream { $0.finish() } }
    }

    /// Session A's handshake failing after A ended must not switch live off
    /// for session B, whose own socket is fine — B's words would be uploaded
    /// all over again for nothing.
    func testLateLiveFailureOfAnEndedSessionLeavesTheNextOnesLiveAlone() async {
        let lateFailure = SlowFailingLive(delayNanos: 100_000_000)
        let working = LiveFallbackTests.ScriptedLive(outcome: TranscriptionResult(
            rawTranscript: "live words", cleanedTranscript: "Live words.", modelID: "live"
        ))
        var lives: [LiveTranscribing] = [lateFailure, working]
        let c = makeCoordinator(makeLiveSession: { _ in lives.isEmpty ? nil : lives.removeFirst() })

        c.handle(.begin) // A: engine up, handshake under way
        await pump()
        c.handle(.cancel) // a blip — A is gone before its handshake answers
        XCTAssertEqual(c.state, .cancelled)

        c.handle(.begin) // B latches the working socket
        await pump()
        try? await Task.sleep(nanoseconds: 250_000_000) // A's handshake fails now
        c.handle(.finalize)
        await settle()

        XCTAssertEqual(c.state, .done(.inserted))
        XCTAssertEqual(inserter.insertedText, "Live words.", "B's live result, not a batch re-upload")
    }

    /// Releasing the key mid-word must not clip the ending: capture carries
    /// past key-up while speech is still present, then stops once it's quiet.
    func testStillSpeakingAtKeyUpCarriesCapture() async throws {
        let c = makeCoordinator()
        try await startAndReport(0.6, to: c)
        c.handle(.finalize)
        try await eventually("the live microphone is carrying speech") {
            capture.trailingLevelSubscriptions > 0 || capture.stopCount > 0
        }
        XCTAssertEqual(capture.trailingLevelSubscriptions, 1)
        XCTAssertEqual(capture.stopCount, 0, "still talking — the mic stays open")
        capture.onLevel?(0.0) // they finish
        try await eventually("carried speech was finalized") { c.state.isTerminal }
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertEqual(c.state, .done(.inserted))
    }

    /// The common case pays nothing: a quiet release stops immediately.
    func testQuietReleaseStopsImmediately() async throws {
        let c = makeCoordinator()
        try await startAndReport(0.01, to: c)
        c.handle(.finalize)
        try await eventually("quiet capture closed") { !c.needsTerminationGrace }
        XCTAssertEqual(capture.trailingLevelSubscriptions, 0)
        XCTAssertEqual(capture.stopCount, 1, "already quiet — no carry-over latency")
        try await eventually("quiet release reached a terminal state") { c.state.isTerminal }
    }

    func testHappyPathInserts() async {
        let c = makeCoordinator()
        c.handle(.begin)
        await pump()
        XCTAssertEqual(c.state, .recording(locked: false))
        XCTAssertTrue(capture.started)

        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.inserted))
        XCTAssertEqual(inserter.insertedText, "clean")
        XCTAssertEqual(c.lastResult, "clean")
    }

    /// A model that stopped before the end of the audio still delivers what it
    /// heard, but the row and the user are told, and the recording outlives
    /// "never keep audio": it holds the only copy of the missing words.
    func testAPartialTranscriptIsDeliveredAndMarked() async throws {
        var transcription = FakeTranscription()
        transcription.result = .success(
            TranscriptionResult(rawTranscript: "raw", cleanedTranscript: "clean", modelID: "test", isPartial: true)
        )
        let c = makeCoordinator(transcription: transcription)
        var last: SessionMeta?
        c.onSessionUpdate = { meta, _ in last = meta }
        var told: [DictationCoordinator.MissingWords] = []
        c.onWordsMissing = { told.append($0) }
        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.inserted))
        XCTAssertEqual(inserter.insertedText, "clean")
        let meta = try XCTUnwrap(last)
        XCTAssertEqual(meta.status, .inserted)
        XCTAssertTrue(meta.isPartial)
        XCTAssertEqual(told, [.modelStoppedEarly])
        XCTAssertEqual(inserter.allowedSubmit, false, "half a message is not sent with Return")
    }

    /// Words on screen gathered while the user speaks ride with the request.
    func testScreenTermsRideWithTheTranscription() async {
        let seen = ContextBox()
        var transcription = FakeTranscription()
        transcription.seenContext = seen
        let c = makeCoordinator(transcription: transcription, screenTerms: { _ in ["WhisperJot"] })
        c.handle(.begin)
        await pump()
        try? await Task.sleep(nanoseconds: 50_000_000)
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.inserted))
        XCTAssertEqual(seen.value?.screenTerms, ["WhisperJot"])
    }

    /// A hung app's screen read must cost the hints, never the words.
    func testSlowScreenTermsNeverDelayTheWords() async {
        let seen = ContextBox()
        var transcription = FakeTranscription()
        transcription.seenContext = seen
        let c = makeCoordinator(transcription: transcription, screenTerms: { _ in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return ["TooLate"]
        })
        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.inserted))
        XCTAssertEqual(seen.value?.screenTerms, [])
    }

    func testLockInMarksHandsFree() async {
        let c = makeCoordinator()
        c.handle(.begin)
        c.handle(.lockIn) // arrives during warming — latched, applied on engineStarted
        await pump()
        XCTAssertEqual(c.state, .recording(locked: true))
    }

    func testZeroFramesOnRealHoldIsNoAudioFailure() async {
        let c = makeCoordinator()
        c.handle(.begin)
        capture.result = AudioCaptureResult(framesWritten: 0, durationSeconds: 0)
        fakeNow += 2.0 // a deliberate 2s hold with zero buffers = engine race (F21)
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .failed(.noAudio))
        XCTAssertNil(inserter.insertedText)
    }

    func testZeroFramesOnQuickBlipIsSilent() async {
        let c = makeCoordinator()
        c.handle(.begin)
        capture.result = AudioCaptureResult(framesWritten: 0, durationSeconds: 0)
        c.handle(.finalize) // released almost immediately — first buffer never landed
        await settle()
        XCTAssertEqual(c.state, .done(.silent), "an accidental blip is not a mic failure")
    }

    // Storage policy: what History doesn't show, we don't store.

    func testSilentSessionDiscardsArtifacts() async {
        let c = makeCoordinator()
        var discarded: UUID?
        c.onSessionDiscard = { discarded = $0 }
        c.handle(.begin)
        capture.result = AudioCaptureResult(framesWritten: 3_000, durationSeconds: 0.19)
        fakeNow += 2.0
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.silent))
        XCTAssertNotNil(discarded, "micro-clip artifacts must be discarded")
    }

    func testShortCancelDiscardsButLongCancelKeeps() async throws {
        let c = makeCoordinator()
        var discarded: UUID?
        c.onSessionDiscard = { discarded = $0 }
        // Short cancel → discard.
        c.handle(.begin)
        let short = try XCTUnwrap(c.activeSessionFolder)
        let shortID = try XCTUnwrap(SessionMeta.read(from: short)?.id)
        capture.result = AudioCaptureResult(framesWritten: 16_000, durationSeconds: 1.0)
        c.handle(.cancel)
        XCTAssertEqual(c.state, .cancelled)
        try await eventually("short cancel finished") { !c.needsTerminationGrace }
        XCTAssertEqual(discarded, shortID, "1s cancel leaves no trace")
        XCTAssertFalse(FileManager.default.fileExists(atPath: short.path))
        XCTAssertEqual(capture.stopCount, 1)
        // Long cancel → kept (recoverable from History).
        discarded = nil
        c.handle(.begin)
        let long = try XCTUnwrap(c.activeSessionFolder)
        capture.result = AudioCaptureResult(framesWritten: 16_000 * 60, durationSeconds: 60)
        c.handle(.cancel)
        XCTAssertEqual(c.state, .cancelled)
        try await eventually("long cancel finished") { !c.needsTerminationGrace }
        XCTAssertNil(discarded, "a 60s cancelled recording stays recoverable")
        XCTAssertEqual(capture.stopCount, 2)
        let saved = try XCTUnwrap(SessionMeta.read(from: long))
        XCTAssertEqual(saved.status, .cancelled)
        XCTAssertNil(saved.errorCode, "cancel_pending must have been replaced")
        XCTAssertEqual(saved.audioDurationSeconds, 60)
    }

    func testMicroClipNeverUploads() async {
        var t = FakeTranscription()
        t.result = .failure(.network("should never be called")) // upload would fail loudly
        let c = makeCoordinator(transcription: t)
        c.handle(.begin)
        capture.result = AudioCaptureResult(framesWritten: 3_000, durationSeconds: 0.19)
        fakeNow += 2.0
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.silent), "0.19s can't contain a word — classified locally")
    }

    func testEngineStartFailureNamesTheMissingMic() async {
        let c = makeCoordinator()
        capture.startError = AudioCaptureEngine.CaptureError.noInputDevice
        var discarded: UUID?
        c.onSessionDiscard = { discarded = $0 }
        c.handle(.begin)
        await pump()
        // Honest taxonomy: no input device ≠ "mic didn't start"; and zero frames
        // means nothing storable — no dead-end Failed row (production pass 2).
        XCTAssertEqual(c.state, .failed(.noMicrophone))
        XCTAssertNotNil(discarded)
    }

    // F22: disk failures are the disk's fault, and the user must hear about them.

    func testSessionFolderFailureIsStorageNotMic() {
        // A regular FILE where the app-support root should be: every folder
        // create under it fails, exactly as a full or read-only volume would.
        try! FileManager.default.createDirectory(
            at: sandbox.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: sandbox.path, contents: Data())
        let c = makeCoordinator()
        XCTAssertFalse(c.handle(.begin))
        XCTAssertEqual(c.state, .failed(.storage), "\"Mic didn't start\" is the wrong advice for a disk problem")
        XCTAssertNil(c.activeSessionFolder)
        XCTAssertFalse(capture.started, "no mic without somewhere to put the audio")
    }

    func testMidRecordingWriteFailureTellsTheUserAndKeepsWhatWasCaptured() async {
        let c = makeCoordinator()
        var updates: [SessionMeta] = []
        c.onSessionUpdate = { meta, _ in updates.append(meta) }
        c.handle(.begin)
        await pump()
        capture.onWriteFailure?()
        await pump()
        XCTAssertEqual(c.coachingHint, "Disk problem — dictating what was captured")
        await settle()
        XCTAssertEqual(c.state, .done(.inserted), "what made it to disk is still transcribed")
        XCTAssertEqual(updates.last?.errorCode, "disk_write")
    }

    // Cmd-Q mid-recording: the engine stop and meta write are async, so a quit
    // that does not wait for them leaves meta at .recording and the CAF unclosed.

    func testTerminationMidRecordingPersistsTheRecordingWithoutUploading() async {
        let c = makeCoordinator()
        capture.result = AudioCaptureResult(framesWritten: 16_000 * 5, durationSeconds: 5)
        capture.stopDelayNanos = 50_000_000 // a real HAL drain
        c.handle(.begin)
        await pump()
        let folder = try! XCTUnwrap(c.activeSessionFolder)
        XCTAssertTrue(c.needsTerminationGrace)

        await c.prepareForTermination()

        XCTAssertEqual(capture.stopCount, 1, "the CAF writer is closed before we let the app die")
        let meta = SessionMeta.read(from: folder)
        XCTAssertEqual(meta?.status, .recorded, "RecoveryScanner picks .recorded up at next launch")
        XCTAssertEqual(meta?.audioDurationSeconds, 5)
        XCTAssertNil(inserter.insertedText, "never type into whatever is frontmost while quitting")
        XCTAssertFalse(c.needsTerminationGrace)
    }

    func testTerminationWaitsForAPendingCancelTeardown() async {
        let c = makeCoordinator()
        capture.result = AudioCaptureResult(framesWritten: 16_000 * 60, durationSeconds: 60)
        capture.stopDelayNanos = 50_000_000
        c.handle(.begin)
        await pump()
        let folder = try! XCTUnwrap(c.activeSessionFolder)
        c.handle(.cancel)
        XCTAssertTrue(c.needsTerminationGrace, "the long cancel has not been written yet")

        await c.prepareForTermination()
        XCTAssertEqual(SessionMeta.read(from: folder)?.status, .cancelled)
    }

    func testIdleTerminationNeedsNoGrace() async {
        let c = makeCoordinator()
        XCTAssertFalse(c.needsTerminationGrace)
        await c.prepareForTermination()
        XCTAssertEqual(c.state, .idle)
    }

    func testTranscriptionAuthFailure() async {
        var t = FakeTranscription()
        t.result = .failure(.auth)
        let c = makeCoordinator(transcription: t)
        c.handle(.begin)
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .failed(.auth))
    }

    // Production pass 2 P0: Esc during transcription must honor the keep rule
    // using the PERSISTED duration — capture is gone by then, and reading 0
    // destroyed recordings of any length.

    func testEscDuringTranscribingKeepsLongRecording() async throws {
        let t = PendingReplies()
        let c = makeCoordinator(transcription: t)
        capture.result = AudioCaptureResult(framesWritten: 16_000 * 60, durationSeconds: 60)
        var discarded: UUID?
        c.onSessionDiscard = { discarded = $0 }
        var lastMeta: SessionMeta?
        c.onSessionUpdate = { meta, _ in lastMeta = meta }

        c.handle(.begin)
        c.handle(.finalize)
        try await checkInFlight(c, t)
        inserter.during = { XCTFail("cancelled words reached the cursor") }
        c.handle(.cancel)

        XCTAssertEqual(c.state, .cancelled)
        XCTAssertNil(discarded, "a 60s recording must survive an in-flight Esc")
        XCTAssertEqual(lastMeta?.status, .cancelled)
        XCTAssertEqual(lastMeta?.audioDurationSeconds, 60)
        XCTAssertNil(lastMeta?.errorCode)
        try await answer(t)
        XCTAssertEqual(c.state, .cancelled)
        XCTAssertNil(inserter.insertedText)
    }

    func testEscDuringTranscribingStillDiscardsShortRecording() async throws {
        let t = PendingReplies()
        let c = makeCoordinator(transcription: t)
        capture.result = AudioCaptureResult(framesWritten: 16_000 * 3, durationSeconds: 3)
        var discarded: UUID?
        c.onSessionDiscard = { discarded = $0 }

        c.handle(.begin)
        let folder = try XCTUnwrap(c.activeSessionFolder)
        let id = try XCTUnwrap(SessionMeta.read(from: folder)?.id)
        c.handle(.finalize)
        try await checkInFlight(c, t)
        inserter.during = { XCTFail("discarded words reached the cursor") }
        c.handle(.cancel)

        XCTAssertEqual(c.state, .cancelled)
        XCTAssertEqual(discarded, id, "a 3s deliberate cancel still discards")
        try await answer(t)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertNil(inserter.insertedText)
    }

    // Esc during FINALIZING: the engine is still draining, so neither the live
    // capture nor a persisted duration exists yet — the cancel must wait for the
    // real result instead of reading 0 and deleting a recording of any length.

    func testEscDuringFinalizingKeepsLongRecording() async {
        let c = makeCoordinator()
        capture.result = AudioCaptureResult(framesWritten: 16_000 * 60, durationSeconds: 60)
        capture.stopDelayNanos = 100_000_000 // still draining when Esc lands
        var discarded: UUID?
        c.onSessionDiscard = { discarded = $0 }
        var lastMeta: SessionMeta?
        c.onSessionUpdate = { meta, _ in lastMeta = meta }

        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        XCTAssertEqual(c.state, .finalizing)
        c.handle(.cancel)
        XCTAssertEqual(c.state, .cancelled)

        await waitUntil { lastMeta?.status == .cancelled || discarded != nil }
        XCTAssertNil(discarded, "a 60s recording must survive an Esc while finalizing")
        XCTAssertEqual(lastMeta?.status, .cancelled)
        XCTAssertEqual(lastMeta?.audioDurationSeconds, 60)
        XCTAssertNil(inserter.insertedText, "a cancelled session never reaches the cursor")
        XCTAssertEqual(c.state, .cancelled, "the late finalize must not resurrect the session")
    }

    func testEscDuringFinalizingStillDiscardsShortRecording() async {
        let c = makeCoordinator()
        capture.result = AudioCaptureResult(framesWritten: 16_000 * 3, durationSeconds: 3)
        capture.stopDelayNanos = 100_000_000
        var discarded: UUID?
        c.onSessionDiscard = { discarded = $0 }

        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        c.handle(.cancel)

        await waitUntil { discarded != nil }
        XCTAssertNotNil(discarded, "a 3s deliberate cancel still discards")
        XCTAssertNil(inserter.insertedText)
    }

    // A slow engine stop outlives the cancel, and .cancelled is terminal — so the
    // next key press can start session B inside that window. A's teardown must
    // only ever touch A's folder.

    func testLateCancelTeardownDoesNotTouchTheNextSession() async {
        let c = makeCoordinator()
        capture.stopDelayNanos = 150_000_000
        var discarded: [UUID] = []
        c.onSessionDiscard = { discarded.append($0) }

        c.handle(.begin)
        await pump()
        let first = try! XCTUnwrap(c.activeSessionFolder)
        c.handle(.cancel) // short — A will be discarded, once its slow stop returns

        capture = FakeCapture() // the next press gets a fresh engine
        XCTAssertTrue(c.handle(.begin))
        await pump()
        XCTAssertEqual(c.state, .recording(locked: false))
        let second = try! XCTUnwrap(c.activeSessionFolder)
        XCTAssertNotEqual(first, second)

        await waitUntil { !discarded.isEmpty }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(discarded.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "A's short cancel is discarded")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path), "B must keep its folder")
        XCTAssertEqual(c.activeSessionFolder, second, "A's teardown must not clear B")

        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.inserted), "B still dictates normally")
    }

    func testLateFinalizeAfterCancelDoesNotHijackTheNextSession() async {
        var t = FakeTranscription()
        t.result = .success(TranscriptionResult(rawTranscript: "A", cleanedTranscript: "A", modelID: "test"))
        let c = makeCoordinator(transcription: t)
        capture.result = AudioCaptureResult(framesWritten: 16_000 * 60, durationSeconds: 60)
        capture.stopDelayNanos = 150_000_000

        c.handle(.begin)
        await pump()
        c.handle(.finalize) // A's stop is in flight…
        c.handle(.cancel)   // …and Esc lands during it

        capture = FakeCapture()
        XCTAssertTrue(c.handle(.begin))
        await pump()
        let second = try! XCTUnwrap(c.activeSessionFolder)

        try? await Task.sleep(nanoseconds: 300_000_000) // A's stop has long returned
        XCTAssertEqual(c.state, .recording(locked: false), "A's late finalize must not move B")
        XCTAssertNil(inserter.insertedText, "A's audio must never be typed while B is recording")
        XCTAssertEqual(SessionMeta.read(from: second)?.status, .recording, "A's result must not be written into B")
        XCTAssertNil(SessionMeta.read(from: second)?.audioDurationSeconds)
    }

    /// Released mid-word, so the trailing capture took over A's level callback.
    /// `stop()` never clears it: after an Esc and a fresh press, A's draining
    /// engine kept metering into B's room estimate, and B's meta.json recorded
    /// A's loud tail as its own speech peak.
    func testTrailingCaptureLevelsDoNotReachTheNextSession() async {
        let c = makeCoordinator()
        var recorded: SessionMeta?
        c.onSessionUpdate = { meta, _ in if meta.status == .recorded { recorded = meta } }
        capture.stopDelayNanos = 150_000_000

        c.handle(.begin)
        await pump()
        capture.onLevel?(0.6) // still talking at key-up
        await pump()
        c.handle(.finalize)
        await pump()
        let first = capture!
        c.handle(.cancel)

        capture = FakeCapture()
        XCTAssertTrue(c.handle(.begin))
        await pump()
        let roomAndSpeech: [Float] = Array(repeating: 0.005, count: 12) + [0.03, 0.005]
        for level in roomAndSpeech { capture.onLevel?(level) }
        for _ in 0..<5 { first.onLevel?(0.9) } // A's tail, still draining
        await pump()
        c.handle(.finalize)
        await settle()

        var expected = NoiseFloorEstimator()
        for level in roomAndSpeech { expected.ingest(level: level) }
        XCTAssertEqual(recorded?.speechPeakDBFS, expected.peakDB, "B's peak is B's own speech, not A's tail")
    }

    // Production pass 2 P0: a second finalize while in flight must be a pure
    // no-op — it used to stop capture again and clobber meta to failed/no_audio.

    func testSecondFinalizeWhileInFlightIsIgnored() async throws {
        let t = PendingReplies()
        let c = makeCoordinator(transcription: t)
        var statuses: [SessionMeta.Status] = []
        c.onSessionUpdate = { meta, _ in statuses.append(meta.status) }

        c.handle(.begin)
        c.handle(.finalize)
        try await checkInFlight(c, t)
        c.handle(.finalize) // pill Stop double-click / second jot://stop
        XCTAssertEqual(c.state, .transcribing)
        XCTAssertEqual(capture.stopCount, 1, "second finalize must not stop capture again")

        try await checkDelivery(c, t)
        XCTAssertFalse(statuses.contains(.failed), "no false Failed row from the double stop")
    }

    // Production pass 2 P0: a rolled fn+letter chord during a hands-free session
    // must STOP it (the fn press is a stop gesture), never silently destroy it.

    func testAccidentalChordFinalizesHandsFreeSession() async {
        let c = makeCoordinator()
        c.handle(.begin)
        c.handle(.lockIn)
        await pump()
        XCTAssertEqual(c.state, .recording(locked: true))
        c.handle(.abortAccidental)
        await settle()
        XCTAssertEqual(c.state, .done(.inserted), "chord acts as stop — words land")
    }

    func testAccidentalChordStillCancelsOwnYoungSession() async {
        let c = makeCoordinator()
        c.handle(.begin)
        await pump()
        XCTAssertEqual(c.state, .recording(locked: false))
        c.handle(.abortAccidental)
        XCTAssertEqual(c.state, .cancelled)
    }

    func testAccidentalChordIgnoredWhileInFlight() async throws {
        let t = PendingReplies()
        let c = makeCoordinator(transcription: t)
        c.handle(.begin)
        c.handle(.finalize)
        c.handle(.abortAccidental)
        try await checkInFlight(c, t)
        c.handle(.abortAccidental)
        XCTAssertEqual(c.state, .transcribing, "transcript is sacred")
        try await checkDelivery(c, t)
    }

    func testCancelStopsCapture() async throws {
        let c = makeCoordinator()
        c.handle(.begin)
        c.handle(.cancel)
        XCTAssertEqual(c.state, .cancelled, "feedback is immediate, teardown is not")
        try await eventually("the cancelled capture closed") { !c.needsTerminationGrace }
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertNil(inserter.insertedText)
    }

    func testShortTapHintSetsCoaching() {
        let c = makeCoordinator()
        c.handle(.begin)
        c.handle(.shortTapHint)
        XCTAssertEqual(c.state, .cancelled)
        XCTAssertEqual(c.coachingHint, "Hold to talk · tap Space while holding for hands-free")
    }

    // Pressing the key while the last one is still in flight used to do nothing
    // at all: no earcon, no notice, no History row. The user spoke a whole
    // sentence into a dictation that was never recording.

    func testAKeyPressWhileTheLastOneIsStillWorkingSaysSo() async throws {
        let t = PendingReplies()
        let c = makeCoordinator(transcription: t)
        c.handle(.begin)
        c.handle(.finalize)
        try await checkInFlight(c, t)

        c.handle(.begin)

        XCTAssertEqual(c.state, .transcribing, "the session in flight is untouched")
        XCTAssertEqual(c.coachingHint, "Still transcribing the last one — one moment")
        try await checkDelivery(c, t)
    }

    // The other half of the same rule: once the last one has ENDED, the next key
    // press is a new dictation, straight from the terminal state.

    func testAKeyPressAfterAFinishedDictationStartsTheNextOne() async {
        let c = makeCoordinator()
        c.handle(.begin)
        c.handle(.finalize)
        await settle()
        XCTAssertTrue(c.state.isTerminal)

        c.handle(.begin)

        XCTAssertEqual(c.state, .warming)
        XCTAssertNil(c.coachingHint)
        await settle()
    }

    // Audit #1: a quick tap must never destroy an in-flight session.

    func testTapDuringTranscriptionDoesNotCancelIt() async throws {
        let t = PendingReplies()
        let c = makeCoordinator(transcription: t)
        c.handle(.begin)
        c.handle(.finalize)
        for state in [DictationState.finalizing, .transcribing] {
            if state == .transcribing { try await checkInFlight(c, t) }
            c.handle(.begin)
            c.handle(.shortTapHint)
            XCTAssertEqual(c.state, state)
        }
        try await checkDelivery(c, t)
    }

    func testTapStopsUIStartedHandsFree() async {
        let c = makeCoordinator()
        c.handle(.begin)
        c.handle(.lockIn) // UI-started hands-free (dot/menu)
        await pump()      // engine comes up, latched lock applies
        c.handle(.shortTapHint) // natural quick tap = stop
        await settle()
        XCTAssertEqual(c.state, .done(.inserted), "a tap finalizes hands-free instead of cancelling it")
    }

    func testCancelDuringInsertingRejectedCleanly() async {
        let c = makeCoordinator()
        c.handle(.begin)
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.inserted))
        // A stray cancel after completion must not corrupt anything (audit #10).
        c.handle(.cancel)
        XCTAssertEqual(c.state, .done(.inserted))
    }

    // Audit #3: permanent API failures are terminal, not retryable-forever.

    func testBadRequestSurfacesAsItsOwnFailure() async {
        var t = FakeTranscription()
        t.result = .failure(.badRequest("malformed request"))
        let c = makeCoordinator(transcription: t)
        c.handle(.begin)
        c.handle(.finalize)
        await settle()
        // Surfaced as its own failure now — not buried under .validation.
        XCTAssertEqual(c.state, .failed(.badRequest))
    }

    // Silence is judged by audio energy, not duration (F9a vs F9b — dogfood bug).

    func testQuietLongHoldIsNoSpeechNotFailed() async {
        var t = FakeTranscription()
        t.result = .failure(.emptyTranscript)
        let c = makeCoordinator(transcription: t)
        c.handle(.begin)
        capture.result = AudioCaptureResult(framesWritten: 48_000, durationSeconds: 3.0, peakLevel: 0.01)
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.silent), "a quiet 3s hold is 'no speech', never Failed")
    }

    func testLoudShortUtteranceWithEmptyTranscriptIsAFailure() async {
        // Audit #13: a loud 1s "Hi!" that comes back empty is a dropped transcript.
        var t = FakeTranscription()
        t.result = .failure(.emptyTranscript)
        let c = makeCoordinator(transcription: t)
        c.handle(.begin)
        capture.result = AudioCaptureResult(framesWritten: 16_000, durationSeconds: 1.0, peakLevel: 0.6)
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .failed(.validation), "speech energy + no transcript = retryable failure")
    }

    func testEmptyTranscriptWithSpeechEnergyIsARealFailure() async {
        var t = FakeTranscription()
        t.result = .failure(.emptyTranscript)
        let c = makeCoordinator(transcription: t)
        c.handle(.begin)
        capture.result = AudioCaptureResult(framesWritten: 48_000, durationSeconds: 3.0, peakLevel: 0.5)
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .failed(.validation), "speech energy + no transcript = retryable failure")
    }

    func testClipboardFallbackOutcome() async {
        let c = makeCoordinator()
        c.handle(.begin)
        inserter.outcome = .fellBackToClipboard
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.copiedToClipboard))
    }

    func testBeginWhileActiveIsIgnored() {
        let c = makeCoordinator()
        c.handle(.begin)
        let stateBefore = c.state
        c.handle(.begin)
        XCTAssertEqual(c.state, stateBefore)
    }

    func testNewSessionAfterCompletion() async {
        let c = makeCoordinator()
        c.handle(.begin)
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.inserted))
        // FakeCapture is reused by the factory; reset its state via a new begin.
        c.handle(.begin)
        await pump()
        XCTAssertEqual(c.state, .recording(locked: false))
    }
}


// MARK: - Noise-aware energy gates

@MainActor
extension DictationCoordinatorTests {

    /// Feed the level stream a room, plus enough separation for the session to
    /// have earned a relative judgement.
    private func hearRoom(_ level: Float, samples: Int = 12, speech: Float? = nil) async {
        for _ in 0..<samples { capture.onLevel?(level) }
        if let speech { capture.onLevel?(speech) }
        await pump()
        capture.onLevel?(level) // the room is what's playing at the moment of release
        await pump()
    }

    /// The guarantee that makes the experiment safe to ship: with the flag off,
    /// a loud room behaves exactly as it does in the shipped build — the trailing
    /// loop reads room tone as speech and keeps the mic open.
    func testFlagOffBehavesExactlyAsToday() async {
        let c = makeCoordinator(noiseHandling: false)
        c.handle(.begin)
        await pump()
        await hearRoom(0.15, speech: 0.9)
        c.handle(.finalize)
        await pump()
        XCTAssertEqual(capture.stopCount, 0, "today, room tone alone holds the mic open past key-up")
        capture.onLevel?(0.0)
        await settle()
        XCTAssertEqual(capture.stopCount, 1)
    }

    /// The fix: the same room, the same levels, but judged against the room
    /// rather than a constant — so releasing the key in a café stops the mic
    /// instead of burning the full 1.5s cap on babble.
    func testNoisyRoomTrailingCaptureStopsEarly() async {
        let c = makeCoordinator(noiseHandling: true)
        c.handle(.begin)
        await pump()
        await hearRoom(0.15, speech: 0.9)
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(capture.stopCount, 1, "room tone is not speech once we know what the room sounds like")
    }

    /// The last level before a mic died still reads as speech. Waiting on it
    /// held a finished dictation for the whole cap.
    func testADeadMicrophoneIsNotWaitedFor() async throws {
        let c = makeCoordinator()
        try await startAndReport(0.9, to: c)
        capture.onEngineDied?("Mic kept reconnecting")
        try await eventually("the dead microphone closed") { !c.needsTerminationGrace }
        XCTAssertEqual(capture.trailingLevelSubscriptions, 0)
        XCTAssertEqual(capture.stopCount, 1, "nothing more is coming from a dead mic")
        try await eventually("microphone failure reached a terminal state") { c.state.isTerminal }
    }

    /// Same, for a mic that says nothing about having stopped.
    func testAMicrophoneThatStopsReportingIsQuietNotStillTalking() async throws {
        let c = makeCoordinator()
        c.handle(.begin)
        await pump()
        capture.onLevel?(0.9)
        await pump()
        c.handle(.finalize)
        try await Task.sleep(for: .seconds(DictationCoordinator.levelGoesStaleAfter + DictationCoordinator.trailingQuietToStop + 0.3))
        XCTAssertEqual(capture.stopCount, 1)
        await settle()
    }

    /// The trust gate. A session that never showed speech clearly above the room
    /// has not earned a relative judgement, so we keep today's behaviour and pay
    /// the cap rather than risk clipping a word.
    func testNoisyRoomWithoutSeparationStillRunsToCap() async {
        let c = makeCoordinator(noiseHandling: true)
        c.handle(.begin)
        await pump()
        await hearRoom(0.15) // no loud speech: separation never reached 12dB
        c.handle(.finalize)
        await pump()
        XCTAssertEqual(capture.stopCount, 0, "without proven separation the energy signal is not trusted")
        capture.onLevel?(0.0)
        await settle()
        XCTAssertEqual(capture.stopCount, 1)
    }

    /// Strictly safer, and unflagged: a quiet absolute peak that nonetheless rose
    /// far above a very quiet room is someone speaking softly, not a dead mic.
    /// This clause may only ever PREVENT a discard.
    func testQuietSpeechAboveAQuietRoomIsNotDiscarded() async {
        let c = makeCoordinator(noiseHandling: false)
        var discarded: [UUID] = []
        c.onSessionDiscard = { discarded.append($0) }
        capture.result = AudioCaptureResult(
            framesWritten: 16_000, durationSeconds: 1.0, peakLevel: 0.03
        )
        c.handle(.begin)
        await pump()
        for _ in 0..<12 { capture.onLevel?(0.005) }
        capture.onLevel?(0.03)
        await pump()
        capture.onLevel?(0.005)
        await pump()
        c.handle(.finalize)
        await settle()
        XCTAssertTrue(discarded.isEmpty, "24dB above the room is speech, whatever the absolute peak says")
        XCTAssertEqual(c.state, .done(.inserted))
    }

    /// The other half of that promise. The clip was uploaded BECAUSE it rose above
    /// the room; when the model then hears nothing, the quiet absolute peak alone
    /// must not turn around and discard it as silence (F9a — never silently
    /// discard when speech was present). Kept as a retryable failure.
    func testSoftSpeechAboveAQuietRoomWithEmptyTranscriptIsKept() async {
        var t = FakeTranscription()
        t.result = .failure(.emptyTranscript)
        let c = makeCoordinator(transcription: t, noiseHandling: false)
        var discarded: [UUID] = []
        var updates: [SessionMeta] = []
        c.onSessionDiscard = { discarded.append($0) }
        c.onSessionUpdate = { meta, _ in updates.append(meta) }
        capture.result = AudioCaptureResult(
            framesWritten: 16_000, durationSeconds: 1.0, peakLevel: 0.03
        )
        c.handle(.begin)
        await pump()
        for _ in 0..<12 { capture.onLevel?(0.005) }
        capture.onLevel?(0.03)
        await pump()
        capture.onLevel?(0.005)
        await pump()
        c.handle(.finalize)
        await settle()
        XCTAssertTrue(discarded.isEmpty, "uploaded as speech ⇒ an empty answer is a failure, not silence")
        XCTAssertEqual(c.state, .failed(.validation))
        XCTAssertEqual(updates.last?.status, .failed)
    }

    /// Same consistency for unmeasured loudness: it was uploaded because we could
    /// not tell, and an empty answer does not make the placeholder peak evidence.
    func testUnmeasuredPeakWithEmptyTranscriptIsKept() async {
        var t = FakeTranscription()
        t.result = .failure(.emptyTranscript)
        let c = makeCoordinator(transcription: t, noiseHandling: false)
        var discarded: [UUID] = []
        c.onSessionDiscard = { discarded.append($0) }
        capture.result = AudioCaptureResult(
            framesWritten: 16_000, durationSeconds: 1.0,
            peakLevel: 0, peakIsTrustworthy: false
        )
        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        await settle()
        XCTAssertTrue(discarded.isEmpty, "unknown loudness must never be read as silence")
        XCTAssertEqual(c.state, .failed(.validation))
    }

    /// Nothing measured the loudness at all ⇒ upload. A wasted round-trip costs a
    /// fraction of a cent; a discarded session costs the words.
    func testUnmeasuredPeakIsTreatedAsSpeech() async {
        let c = makeCoordinator(noiseHandling: false)
        var discarded: [UUID] = []
        c.onSessionDiscard = { discarded.append($0) }
        capture.result = AudioCaptureResult(
            framesWritten: 16_000, durationSeconds: 1.0,
            peakLevel: 0, peakIsTrustworthy: false
        )
        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        await settle()
        XCTAssertTrue(discarded.isEmpty, "unknown loudness must never be read as silence")
        XCTAssertEqual(c.state, .done(.inserted))
    }

    /// An empty transcript in a loud room is not a failure — and the recording is
    /// KEPT, because a high absolute peak means the judgement could be wrong and
    /// Retry has to still exist when it is.
    func testEmptyTranscriptInLoudRoomIsSilentButKeepsTheRecording() async {
        var transcription = FakeTranscription()
        transcription.result = .failure(.emptyTranscript)
        let c = makeCoordinator(transcription: transcription, noiseHandling: true)
        var discarded: [UUID] = []
        var updates: [SessionMeta] = []
        c.onSessionDiscard = { discarded.append($0) }
        c.onSessionUpdate = { meta, _ in updates.append(meta) }
        capture.result = AudioCaptureResult(
            framesWritten: 16_000, durationSeconds: 1.0, peakLevel: 0.5
        )
        c.handle(.begin)
        await pump()
        for _ in 0..<12 { capture.onLevel?(0.4) }
        capture.onLevel?(0.5)
        await pump()
        capture.onLevel?(0.0) // quiet release so no trailing capture
        await pump()
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.state, .done(.silent), "the model is right: there was no speech above that room")
        XCTAssertEqual(c.lastSilenceReason, .tooNoisy)
        XCTAssertTrue(discarded.isEmpty, "keep the audio — Retry must remain possible")

        // Asserting the discard did NOT happen is only half the promise. The pill
        // says "saved to History", so the row must actually be REACHABLE: .silent
        // is excluded by HistoryStore's visible filter AND is purge-eligible in
        // RetentionPolicy, so writing it would delete the audio behind a message
        // claiming we kept it.
        let meta = try! XCTUnwrap(updates.last, "a row must be written at all")
        XCTAssertEqual(meta.status, .failed, ".silent rows are invisible in History and get purged")
        XCTAssertEqual(meta.errorCode, "tooNoisy")
    }

    /// With the flag off, that same empty transcript stays a real failure — the
    /// experiment is the only thing that changes the classification.
    func testEmptyTranscriptInLoudRoomStillFailsWithFlagOff() async {
        var transcription = FakeTranscription()
        transcription.result = .failure(.emptyTranscript)
        let c = makeCoordinator(transcription: transcription, noiseHandling: false)
        capture.result = AudioCaptureResult(
            framesWritten: 16_000, durationSeconds: 1.0, peakLevel: 0.5
        )
        c.handle(.begin)
        await pump()
        for _ in 0..<12 { capture.onLevel?(0.4) }
        capture.onLevel?(0.0)
        await pump()
        c.handle(.finalize)
        await settle()
        XCTAssertNotEqual(c.state, .done(.silent))
    }

    /// Screen terms arriving after finalize starts (while live is finishing)
    /// must still be forwarded to the batch fallback rather than lost on a
    /// stale value copy of `session`.
    func testLateScreenTermsReachBatchFallbackAfterLiveFinish() async {
        final class SlowFallbackLive: LiveTranscribing, @unchecked Sendable {
            private let lock = NSLock()
            private var _receivedTerms: [String] = []
            var receivedTerms: [String] { lock.withLock { _receivedTerms } }
            let fetchTerms: @Sendable () async -> [String]
            init(fetchTerms: @escaping @Sendable () async -> [String]) { self.fetchTerms = fetchTerms }
            func begin() async throws {
                let terms = await fetchTerms()
                lock.withLock { _receivedTerms = terms }
            }
            nonisolated func enqueue(_ pcm: Data) {}
            func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
                try? await Task.sleep(nanoseconds: 120_000_000)
                return nil // force batch fallback
            }
            func abort() async {}
            var partials: AsyncStream<String> { AsyncStream { $0.finish() } }
        }

        capture = FakeCapture()
        inserter = FakeInserter()
        let seenContext = ContextBox()
        var transcription = FakeTranscription()
        transcription.seenContext = seenContext
        var liveBox: SlowFallbackLive?
        let c = DictationCoordinator(
            audioFactory: { [unowned self] in self.capture },
            transcription: transcription,
            insertion: inserter,
            noiseHandlingEnabled: { false },
            secureInputActive: { false },
            makeLiveSession: { _, getter in
                let live = SlowFallbackLive(fetchTerms: getter)
                liveBox = live
                return live
            },
            screenTerms: { _ in
                try? await Task.sleep(nanoseconds: 80_000_000)
                return ["WhisperJot", "EditLearner"]
            }
        )
        lastCoordinator = c
        capture.result = AudioCaptureResult(framesWritten: 16_000, durationSeconds: 1.0, peakLevel: 0.5)
        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        try? await Task.sleep(nanoseconds: 350_000_000)
        await settle()

        XCTAssertEqual(c.state, .done(.inserted))
        XCTAssertEqual(liveBox?.receivedTerms, ["WhisperJot", "EditLearner"])
        XCTAssertEqual(seenContext.value?.screenTerms, ["WhisperJot", "EditLearner"])
    }

    /// A clean live result over non-speech noise is discarded by the speech
    /// gate instead of hallucinating text to the cursor.
    func testLiveResultIsDiscardedWhenSpeechGateSaysNoSpeech() async {
        capture = FakeCapture()
        inserter = FakeInserter()
        let live = LiveFallbackTests.ScriptedLive(
            outcome: TranscriptionResult(rawTranscript: "Thank you.", cleanedTranscript: "Thank you.", modelID: "live")
        )
        let c = DictationCoordinator(
            audioFactory: { [unowned self] in self.capture },
            transcription: FakeTranscription(),
            insertion: inserter,
            noiseHandlingEnabled: { false },
            secureInputActive: { false },
            makeLiveSession: { _, _ in live },
            shouldDiscardAsNoSpeech: { _ in true }
        )
        lastCoordinator = c
        capture.result = AudioCaptureResult(framesWritten: 16_000, durationSeconds: 1.0, peakLevel: 0.5)
        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        await settle()

        XCTAssertEqual(c.state, .done(.silent))
        XCTAssertNil(inserter.insertedText)
    }

    func testSmartClearKeepsRecordingWithoutInsertingOrReuploading() async {
        capture = FakeCapture()
        inserter = FakeInserter()
        let batch = ContextBox()
        let live = LiveFallbackTests.ScriptedLive(
            outcome: TranscriptionResult(rawTranscript: "", cleanedTranscript: "", modelID: "live")
        )
        let c = DictationCoordinator(
            audioFactory: { [unowned self] in self.capture },
            transcription: FakeTranscription(seenContext: batch),
            insertion: inserter,
            noiseHandlingEnabled: { false },
            secureInputActive: { false },
            makeLiveSession: { _, _ in live }
        )
        var last: SessionMeta?
        c.onSessionUpdate = { meta, _ in last = meta }
        lastCoordinator = c
        capture.result = AudioCaptureResult(framesWritten: 16_000, durationSeconds: 1.0, peakLevel: 0.5)
        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(last?.status, .failed)
        XCTAssertEqual(last?.errorCode, "voiceEditCleared")
        XCTAssertNil(batch.value)
        XCTAssertNil(inserter.insertedText)
    }

    func testLiveInsertsTheDictionaryCorrectedResultWithoutRewriting() async {
        capture = FakeCapture()
        inserter = FakeInserter()
        let live = LiveFallbackTests.ScriptedLive(
            outcome: TranscriptionResult(rawTranscript: "hey check this out", cleanedTranscript: "Hey, check this out!", modelID: "live")
        )
        let c = DictationCoordinator(
            audioFactory: { [unowned self] in self.capture },
            transcription: FakeTranscription(),
            insertion: inserter,
            noiseHandlingEnabled: { false },
            secureInputActive: { false },
            makeLiveSession: { _, _ in live }
        )
        lastCoordinator = c
        capture.result = AudioCaptureResult(framesWritten: 16_000, durationSeconds: 1.0, peakLevel: 0.5)
        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        await settle()

        XCTAssertEqual(c.state, .done(.inserted))
        XCTAssertEqual(inserter.insertedText, "Hey, check this out!")
    }
}

extension DictationCoordinatorTests {
    func testSessionReplayRekey() async {
        let engine = EventTapEngine()
        let (events, sink) = AsyncStream<HotkeyIntent>.makeStream()
        engine.onIntent = { [weak engine] event in
            if event.intent == .begin { engine?.setKey(.rightOption) }
            sink.yield(event.intent)
        }
        _ = engine.flagsChanged(keyCode: 63, flags: .maskSecondaryFn, at: ProcessInfo.processInfo.systemUptime)
        sink.finish()
        var delivered: [HotkeyIntent] = []
        for await intent in events { delivered.append(intent) }
        XCTAssertEqual(delivered, [.begin, .shortTapHint])
    }

    func testSessionReplayRelock() async {
        for double in [false, true] {
            let c = makeCoordinator()
            var r = HotkeyRouter()
            r.doubleTapLockEnabled = double
            XCTAssertTrue(c.handle(.begin))
            c.handle(.lockIn)
            await pump()
            let down = r.flagsChanged(keyCode: 63, flags: .maskSecondaryFn, at: 0).effects
            XCTAssertTrue(c.handle(down.intents[0], press: down.press))
            XCTAssertFalse(HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: c.state))
            if double {
                XCTAssertNotNil(r.flagsChanged(keyCode: 63, flags: [], at: 0.09).effects.armTimer)
                c.handle(r.flagsChanged(keyCode: 63, flags: .maskSecondaryFn, at: 0.21).effects.intents[0], press: r.processor.press)
            } else {
                c.handle(r.keyDown(keyCode: 49, flags: .maskSecondaryFn, isAutorepeat: false, at: 1).effects.intents[0], press: r.processor.press)
            }
            XCTAssertTrue(r.flagsChanged(keyCode: 63, flags: [], at: 2).effects.intents.isEmpty)
            XCTAssertEqual(c.state, .finalizing)
            c.handle(.cancel)
            await c.prepareForTermination()
        }
    }

    func testSessionReplayLateNotice() async {
        let c = makeCoordinator()
        let engine = EventTapEngine()
        c.onHotkeyState = { engine.updateSession(cancelPress: $0, endedPress: $1) }
        let down = engine.flagsChanged(keyCode: 63, flags: .maskSecondaryFn, at: 0).effects
        c.handle(down.intents[0], press: down.press)
        await pump()
        let lock = engine.keyDown(keyCode: 49, flags: .maskSecondaryFn, isAutorepeat: false, at: 1).effects
        c.handle(lock.intents[0], press: lock.press)
        _ = engine.flagsChanged(keyCode: 63, flags: [], at: 2)
        XCTAssertEqual(c.state, .recording(locked: true))
        c.handle(.cancel)
        XCTAssertTrue(c.state.isTerminal)
        XCTAssertFalse(engine.keyDown(keyCode: 53, flags: [], isAutorepeat: false, at: 3).consume)
        XCTAssertEqual(engine.flagsChanged(keyCode: 63, flags: .maskSecondaryFn, at: 3).effects.intents, [.begin])
        await c.prepareForTermination()
    }

    func testSessionReplayAlreadyClassifiedStopExplainsWhyNoRecordingStarted() async {
        let c = makeCoordinator()
        c.handle(.begin, press: 1)
        c.handle(.lockIn, press: 1)
        c.handle(.cancel)
        XCTAssertFalse(c.handle(.finalize, press: 1))
        XCTAssertEqual(c.coachingHint, "Recording already ended — press again to dictate")
        await c.prepareForTermination()
    }

    func testSessionReplayOldRelease() async {
        let c = makeCoordinator()
        var r = HotkeyRouter()
        c.handle(r.flagsChanged(keyCode: 63, flags: .maskSecondaryFn, at: 0).effects.intents[0], press: r.processor.press)
        await pump()
        let previous = c.state
        c.handle(.cancel)
        capture = FakeCapture()
        XCTAssertTrue(c.handle(.begin))
        c.handle(.lockIn)
        XCTAssertFalse(HotkeySessionSync.shouldEndGrammarSession(from: previous, to: .cancelled, live: c.state))
        await pump()
        XCTAssertEqual(c.state, .recording(locked: true))
        c.handle(r.flagsChanged(keyCode: 63, flags: [], at: 2).effects.intents[0], press: r.processor.press)
        XCTAssertEqual(c.state, .recording(locked: true))
        await c.prepareForTermination()
    }

    func testSessionReplayOldDevice() async {
        let c = makeCoordinator()
        c.handle(.begin)
        await pump()
        let old = capture
        c.handle(.cancel)
        capture = FakeCapture()
        c.handle(.begin)
        await pump()
        old?.onLevel?(1)
        old?.onDeviceChange?("old input")
        old?.onWriteFailure?()
        old?.onEngineDied?("old engine")
        await pump()
        XCTAssertNotEqual(c.coachingHint, "old input")
        XCTAssertEqual(c.micLevel, 0)
        XCTAssertEqual(c.state, .recording(locked: false))
        c.handle(.cancel)
        await c.prepareForTermination()
    }

    func testSessionReplayQuit() async {
        let c = makeCoordinator()
        c.handle(.begin)
        await pump()
        await c.prepareForTermination()
        XCTAssertEqual(c.state, .finalizing)
        XCTAssertEqual(capture.stopCount, 1)
    }

    func testSessionReplayQuitDuringCancel() async {
        let c = makeCoordinator()
        c.handle(.begin)
        await pump()
        capture.stopDelayNanos = 100_000_000
        c.handle(.cancel)
        let quit = Task { await c.prepareForTermination() }
        await pump()
        capture = FakeCapture()
        XCTAssertFalse(c.handle(.begin))
        XCTAssertEqual(c.coachingHint, "Can’t start dictation while quitting")
        await quit.value
        XCTAssertFalse(capture.started)
        XCTAssertEqual(capture.stopCount, 0)
        XCTAssertFalse(c.needsTerminationGrace)
        c.handle(.cancel)
        await c.prepareForTermination()
    }
}

extension DictationCoordinatorTests {
    func testSessionReplayOldTimer() async {
        let c = makeCoordinator()
        var r = HotkeyRouter()
        r.doubleTapLockEnabled = true
        c.handle(r.flagsChanged(keyCode: 63, flags: .maskSecondaryFn, at: 0).effects.intents[0], press: r.processor.press)
        await pump()
        XCTAssertNotNil(r.flagsChanged(keyCode: 63, flags: [], at: 0.09).effects.armTimer)
        let previous = c.state
        c.handle(.cancel)
        capture = FakeCapture()
        XCTAssertTrue(c.handle(.begin))
        c.handle(.lockIn)
        XCTAssertFalse(HotkeySessionSync.shouldEndGrammarSession(from: previous, to: .cancelled, live: c.state))
        await pump()
        c.handle(r.doubleTapTimeout(at: 0.59).intents[0], press: r.processor.press)
        XCTAssertEqual(c.state, .recording(locked: true))
        await c.prepareForTermination()
    }
}

extension DictationCoordinatorTests {
    func testRecoveryLeavesLiveAudioAloneInTheLaunchSecond() async throws {
        let c = makeCoordinator()
        let launch = Date(timeIntervalSince1970: 1800000000.25)
        fakeNow = launch.addingTimeInterval(0.1)
        let db = try HistoryStore(databaseURL: sandbox.appendingPathComponent("db"))
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        capture.result = AudioCaptureResult(framesWritten: 192000, durationSeconds: 12, peakLevel: 1)
        c.handle(.begin)
        await pump()
        let folder = try XCTUnwrap(c.activeSessionFolder)
        let audio = FileLayout.audioCAF(in: folder)
        try Data(repeating: 1, count: 384000).write(to: audio)
        let stub = ScriptedTranscription()
        await RecoveryScanner(
            store: db, transcription: stub,
            audioRetentionDays: { -1 }, currentProvider: { .gemini }
        ).scanAndRecover()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(c.state, .recording(locked: false))
        XCTAssertNil(SessionMeta.read(from: folder)?.rawTranscript)
        fakeNow = fakeNow.addingTimeInterval(12)
        await c.prepareForTermination()
        XCTAssertEqual(SessionMeta.read(from: folder)?.status, .recorded)
        XCTAssertNil(SessionMeta.read(from: folder)?.rawTranscript)
        XCTAssertNil(try db.record(id: XCTUnwrap(SessionMeta.read(from: folder)).id.uuidString)?.rawTranscript)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
    }

    func testInsertionKeepsACorrectionOrDeletion() async throws {
        for delete in [false, true] {
            let c = makeCoordinator()
            let db = try HistoryStore(databaseURL: sandbox.appendingPathComponent(UUID().uuidString))
            c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
            c.handle(.begin)
            await pump()
            let folder = try XCTUnwrap(c.activeSessionFolder)
            inserter.during = {
                guard let r = db.records().first else { return XCTFail() }
                if delete {
                    db.delete(id: r.id, removeFolder: true)
                } else {
                    XCTAssertTrue(db.updateTranscript(of: r, to: "fix"))
                }
            }
            c.handle(.finalize)
            await settle()
            XCTAssertEqual(c.lastResult, delete ? nil : "fix")
            if !delete { XCTAssertEqual(SessionMeta.read(from: folder)?.status, .inserted) }
            XCTAssertEqual(db.records().first?.displayText, delete ? nil : "fix")
            XCTAssertEqual(SessionMeta.read(from: folder)?.cleanedTranscript, delete ? nil : "fix")
        }
    }

    func testLastResultFollowsEditsAndDeletionButNeverAnotherSession() async throws {
        let c = makeCoordinator()
        let db = try HistoryStore(databaseURL: sandbox.appendingPathComponent("index"))
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        c.handle(.begin)
        await pump()
        c.handle(.finalize)
        await settle()
        let row = try XCTUnwrap(db.records().first)
        XCTAssertTrue(db.updateTranscript(of: row, to: "corrected"))
        XCTAssertEqual(c.lastResult, "corrected")
        guard case .delivered(.inserted) = await c.pasteLast(in: DictationContext()) else {
            return XCTFail("Expected manual delivery")
        }
        XCTAssertEqual(inserter.insertedText, "corrected")
        XCTAssertEqual(inserter.allowedSubmit, false)
        XCTAssertTrue(db.delete(id: row.id, removeFolder: true))
        XCTAssertNil(c.lastResult)
        try FileManager.default.createDirectory(at: row.folderURL, withIntermediateDirectories: true)
        var other = SessionMeta(id: UUID(), startedAt: Date(), status: .inserted)
        other.cleanedTranscript = "different session"
        XCTAssertTrue(other.write(to: row.folderURL))
        XCTAssertNil(c.lastResult)
    }

    func testManualPasteIsUnavailableWhileRecordingOrQuitting() async {
        let c = makeCoordinator()
        guard case .unavailable = await c.pasteLast(in: DictationContext()) else { return XCTFail() }
        c.handle(.begin)
        await pump()
        guard case .busy = await c.pasteLast(in: DictationContext()) else { return XCTFail() }
        c.handle(.finalize)
        await settle()
        c.beginTermination()
        guard case .busy = await c.pasteLast(in: DictationContext()) else { return XCTFail() }
        XCTAssertEqual(inserter.allowedSubmit, true)
    }

    func testLastResultSurvivesRefusedTranscriptWritesUntilARepairOrDeletion() async throws {
        let c = makeCoordinator()
        c.handle(.begin)
        await pump()
        let folder = try XCTUnwrap(c.activeSessionFolder)
        let metaURL = FileLayout.metaJSON(in: folder)
        let fm = FileManager.default
        var meta = try XCTUnwrap(SessionMeta.read(from: folder))
        // Keep the original file readable. An unknown or unreadable
        // replacement cannot authorize any more work on this recording.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        c.handle(.finalize)
        await settle()
        XCTAssertEqual(c.lastResult, "clean")
        XCTAssertNil(SessionMeta.read(from: folder)?.cleanedTranscript)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try fm.removeItem(at: metaURL)
        meta.cleanedTranscript = "rescued"
        XCTAssertTrue(meta.write(to: folder))
        XCTAssertEqual(c.lastResult, "rescued")
        try fm.removeItem(at: folder)
        XCTAssertNil(c.lastResult)
    }

    func testCancellationIsManualOnlyEvenBeforeStopCompletes() async throws {
        let c = makeCoordinator()
        capture.result = AudioCaptureResult(framesWritten: 192000, durationSeconds: 12)
        c.handle(.begin)
        await pump()
        let folder = try XCTUnwrap(c.activeSessionFolder)
        try Data(repeating: 1, count: 384000).write(to: FileLayout.audioCAF(in: folder))
        let observation = c.$state.sink { state in
            if state == .cancelled { XCTAssertEqual(SessionMeta.read(from: folder)?.status, .cancelled) }
        }
        _ = withExtendedLifetime(observation) { c.handle(.cancel) }
        XCTAssertEqual(c.state, .cancelled)
        let running = try HistoryStore(databaseURL: sandbox.appendingPathComponent("running.sqlite"))
        running.reindex()
        XCTAssertTrue(running.records().isEmpty, "no Retry until stop or a new process")
        let copy = sandbox.appendingPathComponent("restart")
        FileLayout.overrideRoot = copy
        try FileManager.default.createDirectory(at: FileLayout.recordingsRoot, withIntermediateDirectories: true)
        let snapshot = FileLayout.recordingsRoot.appendingPathComponent(folder.lastPathComponent)
        try FileManager.default.copyItem(at: folder, to: snapshot)
        var previous = try XCTUnwrap(SessionMeta.read(from: snapshot))
        previous.runID = UUID()
        previous.write(to: snapshot)
        await c.prepareForTermination()
        let db = try HistoryStore(databaseURL: copy.appendingPathComponent("db"))
        let stub = ScriptedTranscription()
        await RecoveryScanner(
            store: db, transcription: stub,
            audioRetentionDays: { 0 }, currentProvider: { .gemini }
        ).scanAndRecover()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(db.records().first?.status, "cancelled")
        XCTAssertTrue(db.retryableRecords().isEmpty)
    }
}

extension DictationCoordinatorTests {
    func testBatchLiveWarmupAndFallbackKeepTheKeyDownService() async throws {
        for timing in ["batch", "before setup", "while speaking"] {
            chosen = .parakeet
            var opened: SettingsStore.TranscriptionProvider?
            var saved: SessionMeta?
            let cloud = ScriptedTranscription()
            let local = ScriptedTranscription()
            let router = RoutingTranscriptionService(gemini: cloud, others: [.parakeet: local])
            let coordinator = makeCoordinator(transcription: router, currentProvider: { [unowned self] in self.chosen }, makeLiveSession: { provider in
                guard timing != "batch" else { return nil }
                opened = provider
                return LiveFallbackTests.ScriptedLive(outcome: nil)
            })
            coordinator.onSessionUpdate = { meta, _ in saved = meta }
            coordinator.handle(.begin)
            if timing != "before setup" { await pump() }
            chosen = .gemini
            await pump()
            coordinator.handle(.finalize)
            await settle()
            XCTAssertEqual(saved?.provider, "parakeet")
            if timing != "batch" { XCTAssertEqual(opened, .parakeet) }
            XCTAssertEqual(cloud.callCount, 0)
            XCTAssertEqual(local.callCount, 1)
        }
    }

    func testReconnectBeforeOfflineWriteCatchesUpTheNewRow() async throws {
        let store = try HistoryStore(databaseURL: sandbox.appendingPathComponent("late.sqlite"))
        let sent = ScriptedTranscription()
        let queue = RetryQueue(store: store, transcription: sent, isOnline: { true }, currentProvider: { .gemini })
        let interrupted = InterruptedRequest {
            await queue.drain(trigger: .networkRestored)
            return .offline
        }
        let coordinator = makeCoordinator(transcription: interrupted)
        coordinator.retryQueue = queue
        coordinator.onSessionUpdate = { meta, folder in store.upsert(meta: meta, folder: folder) }
        coordinator.handle(.begin)
        await pump()
        let folder = try XCTUnwrap(coordinator.activeSessionFolder)
        try Data([1]).write(to: FileLayout.audioCAF(in: folder))
        coordinator.handle(.finalize)
        await settle()
        await waitUntil { SessionMeta.read(from: folder)?.status == .recovered }
        XCTAssertEqual(SessionMeta.read(from: folder)?.status, .recovered)
        XCTAssertEqual(sent.callCount, 1)
    }

    func testKnownOfflineSkipsCloudButNotLocalAndDrainsOnReconnect() async throws {
        let store = try HistoryStore(databaseURL: sandbox.appendingPathComponent("offline.sqlite"))
        let cloud = ScriptedTranscription()
        let local = ScriptedTranscription()
        let router = RoutingTranscriptionService(gemini: cloud, others: [.parakeet: local])
        let queue = RetryQueue(
            store: store, transcription: router, isOnline: { [unowned self] in self.online }, currentProvider: { .gemini }
        )
        for provider in [SettingsStore.TranscriptionProvider.gemini, .parakeet] {
            let coordinator = makeCoordinator(transcription: router, currentProvider: { provider }, makeLiveSession: { service in
                XCTAssertEqual(service, .parakeet)
                return nil
            })
            coordinator.retryQueue = queue
            coordinator.onSessionUpdate = { meta, folder in store.upsert(meta: meta, folder: folder) }
            coordinator.handle(.begin)
            await pump()
            try Data([1]).write(to: FileLayout.audioCAF(in: XCTUnwrap(coordinator.activeSessionFolder)))
            coordinator.handle(.finalize)
            await settle()
        }
        XCTAssertEqual(store.retryableRecords().count, 1)
        XCTAssertEqual(cloud.callCount, 0)
        XCTAssertEqual(local.callCount, 1)
        online = true
        await queue.drain()
        XCTAssertEqual(cloud.callCount, 1)
        XCTAssertTrue(store.retryableRecords().isEmpty)
    }
}
