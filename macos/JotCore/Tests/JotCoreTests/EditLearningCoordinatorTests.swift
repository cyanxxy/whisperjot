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

/// A field the test edits by hand, standing in for the AX element.
private final class StubReader: EditReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _field = ""
    private var _focused = true
    private var _failCaptures = 0
    private var _reads = 0
    private var _readable = true

    var field: String {
        get { lock.withLock { _field } }
        set { lock.withLock { _field = newValue } }
    }
    var focused: Bool {
        get { lock.withLock { _focused } }
        set { lock.withLock { _focused = newValue } }
    }
    /// Captures to fail before one succeeds (a paste that hasn't landed).
    var failCaptures: Int {
        get { lock.withLock { _failCaptures } }
        set { lock.withLock { _failCaptures = newValue } }
    }
    var readable: Bool {
        get { lock.withLock { _readable } }
        set { lock.withLock { _readable = newValue } }
    }
    var reads: Int { lock.withLock { _reads } }

    func capture(inserted: String, expectedPID: pid_t?, bundleID: String?) async -> Result<InsertionObservation, CaptureMiss> {
        let fail = lock.withLock { () -> Bool in
            if _failCaptures > 0 { _failCaptures -= 1; return true }
            return false
        }
        guard !fail else { return .failure(.textNotAtCursor) }
        let text = field as NSString
        let range = text.range(of: inserted, options: .backwards)
        guard range.location != NSNotFound else { return .failure(.textNotAtCursor) }
        let before = min(EditLearner.contextRadius, range.location)
        return .success(InsertionObservation(
            pid: expectedPID ?? 1,
            bundleID: bundleID,
            element: nil,
            inserted: inserted,
            location: range.location,
            contextBefore: text.substring(with: NSRange(location: range.location - before, length: before))
        ))
    }

    func read(_ observation: InsertionObservation) async -> ObservedWindow? {
        lock.withLock { _reads += 1 }
        guard readable else { return nil }
        let text = field as NSString
        let range = observation.readRange()
        let end = min(NSMaxRange(range), text.length)
        guard range.location <= end else { return nil }
        return ObservedWindow(
            text: text.substring(with: NSRange(location: range.location, length: end - range.location)),
            isClipped: end < text.length
        )
    }

    func isFocused(_ observation: InsertionObservation) async -> Bool { focused }
}

@MainActor
final class EditLearningCoordinatorTests: XCTestCase {
    private var suite = ""
    private var evidence: LearningStore!
    private var reader: StubReader!
    private var learned: [EditLearningCoordinator.Learned] = []
    private var enabled = true

    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
        suite = "edit-learning-coordinator-tests-\(UUID().uuidString)"
        evidence = LearningStore(defaults: UserDefaults(suiteName: suite)!)
        reader = StubReader()
        learned = []
        enabled = true
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func makeCoordinator(check: TimeInterval = 0.15) -> EditLearningCoordinator {
        let coordinator = EditLearningCoordinator(
            reader: reader,
            evidence: evidence,
            timing: .init(captureAttempts: [0, 0.02, 0.02], check: check, followUpWindow: 60),
            isEnabled: { [unowned self] in self.enabled }
        )
        coordinator.onLearned = { [unowned self] in self.learned.append($0) }
        return coordinator
    }

    /// Simulates the insertion itself, then the coordinator being told.
    private func dictate(_ text: String, into coordinator: EditLearningCoordinator) {
        reader.field += text
        coordinator.didInsert(text, targetPID: 42, bundleID: "com.example.editor")
    }

    private func settle(_ seconds: TimeInterval = 0.25) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Polls rather than sleeping a guessed amount — CI machines are slow.
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            await settle(0.01)
        }
    }

    func testTimedCheckLearnsACasingFix() async {
        let coordinator = makeCoordinator()
        reader.field = "Status update: "
        dictate("we moved to kubernetes today", into: coordinator)
        await waitUntil { coordinator.isWatching }
        reader.field = "Status update: we moved to Kubernetes today"
        await waitUntil { !learned.isEmpty }
        XCTAssertEqual(learned.map(\.headline), ["Kubernetes"])
        XCTAssertEqual(DictionaryStore().entries().first?.source, .auto)
    }

    func testDisabledNeverReads() async {
        enabled = false
        let coordinator = makeCoordinator()
        dictate("we moved to kubernetes today", into: coordinator)
        reader.field = "we moved to Kubernetes today"
        await settle()
        XCTAssertFalse(coordinator.isWatching)
        XCTAssertEqual(reader.reads, 0, "with the setting off, the field is never re-read")
        XCTAssertTrue(learned.isEmpty)
    }

    /// The ⌘V tier returns when the paste is POSTED; the first capture can
    /// run before the app has inserted anything.
    func testCaptureRetriesUntilThePasteLands() async {
        reader.failCaptures = 2
        let coordinator = makeCoordinator()
        dictate("ship it to kubernetes", into: coordinator)
        await waitUntil { coordinator.isWatching }
        XCTAssertTrue(coordinator.isWatching)
        reader.field = "ship it to Kubernetes"
        await waitUntil { !learned.isEmpty }
        XCTAssertEqual(learned.map(\.headline), ["Kubernetes"])
    }

    func testNextDictationIntoTheSameElementChecksImmediately() async {
        let coordinator = makeCoordinator(check: 60)
        dictate("we moved to kubernetes today", into: coordinator)
        await waitUntil { coordinator.isWatching }
        reader.field = "we moved to Kubernetes today"
        coordinator.dictationWillBegin()
        await waitUntil { !learned.isEmpty }
        XCTAssertEqual(learned.map(\.headline), ["Kubernetes"], "no waiting for the timer — the field is about to change")
    }

    func testNextDictationElsewhereLeavesTheTimedCheckArmed() async {
        let coordinator = makeCoordinator(check: 0.5)
        dictate("we moved to kubernetes today", into: coordinator)
        await waitUntil { coordinator.isWatching }
        reader.field = "we moved to Kubernetes today"
        reader.focused = false
        coordinator.dictationWillBegin()
        await settle(0.1)
        XCTAssertEqual(reader.reads, 0, "a different field is not this field")
        await waitUntil { !learned.isEmpty }
        XCTAssertEqual(learned.map(\.headline), ["Kubernetes"])
    }

    /// The +10s check and the next-dictation check see the same edit; it is
    /// still one sighting, so a spelling swap is not learned off one fix.
    func testBothChecksOfOneInsertionCountOnce() async {
        let coordinator = makeCoordinator()
        dictate("ping amar about the deck", into: coordinator)
        await waitUntil { coordinator.isWatching }
        reader.field = "ping Ammaar about the deck"
        await waitUntil { reader.reads == 1 }
        coordinator.dictationWillBegin()
        await waitUntil { reader.reads == 2 }
        XCTAssertEqual(reader.reads, 2)
        XCTAssertTrue(learned.isEmpty, "one fix is one piece of evidence")

        // A second dictation, a second fix: now it's a pattern.
        reader.field += " "
        dictate("and tell amar thanks", into: coordinator)
        await waitUntil { coordinator.isWatching }
        reader.field = "ping Ammaar about the deck and tell Ammaar thanks"
        await waitUntil { !learned.isEmpty }
        XCTAssertEqual(learned.map(\.headline), ["Ammaar"])
        XCTAssertEqual(DictionaryStore().entries().first?.misspelling, "amar")
    }

    func testUnreadableElementLearnsNothing() async {
        reader.readable = false
        let coordinator = makeCoordinator()
        dictate("we moved to kubernetes today", into: coordinator)
        await waitUntil { coordinator.isWatching }
        reader.field = "we moved to Kubernetes today"
        await waitUntil { reader.reads == 1 }
        await settle(0.05)
        XCTAssertEqual(reader.reads, 1)
        XCTAssertFalse(coordinator.isWatching, "an element that can't be read is dropped, not retried")
        XCTAssertTrue(learned.isEmpty)
        XCTAssertTrue(DictionaryStore().entries().isEmpty)
    }

    func testUndoRemovesTheWordAndItStaysGone() async throws {
        let coordinator = makeCoordinator()
        dictate("we moved to kubernetes today", into: coordinator)
        await waitUntil { coordinator.isWatching }
        reader.field = "we moved to Kubernetes today"
        await waitUntil { !learned.isEmpty }
        let first = try XCTUnwrap(learned.first)
        coordinator.undo(first)
        XCTAssertTrue(DictionaryStore().entries().isEmpty)

        reader.field += ". "
        dictate("kubernetes again", into: coordinator)
        await waitUntil { coordinator.isWatching }
        reader.field = "we moved to Kubernetes today. Kubernetes again"
        await waitUntil { reader.reads == 2 }
        await settle(0.05)
        XCTAssertEqual(reader.reads, 2)
        XCTAssertEqual(learned.count, 1, "undone means declined")
    }

    func testStopCancelsTheWatch() async {
        let coordinator = makeCoordinator(check: 0.2)
        dictate("we moved to kubernetes today", into: coordinator)
        await waitUntil { coordinator.isWatching }
        coordinator.stop()
        reader.field = "we moved to Kubernetes today"
        await settle(0.3)
        XCTAssertEqual(reader.reads, 0)
    }

    // MARK: - Fixes made in History

    /// A History fix is deliberate, so a spelling swap is learned from one
    /// sighting, rule and all — the route for terminals, which can't be re-read.
    func testHistoryFixLearnsASpellingAtOnce() {
        let coordinator = makeCoordinator()
        let learned = coordinator.learnFromFix(
            original: "ask Mansur about the release",
            corrected: "ask Mansour about the release"
        )
        XCTAssertEqual(learned?.headline, "Mansour")
        let entry = DictionaryStore().entries().first { $0.term == "Mansour" }
        XCTAssertEqual(entry?.misspelling, "Mansur")
        XCTAssertEqual(entry?.source, .auto)
    }

    func testHistoryFixNeverRelearnsAnUndoneWord() {
        let coordinator = makeCoordinator()
        let first = coordinator.learnFromFix(original: "ask Mansur today", corrected: "ask Mansour today")
        XCTAssertNotNil(first)
        coordinator.undo(first!)
        XCTAssertNil(coordinator.learnFromFix(original: "ask Mansur today", corrected: "ask Mansour today"))
    }

    /// A casing fix for a word the Dictionary already has turns that entry's
    /// casing on — adding a second entry is refused, so this was the fix that
    /// taught nothing. Undo turns it back off and keeps the entry.
    func testHistoryCasingFixTurnsOnAnExistingEntry() throws {
        DictionaryStore().add(term: "Kubernetes")
        XCTAssertEqual(DictionaryStore().entries().first?.enforcesCasing, false)
        let coordinator = makeCoordinator()
        let learned = try XCTUnwrap(coordinator.learnFromFix(
            original: "deploy to kubernetes", corrected: "deploy to Kubernetes"
        ))
        XCTAssertEqual(learned.headline, "Kubernetes")
        XCTAssertEqual(DictionaryStore().entries().first?.enforcesCasing, true)

        coordinator.undo(learned)
        let entry = try XCTUnwrap(DictionaryStore().entries().first)
        XCTAssertEqual(entry.source, .manual, "undo must not remove the user's own entry")
        XCTAssertEqual(entry.enforcesCasing, false)
        XCTAssertNil(coordinator.learnFromFix(original: "deploy to kubernetes", corrected: "deploy to Kubernetes"))
    }

    /// A rewrite in History is not a spelling lesson.
    func testHistoryRewriteLearnsNothing() {
        let coordinator = makeCoordinator()
        XCTAssertNil(coordinator.learnFromFix(
            original: "we should ship the new build on Friday",
            corrected: "Deployment is postponed until further notice"
        ))
        XCTAssertTrue(DictionaryStore().entries().isEmpty)
    }

    func testHistoryFixRespectsTheSetting() {
        enabled = false
        XCTAssertNil(makeCoordinator().learnFromFix(original: "ask Mansur", corrected: "ask Mansour"))
    }

    /// A spelling fix for a word the user already added (without a "heard as"
    /// rule) attaches the rule to that entry. Undo clears only the rule and
    /// leaves the user's own entry intact.
    func testHistorySpellingFixAttachesRuleToExistingEntry() throws {
        DictionaryStore().add(term: "Mansour")
        let coordinator = makeCoordinator()
        let learned = try XCTUnwrap(coordinator.learnFromFix(
            original: "ask Mansur about the release", corrected: "ask Mansour about the release"
        ))
        XCTAssertEqual(learned.headline, "Mansour")
        XCTAssertEqual(learned.misspellingAdded.count, 1)
        let afterLearn = try XCTUnwrap(DictionaryStore().entries().first)
        XCTAssertEqual(afterLearn.source, .manual)
        XCTAssertEqual(afterLearn.misspelling, "Mansur")

        coordinator.undo(learned)
        let afterUndo = try XCTUnwrap(DictionaryStore().entries().first)
        XCTAssertEqual(afterUndo.source, .manual, "undo must not remove the user's own entry")
        XCTAssertNil(afterUndo.misspelling)
        XCTAssertNil(coordinator.learnFromFix(
            original: "ask Mansur about the release", corrected: "ask Mansour about the release"
        ))
    }

    func testHistorySpellingFixDoesNotOverwriteAnExistingMisspelling() {
        DictionaryStore().add(term: "Mansour", misspelling: "Mansoor")
        let coordinator = makeCoordinator()
        XCTAssertNil(coordinator.learnFromFix(
            original: "ask Mansur about the release", corrected: "ask Mansour about the release"
        ))
        XCTAssertEqual(DictionaryStore().entries().first?.misspelling, "Mansoor")
    }

    func testCombinedCasingAndSpellingFixOnExistingEntryUndoesBoth() throws {
        DictionaryStore().add(term: "Kubernetes", enforceCasing: false)
        let coordinator = makeCoordinator()
        let learned = try XCTUnwrap(coordinator.learnFromFix(
            original: "deploy kubernetes and cooper netties cluster",
            corrected: "deploy Kubernetes and Kubernetes cluster"
        ))
        XCTAssertEqual(learned.entries.count, 1)
        let entry = try XCTUnwrap(DictionaryStore().entries().first)
        XCTAssertTrue(learned.casingTurnedOn.contains(entry.id))
        XCTAssertTrue(learned.misspellingAdded.contains(entry.id))
        XCTAssertEqual(entry.enforcesCasing, true)
        XCTAssertEqual(entry.misspelling, "cooper netties")

        coordinator.undo(learned)
        let reverted = try XCTUnwrap(DictionaryStore().entries().first)
        XCTAssertEqual(reverted.source, .manual)
        XCTAssertEqual(reverted.enforcesCasing, false)
        XCTAssertNil(reverted.misspelling)
    }

    func testAllowReenablesPreviouslyUndoneWord() throws {
        let coordinator = makeCoordinator()
        let first = try XCTUnwrap(coordinator.learnFromFix(original: "ask Mansur today", corrected: "ask Mansour today"))
        coordinator.undo(first)
        XCTAssertTrue(evidence.load().isDeclined("Mansour"))
        XCTAssertNil(coordinator.learnFromFix(original: "ask Mansur today", corrected: "ask Mansour today"))

        evidence.allow(term: "Mansour")
        XCTAssertFalse(evidence.load().isDeclined("Mansour"))
        let second = try XCTUnwrap(coordinator.learnFromFix(original: "ask Mansur today", corrected: "ask Mansour today"))
        XCTAssertEqual(second.headline, "Mansour")
    }

    func testMergingLearnedBatchesPreservesEntriesAndUndoSemantics() throws {
        DictionaryStore().add(term: "Existing", enforceCasing: false)
        let existing = try XCTUnwrap(DictionaryStore().entries().first)
        let added = try XCTUnwrap(DictionaryStore().addLearned(term: "Mansour"))

        let first = EditLearningCoordinator.Learned(entries: [added])
        let second = EditLearningCoordinator.Learned(
            entries: [existing, added],
            casingTurnedOn: [existing.id],
            misspellingAdded: [added.id]
        )
        let merged = first.merging(second)
        XCTAssertEqual(merged.entries.map(\.id), [added.id, existing.id])
        XCTAssertEqual(merged.casingTurnedOn, [existing.id])
        XCTAssertTrue(merged.misspellingAdded.isEmpty, "newly added entry must still be removed whole on undo")
    }

    func testHistoryFixLearnsEndOfSentencePhoneticMergeAndBrands() throws {
        let brandLearner = EditLearner(isOrdinaryWord: { ["claude", "apple", "speech", "linear", "deploy"].contains($0) })
        let coordinator = EditLearningCoordinator(
            reader: reader, learner: brandLearner, evidence: evidence, isEnabled: { true }
        )
        let k8s = try XCTUnwrap(coordinator.learnFromFix(
            original: "Let's deploy to cooper netties",
            corrected: "Let's deploy to Kubernetes"
        ))
        XCTAssertEqual(k8s.headline, "Kubernetes")

        let claude = try XCTUnwrap(coordinator.learnFromFix(
            original: "ask claude about it",
            corrected: "ask Claude about it"
        ))
        XCTAssertEqual(claude.headline, "Claude")

        let appleSpeech = try XCTUnwrap(coordinator.learnFromFix(
            original: "use apple speech",
            corrected: "use Apple Speech"
        ))
        XCTAssertEqual(appleSpeech.headline, "Apple Speech")
    }
}
