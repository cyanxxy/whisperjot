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

final class EditLearnerTests: XCTestCase {
    /// A stand-in for the system lexicon: a handful of ordinary English words
    /// beyond the built-in stopwords, so tests don't depend on NSSpellChecker.
    private let learner = EditLearner(isOrdinaryWord: { ["receive", "meeting", "cluster", "deploy", "great"].contains($0) })

    /// The usual shape: 20 chars of unchanged context, then whatever the field
    /// holds now where the dictation went — by default dictated at the end of
    /// the field, so the window is not cut short.
    private func corrections(
        inserted: String,
        now: String,
        before: String = "notes from standup: ",
        clipped: Bool = false
    ) -> [LearnedCorrection] {
        learner.corrections(inserted: inserted, contextBefore: before, window: before + now, windowIsClipped: clipped)
    }

    // MARK: - What gets learned

    func testCasingFixIsACandidate() {
        let found = corrections(inserted: "we should move to kubernetes soon", now: "we should move to Kubernetes soon")
        XCTAssertEqual(found, [LearnedCorrection(wrong: "kubernetes", right: "Kubernetes", kind: .casing)])
    }

    func testSingleWordSpellingSwapIsACandidate() {
        let found = corrections(inserted: "ping Amar about it", now: "ping Ammaar about it")
        XCTAssertEqual(found, [LearnedCorrection(wrong: "Amar", right: "Ammaar", kind: .spelling)])
    }

    func testTranspositionCountsAsOneEdit() {
        XCTAssertEqual(EditLearner.editDistance("Kubernetse", "Kubernetes"), 1)
        XCTAssertEqual(EditLearner.editDistance("", "abc"), 3)
        XCTAssertEqual(EditLearner.editDistance("kitten", "sitting"), 3)
    }

    /// Trailing punctuation belongs to the sentence, not the word.
    func testPunctuationIsNotPartOfTheWord() {
        let found = corrections(inserted: "it runs on grpc.", now: "it runs on gRPC.")
        XCTAssertEqual(found, [LearnedCorrection(wrong: "grpc", right: "gRPC", kind: .casing)])
    }

    /// A one-word dictation has no unchanged neighbours to anchor on — the
    /// verified prefix pins where it starts.
    func testSingleWordDictationWithNoAnchors() {
        let found = corrections(inserted: "kubernetes", now: "Kubernetes and then some")
        XCTAssertEqual(found, [LearnedCorrection(wrong: "kubernetes", right: "Kubernetes", kind: .casing)])
    }

    // MARK: - Multi-word → one word

    /// Decision: a merge is learned when the joined wrong form is close to the
    /// target. "git hub" → "GitHub" is a spelling swap (it needs a wrong→right
    /// rule; a casing note alone would never join the words).
    func testSplitWordJoinedIsASpellingSwap() {
        let found = corrections(inserted: "push it to git hub today", now: "push it to GitHub today")
        XCTAssertEqual(found, [LearnedCorrection(wrong: "git hub", right: "GitHub", kind: .spelling)])
    }

    /// The canonical mishearing. Its edit distance is well past 3, so it is only
    /// accepted when bounded on both sides — by an unchanged word OR the
    /// unclipped end of the field/transcript.
    func testPhoneticMishearingNeedsRightBoundary() {
        let anchored = corrections(inserted: "deploy the cooper netties cluster", now: "deploy the Kubernetes cluster")
        XCTAssertEqual(anchored, [LearnedCorrection(wrong: "cooper netties", right: "Kubernetes", kind: .spelling)])

        // At the unclipped end of the dictation with no trailing words, the end
        // of the field/transcript itself bounds the replacement on the right.
        let endOfField = corrections(inserted: "deploy the cooper netties", now: "deploy the Kubernetes", clipped: false)
        XCTAssertEqual(endOfField, [LearnedCorrection(wrong: "cooper netties", right: "Kubernetes", kind: .spelling)])

        // With trailing words or a clipped window, there is no right boundary.
        let withTrailing = corrections(inserted: "deploy the cooper netties", now: "deploy the Kubernetes and more", clipped: false)
        XCTAssertEqual(withTrailing, [])
        let clipped = corrections(inserted: "deploy the cooper netties", now: "deploy the Kubernetes ", clipped: true)
        XCTAssertEqual(clipped, [])
    }

    func testUnrelatedMultiWordReplacementIsIgnored() {
        XCTAssertEqual(corrections(inserted: "deploy the big red cluster", now: "deploy the Kubernetes cluster"), [])
    }

    // MARK: - What never gets learned

    func testCommonWordsAreIgnored() {
        XCTAssertEqual(corrections(inserted: "teh plan is fine", now: "the plan is fine"), [], "a stopword is never a dictionary term")
        XCTAssertEqual(corrections(inserted: "I will recieve it", now: "I will receive it"), [], "an ordinary word is the spellchecker's job")
    }

    /// Sentence-start capitalisation of an ordinary word is not a term.
    func testCapitalisingAnOrdinaryWordIsIgnored() {
        XCTAssertEqual(corrections(inserted: "meeting at noon", now: "Meeting at noon"), [])
    }

    func testNumbersTimesAndOrdinalsAreIgnoredWhileDigitBrandsAreLearned() {
        XCTAssertEqual(corrections(inserted: "meet at 1030 tomorrow", now: "meet at 1045 tomorrow"), [])
        XCTAssertEqual(corrections(inserted: "meet at 3pm tomorrow", now: "meet at 3PM tomorrow"), [])
        XCTAssertEqual(corrections(inserted: "finished 2nd overall", now: "finished 2ND overall"), [])
        XCTAssertEqual(
            corrections(inserted: "turn on 2fa now", now: "turn on 2FA now"),
            [LearnedCorrection(wrong: "2fa", right: "2FA", kind: .casing)]
        )
        XCTAssertEqual(
            corrections(inserted: "open one password now", now: "open 1Password now"),
            [LearnedCorrection(wrong: "one password", right: "1Password", kind: .spelling)]
        )
    }

    func testShortAcronymsAreLearnedWhileShortLowercaseAndStopwordsAreIgnored() {
        XCTAssertEqual(
            corrections(inserted: "use the ui kit", now: "use the UI kit"),
            [LearnedCorrection(wrong: "ui", right: "UI", kind: .casing)]
        )
        XCTAssertEqual(
            corrections(inserted: "review the pr today", now: "review the PR today"),
            [LearnedCorrection(wrong: "pr", right: "PR", kind: .casing)]
        )
        XCTAssertEqual(corrections(inserted: "use the ab kit", now: "use the cd kit"), [])
        XCTAssertEqual(corrections(inserted: "say ok now", now: "say OK now"), [])
    }

    func testSymbolTermsAndSpokenSymbolMergesAreLearned() {
        XCTAssertEqual(
            corrections(inserted: "write c++ today", now: "write C++ today"),
            [LearnedCorrection(wrong: "c++", right: "C++", kind: .casing)]
        )
        XCTAssertEqual(
            corrections(inserted: "write c plus plus", now: "write C++"),
            [LearnedCorrection(wrong: "c plus plus", right: "C++", kind: .spelling)]
        )
        XCTAssertEqual(
            corrections(inserted: "write c sharp", now: "write C#"),
            [LearnedCorrection(wrong: "c sharp", right: "C#", kind: .spelling)]
        )
        XCTAssertEqual(
            corrections(inserted: "built on dot net", now: "built on .NET"),
            [LearnedCorrection(wrong: "dot net", right: ".NET", kind: .spelling)]
        )
    }

    func testLexiconBrandsMultiWordNamesAndSplitsAreLearned() {
        let brandLexicon = EditLearner(isOrdinaryWord: {
            ["claude", "apple", "speech", "code", "meta", "muse", "linear", "meeting", "receive", "clod", "hello"].contains($0)
        })
        // Mid-sentence spelling swap to a brand in NSSpellChecker ("clod" → "Claude") works in both auto & explicit.
        XCTAssertEqual(
            brandLexicon.corrections(
                inserted: "thanks to clod today", contextBefore: "", window: "thanks to Claude today", windowIsClipped: false
            ),
            [LearnedCorrection(wrong: "clod", right: "Claude", kind: .spelling)]
        )
        // Mid-sentence casing fix of a lexicon brand waits for explicit History Fix, avoiding prose false positives.
        XCTAssertEqual(
            brandLexicon.corrections(
                inserted: "ask claude today", contextBefore: "", window: "ask Claude today", windowIsClipped: false, explicit: false
            ),
            []
        )
        XCTAssertEqual(
            brandLexicon.corrections(
                inserted: "ask claude today", contextBefore: "", window: "ask Claude today", windowIsClipped: false, explicit: true
            ),
            [LearnedCorrection(wrong: "claude", right: "Claude", kind: .casing)]
        )
        // Sentence-start ordinary word is still ignored even in explicit History Fix.
        XCTAssertEqual(
            brandLexicon.corrections(
                inserted: "meeting at noon", contextBefore: "", window: "Meeting at noon", windowIsClipped: false, explicit: true
            ),
            []
        )
        // Multi-word capitalized proper names are learned whole, even when every component is ordinary.
        XCTAssertEqual(
            brandLexicon.corrections(
                inserted: "use apple speech today", contextBefore: "", window: "use Apple Speech today", windowIsClipped: false
            ),
            [LearnedCorrection(wrong: "apple speech", right: "Apple Speech", kind: .casing)]
        )
        XCTAssertEqual(
            brandLexicon.corrections(
                inserted: "try claude code", contextBefore: "", window: "try Claude Code", windowIsClipped: false
            ),
            [LearnedCorrection(wrong: "claude code", right: "Claude Code", kind: .casing)]
        )
        // Sentence-start "Hello Kubernetes" must not glue the greeting onto Kubernetes.
        XCTAssertEqual(
            brandLexicon.corrections(
                inserted: "hello kubernetes", contextBefore: "", window: "Hello Kubernetes", windowIsClipped: false, explicit: true
            ),
            [LearnedCorrection(wrong: "kubernetes", right: "Kubernetes", kind: .casing)]
        )
        // 1 → 2 split into a proper name works while ordinary splits ("alot" → "a lot") stay rejected.
        XCTAssertEqual(
            brandLexicon.corrections(
                inserted: "ask openai today", contextBefore: "", window: "ask Open AI today", windowIsClipped: false
            ),
            [LearnedCorrection(wrong: "openai", right: "Open AI", kind: .spelling)]
        )
        XCTAssertEqual(
            brandLexicon.corrections(
                inserted: "thanks alot today", contextBefore: "", window: "thanks a lot today", windowIsClipped: false
            ),
            []
        )
    }

    /// Distance ≤ 3 alone would let a three-letter word turn into any other
    /// three-letter word; that is a rewrite, not a correction.
    func testWholeWordSwapIsNotASpellingFix() {
        XCTAssertEqual(corrections(inserted: "feed the cat later", now: "feed the dog later"), [])
    }

    func testRewrittenSentenceLearnsNothing() {
        let found = corrections(
            inserted: "please send the deck to the team before friday",
            now: "Could you share Kubernetes slides with everyone by Thursday"
        )
        XCTAssertEqual(found, [])
    }

    /// The window is located by the 20 characters that sat before the dictation.
    /// If those changed, the user moved or rewrote things — no guessing.
    func testChangedLeadingContextMeansNotLocatable() {
        let found = learner.corrections(
            inserted: "move to kubernetes",
            contextBefore: "notes from standup: ",
            window: "NOTES FROM STANDUP: move to Kubernetes",
            windowIsClipped: true
        )
        XCTAssertEqual(found, [])
    }

    func testDeletedTextLearnsNothing() {
        XCTAssertEqual(corrections(inserted: "kubernetes", now: ""), [])
    }

    /// The window can end mid-word ("Kubern"); that fragment must never be
    /// mistaken for the user's edit.
    func testClippedTrailingFragmentIsDropped() {
        let found = corrections(inserted: "ask amar", now: "ask Kubern", clipped: true)
        XCTAssertEqual(found, [])
    }

    func testUnchangedTextLearnsNothing() {
        XCTAssertEqual(corrections(inserted: "deploy to Kubernetes", now: "deploy to Kubernetes and more"), [])
    }

    // MARK: - Unicode

    func testUnicodeCasingAndAccents() {
        XCTAssertEqual(
            corrections(inserted: "flying to zurich soon", now: "flying to Zürich soon"),
            [LearnedCorrection(wrong: "zurich", right: "Zürich", kind: .spelling)]
        )
        XCTAssertEqual(
            corrections(inserted: "thanks émilie", now: "thanks Émilie"),
            [LearnedCorrection(wrong: "émilie", right: "Émilie", kind: .casing)]
        )
    }

    /// The prefix is compared in UTF-16 units — the unit AX ranges are in — so
    /// an emoji in the context does not throw the window off.
    func testEmojiInContextStillLocates() {
        let found = corrections(inserted: "ship kubernetes", now: "ship Kubernetes", before: "done 🎉🎉 next: ")
        XCTAssertEqual(found, [LearnedCorrection(wrong: "kubernetes", right: "Kubernetes", kind: .casing)])
    }

    // MARK: - Evidence

    func testCasingFixLearnsAfterOneOccurrence() {
        var evidence = LearningEvidence()
        let fix = LearnedCorrection(wrong: "kubernetes", right: "Kubernetes", kind: .casing)
        XCTAssertEqual(EditLearner.accumulate([fix], into: &evidence), [fix])
        XCTAssertTrue(evidence.pending.isEmpty, "a learned correction stops being pending")
    }

    func testSpellingSwapNeedsTwoOccurrences() {
        var evidence = LearningEvidence()
        let swap = LearnedCorrection(wrong: "cooper netties", right: "Kubernetes", kind: .spelling)
        XCTAssertEqual(EditLearner.accumulate([swap], into: &evidence), [], "one rephrasing is not a pattern")
        XCTAssertEqual(EditLearner.accumulate([swap], into: &evidence), [swap])
    }

    /// The wrong form is matched case-insensitively — the model's casing of its
    /// own mistake varies between dictations.
    func testEvidenceIgnoresTheCasingOfTheWrongForm() {
        var evidence = LearningEvidence()
        _ = EditLearner.accumulate([LearnedCorrection(wrong: "Amar", right: "Ammaar", kind: .spelling)], into: &evidence)
        let second = EditLearner.accumulate([LearnedCorrection(wrong: "amar", right: "Ammaar", kind: .spelling)], into: &evidence)
        XCTAssertEqual(second.map(\.right), ["Ammaar"])
    }

    func testBatchCreditsEachEvidenceKeyOnceAndKeepsFirstSpelling() {
        let first = LearnedCorrection(wrong: "Amar", right: "Ammaar", kind: .spelling)
        let other = LearnedCorrection(wrong: "amar", right: "Ammaar", kind: .spelling)
        var evidence = LearningEvidence()
        XCTAssertEqual(EditLearner.accumulate([first, other], into: &evidence), [])
        XCTAssertEqual(evidence.pending.map(\.correction), [first])
        XCTAssertEqual(EditLearner.accumulate([other, first], into: &evidence), [other])
        XCTAssertTrue(evidence.pending.isEmpty)
        XCTAssertEqual(EditLearner.acceptExplicit([first, other], into: &evidence), [first])
    }

    func testDeclinedTermIsNeverRelearned() {
        var evidence = LearningEvidence()
        let fix = LearnedCorrection(wrong: "kubernetes", right: "Kubernetes", kind: .casing)
        evidence.decline(term: "Kubernetes")
        XCTAssertEqual(EditLearner.accumulate([fix], into: &evidence), [])
    }

    func testDeclineClearsPendingEvidence() {
        var evidence = LearningEvidence()
        _ = EditLearner.accumulate([LearnedCorrection(wrong: "amar", right: "Ammaar", kind: .spelling)], into: &evidence)
        XCTAssertFalse(evidence.pending.isEmpty)
        evidence.decline(term: "ammaar")
        XCTAssertTrue(evidence.pending.isEmpty)
    }

    func testPendingEvidenceIsCapped() {
        var evidence = LearningEvidence()
        let base = Date(timeIntervalSince1970: 1_000_000)
        for index in 0..<(LearningEvidence.maxPending + 25) {
            let swap = LearnedCorrection(wrong: "wrongform\(index)", right: "Rightform\(index)", kind: .spelling)
            _ = EditLearner.accumulate([swap], into: &evidence, now: base.addingTimeInterval(Double(index)))
        }
        XCTAssertEqual(evidence.pending.count, LearningEvidence.maxPending)
        XCTAssertNil(evidence.pending.first { $0.correction.right == "Rightform0" }, "the oldest evidence goes first")
    }

    func testStaleEvidenceExpires() {
        var evidence = LearningEvidence()
        let swap = LearnedCorrection(wrong: "amar", right: "Ammaar", kind: .spelling)
        let start = Date(timeIntervalSince1970: 1_000_000)
        _ = EditLearner.accumulate([swap], into: &evidence, now: start)
        let later = start.addingTimeInterval(LearningEvidence.maxAge + 60)
        XCTAssertEqual(EditLearner.accumulate([swap], into: &evidence, now: later), [], "a month-old one-off is not repeated evidence")
    }

    func testEvidenceRoundTripsThroughStorage() throws {
        let suite = "edit-learner-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LearningStore(defaults: defaults)
        let swap = LearnedCorrection(wrong: "amar", right: "Ammaar", kind: .spelling)
        XCTAssertEqual(store.record([swap]), [])
        XCTAssertEqual(LearningStore(defaults: defaults).record([swap]), [swap], "pending counts must survive a relaunch")
    }
}
