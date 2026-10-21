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

@MainActor
final class InsertionCoordinatorTests: XCTestCase {
    private let target: pid_t = 4242
    private var board: FakePasteboard!
    private var keystrokes = 0
    private var secureInput = false
    private var frontmost: pid_t?
    private var axResult: AXInserter.Result = .notPossible
    /// Runs inside the AX attempt — lets a test change the world mid-flight.
    private var duringAX: (() -> Void)?
    private var canPost = true

    override func setUp() async throws {
        board = FakePasteboard()
        keystrokes = 0
        secureInput = false
        frontmost = target
        axResult = .notPossible
        duringAX = nil
        canPost = true
    }

    private func makeCoordinator() -> InsertionCoordinator {
        let paster = PasteInserter(pasteboard: board, restoreDelay: 0.02, postKeystroke: { [weak self] in
            self?.keystrokes += 1
            return true
        })
        return InsertionCoordinator(
            paster: paster,
            axInsert: { [weak self] _, _ in
                guard let self else { return .notPossible }
                self.duringAX?()
                return self.axResult
            },
            isSecureInputActive: { [weak self] in self?.secureInput ?? false },
            frontmostPID: { [weak self] in self?.frontmost },
            canPostKeystrokes: { [weak self] in self?.canPost ?? false }
        )
    }

    private var context: DictationContext {
        DictationContext(targetAppBundleID: "com.example.editor", targetAppName: "Editor", targetPID: target)
    }

    func testNotPossibleFallsToPaste() async {
        let outcome = await makeCoordinator().insert("hi", context: context)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(keystrokes, 1)
    }

    func testFocusElsewhereNeverPastes() async {
        axResult = .focusElsewhere
        board.userCopy("X")
        let outcome = await makeCoordinator().insert("hi", context: context)
        XCTAssertEqual(outcome, .frontmostChanged)
        XCTAssertEqual(keystrokes, 0)
        XCTAssertEqual(board.string, "hi")
    }

    /// An untrusted (e.g. freshly rebuilt ad-hoc) app: the system would drop
    /// the ⌘V, so it must not be reported as inserted — the chip, with the
    /// transcript left on the clipboard rather than restored away.
    func testNoPermissionToPostKeystrokesGoesToClipboard() async {
        canPost = false
        board.userCopy("X")
        let outcome = await makeCoordinator().insert("hi", context: context)
        XCTAssertEqual(outcome, .fellBackToClipboard)
        XCTAssertEqual(keystrokes, 0)
        XCTAssertEqual(board.string, "hi")
    }

    func testUnknownFocusOwnerGoesToClipboardNotPaste() async {
        axResult = .focusUnknown
        let outcome = await makeCoordinator().insert("hi", context: context)
        XCTAssertEqual(outcome, .fellBackToClipboard)
        XCTAssertEqual(keystrokes, 0)
        XCTAssertEqual(board.string, "hi")
    }

    /// P1: a password field that didn't turn on system secure input.
    func testSecureFieldIsBlockedWithoutTouchingClipboard() async {
        axResult = .secureField
        board.userCopy("X")
        let outcome = await makeCoordinator().insert("secret?", context: context)
        XCTAssertEqual(outcome, .blockedSecureField)
        XCTAssertEqual(keystrokes, 0)
        XCTAssertEqual(board.string, "X")
    }

    func testSecureInputTurningOnDuringAXBlocksThePaste() async {
        duringAX = { [weak self] in self?.secureInput = true }
        board.userCopy("X")
        let outcome = await makeCoordinator().insert("hi", context: context)
        XCTAssertEqual(outcome, .blockedSecureField)
        XCTAssertEqual(keystrokes, 0)
        XCTAssertEqual(board.string, "X")
    }

    /// P2: a SET that timed out or couldn't be read back may have landed — a
    /// ⌘V on top would double-insert.
    func testUnverifiedAXInsertNeverPastesASecondCopy() async {
        axResult = .unverified
        let outcome = await makeCoordinator().insert("hi", context: context)
        XCTAssertEqual(outcome, .fellBackToClipboard)
        XCTAssertEqual(keystrokes, 0)
        XCTAssertEqual(board.string, "hi")
    }

    func testFrontmostChangeDuringAXNeverPastes() async {
        duringAX = { [weak self] in self?.frontmost = 99 }
        let outcome = await makeCoordinator().insert("hi", context: context)
        XCTAssertEqual(outcome, .frontmostChanged)
        XCTAssertEqual(keystrokes, 0)
    }
}

@MainActor
final class AXInserterDecisionTests: XCTestCase {
    private let target: pid_t = 4242

    // MARK: Focus fetch failed (P0: no blind paste into a launcher overlay)

    func testFocusedAppIsSomeoneElse() {
        XCTAssertEqual(AXInserter.focusFetchFailedVerdict(focusedAppPID: 7, targetPID: target, forcePaste: true), .focusElsewhere)
        XCTAssertEqual(AXInserter.focusFetchFailedVerdict(focusedAppPID: 7, targetPID: target, forcePaste: false), .focusElsewhere)
    }

    func testFocusedAppIsTheTargetKeepsPaste() {
        XCTAssertEqual(AXInserter.focusFetchFailedVerdict(focusedAppPID: target, targetPID: target, forcePaste: false), .notPossible)
    }

    func testNoFocusAnswerAtAllIsUnknownForOrdinaryApps() {
        XCTAssertEqual(AXInserter.focusFetchFailedVerdict(focusedAppPID: nil, targetPID: target, forcePaste: false), .focusUnknown)
    }

    func testNoFocusAnswerKeepsPasteForTerminals() {
        XCTAssertEqual(AXInserter.focusFetchFailedVerdict(focusedAppPID: nil, targetPID: target, forcePaste: true), .notPossible)
    }

    // MARK: View services (P2: Save panel is not "you switched apps")

    func testSavePanelServiceCountsAsTheTargetWhileTargetIsFrontmost() {
        XCTAssertTrue(AXInserter.ownsFocus(
            elementOwnerBundleID: "com.apple.appkit.xpc.openAndSavePanelService",
            frontmostPID: target, targetPID: target
        ))
    }

    func testSavePanelServiceDoesNotCountWhenTargetIsNotFrontmost() {
        XCTAssertFalse(AXInserter.ownsFocus(
            elementOwnerBundleID: "com.apple.appkit.xpc.openAndSavePanelService",
            frontmostPID: 7, targetPID: target
        ))
    }

    func testLauncherPanelNeverCountsAsTheTarget() {
        XCTAssertFalse(AXInserter.ownsFocus(elementOwnerBundleID: "com.raycast.macos", frontmostPID: target, targetPID: target))
        XCTAssertFalse(AXInserter.ownsFocus(elementOwnerBundleID: nil, frontmostPID: target, targetPID: target))
    }

    // MARK: SET / read-back (P2: no double insert)

    func testSetTimeoutIsUnverified() {
        XCTAssertEqual(AXInserter.setFailedVerdict(.cannotComplete), .unverified)
    }

    func testSetRefusalFallsToPaste() {
        XCTAssertEqual(AXInserter.setFailedVerdict(.attributeUnsupported), .notPossible)
        XCTAssertEqual(AXInserter.setFailedVerdict(.failure), .notPossible)
    }

    func testChangedValueIsLanded() {
        XCTAssertEqual(AXInserter.readBackVerdict(before: "a", after: "a hi", setSeconds: 0.01), .landed)
    }

    func testUnreadableValueAfterSetIsUnverified() {
        XCTAssertEqual(AXInserter.readBackVerdict(before: "a", after: nil, setSeconds: 0.01), .unverified)
    }

    func testFastUnchangedValueIsTheElectronLieAndFallsToPaste() {
        XCTAssertEqual(AXInserter.readBackVerdict(before: "a", after: "a", setSeconds: 0.01), .notPossible)
    }

    func testSlowUnchangedValueIsUnverified() {
        XCTAssertEqual(AXInserter.readBackVerdict(before: "a", after: "a", setSeconds: 1.2), .unverified)
    }
}
