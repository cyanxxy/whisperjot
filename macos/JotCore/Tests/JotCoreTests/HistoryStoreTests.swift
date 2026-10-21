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
        _ = try makeSession(status: .silent, transcript: nil, onDisk: false)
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

    func testUpdateTranscriptRefusesARowWhoseFolderIsGone() throws {
        let meta = try makeSession(status: .inserted, transcript: "ask Mansur", onDisk: false)
        let record = try XCTUnwrap(store.records().first { $0.id == meta.id.uuidString })
        XCTAssertFalse(store.updateTranscript(of: record, to: "ask Mansour"))
    }
}
