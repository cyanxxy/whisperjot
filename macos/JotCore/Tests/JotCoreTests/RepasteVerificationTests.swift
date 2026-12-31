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
final class RepasteVerificationTests: RetryFixture {
    private func rows(_ variable: String) throws -> [String] {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["JOT_VERIFY"] == "1")
        return try XCTUnwrap(env[variable]).split(separator: "\n").map(String.init)
    }

    private func commands() throws -> [[String]] {
        let entries = try rows("JOT_PASTE_COMMANDS").map { $0.components(separatedBy: "|") }
        XCTAssertEqual(entries.count, 28)
        return entries
    }

    func testHistoryCopyPreservesUserContentWhenTheWriteFails() throws {
        let copies = try commands().filter { $0[0] == "copy" }
        XCTAssertEqual(copies.count, 8)
        for entry in copies {
            XCTAssertEqual(entry[3], entry[1] == "true" ? entry[2] : "original", entry.joined(separator: " "))
        }
    }

    func testManualPasteCannotSubmitAndUsesTheCurrentFrontmostApp() async throws {
        let actions = try commands().filter { $0[0] != "copy" }
        XCTAssertEqual(actions.count, 20)
        for row in actions {
            XCTAssertEqual(row[2], row[0])
            XCTAssertEqual(row[3], "false")
            if row[0] == "-" { XCTAssertTrue(row[4].contains("Nothing to paste")) }
            else if row[1] == "blockedSecureField" { XCTAssertTrue(row[4].contains("Secure input")) }
            else if row[1] == "frontmostChanged" { XCTAssertTrue(row[4].contains("History")) }
            else if row[1] == "inserted" { XCTAssertEqual(row[4], "-") }
            else { XCTAssertTrue(row[4].contains("Copied")) }
        }
        let call = try XCTUnwrap(actions.first { $0[0] == "clean" })
        let allow = try XCTUnwrap(Bool(call[3]))
        let axResults: [AXInserter.Result] = [.landed, .secureField, .focusElsewhere, .focusUnknown, .notPossible]
        var tested = 0
        for ax in axResults {
            for front: pid_t? in [nil, 41, 42] {
                for bits in 0..<32 {
                    let secureAtStart = bits & 1 != 0, secureAfter = bits & 2 != 0
                    let permission = bits & 4 != 0, posts = bits & 8 != 0, wait = bits & 16 != 0
                    let board = FakePasteboard()
                    board.userCopy("original")
                    var returns = 0, attempts = 0
                    var checked = false
                    var directPID: pid_t?
                    let paste = PasteInserter(pasteboard: board, restoreDelay: 10, waitsForRead: { wait }) {
                        attempts += 1
                        if posts { board.appReadsText() }
                        return posts
                    }
                    let engine = InsertionCoordinator(
                        paster: paste, axInsert: { _, target in directPID = target.targetPID; return ax },
                        isSecureInputActive: {
                            defer { checked = true }
                            return checked ? secureAfter : secureAtStart
                        }, frontmostApp: { front.map { DictationContext(targetPID: $0) } },
                        canPostKeystrokes: { permission }, submits: { true },
                        submitDelay: .zero, pasteSubmitDelay: .zero,
                        postReturn: { returns += 1; return true })
                    let outcome = await engine.insert(call[2], context: DictationContext(targetPID: 41), allowSubmit: allow)
                    let blocked = secureAtStart || ax == .secureField || (ax != .landed && secureAfter)
                    let needsPaste = !blocked && ax != .landed
                    let copy = needsPaste && (!permission || !posts)
                    XCTAssertEqual(outcome, blocked ? .blockedSecureField : copy ? .fellBackToClipboard : .inserted)
                    XCTAssertEqual(returns, 0)
                    XCTAssertEqual(directPID, secureAtStart ? nil : (front ?? 41))
                    XCTAssertEqual(attempts, needsPaste && permission ? 1 : 0)
                    XCTAssertEqual(board.string, needsPaste ? "clean" : "original")
                    paste.restoreNow()
                    XCTAssertEqual(board.string, copy ? "clean" : "original")
                    tested += 1
                }
            }
        }
        XCTAssertEqual(tested, 480)
    }

    func testLiteralHistorySearch() throws {
        let patterns = try rows("JOT_SEARCH_CASES")
        XCTAssertEqual(Set(patterns).count, 84)
        var examples: [(String, String)] = []
        for pattern in patterns {
            for column in 0..<3 {
                var meta = SessionMeta(id: UUID(), startedAt: clock.addingTimeInterval(Double(examples.count)), status: .inserted)
                meta.rawTranscript = column == 0 ? pattern : "raw"
                meta.cleanedTranscript = column == 1 ? pattern : "clean"
                meta.targetAppName = column == 2 ? pattern : nil
                store.upsert(meta: meta, folder: recordings.appendingPathComponent(meta.id.uuidString))
                examples.append((meta.id.uuidString, pattern))
            }
        }
        for query in patterns {
            let ids = examples.reversed().filter { $0.1.contains(query) }.map(\.0)
            for limit in [1, 5, 500] {
                XCTAssertEqual(store.records(matching: query, limit: limit).map(\.id), Array(ids.prefix(limit)), query)
            }
        }
    }

    private func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !predicate() {
            if Date() > deadline { throw CancellationError() }
            await Task.yield()
        }
    }

    func testLastResultControls() async throws { try await check("controls", count: 72) }
    func testLastResultAfterCorrection() async throws { try await check("edit", count: 8) }
    func testLastResultAfterRetry() async throws { try await check("retry", count: 8) }
    func testLastResultAfterSingleDelete() async throws { try await check("delete", count: 8) }

    private func check(_ group: String, count: Int) async throws {
        let cases = try rows("JOT_PASTE_CASES")
        let calls = try commands()
        var tested = 0
        for line in cases {
            let fields = line.components(separatedBy: " ")
            let action = fields[2]
            guard (["edit", "retry", "delete"].contains(action) ? action : "controls") == group else { continue }
            let db = try XCTUnwrap(store)
            let insert = DictationCoordinatorTests.FakeInserter()
            insert.outcome = try XCTUnwrap(["direct": InsertionOutcome.inserted, "copy": .fellBackToClipboard,
                                            "changed": .frontmostChanged, "held": .blockedSecureField][fields[0]])
            var mic = DictationCoordinatorTests.FakeCapture()
            let source = ScriptedTranscription()
            let partial = fields[1] == "1"
            source.answerAll { _ in TranscriptionResult(rawTranscript: "raw", cleanedTranscript: "clean", modelID: "test", isPartial: partial) }
            let c = DictationCoordinator(audioFactory: { mic }, transcription: source, insertion: insert,
                                         noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false })
            c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
            XCTAssertNil(c.lastResult)
            XCTAssertTrue(c.handle(.begin))
            try await waitFor { mic.started }
            let folder = try XCTUnwrap(c.activeSessionFolder)
            let original = record(folder)
            try Data(repeating: 1, count: 32_000).write(to: FileLayout.audioCAF(in: folder))
            insert.during = {
                switch action {
                case "insideEdit":
                    // The key-down snapshot predates the answer shown in
                    // History. Only the displayed version may be corrected.
                    guard case .conflict(let current) = db.saveCorrection(of: original, to: "fix"),
                          let shown = db.records().first(where: { $0.id == original.id }) else {
                        return XCTFail("Expected a visible answer and a stale key-down snapshot: \(line)")
                    }
                    XCTAssertTrue(current.sameTranscript(as: shown), line)
                    XCTAssertEqual(shown.displayText, "clean", line)
                    XCTAssertEqual(shown.rawTranscript, "raw", line)
                    XCTAssertEqual(shown.isPartial, partial, line)
                    XCTAssertTrue(db.updateTranscript(of: shown, to: "fix"), line)
                case "insideDelete": XCTAssertTrue(db.delete(id: original.id, removeFolder: true))
                case "insideClear":
                    XCTAssertTrue(db.deleteAll(removeFolders: true, sparing: c.activeSessionFolder))
                    c.clearLastResult()
                default: break
                }
            }
            c.handle(.finalize)
            try await waitFor { c.state.isTerminal }
            insert.during = nil
            switch action {
            case "edit": XCTAssertTrue(db.updateTranscript(of: record(folder), to: "fix"))
            case "delete": XCTAssertTrue(db.delete(id: original.id, removeFolder: true))
            case "clear":
                XCTAssertTrue(db.deleteAll(removeFolders: true, sparing: c.activeSessionFolder))
                c.clearLastResult()
            case "retry", "failed":
                stub.answerAll { _ in
                    if action == "failed" { throw TranscriptionError.timeout }
                    return TranscriptionResult(rawTranscript: "new raw", cleanedTranscript: "retry", modelID: "test")
                }
                let outcome = await makeQueue().retrySingle(record(folder), provider: .gemini)
                XCTAssertEqual(outcome, action == "retry" ? .recovered : .failedKeptText)
            case "other":
                let older = try makeRow(.inserted, transcript: "other")
                XCTAssertTrue(db.delete(id: record(older).id, removeFolder: true))
            case "cancel", "next":
                mic = DictationCoordinatorTests.FakeCapture()
                source.answerAll { _ in TranscriptionResult(rawTranscript: "new raw", cleanedTranscript: "new", modelID: "test") }
                XCTAssertTrue(c.handle(.begin))
                try await waitFor { mic.started }
                c.handle(action == "next" ? .finalize : .cancel)
                try await waitFor { c.state.isTerminal }
            default: break
            }
            await c.prepareForTermination()
            db.reindex()
            if action != "next" {
                XCTAssertEqual(try db.record(id: original.id)?.displayText ?? "-", fields[3], line)
            }
            if action == "insideEdit" {
                let corrected = try XCTUnwrap(db.record(id: original.id))
                XCTAssertEqual(corrected.rawTranscript, "raw", line)
                XCTAssertEqual(corrected.isPartial, partial, line)
                XCTAssertNotNil(corrected.correctionID, line)
            }
            let chosen = c.lastResult ?? "-"
            let sent = try XCTUnwrap(calls.first { $0[0] == chosen && $0[1] == "inserted" })
            XCTAssertEqual(sent[2], fields[3], line)
            tested += 1
            XCTAssertTrue(db.deleteAll(removeFolders: true))
        }
        XCTAssertEqual(tested, count)
    }
}
