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

import Synchronization
import XCTest
@testable import JotCore

/// Both real-decoder probes interrupt a long recording at admission.
/// Observe actual entry order, independent of how fast either model runs.
func exerciseLocalPriority(
    on turn: LocalTurn, context: DictationContext, saved long: URL, foreground short: URL,
    decode: @escaping @Sendable (URL, ContinuousClock.Instant) async throws -> EngineTranscript
) async throws -> (foreground: EngineTranscript, resumed: EngineTranscript) {
    let (events, signal) = AsyncStream<String>.makeStream()
    var saved = context
    saved.isSaved = true
    let background = Task { [saved] in
        defer { signal.finish() }
        return try await turn.transcript(
            of: long, context: saved, errorPrefix: "probe", artifactLabel: "fixture", deadline: 120
        ) { until in
            signal.yield("saved")
            return try await decode(long, until)
        }
    }
    defer { background.cancel() }
    var admissions = events.makeAsyncIterator()
    let first = await admissions.next()
    XCTAssertEqual(first, "saved")
    let foreground = try await turn.transcript(
        of: short, context: nil, errorPrefix: "probe", artifactLabel: "fixture", deadline: 30
    ) { until in
        signal.yield("foreground")
        return try await decode(short, until)
    }
    let resumed = try await background.value
    var rest = [String]()
    while let event = await admissions.next() { rest.append(event) }
    XCTAssertEqual(rest, ["foreground", "saved"])
    return (foreground, resumed)
}

/// A model whose calls stay inside until the test lets them out. It never
/// refuses a second caller, so an overlap shows up in `peak`.
actor GatedModel {
    enum Ending: Sendable { case complete, partial, cancelled }

    struct Call {
        let name: String
        let until: ContinuousClock.Instant
        var toldToStop = false
        var gate: CheckedContinuation<EngineTranscript, any Error>?
    }

    private(set) var calls: [Call] = []
    private(set) var inside = 0
    private(set) var peak = 0

    var names: [String] { calls.map(\.name) }
    func toldToStop(_ index: Int) -> Bool { calls[index].toldToStop }

    func run(_ name: String, until: ContinuousClock.Instant) async throws -> EngineTranscript {
        let index = calls.count
        calls.append(Call(name: name, until: until))
        inside += 1
        peak = max(peak, inside)
        defer { inside -= 1 }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { calls[index].gate = $0 }
        } onCancel: {
            Task { await self.stop(index) }
        }
    }

    private func stop(_ index: Int) { calls[index].toldToStop = true }

    func finish(_ index: Int, _ ending: Ending = .complete) {
        let call = calls[index]
        calls[index].gate = nil
        switch ending {
        case .complete: call.gate?.resume(returning: EngineTranscript(text: "\(call.name) words"))
        case .partial: call.gate?.resume(returning: EngineTranscript(text: "\(call.name) wor", isPartial: true))
        case .cancelled: call.gate?.resume(throwing: CancellationError())
        }
    }
}

/// The shape of `GGUFEngine` and `TinyASREngine`, with `GatedModel` as the runtime.
struct GatedEngine: TranscriptionEngine {
    let turn: LocalTurn
    let model: GatedModel
    var limit: TimeInterval = 60
    var context: DictationContext?

    let modelID = "gated"
    let answersTheSameTwice = true
    let handlesRequestRetries = true

    func forRequest(context: DictationContext) -> Self {
        var bound = self
        bound.context = context
        return bound
    }

    func requestDeadline(audioDuration: TimeInterval) async -> TimeInterval { limit }

    func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        try await transcript(cafURL: cafURL, keywords: keywords, deadline: deadline).text
    }

    func transcript(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript {
        let name = context?.isSaved == true ? "saved" : "dictation"
        return try await turn.transcript(
            of: cafURL, context: context, errorPrefix: "gated", artifactLabel: modelID, deadline: deadline
        ) { until in try await model.run(name, until: until) }
    }
}

/// Waits for another task to get somewhere. The limit only ends a broken run.
func eventually(
    isolation: isolated (any Actor)? = #isolation, _ what: String, _ condition: () async throws -> Bool
) async throws {
    let limit = ContinuousClock.now + .seconds(5)
    while !(try await condition()) {
        guard ContinuousClock.now < limit else {
            XCTFail("Never happened: \(what)")
            throw TimeoutPolicy.DeadlineExceeded()
        }
        await Task.yield()
    }
}

/// Advancing the clock and delivering the timer are separate, so an expired
/// waiter can win the grant before its timer runs. Atomic and AsyncStream
/// follow the Apple Swift reference, checked 2026-12-31.
actor AdmissionTime {
    private let origin = ContinuousClock.now
    private let seconds = Atomic<Int>(0)
    private var timers: [AsyncStream<Void>.Continuation] = []
    private(set) var deadlines: [Duration] = []

    nonisolated var clock: LocalTurn.AdmissionClock {
        .init(now: { self.origin + .seconds(self.seconds.load(ordering: .relaxed)) },
              sleepUntil: { await self.wait(until: $0) })
    }

    private func wait(until end: ContinuousClock.Instant) async {
        let (gate, release) = AsyncStream<Void>.makeStream()
        deadlines.append(end - origin)
        timers.append(release)
        for await _ in gate {}
    }

    func advance(to time: Int, deliver: Bool = false) {
        seconds.store(time, ordering: .relaxed)
        if deliver {
            for index in deadlines.indices where deadlines[index] <= .seconds(time) {
                timers[index].finish()
            }
        }
    }
}

final class LocalTurnTests: XCTestCase {
    private typealias Request = Task<EngineTranscript, any Error>
    private let model = GatedModel()
    private let turn = LocalTurn()
    private var caf: URL!
    private var requests: [Request] = []

    override func setUpWithError() throws {
        caf = FileManager.default.temporaryDirectory.appendingPathComponent("turn-\(UUID().uuidString).caf")
        try Data([1]).write(to: caf)
    }

    override func tearDown() async throws {
        // A failed test must not leave a call inside for the next one to trip on.
        requests.forEach { $0.cancel() }
        for index in await model.calls.indices { await model.finish(index, .cancelled) }
        try? FileManager.default.removeItem(at: caf)
    }

    private func ask(saved: Bool, on other: LocalTurn? = nil, within limit: TimeInterval = 60) -> Request {
        var context = DictationContext()
        context.isSaved = saved
        context.wasAskedForAgain = saved // Retry: no service check (see the end-to-end tests).
        let engine = GatedEngine(turn: other ?? turn, model: model, context: context)
        let request = Task { [caf] in try await engine.transcript(cafURL: caf!, keywords: [], deadline: limit) }
        requests.append(request)
        return request
    }

    private func expectCancelled(_ request: Request, line: UInt = #line) async {
        do {
            _ = try await request.value
            XCTFail("expected a cancellation", line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", line: line)
        }
    }

    private func expectNoAnswer(_ request: Request, line: UInt = #line) async {
        do {
            _ = try await request.value
            XCTFail("expected a failure", line: line)
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .localModel("gated: no answer within the deadline"), line: line)
        }
    }

    // MARK: - Order

    func testADictationStopsASavedRunAndGoesNextOnceTheCallReturns() async throws {
        let saved = ask(saved: true)
        try await eventually("saved run starts") { await model.names == ["saved"] }
        let dictation = ask(saved: false)
        try await eventually("saved run told to stop") { await model.toldToStop(0) }
        try await eventually("dictation parked") { await turn.waitingCount == 1 }
        // Told to stop is not stopped: the native session is still in use.
        var names = await model.names
        XCTAssertEqual(names, ["saved"])

        await model.finish(0, .cancelled)
        try await eventually("dictation runs") { await model.names == ["saved", "dictation"] }
        await model.finish(1)
        let heard = try await dictation.value
        XCTAssertEqual(heard.text, "dictation words")

        try await eventually("saved run starts again") { await model.calls.count == 3 }
        await model.finish(2)
        let recovered = try await saved.value
        XCTAssertEqual(recovered, EngineTranscript(text: "saved words"))
        names = await model.names
        XCTAssertEqual(names, ["saved", "dictation", "saved"])
        let calls = await model.calls
        XCTAssertGreaterThan(calls[2].until, calls[0].until, "the second run needs its own deadline")
        let peak = await model.peak
        XCTAssertEqual(peak, 1)
    }

    func testASavedRunWaitsForEveryDictationAndKeepsTheirOrder() async throws {
        let first = ask(saved: false)
        try await eventually("first dictation runs") { await model.names == ["dictation"] }
        let saved = ask(saved: true)
        try await eventually("saved run parked") { await turn.waitingCount == 1 }
        let second = ask(saved: false)
        try await eventually("second dictation parked") { await turn.waitingCount == 2 }

        await model.finish(0)
        _ = try await first.value
        try await eventually("second dictation overtakes") { await model.names == ["dictation", "dictation"] }
        await model.finish(1)
        _ = try await second.value
        try await eventually("saved run starts") { await model.names == ["dictation", "dictation", "saved"] }
        await model.finish(2)
        _ = try await saved.value
        let stopped = await model.toldToStop(0)
        XCTAssertFalse(stopped, "one dictation never stops another")
        let peak = await model.peak
        XCTAssertEqual(peak, 1)
    }

    func testTheTwoRuntimesDoNotWaitForEachOther() async throws {
        let saved = ask(saved: true)
        try await eventually("saved run starts") { await model.calls.count == 1 }
        let dictation = ask(saved: false, on: LocalTurn())
        try await eventually("the other runtime runs") { await model.calls.count == 2 }
        await model.finish(1)
        _ = try await dictation.value
        let stopped = await model.toldToStop(0)
        XCTAssertFalse(stopped)
        await model.finish(0)
        _ = try await saved.value
    }

    // MARK: - What a run that gave way returned

    func testAnAnswerThatWasAlreadyCompleteIsKept() async throws {
        let saved = ask(saved: true)
        try await eventually("saved run starts") { await model.calls.count == 1 }
        let dictation = ask(saved: false)
        try await eventually("saved run told to stop") { await model.toldToStop(0) }
        await model.finish(0, .complete)
        let heard = try await saved.value
        XCTAssertEqual(heard, EngineTranscript(text: "saved words"))
        try await eventually("dictation runs") { await model.calls.count == 2 }
        await model.finish(1)
        _ = try await dictation.value
        let names = await model.names
        XCTAssertEqual(names, ["saved", "dictation"])
    }

    func testTheWordsOfAnInterruptedRunAreNotTheAnswer() async throws {
        let saved = ask(saved: true)
        try await eventually("saved run starts") { await model.calls.count == 1 }
        let dictation = ask(saved: false)
        try await eventually("saved run told to stop") { await model.toldToStop(0) }
        await model.finish(0, .partial)
        try await eventually("dictation runs") { await model.calls.count == 2 }
        await model.finish(1)
        _ = try await dictation.value
        try await eventually("saved run starts again") { await model.calls.count == 3 }
        await model.finish(2)
        let heard = try await saved.value
        XCTAssertFalse(heard.isPartial)
    }

    func testAPartialAnswerNobodyInterruptedStands() async throws {
        let saved = ask(saved: true)
        try await eventually("saved run starts") { await model.calls.count == 1 }
        await model.finish(0, .partial)
        let heard = try await saved.value
        XCTAssertTrue(heard.isPartial)
        let calls = await model.calls.count
        XCTAssertEqual(calls, 1)
    }

    // MARK: - Cancellation

    func testEscWhileWaitingNeverEntersTheModel() async throws {
        let saved = ask(saved: true)
        try await eventually("saved run starts") { await model.calls.count == 1 }
        let dictation = ask(saved: false)
        try await eventually("dictation parked") { await turn.waitingCount == 1 }
        dictation.cancel()
        await expectCancelled(dictation)
        try await eventually("dictation gone") { await turn.waitingCount == 0 }
        await model.finish(0, .cancelled)
        try await eventually("saved run starts again") { await model.names == ["saved", "saved"] }
        await model.finish(1)
        _ = try await saved.value
    }

    func testASavedRunItsOwnCallerCancelledIsNotRestarted() async throws {
        let saved = ask(saved: true)
        try await eventually("saved run starts") { await model.calls.count == 1 }
        let dictation = ask(saved: false)
        try await eventually("saved run told to stop") { await model.toldToStop(0) }
        saved.cancel()
        await expectCancelled(saved)
        await model.finish(0, .cancelled)
        try await eventually("dictation runs") { await model.calls.count == 2 }
        await model.finish(1)
        _ = try await dictation.value
        let (names, parked) = await (model.names, turn.waitingCount)
        XCTAssertEqual(names, ["saved", "dictation"])
        XCTAssertEqual(parked, 0)
    }

    // MARK: - A call that will not return

    func testSavedAdmissionChargesOnlyWaitingAcrossRepeatedPreemption() async throws {
        let time = AdmissionTime()
        let turn = LocalTurn(admission: time.clock)
        let saved = ask(saved: true, on: turn)
        for index in 0..<2 {
            try await eventually("saved run starts") { await model.calls.count == 2 * index + 1 }
            // Hundreds of seconds inside the runtime spend no waiting budget.
            await time.advance(to: 500 * (index + 1))
            let foreground = ask(saved: false, on: turn)
            try await eventually("saved run stopped") { await model.toldToStop(2 * index) }
            await model.finish(2 * index, .cancelled)
            try await eventually("saved admission armed") { await time.deadlines.count == index + 1 }
            let deadlines = await time.deadlines
            XCTAssertEqual(deadlines.last, index == 0 ? .seconds(560) : .seconds(1040))
            if index == 0 {
                await time.advance(to: 520)
            } else {
                await time.advance(to: 1040, deliver: true)
                try await eventually("saved request withdrawn") { await turn.waitingCount == 0 }
                do {
                    _ = try await saved.value
                    XCTFail("admission outlived its budget")
                } catch {
                    XCTAssertTrue(error is LocalTurn.AdmissionExpired, "\(error)")
                }
            }
            try await eventually("dictation starts") { await model.calls.count == 2 * index + 2 }
            await model.finish(2 * index + 1)
            _ = try await foreground.value
        }
        let names = await model.names
        XCTAssertEqual(names, ["saved", "dictation", "saved", "dictation"])
    }

    func testCancellationAndExpiryBeforeEntryLeaveTheTurnAvailable() async throws {
        for cancel in [false, true] {
            let time = AdmissionTime()
            let turn = LocalTurn(admission: time.clock)
            let start = await model.calls.count
            let owner = ask(saved: false, on: turn)
            try await eventually("dictation runs") { await model.calls.count > start }
            let saved = ask(saved: true, on: turn)
            try await eventually("saved admission armed") { await time.deadlines.count == 1 }
            if cancel {
                saved.cancel()
                await expectCancelled(saved)
            } else {
                await time.advance(to: 60) // grant first, before timer delivery
            }
            await model.finish(start)
            _ = try await owner.value
            if !cancel {
                do {
                    _ = try await saved.value
                    XCTFail("entered on an expired grant")
                } catch {
                    XCTAssertTrue(error is LocalTurn.AdmissionExpired, "\(error)")
                }
            }
            let next = ask(saved: false, on: turn)
            try await eventually("next dictation enters") { await model.calls.count == start + 2 }
            await time.advance(to: 60, deliver: true)
            await model.finish(start + 1)
            _ = try await next.value
            let names = await model.names
            XCTAssertTrue(names.allSatisfy { $0 == "dictation" })
        }
    }

    func testACallThatOutlivesItsDeadlineStillHoldsTheModel() async throws {
        let time = AdmissionTime()
        let turn = LocalTurn(admission: time.clock)
        let first = ask(saved: false, on: turn, within: 0.05)
        try await eventually("first dictation runs") { await model.calls.count == 1 }
        await expectNoAnswer(first)
        // The request is over. The native call is not.
        let saved = ask(saved: true, on: turn)
        try await eventually("saved admission armed") { await time.deadlines.count == 1 }
        await time.advance(to: 60, deliver: true)
        try await eventually("saved waiter released") { await turn.waitingCount == 0 }
        do {
            _ = try await saved.value
            XCTFail("saved recording overlapped the stalled call")
        } catch {
            XCTAssertTrue(error is LocalTurn.AdmissionExpired, "\(error)")
        }
        let second = ask(saved: false, on: turn)
        try await eventually("second dictation parked") { await turn.waitingCount == 1 }
        let inside = await model.names
        XCTAssertEqual(inside, ["dictation"])
        await model.finish(0, .cancelled)
        try await eventually("second dictation runs") { await model.calls.count == 2 }
        await model.finish(1)
        let heard = try await second.value
        XCTAssertEqual(heard.text, "dictation words")
        let peak = await model.peak
        XCTAssertEqual(peak, 1)
    }

    func testAStalledCallFailsTheDictationOnTimeWithNothingLeftInTheQueue() async throws {
        let saved = ask(saved: true)
        try await eventually("saved run starts") { await model.calls.count == 1 }
        // Through the service, where a second attempt would be made.
        let service = EngineTranscriptionService(engine: GatedEngine(turn: turn, model: model, limit: 0.05))
        do {
            _ = try await service.transcribe(audioURL: caf, durationSeconds: 5, context: DictationContext())
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .localModel("gated: no answer within the deadline"))
        }
        try await eventually("dictation gone") { await turn.waitingCount == 0 }
        await model.finish(0, .cancelled)
        try await eventually("saved run starts again") { await model.names == ["saved", "saved"] }
        await model.finish(1)
        _ = try await saved.value
    }

    // MARK: - Loading ahead

    func testLoadingAheadIsSkippedWhileTheModelIsBusy() async throws {
        let saved = ask(saved: true)
        try await eventually("saved run starts") { await model.calls.count == 1 }
        await turn.warmUp { XCTFail("queued a load behind a run") }
        let stopped = await model.toldToStop(0)
        XCTAssertFalse(stopped, "a key press alone must not cost background work")
        await model.finish(0)
        _ = try await saved.value
    }

    func testADictationWaitsForALoadThatHasStarted() async throws {
        let (loaded, finishLoading) = AsyncStream<Void>.makeStream()
        let (started, didStart) = AsyncStream<Void>.makeStream()
        let turn = turn
        let warming = Task {
            await turn.warmUp {
                didStart.finish()
                for await _ in loaded {}
            }
        }
        for await _ in started {}
        let dictation = ask(saved: false)
        try await eventually("dictation parked") { await turn.waitingCount == 1 }
        finishLoading.finish()
        await warming.value
        try await eventually("dictation runs") { await model.calls.count == 1 }
        await model.finish(0)
        _ = try await dictation.value
    }
}

// MARK: - The two engines that ship

/// Model files of the right size and nothing in them. Reaching the runtime
/// fails to load, which tells an engine that got its turn from one that did not.
@MainActor
final class LocalTurnEngineTests: RetryFixture {
    private let model = GatedModel()

    private func hollow(_ url: URL, bytes: Int64) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(bytes))
        try file.close()
    }

    private func recording() throws -> URL {
        let silence = try AppleSpeechTests.writeSilentCAF()
        let url = root.appendingPathComponent("audio.caf")
        try FileManager.default.moveItem(at: silence, to: url)
        return url
    }

    /// Both rules, for one engine: a dictation stops a saved run and is held to
    /// its own deadline, and a parked saved run looks again before it starts.
    private func check(_ engine: any TranscriptionEngine, on turn: LocalTurn,
                       provider: SettingsStore.TranscriptionProvider, line: UInt = #line) async throws {
        XCTAssertTrue(engine.handlesRequestRetries, "a run that never answered must not be sent twice", line: line)
        let caf = try recording()
        var context = DictationContext()
        context.select(provider)
        var savedContext = context
        savedContext.isSaved = true
        savedContext.wasAskedForAgain = true
        let gated = GatedEngine(turn: turn, model: model)

        let blocker = Task { [savedContext] in
            try await gated.forRequest(context: savedContext).transcript(cafURL: caf, keywords: [], deadline: 60)
        }
        try await eventually("blocker runs") { await model.calls.count == 1 }
        do {
            _ = try await engine.forRequest(context: context).transcript(cafURL: caf, keywords: [], deadline: 0.2)
            XCTFail("expected a failure", line: line)
        } catch TranscriptionError.localModel(let why) {
            XCTAssertTrue(why.hasSuffix("no answer within the deadline"), why, line: line)
        }
        try await eventually("saved run told to stop") { await model.toldToStop(0) }
        try await eventually("dictation gone") { await turn.waitingCount == 0 }
        // Complete, so the blocker answers rather than starting again.
        await model.finish(0)
        _ = try await blocker.value

        let busy = Task { [context] in
            try await gated.forRequest(context: context).transcript(cafURL: caf, keywords: [], deadline: 60)
        }
        try await eventually("dictation runs") { await model.calls.count == 2 }
        let saved = Task { [savedContext] in
            try await engine.forRequest(context: savedContext).transcript(cafURL: caf, keywords: [], deadline: 60)
        }
        try await eventually("saved run parked") { await turn.waitingCount == 1 }
        try FileManager.default.removeItem(at: caf)
        await model.finish(1)
        _ = try await busy.value
        do {
            _ = try await saved.value
            XCTFail("decoded a deleted recording", line: line)
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoSuchFile, line: line)
        }
    }

    #if JOT_GGUF
    func testGGUFTakesTurns() async throws {
        let artifact = try XCTUnwrap(GGUFCatalog.all.first)
        try hollow(GGUFCatalog.fileURL(artifact), bytes: artifact.bytes)
        try await check(GGUFEngine(artifact: { artifact }), on: GGUFRuntime.turn, provider: .gguf)
    }

    func testACancelledGGUFRequestNeverSwapsTheModel() async throws {
        let artifact = try XCTUnwrap(GGUFCatalog.all.first)
        try hollow(GGUFCatalog.fileURL(artifact), bytes: artifact.bytes)
        let request = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await GGUFRuntime.shared.transcribe(
                samples: [0], artifact: artifact, vocabulary: [], until: .now + .seconds(60)
            )
        }
        do {
            _ = try await request.value
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "loaded first: \(error)")
        }
    }
    #endif

    #if JOT_TINYASR
    func testTinyASRTakesTurns() async throws {
        let kept = UserDefaults.standard.object(forKey: "tinyASRSelection")
        defer { UserDefaults.standard.set(kept, forKey: "tinyASRSelection") }
        let selection = try XCTUnwrap(TinyASRSelection(packID: "en-ru-uk", language: "en"))
        SettingsStore().setTinyASRSelection(selection)
        for file in [selection.pack.model, selection.pack.vad] {
            try hollow(file.fileURL, bytes: file.expanded.bytes)
        }
        let receipt = selection.pack.receiptURL
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(selection.pack.receipt).write(to: receipt)
        XCTAssertTrue(TinyASRCatalog.isInstalled(selection.pack))
        try await check(TinyASREngine(selection: selection), on: TinyASRRuntime.turn, provider: .tinyASR)
    }
    #endif
}
