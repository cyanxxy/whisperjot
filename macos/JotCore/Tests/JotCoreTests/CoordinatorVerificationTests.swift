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

import XCTest
@testable import JotCore

@MainActor
final class CoordinatorVerificationTests: RetryFixture {
    typealias Capture = DictationCoordinatorTests.FakeCapture
    typealias Inserter = DictationCoordinatorTests.FakeInserter

    private func coordinator(
        capture: @escaping @MainActor () -> Capture,
        transcription: any TranscriptionServicing,
        inserter: Inserter
    ) -> DictationCoordinator {
        DictationCoordinator(
            audioFactory: capture, transcription: transcription, insertion: inserter,
            noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false }
        )
    }

    private func waitFor(_ description: String, _ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !ready() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for \(description)")
                throw CancellationError()
            }
            await Task.yield()
        }
    }

    func testRestartAfterCancel() async throws {
        try await checkRestart(refuseMarker: false)
    }

    func testRestartAfterRefusedCancelMarker() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["JOT_VERIFY"] != "1", "Run scripts/verify.sh for fault injection")
        try await checkRestart(refuseMarker: true)
    }

    func testQuitThenRecoverTwoSessions() async throws {
        for releaseFirst in [false, true] {
            for releaseSecond in [false, true] {
                for switched in [false, true] {
                    let a = Capture()
                    a.result = AudioCaptureResult(framesWritten: 192_000, durationSeconds: 12)
                    let b = Capture()
                    var captures = [a, b]
                    let endpoint = ScriptedTranscription()
                    let inserter = Inserter()
                    let c = coordinator(capture: { captures.removeFirst() }, transcription: endpoint, inserter: inserter)
                    XCTAssertTrue(c.handle(.begin))
                    try await waitFor("first capture") { a.started }
                    let old = try XCTUnwrap(c.activeSessionFolder)
                    try Data(repeating: 1, count: 384_000).write(to: FileLayout.audioCAF(in: old))
                    if releaseFirst { c.handle(.finalize) }
                    c.handle(.cancel)
                    XCTAssertTrue(c.handle(.begin))
                    let current = try XCTUnwrap(c.activeSessionFolder)
                    try await waitFor("second capture") { b.started }
                    try Data(repeating: 2, count: 32_000).write(to: FileLayout.audioCAF(in: current))
                    if releaseSecond { c.handle(.finalize) }
                    await c.prepareForTermination()
                    XCTAssertEqual(a.stopCount, 1)
                    XCTAssertEqual(b.stopCount, 1)
                    XCTAssertNil(inserter.insertedText)
                    XCTAssertEqual(endpoint.callCount, 0)
                    XCTAssertEqual(meta(old).status, .cancelled)
                    XCTAssertEqual(meta(current).status, .recorded)
                    let run = UUID()
                    for folder in [old, current] {
                        var previous = meta(folder)
                        previous.runID = run
                        XCTAssertTrue(previous.write(to: folder))
                        XCTAssertTrue(FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: folder).path))
                    }
                    let scanner = RecoveryScanner(
                        store: store, transcription: endpoint, audioRetentionDays: { 0 },
                        currentProvider: { switched ? .openAI : .gemini }
                    )
                    await scanner.scanAndRecover()
                    await scanner.scanAndRecover()
                    XCTAssertEqual(endpoint.calls, switched ? [] : [current.lastPathComponent])
                    XCTAssertEqual(meta(old).status, .cancelled)
                    XCTAssertEqual(meta(current).status, switched ? .queuedForRetry : .recovered)
                    XCTAssertTrue(store.retryableRecords().isEmpty)
                    XCTAssertEqual(store.records().count, 2)
                    XCTAssertTrue(store.deleteAll(removeFolders: true))
                }
            }
        }
    }

    // Snapshot synchronously on the owner before stop can finish, then again
    // after teardown. FileManager.setAttributes (Apple, checked 2026-12-26)
    // changes only the temporary session folder, leaving its old meta readable.
    private func checkRestart(refuseMarker: Bool) async throws {
        for released in [false, true] {
            for refuseFinal in [false, true] {
                let capture = Capture()
                capture.result = AudioCaptureResult(framesWritten: 192_000, durationSeconds: 12)
                let c = coordinator(capture: { capture }, transcription: stub, inserter: Inserter())
                XCTAssertTrue(c.handle(.begin))
                try await waitFor("recording") { capture.started }
                let folder = try XCTUnwrap(c.activeSessionFolder)
                try Data(repeating: 1, count: 384_000).write(to: FileLayout.audioCAF(in: folder))
                if released { c.handle(.finalize) }
                func writable(_ enabled: Bool) throws {
                    try FileManager.default.setAttributes([.posixPermissions: enabled ? 0o755 : 0o555],
                                                          ofItemAtPath: folder.path)
                }
                defer {
                    if FileManager.default.fileExists(atPath: folder.path) { XCTAssertNoThrow(try writable(true)) }
                }
                try writable(!refuseMarker)
                c.handle(.cancel)
                let acknowledged = c.state == .cancelled
                let pending = try XCTUnwrap(SessionMeta.read(from: folder))
                try writable(!refuseFinal)
                await c.prepareForTermination()
                try writable(true)
                let finished = try XCTUnwrap(SessionMeta.read(from: folder))
                for (cut, snapshot) in [("before stop", pending), ("after stop", finished)] {
                    // Simulate process replacement without changing the saved status.
                    var previous = snapshot
                    previous.runID = UUID()
                    XCTAssertTrue(previous.write(to: folder))
                    let before = stub.callCount
                    await RecoveryScanner(
                        store: store, transcription: stub, audioRetentionDays: { 0 }, currentProvider: { .gemini }
                    ).scanAndRecover()
                    let trace = "\(cut), released=\(released), refused marker=\(refuseMarker), refused final=\(refuseFinal)"
                    let calls = stub.callCount - before
                    let row = store.records().first
                    XCTAssertTrue(acknowledged && calls == 0 && row?.status == "cancelled" && store.retryableRecords().isEmpty,
                                  "\(trace), saved=\(snapshot.status), requests=\(calls), row=\(row?.status ?? "missing")")
                }
                XCTAssertTrue(store.delete(id: record(folder).id, removeFolder: true))
            }
        }
    }
}

extension CoordinatorVerificationTests {
    private enum DuringInsertion: CaseIterable { case leave, correct, delete, correctThenDelete }

    func testCancelledCaptureCannotReplaceTheNextDictation() async throws {
        let outcomes: [(InsertionOutcome, DictationOutcome, SessionMeta.Status)] = [
            (.inserted, .inserted, .inserted),
            (.fellBackToClipboard, .copiedToClipboard, .copiedToClipboard),
            (.frontmostChanged, .awaitingChip, .awaitingChip),
            (.blockedSecureField, .heldForSecureField, .heldSecure),
        ]
        for released in [false, true] {
            for seconds: Int64 in [9, 10] {
                for partial in [false, true] {
                    for action in DuringInsertion.allCases {
                        for outcome in outcomes {
                            try await handoff(released, seconds, partial, action, outcome)
                        }
                    }
                }
            }
        }
    }

    private func handoff(
        _ released: Bool, _ seconds: Int64, _ partial: Bool, _ action: DuringInsertion,
        _ outcome: (InsertionOutcome, DictationOutcome, SessionMeta.Status)
    ) async throws {
        let trace = "release=\(released), duration=\(seconds), partial=\(partial), \(action), \(outcome.0)"
        let first = Capture()
        first.result = AudioCaptureResult(framesWritten: seconds * 16_000, durationSeconds: Double(seconds))
        let second = Capture()
        let inserter = Inserter()
        inserter.outcome = outcome.0
        let endpoint = ScriptedTranscription { _ in
            TranscriptionResult(rawTranscript: "raw", cleanedTranscript: "clean", modelID: "stub", isPartial: partial)
        }
        var captures = [first, second]
        let c = coordinator(capture: { captures.removeFirst() }, transcription: endpoint, inserter: inserter)
        let db = try XCTUnwrap(store)
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        c.onSessionDiscard = { _ = db.delete(id: $0.uuidString, removeFolder: false) }
        XCTAssertTrue(c.handle(.begin), trace)
        try await waitFor("first capture") { first.started }
        let old = try XCTUnwrap(c.activeSessionFolder)
        // No suspension between these intents. The old stop's callbacks
        // must see the new session or an already completed one.
        if released { c.handle(.finalize) }
        c.handle(.cancel)
        XCTAssertTrue(c.handle(.begin), trace)
        let folder = try XCTUnwrap(c.activeSessionFolder)
        XCTAssertNotEqual(old, folder, trace)
        try await waitFor("second capture") { second.started }
        let id = record(folder).id
        let correct = action == .correct || action == .correctThenDelete
        let delete = action == .delete || action == .correctThenDelete
        var insertions = 0
        inserter.during = {
            insertions += 1
            guard let row = db.records().first(where: { $0.id == id }) else {
                return XCTFail("Words missing at insertion: \(trace)")
            }
            XCTAssertEqual(SessionMeta.read(from: folder)?.cleanedTranscript, "clean", trace)
            XCTAssertEqual(row.displayText, "clean", trace)
            if correct { XCTAssertTrue(db.updateTranscript(of: row, to: "fix"), trace) }
            if delete { XCTAssertTrue(db.delete(id: id, removeFolder: true), trace) }
        }
        c.handle(.finalize)
        try await waitFor("second outcome") { c.state.isTerminal }
        await c.prepareForTermination()
        XCTAssertEqual(endpoint.calls, [folder.lastPathComponent], trace)
        XCTAssertEqual(insertions, 1, trace)
        XCTAssertEqual(inserter.allowedSubmit, !partial, trace)
        XCTAssertEqual(c.state, .done(outcome.1), trace)
        XCTAssertEqual(first.stopCount, 1, trace)
        XCTAssertEqual(second.stopCount, 1, trace)
        let expected = delete ? nil : (correct ? "fix" : "clean")
        XCTAssertEqual(c.lastResult, expected, trace)
        let saved = SessionMeta.read(from: folder)
        XCTAssertEqual(saved?.cleanedTranscript, expected, trace)
        XCTAssertEqual(saved?.status, delete ? nil : outcome.2, trace)
        XCTAssertEqual(saved?.rawTranscript, delete ? nil : "raw", trace)
        XCTAssertEqual(saved?.isPartial, delete ? nil : partial, trace)
        XCTAssertEqual(SessionMeta.read(from: old)?.status, seconds < 10 ? nil : .cancelled, trace)
        XCTAssertEqual(try db.record(id: id)?.displayText, expected, trace)
        db.reindex()
        XCTAssertEqual(try db.record(id: id)?.displayText, expected, trace)
        XCTAssertEqual(db.records().count, (seconds < 10 ? 0 : 1) + (delete ? 0 : 1), trace)
        XCTAssertTrue(db.deleteAll(removeFolders: true))
    }
}
