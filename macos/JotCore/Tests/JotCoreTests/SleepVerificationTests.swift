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
    private let partial: Bool
    private let pauseLiveFailure: Bool
    nonisolated let bytes = Mutex(Data())
    nonisolated let partials = AsyncStream<String> { $0.finish() }
    private(set) var batch = 0
    private(set) var finishes = 0
    private(set) var waiting = false

    init(_ path: SleepPath, samples: [Int16], partial: Bool = false, pauseLiveFailure: Bool = false) {
        self.path = path
        self.partial = partial
        self.pauseLiveFailure = pauseLiveFailure
        expected = samples.map { Float($0) / 32_768 }
    }

    nonisolated func enqueue(_ pcm: Data) { bytes.withLock { $0.append(pcm) } }
    func begin() async throws {}
    func abort() async { resume.finish() }
    func release() { resume.yield(()); resume.finish() }

    private func answer() async -> TranscriptionResult {
        waiting = true
        for await _ in wake { break }
        return TranscriptionResult(rawTranscript: "words", cleanedTranscript: "words", modelID: "fixture", isPartial: partial)
    }

    func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
        finishes += 1
        XCTAssertEqual(framesWritten, Int64(expected.count))
        if pauseLiveFailure { _ = await answer() }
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

    private func waitFor(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw TimeoutPolicy.DeadlineExceeded() }
            await Task.yield()
        }
    }

    func testReplyThatCrossesSleepOrQuitNeverReachesTheDesktop() async throws {
        for path in [SleepPath.live, .batch] {
            for partial in [false, true] {
                for interruption in ["sleep", "wake", "quit", "deleted"] {
                    let trace = "\(path) \(interruption) partial=\(partial)"
                    let input = Speech.samples(seconds: 1)
                    let microphones = ScriptedMicrophones([.speaking(input)])
                    let gate = WakeGate(path, samples: input, partial: partial)
                    let inserter = DictationCoordinatorTests.FakeInserter()
                    let coordinator = DictationCoordinator(
                        audioFactory: { AudioCaptureEngine(makeGraph: { microphones.next() }) },
                        transcription: gate, insertion: inserter,
                        noiseHandlingEnabled: { false }, currentProvider: { .gemini },
                        couldHaveBeenSaid: { _ in true }, secureInputActive: { false },
                        makeLiveSession: { _, _ in path == .live ? gate : nil }
                    )
                    let db = try XCTUnwrap(store)
                    coordinator.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
                    XCTAssertTrue(coordinator.handle(.begin))
                    let folder = try XCTUnwrap(coordinator.activeSessionFolder)
                    let id = try XCTUnwrap(SessionMeta.read(from: folder)).id.uuidString
                    try await waitFor { microphones.finished }
                    coordinator.handle(.finalize)
                    try await waitFor { await gate.waiting }
                    XCTAssertEqual(coordinator.state, .transcribing)
                    switch interruption {
                    case "deleted": XCTAssertTrue(db.delete(id: id, removeFolder: true))
                    case "quit": coordinator.beginTermination()
                    default:
                        coordinator.prepareForSleep()
                        if interruption == "wake" { coordinator.didWake(); coordinator.didWake() }
                    }
                    await gate.release()
                    try await waitFor { coordinator.state.isTerminal }
                    XCTAssertNil(inserter.insertedText, trace)
                    XCTAssertNil(coordinator.lastResult, trace)
                    let requests = await gate.batch
                    XCTAssertEqual(requests, path == .live ? 0 : 1, trace)
                    if interruption == "deleted" {
                        XCTAssertNil(try db.record(id: id), trace)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), trace)
                    } else {
                        db.reindex()
                        let row = try XCTUnwrap(db.record(id: id))
                        XCTAssertEqual(row.cleanedTranscript, "words", trace)
                        XCTAssertEqual(row.status, "recovered", trace)
                        XCTAssertEqual(try XCTUnwrap(SessionMeta.read(from: folder)).isPartial, partial)
                        XCTAssertTrue(FileLayout.hasAudio(in: folder))
                    }
                    XCTAssertTrue(db.deleteAll(removeFolders: true))
                }
            }
        }
    }

    func testSleepDuringUnusableLiveFinishDefersBatchUntilWake() async throws {
        let input = Speech.samples(seconds: 1)
        let microphones = ScriptedMicrophones([.speaking(input)])
        let gate = WakeGate(.fallback, samples: input, pauseLiveFailure: true)
        let insertion = DictationCoordinatorTests.FakeInserter()
        let db = try XCTUnwrap(store)
        let queue = RetryQueue(store: db, transcription: gate, isOnline: { true },
                               audioRetentionDays: { 0 }, currentProvider: { .gemini })
        let c = DictationCoordinator(
            audioFactory: { AudioCaptureEngine(makeGraph: { microphones.next() }) },
            transcription: gate, insertion: insertion, noiseHandlingEnabled: { false },
            currentProvider: { .gemini }, secureInputActive: { false }, makeLiveSession: { _, _ in gate }
        )
        c.retryQueue = queue
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        XCTAssertTrue(c.handle(.begin))
        let folder = try XCTUnwrap(c.activeSessionFolder)
        try await waitFor { microphones.finished }
        c.handle(.finalize)
        try await waitFor { await gate.waiting }
        c.prepareForSleep()
        await gate.release()
        try await waitFor { c.state.isTerminal }
        let before = await gate.batch
        XCTAssertEqual(before, 0)
        XCTAssertNil(insertion.insertedText)
        guard before == 0 else { return }
        c.didWake()
        c.didWake()
        try await waitFor { SessionMeta.read(from: folder)?.status == .recovered }
        let after = await gate.batch
        XCTAssertEqual(after, 1)
        XCTAssertNil(insertion.insertedText)
    }

    func testSleepingOwnerHoldsDrainsAndRejectsCaptureUntilWake() async throws {
        let row = try makeRow(.queuedForRetry, code: "offline")
        let queue = makeQueue()
        let capture = DictationCoordinatorTests.FakeCapture()
        let c = DictationCoordinator(audioFactory: { capture }, transcription: stub,
                                     insertion: DictationCoordinatorTests.FakeInserter(),
                                     currentProvider: { .gemini }, secureInputActive: { false })
        c.retryQueue = queue
        c.prepareForSleep()
        for trigger in RetryQueue.DrainTrigger.allCases { await queue.drain(trigger: trigger) }
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertFalse(c.handle(.begin))
        XCTAssertNil(c.activeSessionFolder)
        if case .busy = await c.pasteLast(in: .init()) {} else { XCTFail("Paste Last admitted during sleep") }
        c.didWake()
        try await waitFor { self.meta(row).status == .recovered }
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertTrue(c.handle(.begin))
        c.handle(.cancel)
        await c.prepareForTermination()
        _ = try makeRow(.queuedForRetry, code: "offline")
        c.didWake()
        await queue.drain()
        XCTAssertEqual(stub.callCount, 1)
    }

    func testInterruptedPasteLastNeverRestagesItsPromiseOrOverwritesANewerCopy() async throws {
        for quit in [false, true] {
            for waitAtAX in [false, true] {
                for otherCopy in [false, true] {
                    let board = FakePasteboard()
                    board.userCopy("original")
                    let capture = DictationCoordinatorTests.FakeCapture()
                    let endpoint = ScriptedTranscription()
                    endpoint.answerAll { _ in .init(rawTranscript: "three words here",
                                                      cleanedTranscript: "Three\nwords\there.", modelID: "test") }
                    var firstInsert = true
                    var posted = 0
                    var resumeAX: CheckedContinuation<Void, Never>?
                    let ladder = InsertionCoordinator(
                        paster: PasteInserter(pasteboard: board, restoreDelay: 30, waitsForRead: { true }) {
                            posted += 1
                            return true
                        },
                        axInsert: { _, _ in
                            if firstInsert { firstInsert = false; return .landed }
                            if waitAtAX { await withCheckedContinuation { resumeAX = $0 } }
                            return .notPossible
                        },
                        isSecureInputActive: { false }, frontmostApp: { .init(targetPID: 41) },
                        canPostKeystrokes: { true }
                    )
                    let c = DictationCoordinator(audioFactory: { capture }, transcription: endpoint, insertion: ladder,
                                                 currentProvider: { .gemini }, secureInputActive: { false })
                    XCTAssertTrue(c.handle(.begin))
                    try await waitFor { capture.started }
                    c.handle(.finalize)
                    try await waitFor { c.state == .done(.inserted) }
                    XCTAssertEqual(c.insertedWordCount, 3)
                    let paste = Task { await c.pasteLast(in: .init(targetPID: 41)) }
                    try await waitFor { waitAtAX ? resumeAX != nil : board.holdsUnreadPromise }
                    if otherCopy { board.userCopy("new copy") }
                    if quit { c.beginTermination() }
                    else { c.prepareForSleep(); c.didWake() }
                    resumeAX?.resume()
                    let result = await paste.value
                    guard case .delivered(.frontmostChanged) = result else {
                        return XCTFail("No app read the interrupted paste")
                    }
                    XCTAssertEqual(board.string, otherCopy ? "new copy" : "original")
                    XCTAssertEqual(posted, waitAtAX ? 0 : 1)
                    XCTAssertFalse(board.holdsUnreadPromise)
                }
            }
        }
    }

    func testLateInsertionReceiptCannotOverwriteAReplacementOrFutureSchema() async throws {
        for replacement in [true, false] {
            let capture = DictationCoordinatorTests.FakeCapture()
            let insertion = DictationCoordinatorTests.FakeInserter()
            let c = DictationCoordinator(audioFactory: { capture }, transcription: stub, insertion: insertion,
                                         currentProvider: { .gemini }, secureInputActive: { false })
            XCTAssertTrue(c.handle(.begin))
            let folder = try XCTUnwrap(c.activeSessionFolder)
            var other = try XCTUnwrap(SessionMeta.read(from: folder))
            if replacement { other.id = UUID() } else { other.schemaVersion = SessionMeta.currentSchemaVersion + 1 }
            other.status = .recovered
            other.rawTranscript = "other"
            other.cleanedTranscript = "Other."
            insertion.during = { XCTAssertTrue(other.write(to: folder)) }
            try await waitFor { capture.started }
            c.handle(.finalize)
            try await waitFor { c.state.isTerminal }
            XCTAssertEqual(SessionMeta.read(from: folder), other)
            XCTAssertNil(c.lastResult)
        }
    }

    func testReplyCannotOverwriteAReplacedOrUnrecognizedSession() async throws {
        for duringInsertion in [false, true] {
            for version in ["other", "future", "unknown", "different-layout"] {
                let capture = DictationCoordinatorTests.FakeCapture()
                let insertion = DictationCoordinatorTests.FakeInserter()
                let gate = WakeGate(.live, samples: Speech.samples(seconds: 1))
                let c = DictationCoordinator(audioFactory: { capture }, transcription: stub, insertion: insertion,
                                             currentProvider: { .gemini }, couldHaveBeenSaid: { _ in true },
                                             secureInputActive: { false }, makeLiveSession: { _, _ in gate })
                XCTAssertTrue(c.handle(.begin))
                let folder = try XCTUnwrap(c.activeSessionFolder)
                var other = try XCTUnwrap(SessionMeta.read(from: folder))
                if version == "other" { other.id = UUID() } else { other.schemaVersion = 2 }
                other.status = .recorded
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let json = String(decoding: try encoder.encode(other), as: UTF8.self)
                let updated = json.replacingOccurrences(of: "recorded", with: version == "unknown" ? "future-status" : "recorded")
                let data = Data((version == "different-layout" ? #"{"version":2,"state":"done"}"# : updated).utf8)
                let file = FileLayout.metaJSON(in: folder)
                try await waitFor { capture.started }
                c.handle(.finalize)
                try await waitFor { await gate.waiting }
                if duringInsertion {
                    insertion.during = {
                        do { try data.write(to: file) } catch { XCTFail("Replacement failed: \(error)") }
                    }
                } else {
                    try data.write(to: file)
                }
                await gate.release()
                try await waitFor { c.state.isTerminal }
                XCTAssertEqual(try Data(contentsOf: file), data)
                if !duringInsertion { XCTAssertNil(insertion.insertedText) }
                XCTAssertNil(c.lastResult)
            }
        }
    }

    func testLosingTheLatestDeliveryCannotRevealAnOlderPasteLast() async throws {
        for remove in [false, true] {
            let insertion = DictationCoordinatorTests.FakeInserter()
            let c = DictationCoordinator(
                audioFactory: { DictationCoordinatorTests.FakeCapture() }, transcription: stub, insertion: insertion,
                currentProvider: { .gemini }, secureInputActive: { false }
            )
            var observed: [String] = []
            c.onInserted = { observed.append($0) }
            for words in ["first", "second"] {
                stub.answerAll { _ in .init(rawTranscript: words, cleanedTranscript: words, modelID: "test") }
                XCTAssertTrue(c.handle(.begin))
                try await waitFor { c.state == .recording(locked: false) }
                let folder = try XCTUnwrap(c.activeSessionFolder)
                if words == "second" {
                    let replacement = SessionMeta(id: UUID(), startedAt: .distantPast, status: .recorded)
                    insertion.during = {
                        if remove {
                            do { try FileManager.default.removeItem(at: folder) } catch { XCTFail("\(error)") }
                        } else {
                            XCTAssertTrue(replacement.write(to: folder))
                        }
                    }
                }
                c.handle(.finalize)
                try await waitFor { c.state.isTerminal }
                XCTAssertEqual(insertion.insertedText, words)
                XCTAssertEqual(c.lastResult, words == "first" ? "first" : nil)
                XCTAssertEqual(observed, ["first"])
            }
        }
    }

    func testSleepBeforeTheSecondAnswerPreservesTheLastActualDelivery() async throws {
        let insertion = DictationCoordinatorTests.FakeInserter()
        let gate = WakeGate(.live, samples: Speech.samples(seconds: 1))
        var first = true
        let c = DictationCoordinator(
            audioFactory: { DictationCoordinatorTests.FakeCapture() }, transcription: stub, insertion: insertion,
            currentProvider: { .gemini }, couldHaveBeenSaid: { _ in true }, secureInputActive: { false },
            makeLiveSession: { _, _ in
                defer { first = false }
                return first ? nil : gate
            }
        )
        var learned: [String] = []
        c.onInserted = { learned.append($0) }
        for i in 0..<2 {
            XCTAssertTrue(c.handle(.begin))
            try await waitFor { c.state == .recording(locked: false) }
            c.handle(.finalize)
            if i == 1 {
                try await waitFor { await gate.waiting }
                c.prepareForSleep()
                c.didWake()
                await gate.release()
            }
            try await waitFor { c.state.isTerminal }
            XCTAssertEqual(c.lastResult, "Hello.")
            XCTAssertEqual(learned, ["Hello."])
        }
    }

    func testNoAutomaticRecoveryOfDisputedSpeechAfterRefusedMetadataWrite() async throws {
        let input = Speech.samples(seconds: 1)
        let microphones = ScriptedMicrophones([.speaking(input)])
        let gate = WakeGate(.live, samples: input)
        let insertion = DictationCoordinatorTests.FakeInserter()
        let db = try XCTUnwrap(store)
        let c = DictationCoordinator(
            audioFactory: { AudioCaptureEngine(makeGraph: { microphones.next() }) },
            transcription: stub, insertion: insertion, noiseHandlingEnabled: { false },
            currentProvider: { .gemini }, couldHaveBeenSaid: { _ in true }, secureInputActive: { false },
            makeLiveSession: { _, _ in gate }, shouldDiscardAsNoSpeech: { _ in true }
        )
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        XCTAssertTrue(c.handle(.begin))
        let folder = try XCTUnwrap(c.activeSessionFolder)
        try await waitFor { microphones.finished }
        c.handle(.finalize)
        try await waitFor { await gate.waiting }
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        await gate.release()
        try await waitFor { c.state.isTerminal }
        XCTAssertNil(insertion.insertedText)
        XCTAssertEqual(c.state, .done(.silent))
        XCTAssertEqual(c.lastSilenceReason, .disputed)
        let permit = folder.appendingPathComponent("auto-recover")
        XCTAssertEqual(try Data(contentsOf: permit), Data())
        // Simulate reopening the refused file in another process. Keep
        // its on-disk status; the separate permit must do the work.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var saved = try decoder.decode(SessionMeta.self, from: Data(contentsOf: FileLayout.metaJSON(in: folder)))
        XCTAssertEqual(saved.status, .recorded)
        saved.runID = UUID()
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertTrue(saved.write(to: folder))
        await RecoveryScanner(store: db, transcription: stub).scanAndRecover()
        let queue = makeQueue()
        for trigger in RetryQueue.DrainTrigger.allCases { await queue.drain(trigger: trigger) }
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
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
