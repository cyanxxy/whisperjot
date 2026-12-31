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
final class HistoryProtectionVerificationTests: RetryFixture {
    private let files = FileManager.default

    private func queue(_ provider: SettingsStore.TranscriptionProvider = .gemini) -> RetryQueue {
        RetryQueue(store: store, transcription: stub, isOnline: { true }, audioRetentionDays: { 0 },
                   currentProvider: { provider })
    }

    private func recover(days: Int = 0) async {
        await RecoveryScanner(store: store, transcription: stub, audioRetentionDays: { days },
                              currentProvider: { .gemini }).scanAndRecover()
    }

    func testFailedLocalRetryOfSalvagedAudioNeverReachesTheCloud() async throws {
        let folder = try makeRow(.failed, code: "local_model")
        try files.removeItem(at: FileLayout.metaJSON(in: folder))
        store.reindex()
        let row = try XCTUnwrap(store.records().first)
        XCTAssertEqual(row.errorCode, "meta_unreadable")
        let before = meta(folder)
        stub.answerAll { _ in throw TranscriptionError.localModel("fixture") }
        let result = await queue(.parakeet).retrySingle(row)
        XCTAssertEqual(result, .manualRetryRequired)
        XCTAssertEqual(meta(folder), before)
        store = try HistoryStore.standard()
        await recover()
        for trigger in RetryQueue.DrainTrigger.allCases { await queue().drain(trigger: trigger) }
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
        stub.answerAll { _ in .init(rawTranscript: "test", cleanedTranscript: "Test.", modelID: "test") }
        let success = await queue(.parakeet).retrySingle(row)
        XCTAssertEqual(success, .recovered)
        XCTAssertEqual(meta(folder).provider, "parakeet")
    }

    func testFailedOneTimeRequestsPreserveEveryManualOnlyDecision() async throws {
        let manual: [(SessionMeta.Status, String?)] = [
            (.cancelled, nil), (.failed, "meta_unreadable"), (.failed, "manual_retry"),
            (.queuedForRetry, "recovered"), (.failed, "no_speech")
        ]
        let failures: [TranscriptionError] = [
            .offline, .timeout, .localModel("fixture"), .auth, .rateLimitedDaily,
            .rateLimitedTransient, .retryAfter(clock), .accountAction, .modelUnavailable(model: "test", detail: nil)
        ]
        for (status, code) in manual {
            for error in failures {
                let folder = try makeRow(status, code: code)
                var before = meta(folder)
                before.retryAttempts = 3
                before.audioDurationSeconds = 12
                before.firstRetryAt = before.startedAt
                before.lastRetryAt = before.startedAt
                before.retryNotBefore = before.startedAt
                XCTAssertTrue(store.persist(meta: before, folder: folder))
                let retry = queue()
                let calls = stub.callCount
                retry.onDrainBlocked = { _, _ in XCTFail("No queue notice for \(error)") }
                stub.answerAll { _ in throw error }
                let result = await retry.retrySingle(record(folder))
                XCTAssertEqual(result, .manualRetryRequired, "\(status) \(error)")
                store = try HistoryStore.standard()
                await recover()
                for trigger in RetryQueue.DrainTrigger.allCases { await queue().drain(trigger: trigger) }
                XCTAssertEqual(stub.callCount, calls + 1)
                XCTAssertEqual(meta(folder), before)
                XCTAssertTrue(FileLayout.hasAudio(in: folder))
                XCTAssertTrue(store.delete(id: before.id.uuidString, removeFolder: true))
            }
        }
    }

    func testOnlyIndexedWordsSurviveRecoveryEvenWhileRepairIsRefused() async throws {
        let folder = try makeRow(.recorded)
        var answer = meta(folder)
        answer.status = .transcribing
        answer.rawTranscript = "spoken"
        answer.cleanedTranscript = "edited"
        answer.errorCode = SessionMeta.partialTranscriptCode
        store.upsert(meta: answer, folder: folder)
        // The metadata file is readable but atomic replacements fail.
        try writable(false, folder)
        defer { try? writable(true, folder) }
        await recover(days: -1)
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(store.records().first?.displayText, "edited")
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
        try writable(true, folder)
        await recover(days: -1)
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(meta(folder).status, .recovered)
        XCTAssertEqual(meta(folder).rawTranscript, "spoken")
        XCTAssertTrue(meta(folder).isPartial)
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
    }

    func testDiscardedShortClipCannotReturnAsAnInterruption() async throws {
        let capture = DictationCoordinatorTests.FakeCapture()
        capture.result = AudioCaptureResult(framesWritten: 3200, durationSeconds: 0.2)
        let coordinator = DictationCoordinator(audioFactory: { capture }, transcription: stub,
            insertion: DictationCoordinatorTests.FakeInserter(), currentProvider: { .gemini },
            secureInputActive: { false })
        XCTAssertTrue(coordinator.handle(.begin))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !capture.started && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(capture.started)
        let folder = try XCTUnwrap(coordinator.activeSessionFolder)
        try Data(repeating: 1, count: 6400).write(to: FileLayout.audioCAF(in: folder))
        try Data().write(to: root.appendingPathComponent("removed"))
        coordinator.onSessionUpdate = { [self] saved, path in
            store.upsert(meta: saved, folder: path)
            if saved.status == .recorded {
                do { try writable(false, path) } catch { XCTFail("Could not refuse metadata writes: \(error)") }
            }
        }
        defer { try? writable(true, folder) }
        coordinator.handle(.finalize)
        while !coordinator.state.isTerminal && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(coordinator.state, .done(.silent))
        try writable(true, folder)
        var interrupted = meta(folder)
        XCTAssertEqual(interrupted.status, .cancelled)
        XCTAssertEqual(interrupted.errorCode, "cancel_pending")
        interrupted.runID = UUID()
        XCTAssertTrue(interrupted.write(to: folder))
        await recover()
        XCTAssertEqual(stub.callCount, 0)
    }

    func testDiscardSelectionExcludesARecoveredRowAndANewArrival() async throws {
        let a = try makeRow(.failed, code: "timeout")
        let b = try makeRow(.failed, code: "bad_request")
        let frozen = store.records()
        await queue().drain()
        let c = try makeRow(.failed, code: "bad_request")
        let report = store.discardAttention(frozen, sparing: nil)
        XCTAssertEqual(report.deleted, 1)
        XCTAssertEqual(report.skipped, 1)
        XCTAssertEqual(report.failed, 0)
        store.reindex()
        XCTAssertTrue(FileLayout.hasAudio(in: a))
        XCTAssertFalse(FileLayout.hasAudio(in: b))
        XCTAssertTrue(FileLayout.hasAudio(in: c))
        XCTAssertEqual(store.records().compactMap(\.rawTranscript), ["hello"])
    }

    func testSavingAnUnrefreshedFixCannotReplaceANewRetry() async throws {
        let folder = try makeRow(.inserted, transcript: "before")
        let shown = record(folder)
        let outcome = await queue().retrySingle(shown)
        XCTAssertEqual(outcome, .recovered)
        XCTAssertFalse(store.updateTranscript(of: shown, to: "my draft"))
        XCTAssertEqual(meta(folder).cleanedTranscript, "Hello.")
    }

    func testNeverRemovesAnOrphanedUploadWithTheMaster() throws {
        let folder = try makeRow(.inserted, transcript: "complete")
        let orphan = folder.appendingPathComponent("audio.\(UUID().uuidString).flac")
        try Data("fLaC".utf8).write(to: orphan)
        RetentionPolicy.purgeAudioIfNeverKeep(meta: meta(folder), folder: folder, audioRetentionDays: -1)
        XCTAssertFalse(files.fileExists(atPath: orphan.path))
    }

    private func writable(_ enabled: Bool, _ folder: URL) throws {
        try files.setAttributes([.posixPermissions: enabled ? 0o755 : 0o555], ofItemAtPath: folder.path)
    }
}

extension HistoryProtectionVerificationTests {
    func testReceiptsAndPartialFlagsSurviveFileRepair() async throws {
        for receipt in [SessionMeta.Status.inserted, .copiedToClipboard, .heldSecure, .awaitingChip] {
            for partial in [false, true] {
                let folder = try makeRow(.recorded)
                var initial = meta(folder)
                initial.provider = "parakeet"
                initial.requestedModel = "chosen-before-capture"
                XCTAssertTrue(initial.write(to: folder))
                var indexed = initial
                indexed.status = receipt
                indexed.pipelineSeconds = 1.75
                indexed.rawTranscript = "spoken"
                indexed.cleanedTranscript = "clean"
                indexed.errorCode = partial ? SessionMeta.partialTranscriptCode : nil
                store.upsert(meta: indexed, folder: folder)
                for _ in 0..<2 {
                    await recover(days: -1)
                    XCTAssertEqual(meta(folder), indexed)
                    XCTAssertEqual(FileLayout.hasAudio(in: folder), partial)
                    XCTAssertEqual(try store.record(id: indexed.id.uuidString)?.displayText, "clean")
                }
                XCTAssertTrue(store.delete(id: initial.id.uuidString, removeFolder: true))
            }
        }
        XCTAssertEqual(stub.callCount, 0)
    }

    func testLiveAndFutureFilesStayUntouchedEvenWithIndexedWords() async throws {
        for live in [true, false] {
            for state in [SessionMeta.Status.recording, .recorded, .transcribing] {
                let folder = try makeRow(state)
                var disk = meta(folder)
                if live { disk.runID = SessionMeta.currentRunID } else { disk.schemaVersion = 2 }
                XCTAssertTrue(disk.write(to: folder))
                var indexed = disk
                indexed.rawTranscript = "indexed"
                indexed.cleanedTranscript = "Indexed."
                store.upsert(meta: indexed, folder: folder)
                let before = try Data(contentsOf: FileLayout.metaJSON(in: folder))
                await recover(days: -1)
                XCTAssertEqual(try Data(contentsOf: FileLayout.metaJSON(in: folder)), before)
                XCTAssertEqual(try store.record(id: disk.id.uuidString)?.displayText, "Indexed.")
                XCTAssertTrue(FileLayout.hasAudio(in: folder))
                if !live {
                    XCTAssertEqual(store.saveCorrection(of: DictationRecord(meta: indexed, folder: folder), to: "other"),
                                   .unavailable)
                }
                XCTAssertTrue(store.delete(id: disk.id.uuidString, removeFolder: true))
            }
        }
        XCTAssertEqual(stub.callCount, 0)
    }

    func testAnIDInADifferentFolderCannotProvideTheWordsOrConsent() async throws {
        let folder = try makeRow(.recorded)
        let other = try makeRow(.inserted, transcript: "unrelated")
        var wrong = meta(folder)
        wrong.rawTranscript = "other"
        wrong.cleanedTranscript = "Other."
        wrong.status = .inserted
        store.upsert(meta: wrong, folder: other)
        store.reindex(folders: [folder])
        XCTAssertNil(meta(folder).rawTranscript)
        XCTAssertEqual(store.saveCorrection(of: DictationRecord(meta: wrong, folder: folder), to: "fix"), .unavailable)
        XCTAssertEqual(meta(other).rawTranscript, "unrelated")
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
        XCTAssertEqual(stub.callCount, 0)
    }

    func testRetryRechecksTheCurrentFileAfterSuccessAndFailure() async throws {
        for manual in [true, false] {
            for fails in [true, false] {
                for change in ["occupied", "unreadable", "future", "missing"] {
                    let folder = try makeRow(.queuedForRetry, code: "offline")
                    let row = record(folder)
                    let original = meta(folder)
                    let file = FileLayout.metaJSON(in: folder)
                    let before = try Data(contentsOf: file)
                    stub.answer(folder) { _ in
                        var next = original
                        switch change {
                        case "occupied": next.id = UUID()
                        case "future": next.schemaVersion = 2
                        case "unreadable":
                            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
                        default: try FileManager.default.removeItem(at: file)
                        }
                        if next != original { XCTAssertTrue(next.write(to: folder)) }
                        if fails { throw TranscriptionError.timeout }
                        return .init(rawTranscript: "late", cleanedTranscript: "Late.", modelID: "fixture")
                    }
                    let calls = stub.callCount
                    if manual {
                        let outcome = await queue().retrySingle(row)
                        XCTAssertEqual(outcome, change == "occupied" ? .deleted : .detailsUnavailable)
                    } else {
                        await queue().drain()
                    }
                    XCTAssertEqual(stub.callCount, calls + 1)
                    switch change {
                    case "occupied": XCTAssertNotEqual(meta(folder).id, original.id)
                    case "future": XCTAssertEqual(meta(folder).schemaVersion, 2)
                    case "unreadable":
                        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                        XCTAssertEqual(try Data(contentsOf: file), before)
                    default: XCTAssertFalse(files.fileExists(atPath: file.path))
                    }
                    XCTAssertTrue(FileLayout.hasAudio(in: folder))
                    XCTAssertNil(try store.record(id: row.id)?.rawTranscript)
                    XCTAssertTrue(store.delete(id: row.id, removeFolder: true))
                }
            }
        }
    }

    func testAnIndexedAnswerCannotBecomeAnotherAutomaticRequest() async throws {
        let folder = try makeRow(.queuedForRetry, code: "offline")
        var known = meta(folder)
        known.status = .heldSecure
        known.rawTranscript = "kept"
        known.cleanedTranscript = "Kept."
        known.errorCode = SessionMeta.partialTranscriptCode
        store.upsert(meta: known, folder: folder)
        let row = try XCTUnwrap(store.records().first)
        stub.answerAll { _ in throw TranscriptionError.timeout }
        let outcome = await queue().retrySingle(row)
        XCTAssertEqual(outcome, .failedKeptText)
        await queue().drain()
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertTrue(store.updateTranscript(of: row, to: "my correction"))
        XCTAssertEqual(meta(folder).status, .heldSecure)
        XCTAssertTrue(meta(folder).isPartial)
        XCTAssertEqual(meta(folder).cleanedTranscript, "my correction")
    }

    func testPartialSecondOpinionCannotReplaceLegacyCleanedOnlyWords() async throws {
        let folder = try makeRow(.inserted)
        var old = meta(folder)
        old.schemaVersion = nil
        old.cleanedTranscript = "The complete legacy answer"
        XCTAssertTrue(old.write(to: folder))
        store.reindex()
        let row = try XCTUnwrap(store.records().first)
        XCTAssertNil(row.rawTranscript)
        stub.answerAll { _ in
            .init(rawTranscript: "The", cleanedTranscript: "The", modelID: "test", isPartial: true)
        }
        let outcome = await queue().retrySingle(row)
        XCTAssertEqual(outcome, .failedKeptText)
        XCTAssertEqual(stub.callCount, 1)
        store.reindex()
        XCTAssertEqual(meta(folder), old)
        XCTAssertEqual(try store.record(id: row.id)?.displayText, old.cleanedTranscript)
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
    }

    func testBackgroundCommitCannotReplaceAnotherSessionOrRecreateADeletedRow() throws {
        let folder = try makeRow(.queuedForRetry, code: "offline")
        var late = meta(folder)
        var replacement = late
        replacement.id = UUID()
        XCTAssertTrue(replacement.write(to: folder))
        late.rawTranscript = "late"
        late.cleanedTranscript = "Late."
        late.status = .recovered
        XCTAssertFalse(store.persist(meta: late, folder: folder))
        HistoryStore.indexAndPurge(meta: late, folder: folder, store: store, audioRetentionDays: -1)
        XCTAssertEqual(meta(folder), replacement)
        XCTAssertNil(try store.record(id: late.id.uuidString)?.rawTranscript)
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
        XCTAssertTrue(store.deleteAll(removeFolders: true))
        HistoryStore.indexAndPurge(meta: late, folder: folder, store: store, audioRetentionDays: -1)
        XCTAssertTrue(store.records().isEmpty)
    }

    func testMissingAudioAndFutureMetadataCannotChangeConsent() async throws {
        let folder = try makeRow(.failed, code: "no_speech", audio: false)
        let original = meta(folder)
        let missing = await queue().retrySingle(record(folder))
        XCTAssertEqual(missing, .audioGone(hasText: false))
        XCTAssertEqual(meta(folder), original)
        var newer = original
        newer.schemaVersion = 2
        newer.status = .recorded
        XCTAssertTrue(newer.write(to: folder))
        let unavailable = await queue().retrySingle(record(folder))
        XCTAssertEqual(unavailable, .detailsUnavailable)
        XCTAssertEqual(meta(folder), newer)
        XCTAssertEqual(stub.callCount, 0)
    }
}

extension HistoryProtectionVerificationTests {
    func testCleanupOfMovedAndMarkedDiscardsWithoutAnIndex() throws {
        let moved = try makeRow(.recorded)
        let marked = try makeRow(.silent, code: "discarded")
        let interrupted = try makeRow(.recorded)
        let pending = try makeRow(.cancelled, code: "cancel_pending")
        let removed = root.appendingPathComponent("removed")
        try files.createDirectory(at: removed, withIntermediateDirectories: false)
        let leftover = removed.appendingPathComponent(UUID().uuidString)
        let unrelated = removed.appendingPathComponent("keep")
        try files.moveItem(at: moved, to: leftover)
        try files.createDirectory(at: unrelated, withIntermediateDirectories: false)
        store = nil
        HistoryStore.finishDiscardCleanup()
        HistoryStore.finishDiscardCleanup()
        RetentionPolicy(audioRetentionDays: 0).purgeExpiredAudio(cleanOrphans: true)
        XCTAssertFalse(files.fileExists(atPath: leftover.path))
        XCTAssertFalse(files.fileExists(atPath: marked.path))
        XCTAssertTrue(files.fileExists(atPath: unrelated.path))
        XCTAssertTrue(FileLayout.hasAudio(in: interrupted))
        XCTAssertTrue(FileLayout.hasAudio(in: pending))
    }

    func testCleanupNeverFollowsARedirectedRemovalDirectory() throws {
        let unrelated = root.appendingPathComponent("unrelated", isDirectory: true)
        let sentinel = unrelated.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let data = sentinel.appendingPathComponent("keep")
        try files.createDirectory(at: sentinel, withIntermediateDirectories: true)
        try Data([1]).write(to: data)
        try files.createSymbolicLink(at: root.appendingPathComponent("removed"), withDestinationURL: unrelated)
        HistoryStore.finishDiscardCleanup()
        store.reindex()
        XCTAssertEqual(try Data(contentsOf: data), Data([1]))
        let row = try makeRow(.failed, code: "timeout")
        XCTAssertFalse(store.delete(id: record(row).id, removeFolder: true))
        XCTAssertTrue(FileLayout.hasAudio(in: row))
    }

    func testBlockedDiscardStaysHiddenUntilCleanupCanFinish() async throws {
        // A 12-second silent clip must never surface as a recoverable long Esc.
        for cancel in [false, true] {
            let capture = DictationCoordinatorTests.FakeCapture()
            let seconds = cancel ? 1 : 12
            capture.result = AudioCaptureResult(framesWritten: Int64(seconds * 16000), durationSeconds: Double(seconds))
            let service = DictationCoordinatorTests.FakeTranscription(result: .failure(.noSpeech))
            let c = DictationCoordinator(audioFactory: { capture }, transcription: service,
                insertion: DictationCoordinatorTests.FakeInserter(), currentProvider: { .gemini },
                secureInputActive: { false })
            XCTAssertTrue(c.handle(.begin))
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !capture.started && ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertTrue(capture.started)
            let folder = try XCTUnwrap(c.activeSessionFolder)
            let blocked = root.appendingPathComponent("removed")
            if files.fileExists(atPath: blocked.path) { try files.removeItem(at: blocked) }
            try Data().write(to: blocked)
            try Data(repeating: 1, count: seconds * 32000).write(to: FileLayout.audioCAF(in: folder))
            let observation = c.$state.sink { state in
                if state == .done(.silent) { XCTAssertEqual(SessionMeta.read(from: folder)?.errorCode, "discarded") }
            }
            c.handle(cancel ? .cancel : .finalize)
            while (!c.state.isTerminal || c.needsTerminationGrace) && ContinuousClock.now < deadline {
                await Task.yield()
            }
            withExtendedLifetime(observation) {
                XCTAssertEqual(c.state, cancel ? .cancelled : .done(.silent))
            }
            XCTAssertEqual(meta(folder).status, .silent)
            XCTAssertEqual(meta(folder).errorCode, "discarded")
            await recover()
            XCTAssertTrue(store.records().isEmpty)
            try files.removeItem(at: blocked)
            await recover()
            await queue().drain()
            XCTAssertFalse(files.fileExists(atPath: folder.path))
            XCTAssertTrue(store.allIDsForTesting().isEmpty)
            XCTAssertEqual(stub.callCount, 0)
        }
    }

    func testFailedNewSessionCannotDiscardAnOlderCancelStillDraining() async throws {
        let capture = DictationCoordinatorTests.FakeCapture()
        capture.result = AudioCaptureResult(framesWritten: 192000, durationSeconds: 12)
        let c = DictationCoordinator(audioFactory: { capture }, transcription: stub,
            insertion: DictationCoordinatorTests.FakeInserter(), currentProvider: { .gemini },
            secureInputActive: { false })
        XCTAssertTrue(c.handle(.begin))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !capture.started && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(capture.started)
        let folder = try XCTUnwrap(c.activeSessionFolder)
        try Data(repeating: 1, count: 384_000).write(to: FileLayout.audioCAF(in: folder))
        // Two gestures in the same main actor turn, before A's stop can run.
        c.handle(.cancel)
        let blocked = root.appendingPathComponent("blocked-root")
        try Data().write(to: blocked)
        FileLayout.overrideRoot = blocked
        XCTAssertFalse(c.handle(.begin))
        XCTAssertEqual(c.state, .failed(.storage))
        FileLayout.overrideRoot = root
        await c.prepareForTermination()
        let old = try XCTUnwrap(SessionMeta.read(from: folder))
        XCTAssertEqual(old.status, .cancelled)
        XCTAssertEqual(old.audioDurationSeconds, 12)
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
    }
}

extension HistoryProtectionVerificationTests {
    func testDiscardRequiresBothStoresAndAStableVisibleSelection() throws {
        for change in ["file", "index", "status", "code", "duration", "missing", "corrupt", "unreadable",
                       "future", "live", "moved", "deleted", "spared", "occupied", "counter", "none"] {
            let folder = try makeRow(.failed, code: "timeout")
            let row = record(folder)
            let file = FileLayout.metaJSON(in: folder)
            var now = meta(folder)
            switch change {
            case "file":
                now.rawTranscript = "saved"
                XCTAssertTrue(now.write(to: folder))
            case "index":
                now.cleanedTranscript = "saved"
                store.upsert(meta: now, folder: folder)
            case "status":
                now.status = .queuedForRetry
                XCTAssertTrue(store.persist(meta: now, folder: folder))
            case "code":
                now.errorCode = "auth"
                XCTAssertTrue(store.persist(meta: now, folder: folder))
            case "duration":
                now.audioDurationSeconds = 20
                XCTAssertTrue(store.persist(meta: now, folder: folder))
            case "missing": try files.removeItem(at: file)
            case "corrupt": try Data("{".utf8).write(to: file)
            case "unreadable": try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
            case "future":
                now.schemaVersion = 2
                XCTAssertTrue(now.write(to: folder))
            case "live":
                now.status = .transcribing
                XCTAssertTrue(now.write(to: folder))
            case "moved":
                let other = try makeRow(.failed, code: "timeout")
                store.upsert(meta: now, folder: other)
            case "deleted": XCTAssertTrue(store.delete(id: row.id, removeFolder: true))
            case "occupied":
                now.id = UUID()
                XCTAssertTrue(now.write(to: folder))
            case "counter":
                now.retryAttempts = 2
                XCTAssertTrue(store.persist(meta: now, folder: folder))
            default: break
            }
            let eligible = change == "counter" || change == "none"
            let report = store.discardAttention([row], sparing: change == "spared" ? folder : nil)
            XCTAssertEqual(report.deleted, eligible ? 1 : 0, change)
            XCTAssertEqual(report.skipped, eligible ? 0 : 1, change)
            XCTAssertEqual(report.failed, 0, change)
            XCTAssertEqual(FileLayout.hasAudio(in: folder), !eligible && change != "deleted", change)
            XCTAssertTrue(store.deleteAll(removeFolders: true))
        }
    }

    func testDiscardCannotSelectSalvagedWordsOrExpandAFilteredSelection() throws {
        let protected = try makeRow(.failed, code: "meta_unreadable", transcript: "survived")
        let chosen = try makeRow(.failed, code: "timeout")
        let hidden = try makeRow(.failed, code: "timeout")
        var named = meta(chosen)
        named.targetAppName = "Research"
        XCTAssertTrue(store.persist(meta: named, folder: chosen))
        let frozen = store.records(matching: "Research").filter(\.needsAttention)
        XCTAssertEqual(frozen.count, 1)
        XCTAssertFalse(record(protected).needsAttention)
        let blocked = root.appendingPathComponent("removed")
        try Data().write(to: blocked)
        XCTAssertEqual(store.discardAttention(frozen, sparing: nil).failed, 1)
        XCTAssertTrue(FileLayout.hasAudio(in: chosen))
        try files.removeItem(at: blocked)
        XCTAssertEqual(store.discardAttention(frozen, sparing: nil).deleted, 1)
        store.reindex()
        XCTAssertTrue(FileLayout.hasAudio(in: hidden))
        XCTAssertTrue(FileLayout.hasAudio(in: protected))
        XCTAssertEqual(store.records().compactMap(\.rawTranscript), ["survived"])
    }

    func testDraftRequiresConfirmationOfTheExactNewAnswer() async throws {
        for refreshed in [false, true] {
            let folder = try makeRow(.inserted, transcript: "old")
            let row = record(folder)
            var draft = HistoryDraft()
            draft.begin(on: row)
            draft.text = "mine"
            var learned: [String] = []
            let save: (DictationRecord, String, String) -> HistoryCorrection = { [self] expected, original, fixed in
                let result = store.saveCorrection(of: expected, to: fixed)
                if case .saved = result { learned.append(original) }
                return result
            }
            let reply = await queue().retrySingle(row)
            XCTAssertEqual(reply, .recovered)
            if refreshed { draft.refresh(record(folder)) }
            draft.save(using: save)
            let first = try XCTUnwrap(draft.conflict)
            XCTAssertEqual(first.displayText, "Hello.")
            XCTAssertEqual(draft.text, "mine")
            XCTAssertTrue(learned.isEmpty)
            var rawChanged = meta(folder)
            rawChanged.rawTranscript = "different raw"
            XCTAssertTrue(store.persist(meta: rawChanged, folder: folder))
            draft.save(replacing: first, using: save)
            let next = try XCTUnwrap(draft.conflict)
            XCTAssertEqual(next.rawTranscript, "different raw")
            XCTAssertEqual(draft.text, "mine")
            draft.save(replacing: first, using: save)
            XCTAssertTrue(learned.isEmpty)
            draft.save(replacing: next, using: save)
            XCTAssertEqual(learned, ["old"])
            XCTAssertEqual(meta(folder).rawTranscript, "different raw")
            draft.begin(on: try XCTUnwrap(draft.latest))
            draft.text = "second fix"
            draft.refresh(try XCTUnwrap(store.record(id: row.id)))
            XCTAssertNil(draft.conflict)
            draft.save(using: save)
            XCTAssertEqual(learned, ["old", "mine"])
            store.reindex()
            XCTAssertEqual(try store.record(id: row.id)?.displayText, "second fix")
            XCTAssertEqual(meta(folder).rawTranscript, "different raw")
        }
    }

    func testRestoredTextCannotBypassAnOlderEditorsVersionCheck() throws {
        let folder = try makeRow(.inserted, transcript: "old")
        let older = record(folder)
        XCTAssertTrue(store.updateTranscript(of: older, to: "other"))
        XCTAssertTrue(store.updateTranscript(of: record(folder), to: "old"))
        store.reindex()
        guard case .conflict(let current) = store.saveCorrection(of: older, to: "mine") else {
            return XCTFail("An accepted edit retains its revision even when it restores older words")
        }
        XCTAssertEqual(current.displayText, older.displayText)
        XCTAssertNotEqual(current.correctionID, older.correctionID)
        XCTAssertEqual(try store.record(id: older.id)?.correctionID, current.correctionID)
    }

    func testUpgradingThePreviousIndexKeepsItsRowsAndSupportsCorrectionRevisions() throws {
        let folder = try makeRow(.inserted, transcript: "before upgrade")
        let id = record(folder).id
        store = nil
        // SQLite ALTER TABLE and CLI, Foundation Process and GRDB 7.12.1
        // DatabaseMigrator, checked 2026-12-31. Recreate v2 in the fixture only.
        let previous = Process()
        previous.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        previous.arguments = ["-init", "/dev/null", "-bail", root.appendingPathComponent("history.sqlite").path, """
            BEGIN;
            ALTER TABLE dictation DROP COLUMN correctionID;
            DELETE FROM grdb_migrations WHERE identifier = 'v3-correctionID';
            COMMIT;
            """]
        try previous.run()
        previous.waitUntilExit()
        XCTAssertEqual(previous.terminationStatus, 0)
        store = try HistoryStore.standard()
        let before = try XCTUnwrap(store.record(id: id))
        XCTAssertEqual(before.displayText, "before upgrade")
        XCTAssertNil(before.correctionID)
        XCTAssertTrue(store.updateTranscript(of: before, to: "corrected"))
        store = try HistoryStore.standard()
        let after = try XCTUnwrap(store.record(id: id))
        XCTAssertEqual(after.displayText, "corrected")
        XCTAssertNotNil(after.correctionID)
        XCTAssertEqual(meta(folder).correctionID, after.correctionID)
    }

    func testKeepMyDraftCanRestoreTheOriginalOverANewerAnswer() async throws {
        let folder = try makeRow(.inserted, transcript: "meet Monday")
        let shown = record(folder)
        var editor = HistoryDraft()
        editor.begin(on: shown)
        stub.answerAll { _ in .init(rawTranscript: "meat monday", cleanedTranscript: "Meat Monday", modelID: "test") }
        let outcome = await queue().retrySingle(shown)
        XCTAssertEqual(outcome, .recovered)
        editor.refresh(record(folder))
        let conflict = try XCTUnwrap(editor.conflict)
        var writes = 0
        editor.save(replacing: conflict) { [self] expected, original, fixed in
            XCTAssertEqual(original, "meet Monday")
            XCTAssertEqual(fixed, original)
            writes += 1
            return store.saveCorrection(of: expected, to: fixed)
        }
        XCTAssertEqual(writes, 1)
        XCTAssertFalse(editor.editing)
        store.reindex()
        XCTAssertEqual(try store.record(id: shown.id)?.displayText, "meet Monday")
        XCTAssertEqual(meta(folder).rawTranscript, "meat monday")
        XCTAssertNotNil(meta(folder).correctionID)
    }

    func testAnApparentlyEqualDraftStillRequiresTheCurrentAnswer() throws {
        let folder = try makeRow(.inserted, transcript: "old")
        var editor = HistoryDraft()
        editor.begin(on: record(folder))
        editor.text = "mine"
        var answer = meta(folder)
        answer.cleanedTranscript = "mine"
        XCTAssertTrue(store.persist(meta: answer, folder: folder))
        editor.refresh(record(folder))
        let first = try XCTUnwrap(editor.conflict)
        answer.cleanedTranscript = "a later answer"
        XCTAssertTrue(store.persist(meta: answer, folder: folder))
        editor.save(replacing: first) { [self] expected, _, fixed in store.saveCorrection(of: expected, to: fixed) }
        XCTAssertTrue(editor.editing)
        XCTAssertEqual(editor.text, "mine")
        XCTAssertEqual(editor.conflict?.displayText, "a later answer")
        XCTAssertNil(meta(folder).correctionID)
    }
}

extension HistoryProtectionVerificationTests {
    func testStartupReclaimsOnlyOwnedInactiveUploadsUnderEveryPolicy() throws {
        clock = Date(timeIntervalSince1970: 1_798_900_000)
        let source = try AppleSpeechTests.writeSilentCAF()
        defer { try? files.removeItem(at: source) }
        for (days, age) in [(-1, 60), (0, 172800), (1, 86399), (1, 86400), (1, 86401)] {
            for state in ["complete", "partial", "none"] {
                let folder = try makeRow(state == "none" ? .failed : .inserted,
                                         code: state == "partial" ? "partial" : nil,
                                         transcript: state == "none" ? nil : "test", audio: false, age: Double(age))
                try files.copyItem(at: source, to: FileLayout.audioCAF(in: folder))
                let legacy = FileLayout.audioFLAC(in: folder)
                let old = folder.appendingPathComponent("audio.\(UUID().uuidString).flac")
                let orphan = folder.appendingPathComponent("audio.\(UUID().uuidString).\(UUID().uuidString).flac")
                let active = RetentionPolicy.uploadURL(in: folder)
                let unrelated = folder.appendingPathComponent("copy.flac")
                let invalid = folder.appendingPathComponent("audio.\(String(repeating: "g", count: 36)).flac")
                let directory = folder.appendingPathComponent("audio.\(UUID().uuidString).flac")
                let link = folder.appendingPathComponent("audio.\(UUID().uuidString).flac")
                let sentinel = directory.appendingPathComponent("inside")
                try files.createDirectory(at: directory, withIntermediateDirectories: false)
                try files.createSymbolicLink(at: link, withDestinationURL: sentinel)
                for file in [legacy, old, orphan, active, unrelated, invalid, sentinel] {
                    try Data("keep".utf8).write(to: file)
                }
                let policy = RetentionPolicy(audioRetentionDays: days)
                let masterDue = (days == -1 && state == "complete") || (days == 1 && age > 86400 && state != "none")
                let removed = policy.purgeExpiredAudio(now: clock, cleanOrphans: true)
                XCTAssertEqual(removed, masterDue ? 4 : 3)
                XCTAssertEqual(FileLayout.hasAudio(in: folder), !masterDue)
                for file in [legacy, old, orphan] { XCTAssertFalse(files.fileExists(atPath: file.path)) }
                for file in [active, unrelated, invalid, link, sentinel] {
                    XCTAssertEqual(try Data(contentsOf: file), Data("keep".utf8))
                }
                XCTAssertEqual(policy.purgeExpiredAudio(now: clock, cleanOrphans: true), 0)
                XCTAssertTrue(store.deleteAll(removeFolders: true))
            }
        }
    }

    func testKeepTheOnlyRecoverableUploadAndCountOnlySuccessfulRemovals() throws {
        let folder = try makeRow(.failed, audio: false)
        let orphan = folder.appendingPathComponent("audio.\(UUID().uuidString).flac")
        try Data("test".utf8).write(to: orphan)
        let policy = RetentionPolicy(audioRetentionDays: -1)
        XCTAssertEqual(policy.purgeExpiredAudio(cleanOrphans: true), 0)
        XCTAssertTrue(files.fileExists(atPath: orphan.path))
        try Data().write(to: FileLayout.audioCAF(in: folder))
        XCTAssertEqual(policy.purgeExpiredAudio(cleanOrphans: true), 0)
        XCTAssertTrue(files.fileExists(atPath: orphan.path))
        try Data(repeating: 1, count: 32_000).write(to: FileLayout.audioCAF(in: folder))
        XCTAssertEqual(policy.purgeExpiredAudio(cleanOrphans: true), 0, "A corrupt master cannot replace a FLAC")
        XCTAssertTrue(files.fileExists(atPath: orphan.path))
        var complete = meta(folder)
        complete.rawTranscript = "saved"
        complete.status = .inserted
        XCTAssertTrue(complete.write(to: folder))
        try writable(false, folder)
        defer { try? writable(true, folder) }
        XCTAssertEqual(RetentionPolicy.purgeAudioIfNeverKeep(meta: complete, folder: folder, audioRetentionDays: -1), 0)
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
        XCTAssertTrue(files.fileExists(atPath: orphan.path))
        try writable(true, folder)
        HistoryStore.indexAndPurge(meta: complete, folder: folder, store: nil, audioRetentionDays: -1)
        XCTAssertFalse(FileLayout.hasAudio(in: folder))
        XCTAssertFalse(files.fileExists(atPath: orphan.path))
    }
}
