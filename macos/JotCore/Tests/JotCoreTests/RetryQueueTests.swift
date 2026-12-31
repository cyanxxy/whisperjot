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

import Network
import XCTest
@testable import JotCore

/// Scripted TranscriptionServicing: answers per audio folder, counts calls.
final class ScriptedTranscription: TranscriptionServicing, @unchecked Sendable {
    typealias Answer = @Sendable (URL) throws -> TranscriptionResult
    private let lock = NSLock()
    private var answers: [String: Answer] = [:]
    private var fallback: Answer
    private(set) var calls: [String] = []

    init(fallback: @escaping Answer = { _ in TranscriptionResult(rawTranscript: "hello", cleanedTranscript: "Hello.", modelID: "stub") }) {
        self.fallback = fallback
    }

    func answer(_ folder: URL, with answer: @escaping Answer) {
        lock.lock(); answers[folder.lastPathComponent] = answer; lock.unlock()
    }

    func answerAll(with answer: @escaping Answer) {
        lock.lock(); fallback = answer; answers = [:]; lock.unlock()
    }

    var callCount: Int { lock.lock(); defer { lock.unlock() }; return calls.count }

    func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let key = audioURL.deletingLastPathComponent().lastPathComponent
        let answer: Answer = lock.withLock {
            calls.append(key)
            return answers[key] ?? fallback
        }
        return try answer(audioURL)
    }
}

@MainActor
class RetryFixture: XCTestCase {
    var root: URL!
    var recordings: URL!
    var store: HistoryStore!
    var stub: ScriptedTranscription!
    var online = true
    var clock = Date()
    var retentionDays = 7

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetryQueueTests-\(UUID().uuidString)", isDirectory: true)
        recordings = root.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        FileLayout.overrideRoot = root
        store = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
        stub = ScriptedTranscription()
        online = true
        clock = Date()
        retentionDays = 7
    }

    override func tearDown() async throws {
        FileLayout.overrideRoot = nil
        store = nil
        try? FileManager.default.removeItem(at: root)
    }

    func makeQueue() -> RetryQueue {
        RetryQueue(
            store: store, transcription: stub,
            isOnline: { [unowned self] in self.online },
            now: { [unowned self] in self.clock },
            audioRetentionDays: { [unowned self] in self.retentionDays }
        )
    }

    @discardableResult
    func makeRow(
        _ status: SessionMeta.Status, code: String? = nil, transcript: String? = nil,
        audio: Bool = true, age: TimeInterval = 600
    ) throws -> URL {
        var meta = SessionMeta(id: UUID(), startedAt: clock.addingTimeInterval(-age), status: status)
        meta.errorCode = code
        meta.rawTranscript = transcript
        meta.cleanedTranscript = transcript
        meta.audioDurationSeconds = 3
        let folder = recordings.appendingPathComponent(meta.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if audio {
            try Data(repeating: 1, count: 8192).write(to: FileLayout.audioCAF(in: folder))
        }
        meta.write(to: folder)
        store.upsert(meta: meta, folder: folder)
        return folder
    }

    func meta(_ folder: URL) -> SessionMeta { SessionMeta.read(from: folder)! }

    func record(_ folder: URL) -> DictationRecord {
        DictationRecord(meta: meta(folder), folder: folder)
    }
}

@MainActor
final class RetryQueueTests: RetryFixture {

    func testSwitchingServiceStopsTheCurrentDrain() async throws {
        let first = try makeRow(.queuedForRetry, code: "offline", age: 900)
        let second = try makeRow(.queuedForRetry, code: "offline", age: 60)
        stub.answer(first) { _ in throw TranscriptionError.timeout }
        let queue = RetryQueue(store: store, transcription: stub, isOnline: { true },
                               audioRetentionDays: { 0 }, currentProvider: { [stub] in
            stub?.callCount == 0 ? .gemini : .openAI
        })
        await queue.drain()
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertEqual(meta(second).status, .queuedForRetry)
    }

    // MARK: Head-of-line blocking (bug 2)

    /// The oldest row failing on every drain (a 5xx, a clip that always times
    /// out) used to `return` the drain — every newer row waited forever.
    func testTransientFailureDoesNotBlockNewerRows() async throws {
        let stuck = try makeRow(.queuedForRetry, code: "offline", age: 900)
        let fine = try makeRow(.queuedForRetry, code: "offline", age: 60)
        stub.answer(stuck) { _ in throw TranscriptionError.network("http_503") }

        let queue = makeQueue()
        var drained = 0
        queue.onDrained = { drained = $0 }
        await queue.drain()

        XCTAssertEqual(meta(fine).status, .recovered)
        XCTAssertEqual(drained, 1)
        XCTAssertEqual(meta(stuck).status, .queuedForRetry, "a transient failure keeps the promise")
        XCTAssertEqual(meta(stuck).retryAttempts, 1)
    }

    func testOfflinePausesTheWholeDrain() async throws {
        let first = try makeRow(.queuedForRetry, code: "offline", age: 900)
        _ = try makeRow(.queuedForRetry, code: "offline", age: 60)
        stub.answer(first) { _ in throw TranscriptionError.offline }

        await makeQueue().drain()

        XCTAssertEqual(stub.callCount, 1, "offline is every row's problem — stop at once")
        XCTAssertNil(meta(first).retryAttempts, "offline never spends a row's attempt budget")
    }

    func testTransportErrorWhilePathIsDownCountsAsOffline() async throws {
        online = false
        let first = try makeRow(.failed, code: "network", age: 900)
        _ = try makeRow(.queuedForRetry, age: 60)
        stub.answerAll { _ in throw TranscriptionError.network("-1004") }

        await makeQueue().drain()

        XCTAssertEqual(stub.callCount, 1)
        XCTAssertNil(meta(first).retryAttempts)
    }

    /// An on-device model's failure is its own, whatever the network is
    /// doing: it must spend that row's attempt and let the drain go on, not
    /// park every row "waiting for network" for a model that uses none.
    func testOnDeviceFailureWhilePathIsDownIsNotOffline() async throws {
        online = false
        let first = try makeRow(.failed, code: "local_model", age: 900)
        _ = try makeRow(.queuedForRetry, age: 60)
        stub.answerAll { _ in throw TranscriptionError.localModel("parakeet: model failed") }

        await makeQueue().drain()

        XCTAssertEqual(stub.callCount, 2, "the drain carries on to the next row")
        XCTAssertEqual(meta(first).retryAttempts, 1)
    }

    func testGivesUpAfterMaxAttemptsAndStaysManuallyRetryable() async throws {
        let stuck = try makeRow(.queuedForRetry, code: "offline")
        stub.answer(stuck) { _ in throw TranscriptionError.timeout }
        let queue = makeQueue()

        for _ in 1..<RetryQueue.maxAttempts { await queue.drain() }
        XCTAssertEqual(meta(stuck).status, .queuedForRetry)
        await queue.drain()

        XCTAssertEqual(meta(stuck).status, .failed)
        XCTAssertEqual(meta(stuck).errorCode, "retry_exhausted")
        await queue.drain()
        XCTAssertEqual(stub.callCount, RetryQueue.maxAttempts, "an exhausted row is never auto-sent again")

        stub.answer(stuck) { _ in TranscriptionResult(rawTranscript: "late", cleanedTranscript: "Late.", modelID: "stub") }
        let outcome = await queue.retrySingle(record(stuck))
        XCTAssertEqual(outcome, .recovered)
        XCTAssertEqual(meta(stuck).cleanedTranscript, "Late.")
    }

    func testGivesUpAfterTwentyFourHoursOfTrying() async throws {
        let stuck = try makeRow(.failed, code: "timeout")
        stub.answer(stuck) { _ in throw TranscriptionError.timeout }
        let queue = makeQueue()

        await queue.drain()
        XCTAssertEqual(meta(stuck).errorCode, "timeout")
        clock = clock.addingTimeInterval(RetryQueue.retryWindow + 60)
        await queue.drain()

        XCTAssertEqual(stub.callCount, 1, "the deadline must be checked before sending")
        XCTAssertEqual(meta(stuck).errorCode, "retry_exhausted")
    }

    /// A long offline stretch must not eat the budget: the window starts at the
    /// first real attempt, not at startedAt.
    func testOldRowGetsItsFullBudgetAfterLongOfflineStretch() async throws {
        let old = try makeRow(.queuedForRetry, code: "offline", age: 3 * 86_400)
        stub.answer(old) { _ in throw TranscriptionError.network("http_500") }

        await makeQueue().drain()

        XCTAssertEqual(meta(old).status, .queuedForRetry)
        XCTAssertEqual(meta(old).retryAttempts, 1)
    }

    func testBadRequestFailsThatRowAndTheDrainMovesOn() async throws {
        let bad = try makeRow(.queuedForRetry, age: 900)
        let fine = try makeRow(.queuedForRetry, age: 60)
        stub.answer(bad) { _ in throw TranscriptionError.badRequest("Invalid value") }

        await makeQueue().drain()

        XCTAssertEqual(meta(bad).status, .failed)
        XCTAssertEqual(meta(bad).errorCode, "bad_request")
        XCTAssertEqual(meta(fine).status, .recovered)
    }

    func testCorruptAudioIsUnreadableNotWaitingForNetwork() async throws {
        let broken = try makeRow(.queuedForRetry)
        stub.answer(broken) { _ in throw FLACEncoder.EncodeError.readFailed("empty") }
        // The services that get WAV read the same file.
        let brokenAsWAV = try makeRow(.queuedForRetry)
        stub.answer(brokenAsWAV) { _ in throw WAVEncoder.EncodeError.readFailed("empty") }

        await makeQueue().drain()

        for row in [broken, brokenAsWAV] {
            XCTAssertEqual(meta(row).status, .failed)
            XCTAssertEqual(meta(row).errorCode, "audio_unreadable")
        }
    }

    // MARK: Walls (bug 3, bug 5)

    func testAuthWallStopsAfterOneAttemptAndKeepsEveryPromise() async throws {
        let rows = try (0..<3).map { try makeRow(.queuedForRetry, age: TimeInterval(900 - $0)) }
        stub.answerAll { _ in throw TranscriptionError.auth }
        let queue = makeQueue()
        var blocked: [TranscriptionError] = []
        queue.onDrainBlocked = { _, error in blocked.append(error) }

        await queue.drain()

        XCTAssertEqual(stub.callCount, 1)
        XCTAssertEqual(blocked, [.auth])
        XCTAssertTrue(rows.allSatisfy { meta($0).status == .queuedForRetry })
    }

    /// Rows the coordinator failed on a bad key used to be excluded from every
    /// drain — fixing the key never brought them back.
    func testAuthRowsComeBackWhenTheKeyChanges() async throws {
        let row = try makeRow(.failed, code: "auth")
        let queue = makeQueue()

        await queue.drain(trigger: .networkRestored)
        XCTAssertEqual(stub.callCount, 0, "a network flap can't fix a key")

        await queue.drain(trigger: .apiKeyChanged)
        XCTAssertEqual(meta(row).status, .recovered)
    }

    func testAuthRowsAreRetriedOnLaunch() async throws {
        let row = try makeRow(.failed, code: "auth")
        await makeQueue().drain(trigger: .launch)
        XCTAssertEqual(meta(row).status, .recovered)
    }

    func testQuotaRowsWaitForTheNextQuotaDay() async throws {
        let row = try makeRow(.failed, code: "quota", age: 60)
        let queue = makeQueue()

        await queue.drain(trigger: .networkRestored)
        XCTAssertEqual(stub.callCount, 0, "same quota day — still spent")

        clock = clock.addingTimeInterval(86_400 + 60)
        await queue.drain(trigger: .networkRestored)
        XCTAssertEqual(meta(row).status, .recovered)
    }

    func testQuotaRowsAreRetriedOnLaunchAndKeyChange() async throws {
        let row = try makeRow(.failed, code: "quota", age: 60)
        await makeQueue().drain(trigger: .apiKeyChanged)
        XCTAssertEqual(meta(row).status, .recovered)
    }

    func testModelRowsComeBackWhenTheModelChanges() async throws {
        let row = try makeRow(.failed, code: "model")
        let queue = makeQueue()

        await queue.drain(trigger: .launch)
        XCTAssertEqual(stub.callCount, 0, "nothing changed — the model is still wrong")

        await queue.drain(trigger: .transcriptionConfigChanged)
        XCTAssertEqual(meta(row).status, .recovered)
    }

    func testModelWallFailsTheRowAndStopsTheDrain() async throws {
        let first = try makeRow(.queuedForRetry, age: 900)
        let second = try makeRow(.queuedForRetry, age: 60)
        stub.answerAll { _ in throw TranscriptionError.modelUnavailable(model: "gemini", detail: "not found") }

        await makeQueue().drain()

        XCTAssertEqual(stub.callCount, 1)
        XCTAssertEqual(meta(first).errorCode, "model")
        XCTAssertEqual(meta(second).status, .queuedForRetry)
    }

    /// Older crash interruptions are marked for a MANUAL retry — a launch drain
    /// must not upload them behind the user's back.
    func testRecoveredInterruptionsAreNotAutoDrained() async throws {
        let row = try makeRow(.queuedForRetry, code: "recovered")
        await makeQueue().drain(trigger: .launch)
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(row).status, .queuedForRetry)
    }

    // MARK: Automatic drain keeps its old manners

    func testDrainNeverReuploadsFinishedRowsAndRecoversStoredWords() async throws {
        let withText = try makeRow(.queuedForRetry, transcript: "already here", audio: false)
        await makeQueue().drain()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(withText).status, .recovered)
        XCTAssertEqual(meta(withText).rawTranscript, "already here")
    }

    // MARK: Manual Retry (bug 4)

    func testManualRetryReTranscribesARowThatHasText() async throws {
        let row = try makeRow(.inserted, transcript: "old words")
        stub.answer(row) { _ in TranscriptionResult(rawTranscript: "new words", cleanedTranscript: "New words.", modelID: "stub") }

        let outcome = await makeQueue().retrySingle(record(row))

        XCTAssertEqual(outcome, .recovered)
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertEqual(meta(row).cleanedTranscript, "New words.")
        XCTAssertEqual(meta(row).status, .recovered, "the new text was never inserted anywhere")
    }

    /// Fix saved while the retry was uploading. The retry's answer was asked for
    /// before the fix, so it must not land on top of it.
    func testManualRetryKeepsAFixSavedWhileItRan() async throws {
        let row = try makeRow(.inserted, transcript: "old words")
        stub.answer(row) { audio in
            // What HistoryStore.updateTranscript writes first: meta.json.
            let folder = audio.deletingLastPathComponent()
            var fixed = SessionMeta.read(from: folder)!
            fixed.cleanedTranscript = "My fix."
            fixed.write(to: folder)
            return TranscriptionResult(rawTranscript: "new words", cleanedTranscript: "New words.", modelID: "stub")
        }

        let outcome = await makeQueue().retrySingle(record(row))

        XCTAssertEqual(outcome, .keptCorrection)
        XCTAssertEqual(meta(row).cleanedTranscript, "My fix.", "the user's fix is newer than the retry")
        XCTAssertEqual(meta(row).status, .inserted)
    }

    func testManualRetryOnAClipboardRowReallyTranscribes() async throws {
        let row = try makeRow(.copiedToClipboard, transcript: "old")
        let outcome = await makeQueue().retrySingle(record(row))
        XCTAssertEqual(outcome, .recovered)
        XCTAssertEqual(stub.callCount, 1, "flipping the status without a request is not a retry")
    }

    func testUnavailableAudioDoesNotExhaustAQueuedRecording() async throws {
        let queue = makeQueue()
        for loop in [false, true] {
            let folder = try makeRow(.queuedForRetry, code: "offline", audio: false)
            let file = FileLayout.audioCAF(in: folder)
            if loop {
                // A symlink cycle makes the metadata lookup fail even as root.
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: file)
            } else {
                try Data().write(to: file)
            }
            XCTAssertEqual(FileLayout.audioAvailability(in: folder), .unreadable)
            await queue.drain()
            let manual = await queue.retrySingle(record(folder))
            XCTAssertEqual(manual, .audioGone(hasText: false))
            XCTAssertEqual(meta(folder).status, .queuedForRetry)
            XCTAssertEqual(meta(folder).errorCode, "offline")
        }
        XCTAssertEqual(stub.callCount, 0)
    }

    func testRetryRechecksTheRecordingBeforeSending() async throws {
        let queue = makeQueue()
        for directory in [false, true] {
            let folder = try makeRow(.inserted, transcript: "kept", audio: false)
            let file = FileLayout.audioCAF(in: folder)
            if directory {
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            } else {
                try Data().write(to: file)
            }
            XCTAssertFalse(FileLayout.hasAudio(in: folder))
            let outcome = await queue.retrySingle(record(folder))
            XCTAssertEqual(outcome, .audioGone(hasText: true))
            XCTAssertEqual(meta(folder).cleanedTranscript, "kept")
        }
        let folder = try makeRow(.inserted, transcript: "old")
        let stale = record(folder)
        var replacement = meta(folder)
        replacement.id = UUID()
        XCTAssertTrue(replacement.write(to: folder))
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
        let outcome = await queue.retrySingle(stale)
        XCTAssertEqual(outcome, .deleted)
        XCTAssertEqual(stub.callCount, 0)
    }

    func testManualRetryWithPurgedAudioSaysSoAndKeepsTheText() async throws {
        let row = try makeRow(.inserted, transcript: "only text", audio: false)
        let outcome = await makeQueue().retrySingle(record(row))
        XCTAssertEqual(outcome, .audioGone(hasText: true))
        XCTAssertEqual(meta(row).status, .inserted)
        XCTAssertEqual(meta(row).rawTranscript, "only text")
    }

    /// A second opinion that stopped early replaces only a transcript that had
    /// as well, and heard less.
    func testAPartialRetryNeverReplacesAFullerTranscript() async throws {
        for (stored, code, expected) in [
            ("a complete transcript", nil, RetryQueue.RetryOutcome.failedKeptText),
            ("a longer partial one", SessionMeta.partialTranscriptCode, .failedKeptText),
            ("one", SessionMeta.partialTranscriptCode, .recoveredPartly),
        ] as [(String, String?, RetryQueue.RetryOutcome)] {
            let row = try makeRow(.inserted, code: code, transcript: stored)
            stub.answer(row) { _ in
                TranscriptionResult(rawTranscript: "two words", cleanedTranscript: "Two words.", modelID: "stub", isPartial: true)
            }

            let outcome = await makeQueue().retrySingle(record(row))

            XCTAssertEqual(outcome, expected, stored)
            XCTAssertEqual(meta(row).rawTranscript, expected == .failedKeptText ? stored : "two words")
            XCTAssertEqual(meta(row).errorCode, code)
        }
    }

    func testFailedManualRetryNeverCostsTheOriginalText() async throws {
        let row = try makeRow(.inserted, transcript: "keep me")
        stub.answer(row) { _ in throw TranscriptionError.badRequest("nope") }

        let outcome = await makeQueue().retrySingle(record(row))

        XCTAssertEqual(outcome, .failedKeptText)
        XCTAssertEqual(meta(row).status, .inserted)
        XCTAssertEqual(meta(row).rawTranscript, "keep me")
        XCTAssertNil(meta(row).errorCode)
    }

    func testManualRetryOfflineQueuesATextlessRow() async throws {
        let row = try makeRow(.failed, code: "bad_request")
        stub.answer(row) { _ in throw TranscriptionError.offline }

        let outcome = await makeQueue().retrySingle(record(row))

        XCTAssertEqual(outcome, .queuedForNetwork)
        XCTAssertEqual(meta(row).status, .queuedForRetry, "the 'retries when you're back' promise must be true")
        XCTAssertEqual(store.retryableRecords().map(\.id), [meta(row).id.uuidString])
    }

    func testFailedManualRetryDoesNotAuthorizeAKeyChangeDrain() async throws {
        let row = try makeRow(.queuedForRetry, code: "recovered")
        stub.answer(row) { _ in throw TranscriptionError.auth }

        let outcome = await makeQueue().retrySingle(record(row))

        XCTAssertEqual(outcome, .manualRetryRequired)
        XCTAssertEqual(meta(row).errorCode, "recovered")
        await makeQueue().drain(trigger: .apiKeyChanged)
        XCTAssertEqual(stub.callCount, 1)
    }

    /// A row with a transcript is visible while the coordinator is still
    /// inserting it (status .transcribing). Retry there re-uploaded and raced
    /// the coordinator's own .inserted write.
    func testManualRetryRefusesARowStillBeingTranscribed() async throws {
        let row = try makeRow(.transcribing, transcript: "on its way", age: -1)
        let outcome = await makeQueue().retrySingle(record(row))
        XCTAssertEqual(outcome, .inFlight)
        XCTAssertEqual(stub.callCount, 0, "nothing may be sent for a row the coordinator still owns")
        XCTAssertEqual(meta(row).status, .transcribing)
    }

    /// The coordinator's live folder is off limits whatever its meta says.
    func testManualRetryRefusesTheActiveSessionsFolder() async throws {
        let row = try makeRow(.failed, code: "network")
        let queue = makeQueue()
        queue.activeSessionFolder = { row }
        let outcome = await queue.retrySingle(record(row))
        XCTAssertEqual(outcome, .inFlight)
        XCTAssertEqual(stub.callCount, 0)

        queue.activeSessionFolder = { nil }
        let later = await queue.retrySingle(record(row))
        XCTAssertEqual(later, .recovered, "once the session lets go, Retry works")
    }

    // MARK: Proof the configuration works

    /// The app clears a held auth / model-access icon on this, so it must mean
    /// a request really came back with words.
    func testTranscriptionSuccessIsReportedOnlyForARealRequest() async throws {
        _ = try makeRow(.queuedForRetry, code: "offline", age: 900)
        _ = try makeRow(.queuedForRetry, code: "offline", transcript: "already had words", age: 600)
        let failing = try makeRow(.failed, code: "network", age: 60)
        stub.answer(failing) { _ in throw TranscriptionError.network("http_503") }

        let queue = makeQueue()
        var successes = 0
        queue.onServiceReply = { _, reply in
            XCTAssertEqual(reply, .words)
            successes += 1
        }
        await queue.drain()
        XCTAssertEqual(successes, 1, "a row recovered from its own text, or a failed send, proves nothing")

        _ = await queue.retrySingle(record(failing))
        XCTAssertEqual(successes, 1)
        stub.answer(failing) { _ in TranscriptionResult(rawTranscript: "a", cleanedTranscript: "A.", modelID: "stub") }
        _ = await queue.retrySingle(record(failing))
        XCTAssertEqual(successes, 2, "a manual Retry that works counts too")
    }

    // MARK: Deletion and retention (bugs 7, 8)

    /// Delete All while the upload is in flight: meta.write fails on the
    /// missing folder, and the upsert used to resurrect a ghost row.
    func testRowDeletedMidFlightStaysDeleted() async throws {
        let row = try makeRow(.queuedForRetry)
        let id = meta(row).id.uuidString
        let store = self.store!
        stub.answer(row) { _ in
            // The user's Delete, landing while the upload is in flight.
            store.delete(id: id, removeFolder: true)
            return TranscriptionResult(rawTranscript: "x", cleanedTranscript: "x", modelID: "stub")
        }

        await makeQueue().drain()

        XCTAssertEqual(store.allIDsForTesting(), [], "no ghost row")
    }

    func testManualRetryOfADeletedRowIsQuiet() async throws {
        let row = try makeRow(.failed, code: "network")
        let rec = record(row)
        try FileManager.default.removeItem(at: row)
        let outcome = await makeQueue().retrySingle(rec)
        XCTAssertEqual(outcome, .deleted)
    }

    func testNeverKeepAudioPurgesAfterADrainSucceeds() async throws {
        retentionDays = -1
        let row = try makeRow(.queuedForRetry)
        await makeQueue().drain()
        XCTAssertEqual(meta(row).status, .recovered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: row).path))
    }

    /// The words reached memory but the disk refused them. The recording is
    /// then the only copy that survives a relaunch.
    func testNeverKeepAudioWaitsUntilTheWordsAreOnDisk() throws {
        let row = try makeRow(.queuedForRetry)
        var unsaved = try XCTUnwrap(SessionMeta.read(from: row))
        unsaved.rawTranscript = "words"
        unsaved.status = .inserted
        RetentionPolicy.purgeAudioIfNeverKeep(meta: unsaved, folder: row, audioRetentionDays: -1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: row).path))

        unsaved.write(to: row)
        RetentionPolicy.purgeAudioIfNeverKeep(meta: unsaved, folder: row, audioRetentionDays: -1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: row).path))
    }

    func testRetentionKeepsAudioWhenNotNever() async throws {
        let row = try makeRow(.queuedForRetry)
        await makeQueue().drain()
        XCTAssertTrue(FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: row).path))
    }

    func testOlderMetaWithoutRetryFieldsStillDecodes() throws {
        let json = #"{"id":"6F1A1E0C-6D1B-4B6E-9E0A-1B2C3D4E5F60","startedAt":"2026-08-01T10:00:00Z","status":"queuedForRetry","gapMarkers":[]}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let meta = try decoder.decode(SessionMeta.self, from: Data(json.utf8))
        XCTAssertNil(meta.retryAttempts)
        XCTAssertEqual(meta.status, .queuedForRetry)
    }

    func testQuotaDayTurnsOverAtPacificMidnight() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let lateEvening = calendar.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 23, minute: 50))!
        let afterMidnight = lateEvening.addingTimeInterval(20 * 60)
        XCTAssertTrue(RetryQueue.isNewQuotaDay(since: lateEvening, now: afterMidnight))
        XCTAssertFalse(RetryQueue.isNewQuotaDay(since: lateEvening, now: lateEvening.addingTimeInterval(5 * 60)))
    }
}

/// Crash recovery classifies like the queue (bug 9).
@MainActor
final class RecoveryScannerTests: RetryFixture {

    private func scanner() -> RecoveryScanner {
        RecoveryScanner(store: store, transcription: stub,
                        audioRetentionDays: { [unowned self] in self.retentionDays })
    }

    func testAuthFailureIsNotWaitingForNetwork() async throws {
        let row = try makeRow(.transcribing)
        stub.answerAll { _ in throw TranscriptionError.auth }
        await scanner().scanAndRecover()
        XCTAssertEqual(meta(row).status, .failed)
        XCTAssertEqual(meta(row).errorCode, "auth", "auto-retried on key change, not on network")
    }

    func testCorruptAudioIsUnreadable() async throws {
        let row = try makeRow(.recording)
        stub.answerAll { _ in throw FLACEncoder.EncodeError.readFailed("0 bytes") }
        await scanner().scanAndRecover()
        XCTAssertEqual(meta(row).status, .failed)
        XCTAssertEqual(meta(row).errorCode, "audio_unreadable")
    }

    func testTransientFailureQueues() async throws {
        let row = try makeRow(.recorded)
        stub.answerAll { _ in throw TranscriptionError.offline }
        await scanner().scanAndRecover()
        XCTAssertEqual(meta(row).status, .queuedForRetry)
        XCTAssertEqual(meta(row).errorCode, "offline")
    }

    /// The dictation that crashed was made for Gemini; the user has since chosen
    /// a model on this Mac. Nothing goes anywhere until they press Retry.
    func testAnInterruptionMadeForAnotherServiceWaitsForTheUser() async throws {
        let row = try makeRow(.recorded)
        var made = meta(row)
        made.provider = "meta"
        made.write(to: row)
        await scanner().scanAndRecover()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(row).status, .queuedForRetry)
        XCTAssertEqual(meta(row).errorCode, "recovered")
    }

    /// Crashed AFTER the transcript was stored (mid-insertion): the words
    /// exist, so they must be surfaced without re-uploading anything. This
    /// branch is first in `scanAndRecover` on purpose — under "Never keep
    /// audio" the CAF is already gone, and checking audio first buried the
    /// recovered WORDS as a dead-end "no_audio_file" failure. Nothing in the
    /// Swift suite exercised it; the C# suite did.
    func testStoredTranscriptIsRecoveredWithoutReuploading() async throws {
        let row = try makeRow(.transcribing, transcript: "already said")
        await scanner().scanAndRecover()
        XCTAssertEqual(stub.callCount, 0, "the text is already here — re-uploading would burn quota")
        XCTAssertEqual(meta(row).status, .recovered)
        XCTAssertEqual(meta(row).rawTranscript, "already said")
    }

    /// And it must come BEFORE the audio check, which is the whole point of the
    /// ordering: purged audio plus a stored transcript is a recovery, not a
    /// failure.
    func testStoredTranscriptWinsOverMissingAudio() async throws {
        let row = try makeRow(.transcribing, transcript: "no audio but words", audio: false)
        await scanner().scanAndRecover()
        XCTAssertEqual(meta(row).status, .recovered)
        XCTAssertNil(meta(row).errorCode, "not a no_audio_file dead end")
        XCTAssertEqual(meta(row).rawTranscript, "no audio but words")
    }

    /// No transcript and no audio: there is nothing to recover, and the row
    /// must say so rather than sit queued forever.
    func testNoAudioAndNoTranscriptFailsExplicitly() async throws {
        let row = try makeRow(.recording, audio: false)
        await scanner().scanAndRecover()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(row).status, .failed)
        XCTAssertEqual(meta(row).errorCode, "no_audio_file")
    }

    /// An interruption that already carried a code keeps it as the message
    /// while `errorCode` becomes "recovered", so it stays out of automatic
    /// drains. Asserted in C#, previously not in Swift.
    func testPreviousCodeIsCarriedIntoTheMessage() async throws {
        let older = try makeRow(.recording, code: "engine_died", age: 3600)
        _ = try makeRow(.recording, age: 60)
        await scanner().scanAndRecover()
        XCTAssertEqual(meta(older).errorCode, "recovered")
        XCTAssertEqual(meta(older).errorMessage, "engine_died")
    }

    func testOlderInterruptionsAreManualOnly() async throws {
        let older = try makeRow(.recording, age: 3600)
        _ = try makeRow(.recording, age: 60)
        await scanner().scanAndRecover()
        XCTAssertEqual(stub.callCount, 1, "only the most recent is auto-transcribed")
        XCTAssertEqual(meta(older).errorCode, "recovered")
        XCTAssertFalse(store.retryableRecords(failedCodes: RetryQueue.DrainTrigger.launch.failedCodes.sorted())
            .contains { $0.folder == older.path })
    }

    /// The hotkey is armed before the scan: a session this process started is
    /// live, not interrupted.
    func testLiveSessionStartedAfterLaunchIsLeftAlone() async throws {
        let live = try makeRow(.recording, age: -5)
        var running = meta(live)
        running.runID = SessionMeta.currentRunID
        running.write(to: live)
        await scanner().scanAndRecover()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(live).status, .recording)
    }

    func testNeverKeepAudioPurgesAfterRecovery() async throws {
        retentionDays = -1
        let row = try makeRow(.transcribing)
        await scanner().scanAndRecover()
        XCTAssertEqual(meta(row).status, .recovered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: row).path))
    }

    func testRowDeletedDuringRecoveryStaysDeleted() async throws {
        let row = try makeRow(.transcribing)
        let store = self.store!
        stub.answerAll { _ in
            store.deleteAll(removeFolders: true)
            return TranscriptionResult(rawTranscript: "x", cleanedTranscript: "x", modelID: "stub")
        }
        await scanner().scanAndRecover()
        XCTAssertFalse(FileManager.default.fileExists(atPath: row.path))
        XCTAssertEqual(store.allIDsForTesting(), [])
    }

    func testClockRollbackDoesNotHideAnInterruption() async throws {
        let row = try makeRow(.recorded, age: -1)
        await scanner().scanAndRecover()
        XCTAssertEqual(meta(row).status, .recovered)
        XCTAssertEqual(stub.callCount, 1)
    }

    func testRecoveryRechecksTheStatusBeforeSending() async throws {
        let row = try makeRow(.recorded)
        var cancelled = meta(row)
        cancelled.status = .cancelled
        let scan = RecoveryScanner(store: store, transcription: stub, currentProvider: {
            cancelled.write(to: row)
            return .gemini
        })
        await scan.scanAndRecover()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(row).status, .cancelled)
    }

    func testRecoveryRechecksTheStatusAfterSuccessAndFailure() async throws {
        for fails in [false, true] {
            let row = try makeRow(.recorded)
            let store = self.store!
            stub.answer(row) { _ in
                var cancelled = try XCTUnwrap(SessionMeta.read(from: row))
                cancelled.status = .cancelled
                store.persist(meta: cancelled, folder: row)
                if fails { throw TranscriptionError.offline }
                return TranscriptionResult(rawTranscript: "late", cleanedTranscript: "late", modelID: "test")
            }
            await scanner().scanAndRecover()
            XCTAssertEqual(meta(row).status, .cancelled)
            XCTAssertNil(meta(row).rawTranscript)
        }
        XCTAssertEqual(stub.callCount, 2)
    }
}

private struct SwitchDuringDetection: SpeechDetecting {
    func containsSpeech(cafURL: URL) async -> Bool? {
        SettingsStore().setTranscriptionProvider(.gemini)
        return true
    }
}

private struct SwitchBeforeRouting: TranscriptionServicing {
    let router: RoutingTranscriptionService

    func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        await MainActor.run { SettingsStore().setTranscriptionProvider(.gemini) }
        return try await router.transcribe(audioURL: audioURL, durationSeconds: durationSeconds, context: context)
    }
}

struct InterruptedRequest: TranscriptionServicing {
    let failure: @MainActor @Sendable () async throws -> TranscriptionError?

    func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        if let error = try await failure() { throw error }
        return TranscriptionResult(rawTranscript: "hello", cleanedTranscript: "Hello.", modelID: "stub")
    }
}

@MainActor
final class WaitingRecordingsTests: RetryFixture {
    private var running: RetryQueue?
    private var calls = 0
    private var selected = SettingsStore.TranscriptionProvider.gguf

    func testModelRepairSurvivesAStalledPassOnlyOnItsOwnService() async throws {
        enum Repair: CaseIterable { case before, during, manual }
        for repair in Repair.allCases {
            calls = 0
            selected = .gguf
            let interrupted = InterruptedRequest { [unowned self] in
                self.calls += 1
                guard self.calls <= 2 else { return nil }
                if self.calls == 1 {
                    if repair != .before {
                        await self.running?.drain(trigger: .transcriptionConfigChanged)
                    }
                    self.selected = .gemini
                }
                throw LocalTurn.AdmissionExpired()
            }
            let queue = RetryQueue(store: store, transcription: interrupted, isOnline: { true },
                                   currentProvider: { [unowned self] in self.selected })
            running = queue
            let repaired = try makeRow(.failed, code: "model")
            var row = meta(repaired)
            row.provider = selected.rawValue
            XCTAssertTrue(store.persist(meta: row, folder: repaired))
            let cloud = try makeRow(.failed, code: "model")
            var remote = meta(cloud)
            remote.provider = SettingsStore.TranscriptionProvider.gemini.rawValue
            XCTAssertTrue(store.persist(meta: remote, folder: cloud))
            let trigger = try makeRow(.queuedForRetry, code: repair == .during ? "offline" : "recovered")
            if repair == .manual {
                let outcome = await queue.retrySingle(record(trigger))
                XCTAssertEqual(outcome, .localBusy)
            } else {
                await queue.drain(trigger: repair == .before ? .transcriptionConfigChanged : .launch)
            }
            XCTAssertEqual(calls, 1, "the pass must not restart at expiry")
            XCTAssertTrue(store.delete(id: record(trigger).id, removeFolder: true))
            await queue.drain()
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(meta(cloud), remote)
            selected = .gguf
            await queue.drain(trigger: .launch)
            XCTAssertEqual(calls, 2, "\(repair) must survive the first stall")
            XCTAssertEqual(meta(repaired), row)
            await queue.drain()
            XCTAssertEqual(calls, 3, "\(repair) must survive the second stall")
            XCTAssertEqual(meta(repaired).status, .recovered)
            let later = try makeRow(.failed, code: "model")
            await queue.drain()
            XCTAssertEqual(calls, 3, "the earlier repair does not cover a later failure")
            XCTAssertEqual(meta(later).status, .failed)
            running = nil
            XCTAssertTrue(store.deleteAll(removeFolders: true))
        }
    }

    func testDeferredModelRepairIsSpentEvenOnAnEmptySkippedOrRejectedPass() async throws {
        enum Outcome: CaseIterable { case empty, skipped, refused }
        for outcome in Outcome.allCases {
            let folder = try makeRow(.failed, code: "model")
            let queue = RetryQueue(store: store, transcription: stub, isOnline: { true }, currentProvider: { .gguf })
            let initial = stub.callCount
            stub.answerAll { _ in throw LocalTurn.AdmissionExpired() }
            await queue.drain(trigger: .transcriptionConfigChanged)
            XCTAssertEqual(stub.callCount, initial + 1)
            switch outcome {
            case .empty: XCTAssertTrue(store.delete(id: record(folder).id, removeFolder: true))
            case .skipped: queue.mayRetryAutomatically = { _ in false }
            case .refused: break
            }
            stub.answerAll { _ in throw TranscriptionError.modelUnavailable(model: "local", detail: "missing") }
            await queue.drain()
            let expected = initial + (outcome == .refused ? 2 : 1)
            XCTAssertEqual(stub.callCount, expected)
            queue.mayRetryAutomatically = { _ in true }
            _ = try makeRow(.failed, code: "model")
            await queue.drain()
            XCTAssertEqual(stub.callCount, expected, "a completed pass consumed the repair")
            XCTAssertTrue(store.deleteAll(removeFolders: true))
        }
    }

    func testCatchingUpOneRecordingDoesNotSpendOrApplyADeferredRepair() async throws {
        let queue = RetryQueue(store: store, transcription: stub, isOnline: { true }, currentProvider: { .gguf })
        let before = queue.connectionGeneration
        await queue.drain(trigger: .launch)
        let repaired = try makeRow(.failed, code: "model")
        stub.answerAll { _ in throw LocalTurn.AdmissionExpired() }
        await queue.drain(trigger: .transcriptionConfigChanged)
        XCTAssertEqual(stub.callCount, 1)

        let late = try makeRow(.queuedForRetry, code: "offline")
        stub.answerAll { _ in TranscriptionResult(rawTranscript: "hello", cleanedTranscript: "Hello.", modelID: "stub") }
        queue.didPark(meta(repaired).id, since: before)
        queue.didPark(meta(late).id, since: before)
        try await eventually("late recording caught up") { meta(late).status == .recovered }
        XCTAssertEqual(stub.callCount, 2)
        XCTAssertEqual(meta(repaired).status, .failed)
        await queue.drain()
        XCTAssertEqual(stub.callCount, 3)
        XCTAssertEqual(meta(repaired).status, .recovered)
    }

    func testAKeyRepairCannotReopenAuthenticationForAnotherProvider() async throws {
        selected = .openAI
        let busy = try makeRow(.queuedForRetry, code: "offline")
        let waiting = try makeRow(.failed, code: "auth")
        var bound = meta(waiting)
        bound.provider = SettingsStore.TranscriptionProvider.gemini.rawValue
        XCTAssertTrue(store.persist(meta: bound, folder: waiting))
        let service = InterruptedRequest { [unowned self] in
            self.calls += 1
            if self.calls == 1 {
                await self.running?.drain(trigger: .apiKeyChanged)
                self.selected = .gemini
            }
            return nil
        }
        let queue = RetryQueue(store: store, transcription: service, isOnline: { true },
                               currentProvider: { [unowned self] in self.selected })
        running = queue
        await queue.drain()
        XCTAssertEqual(meta(busy).status, .recovered)
        XCTAssertEqual(meta(waiting), bound)
        XCTAssertEqual(calls, 1)
        await queue.drain(trigger: .apiKeyChanged)
        XCTAssertEqual(meta(waiting).status, .recovered)
        XCTAssertEqual(calls, 2)
        running = nil
    }

    private func localRow(_ status: SessionMeta.Status) throws -> URL {
        let folder = try makeRow(status, code: status == .queuedForRetry ? "offline" : nil)
        var saved = meta(folder)
        saved.provider = "parakeet"
        store.persist(meta: saved, folder: folder)
        return folder
    }

    func testDeadlineStopsEvenASuccessfulSendAtExactlyTwentyFourHours() async throws {
        let folder = try makeRow(.queuedForRetry, code: "offline")
        var saved = meta(folder)
        saved.firstRetryAt = clock.addingTimeInterval(-RetryQueue.retryWindow)
        saved.retryAttempts = 1
        store.persist(meta: saved, folder: folder)
        let queue = makeQueue()
        await queue.drain()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(folder).errorCode, "retry_exhausted")
        let outcome = await queue.retrySingle(record(folder))
        XCTAssertEqual(outcome, .recovered)
        XCTAssertEqual(stub.callCount, 1)
    }

    func testOnlyAnUnsatisfiedPathIsKnownOffline() {
        XCTAssertTrue(RetryQueue.isUsable(nil))
        XCTAssertTrue(RetryQueue.isUsable(.requiresConnection))
        XCTAssertTrue(RetryQueue.isUsable(.satisfied))
        XCTAssertFalse(RetryQueue.isUsable(.unsatisfied))
    }

    func testAPathThatBecomesSatisfiedDrainsEvenFromOnDemand() {
        XCTAssertTrue(RetryQueue.isRestored(from: .unsatisfied, to: .requiresConnection))
        XCTAssertTrue(RetryQueue.isRestored(from: .requiresConnection, to: .satisfied))
        XCTAssertFalse(RetryQueue.isRestored(from: .satisfied, to: .requiresConnection))
        XCTAssertFalse(RetryQueue.isRestored(from: .satisfied, to: .satisfied))
    }

    func testRetryWhileOfflineOrWalledStartsANewDay() async throws {
        for wall in [TranscriptionError.offline, .auth] {
            let folder = try makeRow(.queuedForRetry, code: "offline")
            var saved = meta(folder)
            saved.firstRetryAt = clock.addingTimeInterval(-2 * RetryQueue.retryWindow)
            saved.retryAttempts = 4
            store.persist(meta: saved, folder: folder)
            let queue = makeQueue()
            stub.answerAll { _ in throw wall }
            _ = await queue.retrySingle(record(folder))
            stub.answerAll { _ in TranscriptionResult(rawTranscript: "a", cleanedTranscript: "a", modelID: "stub") }
            await queue.drain(trigger: .apiKeyChanged)
            XCTAssertEqual(meta(folder).status, .recovered, "\(wall)")
        }
    }

    func testSwitchDuringDetectionCannotRedirectDrainOrRecovery() async throws {
        let settings = SettingsStore()
        let old = settings.transcriptionProvider
        defer { settings.setTranscriptionProvider(old) }
        let local = ScriptedTranscription()
        let router = RoutingTranscriptionService(gemini: stub, others: [.parakeet: local])
        let gate = SpeechGatedTranscriptionService(wrapping: router, detector: SwitchDuringDetection(), enabled: { true })
        settings.setTranscriptionProvider(.parakeet)
        _ = try localRow(.queuedForRetry)
        await RetryQueue(store: store, transcription: gate, isOnline: { true }).drain()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(local.callCount, 1)

        settings.setTranscriptionProvider(.parakeet)
        _ = try localRow(.transcribing)
        await RecoveryScanner(store: store, transcription: gate).scanAndRecover()
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(local.callCount, 2)
    }

    func testFailedManualRetryDoesNotAuthorizeAutomaticUpload() async throws {
        let folder = try localRow(.queuedForRetry)
        let queue = RetryQueue(store: store, transcription: stub, isOnline: { true }, currentProvider: { .gemini })
        stub.answerAll { _ in throw TranscriptionError.offline }
        let outcome = await queue.retrySingle(record(folder))
        XCTAssertEqual(outcome, .waitingForOriginalService)
        XCTAssertEqual(meta(folder).provider, "parakeet")
        await queue.drain()
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertEqual(meta(folder).status, .queuedForRetry)
    }

    func testManualRetryUsesTheChoiceAtTheClick() async throws {
        let settings = SettingsStore()
        let old = settings.transcriptionProvider
        defer { settings.setTranscriptionProvider(old) }
        settings.setTranscriptionProvider(.parakeet)
        let folder = try makeRow(.failed, code: "model")
        let router = RoutingTranscriptionService(gemini: stub, others: [.parakeet: ScriptedTranscription()])
        let queue = RetryQueue(store: store, transcription: SwitchBeforeRouting(router: router), isOnline: { true })
        let outcome = await queue.retrySingle(record(folder))
        XCTAssertEqual(outcome, .recovered)
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(folder).provider, "parakeet")
    }

    func testSwitchResetsTransientFailuresForLegacyRows() async throws {
        let folder = try makeRow(.queuedForRetry, code: "offline")
        let service = InterruptedRequest { [unowned self] in
            self.calls += 1
            guard self.calls == 1 else { return nil }
            await self.running?.drain(trigger: .apiKeyChanged)
            return .network("http_500")
        }
        running = RetryQueue(store: store, transcription: service, isOnline: { true },
                             currentProvider: { [unowned self] in self.calls == 0 ? .gemini : .openAI })
        await running?.drain()
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(meta(folder).status, .recovered)
        running = nil
    }

    func testOnlyConnectionFailuresGetAnotherTryOnReconnectOrLaunch() async throws {
        let lost = TranscriptionError.network(String(URLError.networkConnectionLost.rawValue))
        let cases: [(TranscriptionError, RetryQueue.DrainTrigger, Int)] = [
            (lost, .networkRestored, 2), (.timeout, .launch, 2), (lost, .apiKeyChanged, 1),
            (.network("http_500"), .networkRestored, 1), (.emptyTranscript, .launch, 1),
            (.localModel("failed"), .networkRestored, 1)
        ]
        for (error, trigger, expected) in cases {
            let folder = try makeRow(.queuedForRetry, code: "offline")
            calls = 0
            let interrupted = InterruptedRequest { [unowned self] in
                self.calls += 1
                guard self.calls == 1 else { return nil }
                await self.running?.drain(trigger: trigger)
                return error
            }
            running = RetryQueue(store: store, transcription: interrupted, isOnline: { true })
            await running?.drain(trigger: .transcriptionConfigChanged)
            XCTAssertEqual(calls, expected, "\(error) then \(trigger)")
            XCTAssertEqual(meta(folder).status, expected == 2 ? .recovered : .queuedForRetry)
            store.delete(id: record(folder).id, removeFolder: true)
            running = nil
        }
    }
}
