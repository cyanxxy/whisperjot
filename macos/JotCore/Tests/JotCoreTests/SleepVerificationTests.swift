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

private enum SleepPath: CaseIterable, Sendable {
    case batch, live, fallback, offline
}

private actor WakeGate: TranscriptionServicing, LiveTranscribing {
    // AsyncStream.makeStream, Swift reference, checked 2026-12-26.
    // Buffer a wake if it occurs before the simulated service responds.
    private let (wake, resume) = AsyncStream<Void>.makeStream()
    private let path: SleepPath
    private let expected: [Float]
    nonisolated let bytes = Mutex(Data())
    nonisolated let partials = AsyncStream<String> { $0.finish() }
    private(set) var batch = 0
    private(set) var finishes = 0
    private(set) var waiting = false

    init(_ path: SleepPath, samples: [Int16]) {
        self.path = path
        expected = samples.map { Float($0) / 32_768 }
    }

    nonisolated func enqueue(_ pcm: Data) { bytes.withLock { $0.append(pcm) } }
    func begin() async throws {}
    func abort() async { resume.finish() }
    func release() { resume.yield(()); resume.finish() }

    private func answer() async -> TranscriptionResult {
        waiting = true
        for await _ in wake { break }
        return TranscriptionResult(rawTranscript: "words", cleanedTranscript: "words", modelID: "fixture")
    }

    func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
        finishes += 1
        XCTAssertEqual(framesWritten, Int64(expected.count))
        return path == .fallback ? nil : await answer()
    }

    func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        batch += 1
        XCTAssertTrue(try GGUFEngine.samples(of: audioURL).elementsEqual(expected))
        if path == .offline { throw TranscriptionError.offline }
        return await answer()
    }
}

@MainActor
final class SleepVerificationTests: RetryFixture {
    private enum Destination: CaseIterable { case original, changed, secure }
    @MainActor private final class Desktop {
        var front = DictationContext(targetPID: 41)
        var secure = false
    }

    func testWakeDuringStopStillRoutesOnlyToHistory() async throws {
        let capture = DictationCoordinatorTests.FakeCapture()
        let insertion = DictationCoordinatorTests.FakeInserter()
        let db = try XCTUnwrap(store)
        let service = try XCTUnwrap(stub)
        let queue = RetryQueue(store: db, transcription: service, isOnline: { true },
                               audioRetentionDays: { 0 }, currentProvider: { .gemini })
        let c = DictationCoordinator(audioFactory: { capture }, transcription: service, insertion: insertion,
                                     noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false })
        c.retryQueue = queue
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        XCTAssertTrue(c.handle(.begin))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !capture.started && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(capture.started)
        let folder = try XCTUnwrap(c.activeSessionFolder)
        try Data(repeating: 1, count: 32_000).write(to: FileLayout.audioCAF(in: folder))
        c.handle(.finalize)
        c.prepareForSleep()
        c.didWake()
        while SessionMeta.read(from: folder)?.status != .recovered && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertEqual(c.state, .done(.queuedForRetry))
        XCTAssertEqual(SessionMeta.read(from: folder)?.status, .recovered)
        XCTAssertEqual(service.callCount, 1)
        XCTAssertNil(insertion.insertedText)
    }

    func testSleepQueuesInsteadOfInsertingAtWake() async throws {
        try await check(sleep: true)
    }

    func testOrdinaryReleaseStillUsesTheCurrentDestination() async throws {
        try await check(sleep: false)
    }

    private func check(sleep: Bool) async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["JOT_VERIFY"] != "1", "Run scripts/verify.sh for the compiled app observer")
        let rows = try XCTUnwrap(env["JOT_SLEEP_RULE"]).split(separator: "\n")
        XCTAssertEqual(rows.count, 49)
        for locked in [false, true] {
            let phase = locked ? "locked" : "held"
            let rule = try XCTUnwrap(rows.first { $0.hasPrefix("\(phase) \(phase) ") }?.split(separator: " ").last)
            for path in SleepPath.allCases {
                for destination in Destination.allCases {
                    try await replay(path, locked, destination, sleep ? String(rule) : "finalize", sleep: sleep)
                }
            }
        }
    }

    private func replay(_ path: SleepPath, _ locked: Bool, _ destination: Destination, _ action: String, sleep: Bool) async throws {
        let trace = "sleep=\(sleep), \(path), locked=\(locked), after=\(destination)"
        let input = Speech.samples(seconds: 1)
        let microphones = ScriptedMicrophones([.speaking(input)])
        let gate = WakeGate(path, samples: input)
        let desktop = Desktop()
        let original = desktop.front
        var targets = [Int32]()
        var returns = 0
        let insertion = InsertionCoordinator(
            paster: PasteInserter(pasteboard: FakePasteboard(), restoreDelay: 1, waitsForRead: { true }) {
                XCTFail("Unexpected paste in \(trace)")
                return false
            },
            axInsert: { text, target in
                XCTAssertEqual(text, "words")
                targets.append(target.targetPID ?? -1)
                return .landed
            },
            isSecureInputActive: { desktop.secure }, frontmostApp: { desktop.front }, canPostKeystrokes: { true },
            submits: { true }, submitDelay: .zero, postReturn: { returns += 1; return true }
        )
        let c = DictationCoordinator(
            audioFactory: { AudioCaptureEngine(makeGraph: { microphones.next() }) },
            transcription: gate, insertion: insertion, contextProvider: { original },
            noiseHandlingEnabled: { false }, currentProvider: { .gemini },
            couldHaveBeenSaid: { _ in true }, secureInputActive: { false },
            makeLiveSession: { _, _ in path == .live || path == .fallback ? gate : nil }
        )
        let db = try XCTUnwrap(store)
        let queue = RetryQueue(store: db, transcription: gate, isOnline: { true },
                               audioRetentionDays: { 0 }, currentProvider: { .gemini })
        c.retryQueue = queue
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        XCTAssertTrue(c.handle(.begin), trace)
        let folder = try XCTUnwrap(c.activeSessionFolder)
        let deadline = Date().addingTimeInterval(6)
        while !microphones.finished && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(microphones.finished, trace)
        if locked { c.handle(.lockIn) }
        XCTAssertEqual(c.state, .recording(locked: locked), trace)
        switch action {
        case "sleep": c.prepareForSleep()
        case "finalize": c.handle(.finalize)
        case "cancel": c.handle(.cancel)
        default:
            await c.prepareForTermination()
            return XCTFail("Review sleep handler: \(action) in \(trace)")
        }
        while !c.state.isTerminal && Date() < deadline {
            if await gate.waiting { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let before = try XCTUnwrap(SessionMeta.read(from: folder))
        if sleep {
            XCTAssertEqual(before.status, .queuedForRetry, trace)
            XCTAssertTrue(c.queuedForSleep, trace)
            await queue.drain()
        }
        let requests = await gate.batch
        let finishes = await gate.finishes
        if !sleep {
            XCTAssertEqual(requests, path == .live ? 0 : 1, trace)
            XCTAssertEqual(finishes, path == .live || path == .fallback ? 1 : 0, trace)
        }
        if finishes > 0 {
            XCTAssertEqual(gate.bytes.withLock { $0 }, input.withUnsafeBytes { Data($0) }, trace)
        }
        XCTAssertTrue(targets.isEmpty, trace)
        // The sound is already closed and saved. Release the reply only
        // after changing the frontmost target or simulating secure input.
        if destination == .changed { desktop.front = DictationContext(targetPID: 42) }
        desktop.secure = destination == .secure
        await gate.release()
        if sleep {
            c.didWake()
            c.didWake()
            while Date() < deadline {
                let meta = SessionMeta.read(from: folder)
                let attempts = await gate.batch
                if meta?.status == .recovered || (path == .offline && attempts > 0) { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            let calls = await gate.batch
            XCTAssertEqual(calls, 1, trace)
            XCTAssertEqual(finishes, 0, trace)
        }
        while !c.state.isTerminal && Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(c.state.isTerminal, trace)
        let audio = try GGUFEngine.samples(of: FileLayout.audioCAF(in: folder))
        XCTAssertTrue(audio.elementsEqual(input.map { Float($0) / 32_768 }), trace)
        db.reindex()
        let row = try XCTUnwrap(db.records().first)
        if row.status == "queuedForRetry" {
            XCTAssertEqual(c.state, .done(.queuedForRetry), trace)
            XCTAssertEqual(path, .offline, trace)
            XCTAssertTrue(targets.isEmpty)
            XCTAssertEqual(returns, 0)
        } else {
            if sleep { XCTAssertEqual(row.status, "recovered", trace) }
            XCTAssertEqual(row.rawTranscript, "words", trace)
            XCTAssertNotEqual(path, .offline, trace)
        }
        if sleep {
            XCTAssertTrue(requests == 0 && targets.isEmpty && returns == 0,
                          "\(trace), before wake=\(before.status), batch=\(requests), targets=\(targets), Return=\(returns), saved=\(row.status)")
        } else if path != .offline {
            XCTAssertEqual(targets, destination == .secure ? [] : destination == .changed ? [42] : [41], trace)
            XCTAssertEqual(returns, destination == .original ? 1 : 0, trace)
            XCTAssertEqual(row.status, destination == .secure ? "heldSecure" : "inserted", trace)
        }
        XCTAssertTrue(db.deleteAll(removeFolders: true))
    }
}
