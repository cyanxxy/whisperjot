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

/// A Dictionary term comes out in its own casing whichever service heard it.
/// The bias a service gets before the model is only a bias, so this is the
/// pass that makes "iphone" from Parakeet and "iPhone" from Gemini the same.
final class DictionaryCasingTests: XCTestCase {
    private let store = DictionaryStore()

    override func setUp() {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
    }

    private func corrected(_ text: String) -> String {
        ReplacementEngine.apply(store.replacementRules(), to: text)
    }

    func testAMixedCaseTermIsWrittenInItsOwnCasing() {
        store.add(term: "iPhone")
        XCTAssertEqual(corrected("my iphone's case, two iphones. IPHONE"), "my iPhone's case, two iphones. iPhone")
    }

    /// The shape cannot tell "Apple" the company from "apple" the fruit, so
    /// without a lexicon's say-so a capitalised word is left alone.
    func testAnOrdinaryCapitalisedWordIsNotEnforcedByDefault() {
        store.add(term: "Apple")
        XCTAssertEqual(corrected("an apple a day"), "an apple a day")
    }

    func testTheLexiconDecidesForOneCapitalisedWord() {
        let ordinary: (String) -> Bool = { ["apple", "it"].contains($0) }
        XCTAssertTrue(DictionaryEntry.defaultEnforcesCasing("Mansour", isOrdinaryWord: ordinary))
        XCTAssertTrue(DictionaryEntry.defaultEnforcesCasing("AWS", isOrdinaryWord: ordinary))
        XCTAssertFalse(DictionaryEntry.defaultEnforcesCasing("Apple", isOrdinaryWord: ordinary))
        XCTAssertFalse(DictionaryEntry.defaultEnforcesCasing("IT", isOrdinaryWord: ordinary))
        XCTAssertFalse(DictionaryEntry.defaultEnforcesCasing("npm", isOrdinaryWord: ordinary),
                       "an all-lowercase term would undo every sentence-start capital")
    }

    func testImportUsesTheLexiconWhenGivenOne() {
        store.importCSV("Mansour,\nApple,", isOrdinaryWord: { $0 == "apple" })
        XCTAssertEqual(corrected("ask mansour about the apple"), "ask Mansour about the apple")
    }

    func testToggleStoresTheAnswerOverTheShapeDefault() throws {
        store.add(term: "iPhone")
        let id = try XCTUnwrap(store.entries().first?.id)
        store.toggleCasing(id: id)
        XCTAssertEqual(store.entries().first?.enforceCasing, false)
        XCTAssertEqual(corrected("my iphone"), "my iphone")
        store.toggleCasing(id: id)
        XCTAssertEqual(corrected("my iphone"), "my iPhone")
    }

    /// Entries saved before the flag existed read the narrow default: mixed
    /// case only. A saved title-cased phrase must not start rewriting text
    /// because the app was updated. Reading them writes nothing back.
    func testEntriesWithoutTheFlagReadTheNarrowDefault() {
        let stored = """
        [{"id":"\(UUID().uuidString)","term":"GitHub","starred":false,"createdAt":700000000},
         {"id":"\(UUID().uuidString)","term":"Machine Learning","starred":false,"createdAt":700000000}]
        """
        UserDefaults.standard.set(Data(stored.utf8), forKey: "dictionaryEntries")
        XCTAssertNil(store.entries().first?.enforceCasing)
        XCTAssertEqual(corrected("push machine learning to github"), "push machine learning to GitHub")
        XCTAssertEqual(UserDefaults.standard.data(forKey: "dictionaryEntries"), Data(stored.utf8))
    }

    /// A name of several words added now is enforced; the user sees the
    /// toggle on its row when it goes in.
    func testANewMultiWordNameIsEnforced() {
        store.add(term: "Meta Muse")
        XCTAssertEqual(store.entries().first?.enforceCasing, true)
        XCTAssertEqual(corrected("switch to meta muse"), "switch to Meta Muse")
    }

    /// A toggle survives export and re-import; a two-column file still imports.
    func testCasingRoundTripsThroughCSV() throws {
        store.add(term: "Meta Muse")
        store.add(term: "Mansour", enforceCasing: true)
        let muse = try XCTUnwrap(store.entries().first { $0.term == "Meta Muse" })
        store.toggleCasing(id: muse.id)
        let csv = store.exportCSV()
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")

        store.importCSV(csv)
        let byTerm = Dictionary(uniqueKeysWithValues: store.entries().map { ($0.term, $0.enforceCasing) })
        XCTAssertEqual(byTerm["Meta Muse"], false)
        XCTAssertEqual(byTerm["Mansour"], true)

        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
        XCTAssertEqual(store.importCSV("term,misspelling\ngRPC,g r p c").imported, 1)
        XCTAssertEqual(store.entries().first?.enforceCasing, true)
    }

    func testBackupKeepsLegacyCasingAndLearnedTermOwnership() throws {
        store.save([DictionaryEntry(term: "Silver Birch"), DictionaryEntry(term: "iPhone")])
        let first = try XCTUnwrap(store.addLearned(term: "Apollo", wrongForm: "Atlas", enforceCasing: false))
        XCTAssertNotNil(store.addLearned(term: "Atlas", enforceCasing: false))
        store.toggleStar(id: first.id)
        let csv = store.exportCSV()
        store.save([])
        XCTAssertEqual(store.importCSV(csv, isOrdinaryWord: { _ in false }).imported, 4)
        XCTAssertEqual(corrected("silver birch iphone Atlas"), "silver birch iPhone Apollo")
        XCTAssertEqual(store.entries().map(\.source), [.csv, .csv, .auto, .auto])
        XCTAssertEqual(store.importCSV(csv).imported, 0)
    }

    func testRestoredAliasesAllowIndependentCorrectionsButCannotBeRenamedOntoEachOther() throws {
        let csv = "term,misspelling,casing,starred,learned,casing_chosen\nÅ,First,,,,\nA\u{30A},Second,,,,"
        XCTAssertEqual(store.importCSV(csv).imported, 2)
        let first = try XCTUnwrap(store.entries().first)
        let second = try XCTUnwrap(store.entries().last)
        XCTAssertTrue(store.update(id: first.id, term: first.term, misspelling: "one"))
        XCTAssertTrue(store.update(id: second.id, term: second.term, misspelling: "two"))
        XCTAssertFalse(store.update(id: first.id, term: second.term, misspelling: "merged"))
        XCTAssertEqual(store.entries().map(\.misspelling), ["one", "two"])
    }

    func testOrdinaryCSVKeepsNativeDuplicatesAndIgnoresUnrelatedColumns() {
        let csv = "term,misspelling,casing,starred,learned,casing_chosen,other\nÅ,First,,,,,on\nA\u{30A},Second"
        XCTAssertEqual(store.importCSV(csv).imported, 1)
        XCTAssertEqual(store.entries().first?.source, .csv)
        XCTAssertEqual(store.entries().first?.misspelling, "First")
    }

    /// Only 100 terms reach a service as vocabulary; correction has no cap,
    /// so a term the request never carried is still written right.
    func testATermPastTheVocabularyCutIsStillCorrected() {
        store.add(term: "OpenAI")
        for index in 0..<120 { store.add(term: "Term\(index)x") }
        XCTAssertFalse(store.vocabulary().contains("OpenAI"))
        XCTAssertEqual(corrected("ask openai"), "ask OpenAI")
    }

    /// The user's explicit rule for a wrong form beats another entry's casing
    /// rule for the same letters.
    func testAnExplicitRuleWinsOverACasingRule() {
        store.add(term: "AWS", enforceCasing: true)
        store.add(term: "Amazon Web Services", misspelling: "aws")
        XCTAssertEqual(corrected("host it on aws"), "host it on Amazon Web Services")
    }

    /// A learned rule may predate the term it collides with.
    func testALearnedRuleNeverRewritesTheUsersOwnTerm() {
        store.addLearned(term: "Open AI", wrongForm: "openai")
        XCTAssertEqual(corrected("ask openai"), "ask Open AI")
        store.add(term: "OpenAI")
        XCTAssertEqual(corrected("ask openai"), "ask OpenAI")

        if let learned = store.entries().first(where: { $0.term == "Open AI" }) { store.toggleStar(id: learned.id) }
        XCTAssertEqual(corrected("ask openai"), "ask OpenAI", "a star does not make a guess the user's word")
    }

    /// The learner may attach a wrong form to an entry the user wrote. The entry
    /// is the user's; the wrong form is still a guess.
    func testASpellingLearnedOntoTheUsersEntryIsStillAGuess() {
        store.add(term: "OpenAI")
        store.add(term: "Open AI Labs")
        store.addLearnedMisspelling(term: "Open AI Labs", wrongForm: "open ai")
        XCTAssertEqual(corrected("ask open ai"), "ask Open AI Labs")
        store.add(term: "Open AI")
        XCTAssertEqual(corrected("ask open ai"), "ask Open AI")

        // Neither a rename nor a trip through a file makes the guess the user's.
        let labs = store.entries().first { $0.term == "Open AI Labs" }
        labs.map { XCTAssertTrue(store.update(id: $0.id, term: "Open AI Lab", misspelling: $0.misspelling)) }
        XCTAssertEqual(corrected("ask open ai"), "ask Open AI")
        let csv = store.exportCSV()
        store.save([])
        store.importCSV(csv)
        XCTAssertEqual(corrected("ask open ai"), "ask Open AI")
    }

    func testEditingATermsCasingTurnsItsRuleOn() throws {
        store.add(term: "iphone")
        let id = try XCTUnwrap(store.entries().first?.id)
        XCTAssertTrue(store.update(id: id, term: "iPhone", misspelling: nil))
        XCTAssertEqual(corrected("my iphone"), "my iPhone")
    }

    func testEditingATermKeepsACasingChoiceTheUserMade() throws {
        store.add(term: "iPhone")
        let id = try XCTUnwrap(store.entries().first?.id)
        store.toggleCasing(id: id)
        XCTAssertTrue(store.update(id: id, term: "iPhones", misspelling: nil))
        XCTAssertEqual(store.entries().first?.enforceCasing, false)
        // Off is also the default for "iphone", which must not make the choice
        // look like one.
        XCTAssertTrue(store.update(id: id, term: "iphone", misspelling: nil))
        XCTAssertTrue(store.update(id: id, term: "iPhone", misspelling: nil))
        XCTAssertEqual(store.entries().first?.enforceCasing, false)
    }

    func testDecodingAFileFromExcel() throws {
        let text = "term\tmisspelling\nZoë\tzoey"
        XCTAssertEqual(DictionaryStore.decodeCSV(Data(text.utf8)), text)
        XCTAssertEqual(DictionaryStore.decodeCSV(try XCTUnwrap(text.data(using: .windowsCP1252))), text)
        XCTAssertEqual(DictionaryStore.decodeCSV(try XCTUnwrap(text.data(using: .utf16))), text)
        XCTAssertNil(DictionaryStore.decodeCSV(try XCTUnwrap(text.data(using: .utf16LittleEndian))), "no BOM: refused, not garbled")
    }

    func testALearnedCasingFixEnforcesCasing() {
        let entry = store.addLearned(term: "Kubernetes", enforceCasing: true)
        XCTAssertEqual(entry?.enforceCasing, true)
        XCTAssertEqual(corrected("deploy to kubernetes"), "deploy to Kubernetes")
    }

    // MARK: - Every path

    private struct FixedEngine: TranscriptionEngine {
        let modelID = "fixed"
        let text: String
        func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String { text }
    }

    /// The pipeline every non-Gemini service shares — Muse, MAI, ElevenLabs,
    /// OpenAI, Grok, Parakeet, Apple Speech, GGUF.
    func testTheSharedEnginePathCorrectsCasing() async throws {
        store.add(term: "GitHub")
        let service = EngineTranscriptionService(
            engine: FixedEngine(text: "push to github")
        )
        let result = try await service.transcribe(
            audioURL: URL(fileURLWithPath: "/dev/null"), durationSeconds: 3, context: DictationContext()
        )
        XCTAssertEqual(result.rawTranscript, "push to github")
        XCTAssertEqual(result.cleanedTranscript, "push to GitHub")
    }
}
