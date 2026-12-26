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
final class DeletionVerificationTests: RetryFixture {
    func testDetailSheetShowsOnlyTheSavedCorrection() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let outputs = try XCTUnwrap(ProcessInfo.processInfo.environment["JOT_FIX_DISPLAY"]).split(separator: "\n")
        XCTAssertEqual(outputs.count, 2)
        for output in outputs {
            let fields = output.split(separator: "|").map(String.init)
            let folder = try makeRow(.inserted, transcript: "old")
            let row = record(folder)
            let expected = fields[0] == "saved"
            let path = FileLayout.metaJSON(in: folder).path
            let files = FileManager.default
            // FileAttributeKey.immutable, Apple reference, checked 2026-12-26.
            // Only the synthetic metadata file is made read-only.
            if !expected { try files.setAttributes([.immutable: true], ofItemAtPath: path) }
            defer {
                if !expected { XCTAssertNoThrow(try files.setAttributes([.immutable: false], ofItemAtPath: path)) }
            }
            XCTAssertEqual(store.updateTranscript(of: row, to: "my fix"), expected)
            store.reindex()
            let persisted = try XCTUnwrap(store.record(id: row.id))
            XCTAssertEqual(persisted.displayText, expected ? "my fix" : "old")
            XCTAssertEqual(fields[1], persisted.displayText, "shown text after " + fields[0])
            XCTAssertEqual(fields[2], persisted.displayText, "next draft after " + fields[0])
        }
    }

    func testReindexAfterEveryInterruptedDeleteAllSubset() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let files = FileManager.default
        let removed = root.appendingPathComponent("removed", isDirectory: true)
        let active = try makeRow(.recording)
        for mask in 0..<16 {
            try files.createDirectory(at: removed, withIntermediateDirectories: true)
            let states: [SessionMeta.Status] = [.inserted, .queuedForRetry, .cancelled, .failed]
            let rows = try states.map { state in
                record(try makeRow(state, transcript: state == .inserted ? "first" : nil))
            }
            for (i, row) in rows.enumerated() where mask & (1 << i) != 0 {
                try files.moveItem(at: row.folderURL, to: removed.appendingPathComponent(UUID().uuidString))
            }
            // Simulate process replacement before the index is cleared.
            let restarted = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
            restarted.reindex()
            XCTAssertTrue(FileLayout.sessionFolders(in: removed).isEmpty)
            for (i, row) in rows.enumerated() {
                let survivor = mask & (1 << i) == 0
                XCTAssertEqual(try restarted.record(id: row.id) != nil, survivor)
                XCTAssertEqual(files.fileExists(atPath: row.folderURL.path), survivor)
            }
            XCTAssertTrue(restarted.deleteAll(removeFolders: true, sparing: active))
            restarted.reindex()
            XCTAssertTrue(files.fileExists(atPath: FileLayout.audioCAF(in: active).path))
            for row in rows { XCTAssertNil(try restarted.record(id: row.id)) }
        }
    }

    nonisolated private static func reply(_ kind: String) throws -> TranscriptionResult {
        switch kind {
        case "full", "partial":
            return TranscriptionResult(rawTranscript: "decoded", cleanedTranscript: "replacement",
                                       modelID: "test", isPartial: kind == "partial")
        case "auth": throw TranscriptionError.auth
        case "offline": throw TranscriptionError.offline
        case "timeout": throw TranscriptionError.timeout
        case "bad": throw TranscriptionError.badRequest("fixture")
        default: throw FixtureError.unexpected
        }
    }

    private enum FixtureError: Error { case unexpected }

    func testDeletionDuringUpload() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let history = try XCTUnwrap(store)
        let queue = makeQueue()
        let scanner = RecoveryScanner(store: history, transcription: stub, audioRetentionDays: { 0 }, currentProvider: { .gemini })
        var notices = 0
        queue.onDrained = { notices += $0 }
        scanner.onRecovered = { _ in notices += 1 }
        var stale = [String]()
        let states: [SessionMeta.Status] = [.inserted, .failed, .queuedForRetry, .recorded]
        for state in states {
            for all in [false, true] {
                for kind in ["full", "partial", "offline", "timeout", "auth", "bad"] {
                    let folder = try makeRow(state, transcript: state == .inserted ? "old" : nil)
                    let row = record(folder)
                    let calls = stub.callCount
                    stub.answer(folder) { _ in
                        let removed = all ? history.deleteAll(removeFolders: true) : history.delete(id: row.id, removeFolder: true)
                        XCTAssertTrue(removed)
                        return try Self.reply(kind)
                    }
                    switch state {
                    case .recorded: await scanner.scanAndRecover()
                    case .queuedForRetry: await queue.drain()
                    default:
                        let outcome = await queue.retrySingle(row)
                        if outcome != .deleted { stale.append("\(state) all=\(all) \(kind) → \(outcome)") }
                    }
                    XCTAssertEqual(stub.callCount, calls + 1)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
                    XCTAssertNil(try history.record(id: row.id))
                    XCTAssertFalse(history.updateTranscript(of: row, to: "late fix"))
                    history.reindex()
                    XCTAssertNil(try history.record(id: row.id))
                    XCTAssertEqual(notices, 0)
                }
            }
        }
        XCTAssertTrue(stale.isEmpty, "\(stale.count) stale retry outcomes. \(stale.joined(separator: " | "))")
    }

    nonisolated private static func apply(_ edits: Substring, to folder: URL, store: HistoryStore) throws {
        for edit in edits {
            let current = try XCTUnwrap(SessionMeta.read(from: folder))
            let row = DictationRecord(meta: current, folder: folder)
            let value = edit == "A" ? "fix" : "old"
            XCTAssertNotEqual(row.displayText, value)
            XCTAssertTrue(store.updateTranscript(of: row, to: value))
        }
    }

    func testOtherRetryAndEditOrders() async throws { try await checkEdits(returnsToOriginal: false) }
    func testLatestSavedEditWinsEvenWhenItRestoresTheOriginal() async throws { try await checkEdits(returnsToOriginal: true) }

    private func checkEdits(returnsToOriginal: Bool) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let lines = try XCTUnwrap(ProcessInfo.processInfo.environment["JOT_EDIT_CASES"]).split(separator: "\n")
        XCTAssertEqual(lines.count, 60)
        let history = try XCTUnwrap(store)
        let queue = makeQueue()
        var checked = 0
        var mismatches = [String]()
        for line in lines {
            let fields = line.split(separator: " ")
            guard (fields[6] == "0") == returnsToOriginal else { continue }
            checked += 1
            let order = fields[0], kind = String(fields[1])
            retentionDays = try XCTUnwrap(Int(fields[2]))
            let start = try XCTUnwrap(order.firstIndex(of: "S"))
            let finish = try XCTUnwrap(order.firstIndex(of: "R"))
            let folder = try makeRow(.inserted, transcript: "old")
            try Self.apply(order[..<start], to: folder, store: history)
            let row = record(folder)
            let calls = stub.callCount
            stub.answer(folder) { _ in
                try Self.apply(order[order.index(after: start)..<finish], to: folder, store: history)
                return try Self.reply(kind)
            }
            let outcome = await queue.retrySingle(row)
            XCTAssertEqual(stub.callCount, calls + 1)
            try Self.apply(order[order.index(after: finish)...], to: folder, store: history)
            let value = try XCTUnwrap(history.record(id: row.id))
            history.reindex()
            let reopened = try XCTUnwrap(history.record(id: row.id))
            XCTAssertEqual(value.displayText, reopened.displayText)
            XCTAssertEqual(reopened.displayText, meta(folder).cleanedTranscript)
            XCTAssertEqual(reopened.rawTranscript, meta(folder).rawTranscript)
            let audio = FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: folder).path)
            if reopened.rawTranscript != String(fields[3]) || reopened.displayText != fields[4] || audio != (fields[5] == "1") {
                mismatches.append("\(order), \(kind), days=\(retentionDays), \(outcome), text=\(reopened.displayText), audio=\(audio)")
            }
            XCTAssertTrue(history.delete(id: row.id, removeFolder: true))
        }
        XCTAssertEqual(checked, returnsToOriginal ? 2 : 58)
        XCTAssertTrue(mismatches.isEmpty, mismatches.joined(separator: " | "))
    }
}
