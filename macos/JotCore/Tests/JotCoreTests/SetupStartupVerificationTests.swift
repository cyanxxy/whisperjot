// Copyright 2026 Mansour Damanpak
// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import JotCore

@MainActor
final class SetupStartupVerificationTests: RetryFixture {
    func testOnlyNewGrantsOrExplicitRepairsCanRestartTheShortcut() {
        let start = ContinuousClock.now
        var checks = 0
        for step in [OnboardingStep.welcome, .accessibility, .tryIt, .done] {
            for scope in [AccessibilityTrust.Grant.none, .someApps, .allApps] {
                for microphone in [false, true] {
                    for posting in [false, true] {
                        for tap in [EventTapEngine.State.stopped, .permissionDenied, .running] {
                            var repair = OnboardingPolicy.ShortcutRepair()
                            let active = tap == .running
                            let allowed = OnboardingPolicy.canEnableShortcut(accessibility: scope, microphoneAuthorized: microphone)
                            let observed = repair.observe(from: step, current: step, atRest: true,
                                                          active: active, authorized: allowed, canPost: posting, now: start)
                            let expected: OnboardingPolicy.ShortcutRepair.Action = if active && !allowed {
                                .stop
                            } else if step != .welcome && !active && allowed {
                                .start
                            } else {
                                .none
                            }
                            XCTAssertEqual(observed, expected)
                            checks += 1
                        }
                    }
                }
            }
        }
        XCTAssertEqual(checks, 144)
        for screen in [OnboardingStep.accessibility, .tryIt, .done] {
            for microphoneFirst in [false, true] {
                var repair = OnboardingPolicy.ShortcutRepair()
                let first = OnboardingPolicy.canEnableShortcut(accessibility: microphoneFirst ? .none : .someApps,
                                                              microphoneAuthorized: microphoneFirst)
                XCTAssertEqual(repair.observe(from: screen, current: screen, atRest: true, active: false,
                                              authorized: first, canPost: false, now: start), .none)
                let grant = start + .seconds(60)
                XCTAssertFalse(repair.isStarting(at: grant))
                func observe(_ post: Bool, after seconds: Int, retry: Bool = false) -> OnboardingPolicy.ShortcutRepair.Action {
                    repair.observe(from: screen, current: screen, atRest: true, active: false,
                                   authorized: true, canPost: post, retry: retry, now: grant + .seconds(seconds))
                }
                XCTAssertEqual(observe(false, after: 0), .start)
                XCTAssertTrue(repair.isStarting(at: grant + .milliseconds(1999)))
                XCTAssertEqual(observe(false, after: 2), .none)
                XCTAssertFalse(repair.isStarting(at: grant + .seconds(2)))
                XCTAssertEqual(observe(true, after: 4), .start)
                XCTAssertTrue(repair.isStarting(at: grant + .seconds(5)))
                XCTAssertEqual(observe(true, after: 6), .none)
                XCTAssertEqual(observe(true, after: 7, retry: true), .start)
                XCTAssertEqual(repair.observe(from: screen, current: .welcome, atRest: true, active: false,
                                              authorized: true, canPost: true, retry: true), .none)
                XCTAssertEqual(repair.observe(from: screen, current: screen, atRest: false, active: true,
                                              authorized: false, canPost: false), .none)
                XCTAssertEqual(repair.observe(from: screen, current: screen, atRest: true, active: true,
                                              authorized: false, canPost: false), .stop)
                XCTAssertEqual(observe(true, after: 10), .start)
            }
        }
    }

    func testPracticeMatchesOnlyTheCurrentAttemptAndItsOwnHint() throws {
        let own = "test.setup"
        let db = try XCTUnwrap(store)
        let attempt = PracticeAttempt(appID: own) { try db.record(id: $0) }
        var first = SessionMeta(id: UUID(), startedAt: clock, status: .inserted)
        first.targetAppBundleID = own
        first.rawTranscript = "um first"
        first.cleanedTranscript = "First."
        first.errorCode = SessionMeta.partialTranscriptCode
        var next = first
        next.id = UUID()
        next.rawTranscript = "Second."
        next.cleanedTranscript = "Second."
        next.errorCode = nil
        let a = root.appendingPathComponent("first"), b = root.appendingPathComponent("second")
        attempt.started(id: first.id, target: own)
        attempt.reset()
        db.upsert(meta: first, folder: a)
        XCTAssertNil(attempt.update(field: "First."))
        attempt.started(id: first.id, target: "test.other")
        XCTAssertNil(attempt.update(field: "First."))
        attempt.started(id: first.id, target: own)
        XCTAssertNil(attempt.update(field: ""))
        XCTAssertTrue(attempt.stillUnplaced(first.id))
        attempt.started(id: next.id, target: own)
        XCTAssertFalse(attempt.stillUnplaced(first.id))
        XCTAssertNil(attempt.update(field: "First."))
        XCTAssertNil(attempt.update(field: "Second."))
        db.upsert(meta: next, folder: b)
        XCTAssertEqual(attempt.update(field: "Second."), .landed(heard: nil, written: "Second.", isPartial: false))
        XCTAssertNil(attempt.update(field: "Second."), "a repeated notification must not celebrate twice")
        attempt.reset()
        attempt.started(id: first.id, target: own)
        XCTAssertNil(attempt.update(field: "other words"))
        XCTAssertEqual(attempt.update(field: "First."), .landed(heard: "um first", written: "First.", isPartial: true))
        XCTAssertFalse(attempt.stillUnplaced(first.id))
        attempt.reset()
        attempt.started(id: first.id, target: own)
        XCTAssertNil(attempt.update(field: ""))
        attempt.reset()
        XCTAssertFalse(attempt.stillUnplaced(first.id))
        XCTAssertNil(attempt.update(field: "First."))
        attempt.started(id: next.id, target: own)
        next.status = .failed
        next.errorCode = "auth"
        db.upsert(meta: next, folder: b)
        guard case .trouble(_, true) = attempt.update(field: "") else { return XCTFail("show a service repair") }
        next.status = .recovered
        db.upsert(meta: next, folder: b)
        guard case .trouble(_, false) = attempt.update(field: "Second.") else { return XCTFail("recovery is not insertion") }
        attempt.leave()
        attempt.started(id: next.id, target: own)
        XCTAssertNil(attempt.update(field: "Second."))
    }

    func testShortcutAfterARevokedPressAndPracticeRecognitionAcrossClockChanges() async throws {
        for (start, handsFree) in [(10.750, false), (11.125, true), (8.250, false)] {
            try await replay(start: start, handsFree: handsFree)
        }
    }

    private func queued(_ engine: EventTapEngine, _ trigger: () -> Void) async throws -> EventTapEngine.PendingIntent {
        let (events, sink) = AsyncStream<EventTapEngine.PendingIntent>.makeStream()
        engine.onIntent = { sink.yield($0) }
        trigger()
        engine.onIntent = nil
        sink.finish()
        var delivered = [EventTapEngine.PendingIntent]()
        for await event in events { delivered.append(event) }
        XCTAssertEqual(delivered.count, 1)
        return try XCTUnwrap(delivered.first)
    }

    private func replay(start: TimeInterval, handsFree: Bool) async throws {
        let db = try XCTUnwrap(store)
        let own = "test.setup"
        let probe = PracticeAttempt(appID: own) { try db.record(id: $0) }
        let input = Speech.samples(seconds: 1)
        let mic = ScriptedMicrophone(.speaking(input))
        let service = PracticeService()
        let insertion = DictationCoordinatorTests.FakeInserter()
        let engine = EventTapEngine()
        defer { engine.stop() }
        var opened = 0, delivered = 0
        let coordinator = DictationCoordinator(
            audioFactory: { opened += 1; return AudioCaptureEngine(makeGraph: { mic }) },
            transcription: service, insertion: insertion,
            contextProvider: { DictationContext(targetAppBundleID: own) },
            now: { Date(timeIntervalSince1970: start) },
            noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false }
        )
        coordinator.onSessionBegan = { [weak probe] in probe?.started(id: $0, target: $1) }
        coordinator.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        coordinator.onHotkeyState = { engine.updateSession(cancelPress: $0, endedPress: $1) }
        let testInput = ScriptedMicrophone(.speaking([Int16](repeating: 600, count: 7 * 1600)))
        var blocked = false
        let meter = MicrophoneCheck(
            makeGraph: { testInput }, devices: { [.init(id: 1, name: "test")] },
            current: { 1 }, select: { _ in false }, canStart: { coordinator.state.isAtRest },
            onActivity: { active in
                if !active { XCTAssertFalse(testInput.isRunning) }
                blocked = active
            }, pause: { _ in XCTFail("unexpected route change") }
        )
        meter.start()
        XCTAssertTrue(blocked)
        let meterDeadline = ContinuousClock.now + .seconds(3)
        while meter.isActive && ContinuousClock.now < meterDeadline { await Task.yield() }
        XCTAssertEqual(meter.phase, .heard)
        guard !blocked else { return XCTFail("completed setup meter blocked a new recording") }
        defer { meter.stop() }
        let old = engine.simulateStart()
        let revoked = try await queued(engine) {
            _ = engine.flagsChanged(keyCode: 63, flags: .maskSecondaryFn, at: 0, generation: old)
            engine.stop()
        }
        probe.reset()
        _ = try makeRow(.inserted, transcript: "unrelated future record", age: -100)
        var repair = OnboardingPolicy.ShortcutRepair()
        XCTAssertEqual(repair.observe(from: .tryIt, current: .tryIt, atRest: true,
                                      active: false, authorized: false, canPost: false), .none)
        guard repair.observe(from: .tryIt, current: .tryIt, atRest: true,
                             active: false, authorized: true, canPost: true) == .start else {
            return XCTFail("late grant did not enable the shortcut")
        }
        let current = engine.simulateStart()
        if engine.accepts(revoked) { coordinator.handle(revoked.intent, press: revoked.press) }
        XCTAssertEqual(opened, 0)
        XCTAssertTrue(coordinator.state.isAtRest)

        if handsFree {
            XCTAssertTrue(coordinator.handle(.begin))
            coordinator.handle(.lockIn)
        } else {
            let fresh = try await queued(engine) {
                _ = engine.flagsChanged(keyCode: 63, flags: .maskSecondaryFn, at: 1, generation: current)
            }
            guard engine.accepts(fresh) else { return XCTFail("lost first new press") }
            XCTAssertTrue(coordinator.handle(fresh.intent, press: fresh.press))
        }
        let folder = try XCTUnwrap(coordinator.activeSessionFolder)
        let deadline = ContinuousClock.now + .seconds(5)
        while !mic.finished && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(mic.finished)
        XCTAssertEqual(coordinator.state, .recording(locked: handsFree))
        if handsFree {
            coordinator.handle(.finalize)
        } else {
            let release = try await queued(engine) {
                _ = engine.flagsChanged(keyCode: 63, flags: [], at: 2, generation: current)
            }
            guard engine.accepts(release) else { return XCTFail("lost new release") }
            XCTAssertTrue(coordinator.handle(release.intent, press: release.press))
        }
        insertion.during = { delivered += 1 }
        while await service.calls == 0 && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(delivered, 0)
        XCTAssertNil(probe.update(field: "Words."))
        await service.release()
        while !coordinator.state.isTerminal && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(coordinator.state, .done(.inserted))
        let sent = await service.sent
        XCTAssertTrue(sent.elementsEqual(input.map { Float($0) / 32_768 }))
        XCTAssertEqual(delivered, 1)
        let calls = await service.calls
        XCTAssertEqual(calls, 1)
        let meta = try XCTUnwrap(SessionMeta.read(from: folder))
        XCTAssertEqual(meta.status, .inserted)
        XCTAssertNotEqual(db.records(limit: 1).first?.id, meta.id.uuidString)
        let row = try XCTUnwrap(db.record(id: meta.id.uuidString))
        XCTAssertEqual(row.displayText, insertion.insertedText)
        let field = try XCTUnwrap(insertion.insertedText)
        XCTAssertEqual(probe.update(field: field), .landed(heard: nil, written: "Words.", isPartial: false))
        XCTAssertNil(probe.update(field: field))
    }
}

private actor PracticeService: TranscriptionServicing {
    private let (answers, resume) = AsyncStream<Void>.makeStream()
    private(set) var calls = 0
    private(set) var sent: [Float] = []

    func release() { resume.finish() }

    func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        calls += 1
        sent = try GGUFEngine.samples(of: audioURL)
        for await _ in answers { break }
        return TranscriptionResult(rawTranscript: "Words.", cleanedTranscript: "Words.", modelID: "test")
    }
}

extension EventTapEngine {
    func simulateStart() -> UInt64 {
        var owner: UInt64 = 0
        let ready = start(launch: { generation in
            owner = generation
            XCTAssertTrue(completeStart(generation: generation) { true })
        }, wait: { signal in XCTAssertEqual(signal.wait(timeout: .now()), .success) }, monitor: { _ in })
        XCTAssertTrue(ready)
        return owner
    }
}
