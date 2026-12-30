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

import AppKit
import XCTest
@testable import JotCore

// AppKit NSPasteboard.withUniqueName, changeCount and clearContents (2026-12-26).
// A private pasteboard lets us exercise real ownership and promise handling
// without touching the user's clipboard. Each competing write happens once.
@MainActor
private final class InterleavedBoard: PasteboardStore {
    enum CopyPoint {
        case afterSnapshot, afterWrite, beforeRestore
    }

    let board = NSPasteboard.withUniqueName()
    private lazy var system = SystemPasteboard(board)
    private var point: CopyPoint?
    var changeCount: Int { system.changeCount }

    init(_ point: CopyPoint) {
        self.point = point
        system.replaceContents(with: [[.string: Data("original".utf8)]])
    }

    private func compete(at step: CopyPoint) {
        if point == step {
            point = nil
            system.replaceContents(with: [[.string: Data("new copy".utf8)]])
        }
    }

    func readItems() -> [PasteInserter.ItemData] {
        let snapshot = system.readItems()
        compete(at: .afterSnapshot)
        return snapshot
    }

    @discardableResult
    func replaceContents(with items: [PasteInserter.ItemData], ifUnchangedSince expected: Int?,
                         restoringOnFailure snapshot: [PasteInserter.ItemData]) -> Bool {
        let posting = items.first?[PasteInserter.sessionMarker] != nil
        if !posting { compete(at: .beforeRestore) }
        let accepted = system.replaceContents(with: items, ifUnchangedSince: expected, restoringOnFailure: snapshot)
        if posting { compete(at: .afterWrite) }
        return accepted
    }

    func replaceContents(with item: PasteInserter.ItemData, promising text: String,
                         restoringOnFailure snapshot: [PasteInserter.ItemData], onRead: @escaping @MainActor () -> Void) -> Bool? {
        let promised = system.replaceContents(with: item, promising: text, restoringOnFailure: snapshot, onRead: onRead)
        compete(at: .afterWrite)
        return promised
    }
}

@MainActor
final class ClipboardVerificationTests: XCTestCase {
    func testOnlyRestorableItemsSurviveTwoPastes() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let system = SystemPasteboard(board)
        let markers = [PasteInserter.sessionMarker, PasteInserter.transientType, PasteInserter.concealedType]
        let binary = NSPasteboard.PasteboardType("org.example.clipboard-verification")
        let paster = PasteInserter(pasteboard: system, restoreDelay: 60, postKeystroke: { true })
        for mask in 0..<64 {
            var input: [PasteInserter.ItemData] = []
            var expected: [PasteInserter.ItemData] = []
            for index in 0..<2 {
                let bits = (mask >> (3 * index)) & 7
                var item: PasteInserter.ItemData = [
                    .string: Data("item \(index)".utf8), binary: Data([0, UInt8(index), 255]),
                ]
                if bits == 0 { expected.append(item) }
                for (i, marker) in markers.enumerated() where bits & (1 << i) != 0 {
                    item[marker] = Data()
                }
                input.append(item)
            }
            system.replaceContents(with: input)
            let snapshot = system.readItems()
            XCTAssertEqual(snapshot.count, input.count)
            for (index, item) in snapshot.enumerated() where (mask >> (3 * index)) & 7 != 0 {
                XCTAssertNil(item[.string])
                XCTAssertNil(item[binary])
            }
            _ = await paster.paste("A")
            _ = await paster.paste("B")
            paster.restoreNow()
            XCTAssertEqual(system.readItems(), expected, "marker mask \(mask)")
        }
    }

    private func traces(_ prefix: String, count: Int) throws -> [Substring] {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["JOT_VERIFY"] != "1", "Run scripts/verify.sh for the model traces")
        let lines = try XCTUnwrap(env["JOT_CLIPBOARD_CASES"]).split(separator: "\n")
        let cases = lines.filter { $0.hasPrefix(prefix + " ") }
        XCTAssertEqual(cases.count, count)
        return cases
    }

    func testEverySerialOwnershipTransition() async throws {
        for line in try traces("mac", count: 232) {
            let columns = line.split(separator: " ")
            guard columns.count == 3, columns[1].count == columns[2].count else {
                return XCTFail("Invalid trace \(line)")
            }
            for promise in [false, true] {
                let board = FakePasteboard()
                board.userCopy("X")
                let paster = PasteInserter(pasteboard: board, restoreDelay: 60, waitsForRead: { promise }) {
                    if promise { board.appReadsText() }
                    return true
                }
                for (action, expected) in zip(columns[1], columns[2]) {
                    switch action {
                    case "A", "B":
                        let outcome = await paster.paste(String(action))
                        XCTAssertEqual(outcome, promise ? .read : .posted, String(line))
                    case "X", "Y", "a": board.userCopy(String(action).uppercased())
                    case "-": board.replaceContents(with: [])
                    case "K": paster.copyOnly("K")
                    case "R": paster.restoreNow()
                    default: return XCTFail("Unknown action \(action)")
                    }
                    let marked = board.readItems().first?[PasteInserter.sessionMarker] != nil
                    XCTAssertEqual(marked, expected == "A" || expected == "B", String(line))
                    XCTAssertEqual(board.string, expected == "-" ? nil : String(expected).uppercased(), String(line))
                }
            }
        }
    }

    func testBothPostsFinishInEitherOrder() async throws {
        for line in try traces("post", count: 48) {
            for modes in 0..<4 {
                try await replayPosts(line, modes: modes)
            }
        }
    }

    private func replayPosts(_ line: Substring, modes: Int) async throws {
        let columns = line.split(separator: " ")
        guard columns.count == 3, columns[1].count == columns[2].count else {
            return XCTFail("Invalid trace \(line)")
        }
        let board = FakePasteboard()
        board.userCopy("X")
        let gates = [AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream()]
        var posted = 0
        let paster = PasteInserter(
            pasteboard: board, restoreDelay: 60, waitsForRead: { modes & (1 << posted) != 0 }
        ) {
            let gate = gates[posted]
            posted += 1
            board.appReadsText()
            for await _ in gate.stream { break }
            return true
        }
        defer { for gate in gates { gate.continuation.finish() } }
        var tasks: [Task<PasteInserter.Result, Never>] = []
        for (action, expected) in zip(columns[1], columns[2]) {
            switch action {
            case "A", "B":
                tasks.append(Task { await paster.paste(String(action)) })
                let deadline = Date().addingTimeInterval(2)
                while posted < tasks.count {
                    guard Date() < deadline else { return XCTFail("Post did not begin in \(line)") }
                    await Task.yield()
                }
            case "1", "2":
                let index = action == "1" ? 0 : 1
                gates[index].continuation.finish()
                let result = await tasks[index].value
                XCTAssertTrue(result == .posted || result == .read, String(line))
            case "Y": board.userCopy("Y")
            case "K": paster.copyOnly("K")
            case "R": paster.restoreNow()
            default: return XCTFail("Unknown action \(action)")
            }
            XCTAssertEqual(board.string, expected == "-" ? nil : String(expected), "\(line), modes=\(modes)")
        }
        XCTAssertNil(paster.restoreTask)
    }

    func testLatePostFailureCannotReplaceANewerPaste() async throws {
        for modes in 0..<4 {
            for newerFirst in [false, true] {
                for newerSucceeds in [false, true] {
                    try await overlappingFailure(modes: modes, newerFirst: newerFirst, newerSucceeds: newerSucceeds)
                }
            }
        }
    }

    private func overlappingFailure(modes: Int, newerFirst: Bool, newerSucceeds: Bool) async throws {
        let board = FakePasteboard()
        board.userCopy("original")
        let gates = [BoundedResult<Bool>(), BoundedResult<Bool>()]
        var posted = 0
        let paster = PasteInserter(pasteboard: board, restoreDelay: 60, waitsForRead: {
            modes & (1 << posted) != 0
        }) {
            let index = posted
            posted += 1
            board.appReadsText()
            return await gates[index].wait()
        }
        let coordinator = InsertionCoordinator(
            paster: paster, axInsert: { _, _ in .notPossible },
            isSecureInputActive: { false }, frontmostApp: { nil }, canPostKeystrokes: { true }
        )
        var tasks: [Task<InsertionOutcome, Never>] = []
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        for text in ["old", "new"] {
            tasks.append(Task { await coordinator.insert(text, context: DictationContext(), allowSubmit: false) })
            while posted < tasks.count {
                if ContinuousClock.now >= deadline {
                    for gate in gates { await gate.resolve(false) }
                    return XCTFail("Paste did not reach the simulated keystroke")
                }
                await Task.yield()
            }
        }
        for index in newerFirst ? [1, 0] : [0, 1] {
            await gates[index].resolve(index == 1 && newerSucceeds)
            let result = await tasks[index].value
            XCTAssertEqual(result, index == 0 ? .frontmostChanged : newerSucceeds ? .inserted : .fellBackToClipboard)
            XCTAssertEqual(board.string, "new")
        }
        paster.restoreNow()
        XCTAssertEqual(board.string, newerSucceeds ? "original" : "new")
    }

    func testCopyBeforeRestoreWinsInBothPostingModes() async {
        for promise in [false, true] {
            await race(.beforeRestore, promise: promise)
        }
    }

    func testCopyDuringPastePreparation() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["JOT_VERIFY"] != "1", "Run scripts/verify.sh for clipboard races")
        for point in [InterleavedBoard.CopyPoint.afterSnapshot, .afterWrite] {
            for promise in [false, true] { await race(point, promise: promise) }
        }
    }

    private func race(_ point: InterleavedBoard.CopyPoint, promise: Bool) async {
        let trace = "\(point), promise=\(promise)"
        let store = InterleavedBoard(point)
        defer { store.board.releaseGlobally() }
        var atKeyDown: [String?] = []
        // A replaced promise can never be fulfilled. Shorten its read
        // deadline so we can exercise the ownership recheck promptly.
        let delay: TimeInterval = point == .afterWrite ? 0.02 : 60
        let paster = PasteInserter(pasteboard: store, restoreDelay: delay, waitsForRead: { promise }) {
            atKeyDown.append(store.board.string(forType: .string))
            return true
        }
        let result = await paster.paste("A")
        paster.restoreNow()
        XCTAssertEqual(store.board.string(forType: .string), "new copy", trace)
        if point == .beforeRestore {
            XCTAssertEqual(atKeyDown, ["A"], trace)
        } else {
            XCTAssertEqual(result, .interrupted, trace)
            XCTAssertTrue(atKeyDown.isEmpty, trace)
        }
    }
}
