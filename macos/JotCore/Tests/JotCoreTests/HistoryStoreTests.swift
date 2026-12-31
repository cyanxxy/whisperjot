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

import XCTest
@testable import JotCore

final class HistoryStoreTests: XCTestCase {
    private var root: URL!
    private var store: HistoryStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HistoryStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("recordings", isDirectory: true),
            withIntermediateDirectories: true
        )
        store = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func makeSession(status: SessionMeta.Status, transcript: String?, onDisk: Bool) throws -> SessionMeta {
        var meta = SessionMeta(id: UUID(), startedAt: Date(), status: status)
        meta.rawTranscript = transcript
        let folder = root
            .appendingPathComponent("recordings", isDirectory: true)
            .appendingPathComponent(meta.id.uuidString, isDirectory: true)
        if onDisk {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            meta.write(to: folder)
        }
        store.upsert(meta: meta, folder: folder)
        return meta
    }

    /// Rows whose folders vanished must be pruned even when the visibility
    /// filter hides them (silent / short-cancelled) — otherwise they linger as
    /// invisible ghosts forever and the DB stops mirroring the disk.
    func testReindexPrunesInvisibleOrphans() throws {
        let recordings = root.appendingPathComponent("recordings", isDirectory: true)
        // Cross a prune page while deleting the previous page's keys.
        for _ in 0..<130 {
            _ = try makeSession(status: .silent, transcript: nil, onDisk: false)
        }
        _ = try makeSession(status: .cancelled, transcript: nil, onDisk: false)
        let keptVisible = try makeSession(status: .inserted, transcript: "hello there", onDisk: true)
        let keptInvisible = try makeSession(status: .silent, transcript: nil, onDisk: true)

        store.reindex(recordingsRoot: recordings)

        let remaining = Set(store.allIDsForTesting())
        XCTAssertEqual(remaining, [keptVisible.id.uuidString, keptInvisible.id.uuidString])
    }

    /// Which rows an automatic drain may send is the trigger's call — but an
    /// older crash interruption is never one of them.
    func testRetryableRecordsHonorsCodesAndSkipsManualInterruptions() throws {
        func session(_ status: SessionMeta.Status, _ code: String?) throws -> String {
            var meta = try makeSession(status: status, transcript: nil, onDisk: false)
            meta.errorCode = code
            store.upsert(meta: meta, folder: URL(fileURLWithPath: "/tmp/\(meta.id)"))
            return meta.id.uuidString
        }
        let queued = try session(.queuedForRetry, "offline")
        let queuedNoCode = try session(.queuedForRetry, nil)
        _ = try session(.queuedForRetry, "recovered")
        let network = try session(.failed, "network")
        let auth = try session(.failed, "auth")
        _ = try session(.failed, "bad_request")

        XCTAssertEqual(Set(store.retryableRecords().map(\.id)), [queued, queuedNoCode, network])
        XCTAssertEqual(Set(store.retryableRecords(failedCodes: ["auth"]).map(\.id)), [queued, queuedNoCode, auth])
    }

    /// A background path finishing after the user deleted the row must not
    /// re-insert it.
    func testPersistDoesNotResurrectADeletedFolder() throws {
        let meta = try makeSession(status: .queuedForRetry, transcript: nil, onDisk: false)
        store.delete(id: meta.id.uuidString, removeFolder: false)
        let gone = root.appendingPathComponent("recordings/\(meta.id.uuidString)", isDirectory: true)
        XCTAssertFalse(store.persist(meta: meta, folder: gone))
        XCTAssertEqual(store.allIDsForTesting(), [])
    }

    func testReindexKeepsRowsWithFolders() throws {
        let recordings = root.appendingPathComponent("recordings", isDirectory: true)
        let kept = try makeSession(status: .inserted, transcript: "still here", onDisk: true)
        store.reindex(recordingsRoot: recordings)
        XCTAssertEqual(store.allIDsForTesting(), [kept.id.uuidString])
    }

    func testCorrectionTakesCompletenessFromTheSameSourceAsTheRawWords() throws {
        for disk in [nil, false, true] as [Bool?] {
            for indexedPartial in [false, true] {
                var meta = try makeSession(status: .recorded, transcript: nil, onDisk: true)
                let folder = root.appendingPathComponent("recordings/\(meta.id.uuidString)", isDirectory: true)
                if let disk {
                    meta.rawTranscript = "saved"
                    meta.errorCode = disk ? SessionMeta.partialTranscriptCode : nil
                    XCTAssertTrue(meta.write(to: folder))
                }
                var indexed = meta
                indexed.rawTranscript = "indexed"
                indexed.errorCode = indexedPartial ? SessionMeta.partialTranscriptCode : nil
                store.upsert(meta: indexed, folder: folder)
                let row = try XCTUnwrap(store.record(id: meta.id.uuidString))
                if disk != nil {
                    guard case .conflict(let latest) = store.saveCorrection(of: row, to: "fixed") else {
                        return XCTFail("Changing the file transcript must invalidate a stale edit")
                    }
                    XCTAssertTrue(store.updateTranscript(of: latest, to: "fixed"))
                } else {
                    XCTAssertTrue(store.updateTranscript(of: row, to: "fixed"))
                }
                let saved = try XCTUnwrap(SessionMeta.read(from: folder))
                XCTAssertEqual(saved.rawTranscript, disk == nil ? "indexed" : "saved")
                XCTAssertEqual(saved.cleanedTranscript, "fixed")
                XCTAssertEqual(saved.isPartial, disk ?? indexedPartial)
                XCTAssertEqual(try store.record(id: row.id)?.isPartial, saved.isPartial)
            }
        }
    }

    /// A fix lands in meta.json — what reindex rebuilds from — as well as the
    /// row, and the model's raw transcript is kept.
    func testUpdateTranscriptRewritesMetaAndRow() throws {
        let meta = try makeSession(status: .inserted, transcript: "ask Mansur", onDisk: true)
        let record = try XCTUnwrap(store.records().first { $0.id == meta.id.uuidString })

        XCTAssertTrue(store.updateTranscript(of: record, to: "ask Mansour"))

        XCTAssertEqual(store.records().first { $0.id == meta.id.uuidString }?.displayText, "ask Mansour")
        let saved = try XCTUnwrap(SessionMeta.read(from: record.folderURL))
        XCTAssertEqual(saved.cleanedTranscript, "ask Mansour")
        XCTAssertEqual(saved.rawTranscript, "ask Mansur")
    }

    /// The open History sheet follows its row through this lookup. It must see
    /// a row the visible list filters out (the sheet would close on a status
    /// change otherwise) and answer nil only once the row is gone.
    func testRecordByIDIgnoresTheVisibleFilterAndSaysWhenGone() throws {
        let meta = try makeSession(status: .transcribing, transcript: nil, onDisk: true)
        XCTAssertFalse(store.records().contains { $0.id == meta.id.uuidString }, "in-flight rows are hidden from the list")
        XCTAssertEqual(try store.record(id: meta.id.uuidString)?.status, SessionMeta.Status.transcribing.rawValue)

        store.delete(id: meta.id.uuidString, removeFolder: true)
        XCTAssertNil(try store.record(id: meta.id.uuidString))
    }

    func testUpdateTranscriptRefusesARowWhoseFolderIsGone() throws {
        let meta = try makeSession(status: .inserted, transcript: "ask Mansur", onDisk: false)
        let record = try XCTUnwrap(store.records().first { $0.id == meta.id.uuidString })
        XCTAssertFalse(store.updateTranscript(of: record, to: "ask Mansour"))
    }

    // MARK: - Salvage: audio with no readable meta

    private var recordings: URL { root.appendingPathComponent("recordings", isDirectory: true) }

    /// Finds a row by folder NAME. `contentsOfDirectory` hands reindex
    /// symlink-resolved paths (`/private/var/...`), so comparing against a
    /// `temporaryDirectory` URL's own path never matches in tests.
    private func row(for folder: URL) -> DictationRecord? {
        store.records().first { URL(fileURLWithPath: $0.folder).lastPathComponent == folder.lastPathComponent }
    }

    /// Writes a session folder holding audio and whatever meta.json bytes are
    /// given (none at all for `nil`), bypassing SessionMeta entirely.
    private func makeRawFolder(named name: String, metaBytes: Data?, audio: Bool = true) throws -> URL {
        let folder = recordings.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if audio {
            try Data(repeating: 7, count: 32_000).write(to: FileLayout.audioCAF(in: folder))
        }
        if let metaBytes { try metaBytes.write(to: FileLayout.metaJSON(in: folder)) }
        return folder
    }

    /// A folder with audio but an unreadable meta.json used to be invisible to
    /// History, crash recovery, retry AND retention — a recording the app could
    /// neither show, transcribe, retry nor delete, with nothing logged. It must
    /// come back as a visible, retryable row.
    func testUnreadableMetaWithAudioIsSalvagedIntoAVisibleRow() throws {
        let folder = try makeRawFolder(named: "20261105-101500-deadbeef", metaBytes: Data("{ this is not json".utf8))

        store.reindex(recordingsRoot: recordings)

        let row = try XCTUnwrap(row(for: folder), "the recording must be visible in History")
        XCTAssertEqual(row.status, SessionMeta.Status.failed.rawValue)
        XCTAssertEqual(row.errorCode, "meta_unreadable")
        let repaired = try XCTUnwrap(SessionMeta.read(from: folder), "a readable meta is written back")
        XCTAssertEqual(repaired.status, .failed)
        XCTAssertEqual(
            repaired.startedAt,
            try XCTUnwrap(SessionMeta.startDate(forFolderNamed: "20261105-101500-deadbeef")),
            "the start time comes from the folder name rather than being invented"
        )
        XCTAssertNotNil(repaired.audioDurationSeconds, "so the retry gets a sane deadline")
    }

    /// Missing entirely is the same hole as corrupt: a first meta.write that
    /// failed still leaves the recording on disk.
    func testMissingMetaWithAudioIsSalvaged() throws {
        let folder = try makeRawFolder(named: "20261105-110000-cafebabe", metaBytes: nil)
        store.reindex(recordingsRoot: recordings)
        XCTAssertNotNil(row(for: folder))
    }

    /// Salvage runs on every reindex, so it must be idempotent — a fresh id
    /// each time would add a duplicate row per launch.
    func testSalvageIsStableAcrossReindexes() throws {
        let folder = try makeRawFolder(named: "20261105-120000-0badf00d", metaBytes: Data("{".utf8))

        store.reindex(recordingsRoot: recordings)
        let first = try XCTUnwrap(row(for: folder)).id
        // Break it again, exactly as a repeatedly-failing write would.
        try Data("{".utf8).write(to: FileLayout.metaJSON(in: folder))
        store.reindex(recordingsRoot: recordings)

        let rows = store.records().filter { URL(fileURLWithPath: $0.folder).lastPathComponent == folder.lastPathComponent }
        XCTAssertEqual(rows.count, 1, "one recording is one row")
        XCTAssertEqual(rows.first?.id, first, "and keeps its identity")
    }

    /// No meta and no audio is not a loss — there is nothing in the folder to
    /// recover, and inventing a row for it would be noise.
    func testEmptyFolderIsNotSalvaged() throws {
        let folder = try makeRawFolder(named: "20261105-130000-11111111", metaBytes: nil, audio: false)
        store.reindex(recordingsRoot: recordings)
        XCTAssertNil(row(for: folder))
    }

    /// Salvage REPLACES meta.json, so it may only run where there is nothing
    /// to lose. A file that is merely unreadable this instant — locked, on a
    /// volume that has not materialised it, behind a permission — still holds
    /// the user's transcript, and overwriting it would be the data loss the
    /// whole mechanism exists to prevent.
    func testAnUnreadableMetaIsLeftAloneRatherThanOverwritten() throws {
        let real = SessionMeta(id: UUID(), startedAt: Date(), status: .inserted)
        var stored = real
        stored.cleanedTranscript = "the words that must survive"
        let folder = try makeRawFolder(named: "20261105-140000-22222222", metaBytes: nil)
        stored.write(to: folder)
        let metaURL = FileLayout.metaJSON(in: folder)
        // Unreadable, but present and intact — the case that matters.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: metaURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: metaURL.path) }

        // Reported as unreadable, NOT as missing: that distinction is what
        // keeps salvage's hands off it.
        guard case .failure(.unreadable) = SessionMeta.readOrFail(from: folder) else {
            return XCTFail("a present-but-unreadable meta must not read as missing or corrupt")
        }

        store.reindex(recordingsRoot: recordings)

        XCTAssertNil(row(for: folder), "no row is invented for a file that may still be good")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: metaURL.path)
        let afterwards = try XCTUnwrap(SessionMeta.read(from: folder), "the file is still there")
        XCTAssertEqual(afterwards.cleanedTranscript, "the words that must survive", "and was never written over")
        XCTAssertEqual(afterwards.id, real.id, "it is still the same session, not a salvaged stand-in")
    }

    /// A meta.json from a future build decodes as far as its v1 fields, so a
    /// newer schema must not make a session vanish.
    func testUnknownFieldsAndVersionsStillDecode() throws {
        let future = """
        {"schemaVersion":99,"id":"\(UUID().uuidString)","startedAt":"2026-11-05T10:15:00Z",\
        "status":"inserted","gapMarkers":[],"cleanedTranscript":"from the future","somethingNobodyHasHeardOf":{"a":1}}
        """
        let folder = try makeRawFolder(named: "20261105-140000-22222222", metaBytes: Data(future.utf8))

        store.reindex(recordingsRoot: recordings)

        let row = try XCTUnwrap(row(for: folder))
        XCTAssertEqual(row.status, SessionMeta.Status.inserted.rawValue, "read as itself, not salvaged")
        XCTAssertEqual(SessionMeta.read(from: folder)?.schemaVersion, 99)
    }

    /// Files written before `schemaVersion` existed must keep decoding — the
    /// field is optional for exactly this reason.
    func testMetaWithoutASchemaVersionStillDecodes() throws {
        let old = """
        {"id":"\(UUID().uuidString)","startedAt":"2026-11-05T10:15:00Z","status":"inserted","gapMarkers":[],"cleanedTranscript":"from an older build"}
        """
        let folder = try makeRawFolder(named: "20261105-150000-33333333", metaBytes: Data(old.utf8))

        store.reindex(recordingsRoot: recordings)

        let row = try XCTUnwrap(row(for: folder))
        XCTAssertEqual(row.status, SessionMeta.Status.inserted.rawValue)
        XCTAssertNil(SessionMeta.read(from: folder)?.schemaVersion)
    }

    // MARK: - The corrupt-index safety net

    /// Quarantine-and-recreate is what keeps a corrupt index from disabling
    /// History, RecoveryScanner, RetryQueue and retention together — and it had
    /// no test at all.
    func testACorruptIndexIsQuarantinedAndRecreated() throws {
        let databaseURL = root.appendingPathComponent("corrupt.sqlite")
        try Data("this is not a database, not even slightly".utf8).write(to: databaseURL)

        let recovered = try HistoryStore(databaseURL: databaseURL)

        XCTAssertEqual(recovered.records().count, 0, "a usable, empty index")
        let quarantined = try FileManager.default
            .contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("corrupt.corrupt-") }
        XCTAssertEqual(quarantined.count, 1, "the bad file is kept aside, not deleted")
        // And the recreated index works for what matters: writes land.
        var meta = SessionMeta(id: UUID(), startedAt: Date(), status: .inserted)
        meta.cleanedTranscript = "after the quarantine"
        let folder = try makeRawFolder(named: "20261105-160000-44444444", metaBytes: nil, audio: false)
        recovered.upsert(meta: meta, folder: folder)
        XCTAssertEqual(recovered.records().first?.displayText, "after the quarantine")
    }

    /// The index runs in WAL mode, so a corrupt one usually has a `-wal` and
    /// `-shm` beside it. Quarantining the main file alone left the old log
    /// next to the new empty one, to be replayed into it.
    func testQuarantineTakesTheWALWithIt() throws {
        let databaseURL = root.appendingPathComponent("corrupt.sqlite")
        try Data("this is not a database, not even slightly".utf8).write(to: databaseURL)
        try Data("old log".utf8).write(to: URL(fileURLWithPath: databaseURL.path + "-wal"))
        try Data("old index".utf8).write(to: URL(fileURLWithPath: databaseURL.path + "-shm"))

        let recovered = try HistoryStore(databaseURL: databaseURL)

        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let quarantined = names.filter { $0.hasPrefix("corrupt.corrupt-") }.sorted()
        XCTAssertEqual(quarantined.count, 3, "main file, WAL and shm all kept aside: \(names)")
        XCTAssertNotNil(quarantined.first { $0.hasSuffix(".sqlite-wal") })
        XCTAssertNotNil(quarantined.first { $0.hasSuffix(".sqlite-shm") })
        XCTAssertEqual(recovered.records().count, 0, "a usable, empty index")
    }
}

@MainActor
final class HistoryReconciliationTests: RetryFixture {
    func testReindexCannotRollBackACorrectionOrCompletionBetweenFolders() throws {
        let first = try makeRow(.inserted, transcript: "old")
        let second = try makeRow(.recorded)
        let third = try makeRow(.recording)
        let folders = [first, second, third].lazy.map { [self] folder in
            if folder == second {
                XCTAssertTrue(store.updateTranscript(of: record(first), to: "fix"))
            } else if folder == third {
                var done = meta(second)
                done.status = .queuedForRetry
                store.persist(meta: done, folder: second)
            }
            return folder
        }

        store.reindex(folders: folders)
        XCTAssertEqual(try store.record(id: record(first).id)?.displayText, "fix")
        XCTAssertEqual(store.retryableRecords().map(\.id), [record(second).id])
    }

    func testRefusedCorrectionNeverReachesTheIndex() throws {
        let folder = try makeRow(.inserted, transcript: "original")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        XCTAssertFalse(store.updateTranscript(of: record(folder), to: "fix"))
        XCTAssertEqual(store.records().first?.displayText, "original")
        store.reindex()
        XCTAssertEqual(store.records().first?.displayText, "original")
    }

    func testDeleteAndDeleteAllKeepTheRowWhenTheFolderCannotMove() throws {
        let folder = try makeRow(.inserted, transcript: "keep me")
        let id = record(folder).id
        let blocked = root.appendingPathComponent("removed")
        try Data().write(to: blocked)

        XCTAssertFalse(store.delete(id: id, removeFolder: true))
        XCTAssertNotNil(try store.record(id: id))
        XCTAssertFalse(store.deleteAll(removeFolders: true))
        XCTAssertNotNil(try store.record(id: id))
        XCTAssertEqual(meta(folder).rawTranscript, "keep me")
    }

    func testDeleteAllCannotConfuseAnUnreadableDirectoryWithAnEmptyOne() throws {
        let folder = try makeRow(.inserted, transcript: "keep me")
        let id = record(folder).id
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: recordings.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recordings.path) }
        XCTAssertFalse(store.deleteAll(removeFolders: true))
        XCTAssertNotNil(try store.record(id: id))
    }

    func testReindexFinishesADeletionInterruptedAfterTheRename() throws {
        let folder = try makeRow(.inserted, transcript: "gone")
        let id = record(folder).id
        let removed = root.appendingPathComponent("removed", isDirectory: true)
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
        let leftover = removed.appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: folder, to: leftover)

        store.reindex()
        XCTAssertNil(try store.record(id: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
    }

    func testDeleteDuringReindexStaysDeleted() throws {
        for all in [false, true] {
            let folder = try makeRow(.inserted, transcript: "gone")
            let id = record(folder).id
            let active = try makeRow(.recording)
            let folders = [folder, active].lazy.map { [self] next in
                if next == active {
                    if all {
                        XCTAssertTrue(store.deleteAll(removeFolders: true, sparing: active))
                    } else {
                        XCTAssertTrue(store.delete(id: id, removeFolder: true))
                    }
                }
                return next
            }
            store.reindex(folders: folders)
            XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            XCTAssertNil(try store.record(id: id))
            XCTAssertTrue(FileLayout.sessionFolders(in: root.appendingPathComponent("removed")).isEmpty)
        }
    }
}
