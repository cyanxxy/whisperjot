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

final class DictionaryLearningTests: XCTestCase {
    private let store = DictionaryStore()
    private var suite = ""
    private var evidence: LearningStore!

    override func setUp() {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
        suite = "dictionary-learning-tests-\(UUID().uuidString)"
        evidence = LearningStore(defaults: UserDefaults(suiteName: suite)!)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
        UserDefaults.standard.removeObject(forKey: DictionaryStore.unreadableKey)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    /// Entries saved before `source` existed must still load — entries()
    /// swallows decode errors, so a strict decoder would wipe the dictionary
    /// from the user's point of view.
    func testLegacyEntriesDecodeAsManual() throws {
        let legacy = """
        [{"id":"\(UUID().uuidString)","term":"Kubernetes","misspelling":"cooper netties","starred":true,"createdAt":700000000}]
        """
        UserDefaults.standard.set(Data(legacy.utf8), forKey: "dictionaryEntries")
        let entries = store.entries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.source, .manual)
        XCTAssertEqual(entries.first?.misspelling, "cooper netties")
    }

    /// One entry that will not decode costs that entry. Answering "empty"
    /// instead let the next write save a one-word Dictionary over the rest.
    func testOneUnreadableEntryDoesNotEraseTheOthers() throws {
        let stored = """
        [{"id":"\(UUID().uuidString)","term":"Kubernetes","starred":false,"createdAt":700000000},
         {"id":"not-a-uuid","term":"Broken","starred":false,"createdAt":700000000},
         {"id":"\(UUID().uuidString)","term":"gRPC","starred":true,"createdAt":700000000}]
        """
        UserDefaults.standard.set(Data(stored.utf8), forKey: "dictionaryEntries")

        XCTAssertTrue(store.add(term: "Ammaar"))

        XCTAssertEqual(store.entries().map(\.term), ["Kubernetes", "gRPC", "Ammaar"])
        XCTAssertEqual(
            UserDefaults.standard.data(forKey: DictionaryStore.unreadableKey), Data(stored.utf8),
            "the bytes that would not decode are kept, so the dropped entry is recoverable"
        )
    }

    /// Nothing salvageable at all: the next write still starts from empty,
    /// but what was there is not gone.
    func testAnUnreadableDictionaryIsKeptBeforeAnythingOverwritesIt() {
        let stored = Data("{\"entries\": \"from a newer build\"}".utf8)
        UserDefaults.standard.set(stored, forKey: "dictionaryEntries")

        store.add(term: "Ammaar")

        XCTAssertEqual(UserDefaults.standard.data(forKey: DictionaryStore.unreadableKey), stored)
    }

    /// 200 learned words against a 100-term request: the user's own must
    /// still be in it, though every learned word is newer.
    func testLearnedWordsNeverPushTheUsersOwnOutOfTheRequest() {
        store.add(term: "Ammaar")
        for index in 0..<150 { store.addLearned(term: "learned\(index)") }

        let vocabulary = store.vocabulary()
        XCTAssertEqual(vocabulary.count, 100)
        XCTAssertEqual(vocabulary.first, "Ammaar")
    }

    func testSourcesAreRecorded() {
        store.add(term: "Ammaar")
        store.importCSV("term,misspelling\ngRPC,g r p c")
        store.addLearned(term: "Kubernetes")
        let byTerm = Dictionary(uniqueKeysWithValues: store.entries().map { ($0.term, $0.source) })
        XCTAssertEqual(byTerm, ["Ammaar": .manual, "gRPC": .csv, "Kubernetes": .auto])
    }

    func testLearnedSpellingSwapCarriesItsRule() {
        let entry = store.addLearned(term: "Kubernetes", wrongForm: "cooper netties")
        XCTAssertEqual(entry?.misspelling, "cooper netties")
        XCTAssertEqual(store.replacementRules(), [ReplacementEngine.Rule(wrong: "cooper netties", right: "Kubernetes")])
        XCTAssertEqual(store.sanitizedVocabulary(), ["Kubernetes"], "only the correct spelling ever goes over the wire")
    }

    /// A casing fix needs no rule; "kubernetes" → "Kubernetes" as a wrong form
    /// would just be noise in the Dictionary view.
    /// A typed "heard as" that is the word itself, or too long to be one, is
    /// not kept as a rule — the row would show a correction that does nothing.
    func testManualHeardAsThatIsTheTermIsDropped() {
        XCTAssertTrue(store.add(term: "Kubernetes", misspelling: "kubernetes"))
        XCTAssertTrue(store.add(term: "Mansour", misspelling: String(repeating: "x", count: 61)))
        XCTAssertTrue(store.add(term: "gRPC", misspelling: "  g rpc  "))
        let rules = Dictionary(uniqueKeysWithValues: store.entries().map { ($0.term, $0.misspelling) })
        XCTAssertEqual(rules["Kubernetes"], .some(nil))
        XCTAssertEqual(rules["Mansour"], .some(nil))
        XCTAssertEqual(rules["gRPC"], "g rpc")
    }

    func testCasingOnlyWrongFormIsDropped() {
        XCTAssertNil(store.addLearned(term: "Kubernetes", wrongForm: "kubernetes")?.misspelling)
    }

    func testLearnedDedupesCaseInsensitivelyAgainstExistingEntries() {
        store.add(term: "kubernetes")
        XCTAssertNil(store.addLearned(term: "Kubernetes"), "the user's own entry wins over a guess")
        XCTAssertEqual(store.entries().count, 1)
    }

    func testLearnedNeverStealsAWrongFormTheUserMapped() {
        store.add(term: "Cooper", misspelling: "cooper netties")
        XCTAssertNil(store.addLearned(term: "Kubernetes", wrongForm: "Cooper Netties"))
    }

    func testLearnedEntriesAreCapped() {
        for index in 0..<DictionaryStore.maxLearnedEntries {
            store.addLearned(term: "Learned\(index)")
        }
        XCTAssertNil(store.addLearned(term: "OneTooMany"))
        XCTAssertTrue(store.add(term: "StillTypeable"), "the cap is on guesses, never on the user")
    }

    func testUndoRemovesTheEntryAndBlocksRelearning() throws {
        let entry = try XCTUnwrap(store.addLearned(term: "Kubernetes", wrongForm: "cooper netties"))
        XCTAssertTrue(store.undoLearned(id: entry.id, evidence: evidence))
        XCTAssertTrue(store.entries().isEmpty)
        let again = evidence.record([LearnedCorrection(wrong: "kubernetes", right: "Kubernetes", kind: .casing)])
        XCTAssertEqual(again, [], "undo means no — the next identical edit must not bring it back")
    }

    func testUndoNeverRemovesAManualEntry() throws {
        store.add(term: "Ammaar")
        let manual = try XCTUnwrap(store.entries().first)
        XCTAssertFalse(store.undoLearned(id: manual.id, evidence: evidence))
        XCTAssertEqual(store.entries().count, 1)
    }

    func testRejectsTermsThatCouldSmuggleALine() {
        XCTAssertNil(store.addLearned(term: "Kuber\nnetes"))
        XCTAssertNil(store.addLearned(term: String(repeating: "x", count: 61)))
    }

    // MARK: - Screen hints

    /// The user's own terms keep the budget; a hint they already have is not
    /// sent twice, in any casing.
    func testScreenHintsFollowTheDictionaryWithoutDuplicates() {
        store.add(term: "Kubernetes")
        XCTAssertEqual(
            store.sanitizedVocabulary(adding: ["kubernetes", "Terraform"]),
            ["Kubernetes", "Terraform"]
        )
    }

    func testScreenHintsShareTheByteCeiling() {
        store.add(term: "Kubernetes")
        XCTAssertEqual(store.sanitizedVocabulary(adding: ["Terraform"], maxBytes: 12), ["Kubernetes"])
    }

    func testScreenHintsAreReservedInsideTheHundredTermBudget() {
        for i in 0..<5 {
            store.add(term: "Star\(i)")
            if let entry = store.entries().first(where: { $0.term == "Star\(i)" }) {
                store.toggleStar(id: entry.id)
            }
        }
        for i in 0..<100 {
            store.add(term: "Word\(i)")
        }
        let screen = (0..<20).map { "Screen\($0)" }
        let vocab = store.sanitizedVocabulary(adding: screen)
        XCTAssertEqual(vocab.count, DictionaryStore.maxVocabularyTerms)
        for i in 0..<5 {
            XCTAssertTrue(vocab.contains("Star\(i)"), "starred entries must never be evicted")
        }
        for term in screen {
            XCTAssertTrue(vocab.contains(term), "screen term \(term) must survive the 100-term cap")
        }
    }

    func testHundredStarredEntriesAreNeverEvictedByScreenHints() {
        var entries: [DictionaryEntry] = []
        for i in 0..<DictionaryStore.maxVocabularyTerms {
            var entry = DictionaryEntry(term: "S\(i)")
            entry.starred = true
            entries.append(entry)
        }
        store.save(entries)
        let vocab = store.sanitizedVocabulary(adding: ["ScreenHint"])
        XCTAssertEqual(vocab.count, DictionaryStore.maxVocabularyTerms)
        XCTAssertFalse(vocab.contains("ScreenHint"))
    }

    // MARK: - Editing & learned rules on existing entries

    func testUpdateEditsInPlaceAndPromotesAutoEntries() throws {
        let learned = try XCTUnwrap(store.addLearned(term: "Kubernetes", wrongForm: "cooper netties", enforceCasing: true))
        store.toggleStar(id: learned.id)
        store.add(term: "Docker")

        XCTAssertFalse(store.update(id: learned.id, term: "   ", misspelling: nil))
        XCTAssertFalse(store.update(id: learned.id, term: String(repeating: "x", count: 61), misspelling: nil))
        XCTAssertFalse(store.update(id: learned.id, term: "docker", misspelling: nil), "cannot collide with another term")

        XCTAssertTrue(store.update(id: learned.id, term: "K8s", misspelling: "kate s"))
        let edited = try XCTUnwrap(store.entries().first { $0.id == learned.id })
        XCTAssertEqual(edited.term, "K8s")
        XCTAssertEqual(edited.misspelling, "kate s")
        XCTAssertTrue(edited.starred)
        XCTAssertEqual(edited.enforceCasing, true)
        XCTAssertEqual(edited.source, .manual, "editing a learned entry promotes it to manual")

        // Self-mapping or multiline misspelling is dropped cleanly.
        XCTAssertTrue(store.update(id: learned.id, term: "K8s", misspelling: "k8s"))
        XCTAssertNil(store.entries().first { $0.id == learned.id }?.misspelling)
        XCTAssertTrue(store.update(id: learned.id, term: "K8s", misspelling: "line\none"))
        XCTAssertNil(store.entries().first { $0.id == learned.id }?.misspelling)
    }

    func testAddLearnedMisspellingRespectsExistingChoices() throws {
        store.add(term: "Kubernetes")
        store.add(term: "Ammaar", misspelling: "Amar")
        store.add(term: "MANSOUR")

        let attached = try XCTUnwrap(store.addLearnedMisspelling(term: "Kubernetes", wrongForm: "cooper netties"))
        XCTAssertEqual(attached.misspelling, "cooper netties")
        XCTAssertEqual(attached.source, .manual)

        XCTAssertNil(store.addLearnedMisspelling(term: "Ammaar", wrongForm: "Ammer"), "never overwrites an existing misspelling")
        XCTAssertNil(store.addLearnedMisspelling(term: "Mansour", wrongForm: "Mansur"), "leaves differently cased entry alone")

        store.add(term: "Other")
        XCTAssertNil(store.addLearnedMisspelling(term: "Other", wrongForm: "Cooper Netties"), "never steals a wrong form already mapped")
    }

    func testPrioritizedOrdersStarredThenManualThenAuto() {
        store.add(term: "ManualOld")
        store.add(term: "Starred")
        if let starredID = store.entries().first(where: { $0.term == "Starred" })?.id {
            store.toggleStar(id: starredID)
        }
        store.addLearned(term: "AutoNew")
        XCTAssertEqual(store.prioritized().map(\.term), ["Starred", "ManualOld", "AutoNew"])
    }
}
