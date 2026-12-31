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

import FluidAudio
import Synchronization
import XCTest
@testable import JotCore

/// Parakeet's text is used only when every recorded sample was decoded.
///
/// FluidAudio skips a window whose prediction throws and returns the remaining
/// words, so the text reads as complete. `ScriptedWindows` fails the way the
/// pinned source does; everything above it is the shipping code.
@MainActor
final class ParakeetCoverageTests: RetryFixture {
    private var suite = ""
    private var stats: LiveStats!

    override func setUp() async throws {
        try await super.setUp()
        suite = "parakeet-coverage-\(UUID().uuidString)"
        stats = LiveStats(provider: .parakeet, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    // MARK: - One clip

    func testRejectsMissingExcessAndFailedUpdates() async throws {
        for script in [ScriptedWindows.Script(failedWindows: [0]), .init(failedWindows: [1]),
                       .init(failedWindows: [3]), .init(droppedBuffers: [0]), .init(droppedBuffers: [2]),
                       .init(droppedBuffers: [3]), .init(extraUpdate: true), .init(throwsAtEnd: true)] {
            do {
                _ = try await heard(ScriptedWindows(script))
                XCTFail("Accepted incomplete audio")
            } catch { XCTAssertTrue(error is ScriptedWindows.Failed || error is ParakeetWindowedClip.Incomplete) }
        }
        let text = try await heard(ScriptedWindows(.init()))
        XCTAssertEqual(text, "all of it")
    }

    func testAClosedClipCannotTakeMoreSamplesOrFinishAgain() async throws {
        for stop in [false, true] {
            let clip = ParakeetWindowedClip(ScriptedWindows(.init()))
            _ = try await clip.open()
            try await clip.feed([1])
            if stop { await clip.cancel() } else { _ = try await clip.finish() }
            do { try await clip.feed([1]); XCTFail("Accepted a late feed") }
            catch { XCTAssertTrue(error is ParakeetWindowedClip.Incomplete || error is CancellationError) }
            let more = try? await clip.finish()
            XCTAssertNil(more)
        }
        let empty = try? await ParakeetWindowedClip(ScriptedWindows(.init())).transcribe([])
        XCTAssertNil(empty)
    }

    func testCancellationAfterTheLastUpdateStillRevokesTheClip() async throws {
        let windows = ScriptedWindows(.init(stalls: true))
        let clip = ParakeetWindowedClip(windows)
        _ = try await clip.open()
        try await clip.feed(Self.unit(0))
        let result = Task { try await clip.finish() }
        try await waitUntil("last update sent") { await windows.finishing }
        do { try await clip.feed([1]); XCTFail("Accepted a feed while closing") }
        catch { XCTAssertTrue(error is ParakeetWindowedClip.Incomplete) }
        await clip.cancel()
        do { _ = try await result.value; XCTFail("Accepted a cancelled clip") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testAcceptedTextAlwaysCoversTheRecording() async throws {
        var explored = 0
        for recorded in 1...4 {
            for fed in 0...recorded {
                for dropped in 0..<(1 << fed) {
                    for failed in 0..<(1 << fed) {
                        let windows = ScriptedWindows(.init(
                            droppedBuffers: Set((0..<4).filter { dropped >> $0 & 1 == 1 }),
                            failedWindows: Set((0..<4).filter { failed >> $0 & 1 == 1 })
                        ))
                        let clip = ParakeetWindowedClip(windows)
                        _ = try await clip.open()
                        var accepted = false
                        do {
                            for unit in 0..<fed { try await clip.feed(Self.unit(unit)) }
                            _ = try await clip.finish()
                            accepted = true
                        } catch { await clip.cancel() }
                        let used = accepted && fed == recorded
                        XCTAssertEqual(used, fed == recorded && dropped == 0 && failed == 0,
                                       "\(recorded) \(fed) \(dropped) \(failed)")
                        explored += 1
                    }
                }
            }
        }
        XCTAssertEqual(explored, 452)
    }

    // MARK: - The live stream

    func testAHoleFallsBackAndIsCounted() async throws {
        let result = await stream(ScriptedWindows(.init(failedWindows: [1])))
        XCTAssertNil(result)
        XCTAssertEqual(stats.count(of: .truncated), 1)
    }

    func testAWholeStreamIsUsed() async throws {
        let result = await stream(ScriptedWindows(.init()))
        XCTAssertEqual(result?.rawTranscript, "all of it")
        XCTAssertEqual(stats.successes, 1)
    }

    func testAStalledStreamFallsBackAtTheDeadlineAndIsStopped() async throws {
        let windows = ScriptedWindows(.init(stalls: true))
        let started = ContinuousClock.now
        let result = await stream(windows, deadline: 0.3)
        XCTAssertNil(result)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertEqual(stats.count(of: .noFinal), 1)
        try await waitUntil("the session is stopped") { await windows.cancelled }
    }

    /// Esc is not a fault of the stream. Three of them must not pause live.
    func testCancellingStopsTheSessionAndIsNotCounted() async throws {
        let windows = ScriptedWindows(.init(stalls: true))
        let transcriber = transcriber(windows)
        try await transcriber.begin()
        transcriber.enqueue(Data(count: 200))
        let finishing = Task { await transcriber.finish(deadline: 30, framesWritten: 100) }
        try await waitUntil("the clip is finishing") { await windows.finishing }
        finishing.cancel()
        let result = await finishing.value
        XCTAssertNil(result)
        XCTAssertEqual(stats.attempts, 0)
        try await waitUntil("the session is stopped") { await windows.cancelled }
    }

    func testNoRoundingHidesAnInputFaultWithinOneWindow() async throws {
        let windows = ScriptedWindows(.init(droppedBuffers: [1]), chunkFrames: 1000)
        let result = await stream(windows)
        XCTAssertNil(result)
        XCTAssertNil(ParakeetLiveTranscriber.samples(from: Data([1, 2, 3])))
    }

    func testACompleteStreamCanCrossAnyWindowBoundary() async throws {
        let chunk = Int(SlidingWindowAsrConfig.default.chunkSeconds * 16_000)
        for frames in [chunk - 1, chunk, chunk + 1, 2 * chunk, 2 * chunk + 1] {
            let windows = ScriptedWindows(.init(), chunkFrames: chunk)
            let transcriber = transcriber(windows)
            try await transcriber.begin()
            transcriber.enqueue(Data(count: frames * 2))
            let result = await transcriber.finish(deadline: 5, framesWritten: Int64(frames))
            XCTAssertEqual(result?.rawTranscript, "all of it", "\(frames)")
        }
        XCTAssertEqual(stats.successes, 5)
    }

    func testAnAbortWhileTheSessionIsBeingBuiltStopsIt() async throws {
        let windows = ScriptedWindows(.init())
        let gate = AsyncStream<Void>.makeStream()
        let entered = AsyncStream<Void>.makeStream()
        let live = ParakeetLive(makeWindows: { _, _ in
            entered.continuation.yield(())
            for await _ in gate.stream { break }
            return windows
        })
        let transcriber = transcriber(live)
        let beginning = Task { try await transcriber.begin() }
        for await _ in entered.stream { break }
        await transcriber.abort()
        gate.continuation.yield()
        do {
            try await beginning.value
            XCTFail("an aborted dictation has no stream")
        } catch {
            XCTAssertEqual(error as? ParakeetLive.LiveError, .ended)
        }
        let stopped = await windows.cancelled
        XCTAssertTrue(stopped)
        XCTAssertEqual(stats.attempts, 0)
    }

    // MARK: - The batch path

    func testCancellationNeverStartsThePlainDecoder() async throws {
        let caf = try AppleSpeechTests.writeSilentCAF()
        defer { try? FileManager.default.removeItem(at: caf) }
        let windows = ScriptedWindows(.init(stalls: true))
        let plain = Mutex(0)
        let decoding = Task {
            try await ParakeetRuntime.decode(caf) {
                try await ParakeetWindowedClip(windows).transcribe($0)
            } plain: {
                plain.withLock { $0 += 1 }
                return "plain"
            }
        }
        try await waitUntil("the clip is finishing") { await windows.finishing }
        decoding.cancel()
        do {
            let text = try await decoding.value
            XCTFail("returned \(text)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(plain.withLock { $0 }, 0)
        let stopped = await windows.cancelled
        XCTAssertTrue(stopped)
    }

    // MARK: - Whole dictations

    func testAWholeStreamIsInsertedWithoutTheBatchPath() async throws {
        let d = try await dictate(live: .init())
        XCTAssertEqual(d.inserted, ["all of it"])
        XCTAssertEqual(d.boosted + d.plain, 0)
        XCTAssertEqual(try d.meta().modelID, "parakeet-tdt-0.6b-v3-live")
    }

    func testReleaseBeforeLiveOpensStillUsesBoostedBatch() async throws {
        let open = AsyncStream<Void>.makeStream()
        defer { open.continuation.finish() }
        let d = try await dictate(live: .init(), openGate: open.stream)
        XCTAssertEqual(d.inserted, ["all of it"])
        XCTAssertEqual([d.boosted, d.plain], [1, 0])
        XCTAssertEqual(stats.attempts, 0)
    }

    /// The boosted decoder uses the same windows, so it is not asked again.
    func testAFailedWindowIsDecodedOnceMoreFromTheRecordingByThePlainDecoder() async throws {
        for script in [ScriptedWindows.Script(failedWindows: [0]), .init(droppedBuffers: [3])] {
            let d = try await dictate(live: script)
            XCTAssertEqual(d.inserted, ["every word"])
            XCTAssertEqual(d.boosted, 0)
            XCTAssertEqual(d.plain, 1)
            XCTAssertEqual(try d.meta().rawTranscript, "every word")
            XCTAssertEqual(try store.record(id: d.id.uuidString)?.displayText, "every word")
        }
    }

    func testBoostedBatchFallsBackToThePlainDecoderOnlyForAHole() async throws {
        let whole = try await dictate(live: nil, boosted: .init())
        XCTAssertEqual(whole.inserted, ["all of it"])
        XCTAssertEqual([whole.boosted, whole.plain], [1, 0])

        let hole = try await dictate(live: nil, boosted: .init(failedWindows: [0]))
        XCTAssertEqual(hole.inserted, ["every word"])
        XCTAssertEqual([hole.boosted, hole.plain], [1, 1])
    }

    func testLiveAndBoostedClipsRetainLongDictationsAndASeparateFallback() async throws {
        let said = Speech.samples(seconds: 11.1)
        let live = try await dictate(live: .init(), saying: said)
        XCTAssertEqual(live.inserted, ["all of it"])
        XCTAssertEqual([live.boosted, live.plain], [0, 0])
        let broken = try await dictate(live: .init(failedWindows: [1]), saying: said)
        XCTAssertEqual(broken.inserted, ["every word"])
        XCTAssertEqual([broken.boosted, broken.plain], [0, 1])
        let next = try await dictate(live: nil, saying: said)
        XCTAssertEqual(next.inserted, ["all of it"])
        XCTAssertEqual([next.boosted, next.plain], [1, 0])
    }

    func testWhenNoDecoderHearsEverythingNothingIsInsertedAndTheAudioStays() async throws {
        for live in [ScriptedWindows.Script(failedWindows: [0]), nil] {
            let d = try await dictate(live: live, boosted: .init(failedWindows: [0]), plainFails: true)
            XCTAssertEqual(d.inserted, [])
            XCTAssertEqual(try d.meta().status, .failed)
            XCTAssertNil(try d.meta().rawTranscript)
            XCTAssertEqual(try store.record(id: d.id.uuidString)?.status, SessionMeta.Status.failed.rawValue)
            var saved: [Float] = []
            try CaptureSamples.read(FileLayout.audioCAF(in: d.folder)) { saved.append(contentsOf: $0) }
            XCTAssertTrue(saved == Speech.samples(seconds: 1).map { Float($0) / 32_768 })
        }
    }

    // MARK: - Driving

    private struct Dictation {
        var id: UUID
        var folder: URL
        var inserted: [String]
        var boosted: Int
        var plain: Int
        func meta() throws -> SessionMeta { try XCTUnwrap(SessionMeta.read(from: folder)) }
    }

    /// Parakeet's own choice of decoder, around scripted decoders.
    private struct ScriptedParakeet: TranscriptionEngine {
        final class Calls: Sendable { let boosted = Mutex(0), plain = Mutex(0) }
        var bypass = false
        let boosted: ScriptedWindows.Script
        let plainFails: Bool
        let calls = Calls()
        var modelID: String { ParakeetVariant.v3.modelID }
        var answersTheSameTwice: Bool { true }
        var handlesRequestRetries: Bool { true }

        func forRequest(context: DictationContext) -> Self {
            var copy = self
            copy.bypass = context.skipParakeetBoost
            return copy
        }

        func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
            try await LocalEngine.run(errorPrefix: "parakeet", artifactLabel: "Parakeet", deadline: deadline) {
                EngineTranscript(text: try await ParakeetRuntime.decode(cafURL, bypass: bypass) { samples in
                    calls.boosted.withLock { $0 += 1 }
                    return try await ParakeetWindowedClip(ScriptedWindows(boosted, chunkFrames: 176_000)).transcribe(samples)
                } plain: {
                    calls.plain.withLock { $0 += 1 }
                    if plainFails { throw CocoaError(.coderReadCorrupt) }
                    return "every word"
                })
            }.text
        }
    }

    private final class Inserter: TextInserting {
        var texts: [String] = []
        func insert(_ text: String, context: DictationContext, allowSubmit: Bool) async -> InsertionOutcome {
            texts.append(text)
            return .inserted
        }
    }

    private func dictate(
        live script: ScriptedWindows.Script?, boosted: ScriptedWindows.Script = .init(),
        plainFails: Bool = false, saying samples: [Int16] = Speech.samples(seconds: 1),
        openGate: AsyncStream<Void>? = nil
    ) async throws -> Dictation {
        let windows = script.map { ScriptedWindows($0, chunkFrames: 176_000) }
        let opening = AsyncStream<Void>.makeStream()
        let live = ParakeetLive(makeWindows: { _, _ in
            guard let windows else { throw ParakeetLive.LiveError.notReady }
            if let openGate {
                opening.continuation.yield()
                for await _ in openGate { break }
            }
            return windows
        })
        let engine = ScriptedParakeet(boosted: boosted, plainFails: plainFails)
        let microphones = ScriptedMicrophones([.speaking(samples)])
        let inserter = Inserter()
        let stream = script.map { _ in transcriber(live) }
        var last: (id: UUID, folder: URL)?
        let coordinator = DictationCoordinator(
            audioFactory: { AudioCaptureEngine(makeGraph: { microphones.next() }, stallAfter: 60, firstBufferDeadline: 30) },
            transcription: EngineTranscriptionService(engine: engine), insertion: inserter,
            noiseHandlingEnabled: { false }, currentProvider: { .parakeet }, couldHaveBeenSaid: { _ in true },
            secureInputActive: { false }, cueWaitsForAudio: { false },
            makeLiveSession: { _, _ in stream }
        )
        coordinator.onSessionUpdate = { [store] meta, folder in
            last = (meta.id, folder)
            store?.upsert(meta: meta, folder: folder)
        }
        XCTAssertTrue(coordinator.handle(.begin))
        try await waitUntil("the microphone has spoken") { microphones.finished }
        if openGate != nil { for await _ in opening.stream { break } }
        coordinator.handle(.finalize)
        try await waitUntil("the dictation ends") { coordinator.state.isTerminal }
        let (id, folder) = try XCTUnwrap(last)
        return Dictation(id: id, folder: folder, inserted: inserter.texts,
                         boosted: engine.calls.boosted.withLock { $0 }, plain: engine.calls.plain.withLock { $0 })
    }

    private func transcriber(_ windows: ScriptedWindows) -> ParakeetLiveTranscriber {
        transcriber(ParakeetLive(makeWindows: { _, _ in windows }))
    }

    private func transcriber(_ live: ParakeetLive) -> ParakeetLiveTranscriber {
        ParakeetLiveTranscriber(variant: .v3, biasTerms: [], replacementRules: { [] }, stats: stats, live: live)
    }

    private func stream(_ windows: ScriptedWindows, deadline: TimeInterval = 5) async -> TranscriptionResult? {
        let transcriber = transcriber(windows)
        do { try await transcriber.begin() } catch { return nil }
        for _ in 0..<4 { transcriber.enqueue(Data(count: 200)) }
        return await transcriber.finish(deadline: deadline, framesWritten: 400)
    }

    private func heard(_ windows: ScriptedWindows) async throws -> String {
        let clip = ParakeetWindowedClip(windows)
        _ = try await clip.open()
        for unit in 0..<4 { try await clip.feed(Self.unit(unit)) }
        return try await clip.finish()
    }

    private static func unit(_ index: Int) -> [Float] { Array(repeating: Float(index), count: 100) }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(15))
        while !(await condition()) {
            guard ContinuousClock.now < limit else { return XCTFail("timed out waiting until \(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// FluidAudio 0.18.5 publishes once per successful center, including
/// silence. It may return fluent words after skipping a failed center.
/// Closing the stream is separate from recognizing the final window.
actor ScriptedWindows: ParakeetWindows {
    struct Script: Sendable {
        var text = "all of it"
        var droppedBuffers: Set<Int> = []
        var failedWindows: Set<Int> = []
        var stalls = false
        var extraUpdate = false
        var throwsAtEnd = false
    }
    struct Failed: Error {}

    private let script: Script
    nonisolated let chunkFrames: Int
    private var buffers = 0
    private var samples = 0
    private let partials = AsyncStream<SlidingWindowTranscriptionUpdate>.makeStream()
    private var parked: CheckedContinuation<Void, Never>?
    private(set) var cancelled = false
    private(set) var finishing = false

    init(_ script: Script, chunkFrames: Int = 100) {
        self.script = script
        self.chunkFrames = chunkFrames
    }

    var transcriptionUpdates: AsyncStream<SlidingWindowTranscriptionUpdate> { partials.stream }
    func open() async throws {}

    func feed(_ input: [Float]) throws {
        guard !script.droppedBuffers.contains(buffers) else { throw Failed() }
        samples += input.count
        buffers += 1
    }

    func finish() async throws -> String {
        let count = (samples + chunkFrames - 1) / chunkFrames
        for index in 0..<(count + (script.extraUpdate ? 1 : 0)) where !script.failedWindows.contains(index) {
            partials.continuation.yield(.init(text: script.text, isConfirmed: false, confidence: 1, timestamp: .distantPast))
        }
        finishing = true
        if script.stalls {
            await withCheckedContinuation { if cancelled { $0.resume() } else { parked = $0 } }
        }
        if script.throwsAtEnd { throw Failed() }
        return script.text
    }

    func cancel() {
        cancelled = true
        partials.continuation.finish()
        parked?.resume()
        parked = nil
    }
}
