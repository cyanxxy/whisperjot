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
    /// The promise the last write left, until something reads it.
    private var unreadPromise: (@MainActor () -> Void)?
    /// False makes the next promise fail the way a refusing pasteboard would.
    var acceptsPromises = true

    func readItems() -> [PasteInserter.ItemData] { items }

    @discardableResult
    func replaceContents(with items: [PasteInserter.ItemData], ifUnchangedSince expected: Int?,
                         restoringOnFailure snapshot: [PasteInserter.ItemData]) -> Bool {
        if let expected, expected != changeCount { return false }
        // clearContents and writeObjects each bump the real changeCount.
        changeCount += items.isEmpty ? 1 : 2
        self.items = items
        unreadPromise = nil
        return true
    }

    func replaceContents(with item: PasteInserter.ItemData, promising text: String,
                         restoringOnFailure snapshot: [PasteInserter.ItemData], onRead: @escaping @MainActor () -> Void) -> Bool? {
        var written = item
        // What a reader would be handed, which is all `string` below reports.
        written[.string] = Data(text.utf8)
        replaceContents(with: [written])
        unreadPromise = acceptsPromises ? onRead : nil
        return acceptsPromises
    }

    /// What an app's paste does: asks for the text. Only the first request
    /// reaches the promise, as on the real pasteboard.
    func appReadsText() {
        let promise = unreadPromise
        unreadPromise = nil
        promise?()
    }

    var holdsUnreadPromise: Bool { unreadPromise != nil }

    /// What a user ⌘C does.
    func userCopy(_ string: String) {
        replaceContents(with: [[.string: Data(string.utf8)]])
    }

    func changeOwnership(marker: Bool, revision: Bool) {
        if marker { items[0][PasteInserter.sessionMarker] = Data("other".utf8) }
        if revision { changeCount += 1 }
    }

    var string: String? {
        items.first?[.string].flatMap { String(data: $0, encoding: .utf8) }
    }

    var isEmpty: Bool { items.isEmpty }
}

@MainActor
final class PasteInserterTests: XCTestCase {
    func testImmediateRestoreNeedsBothTheMarkerAndRevision() async {
        for changed in 0..<4 {
            for promised in [false, true] {
                let board = FakePasteboard()
                board.userCopy("original")
                var allowed = true
                let paster = PasteInserter(pasteboard: board, restoreDelay: 0, waitsForRead: { promised }) {
                    board.changeOwnership(marker: changed & 1 != 0, revision: changed & 2 != 0)
                    allowed = false
                    return false
                }
                let result = await paster.paste("text", canContinue: { allowed })
                XCTAssertEqual(result, .interrupted)
                XCTAssertEqual(board.string, changed == 0 ? "original" : "text")
                XCTAssertNil(paster.restoreTask)
            }
        }
    }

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
        let result = await paster.paste("hello")
        XCTAssertEqual(result, .posted)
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

    /// A password copied from a password manager is marked concealed. Putting
    /// it back as a fresh write would outlive the manager's own clear, so the
    /// clipboard is left empty instead.
    func testAConcealedCopyIsNotRestored() async {
        for marker in [PasteInserter.concealedType, PasteInserter.transientType] {
            board.replaceContents(with: [[.string: Data("hunter2".utf8), marker: Data()]])
            let paster = makePaster()
            _ = await paster.paste("hello")
            await paster.restoreTask?.value
            XCTAssertNil(board.string, "\(marker.rawValue) must not be written back")
        }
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

    func testCopyOnlyRefusesEmptyTextWithoutDisturbingTheClipboard() {
        board.userCopy("before")
        let revision = board.changeCount
        XCTAssertFalse(makePaster().copyOnly(""))
        XCTAssertEqual(board.changeCount, revision)
        XCTAssertEqual(board.string, "before")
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
        let result = await paster.paste("hello")
        XCTAssertEqual(result, .notPosted)
        XCTAssertNil(paster.restoreTask)
        XCTAssertEqual(board.string, "hello")
    }

    func testQuittingHandsTheClipboardBackWithoutWaiting() async {
        board.userCopy("X")
        let paster = makePaster(delay: 60)
        _ = await paster.paste("hello")
        paster.restoreNow()
        XCTAssertEqual(board.string, "X")
    }

    func testQuittingLeavesACopyTheUserMadeSince() async {
        board.userCopy("X")
        let paster = makePaster(delay: 60)
        _ = await paster.paste("hello")
        board.userCopy("Y")
        paster.restoreNow()
        XCTAssertEqual(board.string, "Y")
    }
}

/// The paste that puts the transcript on the clipboard as a promise and
/// reads the outcome off whether anything asked for it.
@MainActor
final class PasteAwaitingReadTests: XCTestCase {
    private var board: FakePasteboard!
    /// Runs as the ⌘V goes out — where an app's read of the clipboard lands.
    private var onKeystroke: (() -> Void)?

    override func setUp() async throws {
        board = FakePasteboard()
        onKeystroke = nil
    }

    private func makePaster(delay: TimeInterval = 0.05, grace: TimeInterval = 0.01, posts: Bool = true) -> PasteInserter {
        PasteInserter(
            pasteboard: board, restoreDelay: delay, readGrace: grace, waitsForRead: { true },
            postKeystroke: { [weak self] in
                self?.onKeystroke?()
                return posts
            }
        )
    }

    func testAReadIsReportedAndTheClipboardRestored() async {
        board.userCopy("X")
        onKeystroke = { [board] in board?.appReadsText() }
        let paster = makePaster()
        let result = await paster.paste("hello")
        XCTAssertEqual(result, .read)
        XCTAssertEqual(board.string, "hello")
        await paster.restoreTask?.value
        XCTAssertEqual(board.string, "X")
    }

    /// The case the fixed delay cannot see: ⌘V went out and no app took it.
    func testAPasteNothingReadIsReportedAndTheTextLeftInPlace() async {
        board.userCopy("X")
        let paster = makePaster()
        let result = await paster.paste("hello")
        XCTAssertEqual(result, .unread)
        XCTAssertNil(paster.restoreTask)
        XCTAssertEqual(board.string, "hello")
        XCTAssertFalse(board.holdsUnreadPromise, "words left for the user's ⌘V must outlive this process")
    }

    /// Leaving the words for the user's ⌘V must not cost them what they had
    /// copied: the next paste carries it forward and restores it.
    func testWhatTheUserCopiedComesBackAfterAPasteNothingRead() async {
        board.userCopy("X")
        let paster = makePaster()
        _ = await paster.paste("unread")
        onKeystroke = { [board] in board?.appReadsText() }
        _ = await paster.paste("read")
        await paster.restoreTask?.value
        XCTAssertEqual(board.string, "X")
    }

    func testQuittingAfterAPasteNothingReadGivesTheUsersClipboardBack() async {
        board.userCopy("X")
        let paster = makePaster()
        _ = await paster.paste("unread")
        paster.restoreNow()
        XCTAssertEqual(board.string, "X")
    }

    /// A copy the user makes after the words were left is theirs to keep.
    func testACopyAfterAPasteNothingReadIsNeverOverwritten() async {
        board.userCopy("X")
        let paster = makePaster()
        _ = await paster.paste("unread")
        board.userCopy("Y")
        paster.restoreNow()
        XCTAssertEqual(board.string, "Y")
    }

    func testAReadDuringTheWaitEndsItEarly() async {
        board.userCopy("X")
        let paster = makePaster(delay: 60)
        Task { @MainActor [board] in
            try? await Task.sleep(nanoseconds: 20_000_000)
            board?.appReadsText()
        }
        let result = await paster.paste("hello")
        XCTAssertEqual(result, .read)
    }

    func testACopyTheUserMakesWhileWaitingIsNeverCalledUnread() async {
        board.userCopy("X")
        let paster = makePaster()
        Task { @MainActor [board] in
            try? await Task.sleep(nanoseconds: 10_000_000)
            board?.userCopy("Y")
        }
        let result = await paster.paste("hello")
        // `.unread` would have the caller write the transcript over "Y".
        XCTAssertEqual(result, .posted)
        XCTAssertNil(paster.restoreTask)
        XCTAssertEqual(board.string, "Y")
    }

    /// The menu's "Paste Last Transcript" can start while a dictation's paste
    /// is still waiting on its read.
    func testANewerPasteReleasesTheOneStillWaiting() async {
        board.userCopy("X")
        let paster = makePaster(delay: 60)
        let first = Task { @MainActor in await paster.paste("first") }
        try? await Task.sleep(nanoseconds: 10_000_000)
        onKeystroke = { [board] in board?.appReadsText() }
        let second = await paster.paste("second")
        let firstResult = await first.value
        XCTAssertEqual(firstResult, .posted)
        XCTAssertEqual(second, .read)
        XCTAssertEqual(board.string, "second")
        paster.restoreNow()
        XCTAssertEqual(board.string, "X")
    }

    func testCopyOnlyReleasesThePasteStillWaiting() async {
        board.userCopy("X")
        let paster = makePaster(delay: 60)
        let waiting = Task { @MainActor in await paster.paste("hello") }
        try? await Task.sleep(nanoseconds: 10_000_000)
        paster.copyOnly("chip text")
        let result = await waiting.value
        XCTAssertEqual(result, .posted)
        XCTAssertEqual(board.string, "chip text")
    }

    func testFailedKeystrokeDoesNotWaitForARead() async {
        board.userCopy("X")
        let paster = makePaster(delay: 60, posts: false)
        let result = await paster.paste("hello")
        XCTAssertEqual(result, .notPosted)
        XCTAssertEqual(board.string, "hello")
    }

    /// A pasteboard that will not take a promise still gets the words, and
    /// with nothing to wait on the paste is the fixed-delay one.
    func testARefusedPromiseFallsBackToTheFixedDelay() async {
        board.userCopy("X")
        board.acceptsPromises = false
        let paster = makePaster()
        let result = await paster.paste("hello")
        XCTAssertEqual(result, .posted)
        XCTAssertEqual(board.string, "hello")
        await paster.restoreTask?.value
        XCTAssertEqual(board.string, "X")
    }

    func testQuittingBeforeAnyReadHandsTheClipboardBack() async {
        board.userCopy("X")
        let paster = makePaster(delay: 60)
        let waiting = Task { @MainActor in await paster.paste("hello") }
        try? await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertTrue(board.holdsUnreadPromise)
        paster.restoreNow()
        _ = await waiting.value
        XCTAssertEqual(board.string, "X")
    }

    // MARK: How long the transcript stays once read

    func testAnEarlyReadStillWaitsOutTheFixedDelay() {
        let wait = PasteInserter.restoreWait(sincePosted: .milliseconds(30), delay: 1.0, grace: 0.2)
        XCTAssertEqual(wait, 0.97, accuracy: 0.0001)
    }

    func testALateReadGetsTheGraceAfterIt() {
        let wait = PasteInserter.restoreWait(sincePosted: .milliseconds(950), delay: 1.0, grace: 0.2)
        XCTAssertEqual(wait, 0.2, accuracy: 0.0001)
    }
}

/// The real pasteboard, on a private name so the user's clipboard is never
/// touched: the promise behaviour everything above takes on trust.
@MainActor
final class SystemPasteboardPromiseTests: XCTestCase {
    private var pasteboard: NSPasteboard!
    private var store: SystemPasteboard!
    private var reads = 0

    override func setUp() async throws {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("io.github.cyanxxy.whisperjot.tests.\(UUID().uuidString)"))
        store = SystemPasteboard(pasteboard)
        reads = 0
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
    }

    private func promise(_ text: String) -> Bool {
        store.replaceContents(
            with: [PasteInserter.sessionMarker: Data("marker".utf8)], promising: text, restoringOnFailure: [],
            onRead: { [weak self] in self?.reads += 1 }
        ) ?? false
    }

    func testThePromiseIsKeptOnceWhenTheTextIsAskedFor() {
        XCTAssertTrue(promise("hello"))
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(pasteboard.string(forType: .string), "hello")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(pasteboard.string(forType: .string), "hello")
        XCTAssertEqual(reads, 1)
    }

    /// The restore check and the next paste's snapshot both read the
    /// pasteboard. Neither may be mistaken for the app taking the text.
    func testReadingOurOwnItemDoesNotKeepThePromise() {
        XCTAssertTrue(promise("hello"))
        let items = store.readItems()
        XCTAssertNotNil(items.first?[PasteInserter.sessionMarker])
        XCTAssertNil(items.first?[.string])
        XCTAssertEqual(reads, 0)
    }

    func testAPromiseDoesNotMoveTheChangeCountWhenKept() {
        XCTAssertTrue(promise("hello"))
        let written = store.changeCount
        _ = pasteboard.string(forType: .string)
        XCTAssertEqual(store.changeCount, written)
    }

    func testSomeoneElsesItemsAreStillReadInFull() {
        store.replaceContents(with: [[.string: Data("theirs".utf8)]])
        XCTAssertEqual(store.readItems().first?[.string], Data("theirs".utf8))
    }

    /// Password managers often declare `org.nspasteboard.ConcealedType` with
    /// nil data. `readItems` must spot the type without needing payload bytes,
    /// and without reading the password's `.string` representation.
    func testConcealedMarkerWithNilDataIsFilteredWithoutReadingPayload() {
        pasteboard.declareTypes([.string, PasteInserter.concealedType], owner: nil)
        pasteboard.setString("hunter2", forType: .string)
        let items = store.readItems()
        XCTAssertNotNil(items.first?[PasteInserter.concealedType])
        XCTAssertNil(items.first?[.string])
        XCTAssertTrue(PasteInserter.userItems(items).isEmpty)
    }
}

@MainActor
final class InsertionCoordinatorTests: XCTestCase {
    private let target: pid_t = 4242
    private var board: FakePasteboard!
    private var keystrokes = 0
    private var secureInput = false
    private var frontmost: pid_t?
    /// What each AX attempt was aimed at.
    private var axTargets: [pid_t?] = []
    private var axResult: AXInserter.Result = .notPossible
    /// Runs inside the AX attempt — lets a test change the world mid-flight.
    private var duringAX: (() -> Void)?
    private var canPost = true
    private var waitsForRead = false
    /// Whether the app in front takes the text when the ⌘V arrives.
    private var appReadsOnPaste = true
    private var paster: PasteInserter!
    private var submits = false
    private var returns = 0
    /// The app in front by the time a Return would be pressed, if it changed.
    private var frontmostAfterInsert: pid_t?
    private var frontmostChecks = 0
    /// The focused field at each look, the last one repeating.
    private var fields: [AXUIElement] = []

    override func setUp() async throws {
        board = FakePasteboard()
        keystrokes = 0
        secureInput = false
        frontmost = target
        axTargets = []
        axResult = .notPossible
        duringAX = nil
        canPost = true
        waitsForRead = false
        appReadsOnPaste = true
        submits = false
        returns = 0
        frontmostAfterInsert = nil
        frontmostChecks = 0
        fields = []
    }

    private func makeCoordinator() -> InsertionCoordinator {
        let paster = PasteInserter(
            pasteboard: board, restoreDelay: 0.02, readGrace: 0.01,
            waitsForRead: { [weak self] in self?.waitsForRead ?? false },
            postKeystroke: { [weak self] in
                self?.keystrokes += 1
                if self?.appReadsOnPaste == true { self?.board.appReadsText() }
                return true
            }
        )
        self.paster = paster
        return InsertionCoordinator(
            paster: paster,
            axInsert: { [weak self] _, target in
                guard let self else { return .notPossible }
                self.axTargets.append(target.targetPID)
                self.duringAX?()
                return self.axResult
            },
            isSecureInputActive: { [weak self] in self?.secureInput ?? false },
            frontmostApp: { [weak self] in
                guard let self else { return nil }
                self.frontmostChecks += 1
                let pid = self.frontmostChecks > 1 ? self.frontmostAfterInsert ?? self.frontmost : self.frontmost
                return pid.map { DictationContext(targetAppBundleID: "com.example.app\($0)", targetAppName: "App \($0)", targetPID: $0) }
            },
            canPostKeystrokes: { [weak self] in self?.canPost ?? false },
            focusedField: { [weak self] in
                guard let self, let field = self.fields.first else { return nil }
                if self.fields.count > 1 { self.fields.removeFirst() }
                return field
            },
            submits: { [weak self] in self?.submits ?? false },
            submitDelay: .zero,
            postReturn: { [weak self] in
                self?.returns += 1
                return true
            }
        )
    }

    private var context: DictationContext {
        DictationContext(targetAppBundleID: "com.example.editor", targetAppName: "Editor", targetPID: target)
    }

    // MARK: Return after the insert

    func testReturnFollowsAnInsertReadBackThroughAX() async {
        submits = true
        axResult = .landed
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(returns, 1)
    }

    func testReturnFollowsAPasteThatWasRead() async {
        submits = true
        waitsForRead = true
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(keystrokes, 1)
        XCTAssertEqual(returns, 1)
    }

    func testNoReturnUnlessTheUserAskedForIt() async {
        axResult = .landed
        _ = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(returns, 0)
    }

    /// Manual "Paste Last Transcript" passes `allowSubmit: false` so it never
    /// presses Return into whatever app is frontmost.
    func testNoReturnWhenAllowSubmitIsFalse() async {
        submits = true
        axResult = .landed
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: false)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(returns, 0)
    }

    func testPasteSubmitDelayCoversReadGrace() {
        XCTAssertGreaterThanOrEqual(
            InsertionCoordinator.pasteSubmitDelay,
            .milliseconds(Int(PasteInserter.readGrace * 1_000))
        )
    }

    /// A ⌘V that only went out: sending now could send the message without
    /// the words in it.
    func testNoReturnAfterAPasteNobodyCanVouchFor() async {
        submits = true
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(returns, 0)
    }

    func testNoReturnAfterAPasteNoAppTook() async {
        submits = true
        waitsForRead = true
        appReadsOnPaste = false
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .fellBackToClipboard)
        XCTAssertEqual(returns, 0)
    }

    /// The words follow the user to the app they switched to. The Return does
    /// not: they began this dictation looking at a different conversation.
    func testNoReturnInAnAppTheUserSwitchedTo() async {
        submits = true
        axResult = .landed
        frontmost = 999
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(returns, 0)
    }

    /// Return in Spotlight or Raycast runs whatever the words matched.
    func testNoReturnIntoALauncherPanel() async {
        submits = true
        waitsForRead = true
        axResult = .focusElsewhere
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(returns, 0)
    }

    func testNoReturnWhenTheAppChangesBeforeItIsPressed() async {
        submits = true
        axResult = .landed
        frontmostAfterInsert = 999
        _ = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(returns, 0)
    }

    func testNoReturnWhenTheCursorMovesToAnotherFieldOfTheSameApp() async {
        submits = true
        axResult = .landed
        fields = [AXUIElementCreateApplication(100), AXUIElementCreateApplication(101)]
        _ = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(returns, 0)
    }

    func testReturnWhenTheSameFieldIsReadAgain() async {
        submits = true
        axResult = .landed
        fields = [AXUIElementCreateApplication(100), AXUIElementCreateApplication(100)]
        _ = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(returns, 1)
    }

    func testNoReturnWhenSecureInputComesOnBeforeItIsPressed() async {
        submits = true
        axResult = .landed
        duringAX = { [weak self] in self?.secureInput = true }
        _ = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(returns, 0)
    }

    func testNoReturnWhenTheDictationBeganInNoKnownApp() async {
        submits = true
        axResult = .landed
        frontmost = nil
        _ = await makeCoordinator().insert("hi", context: DictationContext(), allowSubmit: true)
        XCTAssertEqual(returns, 0)
    }

    // MARK: Checked pastes

    func testACheckedPasteTheAppTookIsInserted() async {
        waitsForRead = true
        board.userCopy("X")
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .inserted)
        await paster.restoreTask?.value
        XCTAssertEqual(board.string, "X")
    }

    /// Reported as inserted before pastes were checked, with the transcript
    /// then taken off the clipboard a second later.
    func testACheckedPasteNoAppTookStaysOnTheClipboard() async {
        waitsForRead = true
        appReadsOnPaste = false
        board.userCopy("X")
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .fellBackToClipboard)
        XCTAssertEqual(keystrokes, 1)
        XCTAssertNil(paster.restoreTask)
        XCTAssertEqual(board.string, "hi")
        XCTAssertFalse(board.holdsUnreadPromise, "the chip's text must be on the clipboard outright")
        // The floor here must not throw away what the user had copied.
        paster.restoreNow()
        XCTAssertEqual(board.string, "X")
    }

    func testNotPossibleFallsToPaste() async {
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(keystrokes, 1)
    }

    /// A launcher panel holding the keys is where the user's cursor is.
    func testFocusElsewherePastesWhereTheKeysAre() async {
        axResult = .focusElsewhere
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(keystrokes, 1)
    }

    /// Never "press ⌘V": switching apps before the words arrive sends them to
    /// the app in front now.
    func testSwitchingAppsInsertsIntoTheAppInFrontNow() async {
        frontmost = 99
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(axTargets, [99])
        XCTAssertEqual(keystrokes, 1)
    }

    /// An untrusted (e.g. freshly rebuilt ad-hoc) app: the system would drop
    /// the ⌘V, so it must not be reported as inserted — the chip, with the
    /// transcript left on the clipboard rather than restored away.
    func testNoPermissionToPostKeystrokesGoesToClipboard() async {
        canPost = false
        board.userCopy("X")
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .fellBackToClipboard)
        XCTAssertEqual(keystrokes, 0)
        XCTAssertEqual(board.string, "hi")
    }

    func testUnknownFocusOwnerStillPastes() async {
        axResult = .focusUnknown
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(keystrokes, 1)
    }

    /// P1: a password field that didn't turn on system secure input.
    func testSecureFieldIsBlockedWithoutTouchingClipboard() async {
        axResult = .secureField
        board.userCopy("X")
        let outcome = await makeCoordinator().insert("secret?", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .blockedSecureField)
        XCTAssertEqual(keystrokes, 0)
        XCTAssertEqual(board.string, "X")
    }

    func testSecureInputTurningOnDuringAXBlocksThePaste() async {
        duringAX = { [weak self] in self?.secureInput = true }
        board.userCopy("X")
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .blockedSecureField)
        XCTAssertEqual(keystrokes, 0)
        XCTAssertEqual(board.string, "X")
    }

    func testSwitchWhileCheckingAnAXWriteCannotRepeatItInAnotherApp() async {
        board.userCopy("original")
        duringAX = { [weak self] in self?.frontmost = 99 }
        let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
        XCTAssertEqual(outcome, .frontmostChanged)
        XCTAssertEqual(keystrokes, 0)
        XCTAssertEqual(board.string, "original")
    }

    func testKnownFieldMustSurviveTheAXAttemptForFallbackAndReturn() async {
        submits = true
        board.userCopy("original")
        for result in [AXInserter.Result.landed, .notPossible] {
            for lost in [false, true] {
                axResult = result
                fields = [AXUIElementCreateApplication(41)]
                duringAX = { [weak self] in self?.fields = lost ? [] : [AXUIElementCreateApplication(42)] }
                let outcome = await makeCoordinator().insert("hi", context: context, allowSubmit: true)
                XCTAssertEqual(outcome, result == .landed ? .inserted : .frontmostChanged)
                XCTAssertEqual(returns, 0)
                XCTAssertEqual(keystrokes, 0)
                XCTAssertEqual(board.string, "original")
            }
        }
    }

    func testRevocationDuringAXStopsFurtherOutputButKeepsAnActualWrite() async {
        submits = true
        board.userCopy("original")
        for result in [AXInserter.Result.landed, .notPossible] {
            axResult = result
            duringAX = { withUnsafeCurrentTask { $0?.cancel() } }
            let task = Task { @MainActor in
                await makeCoordinator().insert("hi", context: context, allowSubmit: true)
            }
            let outcome = await task.value
            XCTAssertEqual(outcome, result == .landed ? .inserted : .frontmostChanged)
            XCTAssertEqual(keystrokes, 0)
            XCTAssertEqual(returns, 0)
            XCTAssertEqual(board.string, "original")
        }
    }

    func testInterruptedPasteCannotWriteAFreshClipboardFallback() async {
        for posts in [false, true] {
            for secure in [false, true] {
                for userCopy in [false, true] {
                    let board = FakePasteboard()
                    board.userCopy("original")
                    var locked = false
                    let paster = PasteInserter(pasteboard: board, restoreDelay: 0, waitsForRead: { true }) {
                        if userCopy { board.userCopy("new copy") }
                        if secure { locked = true } else { withUnsafeCurrentTask { $0?.cancel() } }
                        return posts
                    }
                    let ladder = InsertionCoordinator(paster: paster, axInsert: { _, _ in .notPossible },
                        isSecureInputActive: { locked }, frontmostApp: { self.context },
                        canPostKeystrokes: { true })
                    let task = Task { @MainActor in
                        await ladder.insert("words", context: context, allowSubmit: true)
                    }
                    let outcome = await task.value
                    XCTAssertNotEqual(outcome, .fellBackToClipboard)
                    XCTAssertEqual(board.string, userCopy ? "new copy" : "original")
                    XCTAssertFalse(board.holdsUnreadPromise)
                }
            }
        }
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

    func testChangedValueIsLanded() {
        XCTAssertEqual(AXInserter.readBackVerdict(before: "a", after: "a hi"), .landed)
    }

    /// Trusted, not pasted again: a second copy would be worse, and History keeps the text.
    func testUnreadableValueAfterSetIsTrustedAsLanded() {
        XCTAssertEqual(AXInserter.readBackVerdict(before: "a", after: nil), .landed)
    }

    func testFastUnchangedValueIsTheElectronLieAndFallsToPaste() {
        XCTAssertEqual(AXInserter.readBackVerdict(before: "a", after: "a"), .notPossible)
    }

    /// "hello" dictated over a selected "hello": the value is the same, and a
    /// ⌘V on top would type it twice.
    func testReplacingASelectionWithTheSameWordsIsNotTheElectronLie() {
        let selected = CFRange(location: 4, length: 5)
        XCTAssertTrue(AXInserter.replacedItselfWithTheSameText(selected, by: "hello", selectedNow: CFRange(location: 9, length: 0)))
        XCTAssertFalse(AXInserter.replacedItselfWithTheSameText(selected, by: "hello", selectedNow: selected), "nothing moved: the insert never happened")
        XCTAssertFalse(AXInserter.replacedItselfWithTheSameText(CFRange(location: 4, length: 0), by: "hello", selectedNow: CFRange(location: 9, length: 0)))
    }

    /// Every dictation asks macOS for the focused field afresh, so a field has to
    /// be recognised from a new reference, and only that field.
    func testAFieldThatLiedIsRecognisedFromANewReference() {
        var memory = AXInserter.FieldMemory()
        memory.remember(AXUIElementCreateApplication(100))
        XCTAssertTrue(memory.contains(AXUIElementCreateApplication(100)))
        XCTAssertFalse(memory.contains(AXUIElementCreateApplication(101)))

        for pid in 200..<(200 + pid_t(AXInserter.FieldMemory.capacity)) {
            memory.remember(AXUIElementCreateApplication(pid))
        }
        XCTAssertFalse(memory.contains(AXUIElementCreateApplication(100)), "the oldest field is let go")
    }

    func testASlowSetGetsTheLongerReadBack() {
        XCTAssertGreaterThan(AXInserter.patientChecks, AXInserter.quickChecks)
    }
}
