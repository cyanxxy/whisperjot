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

// AppKit NSPasteboard.withUniqueName / releaseGlobally, checked 2026-12-25.
@MainActor private final class PrivateBoard: PasteboardStore {
    let board = NSPasteboard.withUniqueName()
    lazy var store = SystemPasteboard(board)
    var race = false
    var changeCount: Int { store.changeCount }
    func readItems() -> [PasteInserter.ItemData] { store.readItems() }
    @discardableResult
    func replaceContents(with items: [PasteInserter.ItemData], ifUnchangedSince expected: Int?,
                         restoringOnFailure snapshot: [PasteInserter.ItemData]) -> Bool {
        if race {
            race = false
            store.replaceContents(with: [[.string: Data("new copy".utf8)]])
            XCTAssertEqual(board.string(forType: .string), "new copy")
        }
        return store.replaceContents(with: items, ifUnchangedSince: expected, restoringOnFailure: snapshot)
    }
    func replaceContents(with item: PasteInserter.ItemData, promising text: String,
                         restoringOnFailure snapshot: [PasteInserter.ItemData], onRead: @escaping @MainActor () -> Void) -> Bool? {
        store.replaceContents(with: item, promising: text, restoringOnFailure: snapshot, onRead: onRead)
    }
}

@MainActor final class PasteRaceTests: XCTestCase {
    func testNewCopyWins() async {
        let board = PrivateBoard()
        defer { board.board.releaseGlobally() }
        board.replaceContents(with: [[.string: Data("old".utf8)]])
        let paster = PasteInserter(pasteboard: board, restoreDelay: 60, postKeystroke: { true })
        _ = await paster.paste("words")
        board.race = true
        paster.restoreNow()
        XCTAssertEqual(board.board.string(forType: .string), "new copy")
    }

    func testReentrantPasteKeepsOriginal() async {
        let board = PrivateBoard()
        defer { board.board.releaseGlobally() }
        board.replaceContents(with: [[.string: Data("old".utf8)]])
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        var first = true
        let paster = PasteInserter(pasteboard: board, restoreDelay: 60) {
            if first {
                first = false
                signal.yield(())
                for await _ in resume { break }
            }
            return true
        }
        let a = Task { await paster.paste("a") }
        for await _ in entered { break }
        _ = await paster.paste("b")
        release.yield(())
        _ = await a.value
        paster.restoreNow()
        XCTAssertEqual(board.board.string(forType: .string), "old")
    }

    func testQuitAndCopyOnlyDuringPosting() async {
        for promise in [false, true] {
            for copy in [false, true] {
                let board = FakePasteboard()
                board.userCopy("original")
                let (entered, signal) = AsyncStream<Void>.makeStream()
                let (resume, release) = AsyncStream<Void>.makeStream()
                let paster = PasteInserter(pasteboard: board, restoreDelay: 60, waitsForRead: { promise }) {
                    signal.yield(())
                    for await _ in resume { break }
                    return true
                }
                let post = Task { await paster.paste("a") }
                for await _ in entered { break }
                if copy { paster.copyOnly("keep") } else { paster.restoreNow() }
                XCTAssertEqual(board.string, copy ? "keep" : "original")
                release.yield(())
                _ = await post.value
                paster.restoreNow()
                XCTAssertEqual(board.string, copy ? "keep" : "original")
                XCTAssertNil(paster.restoreTask)
            }
        }
    }
}
