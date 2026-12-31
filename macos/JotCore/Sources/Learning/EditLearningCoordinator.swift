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

import Foundation

/// Drives auto-learn (§4.3) for one insertion at a time:
///
///   insert → capture where it landed → re-read at +10s → diff → evidence →
///   dictionary → `onLearned` (the app shows "Learned 'X'" with undo)
///
/// and, per spec, once more at the start of the next dictation if it goes
/// into the same element — the user may still have been fixing things at 10s.
/// The same correction seen by both checks counts once.
///
/// Never in the words' path: it starts after the insertion has succeeded,
/// every failure (no range support, secure field, closed window, focus
/// elsewhere) quietly means "learn nothing", and the AX work runs off the main
/// actor.
@MainActor
public final class EditLearningCoordinator {
    public struct Timing: Sendable {
        /// Delays between capture attempts. A ⌘V is only POSTED when the ladder
        /// returns, so the first look can beat the paste; later attempts cover it.
        public var captureAttempts: [TimeInterval]
        /// From insertion to the timed re-read.
        public var check: TimeInterval
        /// How long the next-dictation re-read stays possible.
        public var followUpWindow: TimeInterval

        public init(captureAttempts: [TimeInterval], check: TimeInterval, followUpWindow: TimeInterval) {
            self.captureAttempts = captureAttempts
            self.check = check
            self.followUpWindow = followUpWindow
        }

        public static let standard = Timing(captureAttempts: [0.15, 0.3, 0.6], check: 10, followUpWindow: 300)
    }

    /// What one check added — usually a single word.
    public struct Learned: Equatable, Sendable {
        public let entries: [DictionaryEntry]
        /// Entries that were already in the Dictionary and only had their
        /// casing turned on. Undo turns it off again rather than removing them.
        public var casingTurnedOn: Set<UUID> = []
        /// Entries that were already in the Dictionary and only had a "heard as"
        /// misspelling attached. Undo clears it again rather than removing them.
        public var misspellingAdded: Set<UUID> = []
        public var headline: String { entries.first?.term ?? "" }

        public init(
            entries: [DictionaryEntry],
            casingTurnedOn: Set<UUID> = [],
            misspellingAdded: Set<UUID> = []
        ) {
            self.entries = entries
            self.casingTurnedOn = casingTurnedOn
            self.misspellingAdded = misspellingAdded
        }

        /// Combines two batches that arrived before the pill could announce
        /// the first, preserving entry order and undo semantics for both.
        public func merging(_ other: Learned) -> Learned {
            var combined = entries
            for entry in other.entries {
                if let index = combined.firstIndex(where: { $0.id == entry.id }) {
                    combined[index] = entry
                } else {
                    combined.append(entry)
                }
            }
            let newlyAdded = Set(entries.map(\.id))
                .subtracting(casingTurnedOn)
                .subtracting(misspellingAdded)
                .union(
                    Set(other.entries.map(\.id))
                        .subtracting(other.casingTurnedOn)
                        .subtracting(other.misspellingAdded)
                )
            return Learned(
                entries: combined,
                casingTurnedOn: casingTurnedOn.union(other.casingTurnedOn).subtracting(newlyAdded),
                misspellingAdded: misspellingAdded.union(other.misspellingAdded).subtracting(newlyAdded)
            )
        }
    }

    public var onLearned: ((Learned) -> Void)?

    private let reader: EditReading
    private let learner: EditLearner
    private let evidence: LearningStore
    private let dictionary: DictionaryStore
    private let isEnabled: () -> Bool
    private let timing: Timing

    private struct Pending {
        var observation: InsertionObservation
        /// The first corrected occurrence can change between reads. Count
        /// both by the same folded identity as the evidence store.
        var credited: Set<String> = []
        var timedCheckDone = false
    }

    private var pending: Pending?
    /// True once an insertion has been captured and is being watched.
    var isWatching: Bool { pending != nil }
    /// Monotonic generation bumped on every `stop()` / `didInsert()` so an
    /// in-flight async read can never credit evidence or mutate the dictionary
    /// after learning was stopped, disabled, or wiped.
    private var generation: UInt64 = 0
    /// Serializes `check()` so the +10s timer and `dictationWillBegin()` can
    /// never overlap across `await reader.read` and double-count one edit.
    private var checkTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var followUpTask: Task<Void, Never>?

    public init(
        reader: EditReading,
        learner: EditLearner = EditLearner(),
        evidence: LearningStore = LearningStore(),
        dictionary: DictionaryStore = DictionaryStore(),
        timing: Timing = .standard,
        isEnabled: @escaping () -> Bool = { SettingsStore().learnFromEdits }
    ) {
        self.reader = reader
        self.learner = learner
        self.evidence = evidence
        self.dictionary = dictionary
        self.timing = timing
        self.isEnabled = isEnabled
    }

    /// A dictation landed. Supersedes whatever was being watched: the
    /// next-dictation check for it already ran in `dictationWillBegin`.
    public func didInsert(_ text: String, targetPID: pid_t?, bundleID: String?) {
        stop()
        guard isEnabled(), !text.isEmpty, text.utf16.count <= EditLearner.maxInsertedUTF16 else { return }
        let app = bundleID ?? "unknown app"
        let runGeneration = generation
        captureTask = Task { [weak self, reader, timing] in
            var waited: TimeInterval = 0
            var lastMiss = CaptureMiss.unreadable
            for delay in timing.captureAttempts {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                waited += delay
                switch await reader.capture(inserted: text, expectedPID: targetPID, bundleID: bundleID) {
                case .success(let observation):
                    guard !Task.isCancelled, let self, self.generation == runGeneration, self.isEnabled() else { return }
                    self.pending = Pending(observation: observation)
                    self.armTimer(after: max(0, timing.check - waited), for: observation.id, generation: runGeneration)
                    Log.learning.info("watching the dictation in \(app, privacy: .public)")
                    return
                case .failure(let miss):
                    lastMiss = miss
                }
            }
            Log.learning.info("not watching the dictation in \(app, privacy: .public): \(lastMiss.rawValue, privacy: .public)")
        }
    }

    /// A new dictation is starting. If it is going into the element we are
    /// watching, re-read it now, before the new text changes the field.
    public func dictationWillBegin() {
        captureTask?.cancel()
        followUpTask?.cancel()
        guard let current = pending else { return }
        let id = current.observation.id
        let runGeneration = generation
        if Date().timeIntervalSince(current.observation.insertedAt) > timing.followUpWindow {
            stop()
            return
        }
        followUpTask = Task { [weak self, reader] in
            let sameElement = await reader.isFocused(current.observation)
            guard !Task.isCancelled, let self, self.generation == runGeneration,
                  self.pending?.observation.id == id else { return }
            if sameElement {
                self.timerTask?.cancel()
                await self.runCheck(id: id, final: true, generation: runGeneration)
            } else if self.pending?.timedCheckDone == true {
                // Its timed check ran and the user moved on to another field —
                // there is no "next dictation into the same element" left.
                self.stop()
            }
            // Otherwise the +10s check is still armed and still runs.
        }
    }

    /// The user corrected a transcript in History. This is the route for apps
    /// the field re-read can never see into — terminals, canvases — so the
    /// same diff and word filters apply, only the two-sightings rule does not
    /// (and deliberate fixes of brands/acronyms are accepted).
    public func learnFromFix(original: String, corrected: String) -> Learned? {
        guard isEnabled() else { return nil }
        let found = learner.corrections(
            inserted: original,
            contextBefore: "",
            window: corrected,
            windowIsClipped: false,
            explicit: true
        )
        let learned = store(evidence.recordExplicit(found))
        Log.learning.info("history fix: \(found.count) correction(s), learned \(learned.entries.count)")
        return learned.entries.isEmpty ? nil : learned
    }

    /// Undo from the toast: remove the words — or, for a word that was
    /// already there, revert the learned casing or misspelling — and never
    /// learn them again.
    @discardableResult
    public func undo(_ learned: Learned) -> Learned {
        var handled: Set<UUID> = []
        var undone: [DictionaryEntry] = []
        for entry in learned.entries where handled.insert(entry.id).inserted {
            // A notice can outlive a manual edit, even a casing toggle back to the same value.
            guard dictionary.entries().contains(entry) else {
                evidence.decline(term: entry.term)
                continue
            }
            let turnedOnCasing = learned.casingTurnedOn.contains(entry.id)
            let addedMisspelling = learned.misspellingAdded.contains(entry.id)
            if turnedOnCasing || addedMisspelling {
                if turnedOnCasing {
                    dictionary.setCasing(id: entry.id, enforced: false)
                }
                if addedMisspelling {
                    dictionary.setMisspelling(id: entry.id, misspelling: nil)
                }
                evidence.decline(term: entry.term)
            } else if !dictionary.undoLearned(id: entry.id, evidence: evidence) {
                continue
            }
            undone.append(entry)
        }
        Log.learning.info("undid \(undone.count) learned word(s)")
        let ids = Set(undone.map(\.id))
        return Learned(entries: undone, casingTurnedOn: learned.casingTurnedOn.intersection(ids),
                       misspellingAdded: learned.misspellingAdded.intersection(ids))
    }

    /// Drop the watched insertion (setting turned off, history wiped).
    public func stop() {
        generation &+= 1
        captureTask?.cancel()
        timerTask?.cancel()
        followUpTask?.cancel()
        checkTask?.cancel()
        captureTask = nil
        timerTask = nil
        followUpTask = nil
        checkTask = nil
        pending = nil
    }

    // MARK: - Checks

    private func armTimer(after delay: TimeInterval, for id: UUID, generation runGeneration: UInt64) {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.generation == runGeneration else { return }
            await self.runCheck(id: id, final: false, generation: runGeneration)
        }
    }

    /// Runs `check` strictly one at a time per watch generation so a follow-up
    /// check arriving mid-read waits for the timed check's `credited` set before
    /// reading — preventing a single spelling fix from being counted twice.
    private func runCheck(id: UUID, final: Bool, generation runGeneration: UInt64) async {
        let prior = checkTask
        let task = Task { @MainActor [weak self] in
            await prior?.value
            guard !Task.isCancelled, let self, self.generation == runGeneration else { return }
            await self.check(id: id, final: final, generation: runGeneration)
        }
        checkTask = task
        await task.value
    }

    private func check(id: UUID, final: Bool, generation runGeneration: UInt64) async {
        guard generation == runGeneration,
              let current = pending, current.observation.id == id else { return }
        guard isEnabled() else {
            stop()
            return
        }
        guard let window = await reader.read(current.observation) else {
            // Gone, secure, a different app now, or unreadable: nothing to
            // learn from this insertion, now or at the next dictation.
            if generation == runGeneration, pending?.observation.id == id { pending = nil }
            Log.learning.info("re-read in \(current.observation.bundleID ?? "unknown app", privacy: .public) refused or failed — skipping")
            return
        }
        guard !Task.isCancelled, generation == runGeneration, isEnabled(),
              let latest = pending, latest.observation.id == id else { return }
        if final {
            pending = nil
        } else {
            pending?.timedCheckDone = true
        }
        let found = learner.corrections(
            inserted: latest.observation.inserted,
            contextBefore: latest.observation.contextBefore,
            window: window.text,
            windowIsClipped: window.isClipped
        )
        let fresh = found.filter { !latest.credited.contains($0.evidenceKey) }
        if !final, pending?.observation.id == id {
            pending?.credited.formUnion(fresh.map(\.evidenceKey))
        }
        let learned = store(evidence.record(fresh))
        Log.learning.info("edit check: \(found.count) correction(s), learned \(learned.entries.count)")
        for entry in learned.entries {
            Log.learning.info("learned \(entry.term, privacy: .private)")
        }
        if !learned.entries.isEmpty {
            onLearned?(learned)
        }
    }

    /// Writes corrections that crossed their threshold into the Dictionary:
    /// a new entry each, or — for a casing or spelling fix of a term already
    /// there — that entry's casing turned on or misspelling attached.
    private func store(_ corrections: [LearnedCorrection]) -> Learned {
        var entries: [DictionaryEntry] = []
        var newlyAdded: Set<UUID> = []
        var casingTurnedOn: Set<UUID> = []
        var misspellingAdded: Set<UUID> = []
        func record(_ entry: DictionaryEntry) {
            if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[index] = entry
            } else {
                entries.append(entry)
            }
        }
        for correction in corrections {
            let isCasing = correction.kind == .casing
            if let added = dictionary.addLearned(
                term: correction.right, wrongForm: ruleForm(of: correction), enforceCasing: isCasing ? true : nil
            ) {
                newlyAdded.insert(added.id)
                record(added)
            } else if isCasing, let existing = dictionary.enforceLearnedCasing(term: correction.right) {
                record(existing)
                if !newlyAdded.contains(existing.id) {
                    casingTurnedOn.insert(existing.id)
                }
            } else if !isCasing, let rule = ruleForm(of: correction),
                      let existing = dictionary.addLearnedMisspelling(term: correction.right, wrongForm: rule) {
                record(existing)
                if !newlyAdded.contains(existing.id) {
                    misspellingAdded.insert(existing.id)
                }
            }
        }
        return Learned(entries: entries, casingTurnedOn: casingTurnedOn, misspellingAdded: misspellingAdded)
    }

    /// The wrong→right rule to store, if any. A casing fix needs none. A
    /// single ORDINARY word is never made a rule either: ReplacementEngine
    /// enforces rules on every future dictation, and "clod" → "Claude" would
    /// rewrite every real clod. The term still lands as vocabulary.
    private func ruleForm(of correction: LearnedCorrection) -> String? {
        guard correction.kind == .spelling else { return nil }
        let singleWord = !correction.wrong.contains(" ")
        return singleWord && learner.isOrdinary(correction.wrong) ? nil : correction.wrong
    }
}
