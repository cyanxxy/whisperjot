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

import AppKit
import XCTest
@testable import JotCore

@MainActor
final class FakePasteboard: PasteboardStore {
    private(set) var changeCount = 0
    private var items: [PasteInserter.ItemData] = []

    func readItems() -> [PasteInserter.ItemData] { items }

    func replaceContents(with items: [PasteInserter.ItemData]) {
        // clearContents and writeObjects each bump the real changeCount.
        changeCount += items.isEmpty ? 1 : 2
        self.items = items
    }

    /// What a user ⌘C does.
    func userCopy(_ string: String) {
        replaceContents(with: [[.string: Data(string.utf8)]])
    }

    var string: String? {
        items.first?[.string].flatMap { String(data: $0, encoding: .utf8) }
    }

    var isEmpty: Bool { items.isEmpty }
}

@MainActor
final class PasteInserterTests: XCTestCase {
    private var board: FakePasteboard!
    private var keystrokes = 0

    override func setUp() async throws {
        board = FakePasteboard()
        keystrokes = 0
    }

    private func makePaster(delay: TimeInterval = 0.02, posts: Bool = true) -> PasteInserter {
        PasteInserter(pasteboard: board, restoreDelay: delay, postKeystroke: { [weak self] in
            self?.keystrokes += 1
            return posts
        })
    }

    func testSinglePasteRestoresUserClipboard() async {
        board.userCopy("X")
        let paster = makePaster()
        let posted = await paster.paste("hello")
        XCTAssertTrue(posted)
        XCTAssertEqual(board.string, "hello")
        await paster.restoreTask?.value
        XCTAssertEqual(board.string, "X")
    }

    /// P0: paste B starting inside paste A's restore window used to snapshot
    /// A's transcript, filter it out, and restore an EMPTY clipboard.
    func testBackToBackPastesRestoreTheOriginalClipboard() async {
        board.userCopy("X")
        let paster = makePaster()
        _ = await paster.paste("first")
        _ = await paster.paste("second")
        XCTAssertEqual(board.string, "second")
        await paster.restoreTask?.value
        XCTAssertEqual(board.string, "X")
    }

    func testThreeRapidPastesStillRestoreTheOriginal() async {
        board.userCopy("X")
        let paster = makePaster()
        for text in ["a", "b", "c"] { _ = await paster.paste(text) }
        await paster.restoreTask?.value
        XCTAssertEqual(board.string, "X")
    }

    func testUserCopyBetweenPastesBecomesTheRestoredClipboard() async {
        board.userCopy("X")
        let paster = makePaster()
        _ = await paster.paste("first")
        board.userCopy("Y")
        _ = await paster.paste("second")
        await paster.restoreTask?.value
        XCTAssertEqual(board.string, "Y")
    }

    func testUserCopyDuringRestoreWindowWins() async {
        board.userCopy("X")
        let paster = makePaster()
        _ = await paster.paste("hello")
        board.userCopy("Y")
        await paster.restoreTask?.value
        XCTAssertEqual(board.string, "Y")
    }

    func testEmptyUserClipboardIsRestoredToEmpty() async {
        let paster = makePaster()
        _ = await paster.paste("first")
        _ = await paster.paste("second")
        await paster.restoreTask?.value
        XCTAssertTrue(board.isEmpty)
    }

    func testCopyOnlyIsNeverUndoneByAPendingRestore() async {
        board.userCopy("X")
        let paster = makePaster()
        _ = await paster.paste("first")
        let pendingRestore = paster.restoreTask
        paster.copyOnly("chip text")
        await pendingRestore?.value
        XCTAssertEqual(board.string, "chip text")
    }

    func testFailedKeystrokeLeavesTranscriptOnClipboard() async {
        board.userCopy("X")
        let paster = makePaster(posts: false)
        let posted = await paster.paste("hello")
        XCTAssertFalse(posted)
        XCTAssertNil(paster.restoreTask)
        XCTAssertEqual(board.string, "hello")
    }
}
